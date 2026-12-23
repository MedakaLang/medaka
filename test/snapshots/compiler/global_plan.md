# META
source_lines=477
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Lit(..)}
import ir.core_ir.{
  CProgram(..),
  CExpr(..),
  CallMode(..),
  CallSite(..),
  CArm(..),
  CBind(..),
  CClause(..),
  CField(..),
  CImplEntry,
  CStmt(..),
  DeclFacts,
  entryKey,
  entryMethod,
  isModuleMain,
  originModule,
}
import backend.emit_support.{
  Mention(..),
  bindMentions,
  eagerReachMap,
  exprMentions,
  implMentions,
}
import support.scc.{tarjanSCCs}
import support.symbol_encoding.{encodePair}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omLookup, omHasKey, omFromNames, omKeys,
  omMapValues
}
import support.util.{reverseL, filterList, isNonEmptyL, dedup, preludeModuleId}
import list.{mapWithIndex, zip}

-- `moduleOrder` is the initialisation order the typechecker carried
-- (`DeclFacts.factInitOrder`), one row per module in module order; with none
-- carried it is source order, grouped by declaring module.
public export data GlobalInitPlan = GlobalInitPlan {
  moduleOrder : List ModuleInit,
}

public export data ModuleInit = ModuleInit {
  module : String,
  values : List String,
} deriving (Eq, Debug)

data Components = Components {
  ids : List String,
  owners : OrdMap String,
  members : OrdMap (List String),
  dependencies : OrdMap (List String),
}

nameOf : CBind -> String
nameOf (CBind name _ _ _) = name

isValue : CBind -> Bool
isValue (CBind name [CClause [] _] _ _) = name /= "main"
isValue _ = False

lookup : a -> String -> OrdMap a -> a
lookup d name index = optionOr d (omLookup name index)

owner : Components -> String -> String
owner g name = lookup name name g.owners

indexMembers : List (List String) -> OrdMap String -> OrdMap String
indexMembers [] acc = acc
indexMembers ([] :: rest) acc = indexMembers rest acc
indexMembers ((head :: tail) :: rest) acc =
  indexMembers rest (fold (m n => omInsert n head m) acc (head :: tail))

sourceMembers : OrdMap String -> List String -> OrdMap (List String)
sourceMembers owners names =
  omMapValues
    reverseL
    (fold
      (m n =>
        let c = lookup n n owners
        omInsert c (n :: lookup [] c m) m)
      omEmpty
      names)

componentDeps : OrdMap String ->
  OrdMap (List String) ->
  List String ->
  List String
componentDeps owners adj members =
  let same = match members
    n :: _ => lookup n n owners
    [] => ""
  let targets =
    fold
      (acc n =>
        fold
          (seen dep =>
            let c = lookup dep dep owners
            if c == same then seen else omInsert c () seen)
          acc
          (lookup [] n adj))
      omEmpty
      members
  omKeys targets

components : List String -> List String -> OrdMap (List String) -> Components
components names values adj =
  let sccs = tarjanSCCs names adj
  let owners = indexMembers sccs omEmpty
  let ids =
    filterMap
      (s => match s
        n :: _ => Some n
        [] => None)
      sccs
  Components {
    ids = ids,
    owners = owners,
    members = sourceMembers owners values,
    dependencies =
      fold
        (m s => match s
          n :: _ => omInsert n (componentDeps owners adj s) m
          [] => m)
        omEmpty
        sccs,
  }

export
planGlobals : CProgram -> GlobalInitPlan
planGlobals (CProgram binds _ _ _ _ facts) = GlobalInitPlan {
  moduleOrder = moduleOrderOf facts (map nameOf (filterList isValue binds)),
}

-- The modules that have an initialiser, in module order: those with a value.  An
-- empty one would be a no-op, and leaving it out keeps a program's IR independent
-- of the order of its value-free imports.
export
initialisedModules : GlobalInitPlan -> List ModuleInit
initialisedModules plan =
  filterList (row => isNonEmptyL row.values) plan.moduleOrder

-- The carried order keeps only the values this program holds, because a reach
-- filter (`wasm_reach.wasmReachFilter`) drops values after the facts were
-- lowered.
moduleOrderOf : DeclFacts -> List String -> List ModuleInit
moduleOrderOf facts values = match facts.factInitOrder
  Some rows =>
    let present = omFromNames values omEmpty
    map
      ((m, names) => ModuleInit {
        module = m,
        values = filterList (n => omHasKey n present) names,
      })
      rows
  None => sourceModules facts (filterList (n => not (unplaced facts n)) values)

sourceModules : DeclFacts -> List String -> List ModuleInit
sourceModules facts names =
  let modules = map (originModule facts) names
  let owners = fold (m (n, mid) => omInsert n mid m) omEmpty (zip names modules)
  let grouped = sourceMembers owners names
  map
    (m => ModuleInit { module = m, values = lookup [] m grouped })
    (dedup modules)

unique : List String -> OrdMap Unit -> Bool
unique [] _ = True
unique (n :: ns) seen = not (omHasKey n seen) && unique ns (omInsert n () seen)

malformedValue : CBind -> Bool
malformedValue (CBind _ clauses _ _) = match clauses
  [] => True
  [CClause [] _] => False
  _ =>
    any
      (c => match c
        CClause [] _ => True
        _ => False)
      clauses

rankNames : List String -> Int -> OrdMap Int -> OrdMap Int
rankNames [] _ acc = acc
rankNames (n :: ns) rank acc = rankNames ns (rank + 1) (omInsert n rank acc)

export
validateGlobalInit : CProgram -> GlobalInitPlan -> List String
validateGlobalInit prog candidate =
  let (CProgram binds _ _ _ _ _) = prog
  if not (unique (map nameOf binds) omEmpty) then
    ["global init: duplicate binding"]
  else if any malformedValue binds then
    ["global init: membership"]
  else
    validateModuleOrder prog candidate.moduleOrder

-- The module order's own arms, each refusing with its first defect.  A program
-- that carries no order is also held to source order (`untypedDefects`), checked
-- before the dependency arm so that its refusal is the one a reader sees.
validateModuleOrder : CProgram -> List ModuleInit -> List String
validateModuleOrder prog order =
  let (CProgram binds _ _ _ _ facts) = prog
  let values = map nameOf (filterList isValue binds)
  let placed = flatMap (m => m.values) order
  let ranks = rankNames placed 0 omEmpty
  let untyped = match facts.factInitOrder
    Some _ => []
    None => [() => untypedDefects binds placed ranks]
  firstDefect
    ([
        () => placementDefects facts values placed,
        () => contiguityDefects facts order,
      ]
      ++ untyped
      ++ [() => dependencyDefects prog placed ranks])

firstDefect : List (Unit -> List String) -> List String
firstDefect [] = []
firstDefect (arm :: rest) = match arm ()
  [] => firstDefect rest
  defect :: _ => [defect]

-- The values with no place in the module order, which the dependency arm
-- therefore treats as functions: a `main` in any module is never initialised
-- (spec rule I4).
unplaced : DeclFacts -> String -> Bool
unplaced facts n = isModuleMain facts n

-- Membership: every Core value exactly once, except the unplaced ones, and
-- nothing else.
placementDefects : DeclFacts -> List String -> List String -> List String
placementDefects facts values placed =
  let valueSet = omFromNames values omEmpty
  let placedSet = omFromNames placed omEmpty
  map
      (n => "global init: `\{n}` is placed twice in the module order")
      (repeatedNames placed omEmpty)
    ++ map
      (n =>
        "global init: `\{n}` is placed in the module order but is not a Core value")
      (filterList (n => not (omHasKey n valueSet)) placed)
    ++ map
      (n => "global init: Core value `\{n}` has no place in the module order")
      (filterList
        (n => not (omHasKey n placedSet) && not (unplaced facts n))
        values)

repeatedNames : List String -> OrdMap Unit -> List String
repeatedNames [] _ = []
repeatedNames (n :: ns) seen =
  if omHasKey n seen then
    n :: repeatedNames ns seen
  else
    repeatedNames ns (omInsert n () seen)

-- Contiguity: each module has one row, and a row holds only its own module's
-- values.
contiguityDefects : DeclFacts -> List ModuleInit -> List String
contiguityDefects facts order =
  map
      (m => "global init: module `\{m}` is not contiguous in the module order")
      (repeatedNames (map (m => m.module) order) omEmpty)
    ++ flatMap
      (row =>
        map
          (n =>
            "global init: `\{n}` is placed in module `\{row.module}` but declared in `\{originModule facts n}`")
          (filterList (n => originModule facts n /= row.module) row.values))
      order

-- Dependency: every value that running [v]'s initialiser may read precedes [v].
-- What runs is what the initialiser mentions outside the closures it only stores
-- (`ranAtInit`), and then everything that may reach, lambda bodies included, since
-- the code it runs may call any closure it finds.  A closure [v] stores runs once
-- something reads [v], and a value whose initialiser reads [v] is held to all that
-- [v] may reach.
--
-- Within a component the typechecker's rule I3 keeps every initialiser from
-- reading a member, so any order there is safe.
dependencyDefects : CProgram -> List String -> OrdMap Int -> List String
dependencyDefects prog placed ranks =
  let (CProgram binds ctorArities _ impls _ _) = prog
  let graph = mayReachGraph binds impls placed
  let g = components graph.nodes placed graph.adj
  let latest = latestReached g ranks
  let ctors = omFromNames (map fst ctorArities) omEmpty
  let arities = fold (m b => omInsert (nameOf b) (bindArity b) m) omEmpty binds
  let bodies = fold (m b => omInsert (nameOf b) b m) omEmpty binds
  -- the latest value that running [v]'s mention of the node [target] may read
  let readThrough v target =
    let c = owner g target
    let outside = lookup None c latest
    if c == owner g v then
      outside
    else
      later outside (latestOf ranks (lookup [] c g.members))
  filterMap
    (v =>
      let ran = match omLookup v bodies
        Some (CBind _ [CClause [] body] _ _) => ranAtInit ctors arities body
        _ => CLit LUnit
      let starts = filterMap graph.target (exprMentions ran)
      let latestRead = fold (best t => later best (readThrough v t)) None starts
      flatMap
        (reached =>
          let (rank, w) = reached
          if rank >= lookup 0 v ranks then
            Some
              "global init: `\{v}` may reach `\{w}`, which the module order places after it"
          else
            None)
        latestRead)
    placed

bindArity : CBind -> Int
bindArity (CBind _ ((CClause pats _) :: _) _ _) = length pats
bindArity _ = 0

-- An initialiser's body without the parts it only stores: a lambda, a function
-- named or applied to too few arguments, in the position of the whole value or of a
-- component the value is built from.  A lambda anywhere else is kept, since what it
-- is passed to, or bound in reach of, may call it.  [ctors] holds the constructors
-- and [arities] each top-level binding's parameter count, dictionaries included.
ranAtInit : OrdMap Unit -> OrdMap Int -> CExpr -> CExpr
ranAtInit ctors arities e0 = go e0
  where
    -- A shape the arms do not name is kept whole, which counts all of it as run.
    -- lint-disable-next-line rule-walker-wildcard
    go (CLam _ _) = stored
    go (e@(CVar f _)) = if lookup 0 f arities > 0 then stored else e
    go (e@(CDict f routes)) =
      if lookup 0 f arities > length routes then stored else e
    go (e@(CApp f args (CallSite mode _ _))) = match (mode, f)
      (CallPartial _, _) => CTuple (map go args)
      (_, CVar c _) => if omHasKey c ctors then CTuple (map go args) else e
      _ => e
    go (CStatic e) = go e
    go (CTuple es) = CTuple (map go es)
    go (CList es) = CTuple (map go es)
    go (CArray es) = CTuple (map go es)
    go (CBinPrim "::" h t _ _) = CTuple [go h, go t]
    go (CRecord c fields) = CRecord c (map field fields)
    go (CIf c t f) = CIf c (go t) (go f)
    go (CLet recF pat rhs body) = CLet recF pat rhs (go body)
    go (CLetGroup binds body) = CLetGroup binds (go body)
    go (CBlock stmts) = CBlock (mapLast stmt stmts)
    go (CMatch scrut arms) = CMatch scrut (map arm arms)
    go (CDecision scrut arms tree) = CDecision scrut (map arm arms) tree
    go e = e
    stored = CLit LUnit
    field (CField name ordinal e) = CField name ordinal (go e)
    stmt (CSExpr e) = CSExpr (go e)
    stmt s = s
    arm (CArm pat guards body) = CArm pat guards (go body)
    arm (CArmAlt pat guards i) = CArmAlt pat guards i

mapLast : (a -> a) -> List a -> List a
mapLast _ [] = []
mapLast f [x] = [f x]
mapLast f (x :: xs) = x :: mapLast f xs

-- [target] is the node a mention reaches, if the program holds it.
data MayReachGraph = MayReachGraph {
  nodes : List String,
  adj : OrdMap (List String),
  target : Mention -> Option String,
}

-- The graph of what [roots] may reach: one node per top-level bind, per impl
-- entry, per instance and per method.  An instance's node reaches every entry of
-- it, since a dictionary carries every slot, and a method's node every impl entry
-- of that method, so a mention costs one edge.  The names of these nodes hold a
-- space, which no bind name can.  A component holding a reached node is reached
-- whole, so the components of this subgraph are those of the whole program.
mayReachGraph : List CBind -> List CImplEntry -> List String -> MayReachGraph
mayReachGraph binds impls roots =
  let bindIndex = fold (m b => omInsert (nameOf b) b m) omEmpty binds
  let entries = mapWithIndex (i e => ("impl " ++ intToString i, e)) impls
  let entryIndex = fold (m (key, e) => omInsert key e m) omEmpty entries
  let groups =
    fold
      (m (key, e) =>
        fold
          (m2 node => omInsert node (key :: lookup [] node m2) m2)
          m
          ["method " ++ entryMethod e, "instance " ++ entryKey e])
      omEmpty
      entries
  let target mention = mentionTarget bindIndex groups mention
  let targets mentions = filterMap target mentions
  let successors node = match omLookup node bindIndex
    Some b => targets (bindMentions b)
    None => match omLookup node entryIndex
      Some e => targets (implMentions e)
      None => lookup [] node groups
  let (nodes, adj) = reachFrom successors roots omEmpty []
  MayReachGraph { nodes = nodes, adj = adj, target = target }

reachFrom : (String -> List String) ->
  List String ->
  OrdMap (List String) ->
  List String ->
  (List String, OrdMap (List String))
reachFrom _ [] adj seen = (reverseL seen, adj)
reachFrom successors (n :: todo) adj seen =
  if omHasKey n adj then
    reachFrom successors todo adj seen
  else
    let out = successors n
    reachFrom successors (out ++ todo) (omInsert n out adj) (n :: seen)

-- A bare reference to a prelude function synthesized after mangling names its
-- `core`-mangled definition, as `wasm_reach.canonKey` resolves it.
mentionTarget : OrdMap a -> OrdMap (List String) -> Mention -> Option String
mentionTarget bindSet _ (MentionName x) =
  if omHasKey x bindSet then
    Some x
  else
    let mangled = encodePair preludeModuleId x
    if omHasKey mangled bindSet then Some mangled else None
mentionTarget _ groups (MentionInstance key) =
  groupTarget groups ("instance " ++ key)
mentionTarget _ groups (MentionMethod m) = groupTarget groups ("method " ++ m)

groupTarget : OrdMap (List String) -> String -> Option String
groupTarget groups node = if omHasKey node groups then Some node else None

-- For each component, the latest-placed value it may reach outside itself, as
-- (rank, name), folded in the order Tarjan emits components (dependencies
-- first).  A component that reaches nothing has no entry.
latestReached : Components -> OrdMap Int -> OrdMap (Option (Int, String))
latestReached g ranks =
  let own c = latestOf ranks (lookup [] c g.members)
  fold
    (acc c =>
      omInsert
        c
        (fold
          (best d => later (later best (own d)) (lookup None d acc))
          None
          (lookup [] c g.dependencies))
        acc)
    omEmpty
    g.ids

-- The latest-placed of [names], with its rank.
latestOf : OrdMap Int -> List String -> Option (Int, String)
latestOf ranks names =
  fold (best n => later best (map (r => (r, n)) (omLookup n ranks))) None names

later : Option (Int, String) -> Option (Int, String) -> Option (Int, String)
later best None = best
later None candidate = candidate
later (Some (r1, n1)) (Some (r2, n2)) =
  if r2 > r1 then Some (r2, n2) else Some (r1, n1)

-- Untyped programs carry no rule I3, so eager reach must stay acyclic and
-- follow source order.  A refusal names the value, the value it reads too early
-- and the edit that fixes it.
untypedDefects : List CBind -> List String -> OrdMap Int -> List String
untypedDefects binds placed ranks =
  let reach = eagerReachMap binds
  filterMap
    (v =>
      let rank = lookup 0 v ranks
      match filterList (w => lookup (-1) w ranks >= rank) (lookup [] v reach)
        w :: _ => Some (untypedRefusal v w (lookup [] w reach))
        [] => None)
    placed

untypedRefusal : String -> String -> List String -> String
untypedRefusal v w reachOfW
  | v == w =
    "global init: `\{v}` reads its own value while it is initialised; make `\{v}` a function"
  | any (== v) reachOfW =
    "global init: `\{v}` and `\{w}` read each other while they are initialised; make one of them a function"
  | otherwise =
    "global init: `\{v}` reads `\{w}`, which is defined after it; move `\{w}` above `\{v}`"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CExpr" true) (mem "CallMode" true) (mem "CallSite" true) (mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CField" true) (mem "CImplEntry" false) (mem "CStmt" true) (mem "DeclFacts" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "isModuleMain" false) (mem "originModule" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "Mention" true) (mem "bindMentions" false) (mem "eagerReachMap" false) (mem "exprMentions" false) (mem "implMentions" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "isNonEmptyL" false) (mem "dedup" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "zip" false))))
(DData Public "GlobalInitPlan" () ((variant "GlobalInitPlan" (ConNamed (field "moduleOrder" (TyApp (TyCon "List") (TyCon "ModuleInit")))))) ())
(DData Public "ModuleInit" () ((variant "ModuleInit" (ConNamed (field "module" (TyCon "String")) (field "values" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "ModuleInit")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ModuleInit" ((rf "module" (PVar "$der$a0")) (rf "values" (PVar "$der$a1"))) false) (PRec "ModuleInit" ((rf "module" (PVar "$der$b0")) (rf "values" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "ModuleInit")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ModuleInit" ((rf "module" (PVar "$der$a0")) (rf "values" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ModuleInit {")) (ELit (LString " module = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", values = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Private "Components" () ((variant "Components" (ConNamed (field "ids" (TyApp (TyCon "List") (TyCon "String"))) (field "owners" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "members" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "dependencies" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "nameOf" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "nameOf" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))
(DTypeSig false "isValue" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isValue" ((PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) PWild)) PWild PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "main"))))
(DFunDef false "isValue" (PWild) (EVar "False"))
(DTypeSig false "lookup" (TyFun (TyVar "a") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyVar "a")))))
(DFunDef false "lookup" ((PVar "d") (PVar "name") (PVar "index")) (EApp (EApp (EVar "optionOr") (EVar "d")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "index"))))
(DTypeSig false "owner" (TyFun (TyCon "Components") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "owner" ((PVar "g") (PVar "name")) (EApp (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "name")) (EFieldAccess (EVar "g") "owners")))
(DTypeSig false "indexMembers" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "indexMembers" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "indexMembers" ((PCons (PList) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "indexMembers") (EVar "rest")) (EVar "acc")))
(DFunDef false "indexMembers" ((PCons (PCons (PVar "head") (PVar "tail")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "indexMembers") (EVar "rest")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "head")) (EVar "m")))) (EVar "acc")) (EBinOp "::" (EVar "head") (EVar "tail")))))
(DTypeSig false "sourceMembers" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceMembers" ((PVar "owners") (PVar "names")) (EApp (EApp (EVar "omMapValues") (EVar "reverseL")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "n")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "lookup") (EVar "n")) (EVar "n")) (EVar "owners"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EBinOp "::" (EVar "n") (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EVar "m")))) (EVar "m")))))) (EVar "omEmpty")) (EVar "names"))))
(DTypeSig false "componentDeps" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "componentDeps" ((PVar "owners") (PVar "adj") (PVar "members")) (EBlock (DoLet false false (PVar "same") (EMatch (EVar "members") (arm (PCons (PVar "n") PWild) () (EApp (EApp (EApp (EVar "lookup") (EVar "n")) (EVar "n")) (EVar "owners"))) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "targets") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "seen") (PVar "dep")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "lookup") (EVar "dep")) (EVar "dep")) (EVar "owners"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (EVar "same")) (EVar "seen") (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ELit LUnit)) (EVar "seen"))))))) (EVar "acc")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "n")) (EVar "adj"))))) (EVar "omEmpty")) (EVar "members"))) (DoExpr (EApp (EVar "omKeys") (EVar "targets")))))
(DTypeSig false "components" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Components")))))
(DFunDef false "components" ((PVar "names") (PVar "values") (PVar "adj")) (EBlock (DoLet false false (PVar "sccs") (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "adj"))) (DoLet false false (PVar "owners") (EApp (EApp (EVar "indexMembers") (EVar "sccs")) (EVar "omEmpty"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "filterMap") (ELam ((PVar "s")) (EMatch (EVar "s") (arm (PCons (PVar "n") PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PList) () (EVar "None"))))) (EVar "sccs"))) (DoExpr (ERecordCreate "Components" ((fa "ids" (EVar "ids")) (fa "owners" (EVar "owners")) (fa "members" (EApp (EApp (EVar "sourceMembers") (EVar "owners")) (EVar "values"))) (fa "dependencies" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "s")) (EMatch (EVar "s") (arm (PCons (PVar "n") PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EApp (EVar "componentDeps") (EVar "owners")) (EVar "adj")) (EVar "s"))) (EVar "m"))) (arm (PList) () (EVar "m"))))) (EVar "omEmpty")) (EVar "sccs"))))))))
(DTypeSig true "planGlobals" (TyFun (TyCon "CProgram") (TyCon "GlobalInitPlan")))
(DFunDef false "planGlobals" ((PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "facts"))) (ERecordCreate "GlobalInitPlan" ((fa "moduleOrder" (EApp (EApp (EVar "moduleOrderOf") (EVar "facts")) (EApp (EApp (EVar "map") (EVar "nameOf")) (EApp (EApp (EVar "filterList") (EVar "isValue")) (EVar "binds"))))))))
(DTypeSig true "initialisedModules" (TyFun (TyCon "GlobalInitPlan") (TyApp (TyCon "List") (TyCon "ModuleInit"))))
(DFunDef false "initialisedModules" ((PVar "plan")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "row") "values")))) (EFieldAccess (EVar "plan") "moduleOrder")))
(DTypeSig false "moduleOrderOf" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ModuleInit")))))
(DFunDef false "moduleOrderOf" ((PVar "facts") (PVar "values")) (EMatch (EFieldAccess (EVar "facts") "factInitOrder") (arm (PCon "Some" (PVar "rows")) () (EBlock (DoLet false false (PVar "present") (EApp (EApp (EVar "omFromNames") (EVar "values")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "names"))) (ERecordCreate "ModuleInit" ((fa "module" (EVar "m")) (fa "values" (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "present")))) (EVar "names"))))))) (EVar "rows"))))) (arm (PCon "None") () (EApp (EApp (EVar "sourceModules") (EVar "facts")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "unplaced") (EVar "facts")) (EVar "n"))))) (EVar "values"))))))
(DTypeSig false "sourceModules" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ModuleInit")))))
(DFunDef false "sourceModules" ((PVar "facts") (PVar "names")) (EBlock (DoLet false false (PVar "modules") (EApp (EApp (EVar "map") (EApp (EVar "originModule") (EVar "facts"))) (EVar "names"))) (DoLet false false (PVar "owners") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "mid"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "mid")) (EVar "m")))) (EVar "omEmpty")) (EApp (EApp (EVar "zip") (EVar "names")) (EVar "modules")))) (DoLet false false (PVar "grouped") (EApp (EApp (EVar "sourceMembers") (EVar "owners")) (EVar "names"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ERecordCreate "ModuleInit" ((fa "module" (EVar "m")) (fa "values" (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "m")) (EVar "grouped"))))))) (EApp (EVar "dedup") (EVar "modules"))))))
(DTypeSig false "unique" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "unique" ((PList) PWild) (EVar "True"))
(DFunDef false "unique" ((PCons (PVar "n") (PVar "ns")) (PVar "seen")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen"))) (EApp (EApp (EVar "unique") (EVar "ns")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen")))))
(DTypeSig false "malformedValue" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "malformedValue" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EMatch (EVar "clauses") (arm (PList) () (EVar "True")) (arm (PList (PCon "CClause" (PList) PWild)) () (EVar "False")) (arm PWild () (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "CClause" (PList) PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "clauses")))))
(DTypeSig false "rankNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "rankNames" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "rankNames" ((PCons (PVar "n") (PVar "ns")) (PVar "rank") (PVar "acc")) (EApp (EApp (EApp (EVar "rankNames") (EVar "ns")) (EBinOp "+" (EVar "rank") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "rank")) (EVar "acc"))))
(DTypeSig true "validateGlobalInit" (TyFun (TyCon "CProgram") (TyFun (TyCon "GlobalInitPlan") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "validateGlobalInit" ((PVar "prog") (PVar "candidate")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild) (EVar "prog")) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "nameOf")) (EVar "binds"))) (EVar "omEmpty"))) (EListLit (ELit (LString "global init: duplicate binding"))) (EIf (EApp (EApp (EVar "any") (EVar "malformedValue")) (EVar "binds")) (EListLit (ELit (LString "global init: membership"))) (EApp (EApp (EVar "validateModuleOrder") (EVar "prog")) (EFieldAccess (EVar "candidate") "moduleOrder")))))))
(DTypeSig false "validateModuleOrder" (TyFun (TyCon "CProgram") (TyFun (TyApp (TyCon "List") (TyCon "ModuleInit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "validateModuleOrder" ((PVar "prog") (PVar "order")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "facts")) (EVar "prog")) (DoLet false false (PVar "values") (EApp (EApp (EVar "map") (EVar "nameOf")) (EApp (EApp (EVar "filterList") (EVar "isValue")) (EVar "binds")))) (DoLet false false (PVar "placed") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "values"))) (EVar "order"))) (DoLet false false (PVar "ranks") (EApp (EApp (EApp (EVar "rankNames") (EVar "placed")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoLet false false (PVar "untyped") (EMatch (EFieldAccess (EVar "facts") "factInitOrder") (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "untypedDefects") (EVar "binds")) (EVar "placed")) (EVar "ranks"))))))) (DoExpr (EApp (EVar "firstDefect") (EBinOp "++" (EBinOp "++" (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "placementDefects") (EVar "facts")) (EVar "values")) (EVar "placed"))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "contiguityDefects") (EVar "facts")) (EVar "order")))) (EVar "untyped")) (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "dependencyDefects") (EVar "prog")) (EVar "placed")) (EVar "ranks")))))))))
(DTypeSig false "firstDefect" (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "firstDefect" ((PList)) (EListLit))
(DFunDef false "firstDefect" ((PCons (PVar "arm") (PVar "rest"))) (EMatch (EApp (EVar "arm") (ELit LUnit)) (arm (PList) () (EApp (EVar "firstDefect") (EVar "rest"))) (arm (PCons (PVar "defect") PWild) () (EListLit (EVar "defect")))))
(DTypeSig false "unplaced" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "unplaced" ((PVar "facts") (PVar "n")) (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "n")))
(DTypeSig false "placementDefects" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "placementDefects" ((PVar "facts") (PVar "values") (PVar "placed")) (EBlock (DoLet false false (PVar "valueSet") (EApp (EApp (EVar "omFromNames") (EVar "values")) (EVar "omEmpty"))) (DoLet false false (PVar "placedSet") (EApp (EApp (EVar "omFromNames") (EVar "placed")) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is placed twice in the module order"))))) (EApp (EApp (EVar "repeatedNames") (EVar "placed")) (EVar "omEmpty"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is placed in the module order but is not a Core value"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "valueSet"))))) (EVar "placed")))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "global init: Core value `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has no place in the module order"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "placedSet"))) (EApp (EVar "not") (EApp (EApp (EVar "unplaced") (EVar "facts")) (EVar "n")))))) (EVar "values")))))))
(DTypeSig false "repeatedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "repeatedNames" ((PList) PWild) (EListLit))
(DFunDef false "repeatedNames" ((PCons (PVar "n") (PVar "ns")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "repeatedNames") (EVar "ns")) (EVar "seen"))) (EApp (EApp (EVar "repeatedNames") (EVar "ns")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen")))))
(DTypeSig false "contiguityDefects" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "ModuleInit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "contiguityDefects" ((PVar "facts") (PVar "order")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "global init: module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` is not contiguous in the module order"))))) (EApp (EApp (EVar "repeatedNames") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "module"))) (EVar "order"))) (EVar "omEmpty"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is placed in module `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "module"))) (ELit (LString "` but declared in `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "n")))) (ELit (LString "`"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EBinOp "/=" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "n")) (EFieldAccess (EVar "row") "module")))) (EFieldAccess (EVar "row") "values"))))) (EVar "order"))))
(DTypeSig false "dependencyDefects" (TyFun (TyCon "CProgram") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dependencyDefects" ((PVar "prog") (PVar "placed") (PVar "ranks")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") (PVar "ctorArities") PWild (PVar "impls") PWild PWild) (EVar "prog")) (DoLet false false (PVar "graph") (EApp (EApp (EApp (EVar "mayReachGraph") (EVar "binds")) (EVar "impls")) (EVar "placed"))) (DoLet false false (PVar "g") (EApp (EApp (EApp (EVar "components") (EFieldAccess (EVar "graph") "nodes")) (EVar "placed")) (EFieldAccess (EVar "graph") "adj"))) (DoLet false false (PVar "latest") (EApp (EApp (EVar "latestReached") (EVar "g")) (EVar "ranks"))) (DoLet false false (PVar "ctors") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ctorArities"))) (EVar "omEmpty"))) (DoLet false false (PVar "arities") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "nameOf") (EVar "b"))) (EApp (EVar "bindArity") (EVar "b"))) (EVar "m")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "nameOf") (EVar "b"))) (EVar "b")) (EVar "m")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false true (PVar "readThrough") (ELam ((PVar "v")) (ELam ((PVar "target")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "owner") (EVar "g")) (EVar "target"))) (DoLet false false (PVar "outside") (EApp (EApp (EApp (EVar "lookup") (EVar "None")) (EVar "c")) (EVar "latest"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (EApp (EApp (EVar "owner") (EVar "g")) (EVar "v"))) (EVar "outside") (EApp (EApp (EVar "later") (EVar "outside")) (EApp (EApp (EVar "latestOf") (EVar "ranks")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EFieldAccess (EVar "g") "members")))))))))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "v")) (EBlock (DoLet false false (PVar "ran") (EMatch (EApp (EApp (EVar "omLookup") (EVar "v")) (EVar "bodies")) (arm (PCon "Some" (PCon "CBind" PWild (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild)) () (EApp (EApp (EApp (EVar "ranAtInit") (EVar "ctors")) (EVar "arities")) (EVar "body"))) (arm PWild () (EApp (EVar "CLit") (EVar "LUnit"))))) (DoLet false false (PVar "starts") (EApp (EApp (EVar "filterMap") (EFieldAccess (EVar "graph") "target")) (EApp (EVar "exprMentions") (EVar "ran")))) (DoLet false false (PVar "latestRead") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "best") (PVar "t")) (EApp (EApp (EVar "later") (EVar "best")) (EApp (EApp (EVar "readThrough") (EVar "v")) (EVar "t"))))) (EVar "None")) (EVar "starts"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "reached")) (EBlock (DoLet false false (PTuple (PVar "rank") (PVar "w")) (EVar "reached")) (DoExpr (EIf (EBinOp ">=" (EVar "rank") (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "v")) (EVar "ranks"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` may reach `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "`, which the module order places after it")))) (EVar "None")))))) (EVar "latestRead")))))) (EVar "placed")))))
(DTypeSig false "bindArity" (TyFun (TyCon "CBind") (TyCon "Int")))
(DFunDef false "bindArity" ((PCon "CBind" PWild (PCons (PCon "CClause" (PVar "pats") PWild) PWild) PWild PWild)) (EApp (EVar "length") (EVar "pats")))
(DFunDef false "bindArity" (PWild) (ELit (LInt 0)))
(DTypeSig false "ranAtInit" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "ranAtInit" ((PVar "ctors") (PVar "arities") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PCon "CLam" PWild PWild)) (EVar "stored")) (clause ((PAs "e" (PCon "CVar" (PVar "f") PWild))) (EIf (EBinOp ">" (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "f")) (EVar "arities")) (ELit (LInt 0))) (EVar "stored") (EVar "e"))) (clause ((PAs "e" (PCon "CDict" (PVar "f") (PVar "routes")))) (EIf (EBinOp ">" (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "f")) (EVar "arities")) (EApp (EVar "length") (EVar "routes"))) (EVar "stored") (EVar "e"))) (clause ((PAs "e" (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" (PVar "mode") PWild PWild)))) (EMatch (ETuple (EVar "mode") (EVar "f")) (arm (PTuple (PCon "CallPartial" PWild) PWild) () (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EVar "go")) (EVar "args")))) (arm (PTuple PWild (PCon "CVar" (PVar "c") PWild)) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "ctors")) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EVar "go")) (EVar "args"))) (EVar "e"))) (arm PWild () (EVar "e")))) (clause ((PCon "CStatic" (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EVar "go")) (EVar "es")))) (clause ((PCon "CList" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EVar "go")) (EVar "es")))) (clause ((PCon "CArray" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EVar "go")) (EVar "es")))) (clause ((PCon "CBinPrim" (PLit (LString "::")) (PVar "h") (PVar "t") PWild PWild)) (EApp (EVar "CTuple") (EListLit (EApp (EVar "go") (EVar "h")) (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "CRecord" (PVar "c") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "c")) (EApp (EApp (EVar "map") (EVar "field")) (EVar "fields")))) (clause ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EVar "CIf") (EVar "c")) (EApp (EVar "go") (EVar "t"))) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EVar "rhs")) (EApp (EVar "go") (EVar "body")))) (clause ((PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EApp (EVar "go") (EVar "body")))) (clause ((PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "mapLast") (EVar "stmt")) (EVar "stmts")))) (clause ((PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EVar "scrut")) (EApp (EApp (EVar "map") (EVar "arm")) (EVar "arms")))) (clause ((PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EApp (EApp (EVar "map") (EVar "arm")) (EVar "arms"))) (EVar "tree"))) (clause ((PVar "e")) (EVar "e"))) (lgb "stored" (clause () (EApp (EVar "CLit") (EVar "LUnit")))) (lgb "field" (clause ((PCon "CField" (PVar "name") (PVar "ordinal") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "name")) (EVar "ordinal")) (EApp (EVar "go") (EVar "e"))))) (lgb "stmt" (clause ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EVar "go") (EVar "e")))) (clause ((PVar "s")) (EVar "s"))) (lgb "arm" (clause ((PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EApp (EVar "go") (EVar "body")))) (clause ((PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "i"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EVar "guards")) (EVar "i"))))) (EApp (EVar "go") (EVar "e0"))))
(DTypeSig false "mapLast" (TyFun (TyFun (TyVar "a") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "mapLast" (PWild (PList)) (EListLit))
(DFunDef false "mapLast" ((PVar "f") (PList (PVar "x"))) (EListLit (EApp (EVar "f") (EVar "x"))))
(DFunDef false "mapLast" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "mapLast") (EVar "f")) (EVar "xs"))))
(DData Private "MayReachGraph" () ((variant "MayReachGraph" (ConNamed (field "nodes" (TyApp (TyCon "List") (TyCon "String"))) (field "adj" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "target" (TyFun (TyCon "Mention") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
(DTypeSig false "mayReachGraph" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "MayReachGraph")))))
(DFunDef false "mayReachGraph" ((PVar "binds") (PVar "impls") (PVar "roots")) (EBlock (DoLet false false (PVar "bindIndex") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "nameOf") (EVar "b"))) (EVar "b")) (EVar "m")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "e")) (ETuple (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "intToString") (EVar "i"))) (EVar "e")))) (EVar "impls"))) (DoLet false false (PVar "entryIndex") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PVar "e"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "e")) (EVar "m")))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PVar "e"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m2") (PVar "node")) (EApp (EApp (EApp (EVar "omInsert") (EVar "node")) (EBinOp "::" (EVar "key") (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "node")) (EVar "m2")))) (EVar "m2")))) (EVar "m")) (EListLit (EBinOp "++" (ELit (LString "method ")) (EApp (EVar "entryMethod") (EVar "e"))) (EBinOp "++" (ELit (LString "instance ")) (EApp (EVar "entryKey") (EVar "e"))))))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false true (PVar "target") (ELam ((PVar "mention")) (EApp (EApp (EApp (EVar "mentionTarget") (EVar "bindIndex")) (EVar "groups")) (EVar "mention")))) (DoLet false true (PVar "targets") (ELam ((PVar "mentions")) (EApp (EApp (EVar "filterMap") (EVar "target")) (EVar "mentions")))) (DoLet false true (PVar "successors") (ELam ((PVar "node")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "bindIndex")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "targets") (EApp (EVar "bindMentions") (EVar "b")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "entryIndex")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "targets") (EApp (EVar "implMentions") (EVar "e")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "node")) (EVar "groups")))))))) (DoLet false false (PTuple (PVar "nodes") (PVar "adj")) (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EVar "roots")) (EVar "omEmpty")) (EListLit))) (DoExpr (ERecordCreate "MayReachGraph" ((fa "nodes" (EVar "nodes")) (fa "adj" (EVar "adj")) (fa "target" (EVar "target")))))))
(DTypeSig false "reachFrom" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "reachFrom" (PWild (PList) (PVar "adj") (PVar "seen")) (ETuple (EApp (EVar "reverseL") (EVar "seen")) (EVar "adj")))
(DFunDef false "reachFrom" ((PVar "successors") (PCons (PVar "n") (PVar "todo")) (PVar "adj") (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "adj")) (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EVar "todo")) (EVar "adj")) (EVar "seen")) (EBlock (DoLet false false (PVar "out") (EApp (EVar "successors") (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EBinOp "++" (EVar "out") (EVar "todo"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "out")) (EVar "adj"))) (EBinOp "::" (EVar "n") (EVar "seen")))))))
(DTypeSig false "mentionTarget" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Mention") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "mentionTarget" ((PVar "bindSet") PWild (PCon "MentionName" (PVar "x"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bindSet")) (EApp (EVar "Some") (EVar "x")) (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (EVar "preludeModuleId")) (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "mangled")) (EVar "bindSet")) (EApp (EVar "Some") (EVar "mangled")) (EVar "None"))))))
(DFunDef false "mentionTarget" (PWild (PVar "groups") (PCon "MentionInstance" (PVar "key"))) (EApp (EApp (EVar "groupTarget") (EVar "groups")) (EBinOp "++" (ELit (LString "instance ")) (EVar "key"))))
(DFunDef false "mentionTarget" (PWild (PVar "groups") (PCon "MentionMethod" (PVar "m"))) (EApp (EApp (EVar "groupTarget") (EVar "groups")) (EBinOp "++" (ELit (LString "method ")) (EVar "m"))))
(DTypeSig false "groupTarget" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "groupTarget" ((PVar "groups") (PVar "node")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "node")) (EVar "groups")) (EApp (EVar "Some") (EVar "node")) (EVar "None")))
(DTypeSig false "latestReached" (TyFun (TyCon "Components") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))))
(DFunDef false "latestReached" ((PVar "g") (PVar "ranks")) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "c")) (EApp (EApp (EVar "latestOf") (EVar "ranks")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EFieldAccess (EVar "g") "members"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "best") (PVar "d")) (EApp (EApp (EVar "later") (EApp (EApp (EVar "later") (EVar "best")) (EApp (EVar "own") (EVar "d")))) (EApp (EApp (EApp (EVar "lookup") (EVar "None")) (EVar "d")) (EVar "acc"))))) (EVar "None")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EFieldAccess (EVar "g") "dependencies")))) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "ids")))))
(DTypeSig false "latestOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "latestOf" ((PVar "ranks") (PVar "names")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "best") (PVar "n")) (EApp (EApp (EVar "later") (EVar "best")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EVar "r") (EVar "n")))) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "ranks")))))) (EVar "None")) (EVar "names")))
(DTypeSig false "later" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "later" ((PVar "best") (PCon "None")) (EVar "best"))
(DFunDef false "later" ((PCon "None") (PVar "candidate")) (EVar "candidate"))
(DFunDef false "later" ((PCon "Some" (PTuple (PVar "r1") (PVar "n1"))) (PCon "Some" (PTuple (PVar "r2") (PVar "n2")))) (EIf (EBinOp ">" (EVar "r2") (EVar "r1")) (EApp (EVar "Some") (ETuple (EVar "r2") (EVar "n2"))) (EApp (EVar "Some") (ETuple (EVar "r1") (EVar "n1")))))
(DTypeSig false "untypedDefects" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "untypedDefects" ((PVar "binds") (PVar "placed") (PVar "ranks")) (EBlock (DoLet false false (PVar "reach") (EApp (EVar "eagerReachMap") (EVar "binds"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "v")) (EBlock (DoLet false false (PVar "rank") (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "v")) (EVar "ranks"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "w")) (EBinOp ">=" (EApp (EApp (EApp (EVar "lookup") (EUnOp "-" (ELit (LInt 1)))) (EVar "w")) (EVar "ranks")) (EVar "rank")))) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "v")) (EVar "reach"))) (arm (PCons (PVar "w") PWild) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "untypedRefusal") (EVar "v")) (EVar "w")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "w")) (EVar "reach"))))) (arm (PList) () (EVar "None"))))))) (EVar "placed")))))
(DTypeSig false "untypedRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "untypedRefusal" ((PVar "v") (PVar "w") (PVar "reachOfW")) (EIf (EBinOp "==" (EVar "v") (EVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` reads its own value while it is initialised; make `"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` a function"))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "v")))) (EVar "reachOfW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "` read each other while they are initialised; make one of them a function"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` reads `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "`, which is defined after it; move `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "` above `"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CExpr" true) (mem "CallMode" true) (mem "CallSite" true) (mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CField" true) (mem "CImplEntry" false) (mem "CStmt" true) (mem "DeclFacts" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "isModuleMain" false) (mem "originModule" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "Mention" true) (mem "bindMentions" false) (mem "eagerReachMap" false) (mem "exprMentions" false) (mem "implMentions" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "isNonEmptyL" false) (mem "dedup" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "zip" false))))
(DData Public "GlobalInitPlan" () ((variant "GlobalInitPlan" (ConNamed (field "moduleOrder" (TyApp (TyCon "List") (TyCon "ModuleInit")))))) ())
(DData Public "ModuleInit" () ((variant "ModuleInit" (ConNamed (field "module" (TyCon "String")) (field "values" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "ModuleInit")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ModuleInit" ((rf "module" (PVar "$der$a0")) (rf "values" (PVar "$der$a1"))) false) (PRec "ModuleInit" ((rf "module" (PVar "$der$b0")) (rf "values" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "ModuleInit")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ModuleInit" ((rf "module" (PVar "$der$a0")) (rf "values" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ModuleInit {")) (ELit (LString " module = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", values = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Private "Components" () ((variant "Components" (ConNamed (field "ids" (TyApp (TyCon "List") (TyCon "String"))) (field "owners" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "members" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "dependencies" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "nameOf" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "nameOf" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))
(DTypeSig false "isValue" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isValue" ((PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) PWild)) PWild PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "main"))))
(DFunDef false "isValue" (PWild) (EVar "False"))
(DTypeSig false "lookup" (TyFun (TyVar "a") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyVar "a")))))
(DFunDef false "lookup" ((PVar "d") (PVar "name") (PVar "index")) (EApp (EApp (EVar "optionOr") (EVar "d")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EMethodRef "index"))))
(DTypeSig false "owner" (TyFun (TyCon "Components") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "owner" ((PVar "g") (PVar "name")) (EApp (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "name")) (EFieldAccess (EVar "g") "owners")))
(DTypeSig false "indexMembers" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "indexMembers" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "indexMembers" ((PCons (PList) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "indexMembers") (EVar "rest")) (EVar "acc")))
(DFunDef false "indexMembers" ((PCons (PCons (PVar "head") (PVar "tail")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "indexMembers") (EVar "rest")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "head")) (EVar "m")))) (EVar "acc")) (EBinOp "::" (EVar "head") (EVar "tail")))))
(DTypeSig false "sourceMembers" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceMembers" ((PVar "owners") (PVar "names")) (EApp (EApp (EVar "omMapValues") (EVar "reverseL")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "n")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "lookup") (EVar "n")) (EVar "n")) (EVar "owners"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EBinOp "::" (EVar "n") (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EVar "m")))) (EVar "m")))))) (EVar "omEmpty")) (EVar "names"))))
(DTypeSig false "componentDeps" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "componentDeps" ((PVar "owners") (PVar "adj") (PVar "members")) (EBlock (DoLet false false (PVar "same") (EMatch (EVar "members") (arm (PCons (PVar "n") PWild) () (EApp (EApp (EApp (EVar "lookup") (EVar "n")) (EVar "n")) (EVar "owners"))) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "targets") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "seen") (PVar "dep")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "lookup") (EVar "dep")) (EVar "dep")) (EVar "owners"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (EVar "same")) (EVar "seen") (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ELit LUnit)) (EVar "seen"))))))) (EVar "acc")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "n")) (EVar "adj"))))) (EVar "omEmpty")) (EVar "members"))) (DoExpr (EApp (EVar "omKeys") (EVar "targets")))))
(DTypeSig false "components" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Components")))))
(DFunDef false "components" ((PVar "names") (PVar "values") (PVar "adj")) (EBlock (DoLet false false (PVar "sccs") (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "adj"))) (DoLet false false (PVar "owners") (EApp (EApp (EVar "indexMembers") (EVar "sccs")) (EVar "omEmpty"))) (DoLet false false (PVar "ids") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EMatch (EVar "s") (arm (PCons (PVar "n") PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PList) () (EVar "None"))))) (EVar "sccs"))) (DoExpr (ERecordCreate "Components" ((fa "ids" (EVar "ids")) (fa "owners" (EVar "owners")) (fa "members" (EApp (EApp (EVar "sourceMembers") (EVar "owners")) (EVar "values"))) (fa "dependencies" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "s")) (EMatch (EVar "s") (arm (PCons (PVar "n") PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EApp (EVar "componentDeps") (EVar "owners")) (EVar "adj")) (EVar "s"))) (EVar "m"))) (arm (PList) () (EVar "m"))))) (EVar "omEmpty")) (EVar "sccs"))))))))
(DTypeSig true "planGlobals" (TyFun (TyCon "CProgram") (TyCon "GlobalInitPlan")))
(DFunDef false "planGlobals" ((PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "facts"))) (ERecordCreate "GlobalInitPlan" ((fa "moduleOrder" (EApp (EApp (EVar "moduleOrderOf") (EVar "facts")) (EApp (EApp (EMethodRef "map") (EVar "nameOf")) (EApp (EApp (EVar "filterList") (EVar "isValue")) (EVar "binds"))))))))
(DTypeSig true "initialisedModules" (TyFun (TyCon "GlobalInitPlan") (TyApp (TyCon "List") (TyCon "ModuleInit"))))
(DFunDef false "initialisedModules" ((PVar "plan")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "row") "values")))) (EFieldAccess (EVar "plan") "moduleOrder")))
(DTypeSig false "moduleOrderOf" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ModuleInit")))))
(DFunDef false "moduleOrderOf" ((PVar "facts") (PVar "values")) (EMatch (EFieldAccess (EVar "facts") "factInitOrder") (arm (PCon "Some" (PVar "rows")) () (EBlock (DoLet false false (PVar "present") (EApp (EApp (EVar "omFromNames") (EVar "values")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "names"))) (ERecordCreate "ModuleInit" ((fa "module" (EVar "m")) (fa "values" (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "present")))) (EVar "names"))))))) (EVar "rows"))))) (arm (PCon "None") () (EApp (EApp (EVar "sourceModules") (EVar "facts")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "unplaced") (EVar "facts")) (EVar "n"))))) (EVar "values"))))))
(DTypeSig false "sourceModules" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ModuleInit")))))
(DFunDef false "sourceModules" ((PVar "facts") (PVar "names")) (EBlock (DoLet false false (PVar "modules") (EApp (EApp (EMethodRef "map") (EApp (EVar "originModule") (EVar "facts"))) (EVar "names"))) (DoLet false false (PVar "owners") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "mid"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "mid")) (EVar "m")))) (EVar "omEmpty")) (EApp (EApp (EVar "zip") (EVar "names")) (EVar "modules")))) (DoLet false false (PVar "grouped") (EApp (EApp (EVar "sourceMembers") (EVar "owners")) (EVar "names"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ERecordCreate "ModuleInit" ((fa "module" (EVar "m")) (fa "values" (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "m")) (EVar "grouped"))))))) (EApp (EVar "dedup") (EVar "modules"))))))
(DTypeSig false "unique" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "unique" ((PList) PWild) (EVar "True"))
(DFunDef false "unique" ((PCons (PVar "n") (PVar "ns")) (PVar "seen")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen"))) (EApp (EApp (EVar "unique") (EVar "ns")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen")))))
(DTypeSig false "malformedValue" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "malformedValue" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EMatch (EVar "clauses") (arm (PList) () (EVar "True")) (arm (PList (PCon "CClause" (PList) PWild)) () (EVar "False")) (arm PWild () (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "CClause" (PList) PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "clauses")))))
(DTypeSig false "rankNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "rankNames" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "rankNames" ((PCons (PVar "n") (PVar "ns")) (PVar "rank") (PVar "acc")) (EApp (EApp (EApp (EVar "rankNames") (EVar "ns")) (EBinOp "+" (EVar "rank") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "rank")) (EVar "acc"))))
(DTypeSig true "validateGlobalInit" (TyFun (TyCon "CProgram") (TyFun (TyCon "GlobalInitPlan") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "validateGlobalInit" ((PVar "prog") (PVar "candidate")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild) (EVar "prog")) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "nameOf")) (EVar "binds"))) (EVar "omEmpty"))) (EListLit (ELit (LString "global init: duplicate binding"))) (EIf (EApp (EApp (EDictApp "any") (EVar "malformedValue")) (EVar "binds")) (EListLit (ELit (LString "global init: membership"))) (EApp (EApp (EVar "validateModuleOrder") (EVar "prog")) (EFieldAccess (EVar "candidate") "moduleOrder")))))))
(DTypeSig false "validateModuleOrder" (TyFun (TyCon "CProgram") (TyFun (TyApp (TyCon "List") (TyCon "ModuleInit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "validateModuleOrder" ((PVar "prog") (PVar "order")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "facts")) (EVar "prog")) (DoLet false false (PVar "values") (EApp (EApp (EMethodRef "map") (EVar "nameOf")) (EApp (EApp (EVar "filterList") (EVar "isValue")) (EVar "binds")))) (DoLet false false (PVar "placed") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "values"))) (EVar "order"))) (DoLet false false (PVar "ranks") (EApp (EApp (EApp (EVar "rankNames") (EVar "placed")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoLet false false (PVar "untyped") (EMatch (EFieldAccess (EVar "facts") "factInitOrder") (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "untypedDefects") (EVar "binds")) (EVar "placed")) (EVar "ranks"))))))) (DoExpr (EApp (EVar "firstDefect") (EBinOp "++" (EBinOp "++" (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "placementDefects") (EVar "facts")) (EVar "values")) (EVar "placed"))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "contiguityDefects") (EVar "facts")) (EVar "order")))) (EVar "untyped")) (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "dependencyDefects") (EVar "prog")) (EVar "placed")) (EVar "ranks")))))))))
(DTypeSig false "firstDefect" (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "firstDefect" ((PList)) (EListLit))
(DFunDef false "firstDefect" ((PCons (PVar "arm") (PVar "rest"))) (EMatch (EApp (EVar "arm") (ELit LUnit)) (arm (PList) () (EApp (EVar "firstDefect") (EVar "rest"))) (arm (PCons (PVar "defect") PWild) () (EListLit (EVar "defect")))))
(DTypeSig false "unplaced" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "unplaced" ((PVar "facts") (PVar "n")) (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "n")))
(DTypeSig false "placementDefects" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "placementDefects" ((PVar "facts") (PVar "values") (PVar "placed")) (EBlock (DoLet false false (PVar "valueSet") (EApp (EApp (EVar "omFromNames") (EVar "values")) (EVar "omEmpty"))) (DoLet false false (PVar "placedSet") (EApp (EApp (EVar "omFromNames") (EVar "placed")) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is placed twice in the module order"))))) (EApp (EApp (EVar "repeatedNames") (EVar "placed")) (EVar "omEmpty"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is placed in the module order but is not a Core value"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "valueSet"))))) (EVar "placed")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "global init: Core value `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has no place in the module order"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "placedSet"))) (EApp (EVar "not") (EApp (EApp (EVar "unplaced") (EVar "facts")) (EVar "n")))))) (EVar "values")))))))
(DTypeSig false "repeatedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "repeatedNames" ((PList) PWild) (EListLit))
(DFunDef false "repeatedNames" ((PCons (PVar "n") (PVar "ns")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "repeatedNames") (EVar "ns")) (EVar "seen"))) (EApp (EApp (EVar "repeatedNames") (EVar "ns")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen")))))
(DTypeSig false "contiguityDefects" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "ModuleInit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "contiguityDefects" ((PVar "facts") (PVar "order")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "global init: module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` is not contiguous in the module order"))))) (EApp (EApp (EVar "repeatedNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "module"))) (EVar "order"))) (EVar "omEmpty"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is placed in module `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "module"))) (ELit (LString "` but declared in `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "n")))) (ELit (LString "`"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EBinOp "/=" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "n")) (EFieldAccess (EVar "row") "module")))) (EFieldAccess (EVar "row") "values"))))) (EVar "order"))))
(DTypeSig false "dependencyDefects" (TyFun (TyCon "CProgram") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dependencyDefects" ((PVar "prog") (PVar "placed") (PVar "ranks")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") (PVar "ctorArities") PWild (PVar "impls") PWild PWild) (EVar "prog")) (DoLet false false (PVar "graph") (EApp (EApp (EApp (EVar "mayReachGraph") (EVar "binds")) (EVar "impls")) (EVar "placed"))) (DoLet false false (PVar "g") (EApp (EApp (EApp (EVar "components") (EFieldAccess (EVar "graph") "nodes")) (EVar "placed")) (EFieldAccess (EVar "graph") "adj"))) (DoLet false false (PVar "latest") (EApp (EApp (EVar "latestReached") (EVar "g")) (EVar "ranks"))) (DoLet false false (PVar "ctors") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ctorArities"))) (EVar "omEmpty"))) (DoLet false false (PVar "arities") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "nameOf") (EVar "b"))) (EApp (EVar "bindArity") (EVar "b"))) (EVar "m")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "nameOf") (EVar "b"))) (EVar "b")) (EVar "m")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false true (PVar "readThrough") (ELam ((PVar "v")) (ELam ((PVar "target")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "owner") (EVar "g")) (EVar "target"))) (DoLet false false (PVar "outside") (EApp (EApp (EApp (EVar "lookup") (EVar "None")) (EVar "c")) (EVar "latest"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (EApp (EApp (EVar "owner") (EVar "g")) (EVar "v"))) (EVar "outside") (EApp (EApp (EVar "later") (EVar "outside")) (EApp (EApp (EVar "latestOf") (EVar "ranks")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EFieldAccess (EVar "g") "members")))))))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "v")) (EBlock (DoLet false false (PVar "ran") (EMatch (EApp (EApp (EVar "omLookup") (EVar "v")) (EVar "bodies")) (arm (PCon "Some" (PCon "CBind" PWild (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild)) () (EApp (EApp (EApp (EVar "ranAtInit") (EVar "ctors")) (EVar "arities")) (EVar "body"))) (arm PWild () (EApp (EVar "CLit") (EVar "LUnit"))))) (DoLet false false (PVar "starts") (EApp (EApp (EMethodRef "filterMap") (EFieldAccess (EVar "graph") "target")) (EApp (EVar "exprMentions") (EVar "ran")))) (DoLet false false (PVar "latestRead") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "best") (PVar "t")) (EApp (EApp (EVar "later") (EVar "best")) (EApp (EApp (EVar "readThrough") (EVar "v")) (EVar "t"))))) (EVar "None")) (EVar "starts"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "reached")) (EBlock (DoLet false false (PTuple (PVar "rank") (PVar "w")) (EVar "reached")) (DoExpr (EIf (EBinOp ">=" (EVar "rank") (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "v")) (EVar "ranks"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` may reach `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "`, which the module order places after it")))) (EVar "None")))))) (EVar "latestRead")))))) (EVar "placed")))))
(DTypeSig false "bindArity" (TyFun (TyCon "CBind") (TyCon "Int")))
(DFunDef false "bindArity" ((PCon "CBind" PWild (PCons (PCon "CClause" (PVar "pats") PWild) PWild) PWild PWild)) (EApp (EMethodRef "length") (EVar "pats")))
(DFunDef false "bindArity" (PWild) (ELit (LInt 0)))
(DTypeSig false "ranAtInit" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "ranAtInit" ((PVar "ctors") (PVar "arities") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PCon "CLam" PWild PWild)) (EVar "stored")) (clause ((PAs "e" (PCon "CVar" (PVar "f") PWild))) (EIf (EBinOp ">" (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "f")) (EVar "arities")) (ELit (LInt 0))) (EVar "stored") (EVar "e"))) (clause ((PAs "e" (PCon "CDict" (PVar "f") (PVar "routes")))) (EIf (EBinOp ">" (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "f")) (EVar "arities")) (EApp (EMethodRef "length") (EVar "routes"))) (EVar "stored") (EVar "e"))) (clause ((PAs "e" (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" (PVar "mode") PWild PWild)))) (EMatch (ETuple (EVar "mode") (EVar "f")) (arm (PTuple (PCon "CallPartial" PWild) PWild) () (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "args")))) (arm (PTuple PWild (PCon "CVar" (PVar "c") PWild)) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "ctors")) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "args"))) (EVar "e"))) (arm PWild () (EVar "e")))) (clause ((PCon "CStatic" (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "es")))) (clause ((PCon "CList" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "es")))) (clause ((PCon "CArray" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "es")))) (clause ((PCon "CBinPrim" (PLit (LString "::")) (PVar "h") (PVar "t") PWild PWild)) (EApp (EVar "CTuple") (EListLit (EApp (EVar "go") (EVar "h")) (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "CRecord" (PVar "c") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "c")) (EApp (EApp (EMethodRef "map") (EVar "field")) (EVar "fields")))) (clause ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EVar "CIf") (EVar "c")) (EApp (EVar "go") (EVar "t"))) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EVar "rhs")) (EApp (EVar "go") (EVar "body")))) (clause ((PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EApp (EVar "go") (EVar "body")))) (clause ((PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "mapLast") (EVar "stmt")) (EVar "stmts")))) (clause ((PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EVar "scrut")) (EApp (EApp (EMethodRef "map") (EVar "arm")) (EVar "arms")))) (clause ((PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EApp (EApp (EMethodRef "map") (EVar "arm")) (EVar "arms"))) (EVar "tree"))) (clause ((PVar "e")) (EVar "e"))) (lgb "stored" (clause () (EApp (EVar "CLit") (EVar "LUnit")))) (lgb "field" (clause ((PCon "CField" (PVar "name") (PVar "ordinal") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "name")) (EVar "ordinal")) (EApp (EVar "go") (EVar "e"))))) (lgb "stmt" (clause ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EVar "go") (EVar "e")))) (clause ((PVar "s")) (EVar "s"))) (lgb "arm" (clause ((PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EApp (EVar "go") (EVar "body")))) (clause ((PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "i"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EVar "guards")) (EVar "i"))))) (EApp (EVar "go") (EVar "e0"))))
(DTypeSig false "mapLast" (TyFun (TyFun (TyVar "a") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "mapLast" (PWild (PList)) (EListLit))
(DFunDef false "mapLast" ((PVar "f") (PList (PVar "x"))) (EListLit (EApp (EVar "f") (EVar "x"))))
(DFunDef false "mapLast" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "mapLast") (EVar "f")) (EVar "xs"))))
(DData Private "MayReachGraph" () ((variant "MayReachGraph" (ConNamed (field "nodes" (TyApp (TyCon "List") (TyCon "String"))) (field "adj" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "target" (TyFun (TyCon "Mention") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
(DTypeSig false "mayReachGraph" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "MayReachGraph")))))
(DFunDef false "mayReachGraph" ((PVar "binds") (PVar "impls") (PVar "roots")) (EBlock (DoLet false false (PVar "bindIndex") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "nameOf") (EVar "b"))) (EVar "b")) (EVar "m")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "e")) (ETuple (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "intToString") (EVar "i"))) (EVar "e")))) (EVar "impls"))) (DoLet false false (PVar "entryIndex") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PVar "e"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "e")) (EVar "m")))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PVar "e"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m2") (PVar "node")) (EApp (EApp (EApp (EVar "omInsert") (EVar "node")) (EBinOp "::" (EVar "key") (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "node")) (EVar "m2")))) (EVar "m2")))) (EVar "m")) (EListLit (EBinOp "++" (ELit (LString "method ")) (EApp (EVar "entryMethod") (EVar "e"))) (EBinOp "++" (ELit (LString "instance ")) (EApp (EVar "entryKey") (EVar "e"))))))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false true (PVar "target") (ELam ((PVar "mention")) (EApp (EApp (EApp (EVar "mentionTarget") (EVar "bindIndex")) (EVar "groups")) (EVar "mention")))) (DoLet false true (PVar "targets") (ELam ((PVar "mentions")) (EApp (EApp (EMethodRef "filterMap") (EVar "target")) (EVar "mentions")))) (DoLet false true (PVar "successors") (ELam ((PVar "node")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "bindIndex")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "targets") (EApp (EVar "bindMentions") (EVar "b")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "entryIndex")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "targets") (EApp (EVar "implMentions") (EVar "e")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "node")) (EVar "groups")))))))) (DoLet false false (PTuple (PVar "nodes") (PVar "adj")) (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EVar "roots")) (EVar "omEmpty")) (EListLit))) (DoExpr (ERecordCreate "MayReachGraph" ((fa "nodes" (EVar "nodes")) (fa "adj" (EVar "adj")) (fa "target" (EVar "target")))))))
(DTypeSig false "reachFrom" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "reachFrom" (PWild (PList) (PVar "adj") (PVar "seen")) (ETuple (EApp (EVar "reverseL") (EVar "seen")) (EVar "adj")))
(DFunDef false "reachFrom" ((PVar "successors") (PCons (PVar "n") (PVar "todo")) (PVar "adj") (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "adj")) (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EVar "todo")) (EVar "adj")) (EVar "seen")) (EBlock (DoLet false false (PVar "out") (EApp (EVar "successors") (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EBinOp "++" (EVar "out") (EVar "todo"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "out")) (EVar "adj"))) (EBinOp "::" (EVar "n") (EVar "seen")))))))
(DTypeSig false "mentionTarget" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Mention") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "mentionTarget" ((PVar "bindSet") PWild (PCon "MentionName" (PVar "x"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bindSet")) (EApp (EVar "Some") (EVar "x")) (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (EVar "preludeModuleId")) (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "mangled")) (EVar "bindSet")) (EApp (EVar "Some") (EVar "mangled")) (EVar "None"))))))
(DFunDef false "mentionTarget" (PWild (PVar "groups") (PCon "MentionInstance" (PVar "key"))) (EApp (EApp (EVar "groupTarget") (EVar "groups")) (EBinOp "++" (ELit (LString "instance ")) (EVar "key"))))
(DFunDef false "mentionTarget" (PWild (PVar "groups") (PCon "MentionMethod" (PVar "m"))) (EApp (EApp (EVar "groupTarget") (EVar "groups")) (EBinOp "++" (ELit (LString "method ")) (EVar "m"))))
(DTypeSig false "groupTarget" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "groupTarget" ((PVar "groups") (PVar "node")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "node")) (EVar "groups")) (EApp (EVar "Some") (EVar "node")) (EVar "None")))
(DTypeSig false "latestReached" (TyFun (TyCon "Components") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))))
(DFunDef false "latestReached" ((PVar "g") (PVar "ranks")) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "c")) (EApp (EApp (EVar "latestOf") (EVar "ranks")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EFieldAccess (EVar "g") "members"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "best") (PVar "d")) (EApp (EApp (EVar "later") (EApp (EApp (EVar "later") (EVar "best")) (EApp (EVar "own") (EVar "d")))) (EApp (EApp (EApp (EVar "lookup") (EVar "None")) (EVar "d")) (EVar "acc"))))) (EVar "None")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EFieldAccess (EVar "g") "dependencies")))) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "ids")))))
(DTypeSig false "latestOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "latestOf" ((PVar "ranks") (PVar "names")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "best") (PVar "n")) (EApp (EApp (EVar "later") (EVar "best")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EVar "r") (EVar "n")))) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "ranks")))))) (EVar "None")) (EVar "names")))
(DTypeSig false "later" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "later" ((PVar "best") (PCon "None")) (EVar "best"))
(DFunDef false "later" ((PCon "None") (PVar "candidate")) (EVar "candidate"))
(DFunDef false "later" ((PCon "Some" (PTuple (PVar "r1") (PVar "n1"))) (PCon "Some" (PTuple (PVar "r2") (PVar "n2")))) (EIf (EBinOp ">" (EVar "r2") (EVar "r1")) (EApp (EVar "Some") (ETuple (EVar "r2") (EVar "n2"))) (EApp (EVar "Some") (ETuple (EVar "r1") (EVar "n1")))))
(DTypeSig false "untypedDefects" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "untypedDefects" ((PVar "binds") (PVar "placed") (PVar "ranks")) (EBlock (DoLet false false (PVar "reach") (EApp (EVar "eagerReachMap") (EVar "binds"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "v")) (EBlock (DoLet false false (PVar "rank") (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "v")) (EVar "ranks"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "w")) (EBinOp ">=" (EApp (EApp (EApp (EVar "lookup") (EUnOp "-" (ELit (LInt 1)))) (EVar "w")) (EVar "ranks")) (EVar "rank")))) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "v")) (EVar "reach"))) (arm (PCons (PVar "w") PWild) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "untypedRefusal") (EVar "v")) (EVar "w")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "w")) (EVar "reach"))))) (arm (PList) () (EVar "None"))))))) (EVar "placed")))))
(DTypeSig false "untypedRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "untypedRefusal" ((PVar "v") (PVar "w") (PVar "reachOfW")) (EIf (EBinOp "==" (EVar "v") (EVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` reads its own value while it is initialised; make `"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` a function"))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "v")))) (EVar "reachOfW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "` read each other while they are initialised; make one of them a function"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` reads `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "`, which is defined after it; move `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "` above `"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
