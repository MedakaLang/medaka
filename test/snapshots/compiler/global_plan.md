# META
source_lines=395
stages=DESUGAR,MARK
# SOURCE
import ir.core_ir.{
  CProgram(..),
  CBind(..),
  CClause(..),
  CImplEntry(..),
  DeclFacts,
  isModuleMain,
  originModule,
}
import backend.emit_support.{
  Mention(..),
  bindMentions,
  eagerReachMap,
  implMentions,
}
import support.scc.{tarjanSCCs}
import support.symbol_encoding.{encodePair}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omLookup, omHasKey, omFromNames, omKeys,
  omMapValues
}
import support.util.{reverseL, filterList, isNonEmptyL}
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
    (firstOccurrences modules omEmpty)

firstOccurrences : List String -> OrdMap Unit -> List String
firstOccurrences [] _ = []
firstOccurrences (n :: ns) seen =
  if omHasKey n seen then
    firstOccurrences ns seen
  else
    n :: firstOccurrences ns (omInsert n () seen)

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
  let (CProgram binds _ _ impls _ facts) = prog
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
      ++ [() => dependencyDefects binds impls placed ranks])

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

-- Dependency: a value that [v] may reach and that lies outside [v]'s may-reach
-- component precedes [v].  Within a component the typechecker's rule I3 keeps
-- every initialiser from reading a member, so any order there is safe.  Eager
-- reach is not enough here: it follows an under-saturated application into its
-- callee as if it ran.
dependencyDefects : List CBind ->
  List CImplEntry ->
  List String ->
  OrdMap Int ->
  List String
dependencyDefects binds impls placed ranks =
  let graph = mayReachGraph binds impls placed
  let g = components graph.nodes placed graph.adj
  let latest = latestReached g ranks
  filterMap
    (v =>
      let (rank, w) = lookup (-1, "") (owner g v) latest
      if rank >= lookup 0 v ranks then
        Some
          "global init: `\{v}` may reach `\{w}`, which the module order places after it"
      else
        None)
    placed

data MayReachGraph = MayReachGraph {
  nodes : List String,
  adj : OrdMap (List String),
}

-- The graph of what [roots] may reach: one node per top-level bind, per impl
-- entry and per method.  A method mention reaches the method's node, and the
-- method's node every impl entry of that method, so a mention costs one edge.
-- Impl entry and method node names hold a space, which no bind name can.  A
-- component holding a reached node is reached whole, so the components of this
-- subgraph are those of the whole program.
mayReachGraph : List CBind -> List CImplEntry -> List String -> MayReachGraph
mayReachGraph binds impls roots =
  let bindIndex = fold (m b => omInsert (nameOf b) b m) omEmpty binds
  let entries = mapWithIndex (i e => ("impl " ++ intToString i, e)) impls
  let entryIndex = fold (m (key, e) => omInsert key e m) omEmpty entries
  let methods =
    fold
      (m (key, CImplEntry method _ _ _) =>
        let node = "method " ++ method
        omInsert node (key :: lookup [] node m) m)
      omEmpty
      entries
  let targets mentions = filterMap (mentionTarget bindIndex methods) mentions
  let successors node = match omLookup node bindIndex
    Some b => targets (bindMentions b)
    None => match omLookup node entryIndex
      Some e => targets (implMentions e)
      None => lookup [] node methods
  reachFrom successors roots omEmpty []

reachFrom : (String -> List String) ->
  List String ->
  OrdMap (List String) ->
  List String ->
  MayReachGraph
reachFrom _ [] adj seen = MayReachGraph { nodes = reverseL seen, adj = adj }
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
    let mangled = encodePair "core" x
    if omHasKey mangled bindSet then Some mangled else None
mentionTarget _ methods (MentionMethod m) =
  let node = "method " ++ m
  if omHasKey node methods then Some node else None

-- For each component, the latest-placed value it may reach outside itself, as
-- (rank, name), folded in the order Tarjan emits components (dependencies
-- first).
latestReached : Components -> OrdMap Int -> OrdMap (Int, String)
latestReached g ranks =
  let own c =
    fold
      (best n => later best (lookup (-1) n ranks, n))
      (-1, "")
      (lookup [] c g.members)
  fold
    (acc c =>
      omInsert
        c
        (fold
          (best d => later (later best (own d)) (lookup (-1, "") d acc))
          (-1, "")
          (lookup [] c g.dependencies))
        acc)
    omEmpty
    g.ids

later : (Int, String) -> (Int, String) -> (Int, String)
later (r1, n1) (r2, n2) = if r2 > r1 then (r2, n2) else (r1, n1)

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
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "DeclFacts" false) (mem "isModuleMain" false) (mem "originModule" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "Mention" true) (mem "bindMentions" false) (mem "eagerReachMap" false) (mem "implMentions" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "zip" false))))
(DData Public "GlobalInitPlan" () ((variant "GlobalInitPlan" (ConNamed (field "moduleOrder" (TyApp (TyCon "List") (TyCon "ModuleInit")))))) ())
(DData Public "ModuleInit" () ((variant "ModuleInit" (ConNamed (field "module" (TyCon "String")) (field "values" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "ModuleInit")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "ModuleInit" ((rf "module" (PVar "__a0")) (rf "values" (PVar "__a1"))) false) (PRec "ModuleInit" ((rf "module" (PVar "__b0")) (rf "values" (PVar "__b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))))))))
(DImpl true "Debug" ((TyCon "ModuleInit")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "ModuleInit" ((rf "module" (PVar "__a0")) (rf "values" (PVar "__a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ModuleInit {")) (ELit (LString " module = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", values = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString " }"))))))))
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
(DFunDef false "sourceModules" ((PVar "facts") (PVar "names")) (EBlock (DoLet false false (PVar "modules") (EApp (EApp (EVar "map") (EApp (EVar "originModule") (EVar "facts"))) (EVar "names"))) (DoLet false false (PVar "owners") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "mid"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "mid")) (EVar "m")))) (EVar "omEmpty")) (EApp (EApp (EVar "zip") (EVar "names")) (EVar "modules")))) (DoLet false false (PVar "grouped") (EApp (EApp (EVar "sourceMembers") (EVar "owners")) (EVar "names"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ERecordCreate "ModuleInit" ((fa "module" (EVar "m")) (fa "values" (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "m")) (EVar "grouped"))))))) (EApp (EApp (EVar "firstOccurrences") (EVar "modules")) (EVar "omEmpty"))))))
(DTypeSig false "firstOccurrences" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "firstOccurrences" ((PList) PWild) (EListLit))
(DFunDef false "firstOccurrences" ((PCons (PVar "n") (PVar "ns")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EApp (EApp (EVar "firstOccurrences") (EVar "ns")) (EVar "seen")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "firstOccurrences") (EVar "ns")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))))))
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
(DFunDef false "validateModuleOrder" ((PVar "prog") (PVar "order")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")) (EVar "prog")) (DoLet false false (PVar "values") (EApp (EApp (EVar "map") (EVar "nameOf")) (EApp (EApp (EVar "filterList") (EVar "isValue")) (EVar "binds")))) (DoLet false false (PVar "placed") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "values"))) (EVar "order"))) (DoLet false false (PVar "ranks") (EApp (EApp (EApp (EVar "rankNames") (EVar "placed")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoLet false false (PVar "untyped") (EMatch (EFieldAccess (EVar "facts") "factInitOrder") (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "untypedDefects") (EVar "binds")) (EVar "placed")) (EVar "ranks"))))))) (DoExpr (EApp (EVar "firstDefect") (EBinOp "++" (EBinOp "++" (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "placementDefects") (EVar "facts")) (EVar "values")) (EVar "placed"))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "contiguityDefects") (EVar "facts")) (EVar "order")))) (EVar "untyped")) (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "dependencyDefects") (EVar "binds")) (EVar "impls")) (EVar "placed")) (EVar "ranks")))))))))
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
(DTypeSig false "dependencyDefects" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "dependencyDefects" ((PVar "binds") (PVar "impls") (PVar "placed") (PVar "ranks")) (EBlock (DoLet false false (PVar "graph") (EApp (EApp (EApp (EVar "mayReachGraph") (EVar "binds")) (EVar "impls")) (EVar "placed"))) (DoLet false false (PVar "g") (EApp (EApp (EApp (EVar "components") (EFieldAccess (EVar "graph") "nodes")) (EVar "placed")) (EFieldAccess (EVar "graph") "adj"))) (DoLet false false (PVar "latest") (EApp (EApp (EVar "latestReached") (EVar "g")) (EVar "ranks"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "v")) (EBlock (DoLet false false (PTuple (PVar "rank") (PVar "w")) (EApp (EApp (EApp (EVar "lookup") (ETuple (EUnOp "-" (ELit (LInt 1))) (ELit (LString "")))) (EApp (EApp (EVar "owner") (EVar "g")) (EVar "v"))) (EVar "latest"))) (DoExpr (EIf (EBinOp ">=" (EVar "rank") (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "v")) (EVar "ranks"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` may reach `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "`, which the module order places after it")))) (EVar "None")))))) (EVar "placed")))))
(DData Private "MayReachGraph" () ((variant "MayReachGraph" (ConNamed (field "nodes" (TyApp (TyCon "List") (TyCon "String"))) (field "adj" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "mayReachGraph" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "MayReachGraph")))))
(DFunDef false "mayReachGraph" ((PVar "binds") (PVar "impls") (PVar "roots")) (EBlock (DoLet false false (PVar "bindIndex") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "nameOf") (EVar "b"))) (EVar "b")) (EVar "m")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "e")) (ETuple (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "intToString") (EVar "i"))) (EVar "e")))) (EVar "impls"))) (DoLet false false (PVar "entryIndex") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PVar "e"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "e")) (EVar "m")))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false false (PVar "methods") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PCon "CImplEntry" (PVar "method") PWild PWild PWild))) (EBlock (DoLet false false (PVar "node") (EBinOp "++" (ELit (LString "method ")) (EVar "method"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "node")) (EBinOp "::" (EVar "key") (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "node")) (EVar "m")))) (EVar "m")))))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false true (PVar "targets") (ELam ((PVar "mentions")) (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "mentionTarget") (EVar "bindIndex")) (EVar "methods"))) (EVar "mentions")))) (DoLet false true (PVar "successors") (ELam ((PVar "node")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "bindIndex")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "targets") (EApp (EVar "bindMentions") (EVar "b")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "entryIndex")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "targets") (EApp (EVar "implMentions") (EVar "e")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "node")) (EVar "methods")))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EVar "roots")) (EVar "omEmpty")) (EListLit)))))
(DTypeSig false "reachFrom" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "MayReachGraph"))))))
(DFunDef false "reachFrom" (PWild (PList) (PVar "adj") (PVar "seen")) (ERecordCreate "MayReachGraph" ((fa "nodes" (EApp (EVar "reverseL") (EVar "seen"))) (fa "adj" (EVar "adj")))))
(DFunDef false "reachFrom" ((PVar "successors") (PCons (PVar "n") (PVar "todo")) (PVar "adj") (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "adj")) (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EVar "todo")) (EVar "adj")) (EVar "seen")) (EBlock (DoLet false false (PVar "out") (EApp (EVar "successors") (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EBinOp "++" (EVar "out") (EVar "todo"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "out")) (EVar "adj"))) (EBinOp "::" (EVar "n") (EVar "seen")))))))
(DTypeSig false "mentionTarget" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Mention") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "mentionTarget" ((PVar "bindSet") PWild (PCon "MentionName" (PVar "x"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bindSet")) (EApp (EVar "Some") (EVar "x")) (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "mangled")) (EVar "bindSet")) (EApp (EVar "Some") (EVar "mangled")) (EVar "None"))))))
(DFunDef false "mentionTarget" (PWild (PVar "methods") (PCon "MentionMethod" (PVar "m"))) (EBlock (DoLet false false (PVar "node") (EBinOp "++" (ELit (LString "method ")) (EVar "m"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "node")) (EVar "methods")) (EApp (EVar "Some") (EVar "node")) (EVar "None")))))
(DTypeSig false "latestReached" (TyFun (TyCon "Components") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "latestReached" ((PVar "g") (PVar "ranks")) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "best") (PVar "n")) (EApp (EApp (EVar "later") (EVar "best")) (ETuple (EApp (EApp (EApp (EVar "lookup") (EUnOp "-" (ELit (LInt 1)))) (EVar "n")) (EVar "ranks")) (EVar "n"))))) (ETuple (EUnOp "-" (ELit (LInt 1))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EFieldAccess (EVar "g") "members"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "best") (PVar "d")) (EApp (EApp (EVar "later") (EApp (EApp (EVar "later") (EVar "best")) (EApp (EVar "own") (EVar "d")))) (EApp (EApp (EApp (EVar "lookup") (ETuple (EUnOp "-" (ELit (LInt 1))) (ELit (LString "")))) (EVar "d")) (EVar "acc"))))) (ETuple (EUnOp "-" (ELit (LInt 1))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EFieldAccess (EVar "g") "dependencies")))) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "ids")))))
(DTypeSig false "later" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "later" ((PTuple (PVar "r1") (PVar "n1")) (PTuple (PVar "r2") (PVar "n2"))) (EIf (EBinOp ">" (EVar "r2") (EVar "r1")) (ETuple (EVar "r2") (EVar "n2")) (ETuple (EVar "r1") (EVar "n1"))))
(DTypeSig false "untypedDefects" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "untypedDefects" ((PVar "binds") (PVar "placed") (PVar "ranks")) (EBlock (DoLet false false (PVar "reach") (EApp (EVar "eagerReachMap") (EVar "binds"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "v")) (EBlock (DoLet false false (PVar "rank") (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "v")) (EVar "ranks"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "w")) (EBinOp ">=" (EApp (EApp (EApp (EVar "lookup") (EUnOp "-" (ELit (LInt 1)))) (EVar "w")) (EVar "ranks")) (EVar "rank")))) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "v")) (EVar "reach"))) (arm (PCons (PVar "w") PWild) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "untypedRefusal") (EVar "v")) (EVar "w")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "w")) (EVar "reach"))))) (arm (PList) () (EVar "None"))))))) (EVar "placed")))))
(DTypeSig false "untypedRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "untypedRefusal" ((PVar "v") (PVar "w") (PVar "reachOfW")) (EIf (EBinOp "==" (EVar "v") (EVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` reads its own value while it is initialised; make `"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` a function"))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "v")))) (EVar "reachOfW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "` read each other while they are initialised; make one of them a function"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` reads `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "`, which is defined after it; move `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "` above `"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "`"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "DeclFacts" false) (mem "isModuleMain" false) (mem "originModule" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "Mention" true) (mem "bindMentions" false) (mem "eagerReachMap" false) (mem "implMentions" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "zip" false))))
(DData Public "GlobalInitPlan" () ((variant "GlobalInitPlan" (ConNamed (field "moduleOrder" (TyApp (TyCon "List") (TyCon "ModuleInit")))))) ())
(DData Public "ModuleInit" () ((variant "ModuleInit" (ConNamed (field "module" (TyCon "String")) (field "values" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "ModuleInit")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "ModuleInit" ((rf "module" (PVar "__a0")) (rf "values" (PVar "__a1"))) false) (PRec "ModuleInit" ((rf "module" (PVar "__b0")) (rf "values" (PVar "__b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))))))))
(DImpl true "Debug" ((TyCon "ModuleInit")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "ModuleInit" ((rf "module" (PVar "__a0")) (rf "values" (PVar "__a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ModuleInit {")) (ELit (LString " module = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", values = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString " }"))))))))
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
(DFunDef false "sourceModules" ((PVar "facts") (PVar "names")) (EBlock (DoLet false false (PVar "modules") (EApp (EApp (EMethodRef "map") (EApp (EVar "originModule") (EVar "facts"))) (EVar "names"))) (DoLet false false (PVar "owners") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "mid"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "mid")) (EVar "m")))) (EVar "omEmpty")) (EApp (EApp (EVar "zip") (EVar "names")) (EVar "modules")))) (DoLet false false (PVar "grouped") (EApp (EApp (EVar "sourceMembers") (EVar "owners")) (EVar "names"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ERecordCreate "ModuleInit" ((fa "module" (EVar "m")) (fa "values" (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "m")) (EVar "grouped"))))))) (EApp (EApp (EVar "firstOccurrences") (EVar "modules")) (EVar "omEmpty"))))))
(DTypeSig false "firstOccurrences" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "firstOccurrences" ((PList) PWild) (EListLit))
(DFunDef false "firstOccurrences" ((PCons (PVar "n") (PVar "ns")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EApp (EApp (EVar "firstOccurrences") (EVar "ns")) (EVar "seen")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "firstOccurrences") (EVar "ns")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))))))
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
(DFunDef false "validateModuleOrder" ((PVar "prog") (PVar "order")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")) (EVar "prog")) (DoLet false false (PVar "values") (EApp (EApp (EMethodRef "map") (EVar "nameOf")) (EApp (EApp (EVar "filterList") (EVar "isValue")) (EVar "binds")))) (DoLet false false (PVar "placed") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "values"))) (EVar "order"))) (DoLet false false (PVar "ranks") (EApp (EApp (EApp (EVar "rankNames") (EVar "placed")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoLet false false (PVar "untyped") (EMatch (EFieldAccess (EVar "facts") "factInitOrder") (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "untypedDefects") (EVar "binds")) (EVar "placed")) (EVar "ranks"))))))) (DoExpr (EApp (EVar "firstDefect") (EBinOp "++" (EBinOp "++" (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "placementDefects") (EVar "facts")) (EVar "values")) (EVar "placed"))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "contiguityDefects") (EVar "facts")) (EVar "order")))) (EVar "untyped")) (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "dependencyDefects") (EVar "binds")) (EVar "impls")) (EVar "placed")) (EVar "ranks")))))))))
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
(DTypeSig false "dependencyDefects" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "dependencyDefects" ((PVar "binds") (PVar "impls") (PVar "placed") (PVar "ranks")) (EBlock (DoLet false false (PVar "graph") (EApp (EApp (EApp (EVar "mayReachGraph") (EVar "binds")) (EVar "impls")) (EVar "placed"))) (DoLet false false (PVar "g") (EApp (EApp (EApp (EVar "components") (EFieldAccess (EVar "graph") "nodes")) (EVar "placed")) (EFieldAccess (EVar "graph") "adj"))) (DoLet false false (PVar "latest") (EApp (EApp (EVar "latestReached") (EVar "g")) (EVar "ranks"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "v")) (EBlock (DoLet false false (PTuple (PVar "rank") (PVar "w")) (EApp (EApp (EApp (EVar "lookup") (ETuple (EUnOp "-" (ELit (LInt 1))) (ELit (LString "")))) (EApp (EApp (EVar "owner") (EVar "g")) (EVar "v"))) (EVar "latest"))) (DoExpr (EIf (EBinOp ">=" (EVar "rank") (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "v")) (EVar "ranks"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` may reach `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "`, which the module order places after it")))) (EVar "None")))))) (EVar "placed")))))
(DData Private "MayReachGraph" () ((variant "MayReachGraph" (ConNamed (field "nodes" (TyApp (TyCon "List") (TyCon "String"))) (field "adj" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "mayReachGraph" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "MayReachGraph")))))
(DFunDef false "mayReachGraph" ((PVar "binds") (PVar "impls") (PVar "roots")) (EBlock (DoLet false false (PVar "bindIndex") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "nameOf") (EVar "b"))) (EVar "b")) (EVar "m")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "e")) (ETuple (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "intToString") (EVar "i"))) (EVar "e")))) (EVar "impls"))) (DoLet false false (PVar "entryIndex") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PVar "e"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "e")) (EVar "m")))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false false (PVar "methods") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PCon "CImplEntry" (PVar "method") PWild PWild PWild))) (EBlock (DoLet false false (PVar "node") (EBinOp "++" (ELit (LString "method ")) (EVar "method"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "node")) (EBinOp "::" (EVar "key") (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "node")) (EVar "m")))) (EVar "m")))))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false true (PVar "targets") (ELam ((PVar "mentions")) (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "mentionTarget") (EVar "bindIndex")) (EVar "methods"))) (EVar "mentions")))) (DoLet false true (PVar "successors") (ELam ((PVar "node")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "bindIndex")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "targets") (EApp (EVar "bindMentions") (EVar "b")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "entryIndex")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "targets") (EApp (EVar "implMentions") (EVar "e")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "node")) (EVar "methods")))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EVar "roots")) (EVar "omEmpty")) (EListLit)))))
(DTypeSig false "reachFrom" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "MayReachGraph"))))))
(DFunDef false "reachFrom" (PWild (PList) (PVar "adj") (PVar "seen")) (ERecordCreate "MayReachGraph" ((fa "nodes" (EApp (EVar "reverseL") (EVar "seen"))) (fa "adj" (EVar "adj")))))
(DFunDef false "reachFrom" ((PVar "successors") (PCons (PVar "n") (PVar "todo")) (PVar "adj") (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "adj")) (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EVar "todo")) (EVar "adj")) (EVar "seen")) (EBlock (DoLet false false (PVar "out") (EApp (EVar "successors") (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reachFrom") (EVar "successors")) (EBinOp "++" (EVar "out") (EVar "todo"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "out")) (EVar "adj"))) (EBinOp "::" (EVar "n") (EVar "seen")))))))
(DTypeSig false "mentionTarget" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Mention") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "mentionTarget" ((PVar "bindSet") PWild (PCon "MentionName" (PVar "x"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bindSet")) (EApp (EVar "Some") (EVar "x")) (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "mangled")) (EVar "bindSet")) (EApp (EVar "Some") (EVar "mangled")) (EVar "None"))))))
(DFunDef false "mentionTarget" (PWild (PVar "methods") (PCon "MentionMethod" (PVar "m"))) (EBlock (DoLet false false (PVar "node") (EBinOp "++" (ELit (LString "method ")) (EVar "m"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "node")) (EVar "methods")) (EApp (EVar "Some") (EVar "node")) (EVar "None")))))
(DTypeSig false "latestReached" (TyFun (TyCon "Components") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "latestReached" ((PVar "g") (PVar "ranks")) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "c")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "best") (PVar "n")) (EApp (EApp (EVar "later") (EVar "best")) (ETuple (EApp (EApp (EApp (EVar "lookup") (EUnOp "-" (ELit (LInt 1)))) (EVar "n")) (EVar "ranks")) (EVar "n"))))) (ETuple (EUnOp "-" (ELit (LInt 1))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EFieldAccess (EVar "g") "members"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "best") (PVar "d")) (EApp (EApp (EVar "later") (EApp (EApp (EVar "later") (EVar "best")) (EApp (EVar "own") (EVar "d")))) (EApp (EApp (EApp (EVar "lookup") (ETuple (EUnOp "-" (ELit (LInt 1))) (ELit (LString "")))) (EVar "d")) (EVar "acc"))))) (ETuple (EUnOp "-" (ELit (LInt 1))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "c")) (EFieldAccess (EVar "g") "dependencies")))) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "ids")))))
(DTypeSig false "later" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "later" ((PTuple (PVar "r1") (PVar "n1")) (PTuple (PVar "r2") (PVar "n2"))) (EIf (EBinOp ">" (EVar "r2") (EVar "r1")) (ETuple (EVar "r2") (EVar "n2")) (ETuple (EVar "r1") (EVar "n1"))))
(DTypeSig false "untypedDefects" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "untypedDefects" ((PVar "binds") (PVar "placed") (PVar "ranks")) (EBlock (DoLet false false (PVar "reach") (EApp (EVar "eagerReachMap") (EVar "binds"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "v")) (EBlock (DoLet false false (PVar "rank") (EApp (EApp (EApp (EVar "lookup") (ELit (LInt 0))) (EVar "v")) (EVar "ranks"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "w")) (EBinOp ">=" (EApp (EApp (EApp (EVar "lookup") (EUnOp "-" (ELit (LInt 1)))) (EVar "w")) (EVar "ranks")) (EVar "rank")))) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "v")) (EVar "reach"))) (arm (PCons (PVar "w") PWild) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "untypedRefusal") (EVar "v")) (EVar "w")) (EApp (EApp (EApp (EVar "lookup") (EListLit)) (EVar "w")) (EVar "reach"))))) (arm (PList) () (EVar "None"))))))) (EVar "placed")))))
(DTypeSig false "untypedRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "untypedRefusal" ((PVar "v") (PVar "w") (PVar "reachOfW")) (EIf (EBinOp "==" (EVar "v") (EVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` reads its own value while it is initialised; make `"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` a function"))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "v")))) (EVar "reachOfW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "` read each other while they are initialised; make one of them a function"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "global init: `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` reads `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "`, which is defined after it; move `"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "` above `"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "`"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
