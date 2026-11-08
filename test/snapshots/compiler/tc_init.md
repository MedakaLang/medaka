# META
source_lines=2022
stages=DESUGAR,MARK
# SOURCE
-- tc_init: the initialisation graph of one module's top-level values, the two rules read off
-- it (purity, value cycles) and the order it implies.
-- The nodes are the module's top-level bindings and one node per local `impl`; a node's
-- mentions are what its bodies may reach, each with the position the cycle rule reads.
--
-- Spec: language-design "Top-level initialisation (L1)", I1 (order), I2 (purity), I3 (value
-- cycles), I6 (constrained nullary bindings), I7 (impls outside the module's imports).  The position split is OCaml `Rec_check`'s
-- Dereference/Guard/Delay modes lifted to the module graph, with Guard split in two: a value
-- has no pre-allocated block to backpatch, so a stored component is read at initialisation
-- and only a guarded lambda body is not.
--
-- The walk over-approximates by construction: a missing mention becomes an uninitialised read
-- once initialisation is strict, so every `Expr` and `Pat` arm is handled explicitly and an
-- unknown name or interface widens to every local impl rather than to nothing.
--
-- An impl declared outside the module's import closure that a site may select (graph-global
-- candidacy, DICT I5) is a node of its own, reached from the binding the site was recorded
-- under, and so is an imported function whose definer recorded that calling it may run one.
-- Those edges are may-reach edges: the binding reaches the impl wherever in its body the site
-- sits.
--
-- Closure rule: this module may import `tc_types`, `tc_env` and the leaves below them; it may
-- not import `tc_module`, `tc_stamp`, `tc_global`, `typecheck`, or anything in `backend/`,
-- `ir/`, `eval/`, `driver/` or `tools/`.

import frontend.ast.{
  Arm(..),
  Constraint(..),
  Decl(..),
  DoStmt(..),
  Expr(..),
  FieldAssign(..),
  FunClause(..),
  Guard(..),
  GuardArm(..),
  IfaceMethod(..),
  ImplMethod(..),
  InterpPart(..),
  LetBind(..),
  Loc,
  MethodDefault(..),
  Pat(..),
  Require(..),
  Section(..),
  Super(..),
  Ty(..),
  TyConOrigin(..),
  UsePath(..),
  ifaceIdentity,
  patBoundNames,
}
import list.{last}
import map as M
import string.{nextChar, split, startCursor, stripPrefix}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omFromPairs, omHasKey, omInsert, omKeys,
  omLookup, omMapValues, omSize
}
import support.scc.{tarjanSCCs}
import support.util.{isEmptyL, isNonEmptyL, joinWith, lookupAssoc, reverseL}
import types.effect_rows.{renderAtoms, rowFlat}
import types.repr.{IfaceRef(..), Scheme(..), VecObl(..), ppTyAtom}
import types.tc_env.{
  ceRowIface, ceRowMethods, ceRowSupers, ieRowInst, ieRowOrd, ieRowTriple,
  ieRowsVisibleAt, instRefSeq, methodRowIface
}
import types.tc_types.{
  ClassEnv(..),
  DeclEnvModule(..),
  DeclEnvs(..),
  ForeignImpl(..),
  ImplRow,
  MethodEnv(..),
  ModuleBindings(..),
  ModuleCtx(..),
  ModuleSeed(..),
}

-- What the graph is built from, projected from the module's check by `initInputsAt`.
-- Interface keys are `ifaceIdentity` strings; `""` is an unknown interface, which reaches
-- every local impl.  The dispatch tables are empty for a module that declares no impl,
-- since every dispatch edge ends at a local impl.
public export data InitInputs = InitInputs {
  iiModule : String,
  -- the marked, unstamped declarations
  iiDecls : List Decl,
  -- the module's own standalone schemes; their forcing rows are the purity rule's input
  iiSchemes : OrdMap Scheme,
  -- method spelling -> the interface keys that declare it, whole graph
  iiMethodIfaces : OrdMap (List String),
  -- interface key -> its reflexive-transitive dispatch closure: supers, the `requires` of
  -- every impl row of it, and the method-level constraints of its methods
  iiDispatchClosure : OrdMap (List String),
  -- constrained callee spelling -> its constraint interface keys (imported, then prelude)
  iiCalleeIfaces : OrdMap (List String),
  -- the method a binary or unary operator dispatches through
  iiBinopMethod : String -> Option String,
  iiUnopMethod : String -> Option String,
  -- every value name an import of the module binds, the reserved `$core` alias's included;
  -- the prelude's bare names are not in it
  iiImportedValues : OrdMap Unit,
  -- nullary top-level bindings with a class constraint (I6)
  iiConstrained : OrdMap Unit,
  -- bindings that are never initialised (`main`, I4)
  iiExempt : OrdMap Unit,
  -- binding spelling -> the impls outside the module's import closure that a site recorded
  -- under it may select
  iiUnimported : OrdMap (List ForeignImpl),
  -- binding spelling -> each impl inside the module's import closure that a site recorded
  -- under it may select and whose module recorded that running it may run impls outside
  -- this module's closure, with those impls
  iiCarried : OrdMap (List (ForeignImpl, List ForeignImpl)),
  -- imported value spelling -> the impls outside the module's import closure that its
  -- definer recorded calling it may run
  iiImportedReach : OrdMap (List ForeignImpl),
  -- imported interface key -> each default method with the impls outside the module's
  -- import closure that the interface's module recorded running its body may run
  iiInheritedReach : OrdMap (List (String, List ForeignImpl)),
}

-- How a later rule may use a mention.  `AtDeref` is evaluated when the node runs (an
-- application head or argument, a scrutinee, a `let` right-hand side, an operand);
-- `AtStore` is stored when the node runs (a constructor, tuple, list or record component, or
-- an argument of an under-saturated local call), so a value it names is read then and a
-- function or impl it names is not run; `AtGuard` is inside a lambda in such a position or
-- as the whole right-hand side, read only when the lambda is called; `AtDelay` is inside a
-- direct lambda argument of a `Deferred*` call in guarded position, which the effect checker
-- proves the call does not run.
public export data InitPosition =
  | AtDeref
  | AtStore
  | AtGuard
  | AtDelay
  deriving (Eq, Debug)

-- What makes the edge: a top-level name; a method occurrence or constrained call on the
-- target impl's own interface; an operator or literal on it; an imported value reaching a
-- local orphan impl; an interface of the site's dispatch closure other than its own; or a
-- site or imported function reaching an impl outside the module's imports.
public export data InitEdgeKind =
  | ByName
  | ByDispatch
  | ByOperator
  | ByOrphan
  | ByClosure
  | ByUnimported
  deriving (Eq, Debug)

public export data InitMention = InitMention {
  mentionTarget : String,
  mentionKind : InitEdgeKind,
  mentionPosition : InitPosition,
} deriving (Eq, Debug)

-- A function node's body runs when it is called and a constrained nullary binding is a
-- function of its dictionaries (I6), so only a `ValueNode` is initialised.  An
-- `ImportedNode` is an imported function and an `UnimportedImplNode` an impl outside the
-- module's import closure; neither is initialised here.  A `DefaultNode` is one default
-- method body of a local interface, which runs as part of every impl that takes it; no
-- other node mentions it, and it exists so the module can record what it may reach.
public export data InitNodeKind =
  | ValueNode
  | FunctionNode
  | ImplNode
  | ImportedNode
  | UnimportedImplNode
  | DefaultNode
  deriving (Eq, Debug)

-- [inodeOrder] is the node's source position among the module's nodes; [inodeLabel] is
-- how a diagnostic spells the node, `impl I T` for an impl.
public export data InitNode = InitNode {
  inodeName : String,
  inodeLabel : String,
  inodeKind : InitNodeKind,
  inodeOrder : Int,
  inodeLoc : Option Loc,
  inodeMentions : List InitMention,
}

-- [igraphNotInitialised] holds the value nodes I4 and I6 exempt from initialisation, and
-- [igraphUnimported] the impl each `UnimportedImplNode` stands for.
public export data InitGraph = InitGraph {
  igraphNodes : List InitNode,
  igraphNotInitialised : OrdMap Unit,
  igraphUnimported : OrdMap ForeignImpl,
}

-- ── the rules ────────────────────────────────────────────────────────────────

-- A top-level value that breaks a rule, with the value's name and its binding's location:
-- I2 with the row it performs, as a signature would write it; I3 with the labels of the path
-- from the value back to itself; I7 with the impl it may run and the labels of the path to it.
public export data InitViolation =
  | ImpureValue String String (Option Loc)
  | CyclicValue String (List String) (Option Loc)
  | UnimportedImpl String ForeignImpl (List String) (Option Loc)

-- The rules over every initialised value node (not a function, an impl, `main` or a
-- constrained nullary binding), purity before cycles for each.
export
checkInitRules : InitInputs -> InitGraph -> List InitViolation
checkInitRules inputs g =
  let values = initialisedValues g
  let valueNames = valueNamesOf g
  rulesOver inputs g values valueNames (valueReach g valueNames values)

-- The rules and the order of one graph, which share the may-reach components when the
-- rules compute them.
export
initRulesAndOrder : InitInputs -> InitGraph -> (List InitViolation, List String)
initRulesAndOrder inputs g =
  let values = initialisedValues g
  let valueNames = valueNamesOf g
  let reach = valueReach g valueNames values
  (rulesOver inputs g values valueNames reach, orderOf reach values g)

-- The value nodes that are initialised: not `main` (I4) and not a constrained nullary
-- binding (I6).
initialisedValues : InitGraph -> List InitNode
initialisedValues g =
  filter
    (n =>
      n.inodeKind == ValueNode
        && not (omHasKey n.inodeName g.igraphNotInitialised))
    g.igraphNodes

valueNamesOf : InitGraph -> OrdMap Unit
valueNamesOf g =
  fold
    (acc n =>
      if n.inodeKind == ValueNode then omInsert n.inodeName () acc else acc)
    omEmpty
    g.igraphNodes

rulesOver : InitInputs ->
  InitGraph ->
  List InitNode ->
  OrdMap Unit ->
  Option MayReach ->
  List InitViolation
rulesOver inputs g values valueNames reach =
  let labels =
    fold
      (acc n =>
        if n.inodeKind == ImplNode then
          omInsert n.inodeName n.inodeLabel acc
        else
          acc)
      omEmpty
      g.igraphNodes
  let unimported = unimportedRule g
  flatMap
    (n =>
      purityViolation inputs n
        ++ cycleViolation reach valueNames labels n
        ++ unimported n)
    values

-- Whether a mention reads its target while the node initialises: an evaluation, or a stored
-- value.  [values] holds every value node's name.
readsAtInit : OrdMap Unit -> InitMention -> Bool
readsAtInit values m = match m.mentionPosition
  AtDeref => True
  AtStore => omHasKey m.mentionTarget values
  AtGuard => False
  AtDelay => False

-- The may-reach components I3 reads, or `None` when every value is alone in its own.  A
-- value that reads no node at initialisation, or that no other node mentions, is alone in
-- its component, so the components are computed only when some node mentions a value that
-- reads one.
valueReach : InitGraph -> OrdMap Unit -> List InitNode -> Option MayReach
valueReach g valueNames values =
  let evaluating =
    fold
      (acc n =>
        if any (readsAtInit valueNames) n.inodeMentions then
          omInsert n.inodeName () acc
        else
          acc)
      omEmpty
      values
  let entered =
    isNonEmptyL values
      && any
        (n =>
          any
            (m =>
              m.mentionTarget /= n.inodeName
                && omHasKey m.mentionTarget evaluating)
            n.inodeMentions)
        g.igraphNodes
  if entered then Some (mayReach g) else None

-- I2: the value's inferred scheme must have an empty forcing row.  A row tail that is
-- unsolved counts as empty: only labels make a row non-empty.  The source annotation is not
-- read, so a row-less signature over an effectful body is rejected.
purityViolation : InitInputs -> InitNode -> List InitViolation
purityViolation inputs n = match omLookup n.inodeName inputs.iiSchemes
  Some (Forall _ _ _ _ force _) => match fst (rowFlat force)
    [] => []
    labels => [ImpureValue n.inodeName "<\{renderAtoms labels}>" n.inodeLoc]
  None => []

-- I3: the value is rejected when it reads a node of its own may-reach component, itself
-- included, while it initialises: it evaluates the node (`AtDeref`), or it stores the node
-- and the node is a value (`AtStore`).  A stored function or impl is not run, and an
-- `AtGuard` or `AtDelay` mention is not read until called.  The path is the shortest one
-- back to the value whose first hop is such a read; a later hop is any mention inside the
-- component, since a function or impl node's body may run when called.
cycleViolation : Option MayReach ->
  OrdMap Unit ->
  OrdMap String ->
  InitNode ->
  List InitViolation
cycleViolation reach valueNames labels n =
  let c = do
    r <- reach
    omLookup n.inodeName r.mrComp
  let inGroup t = match reach
    Some r => omLookup t r.mrComp == c
    None => t == n.inodeName
  let starts =
    fold
      (acc m =>
        if readsAtInit valueNames m && inGroup m.mentionTarget then
          m.mentionTarget :: acc
        else
          acc)
      []
      n.inodeMentions
  match starts
    [] => []
    _ =>
      let path = match reach
        Some r => pathBack r c n.inodeName (reverseL starts)
        None => [n.inodeName]
      [
        CyclicValue
          n.inodeName
          (map (x => optionOr x (omLookup x labels)) (n.inodeName :: path))
          n.inodeLoc,
      ]

-- The shortest path from one of [starts] to [goal] inside component [c], [goal] last.
pathBack : MayReach -> Option Int -> String -> List String -> List String
pathBack reach c goal starts =
  if any (== goal) starts then
    [goal]
  else
    searchBack
      reach
      c
      goal
      starts
      (fold (acc s => omInsert s None acc) omEmpty starts)

-- Breadth-first from [frontier]; [parents] maps each node seen to the node it was reached
-- from, `None` for a start.
searchBack : MayReach ->
  Option Int ->
  String ->
  List String ->
  OrdMap (Option String) ->
  List String
searchBack reach c goal frontier0 parents0 = go frontier0 parents0
  where
    go [] _ = [goal]
    go frontier parents =
      let (next, seen) =
        fold
          (st x =>
            fold
              (st2 t => match st2
                (nx, ps) =>
                  if omLookup t reach.mrComp == c && not (omHasKey t ps) then
                    (t :: nx, omInsert t (Some x) ps)
                  else
                    (nx, ps))
              st
              (optionOr [] (omLookup x reach.mrAdj)))
          ([], parents)
          frontier
      if omHasKey goal seen then
        unwindPath seen goal []
      else
        go (reverseL next) seen

unwindPath : OrdMap (Option String) -> String -> List String -> List String
unwindPath parents x acc = match omLookup x parents
  Some (Some p) => unwindPath parents p (x :: acc)
  _ => x :: acc

-- I7: the value is rejected when it may reach an impl declared outside its module's import
-- closure, which may be initialised after it.  The path is a shortest one, through any
-- mention, labelled as a diagnostic spells each node.
unimportedRule : InitGraph -> InitNode -> List InitViolation
unimportedRule g =
  if omSize g.igraphUnimported == 0 then
    _ => []
  else
    let adj = adjacency g
    let labels =
      fold
        (acc n => omInsert n.inodeName n.inodeLabel acc)
        omEmpty
        g.igraphNodes
    n => match nearestUnimported g adj n.inodeName
      Some path => match omLookup (optionOr "" (last path)) g.igraphUnimported
        Some fi => [
          UnimportedImpl
            n.inodeName
            fi
            (map (x => optionOr x (omLookup x labels)) path)
            n.inodeLoc,
        ]
        None => []
      None => []

-- The shortest path from [start] to an `UnimportedImplNode`, both ends included.
nearestUnimported : InitGraph ->
  OrdMap (List String) ->
  String ->
  Option (List String)
nearestUnimported g adj start = go [start] (omInsert start None omEmpty)
  where
    go [] _ = None
    go frontier parents =
      match find (x => omHasKey x g.igraphUnimported) frontier
        Some t => Some (unwindPath parents t [])
        None =>
          let (next, seen) =
            fold
              (st x =>
                fold
                  (st2 t => match st2
                    (nx, ps) =>
                      if omHasKey t ps then
                        st2
                      else
                        (t :: nx, omInsert t (Some x) ps))
                  st
                  (optionOr [] (omLookup x adj)))
              ([], parents)
              frontier
          go (reverseL next) seen

-- Each top-level binding, local impl and local default method body with the impls outside
-- the module's import closure it may reach, which a module importing the binding, selecting
-- the impl or taking the default reads (`CrossRun.initReachRef`).  A binding is keyed by its
-- name, an impl by its `impl I T` spelling and a default by `defaultReachKey`; neither of
-- the last two can collide with a name.  One that reaches none is left out.
export
initReachSummary : InitGraph -> List (String, List ForeignImpl)
initReachSummary g =
  if omSize g.igraphUnimported == 0 then
    []
  else
    let adj = adjacency g
    filterMap
      (n => do
        key <- reachKey n
        let reached = omKeys (reachClosure adj [n.inodeName] omEmpty)
        match filterMap (k => omLookup k g.igraphUnimported) reached
          [] => None
          impls => Some (key, impls))
      g.igraphNodes

reachKey : InitNode -> Option String
reachKey n = match n.inodeKind
  ValueNode | FunctionNode | DefaultNode => Some n.inodeName
  ImplNode => Some n.inodeLabel
  ImportedNode | UnimportedImplNode => None

-- How a reach row spells the default body of method [method] of the interface keyed
-- [ifaceKey] (`ifaceIdentity`).
defaultReachKey : String -> String -> String
defaultReachKey ifaceKey method = "default \{ifaceKey} \{method}"

-- ── the input projection ─────────────────────────────────────────────────────

-- The inputs at the end of a module's check: [marked] is the tree `checkModuleFullDiags`
-- returns, [envs] the whole-graph declaration envelope, [ord] the module's ordinal and
-- [selections] each impl row outside the module's import closure that a site may select,
-- under the binding the site was recorded in (`unimportedSelections`).
export
initInputsAt : String ->
  ModuleSeed ->
  ModuleBindings ->
  List Decl ->
  ModuleCtx ->
  DeclEnvs ->
  Int ->
  (String -> Option String) ->
  (String -> Option String) ->
  List (String, ImplRow) ->
  InitInputs
initInputsAt mid seed bindings marked mctx envs ord binop unop selections =
  let dispatching = declaresImpl marked
  let (unimported, carried) =
    selectionsByBinding envs (carriedImplReach mctx envs mid) selections
  InitInputs {
    iiModule = mid,
    iiDecls = marked,
    iiSchemes = bindings.mbStandaloneSchemes,
    iiMethodIfaces =
      if dispatching then methodIfacesOf envs.deMethods else omEmpty,
    iiDispatchClosure =
      if dispatching then dispatchClosureOf envs ord else omEmpty,
    iiCalleeIfaces = if dispatching then calleeIfacesOf mctx else omEmpty,
    iiBinopMethod = binop,
    iiUnopMethod = unop,
    iiImportedValues = seed.msImportedNames,
    iiConstrained = constrainedOf mctx,
    iiExempt = omInsert "main" () omEmpty,
    iiUnimported = unimported,
    iiCarried = carried,
    iiImportedReach = importedReachOf mid mctx envs marked,
    iiInheritedReach = inheritedReachOf mctx envs mid,
  }

-- Each selection under its binding: a row outside the module's import closure as its impl,
-- and a row of [carried] as its impl with what its module recorded running it may run.
selectionsByBinding : DeclEnvs ->
  List (ImplRow, List ForeignImpl) ->
  List (String, ImplRow) ->
  (OrdMap (List ForeignImpl), OrdMap (List (ForeignImpl, List ForeignImpl)))
selectionsByBinding envs carried selections =
  let byInst =
    fold (acc c => M.set (instSeq (fst c)) (snd c) acc) (M.fromList []) carried
  fold
    (st sel => match (st, sel)
      ((outside, inside), (binding, row)) =>
        let fi = foreignImplOf envs row
        match M.get (instSeq row) byInst
          Some kept => (outside, addOnce binding (fi, kept) inside)
          None => (addOnce binding fi outside, inside))
    (omEmpty, omEmpty)
    selections

addOnce : Eq a => String -> a -> OrdMap (List a) -> OrdMap (List a)
addOnce key x acc =
  let known = optionOr [] (omLookup key acc)
  if any (== x) known then acc else omInsert key (x :: known) acc

instSeq : ImplRow -> Int
instSeq row = instRefSeq (ieRowInst row)

-- The newest reach row of each module in [mid]'s import closure (`deReach`).
closureReachRows : ModuleCtx ->
  DeclEnvs ->
  String ->
  List (String, List (String, List ForeignImpl))
closureReachRows mctx envs mid =
  let reach = optionOr omEmpty (omLookup mid envs.deReach)
  let (rows, _) =
    fold
      (st row => match st
        (out, seen) =>
          if omHasKey (fst row) reach && not (omHasKey (fst row) seen) then
            (row :: out, omInsert (fst row) () seen)
          else
            st)
      ([], omEmpty)
      mctx.mcGraph.crossRun.initReachRef.value
  rows

-- The impls of [fis] outside [mid]'s import closure.  One the closure holds is initialised
-- before [mid], so it is dropped.
outsideClosure : DeclEnvs -> String -> List ForeignImpl -> List ForeignImpl
outsideClosure envs mid fis =
  let reach = optionOr omEmpty (omLookup mid envs.deReach)
  filter (fi => not (omHasKey fi.fiModule reach)) fis

-- Each impl row declared in [mid]'s import closure whose module recorded that running it
-- may run an impl outside [mid]'s closure too, with those impls.  A site that selects such
-- a row reaches them as it reaches an impl outside the closure (I7).
export
carriedImplReach : ModuleCtx ->
  DeclEnvs ->
  String ->
  List (ImplRow, List ForeignImpl)
carriedImplReach mctx envs mid =
  let recorded =
    fold
      (acc row => match filter (k => isImplKey (fst k)) (snd row)
        [] => acc
        impls => omInsert (fst row) (omFromPairs impls omEmpty) acc)
      omEmpty
      (closureReachRows mctx envs mid)
  if omSize recorded == 0 then
    []
  else
    let owners =
      fold (acc m => M.set m.demOrd m.demId acc) (M.fromList []) envs.deModules
    filterMap
      (row => do
        owner <- M.get (ieRowOrd row) owners
        labels <- omLookup owner recorded
        fis <- omLookup (foreignImplOf envs row).fiLabel labels
        match outsideClosure envs mid fis
          [] => None
          kept => Some (row, kept))
      mctx.mcCells.bodyImplEnvRef.value.ieRows

isImplKey : String -> Bool
isImplKey key = isSome (stripPrefix "impl " key)

-- Each imported interface's default methods whose module recorded that running the body
-- may run an impl outside [mid]'s import closure, by interface key, with those impls.  A
-- local impl that takes such a default reaches them (I7).
inheritedReachOf : ModuleCtx ->
  DeclEnvs ->
  String ->
  OrdMap (List (String, List ForeignImpl))
inheritedReachOf mctx envs mid =
  fold
    (acc row =>
      fold
        (acc2 entry => match (
          split " " (fst entry),
          outsideClosure envs mid (snd entry),
        )
          (["default", iface, method], kept@(_ :: _)) =>
            omInsert
              iface
              ((method, kept) :: optionOr [] (omLookup iface acc2))
              acc2
          _ => acc2)
        acc
        (snd row))
    omEmpty
    (closureReachRows mctx envs mid)

foreignImplOf : DeclEnvs -> ImplRow -> ForeignImpl
foreignImplOf envs row =
  let (ir, tys, _) = ieRowTriple row
  let ord = ieRowOrd row
  ForeignImpl {
    fiLabel = joinWith " " ("impl" :: ir.irName :: map ppTyAtom tys),
    fiModule = match find (m => m.demOrd == ord) envs.deModules
      Some m => m.demId
      None => "",
  }

-- What calling each imported value may run outside this module's import closure, read
-- from the row its definer recorded, under the spelling the module calls it by: a name it
-- imports, or `A.name` through `import m as A`.  An impl the importer's closure holds is
-- initialised before the importer, so it is dropped.
importedReachOf : String ->
  ModuleCtx ->
  DeclEnvs ->
  List Decl ->
  OrdMap (List ForeignImpl)
importedReachOf mid mctx envs marked =
  let reach = optionOr omEmpty (omLookup mid envs.deReach)
  let rows =
    omFromPairs (reverseL mctx.mcGraph.crossRun.initReachRef.value) omEmpty
  let origins = mctx.mcCells.currentImportOriginsRef.value
  let add acc spelling definer origin =
    match reachOfImport mid rows definer origin
      [] => acc
      impls => match filter (fi => not (omHasKey fi.fiModule reach)) impls
        [] => acc
        kept => omInsert spelling kept acc
  let named =
    M.foldlWithKey
      (acc local definer =>
        add acc local definer (optionOr local (omLookup local origins)))
      omEmpty
      mctx.mcCells.currentImportDefinersRef.value
  fold
    (acc row => match row
      (alias, source) =>
        fold
          (acc2 d => match d
            (name, (definer, origin)) =>
              add acc2 "\{alias}.\{name}" definer origin)
          acc
          (optionOr [] (omLookup source envs.deDefiners)))
    named
    (aliasImports marked)

-- The impls outside [definer]'s import closure that its binding [origin] may run.  A name
-- the prelude defines reaches no user impl, and a user definer without a row was never
-- recorded, which is an internal error rather than an empty row.
reachOfImport : String ->
  OrdMap (List (String, List ForeignImpl)) ->
  String ->
  String ->
  List ForeignImpl
reachOfImport mid rows definer origin
  | definer == "core" = []
  | otherwise = match omLookup definer rows
    Some bindings => optionOr [] (lookupAssoc origin bindings)
    None =>
      panic
        "internal error: module `\{definer}`, which `\{mid}` imports `\{origin}` from, recorded no initialisation reach"

-- Each `import m as A` of [decls], as the alias and the module it names.
export
aliasImports : List Decl -> List (String, String)
aliasImports [] = []
aliasImports ((DAttrib _ d) :: rest) = aliasImports (d :: rest)
aliasImports ((DUse _ (UseAlias path alias) _) :: rest) =
  (alias, joinWith "." path) :: aliasImports rest
aliasImports (_ :: rest) = aliasImports rest

declaresImpl : List Decl -> Bool
declaresImpl [] = False
declaresImpl ((DAttrib _ d) :: rest) = declaresImpl (d :: rest)
declaresImpl ((DImpl { implOrigin = _ }) :: _) = True
declaresImpl (_ :: rest) = declaresImpl rest

refKey : IfaceRef -> String
refKey r = ifaceIdentity r.irOrigin r.irName

methodIfacesOf : MethodEnv -> OrdMap (List String)
methodIfacesOf env =
  omMapValues (rows => map (r => refKey (methodRowIface r)) rows) env.meByName

calleeIfacesOf : ModuleCtx -> OrdMap (List String)
calleeIfacesOf mctx =
  let keysOf obls = map (o => refKey o.voIface) obls
  let core =
    omMapValues keysOf mctx.mcGraph.crossRun.coreSchemeObligationsRef.value
  M.foldlWithKey
    (acc n obls => omInsert n (keysOf obls) acc)
    core
    mctx.mcCells.importedSchemeOblsRef.value

-- The top-level names whose scheme carries a class obligation, read under the binding id
-- of the top-level binder so a local helper of the same spelling does not count.
constrainedOf : ModuleCtx -> OrdMap Unit
constrainedOf mctx =
  let ids = mctx.mcCells.schemeDefIdsRef.value
  fold
    (acc row => match row
      ((n, bid), obls) =>
        if isNonEmptyL obls && omLookup n ids == Some bid then
          omInsert n () acc
        else
          acc)
    omEmpty
    mctx.mcCells.schemeObligationsRef.value

-- One step of the dispatch closure from each interface key, then its reflexive-transitive
-- closure for every key that has a step.  The impl rows are the whole graph's (instance
-- candidacy is graph-global), and so are the interface rows: a `requires` may name an
-- interface declared after this module.
dispatchClosureOf : DeclEnvs -> Int -> OrdMap (List String)
dispatchClosureOf envs ord =
  let withSupers =
    fold
      (acc row =>
        addSteps
          (refKey (ceRowIface row))
          (map (s => ifaceIdentity s.superOrigin s.superHead) (ceRowSupers row)
            ++ flatMap
              (m => match m
                (_, ty, _) => tyConstraintKeys ty [])
              (ceRowMethods row))
          acc)
      omEmpty
      envs.deIfaces.ceRows
  let steps =
    fold
      (acc row => match ieRowTriple row
        (ir, _, reqs) =>
          addSteps
            (refKey ir)
            (map (q => ifaceIdentity q.requireOrigin q.requireHead) reqs)
            acc)
      withSupers
      (ieRowsVisibleAt ord envs.deImpls)
  M.foldlWithKey
    (acc k _ => omInsert k (closureFrom steps [k] omEmpty []) acc)
    omEmpty
    steps

addSteps : String -> List String -> OrdMap (List String) -> OrdMap (List String)
addSteps _ [] acc = acc
addSteps k ks acc = match omLookup k acc
  Some old => omInsert k (ks ++ old) acc
  None => omInsert k ks acc

closureFrom : OrdMap (List String) ->
  List String ->
  OrdMap Unit ->
  List String ->
  List String
closureFrom _ [] _ out = out
closureFrom steps (k :: rest) seen out
  | omHasKey k seen = closureFrom steps rest seen out
  | otherwise =
    let next = optionOr [] (omLookup k steps)
    closureFrom
      steps
      (fold (acc n => n :: acc) rest next)
      (omInsert k () seen)
      (k :: out)

-- The interface keys of every constraint written anywhere in [ty].
tyConstraintKeys : Ty -> List String -> List String
tyConstraintKeys (TyCon { tyConName = _ }) acc = acc
tyConstraintKeys (TyVar _) acc = acc
tyConstraintKeys (TyApp a b) acc = tyConstraintKeys a (tyConstraintKeys b acc)
tyConstraintKeys (TyFun a b) acc = tyConstraintKeys a (tyConstraintKeys b acc)
tyConstraintKeys (TyTuple ts) acc =
  fold (acc2 t => tyConstraintKeys t acc2) acc ts
tyConstraintKeys (TyEffect _ _ t) acc = tyConstraintKeys t acc
tyConstraintKeys (TyConstrained cs t) acc =
  tyConstraintKeys
    t
    (fold
      (acc2 c => ifaceIdentity c.constraintOrigin c.constraintHead :: acc2)
      acc
      cs)
tyConstraintKeys (TyNamed _ t _) acc = tyConstraintKeys t acc
tyConstraintKeys (TyQual t _ _) acc = tyConstraintKeys t acc
tyConstraintKeys (TyRow _ _ _) acc = acc
tyConstraintKeys (TyAuth _ _) acc = acc

-- ── nodes ────────────────────────────────────────────────────────────────────

-- One node before its walk: [rnodeArity] is the declared parameter count, [rnodeKey] an
-- impl's interface key, [rnodeOrphan] whether neither the impl's interface nor its head
-- type is declared here, and [rnodeEncls] the names a site in its bodies is recorded under
-- (`oEncl`): a binding's own, an impl's method names.
data RawNode = RawNode {
  rnodeName : String,
  rnodeLabel : String,
  rnodeKind : InitNodeKind,
  rnodeArity : Int,
  rnodeLoc : Option Loc,
  rnodeBodies : List (List Pat, Expr),
  rnodeKey : String,
  rnodeOrphan : Bool,
  rnodeEncls : List String,
}

-- The walk's fixed context: the inputs, each local top-level binding's arity, the local
-- impl nodes (all, by interface key, and the orphans), and the prefix of a mangled seed
-- this module defines.
data InitWalk = InitWalk {
  iwInputs : InitInputs,
  iwTop : OrdMap Int,
  iwImpls : List String,
  iwImplsByKey : OrdMap (List String),
  iwOrphans : List String,
  iwSeedPrefix : String,
  iwLocalMethods : OrdMap Unit,
}

-- The source-ordered raw nodes of [decls], a multi-clause function's run of `DFunDef`s
-- folded into one node.
rawNodes : String -> List Decl -> List RawNode
rawNodes mid decls = reverseL (rawNodesGo mid 0 decls [])

rawNodesGo : String -> Int -> List Decl -> List RawNode -> List RawNode
rawNodesGo _ _ [] acc = acc
rawNodesGo mid k ((DAttrib _ d) :: rest) acc = rawNodesGo mid k (d :: rest) acc
rawNodesGo mid k ((DFunDef _ n ps body site _) :: rest) acc =
  rawNodesGo mid k rest (addClause n ps body site acc)
rawNodesGo mid k ((DLetGroup _ binds) :: rest) acc =
  rawNodesGo
    mid
    k
    rest
    (fold
      (acc2 b => match b
        LetBind n clauses site _ =>
          bindingNode
              n
              (map
                (c => match c
                  FunClause ps body => (ps, body))
                clauses)
              (Some site)
            :: acc2)
      acc
      binds)
rawNodesGo mid k ((DImpl { iface, tys, methods, implOrigin }) :: rest) acc =
  let node = RawNode {
    rnodeName = "impl#\{intToString k}:\{iface}",
    rnodeLabel = joinWith " " ("impl" :: iface :: map ppTyAtom tys),
    rnodeKind = ImplNode,
    rnodeArity = 0,
    rnodeLoc = None,
    rnodeBodies =
      map
        (m => match m
          ImplMethod _ ps body => (ps, body))
        methods,
    rnodeKey = ifaceIdentity implOrigin iface,
    rnodeOrphan =
      not (declaredIn mid implOrigin) && not (any (headDeclaredIn mid) tys),
    rnodeEncls =
      map
        (m => match m
          ImplMethod n _ _ => n)
        methods,
  }
  rawNodesGo mid (k + 1) rest (node :: acc)
rawNodesGo mid k ((DTypeSig _ _ _ _) :: rest) acc = rawNodesGo mid k rest acc
rawNodesGo mid k ((DExtern _) :: rest) acc = rawNodesGo mid k rest acc
rawNodesGo mid k ((DData { dataName = _ }) :: rest) acc =
  rawNodesGo mid k rest acc
rawNodesGo mid k ((DUse _ _ _) :: rest) acc = rawNodesGo mid k rest acc
rawNodesGo mid k ((DEffect _ _ _ _ _ _) :: rest) acc = rawNodesGo mid k rest acc
rawNodesGo mid k ((DProp _ _ _ _) :: rest) acc = rawNodesGo mid k rest acc
rawNodesGo mid k ((DTest _ _ _) :: rest) acc = rawNodesGo mid k rest acc
rawNodesGo mid k ((DInterface { name, methods, ifaceOrigin }) :: rest) acc =
  rawNodesGo
    mid
    k
    rest
    (fold
      (acc2 m => match m
        IfaceMethod n _ (Some (MethodDefault ps body)) _ =>
          defaultNode (ifaceIdentity ifaceOrigin name) name n ps body :: acc2
        IfaceMethod _ _ None _ => acc2)
      acc
      methods)
rawNodesGo mid k ((DTypeAlias { tyAliasName = _ }) :: rest) acc =
  rawNodesGo mid k rest acc
rawNodesGo mid k ((DNewtype { newtypeName = _ }) :: rest) acc =
  rawNodesGo mid k rest acc

-- A clause continuing the run of its function's clauses joins that node.
addClause : String -> List Pat -> Expr -> Loc -> List RawNode -> List RawNode
addClause n ps body _ (prev :: older)
  | prev.rnodeName == n && prev.rnodeKind /= ImplNode =
    -- Bound: one step per clause of one function.
    -- lint-disable-next-line rule-accumulator-append
    { prev | rnodeBodies = prev.rnodeBodies ++ [(ps, body)] } :: older
addClause n ps body site acc = bindingNode n [(ps, body)] (Some site) :: acc

bindingNode : String -> List (List Pat, Expr) -> Option Loc -> RawNode
bindingNode n bodies loc = RawNode {
  rnodeName = n,
  rnodeLabel = n,
  rnodeKind = FunctionNode,
  rnodeArity = match bodies
    (ps, _) :: _ => length ps
    [] => 0,
  rnodeLoc = loc,
  rnodeBodies = bodies,
  rnodeKey = "",
  rnodeOrphan = False,
  rnodeEncls = [n],
}

-- The default body of method [method] of the local interface [iface], keyed [ifaceKey]; a
-- site in it is recorded under the method's name.
defaultNode : String -> String -> String -> List Pat -> Expr -> RawNode
defaultNode ifaceKey iface method ps body = RawNode {
  rnodeName = defaultReachKey ifaceKey method,
  rnodeLabel = "default \{iface}.\{method}",
  rnodeKind = DefaultNode,
  rnodeArity = length ps,
  rnodeLoc = None,
  rnodeBodies = [(ps, body)],
  rnodeKey = ifaceKey,
  rnodeOrphan = False,
  rnodeEncls = [method],
}

declaredIn : String -> TyConOrigin -> Bool
declaredIn mid (OriginModule m) = m == mid
declaredIn _ _ = False

-- Whether the head type constructor of [ty] is declared in [mid]; an unresolved or
-- headless type is not, so an impl over it counts as an orphan.
headDeclaredIn : String -> Ty -> Bool
headDeclaredIn mid (TyCon { tyConOrigin }) = declaredIn mid tyConOrigin
headDeclaredIn mid (TyApp f _) = headDeclaredIn mid f
headDeclaredIn _ (TyVar _) = False
headDeclaredIn _ (TyFun _ _) = False
headDeclaredIn _ (TyTuple _) = False
headDeclaredIn mid (TyEffect _ _ t) = headDeclaredIn mid t
headDeclaredIn mid (TyConstrained _ t) = headDeclaredIn mid t
headDeclaredIn mid (TyNamed _ t _) = headDeclaredIn mid t
headDeclaredIn mid (TyQual t _ _) = headDeclaredIn mid t
headDeclaredIn _ (TyRow _ _ _) = False
headDeclaredIn _ (TyAuth _ _) = False

-- A local interface's default bodies, by interface key: they run as part of every local
-- impl of that interface.
localDefaults : List Decl ->
  OrdMap (List (List Pat, Expr)) ->
  OrdMap (List (List Pat, Expr))
localDefaults [] acc = acc
localDefaults ((DAttrib _ d) :: rest) acc = localDefaults (d :: rest) acc
localDefaults ((DInterface { name, methods, ifaceOrigin }) :: rest) acc =
  let bodies =
    flatMap
      (m => match m
        IfaceMethod _ _ (Some (MethodDefault ps body)) _ => [(ps, body)]
        IfaceMethod _ _ None _ => [])
      methods
  localDefaults rest (omInsert (ifaceIdentity ifaceOrigin name) bodies acc)
localDefaults (_ :: rest) acc = localDefaults rest acc

-- A local interface's methods that have a default body, by interface key: a site in a
-- default body is recorded under its method's name.
localDefaultNames : List Decl -> OrdMap (List String) -> OrdMap (List String)
localDefaultNames [] acc = acc
localDefaultNames ((DAttrib _ d) :: rest) acc =
  localDefaultNames (d :: rest) acc
localDefaultNames ((DInterface { name, methods, ifaceOrigin }) :: rest) acc =
  let names =
    flatMap
      (m => match m
        IfaceMethod n _ (Some _) _ => [n]
        IfaceMethod _ _ None _ => [])
      methods
  localDefaultNames rest (omInsert (ifaceIdentity ifaceOrigin name) names acc)
localDefaultNames (_ :: rest) acc = localDefaultNames rest acc

localMethodNames : List Decl -> OrdMap Unit -> OrdMap Unit
localMethodNames [] acc = acc
localMethodNames ((DAttrib _ d) :: rest) acc = localMethodNames (d :: rest) acc
localMethodNames ((DInterface { methods, ifaceOrigin = _ }) :: rest) acc =
  localMethodNames
    rest
    (fold
      (a m => match m
        IfaceMethod n _ _ _ => omInsert n () a)
      acc
      methods)
localMethodNames (_ :: rest) acc = localMethodNames rest acc

-- ── the graph ────────────────────────────────────────────────────────────────

export
initGraphOf : InitInputs -> InitGraph
initGraphOf inputs =
  let raw = map (classify inputs) (rawNodes inputs.iiModule inputs.iiDecls)
  let impls = filter (n => n.rnodeKind == ImplNode) raw
  let w = InitWalk {
    iwInputs = inputs,
    iwTop =
      fold
        (acc n =>
          if n.rnodeKind == ImplNode || n.rnodeKind == DefaultNode then
            acc
          else
            omInsert n.rnodeName n.rnodeArity acc)
        omEmpty
        raw,
    iwImpls = map (n => n.rnodeName) impls,
    iwImplsByKey =
      fold
        (acc n => addSteps n.rnodeKey [n.rnodeName] acc)
        omEmpty
        (reverseL impls),
    iwOrphans = map (n => n.rnodeName) (filter (n => n.rnodeOrphan) impls),
    iwSeedPrefix = "\{inputs.iiModule}__",
    iwLocalMethods = localMethodNames inputs.iiDecls omEmpty,
  }
  let defaults = localDefaults inputs.iiDecls omEmpty
  let defaultNames = localDefaultNames inputs.iiDecls omEmpty
  let (foreign, unimported) = foreignNodes inputs (length raw)
  InitGraph {
    igraphNodes = walkNodes w defaults defaultNames 0 raw [] ++ foreign,
    igraphNotInitialised =
      fold
        (acc n =>
          if n.rnodeArity == 0
            && n.rnodeKind /= ImplNode
            && (omHasKey n.rnodeName inputs.iiExempt
              || omHasKey n.rnodeName inputs.iiConstrained) then
            omInsert n.rnodeName () acc
          else
            acc)
        omEmpty
        raw,
    igraphUnimported = unimported,
  }

-- The nodes outside the module that its sites and imported names reach: one per imported
-- value, and one per selected impl inside the import closure, whose definer recorded impls
-- outside this module's import closure, mentioning them, and one per such impl, numbered
-- from [k0].  The second component maps each impl node to its impl.
foreignNodes : InitInputs -> Int -> (List InitNode, OrdMap ForeignImpl)
foreignNodes inputs k0 =
  let imported = M.entries inputs.iiImportedReach
  let inherited =
    flatMap (row => flatMap snd (snd row)) (M.entries inputs.iiInheritedReach)
  let carried =
    fold
      (acc c => omInsert (carriedNode (fst c)) c acc)
      omEmpty
      (flatMap snd (M.entries inputs.iiCarried))
  let impls =
    fold
      (acc fi => omInsert (unimportedNode fi) fi acc)
      omEmpty
      (flatMap snd (M.entries inputs.iiUnimported)
        ++ flatMap snd imported
        ++ inherited
        ++ flatMap (c => snd (snd c)) (M.entries carried))
  let carriedNodes =
    map
      (row => match row
        (n, (fi, fis)) =>
          foreignNode
            n
            fi.fiLabel
            ImportedNode
            (map (x => mention (unimportedNode x) ByUnimported AtDeref) fis))
      (M.entries carried)
  let importNodes =
    map
      (row => match row
        (n, fis) =>
          foreignNode
            (importedNode n)
            n
            ImportedNode
            (map (fi => mention (unimportedNode fi) ByUnimported AtDeref) fis))
      imported
  let implNodes =
    map
      (row => match row
        (n, fi) => foreignNode n fi.fiLabel UnimportedImplNode [])
      (M.entries impls)
  (numberFrom k0 (importNodes ++ carriedNodes ++ implNodes), impls)

foreignNode : String -> String -> InitNodeKind -> List InitMention -> InitNode
foreignNode n label kind mentions = InitNode {
  inodeName = n,
  inodeLabel = label,
  inodeKind = kind,
  inodeOrder = 0,
  inodeLoc = None,
  inodeMentions = mentions,
}

numberFrom : Int -> List InitNode -> List InitNode
numberFrom _ [] = []
numberFrom k (n :: rest) = { n | inodeOrder = k } :: numberFrom (k + 1) rest

importedNode : String -> String
importedNode n = "imported#\{n}"

unimportedNode : ForeignImpl -> String
unimportedNode fi = "unimported#\{fi.fiModule}#\{fi.fiLabel}"

carriedNode : ForeignImpl -> String
carriedNode fi = "carried#\{fi.fiModule}#\{fi.fiLabel}"

-- A nullary binding is a value unless it carries a class constraint (I6).
classify : InitInputs -> RawNode -> RawNode
classify inputs n =
  if n.rnodeKind == FunctionNode
    && n.rnodeArity == 0
    && not (omHasKey n.rnodeName inputs.iiConstrained) then
    { n | rnodeKind = ValueNode }
  else
    n

walkNodes : InitWalk ->
  OrdMap (List (List Pat, Expr)) ->
  OrdMap (List String) ->
  Int ->
  List RawNode ->
  List InitNode ->
  List InitNode
walkNodes w defaults defaultNames k0 xs0 acc0 = go k0 xs0 acc0
  where
    go _ [] acc = reverseL acc
    go k (n :: rest) acc =
      let own = walkBodies w n.rnodeBodies []
      let (walked, encls) =
        if n.rnodeKind == ImplNode then
          (
            walkBodies w (optionOr [] (omLookup n.rnodeKey defaults)) own,
            n.rnodeEncls ++ optionOr [] (omLookup n.rnodeKey defaultNames),
          )
        else
          (own, n.rnodeEncls)
      let mentions = siteMentions w encls walked |> inheritedMentions w n
      go
        (k + 1)
        rest
        (InitNode {
            inodeName = n.rnodeName,
            inodeLabel = n.rnodeLabel,
            inodeKind = n.rnodeKind,
            inodeOrder = k,
            inodeLoc = n.rnodeLoc,
            inodeMentions = reverseL mentions,
          }
          :: acc)

-- The impls outside the module's import closure that a site recorded under one of
-- [encls] may select, and the impls inside it that may run one, wherever in the node's
-- bodies the site sits.
siteMentions : InitWalk -> List String -> List InitMention -> List InitMention
siteMentions w encls acc =
  fold
    (acc2 name =>
      let viaCarried =
        fold
          (acc3 c => mention (carriedNode (fst c)) ByUnimported AtDeref :: acc3)
          acc2
          (optionOr [] (omLookup name w.iwInputs.iiCarried))
      fold
        (acc3 fi => mention (unimportedNode fi) ByUnimported AtDeref :: acc3)
        viaCarried
        (optionOr [] (omLookup name w.iwInputs.iiUnimported)))
    acc
    encls

-- The impls outside the module's import closure that an impl of an imported interface
-- may run through the default bodies it takes: those of the methods it does not define.
inheritedMentions : InitWalk -> RawNode -> List InitMention -> List InitMention
inheritedMentions w n acc
  | n.rnodeKind /= ImplNode = acc
  | otherwise =
    fold
      (acc2 row => match row
        (method, fis) =>
          if any (== method) n.rnodeEncls then
            acc2
          else
            fold
              (acc3 fi =>
                mention (unimportedNode fi) ByUnimported AtDeref :: acc3)
              acc2
              fis)
      acc
      (optionOr [] (omLookup n.rnodeKey w.iwInputs.iiInheritedReach))

walkBodies : InitWalk ->
  List (List Pat, Expr) ->
  List InitMention ->
  List InitMention
walkBodies w bodies acc =
  fold
    (acc2 b => match b
      (ps, body) => walk w CtxReturn (bindPats ps omEmpty) body acc2)
    acc
    bodies

-- ── the walk ─────────────────────────────────────────────────────────────────

-- Where an expression sits: the whole right-hand side; a stored component; anywhere inside
-- a guarded lambda; an evaluated position; a delayed lambda.  The last three absorb
-- everything below them.
data WalkCtx = CtxReturn | CtxGuard | CtxGuardBody | CtxDeref | CtxDelay

-- The position of a name read at [ctx].
namePos : WalkCtx -> InitPosition
namePos CtxReturn = AtDeref
namePos CtxGuard = AtStore
namePos CtxGuardBody = AtGuard
namePos CtxDeref = AtDeref
namePos CtxDelay = AtDelay

-- The context of a subexpression that is evaluated when its parent is.
evalCtx : WalkCtx -> WalkCtx
evalCtx CtxReturn = CtxDeref
evalCtx CtxGuard = CtxDeref
evalCtx CtxGuardBody = CtxGuardBody
evalCtx CtxDeref = CtxDeref
evalCtx CtxDelay = CtxDelay

-- The context of a component its parent stores without inspecting.
componentCtx : WalkCtx -> WalkCtx
componentCtx CtxReturn = CtxGuard
componentCtx CtxGuard = CtxGuard
componentCtx CtxGuardBody = CtxGuardBody
componentCtx CtxDeref = CtxDeref
componentCtx CtxDelay = CtxDelay

-- The context of a lambda body: a guarded lambda is not called during initialisation; a
-- lambda in an evaluated position may be.
lambdaCtx : WalkCtx -> WalkCtx
lambdaCtx CtxReturn = CtxGuardBody
lambdaCtx CtxGuard = CtxGuardBody
lambdaCtx CtxGuardBody = CtxGuardBody
lambdaCtx CtxDeref = CtxDeref
lambdaCtx CtxDelay = CtxDelay

isGuarded : WalkCtx -> Bool
isGuarded CtxReturn = True
isGuarded CtxGuard = True
isGuarded CtxGuardBody = False
isGuarded CtxDeref = False
isGuarded CtxDelay = False

walk : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  Expr ->
  List InitMention ->
  List InitMention
walk _ _ _ (ELit _) acc = acc
walk w ctx bound (EVar n) acc = nameRef w ctx bound n acc
walk w ctx bound (EApp f x) acc = walkApp w ctx bound (EApp f x) acc
walk w ctx bound (ELam ps body) acc =
  walk w (lambdaCtx ctx) (bindPats ps bound) body acc
walk w ctx bound (ELet _ r p e1 e2) acc =
  let after = bindPat p bound
  walk w ctx after e2 (walk w (evalCtx ctx) (if r then after else bound) e1 acc)
walk w ctx bound (EMatch e0 arms) acc =
  walkArms w ctx bound arms (walk w (evalCtx ctx) bound e0 acc)
walk w ctx bound (EIf c t e) acc =
  walk w ctx bound e (walk w ctx bound t (walk w (evalCtx ctx) bound c acc))
walk w ctx bound (EBinOp op l r _) acc =
  if op == "::" then
    walk w (componentCtx ctx) bound r (walk w (componentCtx ctx) bound l acc)
  else
    operatorRef
      w
      ctx
      (w.iwInputs.iiBinopMethod op)
      (walk w (evalCtx ctx) bound r (walk w (evalCtx ctx) bound l acc))
walk w ctx bound (EUnOp op x _) acc =
  operatorRef
    w
    ctx
    (w.iwInputs.iiUnopMethod op)
    (walk w (evalCtx ctx) bound x acc)
walk w ctx bound (EInfix op l r) acc =
  nameRef
    w
    (evalCtx ctx)
    bound
    op
    (walk w (evalCtx ctx) bound r (walk w (evalCtx ctx) bound l acc))
walk w ctx bound (EFieldAccess e0 _ _) acc = walk w (evalCtx ctx) bound e0 acc
walk w ctx bound (ETuple es) acc = walkAll w (componentCtx ctx) bound es acc
walk w ctx bound (EListLit es) acc = walkAll w (componentCtx ctx) bound es acc
walk w ctx bound (EArrayLit es) acc = walkAll w (componentCtx ctx) bound es acc
walk w ctx bound (ERangeList a b _) acc =
  walk w (evalCtx ctx) bound b (walk w (evalCtx ctx) bound a acc)
walk w ctx bound (ERangeArray a b _) acc =
  walk w (evalCtx ctx) bound b (walk w (evalCtx ctx) bound a acc)
walk w ctx bound (ESlice a lo hi _) acc =
  sugarMethodRef w ctx "slice" (walkAll w (evalCtx ctx) bound [a, lo, hi] acc)
walk w ctx bound (ELetGroup binds body) acc =
  let inner =
    fold
      (b2 lb => match lb
        LetBind n _ _ _ => omInsert n () b2)
      bound
      binds
  walk w ctx inner body (walkLetBinds w (evalCtx ctx) inner binds acc)
walk w ctx bound (ESection s) acc = walkSection w ctx bound s acc
walk w ctx bound (EIndex a i) acc =
  sugarMethodRef w ctx "index" (walkAll w (evalCtx ctx) bound [a, i] acc)
walk w ctx bound (EAnnot e0 _) acc = walk w ctx bound e0 acc
walk w ctx bound (EHeadAnnot e0 _) acc = walk w ctx bound e0 acc
walk w ctx bound (EBlock stmts) acc = walkStmts w ctx bound stmts acc
walk w ctx bound (EDo deferred stmts) acc =
  sugarMethodRef
    w
    ctx
    (if deferred then "deferThen" else "andThen")
    (walkStmts w (evalCtx ctx) bound stmts acc)
walk w ctx bound (EStringInterp parts) acc =
  sugarMethodRef
    w
    ctx
    "display"
    (fold
      (acc2 p => match p
        InterpStr _ => acc2
        InterpExpr e0 => walk w (evalCtx ctx) bound e0 acc2)
      acc
      parts)
walk w ctx bound (EGuards arms) acc =
  fold
    (acc2 a => match a
      GuardArm gs body => walkGuarded w ctx bound gs body acc2)
    acc
    arms
walk w ctx bound (ERecordCreate _ fs) acc =
  walkFields w (componentCtx ctx) bound fs acc
walk w ctx bound (ERecordUpdate e0 fs _) acc =
  walkFields w (componentCtx ctx) bound fs (walk w (evalCtx ctx) bound e0 acc)
walk w ctx bound (EVariantUpdate _ e0 fs) acc =
  walkFields w (componentCtx ctx) bound fs (walk w (evalCtx ctx) bound e0 acc)
walk w ctx bound (EMapLit _ kvs) acc =
  sugarMethodRef
    w
    ctx
    "fromEntries"
    (fold
      (acc2 kv =>
        walk
          w
          (evalCtx ctx)
          bound
          (snd kv)
          (walk w (evalCtx ctx) bound (fst kv) acc2))
      acc
      kvs)
walk w ctx bound (ESetLit _ es) acc =
  sugarMethodRef w ctx "fromEntries" (walkAll w (evalCtx ctx) bound es acc)
walk w ctx bound (EAsPat _ e0) acc = walk w (evalCtx ctx) bound e0 acc
walk w ctx bound (EOrPat es) acc = walkAll w (evalCtx ctx) bound es acc
walk w ctx bound (EMethodRef n) acc = methodRef w ctx bound n "" acc
walk w ctx bound (EDictApp n) acc = dictRef w ctx bound n acc
walk w ctx bound (EVarAt n _) acc = nameRef w ctx bound n acc
walk w ctx bound (EVarId n _) acc = nameRef w ctx bound n acc
walk w ctx bound (EMethodAt m seed _) acc = methodRef w ctx bound m seed acc
walk w ctx bound (EDictAt n _) acc = dictRef w ctx bound n acc
walk w ctx bound (ELoc _ e0) acc = walk w ctx bound e0 acc
walk w ctx bound (EDoOrigin _ e0) acc = walk w ctx bound e0 acc
walk w ctx _ (ENumLit _ _ _) acc = operatorRef w ctx (Some "fromInt") acc
walk w ctx _ (EWideLit _ _ _ _) acc = operatorRef w ctx (Some "fromInt") acc

walkAll : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  List Expr ->
  List InitMention ->
  List InitMention
walkAll w ctx bound es acc = fold (acc2 e => walk w ctx bound e acc2) acc es

walkFields : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  List FieldAssign ->
  List InitMention ->
  List InitMention
walkFields w ctx bound fs acc =
  fold
    (acc2 f => match f
      FieldAssign _ e => walk w ctx bound e acc2)
    acc
    fs

-- A local function's body is walked as called: a binding group in an evaluated
-- position can run it.
walkLetBinds : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  List LetBind ->
  List InitMention ->
  List InitMention
walkLetBinds w ctx bound binds acc =
  fold
    (acc2 b => match b
      LetBind _ clauses _ _ =>
        fold
          (acc3 c => match c
            FunClause ps body => walk w ctx (bindPats ps bound) body acc3)
          acc2
          clauses)
    acc
    binds

walkArms : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  List Arm ->
  List InitMention ->
  List InitMention
walkArms w ctx bound arms acc =
  fold
    (acc2 a => match a
      Arm p gs body => walkGuarded w ctx (bindPat p bound) gs body acc2)
    acc
    arms

walkGuarded : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  List Guard ->
  Expr ->
  List InitMention ->
  List InitMention
walkGuarded w ctx bound0 xs0 body acc0 = go bound0 xs0 acc0
  where
    go bound [] acc = walk w ctx bound body acc
    go bound ((GBool e) :: gs) acc =
      go bound gs (walk w (evalCtx ctx) bound e acc)
    go bound ((GBind p e) :: gs) acc =
      go (bindPat p bound) gs (walk w (evalCtx ctx) bound e acc)

-- A block's last statement is its result and keeps [ctx]; every earlier one is evaluated.
walkStmts : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  List DoStmt ->
  List InitMention ->
  List InitMention
walkStmts w ctx bound0 xs0 acc0 = go bound0 xs0 acc0
  where
    go _ [] acc = acc
    go bound [DoExpr e] acc = walk w ctx bound e acc
    go bound ((DoExpr e) :: rest) acc =
      go bound rest (walk w (evalCtx ctx) bound e acc)
    go bound ((DoBind p e) :: rest) acc =
      go (bindPat p bound) rest (walk w (evalCtx ctx) bound e acc)
    go bound ((DoLet _ r p e _) :: rest) acc =
      let after = bindPat p bound
      go after rest (walk w (evalCtx ctx) (if r then after else bound) e acc)
    go bound ((DoAssign x e) :: rest) acc =
      go (omInsert x () bound) rest (walk w (evalCtx ctx) bound e acc)
    go bound ((DoFieldAssign _ _ e) :: rest) acc =
      go bound rest (walk w (evalCtx ctx) bound e acc)

walkSection : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  Section ->
  List InitMention ->
  List InitMention
walkSection w ctx bound (SecBare op) acc = sectionOp w ctx bound op acc
walkSection w ctx bound (SecRight op e) acc =
  sectionOp w ctx bound op (walk w (evalCtx ctx) bound e acc)
walkSection w ctx bound (SecLeft e op) acc =
  sectionOp w ctx bound op (walk w (evalCtx ctx) bound e acc)

-- A section's operator is a name or a builtin operator; it may dispatch either way.
sectionOp : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  String ->
  List InitMention ->
  List InitMention
sectionOp w ctx bound op acc =
  nameRef
    w
    (evalCtx ctx)
    bound
    op
    (operatorRef
      w
      ctx
      (w.iwInputs.iiBinopMethod op)
      (operatorRef w ctx (w.iwInputs.iiUnopMethod op) acc))

-- ── applications ─────────────────────────────────────────────────────────────

-- How an application at a guarded position evaluates.  A constructor application stores
-- its arguments; an under-saturated call of a local function builds a closure; a
-- `Deferred*` call delays its direct lambda arguments; anything else is a call.
data AppShape = ShapeCtor | ShapePartial | ShapeDefer | ShapeCall

-- The application head and its arguments, through the transparent wrappers on the head.
spine : Expr -> List Expr -> (Expr, List Expr)
spine (EApp f x) args = spine f (x :: args)
spine (ELoc _ e) args = spine e args
spine (EDoOrigin _ e) args = spine e args
spine (EHeadAnnot e _) args = spine e args
spine (EAnnot e _) args = spine e args
spine e args = (e, args)

walkApp : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  Expr ->
  List InitMention ->
  List InitMention
walkApp w ctx bound e acc =
  let (hd, args) = spine e []
  match appShape w ctx bound hd (length args)
    ShapeCtor => walkAll w (componentCtx ctx) bound args acc
    ShapePartial =>
      walkAll
        w
        (componentCtx ctx)
        bound
        args
        (walk w (componentCtx ctx) bound hd acc)
    ShapeDefer =>
      fold
        (acc2 a => walkDeferArg w bound a acc2)
        (walk w (evalCtx ctx) bound hd acc)
        args
    ShapeCall =>
      walkAll w (evalCtx ctx) bound args (walk w (evalCtx ctx) bound hd acc)

-- A direct lambda argument of a `Deferred*` call is delayed; any other argument, the
-- receiver included, is evaluated.
walkDeferArg : InitWalk ->
  OrdMap Unit ->
  Expr ->
  List InitMention ->
  List InitMention
walkDeferArg w bound a acc = match directLambda a
  Some (ps, body) => walk w CtxDelay (bindPats ps bound) body acc
  None => walk w CtxDeref bound a acc

directLambda : Expr -> Option (List Pat, Expr)
directLambda (ELam ps body) = Some (ps, body)
directLambda (ELoc _ e) = directLambda e
directLambda (EAnnot e _) = directLambda e
directLambda _ = None

appShape : InitWalk -> WalkCtx -> OrdMap Unit -> Expr -> Int -> AppShape
appShape w ctx bound (EVar n) nargs = nameShape w ctx bound n nargs
appShape w ctx bound (EVarId n _) nargs = nameShape w ctx bound n nargs
appShape w ctx bound (EVarAt n _) nargs = nameShape w ctx bound n nargs
appShape w ctx bound (EDictAt n _) nargs = nameShape w ctx bound n nargs
appShape w ctx bound (EMethodAt m "" _) _ =
  if isGuarded ctx && isPreludeDefer w bound m then ShapeDefer else ShapeCall
appShape _ _ _ _ _ = ShapeCall

nameShape : InitWalk -> WalkCtx -> OrdMap Unit -> String -> Int -> AppShape
nameShape w ctx bound n nargs
  | omHasKey n bound = ShapeCall
  | otherwise = match omLookup n w.iwTop
    Some arity =>
      if isGuarded ctx && nargs < arity then ShapePartial else ShapeCall
    None =>
      if isCtorName n then
        ShapeCtor
      else if isGuarded ctx && isPreludeDefer w bound n then
        ShapeDefer
      else
        ShapeCall

-- Whether [n] names the prelude's `Deferred*` method.  The spelling desugar generates for a
-- `defer` block, `$core.deferThen`, reaches the prelude through the reserved alias the
-- module's imports bind and no binding can shadow (docs/spec/SHADOW-SEMANTICS.md L6).  A
-- bare spelling names it when neither a local binder, a local top-level binding, a local
-- interface's method nor an import of the module binds it.  This is the spelling plus a
-- shadow check, not a resolved identity.
isPreludeDefer : InitWalk -> OrdMap Unit -> String -> Bool
isPreludeDefer w bound n = match stripPrefix "$core." n
  Some bare => isDeferSpelling bare
  None =>
    isDeferSpelling n
      && not (omHasKey n bound)
      && not (omHasKey n w.iwTop)
      && not (omHasKey n w.iwLocalMethods)
      && not (omHasKey n w.iwInputs.iiImportedValues)

isDeferSpelling : String -> Bool
isDeferSpelling "deferThen" = True
isDeferSpelling "deferMap" = True
isDeferSpelling "deferAp" = True
isDeferSpelling "deferFlatMap" = True
isDeferSpelling _ = False

-- A constructor spelling: its last dotted segment starts with an upper-case letter.
isCtorName : String -> Bool
isCtorName n = match nextChar (startCursor n)
  None => False
  Some (c, _) =>
    if not (charIsUpper c) then
      False
    else match stringIndexOf "." n
      None => True
      Some _ => match last (split "." n)
        Some seg => isCtorName seg
        None => False

bareSpelling : String -> String
bareSpelling n = optionOr n (stripPrefix "$core." n)

-- ── references ───────────────────────────────────────────────────────────────

mention : String -> InitEdgeKind -> InitPosition -> InitMention
mention t k p = InitMention {
  mentionTarget = t,
  mentionKind = k,
  mentionPosition = p,
}

-- A plain name: a local binder reaches nothing, a top-level binding is a node, and any
-- other value may be a method or reach a local orphan impl.
nameRef : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  String ->
  List InitMention ->
  List InitMention
nameRef w ctx bound n acc
  | omHasKey n bound = acc
  | omHasKey n w.iwTop = mention n ByName (namePos ctx) :: acc
  | otherwise =
    let pos = namePos ctx
    let viaMethod = match methodKeys w n
      Some keys => dispatchTo w ByDispatch pos keys acc
      None => acc
    importedRef w pos n (foreignRef w pos n viaMethod)

-- A constrained call (`EDictAt`): a local callee is a node; another reaches the local
-- impls of its constraints' dispatch closures, every local impl when its constraints are
-- unknown, and the local orphans.
dictRef : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  String ->
  List InitMention ->
  List InitMention
dictRef w ctx bound n acc
  | omHasKey n bound = acc
  | omHasKey n w.iwTop = mention n ByName (namePos ctx) :: acc
  | otherwise =
    let pos = namePos ctx
    let viaDict = match omLookup n w.iwInputs.iiCalleeIfaces
      Some keys => dispatchTo w ByDispatch pos keys acc
      None => toEvery w ByDispatch pos acc
    importedRef w pos n (foreignRef w pos n viaDict)

-- A method occurrence: its seed names a standalone shadow, and a top-level binding may
-- share the method's spelling; the method reaches every local impl when its spelling is
-- unknown.
methodRef : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  String ->
  String ->
  List InitMention ->
  List InitMention
methodRef w ctx bound m seed acc =
  let pos = namePos ctx
  let asName =
    if omHasKey m w.iwTop && not (omHasKey m bound) then
      mention m ByName pos :: acc
    else
      acc
  let viaSeed =
    if seed == "" then
      asName
    else match stripPrefix w.iwSeedPrefix seed
      Some local if omHasKey local w.iwTop => mention local ByName pos :: asName
      _ => foreignRef w pos seed asName
  match methodKeys w m
    Some keys => dispatchTo w ByDispatch pos keys viaSeed
    None => toEvery w ByDispatch pos viaSeed

-- A method the desugarer introduced for sugar that survived to this tree.
sugarMethodRef : InitWalk ->
  WalkCtx ->
  String ->
  List InitMention ->
  List InitMention
sugarMethodRef w ctx m acc = match methodKeys w m
  Some keys => dispatchTo w ByDispatch (namePos (evalCtx ctx)) keys acc
  None => toEvery w ByDispatch (namePos (evalCtx ctx)) acc

-- An operator or literal runs its method where it is evaluated.  A method no interface
-- declares has no impl to reach.
operatorRef : InitWalk ->
  WalkCtx ->
  Option String ->
  List InitMention ->
  List InitMention
operatorRef _ _ None acc = acc
operatorRef w ctx (Some m) acc = match methodKeys w m
  Some keys => dispatchTo w ByOperator (namePos (evalCtx ctx)) keys acc
  None => acc

-- An imported or prelude value reaches the local orphan impls (constructors are not
-- values that run code).
foreignRef : InitWalk ->
  InitPosition ->
  String ->
  List InitMention ->
  List InitMention
foreignRef w pos n acc =
  if isEmptyL w.iwOrphans || isCtorName n then
    acc
  else
    fold (acc2 o => mention o ByOrphan pos :: acc2) acc w.iwOrphans

-- An imported value whose definer recorded that it may run an impl outside this module's
-- import closure reaches that value's node.
importedRef : InitWalk ->
  InitPosition ->
  String ->
  List InitMention ->
  List InitMention
importedRef w pos n acc =
  if omHasKey n w.iwInputs.iiImportedReach then
    mention (importedNode n) ByUnimported pos :: acc
  else
    acc

methodKeys : InitWalk -> String -> Option (List String)
methodKeys w n =
  let table = w.iwInputs.iiMethodIfaces
  let bare = bareSpelling n
  match omLookup bare table
    Some keys => Some keys
    None => match last (split "." bare)
      Some seg if seg /= bare => omLookup seg table
      _ => None

-- The local impls a site dispatching on [keys] reaches: for each key, the impls of every
-- interface of its dispatch closure, and the impls whose interface is unknown.
dispatchTo : InitWalk ->
  InitEdgeKind ->
  InitPosition ->
  List String ->
  List InitMention ->
  List InitMention
dispatchTo w kind pos keys acc =
  if isEmptyL w.iwImpls then
    acc
  else
    fold (acc2 key => dispatchKey w kind pos key acc2) acc keys

dispatchKey : InitWalk ->
  InitEdgeKind ->
  InitPosition ->
  String ->
  List InitMention ->
  List InitMention
dispatchKey w kind pos key acc
  | key == "" = toEvery w kind pos acc
  | otherwise =
    let closure = optionOr [key] (omLookup key w.iwInputs.iiDispatchClosure)
    fold
      (acc2 k =>
        if k == "" then
          toEvery w kind pos acc2
        else
          toImpls
            (if k == key then kind else ByClosure)
            pos
            (optionOr [] (omLookup k w.iwImplsByKey))
            acc2)
      (toImpls kind pos (optionOr [] (omLookup "" w.iwImplsByKey)) acc)
      closure

toEvery : InitWalk ->
  InitEdgeKind ->
  InitPosition ->
  List InitMention ->
  List InitMention
toEvery w kind pos acc = toImpls kind pos w.iwImpls acc

toImpls : InitEdgeKind ->
  InitPosition ->
  List String ->
  List InitMention ->
  List InitMention
toImpls kind pos impls acc =
  fold (acc2 i => mention i kind pos :: acc2) acc impls

-- ── binders ──────────────────────────────────────────────────────────────────

bindPats : List Pat -> OrdMap Unit -> OrdMap Unit
bindPats ps bound = omFromNames (flatMap patBoundNames ps) bound

bindPat : Pat -> OrdMap Unit -> OrdMap Unit
bindPat p bound = omFromNames (patBoundNames p) bound

-- ── the order ────────────────────────────────────────────────────────────────

-- I1: the value nodes, dependency-first, ties by source position, over every mention.
-- A value's initialiser can call a function or a closure it reads, so what the initialiser
-- reaches is the whole may-reach relation, not its evaluated positions alone.  A
-- strongly connected component is emitted when every component it reaches has been, the
-- ready component with the earliest member first, and its members in source order.
export
initOrder : InitGraph -> List String
initOrder g = orderOf None (initialisedValues g) g

-- The order of the initialised [values], over the components [shared] already holds or
-- over those of the nodes the values may reach.  A value's place depends only on what it
-- may reach, and a component that reaches a value without being reached from one never
-- delays a value, so the nodes no value reaches are left out of the components and of
-- the ordering both.
orderOf : Option MayReach -> List InitNode -> InitGraph -> List String
orderOf _ [] _ = []
orderOf _ [v] _ = [v.inodeName]
orderOf shared values g =
  let adj = match shared
    Some r => r.mrAdj
    None => adjacency g
  let reached = reachedFrom adj values g.igraphNodes
  let compOf = match shared
    Some r => r.mrComp
    None => (mayReachOver adj reached).mrComp
  orderOver compOf reached g

-- The value nodes of [nodes], dependency-first over the components [compOf], which number
-- every node of [nodes] and every node they mention.
orderOver : OrdMap Int -> List InitNode -> InitGraph -> List String
orderOver compOf nodes g =
  let members = componentMembers compOf (reverseL nodes) empty
  let deps = componentDeps compOf nodes empty
  let indegree = M.mapWithKey (_ ds => M.size ds) deps
  let dependents =
    M.foldrWithKey
      (s ds acc =>
        M.foldrWithKey
          (d _ acc2 => M.set d (s :: optionOr [] (M.get d acc2)) acc2)
          acc
          ds)
      empty
      deps
  let ready =
    M.foldrWithKey
      (s ms acc =>
        if optionOr 0 (M.get s indegree) == 0 then
          M.set (firstOrder ms) s acc
        else
          acc)
      empty
      members
  reverseL (kahn g members dependents indegree ready [])

-- The nodes of [nodes] that [roots] may reach, the roots included, in source order.
reachedFrom : OrdMap (List String) ->
  List InitNode ->
  List InitNode ->
  List InitNode
reachedFrom adj roots nodes =
  let seen = reachClosure adj (map (n => n.inodeName) roots) omEmpty
  filter (n => omHasKey n.inodeName seen) nodes

reachClosure : OrdMap (List String) -> List String -> OrdMap Unit -> OrdMap Unit
reachClosure _ [] seen = seen
reachClosure adj (x :: rest) seen
  | omHasKey x seen = reachClosure adj rest seen
  | otherwise =
    reachClosure
      adj
      (fold (acc t => t :: acc) rest (optionOr [] (omLookup x adj)))
      (omInsert x () seen)

-- The may-reach relation, every mention of every node, and its strongly connected
-- components: [mrComp] numbers each node's component.
data MayReach = MayReach { mrAdj : OrdMap (List String), mrComp : OrdMap Int }

mayReach : InitGraph -> MayReach
mayReach g = mayReachOver (adjacency g) g.igraphNodes

adjacency : InitGraph -> OrdMap (List String)
adjacency g =
  omFromPairs
    (map
      (n => (n.inodeName, map (m => m.mentionTarget) n.inodeMentions))
      g.igraphNodes)
    omEmpty

-- The components of [nodes], a set every mention of which [adj] keeps inside it.
mayReachOver : OrdMap (List String) -> List InitNode -> MayReach
mayReachOver adj nodes = MayReach {
  mrAdj = adj,
  mrComp =
    componentIndex (tarjanSCCs (map (n => n.inodeName) nodes) adj) 0 omEmpty,
}

componentIndex : List (List String) -> Int -> OrdMap Int -> OrdMap Int
componentIndex [] _ acc = acc
componentIndex (c :: rest) i acc =
  componentIndex rest (i + 1) (fold (a n => omInsert n i a) acc c)

-- Each component's member nodes, in source order ([nodes] arrives reversed).
componentMembers : OrdMap Int ->
  List InitNode ->
  M.Map Int (List InitNode) ->
  M.Map Int (List InitNode)
componentMembers _ [] acc = acc
componentMembers compOf (n :: rest) acc =
  let c = optionOr 0 (omLookup n.inodeName compOf)
  componentMembers compOf rest (M.set c (n :: optionOr [] (M.get c acc)) acc)

-- Each component's set of other components it reaches.
componentDeps : OrdMap Int ->
  List InitNode ->
  M.Map Int (M.Map Int Unit) ->
  M.Map Int (M.Map Int Unit)
componentDeps _ [] acc = acc
componentDeps compOf (n :: rest) acc =
  let c = optionOr 0 (omLookup n.inodeName compOf)
  let mine =
    fold
      (s m => match omLookup m.mentionTarget compOf
        Some d => if d == c then s else M.set d () s
        None => s)
      (optionOr empty (M.get c acc))
      n.inodeMentions
  componentDeps compOf rest (M.set c mine acc)

firstOrder : List InitNode -> Int
firstOrder [] = 0
firstOrder (n :: _) = n.inodeOrder

kahn : InitGraph ->
  M.Map Int (List InitNode) ->
  M.Map Int (List Int) ->
  M.Map Int Int ->
  M.Map Int Int ->
  List String ->
  List String
-- Bound: a where-local go over this signature is let-generalised and dictionary-passes the loop (#4921, MonoLocalBinds).
-- lint-disable-next-line rule-threaded-invariant
kahn g members dependents indegree ready out = match M.minView ready
  None => out
  Some (_, s, rest) =>
    let ms = optionOr [] (M.get s members)
    let out2 =
      fold
        (acc n =>
          if n.inodeKind == ValueNode
            && not (omHasKey n.inodeName g.igraphNotInitialised) then
            n.inodeName :: acc
          else
            acc)
        out
        ms
    let (indegree2, ready2) =
      fold
        (st d => match st
          (deg, rdy) =>
            let left = optionOr 0 (M.get d deg) - 1
            let deg2 = M.set d left deg
            if left == 0 then
              (deg2, M.set (firstOrder (optionOr [] (M.get d members))) d rdy)
            else
              (deg2, rdy))
        (indegree, rest)
        (optionOr [] (M.get s dependents))
    kahn g members dependents indegree2 ready2 out2
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "Constraint" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "Loc" false) (mem "MethodDefault" true) (mem "Pat" true) (mem "Require" true) (mem "Section" true) (mem "Super" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UsePath" true) (mem "ifaceIdentity" false) (mem "patBoundNames" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "nextChar" false) (mem "split" false) (mem "startCursor" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "renderAtoms" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Scheme" true) (mem "VecObl" true) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ceRowIface" false) (mem "ceRowMethods" false) (mem "ceRowSupers" false) (mem "ieRowInst" false) (mem "ieRowOrd" false) (mem "ieRowTriple" false) (mem "ieRowsVisibleAt" false) (mem "instRefSeq" false) (mem "methodRowIface" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ClassEnv" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "ForeignImpl" true) (mem "ImplRow" false) (mem "MethodEnv" true) (mem "ModuleBindings" true) (mem "ModuleCtx" true) (mem "ModuleSeed" true))))
(DData Public "InitInputs" () ((variant "InitInputs" (ConNamed (field "iiModule" (TyCon "String")) (field "iiDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "iiSchemes" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "iiMethodIfaces" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiDispatchClosure" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiCalleeIfaces" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiBinopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "iiUnopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "iiImportedValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iiConstrained" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iiExempt" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iiUnimported" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ForeignImpl")))) (field "iiCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "ForeignImpl") (TyApp (TyCon "List") (TyCon "ForeignImpl")))))) (field "iiImportedReach" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ForeignImpl")))) (field "iiInheritedReach" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))))) ())
(DData Public "InitPosition" () ((variant "AtDeref" (ConPos)) (variant "AtStore" (ConPos)) (variant "AtGuard" (ConPos)) (variant "AtDelay" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitPosition")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "AtDeref") (PCon "AtDeref")) () (EVar "True")) (arm (PTuple (PCon "AtStore") (PCon "AtStore")) () (EVar "True")) (arm (PTuple (PCon "AtGuard") (PCon "AtGuard")) () (EVar "True")) (arm (PTuple (PCon "AtDelay") (PCon "AtDelay")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitPosition")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "AtDeref") () (ELit (LString "AtDeref"))) (arm (PCon "AtStore") () (ELit (LString "AtStore"))) (arm (PCon "AtGuard") () (ELit (LString "AtGuard"))) (arm (PCon "AtDelay") () (ELit (LString "AtDelay")))))))
(DData Public "InitEdgeKind" () ((variant "ByName" (ConPos)) (variant "ByDispatch" (ConPos)) (variant "ByOperator" (ConPos)) (variant "ByOrphan" (ConPos)) (variant "ByClosure" (ConPos)) (variant "ByUnimported" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitEdgeKind")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "ByName") (PCon "ByName")) () (EVar "True")) (arm (PTuple (PCon "ByDispatch") (PCon "ByDispatch")) () (EVar "True")) (arm (PTuple (PCon "ByOperator") (PCon "ByOperator")) () (EVar "True")) (arm (PTuple (PCon "ByOrphan") (PCon "ByOrphan")) () (EVar "True")) (arm (PTuple (PCon "ByClosure") (PCon "ByClosure")) () (EVar "True")) (arm (PTuple (PCon "ByUnimported") (PCon "ByUnimported")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitEdgeKind")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "ByName") () (ELit (LString "ByName"))) (arm (PCon "ByDispatch") () (ELit (LString "ByDispatch"))) (arm (PCon "ByOperator") () (ELit (LString "ByOperator"))) (arm (PCon "ByOrphan") () (ELit (LString "ByOrphan"))) (arm (PCon "ByClosure") () (ELit (LString "ByClosure"))) (arm (PCon "ByUnimported") () (ELit (LString "ByUnimported")))))))
(DData Public "InitMention" () ((variant "InitMention" (ConNamed (field "mentionTarget" (TyCon "String")) (field "mentionKind" (TyCon "InitEdgeKind")) (field "mentionPosition" (TyCon "InitPosition"))))) ())
(DImpl true "Eq" ((TyCon "InitMention")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "InitMention" ((rf "mentionTarget" (PVar "__a0")) (rf "mentionKind" (PVar "__a1")) (rf "mentionPosition" (PVar "__a2"))) false) (PRec "InitMention" ((rf "mentionTarget" (PVar "__b0")) (rf "mentionKind" (PVar "__b1")) (rf "mentionPosition" (PVar "__b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))) (EApp (EApp (EVar "$core.eq") (EVar "__a2")) (EVar "__b2"))))))))
(DImpl true "Debug" ((TyCon "InitMention")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "InitMention" ((rf "mentionTarget" (PVar "__a0")) (rf "mentionKind" (PVar "__a1")) (rf "mentionPosition" (PVar "__a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InitMention {")) (ELit (LString " mentionTarget = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", mentionKind = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString ", mentionPosition = "))) (EApp (EVar "$core.debug") (EVar "__a2"))) (ELit (LString " }"))))))))
(DData Public "InitNodeKind" () ((variant "ValueNode" (ConPos)) (variant "FunctionNode" (ConPos)) (variant "ImplNode" (ConPos)) (variant "ImportedNode" (ConPos)) (variant "UnimportedImplNode" (ConPos)) (variant "DefaultNode" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitNodeKind")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "ValueNode") (PCon "ValueNode")) () (EVar "True")) (arm (PTuple (PCon "FunctionNode") (PCon "FunctionNode")) () (EVar "True")) (arm (PTuple (PCon "ImplNode") (PCon "ImplNode")) () (EVar "True")) (arm (PTuple (PCon "ImportedNode") (PCon "ImportedNode")) () (EVar "True")) (arm (PTuple (PCon "UnimportedImplNode") (PCon "UnimportedImplNode")) () (EVar "True")) (arm (PTuple (PCon "DefaultNode") (PCon "DefaultNode")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitNodeKind")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "ValueNode") () (ELit (LString "ValueNode"))) (arm (PCon "FunctionNode") () (ELit (LString "FunctionNode"))) (arm (PCon "ImplNode") () (ELit (LString "ImplNode"))) (arm (PCon "ImportedNode") () (ELit (LString "ImportedNode"))) (arm (PCon "UnimportedImplNode") () (ELit (LString "UnimportedImplNode"))) (arm (PCon "DefaultNode") () (ELit (LString "DefaultNode")))))))
(DData Public "InitNode" () ((variant "InitNode" (ConNamed (field "inodeName" (TyCon "String")) (field "inodeLabel" (TyCon "String")) (field "inodeKind" (TyCon "InitNodeKind")) (field "inodeOrder" (TyCon "Int")) (field "inodeLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "inodeMentions" (TyApp (TyCon "List") (TyCon "InitMention")))))) ())
(DData Public "InitGraph" () ((variant "InitGraph" (ConNamed (field "igraphNodes" (TyApp (TyCon "List") (TyCon "InitNode"))) (field "igraphNotInitialised" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "igraphUnimported" (TyApp (TyCon "OrdMap") (TyCon "ForeignImpl")))))) ())
(DData Public "InitViolation" () ((variant "ImpureValue" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "CyclicValue" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnimportedImpl" (ConPos (TyCon "String") (TyCon "ForeignImpl") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig true "checkInitRules" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "checkInitRules" ((PVar "inputs") (PVar "g")) (EBlock (DoLet false false (PVar "values") (EApp (EVar "initialisedValues") (EVar "g"))) (DoLet false false (PVar "valueNames") (EApp (EVar "valueNamesOf") (EVar "g"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "rulesOver") (EVar "inputs")) (EVar "g")) (EVar "values")) (EVar "valueNames")) (EApp (EApp (EApp (EVar "valueReach") (EVar "g")) (EVar "valueNames")) (EVar "values"))))))
(DTypeSig true "initRulesAndOrder" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyTuple (TyApp (TyCon "List") (TyCon "InitViolation")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "initRulesAndOrder" ((PVar "inputs") (PVar "g")) (EBlock (DoLet false false (PVar "values") (EApp (EVar "initialisedValues") (EVar "g"))) (DoLet false false (PVar "valueNames") (EApp (EVar "valueNamesOf") (EVar "g"))) (DoLet false false (PVar "reach") (EApp (EApp (EApp (EVar "valueReach") (EVar "g")) (EVar "valueNames")) (EVar "values"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "rulesOver") (EVar "inputs")) (EVar "g")) (EVar "values")) (EVar "valueNames")) (EVar "reach")) (EApp (EApp (EApp (EVar "orderOf") (EVar "reach")) (EVar "values")) (EVar "g"))))))
(DTypeSig false "initialisedValues" (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "InitNode"))))
(DFunDef false "initialisedValues" ((PVar "g")) (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ValueNode")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "g") "igraphNotInitialised")))))) (EFieldAccess (EVar "g") "igraphNodes")))
(DTypeSig false "valueNamesOf" (TyFun (TyCon "InitGraph") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "valueNamesOf" ((PVar "g")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ValueNode")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes")))
(DTypeSig false "rulesOver" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyApp (TyCon "List") (TyCon "InitViolation"))))))))
(DFunDef false "rulesOver" ((PVar "inputs") (PVar "g") (PVar "values") (PVar "valueNames") (PVar "reach")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ImplNode")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "n") "inodeLabel")) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoLet false false (PVar "unimported") (EApp (EVar "unimportedRule") (EVar "g"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "purityViolation") (EVar "inputs")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "cycleViolation") (EVar "reach")) (EVar "valueNames")) (EVar "labels")) (EVar "n"))) (EApp (EVar "unimported") (EVar "n"))))) (EVar "values")))))
(DTypeSig false "readsAtInit" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "InitMention") (TyCon "Bool"))))
(DFunDef false "readsAtInit" ((PVar "values") (PVar "m")) (EMatch (EFieldAccess (EVar "m") "mentionPosition") (arm (PCon "AtDeref") () (EVar "True")) (arm (PCon "AtStore") () (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "values"))) (arm (PCon "AtGuard") () (EVar "False")) (arm (PCon "AtDelay") () (EVar "False"))))
(DTypeSig false "valueReach" (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "Option") (TyCon "MayReach"))))))
(DFunDef false "valueReach" ((PVar "g") (PVar "valueNames") (PVar "values")) (EBlock (DoLet false false (PVar "evaluating") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EApp (EApp (EVar "any") (EApp (EVar "readsAtInit") (EVar "valueNames"))) (EFieldAccess (EVar "n") "inodeMentions")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "values"))) (DoLet false false (PVar "entered") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "values")) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "m") "mentionTarget") (EFieldAccess (EVar "n") "inodeName")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "evaluating"))))) (EFieldAccess (EVar "n") "inodeMentions")))) (EFieldAccess (EVar "g") "igraphNodes")))) (DoExpr (EIf (EVar "entered") (EApp (EVar "Some") (EApp (EVar "mayReach") (EVar "g"))) (EVar "None")))))
(DTypeSig false "purityViolation" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitNode") (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "purityViolation" ((PVar "inputs") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "inputs") "iiSchemes")) (arm (PCon "Some" (PCon "Forall" PWild PWild PWild PWild (PVar "force") PWild)) () (EMatch (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "force"))) (arm (PList) () (EListLit)) (arm (PVar "labels") () (EListLit (EApp (EApp (EApp (EVar "ImpureValue") (EFieldAccess (EVar "n") "inodeName")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "labels")))) (ELit (LString ">")))) (EFieldAccess (EVar "n") "inodeLoc")))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "cycleViolation" (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "InitNode") (TyApp (TyCon "List") (TyCon "InitViolation")))))))
(DFunDef false "cycleViolation" ((PVar "reach") (PVar "valueNames") (PVar "labels") (PVar "n")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "$core.andThen") (EVar "reach")) (ELam ((PVar "r")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "r") "mrComp"))))) (DoLet false true (PVar "inGroup") (ELam ((PVar "t")) (EMatch (EVar "reach") (arm (PCon "Some" (PVar "r")) () (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "t")) (EFieldAccess (EVar "r") "mrComp")) (EVar "c"))) (arm (PCon "None") () (EBinOp "==" (EVar "t") (EFieldAccess (EVar "n") "inodeName")))))) (DoLet false false (PVar "starts") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EIf (EBinOp "&&" (EApp (EApp (EVar "readsAtInit") (EVar "valueNames")) (EVar "m")) (EApp (EVar "inGroup") (EFieldAccess (EVar "m") "mentionTarget"))) (EBinOp "::" (EFieldAccess (EVar "m") "mentionTarget") (EVar "acc")) (EVar "acc")))) (EListLit)) (EFieldAccess (EVar "n") "inodeMentions"))) (DoExpr (EMatch (EVar "starts") (arm (PList) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "path") (EMatch (EVar "reach") (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EApp (EApp (EVar "pathBack") (EVar "r")) (EVar "c")) (EFieldAccess (EVar "n") "inodeName")) (EApp (EVar "reverseL") (EVar "starts")))) (arm (PCon "None") () (EListLit (EFieldAccess (EVar "n") "inodeName"))))) (DoExpr (EListLit (EApp (EApp (EApp (EVar "CyclicValue") (EFieldAccess (EVar "n") "inodeName")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "labels"))))) (EBinOp "::" (EFieldAccess (EVar "n") "inodeName") (EVar "path")))) (EFieldAccess (EVar "n") "inodeLoc"))))))))))
(DTypeSig false "pathBack" (TyFun (TyCon "MayReach") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pathBack" ((PVar "reach") (PVar "c") (PVar "goal") (PVar "starts")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "goal")))) (EVar "starts")) (EListLit (EVar "goal")) (EApp (EApp (EApp (EApp (EApp (EVar "searchBack") (EVar "reach")) (EVar "c")) (EVar "goal")) (EVar "starts")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EVar "omInsert") (EVar "s")) (EVar "None")) (EVar "acc")))) (EVar "omEmpty")) (EVar "starts")))))
(DTypeSig false "searchBack" (TyFun (TyCon "MayReach") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "searchBack" ((PVar "reach") (PVar "c") (PVar "goal") (PVar "frontier0") (PVar "parents0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit (EVar "goal"))) (clause ((PVar "frontier") (PVar "parents")) (EBlock (DoLet false false (PTuple (PVar "next") (PVar "seen")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "st") (PVar "x")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "st2") (PVar "t")) (EMatch (EVar "st2") (arm (PTuple (PVar "nx") (PVar "ps")) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "t")) (EFieldAccess (EVar "reach") "mrComp")) (EVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "t")) (EVar "ps")))) (ETuple (EBinOp "::" (EVar "t") (EVar "nx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "t")) (EApp (EVar "Some") (EVar "x"))) (EVar "ps"))) (ETuple (EVar "nx") (EVar "ps"))))))) (EVar "st")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "reach") "mrAdj")))))) (ETuple (EListLit) (EVar "parents"))) (EVar "frontier"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "goal")) (EVar "seen")) (EApp (EApp (EApp (EVar "unwindPath") (EVar "seen")) (EVar "goal")) (EListLit)) (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EVar "next"))) (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "frontier0")) (EVar "parents0"))))
(DTypeSig false "unwindPath" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unwindPath" ((PVar "parents") (PVar "x") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "parents")) (arm (PCon "Some" (PCon "Some" (PVar "p"))) () (EApp (EApp (EApp (EVar "unwindPath") (EVar "parents")) (EVar "p")) (EBinOp "::" (EVar "x") (EVar "acc")))) (arm PWild () (EBinOp "::" (EVar "x") (EVar "acc")))))
(DTypeSig false "unimportedRule" (TyFun (TyCon "InitGraph") (TyFun (TyCon "InitNode") (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "unimportedRule" ((PVar "g")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "g") "igraphUnimported")) (ELit (LInt 0))) (ELam (PWild) (EListLit)) (EBlock (DoLet false false (PVar "adj") (EApp (EVar "adjacency") (EVar "g"))) (DoLet false false (PVar "labels") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "n") "inodeLabel")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoExpr (ELam ((PVar "n")) (EMatch (EApp (EApp (EApp (EVar "nearestUnimported") (EVar "g")) (EVar "adj")) (EFieldAccess (EVar "n") "inodeName")) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "path")))) (EFieldAccess (EVar "g") "igraphUnimported")) (arm (PCon "Some" (PVar "fi")) () (EListLit (EApp (EApp (EApp (EApp (EVar "UnimportedImpl") (EFieldAccess (EVar "n") "inodeName")) (EVar "fi")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "labels"))))) (EVar "path"))) (EFieldAccess (EVar "n") "inodeLoc")))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))))))
(DTypeSig false "nearestUnimported" (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nearestUnimported" ((PVar "g") (PVar "adj") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EVar "None")) (clause ((PVar "frontier") (PVar "parents")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "g") "igraphUnimported")))) (EVar "frontier")) (arm (PCon "Some" (PVar "t")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "unwindPath") (EVar "parents")) (EVar "t")) (EListLit)))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "next") (PVar "seen")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "st") (PVar "x")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "st2") (PVar "t")) (EMatch (EVar "st2") (arm (PTuple (PVar "nx") (PVar "ps")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "t")) (EVar "ps")) (EVar "st2") (ETuple (EBinOp "::" (EVar "t") (EVar "nx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "t")) (EApp (EVar "Some") (EVar "x"))) (EVar "ps")))))))) (EVar "st")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "adj")))))) (ETuple (EListLit) (EVar "parents"))) (EVar "frontier"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EVar "next"))) (EVar "seen"))))))))) (EApp (EApp (EVar "go") (EListLit (EVar "start"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "start")) (EVar "None")) (EVar "omEmpty")))))
(DTypeSig true "initReachSummary" (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))
(DFunDef false "initReachSummary" ((PVar "g")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "g") "igraphUnimported")) (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "adj") (EApp (EVar "adjacency") (EVar "g"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "reachKey") (EVar "n"))) (ELam ((PVar "key")) (ELet false (PVar "reached") (EApp (EVar "omKeys") (EApp (EApp (EApp (EVar "reachClosure") (EVar "adj")) (EListLit (EFieldAccess (EVar "n") "inodeName"))) (EVar "omEmpty"))) (EMatch (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "g") "igraphUnimported")))) (EVar "reached")) (arm (PList) () (EVar "None")) (arm (PVar "impls") () (EApp (EVar "Some") (ETuple (EVar "key") (EVar "impls")))))))))) (EFieldAccess (EVar "g") "igraphNodes"))))))
(DTypeSig false "reachKey" (TyFun (TyCon "InitNode") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "reachKey" ((PVar "n")) (EMatch (EFieldAccess (EVar "n") "inodeKind") (arm (POr (PCon "ValueNode") (PCon "FunctionNode") (PCon "DefaultNode")) () (EApp (EVar "Some") (EFieldAccess (EVar "n") "inodeName"))) (arm (PCon "ImplNode") () (EApp (EVar "Some") (EFieldAccess (EVar "n") "inodeLabel"))) (arm (POr (PCon "ImportedNode") (PCon "UnimportedImplNode")) () (EVar "None"))))
(DTypeSig false "defaultReachKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "defaultReachKey" ((PVar "ifaceKey") (PVar "method")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "default ")) (EApp (EVar "$core.display") (EVar "ifaceKey"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig true "initInputsAt" (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ImplRow"))) (TyCon "InitInputs"))))))))))))
(DFunDef false "initInputsAt" ((PVar "mid") (PVar "seed") (PVar "bindings") (PVar "marked") (PVar "mctx") (PVar "envs") (PVar "ord") (PVar "binop") (PVar "unop") (PVar "selections")) (EBlock (DoLet false false (PVar "dispatching") (EApp (EVar "declaresImpl") (EVar "marked"))) (DoLet false false (PTuple (PVar "unimported") (PVar "carried")) (EApp (EApp (EApp (EVar "selectionsByBinding") (EVar "envs")) (EApp (EApp (EApp (EVar "carriedImplReach") (EVar "mctx")) (EVar "envs")) (EVar "mid"))) (EVar "selections"))) (DoExpr (ERecordCreate "InitInputs" ((fa "iiModule" (EVar "mid")) (fa "iiDecls" (EVar "marked")) (fa "iiSchemes" (EFieldAccess (EVar "bindings") "mbStandaloneSchemes")) (fa "iiMethodIfaces" (EIf (EVar "dispatching") (EApp (EVar "methodIfacesOf") (EFieldAccess (EVar "envs") "deMethods")) (EVar "omEmpty"))) (fa "iiDispatchClosure" (EIf (EVar "dispatching") (EApp (EApp (EVar "dispatchClosureOf") (EVar "envs")) (EVar "ord")) (EVar "omEmpty"))) (fa "iiCalleeIfaces" (EIf (EVar "dispatching") (EApp (EVar "calleeIfacesOf") (EVar "mctx")) (EVar "omEmpty"))) (fa "iiBinopMethod" (EVar "binop")) (fa "iiUnopMethod" (EVar "unop")) (fa "iiImportedValues" (EFieldAccess (EVar "seed") "msImportedNames")) (fa "iiConstrained" (EApp (EVar "constrainedOf") (EVar "mctx"))) (fa "iiExempt" (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "main"))) (ELit LUnit)) (EVar "omEmpty"))) (fa "iiUnimported" (EVar "unimported")) (fa "iiCarried" (EVar "carried")) (fa "iiImportedReach" (EApp (EApp (EApp (EApp (EVar "importedReachOf") (EVar "mid")) (EVar "mctx")) (EVar "envs")) (EVar "marked"))) (fa "iiInheritedReach" (EApp (EApp (EApp (EVar "inheritedReachOf") (EVar "mctx")) (EVar "envs")) (EVar "mid"))))))))
(DTypeSig false "selectionsByBinding" (TyFun (TyCon "DeclEnvs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "ForeignImpl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ImplRow"))) (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ForeignImpl"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "ForeignImpl") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))))))
(DFunDef false "selectionsByBinding" ((PVar "envs") (PVar "carried") (PVar "selections")) (EBlock (DoLet false false (PVar "byInst") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "M.set") (EApp (EVar "instSeq") (EApp (EVar "fst") (EVar "c")))) (EApp (EVar "snd") (EVar "c"))) (EVar "acc")))) (EApp (EVar "M.fromList") (EListLit))) (EVar "carried"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "st") (PVar "sel")) (EMatch (ETuple (EVar "st") (EVar "sel")) (arm (PTuple (PTuple (PVar "outside") (PVar "inside")) (PTuple (PVar "binding") (PVar "row"))) () (EBlock (DoLet false false (PVar "fi") (EApp (EApp (EVar "foreignImplOf") (EVar "envs")) (EVar "row"))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EApp (EVar "instSeq") (EVar "row"))) (EVar "byInst")) (arm (PCon "Some" (PVar "kept")) () (ETuple (EVar "outside") (EApp (EApp (EApp (EVar "addOnce") (EVar "binding")) (ETuple (EVar "fi") (EVar "kept"))) (EVar "inside")))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "addOnce") (EVar "binding")) (EVar "fi")) (EVar "outside")) (EVar "inside")))))))))) (ETuple (EVar "omEmpty") (EVar "omEmpty"))) (EVar "selections")))))
(DTypeSig false "addOnce" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "String") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))))))))
(DFunDef false "addOnce" ((PVar "key") (PVar "x") (PVar "acc")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc")))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "x")))) (EVar "known")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "x") (EVar "known"))) (EVar "acc"))))))
(DTypeSig false "instSeq" (TyFun (TyCon "ImplRow") (TyCon "Int")))
(DFunDef false "instSeq" ((PVar "row")) (EApp (EVar "instRefSeq") (EApp (EVar "ieRowInst") (EVar "row"))))
(DTypeSig false "closureReachRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))))))
(DFunDef false "closureReachRows" ((PVar "mctx") (PVar "envs") (PVar "mid")) (EBlock (DoLet false false (PVar "reach") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deReach")))) (DoLet false false (PTuple (PVar "rows") PWild) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "st") (PVar "row")) (EMatch (EVar "st") (arm (PTuple (PVar "out") (PVar "seen")) () (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "row"))) (EVar "reach")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "row"))) (EVar "seen")))) (ETuple (EBinOp "::" (EVar "row") (EVar "out")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "row"))) (ELit LUnit)) (EVar "seen"))) (EVar "st")))))) (ETuple (EListLit) (EVar "omEmpty"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "initReachRef") "value"))) (DoExpr (EVar "rows"))))
(DTypeSig false "outsideClosure" (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignImpl")) (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))
(DFunDef false "outsideClosure" ((PVar "envs") (PVar "mid") (PVar "fis")) (EBlock (DoLet false false (PVar "reach") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deReach")))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "fi")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "fi") "fiModule")) (EVar "reach"))))) (EVar "fis")))))
(DTypeSig true "carriedImplReach" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))))
(DFunDef false "carriedImplReach" ((PVar "mctx") (PVar "envs") (PVar "mid")) (EBlock (DoLet false false (PVar "recorded") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "k")) (EApp (EVar "isImplKey") (EApp (EVar "fst") (EVar "k"))))) (EApp (EVar "snd") (EVar "row"))) (arm (PList) () (EVar "acc")) (arm (PVar "impls") () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "row"))) (EApp (EApp (EVar "omFromPairs") (EVar "impls")) (EVar "omEmpty"))) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EApp (EVar "closureReachRows") (EVar "mctx")) (EVar "envs")) (EVar "mid")))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "recorded")) (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EVar "m") "demOrd")) (EFieldAccess (EVar "m") "demId")) (EVar "acc")))) (EApp (EVar "M.fromList") (EListLit))) (EFieldAccess (EVar "envs") "deModules"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EApp (EVar "ieRowOrd") (EVar "row"))) (EVar "owners"))) (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "owner")) (EVar "recorded"))) (ELam ((PVar "labels")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EFieldAccess (EApp (EApp (EVar "foreignImplOf") (EVar "envs")) (EVar "row")) "fiLabel")) (EVar "labels"))) (ELam ((PVar "fis")) (EMatch (EApp (EApp (EApp (EVar "outsideClosure") (EVar "envs")) (EVar "mid")) (EVar "fis")) (arm (PList) () (EVar "None")) (arm (PVar "kept") () (EApp (EVar "Some") (ETuple (EVar "row") (EVar "kept"))))))))))))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value") "ieRows"))))))))
(DTypeSig false "isImplKey" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImplKey" ((PVar "key")) (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (ELit (LString "impl "))) (EVar "key"))))
(DTypeSig false "inheritedReachOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl")))))))))
(DFunDef false "inheritedReachOf" ((PVar "mctx") (PVar "envs") (PVar "mid")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "entry")) (EMatch (ETuple (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "fst") (EVar "entry"))) (EApp (EApp (EApp (EVar "outsideClosure") (EVar "envs")) (EVar "mid")) (EApp (EVar "snd") (EVar "entry")))) (arm (PTuple (PList (PLit (LString "default")) (PVar "iface") (PVar "method")) (PAs "kept" (PCons PWild PWild))) () (EApp (EApp (EApp (EVar "omInsert") (EVar "iface")) (EBinOp "::" (ETuple (EVar "method") (EVar "kept")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "iface")) (EVar "acc2"))))) (EVar "acc2"))) (arm PWild () (EVar "acc2"))))) (EVar "acc")) (EApp (EVar "snd") (EVar "row"))))) (EVar "omEmpty")) (EApp (EApp (EApp (EVar "closureReachRows") (EVar "mctx")) (EVar "envs")) (EVar "mid"))))
(DTypeSig false "foreignImplOf" (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "ImplRow") (TyCon "ForeignImpl"))))
(DFunDef false "foreignImplOf" ((PVar "envs") (PVar "row")) (EBlock (DoLet false false (PTuple (PVar "ir") (PVar "tys") PWild) (EApp (EVar "ieRowTriple") (EVar "row"))) (DoLet false false (PVar "ord") (EApp (EVar "ieRowOrd") (EVar "row"))) (DoExpr (ERecordCreate "ForeignImpl" ((fa "fiLabel" (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (ELit (LString "impl")) (EBinOp "::" (EFieldAccess (EVar "ir") "irName") (EApp (EApp (EVar "map") (EVar "ppTyAtom")) (EVar "tys")))))) (fa "fiModule" (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "demOrd") (EVar "ord")))) (EFieldAccess (EVar "envs") "deModules")) (arm (PCon "Some" (PVar "m")) () (EFieldAccess (EVar "m") "demId")) (arm (PCon "None") () (ELit (LString ""))))))))))
(DTypeSig false "importedReachOf" (TyFun (TyCon "String") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))))
(DFunDef false "importedReachOf" ((PVar "mid") (PVar "mctx") (PVar "envs") (PVar "marked")) (EBlock (DoLet false false (PVar "reach") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deReach")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "initReachRef") "value"))) (EVar "omEmpty"))) (DoLet false false (PVar "origins") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportOriginsRef") "value")) (DoLet false true (PVar "add") (ELam ((PVar "acc")) (ELam ((PVar "spelling")) (ELam ((PVar "definer")) (ELam ((PVar "origin")) (EMatch (EApp (EApp (EApp (EApp (EVar "reachOfImport") (EVar "mid")) (EVar "rows")) (EVar "definer")) (EVar "origin")) (arm (PList) () (EVar "acc")) (arm (PVar "impls") () (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "fi")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "fi") "fiModule")) (EVar "reach"))))) (EVar "impls")) (arm (PList) () (EVar "acc")) (arm (PVar "kept") () (EApp (EApp (EApp (EVar "omInsert") (EVar "spelling")) (EVar "kept")) (EVar "acc"))))))))))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "M.foldlWithKey") (ELam ((PVar "acc") (PVar "local") (PVar "definer")) (EApp (EApp (EApp (EApp (EVar "add") (EVar "acc")) (EVar "local")) (EVar "definer")) (EApp (EApp (EVar "optionOr") (EVar "local")) (EApp (EApp (EVar "omLookup") (EVar "local")) (EVar "origins")))))) (EVar "omEmpty")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "alias") (PVar "source")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "d")) (EMatch (EVar "d") (arm (PTuple (PVar "name") (PTuple (PVar "definer") (PVar "origin"))) () (EApp (EApp (EApp (EApp (EVar "add") (EVar "acc2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "definer")) (EVar "origin")))))) (EVar "acc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "source")) (EFieldAccess (EVar "envs") "deDefiners")))))))) (EVar "named")) (EApp (EVar "aliasImports") (EVar "marked"))))))
(DTypeSig false "reachOfImport" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl")))))))
(DFunDef false "reachOfImport" ((PVar "mid") (PVar "rows") (PVar "definer") (PVar "origin")) (EIf (EBinOp "==" (EVar "definer") (ELit (LString "core"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "omLookup") (EVar "definer")) (EVar "rows")) (arm (PCon "Some" (PVar "bindings")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupAssoc") (EVar "origin")) (EVar "bindings")))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: module `")) (EApp (EVar "$core.display") (EVar "definer"))) (ELit (LString "`, which `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "` imports `"))) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString "` from, recorded no initialisation reach")))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig true "aliasImports" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "aliasImports" ((PList)) (EListLit))
(DFunDef false "aliasImports" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "aliasImports") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "aliasImports" ((PCons (PCon "DUse" PWild (PCon "UseAlias" (PVar "path") (PVar "alias")) PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "alias") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "path"))) (EApp (EVar "aliasImports") (EVar "rest"))))
(DFunDef false "aliasImports" ((PCons PWild (PVar "rest"))) (EApp (EVar "aliasImports") (EVar "rest")))
(DTypeSig false "declaresImpl" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "declaresImpl" ((PList)) (EVar "False"))
(DFunDef false "declaresImpl" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "declaresImpl") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "declaresImpl" ((PCons (PRec "DImpl" ((rf "implOrigin" PWild)) false) PWild)) (EVar "True"))
(DFunDef false "declaresImpl" ((PCons PWild (PVar "rest"))) (EApp (EVar "declaresImpl") (EVar "rest")))
(DTypeSig false "refKey" (TyFun (TyCon "IfaceRef") (TyCon "String")))
(DFunDef false "refKey" ((PVar "r")) (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "r") "irOrigin")) (EFieldAccess (EVar "r") "irName")))
(DTypeSig false "methodIfacesOf" (TyFun (TyCon "MethodEnv") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "methodIfacesOf" ((PVar "env")) (EApp (EApp (EVar "omMapValues") (ELam ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EVar "refKey") (EApp (EVar "methodRowIface") (EVar "r"))))) (EVar "rows")))) (EFieldAccess (EVar "env") "meByName")))
(DTypeSig false "calleeIfacesOf" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "calleeIfacesOf" ((PVar "mctx")) (EBlock (DoLet false true (PVar "keysOf") (ELam ((PVar "obls")) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EApp (EVar "refKey") (EFieldAccess (EVar "o") "voIface")))) (EVar "obls")))) (DoLet false false (PVar "core") (EApp (EApp (EVar "omMapValues") (EVar "keysOf")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "coreSchemeObligationsRef") "value"))) (DoExpr (EApp (EApp (EApp (EVar "M.foldlWithKey") (ELam ((PVar "acc") (PVar "n") (PVar "obls")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "keysOf") (EVar "obls"))) (EVar "acc")))) (EVar "core")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef") "value")))))
(DTypeSig false "constrainedOf" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "constrainedOf" ((PVar "mctx")) (EBlock (DoLet false false (PVar "ids") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef") "value")) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EVar "row") (arm (PTuple (PTuple (PVar "n") (PVar "bid")) (PVar "obls")) () (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "obls")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "ids")) (EApp (EVar "Some") (EVar "bid")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")))))
(DTypeSig false "dispatchClosureOf" (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dispatchClosureOf" ((PVar "envs") (PVar "ord")) (EBlock (DoLet false false (PVar "withSupers") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EApp (EApp (EApp (EVar "addSteps") (EApp (EVar "refKey") (EApp (EVar "ceRowIface") (EVar "row")))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "s") "superOrigin")) (EFieldAccess (EVar "s") "superHead")))) (EApp (EVar "ceRowSupers") (EVar "row"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple PWild (PVar "ty") PWild) () (EApp (EApp (EVar "tyConstraintKeys") (EVar "ty")) (EListLit)))))) (EApp (EVar "ceRowMethods") (EVar "row"))))) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EFieldAccess (EVar "envs") "deIfaces") "ceRows"))) (DoLet false false (PVar "steps") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EApp (EVar "ieRowTriple") (EVar "row")) (arm (PTuple (PVar "ir") PWild (PVar "reqs")) () (EApp (EApp (EApp (EVar "addSteps") (EApp (EVar "refKey") (EVar "ir"))) (EApp (EApp (EVar "map") (ELam ((PVar "q")) (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "q") "requireOrigin")) (EFieldAccess (EVar "q") "requireHead")))) (EVar "reqs"))) (EVar "acc")))))) (EVar "withSupers")) (EApp (EApp (EVar "ieRowsVisibleAt") (EVar "ord")) (EFieldAccess (EVar "envs") "deImpls")))) (DoExpr (EApp (EApp (EApp (EVar "M.foldlWithKey") (ELam ((PVar "acc") (PVar "k") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EListLit (EVar "k"))) (EVar "omEmpty")) (EListLit))) (EVar "acc")))) (EVar "omEmpty")) (EVar "steps")))))
(DTypeSig false "addSteps" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "addSteps" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "addSteps" ((PVar "k") (PVar "ks") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "acc")) (arm (PCon "Some" (PVar "old")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "++" (EVar "ks") (EVar "old"))) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "ks")) (EVar "acc")))))
(DTypeSig false "closureFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closureFrom" (PWild (PList) PWild (PVar "out")) (EVar "out"))
(DFunDef false "closureFrom" ((PVar "steps") (PCons (PVar "k") (PVar "rest")) (PVar "seen") (PVar "out")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EVar "rest")) (EVar "seen")) (EVar "out")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "steps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EBinOp "::" (EVar "n") (EVar "acc")))) (EVar "rest")) (EVar "next"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "k") (EVar "out"))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "tyConstraintKeys" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tyConstraintKeys" ((PRec "TyCon" ((rf "tyConName" PWild)) false) (PVar "acc")) (EVar "acc"))
(DFunDef false "tyConstraintKeys" ((PCon "TyVar" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "tyConstraintKeys" ((PCon "TyApp" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "a")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "b")) (EVar "acc"))))
(DFunDef false "tyConstraintKeys" ((PCon "TyFun" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "a")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "b")) (EVar "acc"))))
(DFunDef false "tyConstraintKeys" ((PCon "TyTuple" (PVar "ts")) (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "t")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "t")) (EVar "acc2")))) (EVar "acc")) (EVar "ts")))
(DFunDef false "tyConstraintKeys" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "t")) (EVar "acc")))
(DFunDef false "tyConstraintKeys" ((PCon "TyConstrained" (PVar "cs") (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "t")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "c")) (EBinOp "::" (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "c") "constraintOrigin")) (EFieldAccess (EVar "c") "constraintHead")) (EVar "acc2")))) (EVar "acc")) (EVar "cs"))))
(DFunDef false "tyConstraintKeys" ((PCon "TyNamed" PWild (PVar "t") PWild) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "t")) (EVar "acc")))
(DFunDef false "tyConstraintKeys" ((PCon "TyQual" (PVar "t") PWild PWild) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "t")) (EVar "acc")))
(DFunDef false "tyConstraintKeys" ((PCon "TyRow" PWild PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "tyConstraintKeys" ((PCon "TyAuth" PWild PWild) (PVar "acc")) (EVar "acc"))
(DData Private "RawNode" () ((variant "RawNode" (ConNamed (field "rnodeName" (TyCon "String")) (field "rnodeLabel" (TyCon "String")) (field "rnodeKind" (TyCon "InitNodeKind")) (field "rnodeArity" (TyCon "Int")) (field "rnodeLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "rnodeBodies" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (field "rnodeKey" (TyCon "String")) (field "rnodeOrphan" (TyCon "Bool")) (field "rnodeEncls" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "InitWalk" () ((variant "InitWalk" (ConNamed (field "iwInputs" (TyCon "InitInputs")) (field "iwTop" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "iwImpls" (TyApp (TyCon "List") (TyCon "String"))) (field "iwImplsByKey" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iwOrphans" (TyApp (TyCon "List") (TyCon "String"))) (field "iwSeedPrefix" (TyCon "String")) (field "iwLocalMethods" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "rawNodes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "RawNode")))))
(DFunDef false "rawNodes" ((PVar "mid") (PVar "decls")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (ELit (LInt 0))) (EVar "decls")) (EListLit))))
(DTypeSig false "rawNodesGo" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "RawNode")))))))
(DFunDef false "rawNodesGo" (PWild PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DFunDef" PWild (PVar "n") (PVar "ps") (PVar "body") (PVar "site") PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "addClause") (EVar "n")) (EVar "ps")) (EVar "body")) (EVar "site")) (EVar "acc"))))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild) () (EBinOp "::" (EApp (EApp (EApp (EVar "bindingNode") (EVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (ETuple (EVar "ps") (EVar "body")))))) (EVar "clauses"))) (EApp (EVar "Some") (EVar "site"))) (EVar "acc2")))))) (EVar "acc")) (EVar "binds"))))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "methods" None) (rf "implOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "node") (ERecordCreate "RawNode" ((fa "rnodeName" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl#")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "")))) (fa "rnodeLabel" (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (ELit (LString "impl")) (EBinOp "::" (EVar "iface") (EApp (EApp (EVar "map") (EVar "ppTyAtom")) (EVar "tys")))))) (fa "rnodeKind" (EVar "ImplNode")) (fa "rnodeArity" (ELit (LInt 0))) (fa "rnodeLoc" (EVar "None")) (fa "rnodeBodies" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "ImplMethod" PWild (PVar "ps") (PVar "body")) () (ETuple (EVar "ps") (EVar "body")))))) (EVar "methods"))) (fa "rnodeKey" (EApp (EApp (EVar "ifaceIdentity") (EVar "implOrigin")) (EVar "iface"))) (fa "rnodeOrphan" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "declaredIn") (EVar "mid")) (EVar "implOrigin"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "headDeclaredIn") (EVar "mid"))) (EVar "tys"))))) (fa "rnodeEncls" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "ImplMethod" (PVar "n") PWild PWild) () (EVar "n"))))) (EVar "methods")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "node") (EVar "acc"))))))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DTypeSig" PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DExtern" PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PRec "DData" ((rf "dataName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DUse" PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DProp" PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DTest" PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "ps") (PVar "body"))) PWild) () (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "defaultNode") (EApp (EApp (EVar "ifaceIdentity") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "name")) (EVar "n")) (EVar "ps")) (EVar "body")) (EVar "acc2"))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EVar "acc2"))))) (EVar "acc")) (EVar "methods"))))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PRec "DTypeAlias" ((rf "tyAliasName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PRec "DNewtype" ((rf "newtypeName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DTypeSig false "addClause" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "RawNode"))))))))
(DFunDef false "addClause" ((PVar "n") (PVar "ps") (PVar "body") PWild (PCons (PVar "prev") (PVar "older"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "prev") "rnodeName") (EVar "n")) (EBinOp "/=" (EFieldAccess (EVar "prev") "rnodeKind") (EVar "ImplNode"))) (EBinOp "::" (ERecordUpdate (EVar "prev") ((fa "rnodeBodies" (EBinOp "++" (EFieldAccess (EVar "prev") "rnodeBodies") (EListLit (ETuple (EVar "ps") (EVar "body"))))))) (EVar "older")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "addClause" ((PVar "n") (PVar "ps") (PVar "body") (PVar "site") (PVar "acc")) (EBinOp "::" (EApp (EApp (EApp (EVar "bindingNode") (EVar "n")) (EListLit (ETuple (EVar "ps") (EVar "body")))) (EApp (EVar "Some") (EVar "site"))) (EVar "acc")))
(DTypeSig false "bindingNode" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "RawNode")))))
(DFunDef false "bindingNode" ((PVar "n") (PVar "bodies") (PVar "loc")) (ERecordCreate "RawNode" ((fa "rnodeName" (EVar "n")) (fa "rnodeLabel" (EVar "n")) (fa "rnodeKind" (EVar "FunctionNode")) (fa "rnodeArity" (EMatch (EVar "bodies") (arm (PCons (PTuple (PVar "ps") PWild) PWild) () (EApp (EVar "length") (EVar "ps"))) (arm (PList) () (ELit (LInt 0))))) (fa "rnodeLoc" (EVar "loc")) (fa "rnodeBodies" (EVar "bodies")) (fa "rnodeKey" (ELit (LString ""))) (fa "rnodeOrphan" (EVar "False")) (fa "rnodeEncls" (EListLit (EVar "n"))))))
(DTypeSig false "defaultNode" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "RawNode")))))))
(DFunDef false "defaultNode" ((PVar "ifaceKey") (PVar "iface") (PVar "method") (PVar "ps") (PVar "body")) (ERecordCreate "RawNode" ((fa "rnodeName" (EApp (EApp (EVar "defaultReachKey") (EVar "ifaceKey")) (EVar "method"))) (fa "rnodeLabel" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "default ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "")))) (fa "rnodeKind" (EVar "DefaultNode")) (fa "rnodeArity" (EApp (EVar "length") (EVar "ps"))) (fa "rnodeLoc" (EVar "None")) (fa "rnodeBodies" (EListLit (ETuple (EVar "ps") (EVar "body")))) (fa "rnodeKey" (EVar "ifaceKey")) (fa "rnodeOrphan" (EVar "False")) (fa "rnodeEncls" (EListLit (EVar "method"))))))
(DTypeSig false "declaredIn" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "Bool"))))
(DFunDef false "declaredIn" ((PVar "mid") (PCon "OriginModule" (PVar "m"))) (EBinOp "==" (EVar "m") (EVar "mid")))
(DFunDef false "declaredIn" (PWild PWild) (EVar "False"))
(DTypeSig false "headDeclaredIn" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PRec "TyCon" ((rf "tyConOrigin" None)) false)) (EApp (EApp (EVar "declaredIn") (EVar "mid")) (EVar "tyConOrigin")))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PCon "TyApp" (PVar "f") PWild)) (EApp (EApp (EVar "headDeclaredIn") (EVar "mid")) (EVar "f")))
(DFunDef false "headDeclaredIn" (PWild (PCon "TyVar" PWild)) (EVar "False"))
(DFunDef false "headDeclaredIn" (PWild (PCon "TyFun" PWild PWild)) (EVar "False"))
(DFunDef false "headDeclaredIn" (PWild (PCon "TyTuple" PWild)) (EVar "False"))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "headDeclaredIn") (EVar "mid")) (EVar "t")))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "headDeclaredIn") (EVar "mid")) (EVar "t")))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "headDeclaredIn") (EVar "mid")) (EVar "t")))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "headDeclaredIn") (EVar "mid")) (EVar "t")))
(DFunDef false "headDeclaredIn" (PWild (PCon "TyRow" PWild PWild PWild)) (EVar "False"))
(DFunDef false "headDeclaredIn" (PWild (PCon "TyAuth" PWild PWild)) (EVar "False"))
(DTypeSig false "localDefaults" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "localDefaults" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "localDefaults" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaults") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "localDefaults" ((PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "bodies") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "ps") (PVar "body"))) PWild) () (EListLit (ETuple (EVar "ps") (EVar "body")))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EListLit))))) (EVar "methods"))) (DoExpr (EApp (EApp (EVar "localDefaults") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "ifaceIdentity") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "bodies")) (EVar "acc"))))))
(DFunDef false "localDefaults" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaults") (EVar "rest")) (EVar "acc")))
(DTypeSig false "localDefaultNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "localDefaultNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "localDefaultNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaultNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "localDefaultNames" ((PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" PWild) PWild) () (EListLit (EVar "n"))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EListLit))))) (EVar "methods"))) (DoExpr (EApp (EApp (EVar "localDefaultNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "ifaceIdentity") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "names")) (EVar "acc"))))))
(DFunDef false "localDefaultNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaultNames") (EVar "rest")) (EVar "acc")))
(DTypeSig false "localMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "localMethodNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "localMethodNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "localMethodNames" ((PCons (PRec "DInterface" ((rf "methods" None) (rf "ifaceOrigin" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EVar "rest")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "a")))))) (EVar "acc")) (EVar "methods"))))
(DFunDef false "localMethodNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EVar "rest")) (EVar "acc")))
(DTypeSig true "initGraphOf" (TyFun (TyCon "InitInputs") (TyCon "InitGraph")))
(DFunDef false "initGraphOf" ((PVar "inputs")) (EBlock (DoLet false false (PVar "raw") (EApp (EApp (EVar "map") (EApp (EVar "classify") (EVar "inputs"))) (EApp (EApp (EVar "rawNodes") (EFieldAccess (EVar "inputs") "iiModule")) (EFieldAccess (EVar "inputs") "iiDecls")))) (DoLet false false (PVar "impls") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")))) (EVar "raw"))) (DoLet false false (PVar "w") (ERecordCreate "InitWalk" ((fa "iwInputs" (EVar "inputs")) (fa "iwTop" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "DefaultNode"))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "n") "rnodeArity")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "raw"))) (fa "iwImpls" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "rnodeName"))) (EVar "impls"))) (fa "iwImplsByKey" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "addSteps") (EFieldAccess (EVar "n") "rnodeKey")) (EListLit (EFieldAccess (EVar "n") "rnodeName"))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "impls")))) (fa "iwOrphans" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "rnodeName"))) (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "rnodeOrphan"))) (EVar "impls")))) (fa "iwSeedPrefix" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "inputs") "iiModule"))) (ELit (LString "__")))) (fa "iwLocalMethods" (EApp (EApp (EVar "localMethodNames") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty")))))) (DoLet false false (PVar "defaults") (EApp (EApp (EVar "localDefaults") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty"))) (DoLet false false (PVar "defaultNames") (EApp (EApp (EVar "localDefaultNames") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty"))) (DoLet false false (PTuple (PVar "foreign") (PVar "unimported")) (EApp (EApp (EVar "foreignNodes") (EVar "inputs")) (EApp (EVar "length") (EVar "raw")))) (DoExpr (ERecordCreate "InitGraph" ((fa "igraphNodes" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "walkNodes") (EVar "w")) (EVar "defaults")) (EVar "defaultNames")) (ELit (LInt 0))) (EVar "raw")) (EListLit)) (EVar "foreign"))) (fa "igraphNotInitialised" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeArity") (ELit (LInt 0))) (EBinOp "/=" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiExempt")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiConstrained")))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "raw"))) (fa "igraphUnimported" (EVar "unimported")))))))
(DTypeSig false "foreignNodes" (TyFun (TyCon "InitInputs") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "OrdMap") (TyCon "ForeignImpl"))))))
(DFunDef false "foreignNodes" ((PVar "inputs") (PVar "k0")) (EBlock (DoLet false false (PVar "imported") (EApp (EVar "M.entries") (EFieldAccess (EVar "inputs") "iiImportedReach"))) (DoLet false false (PVar "inherited") (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EVar "snd") (EVar "row"))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "inputs") "iiInheritedReach")))) (DoLet false false (PVar "carried") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "carriedNode") (EApp (EVar "fst") (EVar "c")))) (EVar "c")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EVar "M.entries") (EFieldAccess (EVar "inputs") "iiCarried"))))) (DoLet false false (PVar "impls") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "fi")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "unimportedNode") (EVar "fi"))) (EVar "fi")) (EVar "acc")))) (EVar "omEmpty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EVar "M.entries") (EFieldAccess (EVar "inputs") "iiUnimported"))) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "imported"))) (EVar "inherited")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "c"))))) (EApp (EVar "M.entries") (EVar "carried")))))) (DoLet false false (PVar "carriedNodes") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "n") (PTuple (PVar "fi") (PVar "fis"))) () (EApp (EApp (EApp (EApp (EVar "foreignNode") (EVar "n")) (EFieldAccess (EVar "fi") "fiLabel")) (EVar "ImportedNode")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "mention") (EApp (EVar "unimportedNode") (EVar "x"))) (EVar "ByUnimported")) (EVar "AtDeref")))) (EVar "fis"))))))) (EApp (EVar "M.entries") (EVar "carried")))) (DoLet false false (PVar "importNodes") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "n") (PVar "fis")) () (EApp (EApp (EApp (EApp (EVar "foreignNode") (EApp (EVar "importedNode") (EVar "n"))) (EVar "n")) (EVar "ImportedNode")) (EApp (EApp (EVar "map") (ELam ((PVar "fi")) (EApp (EApp (EApp (EVar "mention") (EApp (EVar "unimportedNode") (EVar "fi"))) (EVar "ByUnimported")) (EVar "AtDeref")))) (EVar "fis"))))))) (EVar "imported"))) (DoLet false false (PVar "implNodes") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "n") (PVar "fi")) () (EApp (EApp (EApp (EApp (EVar "foreignNode") (EVar "n")) (EFieldAccess (EVar "fi") "fiLabel")) (EVar "UnimportedImplNode")) (EListLit)))))) (EApp (EVar "M.entries") (EVar "impls")))) (DoExpr (ETuple (EApp (EApp (EVar "numberFrom") (EVar "k0")) (EBinOp "++" (EBinOp "++" (EVar "importNodes") (EVar "carriedNodes")) (EVar "implNodes"))) (EVar "impls")))))
(DTypeSig false "foreignNode" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "InitNodeKind") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyCon "InitNode"))))))
(DFunDef false "foreignNode" ((PVar "n") (PVar "label") (PVar "kind") (PVar "mentions")) (ERecordCreate "InitNode" ((fa "inodeName" (EVar "n")) (fa "inodeLabel" (EVar "label")) (fa "inodeKind" (EVar "kind")) (fa "inodeOrder" (ELit (LInt 0))) (fa "inodeLoc" (EVar "None")) (fa "inodeMentions" (EVar "mentions")))))
(DTypeSig false "numberFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "List") (TyCon "InitNode")))))
(DFunDef false "numberFrom" (PWild (PList)) (EListLit))
(DFunDef false "numberFrom" ((PVar "k") (PCons (PVar "n") (PVar "rest"))) (EBinOp "::" (ERecordUpdate (EVar "n") ((fa "inodeOrder" (EVar "k")))) (EApp (EApp (EVar "numberFrom") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "importedNode" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "importedNode" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "imported#")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig false "unimportedNode" (TyFun (TyCon "ForeignImpl") (TyCon "String")))
(DFunDef false "unimportedNode" ((PVar "fi")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unimported#")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fi") "fiModule"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fi") "fiLabel"))) (ELit (LString ""))))
(DTypeSig false "carriedNode" (TyFun (TyCon "ForeignImpl") (TyCon "String")))
(DFunDef false "carriedNode" ((PVar "fi")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "carried#")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fi") "fiModule"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fi") "fiLabel"))) (ELit (LString ""))))
(DTypeSig false "classify" (TyFun (TyCon "InitInputs") (TyFun (TyCon "RawNode") (TyCon "RawNode"))))
(DFunDef false "classify" ((PVar "inputs") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "FunctionNode")) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeArity") (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiConstrained")))) (ERecordUpdate (EVar "n") ((fa "rnodeKind" (EVar "ValueNode")))) (EVar "n")))
(DTypeSig false "walkNodes" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "List") (TyCon "InitNode")))))))))
(DFunDef false "walkNodes" ((PVar "w") (PVar "defaults") (PVar "defaultNames") (PVar "k0") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc"))) (clause ((PVar "k") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "walkBodies") (EVar "w")) (EFieldAccess (EVar "n") "rnodeBodies")) (EListLit))) (DoLet false false (PTuple (PVar "walked") (PVar "encls")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (ETuple (EApp (EApp (EApp (EVar "walkBodies") (EVar "w")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "rnodeKey")) (EVar "defaults")))) (EVar "own")) (EBinOp "++" (EFieldAccess (EVar "n") "rnodeEncls") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "rnodeKey")) (EVar "defaultNames"))))) (ETuple (EVar "own") (EFieldAccess (EVar "n") "rnodeEncls")))) (DoLet false false (PVar "mentions") (EBinOp "|>" (EApp (EApp (EApp (EVar "siteMentions") (EVar "w")) (EVar "encls")) (EVar "walked")) (EApp (EApp (EVar "inheritedMentions") (EVar "w")) (EVar "n")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (ERecordCreate "InitNode" ((fa "inodeName" (EFieldAccess (EVar "n") "rnodeName")) (fa "inodeLabel" (EFieldAccess (EVar "n") "rnodeLabel")) (fa "inodeKind" (EFieldAccess (EVar "n") "rnodeKind")) (fa "inodeOrder" (EVar "k")) (fa "inodeLoc" (EFieldAccess (EVar "n") "rnodeLoc")) (fa "inodeMentions" (EApp (EVar "reverseL") (EVar "mentions"))))) (EVar "acc")))))))) (EApp (EApp (EApp (EVar "go") (EVar "k0")) (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "siteMentions" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "siteMentions" ((PVar "w") (PVar "encls") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "name")) (EBlock (DoLet false false (PVar "viaCarried") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc3") (PVar "c")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EApp (EVar "carriedNode") (EApp (EVar "fst") (EVar "c")))) (EVar "ByUnimported")) (EVar "AtDeref")) (EVar "acc3")))) (EVar "acc2")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiCarried"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc3") (PVar "fi")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EApp (EVar "unimportedNode") (EVar "fi"))) (EVar "ByUnimported")) (EVar "AtDeref")) (EVar "acc3")))) (EVar "viaCarried")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiUnimported")))))))) (EVar "acc")) (EVar "encls")))
(DTypeSig false "inheritedMentions" (TyFun (TyCon "InitWalk") (TyFun (TyCon "RawNode") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "inheritedMentions" ((PVar "w") (PVar "n") (PVar "acc")) (EIf (EBinOp "/=" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "method") (PVar "fis")) () (EIf (EApp (EApp (EVar "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "method")))) (EFieldAccess (EVar "n") "rnodeEncls")) (EVar "acc2") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc3") (PVar "fi")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EApp (EVar "unimportedNode") (EVar "fi"))) (EVar "ByUnimported")) (EVar "AtDeref")) (EVar "acc3")))) (EVar "acc2")) (EVar "fis"))))))) (EVar "acc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "rnodeKey")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiInheritedReach")))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "walkBodies" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "walkBodies" ((PVar "w") (PVar "bodies") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "b")) (EMatch (EVar "b") (arm (PTuple (PVar "ps") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "CtxReturn")) (EApp (EApp (EVar "bindPats") (EVar "ps")) (EVar "omEmpty"))) (EVar "body")) (EVar "acc2")))))) (EVar "acc")) (EVar "bodies")))
(DData Private "WalkCtx" () ((variant "CtxReturn" (ConPos)) (variant "CtxGuard" (ConPos)) (variant "CtxGuardBody" (ConPos)) (variant "CtxDeref" (ConPos)) (variant "CtxDelay" (ConPos))) ())
(DTypeSig false "namePos" (TyFun (TyCon "WalkCtx") (TyCon "InitPosition")))
(DFunDef false "namePos" ((PCon "CtxReturn")) (EVar "AtDeref"))
(DFunDef false "namePos" ((PCon "CtxGuard")) (EVar "AtStore"))
(DFunDef false "namePos" ((PCon "CtxGuardBody")) (EVar "AtGuard"))
(DFunDef false "namePos" ((PCon "CtxDeref")) (EVar "AtDeref"))
(DFunDef false "namePos" ((PCon "CtxDelay")) (EVar "AtDelay"))
(DTypeSig false "evalCtx" (TyFun (TyCon "WalkCtx") (TyCon "WalkCtx")))
(DFunDef false "evalCtx" ((PCon "CtxReturn")) (EVar "CtxDeref"))
(DFunDef false "evalCtx" ((PCon "CtxGuard")) (EVar "CtxDeref"))
(DFunDef false "evalCtx" ((PCon "CtxGuardBody")) (EVar "CtxGuardBody"))
(DFunDef false "evalCtx" ((PCon "CtxDeref")) (EVar "CtxDeref"))
(DFunDef false "evalCtx" ((PCon "CtxDelay")) (EVar "CtxDelay"))
(DTypeSig false "componentCtx" (TyFun (TyCon "WalkCtx") (TyCon "WalkCtx")))
(DFunDef false "componentCtx" ((PCon "CtxReturn")) (EVar "CtxGuard"))
(DFunDef false "componentCtx" ((PCon "CtxGuard")) (EVar "CtxGuard"))
(DFunDef false "componentCtx" ((PCon "CtxGuardBody")) (EVar "CtxGuardBody"))
(DFunDef false "componentCtx" ((PCon "CtxDeref")) (EVar "CtxDeref"))
(DFunDef false "componentCtx" ((PCon "CtxDelay")) (EVar "CtxDelay"))
(DTypeSig false "lambdaCtx" (TyFun (TyCon "WalkCtx") (TyCon "WalkCtx")))
(DFunDef false "lambdaCtx" ((PCon "CtxReturn")) (EVar "CtxGuardBody"))
(DFunDef false "lambdaCtx" ((PCon "CtxGuard")) (EVar "CtxGuardBody"))
(DFunDef false "lambdaCtx" ((PCon "CtxGuardBody")) (EVar "CtxGuardBody"))
(DFunDef false "lambdaCtx" ((PCon "CtxDeref")) (EVar "CtxDeref"))
(DFunDef false "lambdaCtx" ((PCon "CtxDelay")) (EVar "CtxDelay"))
(DTypeSig false "isGuarded" (TyFun (TyCon "WalkCtx") (TyCon "Bool")))
(DFunDef false "isGuarded" ((PCon "CtxReturn")) (EVar "True"))
(DFunDef false "isGuarded" ((PCon "CtxGuard")) (EVar "True"))
(DFunDef false "isGuarded" ((PCon "CtxGuardBody")) (EVar "False"))
(DFunDef false "isGuarded" ((PCon "CtxDeref")) (EVar "False"))
(DFunDef false "isGuarded" ((PCon "CtxDelay")) (EVar "False"))
(DTypeSig false "walk" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walk" (PWild PWild PWild (PCon "ELit" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVar" (PVar "n")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkApp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ELam" (PVar "ps") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "lambdaCtx") (EVar "ctx"))) (EApp (EApp (EVar "bindPats") (EVar "ps")) (EVar "bound"))) (EVar "body")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ELet" PWild (PVar "r") (PVar "p") (PVar "e1") (PVar "e2")) (PVar "acc")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "after")) (EVar "e2")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e1")) (EVar "acc"))))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMatch" (PVar "e0") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkArms") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "arms")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "c")) (EVar "acc")))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild) (PVar "acc")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "l")) (EVar "acc"))) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiBinopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "l")) (EVar "acc"))))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EUnOp" (PVar "op") (PVar "x") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiUnopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "x")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "l")) (EVar "acc")))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EFieldAccess" (PVar "e0") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ETuple" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EListLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EArrayLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERangeList" (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "a")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERangeArray" (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "a")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ESlice" (PVar "a") (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "slice"))) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EListLit (EVar "a") (EVar "lo") (EVar "hi"))) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ELetGroup" (PVar "binds") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "b2") (PVar "lb")) (EMatch (EVar "lb") (arm (PCon "LetBind" (PVar "n") PWild PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "b2")))))) (EVar "bound")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "inner")) (EVar "body")) (EApp (EApp (EApp (EApp (EApp (EVar "walkLetBinds") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "inner")) (EVar "binds")) (EVar "acc"))))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ESection" (PVar "s")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkSection") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "s")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EIndex" (PVar "a") (PVar "i")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "index"))) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EListLit (EVar "a") (EVar "i"))) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EHeadAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDo" (PVar "deferred") (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (EIf (EVar "deferred") (ELit (LString "deferThen")) (ELit (LString "andThen")))) (EApp (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "stmts")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EStringInterp" (PVar "parts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "display"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "p")) (EMatch (EVar "p") (arm (PCon "InterpStr" PWild) () (EVar "acc2")) (arm (PCon "InterpExpr" (PVar "e0")) () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc2")))))) (EVar "acc")) (EVar "parts"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "a")) (EMatch (EVar "a") (arm (PCon "GuardArm" (PVar "gs") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "walkGuarded") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "gs")) (EVar "body")) (EVar "acc2")))))) (EVar "acc")) (EVar "arms")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERecordCreate" PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVariantUpdate" PWild (PVar "e0") (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "fromEntries"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "kv")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EApp (EVar "snd") (EVar "kv"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EApp (EVar "fst") (EVar "kv"))) (EVar "acc2"))))) (EVar "acc")) (EVar "kvs"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "fromEntries"))) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EAsPat" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodRef" (PVar "n")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (ELit (LString ""))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictApp" (PVar "n")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "dictRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarAt" (PVar "n") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarId" (PVar "n") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodAt" (PVar "m") (PVar "seed") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "m")) (EVar "seed")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictAt" (PVar "n") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "dictRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ELoc" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDoOrigin" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") PWild (PCon "ENumLit" PWild PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "Some") (ELit (LString "fromInt")))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") PWild (PCon "EWideLit" PWild PWild PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "Some") (ELit (LString "fromInt")))) (EVar "acc")))
(DTypeSig false "walkAll" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkAll" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "es") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e")) (EVar "acc2")))) (EVar "acc")) (EVar "es")))
(DTypeSig false "walkFields" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkFields" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "fs") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "f")) (EMatch (EVar "f") (arm (PCon "FieldAssign" PWild (PVar "e")) () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e")) (EVar "acc2")))))) (EVar "acc")) (EVar "fs")))
(DTypeSig false "walkLetBinds" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkLetBinds" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "binds") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" PWild (PVar "clauses") PWild PWild) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc3") (PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EApp (EApp (EVar "bindPats") (EVar "ps")) (EVar "bound"))) (EVar "body")) (EVar "acc3")))))) (EVar "acc2")) (EVar "clauses")))))) (EVar "acc")) (EVar "binds")))
(DTypeSig false "walkArms" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkArms" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "arms") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "a")) (EMatch (EVar "a") (arm (PCon "Arm" (PVar "p") (PVar "gs") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "walkGuarded") (EVar "w")) (EVar "ctx")) (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (EVar "gs")) (EVar "body")) (EVar "acc2")))))) (EVar "acc")) (EVar "arms")))
(DTypeSig false "walkGuarded" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))))
(DFunDef false "walkGuarded" ((PVar "w") (PVar "ctx") (PVar "bound0") (PVar "xs0") (PVar "body") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "bound") (PList) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "body")) (EVar "acc"))) (clause ((PVar "bound") (PCons (PCon "GBool" (PVar "e")) (PVar "gs")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EVar "bound")) (EVar "gs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "gs")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (EVar "gs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "walkStmts" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkStmts" ((PVar "w") (PVar "ctx") (PVar "bound0") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EVar "acc")) (clause ((PVar "bound") (PList (PCon "DoExpr" (PVar "e"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e")) (EVar "acc"))) (clause ((PVar "bound") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "DoLet" PWild (PVar "r") (PVar "p") (PVar "e") PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "after")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e")) (EVar "acc")))))) (clause ((PVar "bound") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "bound"))) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "DoFieldAssign" PWild PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "walkSection" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Section") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecBare" (PVar "op")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EVar "acc")))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecRight" (PVar "op") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecLeft" (PVar "e") (PVar "op")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "sectionOp" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "sectionOp" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "op") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiBinopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiUnopMethod") (EVar "op"))) (EVar "acc")))))
(DData Private "AppShape" () ((variant "ShapeCtor" (ConPos)) (variant "ShapePartial" (ConPos)) (variant "ShapeDefer" (ConPos)) (variant "ShapeCall" (ConPos))) ())
(DTypeSig false "spine" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "spine" ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "args")) (EApp (EApp (EVar "spine") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args"))))
(DFunDef false "spine" ((PCon "ELoc" PWild (PVar "e")) (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EVar "args")))
(DFunDef false "spine" ((PCon "EDoOrigin" PWild (PVar "e")) (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EVar "args")))
(DFunDef false "spine" ((PCon "EHeadAnnot" (PVar "e") PWild) (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EVar "args")))
(DFunDef false "spine" ((PCon "EAnnot" (PVar "e") PWild) (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EVar "args")))
(DFunDef false "spine" ((PVar "e") (PVar "args")) (ETuple (EVar "e") (EVar "args")))
(DTypeSig false "walkApp" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkApp" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "e") (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "appShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "hd")) (EApp (EVar "length") (EVar "args"))) (arm (PCon "ShapeCtor") () (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "args")) (EVar "acc"))) (arm (PCon "ShapePartial") () (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "hd")) (EVar "acc")))) (arm (PCon "ShapeDefer") () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "a")) (EApp (EApp (EApp (EApp (EVar "walkDeferArg") (EVar "w")) (EVar "bound")) (EVar "a")) (EVar "acc2")))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "hd")) (EVar "acc"))) (EVar "args"))) (arm (PCon "ShapeCall") () (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "hd")) (EVar "acc"))))))))
(DTypeSig false "walkDeferArg" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "walkDeferArg" ((PVar "w") (PVar "bound") (PVar "a") (PVar "acc")) (EMatch (EApp (EVar "directLambda") (EVar "a")) (arm (PCon "Some" (PTuple (PVar "ps") (PVar "body"))) () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "CtxDelay")) (EApp (EApp (EVar "bindPats") (EVar "ps")) (EVar "bound"))) (EVar "body")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "CtxDeref")) (EVar "bound")) (EVar "a")) (EVar "acc")))))
(DTypeSig false "directLambda" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))
(DFunDef false "directLambda" ((PCon "ELam" (PVar "ps") (PVar "body"))) (EApp (EVar "Some") (ETuple (EVar "ps") (EVar "body"))))
(DFunDef false "directLambda" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "directLambda") (EVar "e")))
(DFunDef false "directLambda" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "directLambda") (EVar "e")))
(DFunDef false "directLambda" (PWild) (EVar "None"))
(DTypeSig false "appShape" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyCon "AppShape")))))))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVar" (PVar "n")) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarId" (PVar "n") PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarAt" (PVar "n") PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictAt" (PVar "n") PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodAt" (PVar "m") (PLit (LString "")) PWild) PWild) (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EApp (EApp (EApp (EVar "isPreludeDefer") (EVar "w")) (EVar "bound")) (EVar "m"))) (EVar "ShapeDefer") (EVar "ShapeCall")))
(DFunDef false "appShape" (PWild PWild PWild PWild PWild) (EVar "ShapeCall"))
(DTypeSig false "nameShape" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "AppShape")))))))
(DFunDef false "nameShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "nargs")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "ShapeCall") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (arm (PCon "Some" (PVar "arity")) () (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EBinOp "<" (EVar "nargs") (EVar "arity"))) (EVar "ShapePartial") (EVar "ShapeCall"))) (arm (PCon "None") () (EIf (EApp (EVar "isCtorName") (EVar "n")) (EVar "ShapeCtor") (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EApp (EApp (EApp (EVar "isPreludeDefer") (EVar "w")) (EVar "bound")) (EVar "n"))) (EVar "ShapeDefer") (EVar "ShapeCall"))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "isPreludeDefer" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isPreludeDefer" ((PVar "w") (PVar "bound") (PVar "n")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "$core."))) (EVar "n")) (arm (PCon "Some" (PVar "bare")) () (EApp (EVar "isDeferSpelling") (EVar "bare"))) (arm (PCon "None") () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDeferSpelling") (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwLocalMethods")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiImportedValues")))))))
(DTypeSig false "isDeferSpelling" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDeferSpelling" ((PLit (LString "deferThen"))) (EVar "True"))
(DFunDef false "isDeferSpelling" ((PLit (LString "deferMap"))) (EVar "True"))
(DFunDef false "isDeferSpelling" ((PLit (LString "deferAp"))) (EVar "True"))
(DFunDef false "isDeferSpelling" ((PLit (LString "deferFlatMap"))) (EVar "True"))
(DFunDef false "isDeferSpelling" (PWild) (EVar "False"))
(DTypeSig false "isCtorName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorName" ((PVar "n")) (EMatch (EApp (EVar "nextChar") (EApp (EVar "startCursor") (EVar "n"))) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PTuple (PVar "c") PWild)) () (EIf (EApp (EVar "not") (EApp (EVar "charIsUpper") (EVar "c"))) (EVar "False") (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "."))) (EVar "n")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" PWild) () (EMatch (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "n"))) (arm (PCon "Some" (PVar "seg")) () (EApp (EVar "isCtorName") (EVar "seg"))) (arm (PCon "None") () (EVar "False")))))))))
(DTypeSig false "bareSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareSpelling" ((PVar "n")) (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "$core."))) (EVar "n"))))
(DTypeSig false "mention" (TyFun (TyCon "String") (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyCon "InitMention")))))
(DFunDef false "mention" ((PVar "t") (PVar "k") (PVar "p")) (ERecordCreate "InitMention" ((fa "mentionTarget" (EVar "t")) (fa "mentionKind" (EVar "k")) (fa "mentionPosition" (EVar "p")))))
(DTypeSig false "nameRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "nameRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "acc") (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "n")) (EVar "ByName")) (EApp (EVar "namePos") (EVar "ctx"))) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "viaMethod") (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "n")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "ByDispatch")) (EVar "pos")) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "importedRef") (EVar "w")) (EVar "pos")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "foreignRef") (EVar "w")) (EVar "pos")) (EVar "n")) (EVar "viaMethod"))))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "dictRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "dictRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "acc") (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "n")) (EVar "ByName")) (EApp (EVar "namePos") (EVar "ctx"))) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "viaDict") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiCalleeIfaces")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "ByDispatch")) (EVar "pos")) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "ByDispatch")) (EVar "pos")) (EVar "acc"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "importedRef") (EVar "w")) (EVar "pos")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "foreignRef") (EVar "w")) (EVar "pos")) (EVar "n")) (EVar "viaDict"))))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "methodRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))))
(DFunDef false "methodRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "m") (PVar "seed") (PVar "acc")) (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "asName") (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EVar "w") "iwTop")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "bound")))) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "m")) (EVar "ByName")) (EVar "pos")) (EVar "acc")) (EVar "acc"))) (DoLet false false (PVar "viaSeed") (EIf (EBinOp "==" (EVar "seed") (ELit (LString ""))) (EVar "asName") (EMatch (EApp (EApp (EVar "stripPrefix") (EFieldAccess (EVar "w") "iwSeedPrefix")) (EVar "seed")) (arm (PCon "Some" (PVar "local")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "local")) (EFieldAccess (EVar "w") "iwTop")))) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "local")) (EVar "ByName")) (EVar "pos")) (EVar "asName"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "foreignRef") (EVar "w")) (EVar "pos")) (EVar "seed")) (EVar "asName")))))) (DoExpr (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "ByDispatch")) (EVar "pos")) (EVar "keys")) (EVar "viaSeed"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "ByDispatch")) (EVar "pos")) (EVar "viaSeed")))))))
(DTypeSig false "sugarMethodRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "sugarMethodRef" ((PVar "w") (PVar "ctx") (PVar "m") (PVar "acc")) (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "ByDispatch")) (EApp (EVar "namePos") (EApp (EVar "evalCtx") (EVar "ctx")))) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "ByDispatch")) (EApp (EVar "namePos") (EApp (EVar "evalCtx") (EVar "ctx")))) (EVar "acc")))))
(DTypeSig false "operatorRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "operatorRef" (PWild PWild (PCon "None") (PVar "acc")) (EVar "acc"))
(DFunDef false "operatorRef" ((PVar "w") (PVar "ctx") (PCon "Some" (PVar "m")) (PVar "acc")) (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "ByOperator")) (EApp (EVar "namePos") (EApp (EVar "evalCtx") (EVar "ctx")))) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "foreignRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitPosition") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "foreignRef" ((PVar "w") (PVar "pos") (PVar "n") (PVar "acc")) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "w") "iwOrphans")) (EApp (EVar "isCtorName") (EVar "n"))) (EVar "acc") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "o")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "o")) (EVar "ByOrphan")) (EVar "pos")) (EVar "acc2")))) (EVar "acc")) (EFieldAccess (EVar "w") "iwOrphans"))))
(DTypeSig false "importedRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitPosition") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "importedRef" ((PVar "w") (PVar "pos") (PVar "n") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiImportedReach")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EApp (EVar "importedNode") (EVar "n"))) (EVar "ByUnimported")) (EVar "pos")) (EVar "acc")) (EVar "acc")))
(DTypeSig false "methodKeys" (TyFun (TyCon "InitWalk") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "methodKeys" ((PVar "w") (PVar "n")) (EBlock (DoLet false false (PVar "table") (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiMethodIfaces")) (DoLet false false (PVar "bare") (EApp (EVar "bareSpelling") (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "bare")) (EVar "table")) (arm (PCon "Some" (PVar "keys")) () (EApp (EVar "Some") (EVar "keys"))) (arm (PCon "None") () (EMatch (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "bare"))) (arm (PCon "Some" (PVar "seg")) ((GBool (EBinOp "/=" (EVar "seg") (EVar "bare")))) (EApp (EApp (EVar "omLookup") (EVar "seg")) (EVar "table"))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "dispatchTo" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "dispatchTo" ((PVar "w") (PVar "kind") (PVar "pos") (PVar "keys") (PVar "acc")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "w") "iwImpls")) (EVar "acc") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "key")) (EApp (EApp (EApp (EApp (EApp (EVar "dispatchKey") (EVar "w")) (EVar "kind")) (EVar "pos")) (EVar "key")) (EVar "acc2")))) (EVar "acc")) (EVar "keys"))))
(DTypeSig false "dispatchKey" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "dispatchKey" ((PVar "w") (PVar "kind") (PVar "pos") (PVar "key") (PVar "acc")) (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "kind")) (EVar "pos")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "closure") (EApp (EApp (EVar "optionOr") (EListLit (EVar "key"))) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiDispatchClosure")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "kind")) (EVar "pos")) (EVar "acc2")) (EApp (EApp (EApp (EApp (EVar "toImpls") (EIf (EBinOp "==" (EVar "k") (EVar "key")) (EVar "kind") (EVar "ByClosure"))) (EVar "pos")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "w") "iwImplsByKey")))) (EVar "acc2"))))) (EApp (EApp (EApp (EApp (EVar "toImpls") (EVar "kind")) (EVar "pos")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (ELit (LString ""))) (EFieldAccess (EVar "w") "iwImplsByKey")))) (EVar "acc"))) (EVar "closure")))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "toEvery" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "toEvery" ((PVar "w") (PVar "kind") (PVar "pos") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "toImpls") (EVar "kind")) (EVar "pos")) (EFieldAccess (EVar "w") "iwImpls")) (EVar "acc")))
(DTypeSig false "toImpls" (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "toImpls" ((PVar "kind") (PVar "pos") (PVar "impls") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "i")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "i")) (EVar "kind")) (EVar "pos")) (EVar "acc2")))) (EVar "acc")) (EVar "impls")))
(DTypeSig false "bindPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPats" ((PVar "ps") (PVar "bound")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "patBoundNames")) (EVar "ps"))) (EVar "bound")))
(DTypeSig false "bindPat" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPat" ((PVar "p") (PVar "bound")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBoundNames") (EVar "p"))) (EVar "bound")))
(DTypeSig true "initOrder" (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "initOrder" ((PVar "g")) (EApp (EApp (EApp (EVar "orderOf") (EVar "None")) (EApp (EVar "initialisedValues") (EVar "g"))) (EVar "g")))
(DTypeSig false "orderOf" (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "orderOf" (PWild (PList) PWild) (EListLit))
(DFunDef false "orderOf" (PWild (PList (PVar "v")) PWild) (EListLit (EFieldAccess (EVar "v") "inodeName")))
(DFunDef false "orderOf" ((PVar "shared") (PVar "values") (PVar "g")) (EBlock (DoLet false false (PVar "adj") (EMatch (EVar "shared") (arm (PCon "Some" (PVar "r")) () (EFieldAccess (EVar "r") "mrAdj")) (arm (PCon "None") () (EApp (EVar "adjacency") (EVar "g"))))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "reachedFrom") (EVar "adj")) (EVar "values")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoLet false false (PVar "compOf") (EMatch (EVar "shared") (arm (PCon "Some" (PVar "r")) () (EFieldAccess (EVar "r") "mrComp")) (arm (PCon "None") () (EFieldAccess (EApp (EApp (EVar "mayReachOver") (EVar "adj")) (EVar "reached")) "mrComp")))) (DoExpr (EApp (EApp (EApp (EVar "orderOver") (EVar "compOf")) (EVar "reached")) (EVar "g")))))
(DTypeSig false "orderOver" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "orderOver" ((PVar "compOf") (PVar "nodes") (PVar "g")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EApp (EVar "componentMembers") (EVar "compOf")) (EApp (EVar "reverseL") (EVar "nodes"))) (EVar "empty"))) (DoLet false false (PVar "deps") (EApp (EApp (EApp (EVar "componentDeps") (EVar "compOf")) (EVar "nodes")) (EVar "empty"))) (DoLet false false (PVar "indegree") (EApp (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "ds")) (EApp (EVar "M.size") (EVar "ds")))) (EVar "deps"))) (DoLet false false (PVar "dependents") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "s") (PVar "ds") (PVar "acc")) (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "d") PWild (PVar "acc2")) (EApp (EApp (EApp (EVar "M.set") (EVar "d")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "acc2"))))) (EVar "acc2")))) (EVar "acc")) (EVar "ds")))) (EVar "empty")) (EVar "deps"))) (DoLet false false (PVar "ready") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "s") (PVar "ms") (PVar "acc")) (EIf (EBinOp "==" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "indegree"))) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "M.set") (EApp (EVar "firstOrder") (EVar "ms"))) (EVar "s")) (EVar "acc")) (EVar "acc")))) (EVar "empty")) (EVar "members"))) (DoExpr (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kahn") (EVar "g")) (EVar "members")) (EVar "dependents")) (EVar "indegree")) (EVar "ready")) (EListLit))))))
(DTypeSig false "reachedFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "List") (TyCon "InitNode"))))))
(DFunDef false "reachedFrom" ((PVar "adj") (PVar "roots") (PVar "nodes")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EApp (EVar "reachClosure") (EVar "adj")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "inodeName"))) (EVar "roots"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "inodeName")) (EVar "seen")))) (EVar "nodes")))))
(DTypeSig false "reachClosure" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "reachClosure" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "reachClosure" ((PVar "adj") (PCons (PVar "x") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "seen")) (EApp (EApp (EApp (EVar "reachClosure") (EVar "adj")) (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "reachClosure") (EVar "adj")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EBinOp "::" (EVar "t") (EVar "acc")))) (EVar "rest")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "adj"))))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "seen"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DData Private "MayReach" () ((variant "MayReach" (ConNamed (field "mrAdj" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "mrComp" (TyApp (TyCon "OrdMap") (TyCon "Int")))))) ())
(DTypeSig false "mayReach" (TyFun (TyCon "InitGraph") (TyCon "MayReach")))
(DFunDef false "mayReach" ((PVar "g")) (EApp (EApp (EVar "mayReachOver") (EApp (EVar "adjacency") (EVar "g"))) (EFieldAccess (EVar "g") "igraphNodes")))
(DTypeSig false "adjacency" (TyFun (TyCon "InitGraph") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "adjacency" ((PVar "g")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "inodeName") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mentionTarget"))) (EFieldAccess (EVar "n") "inodeMentions"))))) (EFieldAccess (EVar "g") "igraphNodes"))) (EVar "omEmpty")))
(DTypeSig false "mayReachOver" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyCon "MayReach"))))
(DFunDef false "mayReachOver" ((PVar "adj") (PVar "nodes")) (ERecordCreate "MayReach" ((fa "mrAdj" (EVar "adj")) (fa "mrComp" (EApp (EApp (EApp (EVar "componentIndex") (EApp (EApp (EVar "tarjanSCCs") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "inodeName"))) (EVar "nodes"))) (EVar "adj"))) (ELit (LInt 0))) (EVar "omEmpty"))))))
(DTypeSig false "componentIndex" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "componentIndex" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "componentIndex" ((PCons (PVar "c") (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "componentIndex") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "i")) (EVar "a")))) (EVar "acc")) (EVar "c"))))
(DTypeSig false "componentMembers" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode")))))))
(DFunDef false "componentMembers" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "componentMembers" ((PVar "compOf") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EVar "compOf")))) (DoExpr (EApp (EApp (EApp (EVar "componentMembers") (EVar "compOf")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "c")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "c")) (EVar "acc"))))) (EVar "acc"))))))
(DTypeSig false "componentDeps" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "componentDeps" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "componentDeps" ((PVar "compOf") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EVar "compOf")))) (DoLet false false (PVar "mine") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "s") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "compOf")) (arm (PCon "Some" (PVar "d")) () (EIf (EBinOp "==" (EVar "d") (EVar "c")) (EVar "s") (EApp (EApp (EApp (EVar "M.set") (EVar "d")) (ELit LUnit)) (EVar "s")))) (arm (PCon "None") () (EVar "s"))))) (EApp (EApp (EVar "optionOr") (EVar "empty")) (EApp (EApp (EVar "M.get") (EVar "c")) (EVar "acc")))) (EFieldAccess (EVar "n") "inodeMentions"))) (DoExpr (EApp (EApp (EApp (EVar "componentDeps") (EVar "compOf")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "c")) (EVar "mine")) (EVar "acc"))))))
(DTypeSig false "firstOrder" (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyCon "Int")))
(DFunDef false "firstOrder" ((PList)) (ELit (LInt 0)))
(DFunDef false "firstOrder" ((PCons (PVar "n") PWild)) (EFieldAccess (EVar "n") "inodeOrder"))
(DTypeSig false "kahn" (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "kahn" ((PVar "g") (PVar "members") (PVar "dependents") (PVar "indegree") (PVar "ready") (PVar "out")) (EMatch (EApp (EVar "M.minView") (EVar "ready")) (arm (PCon "None") () (EVar "out")) (arm (PCon "Some" (PTuple PWild (PVar "s") (PVar "rest"))) () (EBlock (DoLet false false (PVar "ms") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "members")))) (DoLet false false (PVar "out2") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ValueNode")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "g") "igraphNotInitialised")))) (EBinOp "::" (EFieldAccess (EVar "n") "inodeName") (EVar "acc")) (EVar "acc")))) (EVar "out")) (EVar "ms"))) (DoLet false false (PTuple (PVar "indegree2") (PVar "ready2")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "st") (PVar "d")) (EMatch (EVar "st") (arm (PTuple (PVar "deg") (PVar "rdy")) () (EBlock (DoLet false false (PVar "left") (EBinOp "-" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "deg"))) (ELit (LInt 1)))) (DoLet false false (PVar "deg2") (EApp (EApp (EApp (EVar "M.set") (EVar "d")) (EVar "left")) (EVar "deg"))) (DoExpr (EIf (EBinOp "==" (EVar "left") (ELit (LInt 0))) (ETuple (EVar "deg2") (EApp (EApp (EApp (EVar "M.set") (EApp (EVar "firstOrder") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "members"))))) (EVar "d")) (EVar "rdy"))) (ETuple (EVar "deg2") (EVar "rdy"))))))))) (ETuple (EVar "indegree") (EVar "rest"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "dependents"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kahn") (EVar "g")) (EVar "members")) (EVar "dependents")) (EVar "indegree2")) (EVar "ready2")) (EVar "out2")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "Constraint" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "Loc" false) (mem "MethodDefault" true) (mem "Pat" true) (mem "Require" true) (mem "Section" true) (mem "Super" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UsePath" true) (mem "ifaceIdentity" false) (mem "patBoundNames" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "nextChar" false) (mem "split" false) (mem "startCursor" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "renderAtoms" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Scheme" true) (mem "VecObl" true) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ceRowIface" false) (mem "ceRowMethods" false) (mem "ceRowSupers" false) (mem "ieRowInst" false) (mem "ieRowOrd" false) (mem "ieRowTriple" false) (mem "ieRowsVisibleAt" false) (mem "instRefSeq" false) (mem "methodRowIface" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ClassEnv" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "ForeignImpl" true) (mem "ImplRow" false) (mem "MethodEnv" true) (mem "ModuleBindings" true) (mem "ModuleCtx" true) (mem "ModuleSeed" true))))
(DData Public "InitInputs" () ((variant "InitInputs" (ConNamed (field "iiModule" (TyCon "String")) (field "iiDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "iiSchemes" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "iiMethodIfaces" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiDispatchClosure" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiCalleeIfaces" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiBinopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "iiUnopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "iiImportedValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iiConstrained" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iiExempt" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iiUnimported" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ForeignImpl")))) (field "iiCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "ForeignImpl") (TyApp (TyCon "List") (TyCon "ForeignImpl")))))) (field "iiImportedReach" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ForeignImpl")))) (field "iiInheritedReach" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))))) ())
(DData Public "InitPosition" () ((variant "AtDeref" (ConPos)) (variant "AtStore" (ConPos)) (variant "AtGuard" (ConPos)) (variant "AtDelay" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitPosition")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "AtDeref") (PCon "AtDeref")) () (EVar "True")) (arm (PTuple (PCon "AtStore") (PCon "AtStore")) () (EVar "True")) (arm (PTuple (PCon "AtGuard") (PCon "AtGuard")) () (EVar "True")) (arm (PTuple (PCon "AtDelay") (PCon "AtDelay")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitPosition")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "AtDeref") () (ELit (LString "AtDeref"))) (arm (PCon "AtStore") () (ELit (LString "AtStore"))) (arm (PCon "AtGuard") () (ELit (LString "AtGuard"))) (arm (PCon "AtDelay") () (ELit (LString "AtDelay")))))))
(DData Public "InitEdgeKind" () ((variant "ByName" (ConPos)) (variant "ByDispatch" (ConPos)) (variant "ByOperator" (ConPos)) (variant "ByOrphan" (ConPos)) (variant "ByClosure" (ConPos)) (variant "ByUnimported" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitEdgeKind")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "ByName") (PCon "ByName")) () (EVar "True")) (arm (PTuple (PCon "ByDispatch") (PCon "ByDispatch")) () (EVar "True")) (arm (PTuple (PCon "ByOperator") (PCon "ByOperator")) () (EVar "True")) (arm (PTuple (PCon "ByOrphan") (PCon "ByOrphan")) () (EVar "True")) (arm (PTuple (PCon "ByClosure") (PCon "ByClosure")) () (EVar "True")) (arm (PTuple (PCon "ByUnimported") (PCon "ByUnimported")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitEdgeKind")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "ByName") () (ELit (LString "ByName"))) (arm (PCon "ByDispatch") () (ELit (LString "ByDispatch"))) (arm (PCon "ByOperator") () (ELit (LString "ByOperator"))) (arm (PCon "ByOrphan") () (ELit (LString "ByOrphan"))) (arm (PCon "ByClosure") () (ELit (LString "ByClosure"))) (arm (PCon "ByUnimported") () (ELit (LString "ByUnimported")))))))
(DData Public "InitMention" () ((variant "InitMention" (ConNamed (field "mentionTarget" (TyCon "String")) (field "mentionKind" (TyCon "InitEdgeKind")) (field "mentionPosition" (TyCon "InitPosition"))))) ())
(DImpl true "Eq" ((TyCon "InitMention")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "InitMention" ((rf "mentionTarget" (PVar "__a0")) (rf "mentionKind" (PVar "__a1")) (rf "mentionPosition" (PVar "__a2"))) false) (PRec "InitMention" ((rf "mentionTarget" (PVar "__b0")) (rf "mentionKind" (PVar "__b1")) (rf "mentionPosition" (PVar "__b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))) (EApp (EApp (EVar "$core.eq") (EVar "__a2")) (EVar "__b2"))))))))
(DImpl true "Debug" ((TyCon "InitMention")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "InitMention" ((rf "mentionTarget" (PVar "__a0")) (rf "mentionKind" (PVar "__a1")) (rf "mentionPosition" (PVar "__a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InitMention {")) (ELit (LString " mentionTarget = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", mentionKind = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString ", mentionPosition = "))) (EApp (EVar "$core.debug") (EVar "__a2"))) (ELit (LString " }"))))))))
(DData Public "InitNodeKind" () ((variant "ValueNode" (ConPos)) (variant "FunctionNode" (ConPos)) (variant "ImplNode" (ConPos)) (variant "ImportedNode" (ConPos)) (variant "UnimportedImplNode" (ConPos)) (variant "DefaultNode" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitNodeKind")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "ValueNode") (PCon "ValueNode")) () (EVar "True")) (arm (PTuple (PCon "FunctionNode") (PCon "FunctionNode")) () (EVar "True")) (arm (PTuple (PCon "ImplNode") (PCon "ImplNode")) () (EVar "True")) (arm (PTuple (PCon "ImportedNode") (PCon "ImportedNode")) () (EVar "True")) (arm (PTuple (PCon "UnimportedImplNode") (PCon "UnimportedImplNode")) () (EVar "True")) (arm (PTuple (PCon "DefaultNode") (PCon "DefaultNode")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitNodeKind")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "ValueNode") () (ELit (LString "ValueNode"))) (arm (PCon "FunctionNode") () (ELit (LString "FunctionNode"))) (arm (PCon "ImplNode") () (ELit (LString "ImplNode"))) (arm (PCon "ImportedNode") () (ELit (LString "ImportedNode"))) (arm (PCon "UnimportedImplNode") () (ELit (LString "UnimportedImplNode"))) (arm (PCon "DefaultNode") () (ELit (LString "DefaultNode")))))))
(DData Public "InitNode" () ((variant "InitNode" (ConNamed (field "inodeName" (TyCon "String")) (field "inodeLabel" (TyCon "String")) (field "inodeKind" (TyCon "InitNodeKind")) (field "inodeOrder" (TyCon "Int")) (field "inodeLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "inodeMentions" (TyApp (TyCon "List") (TyCon "InitMention")))))) ())
(DData Public "InitGraph" () ((variant "InitGraph" (ConNamed (field "igraphNodes" (TyApp (TyCon "List") (TyCon "InitNode"))) (field "igraphNotInitialised" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "igraphUnimported" (TyApp (TyCon "OrdMap") (TyCon "ForeignImpl")))))) ())
(DData Public "InitViolation" () ((variant "ImpureValue" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "CyclicValue" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnimportedImpl" (ConPos (TyCon "String") (TyCon "ForeignImpl") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig true "checkInitRules" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "checkInitRules" ((PVar "inputs") (PVar "g")) (EBlock (DoLet false false (PVar "values") (EApp (EVar "initialisedValues") (EVar "g"))) (DoLet false false (PVar "valueNames") (EApp (EVar "valueNamesOf") (EVar "g"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "rulesOver") (EVar "inputs")) (EVar "g")) (EVar "values")) (EVar "valueNames")) (EApp (EApp (EApp (EVar "valueReach") (EVar "g")) (EVar "valueNames")) (EVar "values"))))))
(DTypeSig true "initRulesAndOrder" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyTuple (TyApp (TyCon "List") (TyCon "InitViolation")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "initRulesAndOrder" ((PVar "inputs") (PVar "g")) (EBlock (DoLet false false (PVar "values") (EApp (EVar "initialisedValues") (EVar "g"))) (DoLet false false (PVar "valueNames") (EApp (EVar "valueNamesOf") (EVar "g"))) (DoLet false false (PVar "reach") (EApp (EApp (EApp (EVar "valueReach") (EVar "g")) (EVar "valueNames")) (EVar "values"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "rulesOver") (EVar "inputs")) (EVar "g")) (EVar "values")) (EVar "valueNames")) (EVar "reach")) (EApp (EApp (EApp (EVar "orderOf") (EVar "reach")) (EVar "values")) (EVar "g"))))))
(DTypeSig false "initialisedValues" (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "InitNode"))))
(DFunDef false "initialisedValues" ((PVar "g")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ValueNode")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "g") "igraphNotInitialised")))))) (EFieldAccess (EVar "g") "igraphNodes")))
(DTypeSig false "valueNamesOf" (TyFun (TyCon "InitGraph") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "valueNamesOf" ((PVar "g")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ValueNode")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes")))
(DTypeSig false "rulesOver" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyApp (TyCon "List") (TyCon "InitViolation"))))))))
(DFunDef false "rulesOver" ((PVar "inputs") (PVar "g") (PVar "values") (PVar "valueNames") (PVar "reach")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ImplNode")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "n") "inodeLabel")) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoLet false false (PVar "unimported") (EApp (EVar "unimportedRule") (EVar "g"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "purityViolation") (EVar "inputs")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "cycleViolation") (EVar "reach")) (EVar "valueNames")) (EVar "labels")) (EVar "n"))) (EApp (EVar "unimported") (EVar "n"))))) (EVar "values")))))
(DTypeSig false "readsAtInit" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "InitMention") (TyCon "Bool"))))
(DFunDef false "readsAtInit" ((PVar "values") (PVar "m")) (EMatch (EFieldAccess (EVar "m") "mentionPosition") (arm (PCon "AtDeref") () (EVar "True")) (arm (PCon "AtStore") () (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "values"))) (arm (PCon "AtGuard") () (EVar "False")) (arm (PCon "AtDelay") () (EVar "False"))))
(DTypeSig false "valueReach" (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "Option") (TyCon "MayReach"))))))
(DFunDef false "valueReach" ((PVar "g") (PVar "valueNames") (PVar "values")) (EBlock (DoLet false false (PVar "evaluating") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "readsAtInit") (EVar "valueNames"))) (EFieldAccess (EVar "n") "inodeMentions")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "values"))) (DoLet false false (PVar "entered") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "values")) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "m") "mentionTarget") (EFieldAccess (EVar "n") "inodeName")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "evaluating"))))) (EFieldAccess (EVar "n") "inodeMentions")))) (EFieldAccess (EVar "g") "igraphNodes")))) (DoExpr (EIf (EVar "entered") (EApp (EVar "Some") (EApp (EVar "mayReach") (EVar "g"))) (EVar "None")))))
(DTypeSig false "purityViolation" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitNode") (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "purityViolation" ((PVar "inputs") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "inputs") "iiSchemes")) (arm (PCon "Some" (PCon "Forall" PWild PWild PWild PWild (PVar "force") PWild)) () (EMatch (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "force"))) (arm (PList) () (EListLit)) (arm (PVar "labels") () (EListLit (EApp (EApp (EApp (EVar "ImpureValue") (EFieldAccess (EVar "n") "inodeName")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "labels")))) (ELit (LString ">")))) (EFieldAccess (EVar "n") "inodeLoc")))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "cycleViolation" (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "InitNode") (TyApp (TyCon "List") (TyCon "InitViolation")))))))
(DFunDef false "cycleViolation" ((PVar "reach") (PVar "valueNames") (PVar "labels") (PVar "n")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "$core.andThen") (EVar "reach")) (ELam ((PVar "r")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "r") "mrComp"))))) (DoLet false true (PVar "inGroup") (ELam ((PVar "t")) (EMatch (EVar "reach") (arm (PCon "Some" (PVar "r")) () (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "t")) (EFieldAccess (EVar "r") "mrComp")) (EVar "c"))) (arm (PCon "None") () (EBinOp "==" (EVar "t") (EFieldAccess (EVar "n") "inodeName")))))) (DoLet false false (PVar "starts") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EIf (EBinOp "&&" (EApp (EApp (EVar "readsAtInit") (EVar "valueNames")) (EVar "m")) (EApp (EVar "inGroup") (EFieldAccess (EVar "m") "mentionTarget"))) (EBinOp "::" (EFieldAccess (EVar "m") "mentionTarget") (EVar "acc")) (EVar "acc")))) (EListLit)) (EFieldAccess (EVar "n") "inodeMentions"))) (DoExpr (EMatch (EVar "starts") (arm (PList) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "path") (EMatch (EVar "reach") (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EApp (EApp (EVar "pathBack") (EVar "r")) (EVar "c")) (EFieldAccess (EVar "n") "inodeName")) (EApp (EVar "reverseL") (EVar "starts")))) (arm (PCon "None") () (EListLit (EFieldAccess (EVar "n") "inodeName"))))) (DoExpr (EListLit (EApp (EApp (EApp (EVar "CyclicValue") (EFieldAccess (EVar "n") "inodeName")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "labels"))))) (EBinOp "::" (EFieldAccess (EVar "n") "inodeName") (EVar "path")))) (EFieldAccess (EVar "n") "inodeLoc"))))))))))
(DTypeSig false "pathBack" (TyFun (TyCon "MayReach") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pathBack" ((PVar "reach") (PVar "c") (PVar "goal") (PVar "starts")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "goal")))) (EVar "starts")) (EListLit (EVar "goal")) (EApp (EApp (EApp (EApp (EApp (EVar "searchBack") (EVar "reach")) (EVar "c")) (EVar "goal")) (EVar "starts")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EVar "omInsert") (EVar "s")) (EVar "None")) (EVar "acc")))) (EVar "omEmpty")) (EVar "starts")))))
(DTypeSig false "searchBack" (TyFun (TyCon "MayReach") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "searchBack" ((PVar "reach") (PVar "c") (PVar "goal") (PVar "frontier0") (PVar "parents0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit (EVar "goal"))) (clause ((PVar "frontier") (PVar "parents")) (EBlock (DoLet false false (PTuple (PVar "next") (PVar "seen")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "st") (PVar "x")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "st2") (PVar "t")) (EMatch (EVar "st2") (arm (PTuple (PVar "nx") (PVar "ps")) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "t")) (EFieldAccess (EVar "reach") "mrComp")) (EVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "t")) (EVar "ps")))) (ETuple (EBinOp "::" (EVar "t") (EVar "nx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "t")) (EApp (EVar "Some") (EVar "x"))) (EVar "ps"))) (ETuple (EVar "nx") (EVar "ps"))))))) (EVar "st")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "reach") "mrAdj")))))) (ETuple (EListLit) (EVar "parents"))) (EVar "frontier"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "goal")) (EVar "seen")) (EApp (EApp (EApp (EVar "unwindPath") (EVar "seen")) (EVar "goal")) (EListLit)) (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EVar "next"))) (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "frontier0")) (EVar "parents0"))))
(DTypeSig false "unwindPath" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unwindPath" ((PVar "parents") (PVar "x") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "parents")) (arm (PCon "Some" (PCon "Some" (PVar "p"))) () (EApp (EApp (EApp (EVar "unwindPath") (EVar "parents")) (EVar "p")) (EBinOp "::" (EVar "x") (EVar "acc")))) (arm PWild () (EBinOp "::" (EVar "x") (EVar "acc")))))
(DTypeSig false "unimportedRule" (TyFun (TyCon "InitGraph") (TyFun (TyCon "InitNode") (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "unimportedRule" ((PVar "g")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "g") "igraphUnimported")) (ELit (LInt 0))) (ELam (PWild) (EListLit)) (EBlock (DoLet false false (PVar "adj") (EApp (EVar "adjacency") (EVar "g"))) (DoLet false false (PVar "labels") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "n") "inodeLabel")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoExpr (ELam ((PVar "n")) (EMatch (EApp (EApp (EApp (EVar "nearestUnimported") (EVar "g")) (EVar "adj")) (EFieldAccess (EVar "n") "inodeName")) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "path")))) (EFieldAccess (EVar "g") "igraphUnimported")) (arm (PCon "Some" (PVar "fi")) () (EListLit (EApp (EApp (EApp (EApp (EVar "UnimportedImpl") (EFieldAccess (EVar "n") "inodeName")) (EVar "fi")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "labels"))))) (EVar "path"))) (EFieldAccess (EVar "n") "inodeLoc")))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))))))
(DTypeSig false "nearestUnimported" (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nearestUnimported" ((PVar "g") (PVar "adj") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EVar "None")) (clause ((PVar "frontier") (PVar "parents")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "g") "igraphUnimported")))) (EVar "frontier")) (arm (PCon "Some" (PVar "t")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "unwindPath") (EVar "parents")) (EVar "t")) (EListLit)))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "next") (PVar "seen")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "st") (PVar "x")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "st2") (PVar "t")) (EMatch (EVar "st2") (arm (PTuple (PVar "nx") (PVar "ps")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "t")) (EVar "ps")) (EVar "st2") (ETuple (EBinOp "::" (EVar "t") (EVar "nx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "t")) (EApp (EVar "Some") (EVar "x"))) (EVar "ps")))))))) (EVar "st")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "adj")))))) (ETuple (EListLit) (EVar "parents"))) (EVar "frontier"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EVar "next"))) (EVar "seen"))))))))) (EApp (EApp (EVar "go") (EListLit (EVar "start"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "start")) (EVar "None")) (EVar "omEmpty")))))
(DTypeSig true "initReachSummary" (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))
(DFunDef false "initReachSummary" ((PVar "g")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "g") "igraphUnimported")) (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "adj") (EApp (EVar "adjacency") (EVar "g"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "reachKey") (EVar "n"))) (ELam ((PVar "key")) (ELet false (PVar "reached") (EApp (EVar "omKeys") (EApp (EApp (EApp (EVar "reachClosure") (EVar "adj")) (EListLit (EFieldAccess (EVar "n") "inodeName"))) (EVar "omEmpty"))) (EMatch (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "g") "igraphUnimported")))) (EVar "reached")) (arm (PList) () (EVar "None")) (arm (PVar "impls") () (EApp (EVar "Some") (ETuple (EVar "key") (EVar "impls")))))))))) (EFieldAccess (EVar "g") "igraphNodes"))))))
(DTypeSig false "reachKey" (TyFun (TyCon "InitNode") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "reachKey" ((PVar "n")) (EMatch (EFieldAccess (EVar "n") "inodeKind") (arm (POr (PCon "ValueNode") (PCon "FunctionNode") (PCon "DefaultNode")) () (EApp (EVar "Some") (EFieldAccess (EVar "n") "inodeName"))) (arm (PCon "ImplNode") () (EApp (EVar "Some") (EFieldAccess (EVar "n") "inodeLabel"))) (arm (POr (PCon "ImportedNode") (PCon "UnimportedImplNode")) () (EVar "None"))))
(DTypeSig false "defaultReachKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "defaultReachKey" ((PVar "ifaceKey") (PVar "method")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "default ")) (EApp (EVar "$core.display") (EVar "ifaceKey"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig true "initInputsAt" (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ImplRow"))) (TyCon "InitInputs"))))))))))))
(DFunDef false "initInputsAt" ((PVar "mid") (PVar "seed") (PVar "bindings") (PVar "marked") (PVar "mctx") (PVar "envs") (PVar "ord") (PVar "binop") (PVar "unop") (PVar "selections")) (EBlock (DoLet false false (PVar "dispatching") (EApp (EVar "declaresImpl") (EVar "marked"))) (DoLet false false (PTuple (PVar "unimported") (PVar "carried")) (EApp (EApp (EApp (EVar "selectionsByBinding") (EVar "envs")) (EApp (EApp (EApp (EVar "carriedImplReach") (EVar "mctx")) (EVar "envs")) (EVar "mid"))) (EVar "selections"))) (DoExpr (ERecordCreate "InitInputs" ((fa "iiModule" (EVar "mid")) (fa "iiDecls" (EVar "marked")) (fa "iiSchemes" (EFieldAccess (EVar "bindings") "mbStandaloneSchemes")) (fa "iiMethodIfaces" (EIf (EVar "dispatching") (EApp (EVar "methodIfacesOf") (EFieldAccess (EVar "envs") "deMethods")) (EVar "omEmpty"))) (fa "iiDispatchClosure" (EIf (EVar "dispatching") (EApp (EApp (EVar "dispatchClosureOf") (EVar "envs")) (EVar "ord")) (EVar "omEmpty"))) (fa "iiCalleeIfaces" (EIf (EVar "dispatching") (EApp (EVar "calleeIfacesOf") (EVar "mctx")) (EVar "omEmpty"))) (fa "iiBinopMethod" (EVar "binop")) (fa "iiUnopMethod" (EVar "unop")) (fa "iiImportedValues" (EFieldAccess (EVar "seed") "msImportedNames")) (fa "iiConstrained" (EApp (EVar "constrainedOf") (EVar "mctx"))) (fa "iiExempt" (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "main"))) (ELit LUnit)) (EVar "omEmpty"))) (fa "iiUnimported" (EVar "unimported")) (fa "iiCarried" (EVar "carried")) (fa "iiImportedReach" (EApp (EApp (EApp (EApp (EVar "importedReachOf") (EVar "mid")) (EVar "mctx")) (EVar "envs")) (EVar "marked"))) (fa "iiInheritedReach" (EApp (EApp (EApp (EVar "inheritedReachOf") (EVar "mctx")) (EVar "envs")) (EVar "mid"))))))))
(DTypeSig false "selectionsByBinding" (TyFun (TyCon "DeclEnvs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "ForeignImpl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ImplRow"))) (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ForeignImpl"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "ForeignImpl") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))))))
(DFunDef false "selectionsByBinding" ((PVar "envs") (PVar "carried") (PVar "selections")) (EBlock (DoLet false false (PVar "byInst") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "M.set") (EApp (EVar "instSeq") (EApp (EVar "fst") (EVar "c")))) (EApp (EVar "snd") (EVar "c"))) (EVar "acc")))) (EApp (EVar "M.fromList") (EListLit))) (EVar "carried"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "st") (PVar "sel")) (EMatch (ETuple (EVar "st") (EVar "sel")) (arm (PTuple (PTuple (PVar "outside") (PVar "inside")) (PTuple (PVar "binding") (PVar "row"))) () (EBlock (DoLet false false (PVar "fi") (EApp (EApp (EVar "foreignImplOf") (EVar "envs")) (EVar "row"))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EApp (EVar "instSeq") (EVar "row"))) (EVar "byInst")) (arm (PCon "Some" (PVar "kept")) () (ETuple (EVar "outside") (EApp (EApp (EApp (EDictApp "addOnce") (EVar "binding")) (ETuple (EVar "fi") (EVar "kept"))) (EVar "inside")))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EDictApp "addOnce") (EVar "binding")) (EVar "fi")) (EVar "outside")) (EVar "inside")))))))))) (ETuple (EVar "omEmpty") (EVar "omEmpty"))) (EVar "selections")))))
(DTypeSig false "addOnce" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "String") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))))))))
(DFunDef false "addOnce" ((PVar "key") (PVar "x") (PVar "acc")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc")))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "x")))) (EVar "known")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "x") (EVar "known"))) (EVar "acc"))))))
(DTypeSig false "instSeq" (TyFun (TyCon "ImplRow") (TyCon "Int")))
(DFunDef false "instSeq" ((PVar "row")) (EApp (EVar "instRefSeq") (EApp (EVar "ieRowInst") (EVar "row"))))
(DTypeSig false "closureReachRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))))))
(DFunDef false "closureReachRows" ((PVar "mctx") (PVar "envs") (PVar "mid")) (EBlock (DoLet false false (PVar "reach") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deReach")))) (DoLet false false (PTuple (PVar "rows") PWild) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "st") (PVar "row")) (EMatch (EVar "st") (arm (PTuple (PVar "out") (PVar "seen")) () (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "row"))) (EVar "reach")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "row"))) (EVar "seen")))) (ETuple (EBinOp "::" (EVar "row") (EVar "out")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "row"))) (ELit LUnit)) (EVar "seen"))) (EVar "st")))))) (ETuple (EListLit) (EVar "omEmpty"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "initReachRef") "value"))) (DoExpr (EVar "rows"))))
(DTypeSig false "outsideClosure" (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignImpl")) (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))
(DFunDef false "outsideClosure" ((PVar "envs") (PVar "mid") (PVar "fis")) (EBlock (DoLet false false (PVar "reach") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deReach")))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "fi")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "fi") "fiModule")) (EVar "reach"))))) (EVar "fis")))))
(DTypeSig true "carriedImplReach" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))))
(DFunDef false "carriedImplReach" ((PVar "mctx") (PVar "envs") (PVar "mid")) (EBlock (DoLet false false (PVar "recorded") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "k")) (EApp (EVar "isImplKey") (EApp (EVar "fst") (EVar "k"))))) (EApp (EVar "snd") (EVar "row"))) (arm (PList) () (EVar "acc")) (arm (PVar "impls") () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "row"))) (EApp (EApp (EVar "omFromPairs") (EVar "impls")) (EVar "omEmpty"))) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EApp (EVar "closureReachRows") (EVar "mctx")) (EVar "envs")) (EVar "mid")))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "recorded")) (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EVar "m") "demOrd")) (EFieldAccess (EVar "m") "demId")) (EVar "acc")))) (EApp (EVar "M.fromList") (EListLit))) (EFieldAccess (EVar "envs") "deModules"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EApp (EVar "ieRowOrd") (EVar "row"))) (EVar "owners"))) (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "owner")) (EVar "recorded"))) (ELam ((PVar "labels")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EFieldAccess (EApp (EApp (EVar "foreignImplOf") (EVar "envs")) (EVar "row")) "fiLabel")) (EVar "labels"))) (ELam ((PVar "fis")) (EMatch (EApp (EApp (EApp (EVar "outsideClosure") (EVar "envs")) (EVar "mid")) (EVar "fis")) (arm (PList) () (EVar "None")) (arm (PVar "kept") () (EApp (EVar "Some") (ETuple (EVar "row") (EVar "kept"))))))))))))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value") "ieRows"))))))))
(DTypeSig false "isImplKey" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImplKey" ((PVar "key")) (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (ELit (LString "impl "))) (EVar "key"))))
(DTypeSig false "inheritedReachOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl")))))))))
(DFunDef false "inheritedReachOf" ((PVar "mctx") (PVar "envs") (PVar "mid")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "entry")) (EMatch (ETuple (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "fst") (EVar "entry"))) (EApp (EApp (EApp (EVar "outsideClosure") (EVar "envs")) (EVar "mid")) (EApp (EVar "snd") (EVar "entry")))) (arm (PTuple (PList (PLit (LString "default")) (PVar "iface") (PVar "method")) (PAs "kept" (PCons PWild PWild))) () (EApp (EApp (EApp (EVar "omInsert") (EVar "iface")) (EBinOp "::" (ETuple (EVar "method") (EVar "kept")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "iface")) (EVar "acc2"))))) (EVar "acc2"))) (arm PWild () (EVar "acc2"))))) (EVar "acc")) (EApp (EVar "snd") (EVar "row"))))) (EVar "omEmpty")) (EApp (EApp (EApp (EVar "closureReachRows") (EVar "mctx")) (EVar "envs")) (EVar "mid"))))
(DTypeSig false "foreignImplOf" (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "ImplRow") (TyCon "ForeignImpl"))))
(DFunDef false "foreignImplOf" ((PVar "envs") (PVar "row")) (EBlock (DoLet false false (PTuple (PVar "ir") (PVar "tys") PWild) (EApp (EVar "ieRowTriple") (EVar "row"))) (DoLet false false (PVar "ord") (EApp (EVar "ieRowOrd") (EVar "row"))) (DoExpr (ERecordCreate "ForeignImpl" ((fa "fiLabel" (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (ELit (LString "impl")) (EBinOp "::" (EFieldAccess (EVar "ir") "irName") (EApp (EApp (EMethodRef "map") (EVar "ppTyAtom")) (EVar "tys")))))) (fa "fiModule" (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "demOrd") (EVar "ord")))) (EFieldAccess (EVar "envs") "deModules")) (arm (PCon "Some" (PVar "m")) () (EFieldAccess (EVar "m") "demId")) (arm (PCon "None") () (ELit (LString ""))))))))))
(DTypeSig false "importedReachOf" (TyFun (TyCon "String") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))))))
(DFunDef false "importedReachOf" ((PVar "mid") (PVar "mctx") (PVar "envs") (PVar "marked")) (EBlock (DoLet false false (PVar "reach") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deReach")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "initReachRef") "value"))) (EVar "omEmpty"))) (DoLet false false (PVar "origins") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportOriginsRef") "value")) (DoLet false true (PVar "add") (ELam ((PVar "acc")) (ELam ((PVar "spelling")) (ELam ((PVar "definer")) (ELam ((PVar "origin")) (EMatch (EApp (EApp (EApp (EApp (EVar "reachOfImport") (EVar "mid")) (EVar "rows")) (EVar "definer")) (EVar "origin")) (arm (PList) () (EVar "acc")) (arm (PVar "impls") () (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "fi")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "fi") "fiModule")) (EVar "reach"))))) (EVar "impls")) (arm (PList) () (EVar "acc")) (arm (PVar "kept") () (EApp (EApp (EApp (EVar "omInsert") (EVar "spelling")) (EVar "kept")) (EVar "acc"))))))))))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "M.foldlWithKey") (ELam ((PVar "acc") (PVar "local") (PVar "definer")) (EApp (EApp (EApp (EApp (EMethodRef "add") (EVar "acc")) (EVar "local")) (EVar "definer")) (EApp (EApp (EVar "optionOr") (EVar "local")) (EApp (EApp (EVar "omLookup") (EVar "local")) (EVar "origins")))))) (EVar "omEmpty")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "alias") (PVar "source")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "d")) (EMatch (EVar "d") (arm (PTuple (PVar "name") (PTuple (PVar "definer") (PVar "origin"))) () (EApp (EApp (EApp (EApp (EMethodRef "add") (EVar "acc2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "definer")) (EVar "origin")))))) (EVar "acc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "source")) (EFieldAccess (EVar "envs") "deDefiners")))))))) (EVar "named")) (EApp (EVar "aliasImports") (EVar "marked"))))))
(DTypeSig false "reachOfImport" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl"))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ForeignImpl")))))))
(DFunDef false "reachOfImport" ((PVar "mid") (PVar "rows") (PVar "definer") (PVar "origin")) (EIf (EBinOp "==" (EVar "definer") (ELit (LString "core"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "omLookup") (EVar "definer")) (EVar "rows")) (arm (PCon "Some" (PVar "bindings")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupAssoc") (EVar "origin")) (EVar "bindings")))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: module `")) (EApp (EVar "$core.display") (EVar "definer"))) (ELit (LString "`, which `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "` imports `"))) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString "` from, recorded no initialisation reach")))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig true "aliasImports" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "aliasImports" ((PList)) (EListLit))
(DFunDef false "aliasImports" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "aliasImports") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "aliasImports" ((PCons (PCon "DUse" PWild (PCon "UseAlias" (PVar "path") (PVar "alias")) PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "alias") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "path"))) (EApp (EVar "aliasImports") (EVar "rest"))))
(DFunDef false "aliasImports" ((PCons PWild (PVar "rest"))) (EApp (EVar "aliasImports") (EVar "rest")))
(DTypeSig false "declaresImpl" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "declaresImpl" ((PList)) (EVar "False"))
(DFunDef false "declaresImpl" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "declaresImpl") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "declaresImpl" ((PCons (PRec "DImpl" ((rf "implOrigin" PWild)) false) PWild)) (EVar "True"))
(DFunDef false "declaresImpl" ((PCons PWild (PVar "rest"))) (EApp (EVar "declaresImpl") (EVar "rest")))
(DTypeSig false "refKey" (TyFun (TyCon "IfaceRef") (TyCon "String")))
(DFunDef false "refKey" ((PVar "r")) (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "r") "irOrigin")) (EFieldAccess (EVar "r") "irName")))
(DTypeSig false "methodIfacesOf" (TyFun (TyCon "MethodEnv") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "methodIfacesOf" ((PVar "env")) (EApp (EApp (EVar "omMapValues") (ELam ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EVar "refKey") (EApp (EVar "methodRowIface") (EVar "r"))))) (EVar "rows")))) (EFieldAccess (EVar "env") "meByName")))
(DTypeSig false "calleeIfacesOf" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "calleeIfacesOf" ((PVar "mctx")) (EBlock (DoLet false true (PVar "keysOf") (ELam ((PVar "obls")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EApp (EVar "refKey") (EFieldAccess (EVar "o") "voIface")))) (EVar "obls")))) (DoLet false false (PVar "core") (EApp (EApp (EVar "omMapValues") (EVar "keysOf")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "coreSchemeObligationsRef") "value"))) (DoExpr (EApp (EApp (EApp (EVar "M.foldlWithKey") (ELam ((PVar "acc") (PVar "n") (PVar "obls")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "keysOf") (EVar "obls"))) (EVar "acc")))) (EVar "core")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef") "value")))))
(DTypeSig false "constrainedOf" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "constrainedOf" ((PVar "mctx")) (EBlock (DoLet false false (PVar "ids") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef") "value")) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EVar "row") (arm (PTuple (PTuple (PVar "n") (PVar "bid")) (PVar "obls")) () (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "obls")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "ids")) (EApp (EVar "Some") (EVar "bid")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")))))
(DTypeSig false "dispatchClosureOf" (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dispatchClosureOf" ((PVar "envs") (PVar "ord")) (EBlock (DoLet false false (PVar "withSupers") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EApp (EApp (EApp (EVar "addSteps") (EApp (EVar "refKey") (EApp (EVar "ceRowIface") (EVar "row")))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "s") "superOrigin")) (EFieldAccess (EVar "s") "superHead")))) (EApp (EVar "ceRowSupers") (EVar "row"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple PWild (PVar "ty") PWild) () (EApp (EApp (EVar "tyConstraintKeys") (EVar "ty")) (EListLit)))))) (EApp (EVar "ceRowMethods") (EVar "row"))))) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EFieldAccess (EVar "envs") "deIfaces") "ceRows"))) (DoLet false false (PVar "steps") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EApp (EVar "ieRowTriple") (EVar "row")) (arm (PTuple (PVar "ir") PWild (PVar "reqs")) () (EApp (EApp (EApp (EVar "addSteps") (EApp (EVar "refKey") (EVar "ir"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "q") "requireOrigin")) (EFieldAccess (EVar "q") "requireHead")))) (EVar "reqs"))) (EVar "acc")))))) (EVar "withSupers")) (EApp (EApp (EVar "ieRowsVisibleAt") (EVar "ord")) (EFieldAccess (EVar "envs") "deImpls")))) (DoExpr (EApp (EApp (EApp (EVar "M.foldlWithKey") (ELam ((PVar "acc") (PVar "k") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EListLit (EVar "k"))) (EVar "omEmpty")) (EListLit))) (EVar "acc")))) (EVar "omEmpty")) (EVar "steps")))))
(DTypeSig false "addSteps" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "addSteps" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "addSteps" ((PVar "k") (PVar "ks") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "acc")) (arm (PCon "Some" (PVar "old")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "++" (EVar "ks") (EVar "old"))) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "ks")) (EVar "acc")))))
(DTypeSig false "closureFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closureFrom" (PWild (PList) PWild (PVar "out")) (EVar "out"))
(DFunDef false "closureFrom" ((PVar "steps") (PCons (PVar "k") (PVar "rest")) (PVar "seen") (PVar "out")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EVar "rest")) (EVar "seen")) (EVar "out")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "steps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EBinOp "::" (EVar "n") (EVar "acc")))) (EVar "rest")) (EVar "next"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "k") (EVar "out"))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "tyConstraintKeys" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tyConstraintKeys" ((PRec "TyCon" ((rf "tyConName" PWild)) false) (PVar "acc")) (EVar "acc"))
(DFunDef false "tyConstraintKeys" ((PCon "TyVar" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "tyConstraintKeys" ((PCon "TyApp" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "a")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "b")) (EVar "acc"))))
(DFunDef false "tyConstraintKeys" ((PCon "TyFun" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "a")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "b")) (EVar "acc"))))
(DFunDef false "tyConstraintKeys" ((PCon "TyTuple" (PVar "ts")) (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "t")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "t")) (EVar "acc2")))) (EVar "acc")) (EVar "ts")))
(DFunDef false "tyConstraintKeys" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "t")) (EVar "acc")))
(DFunDef false "tyConstraintKeys" ((PCon "TyConstrained" (PVar "cs") (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "t")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "c")) (EBinOp "::" (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "c") "constraintOrigin")) (EFieldAccess (EVar "c") "constraintHead")) (EVar "acc2")))) (EVar "acc")) (EVar "cs"))))
(DFunDef false "tyConstraintKeys" ((PCon "TyNamed" PWild (PVar "t") PWild) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "t")) (EVar "acc")))
(DFunDef false "tyConstraintKeys" ((PCon "TyQual" (PVar "t") PWild PWild) (PVar "acc")) (EApp (EApp (EVar "tyConstraintKeys") (EVar "t")) (EVar "acc")))
(DFunDef false "tyConstraintKeys" ((PCon "TyRow" PWild PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "tyConstraintKeys" ((PCon "TyAuth" PWild PWild) (PVar "acc")) (EVar "acc"))
(DData Private "RawNode" () ((variant "RawNode" (ConNamed (field "rnodeName" (TyCon "String")) (field "rnodeLabel" (TyCon "String")) (field "rnodeKind" (TyCon "InitNodeKind")) (field "rnodeArity" (TyCon "Int")) (field "rnodeLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "rnodeBodies" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (field "rnodeKey" (TyCon "String")) (field "rnodeOrphan" (TyCon "Bool")) (field "rnodeEncls" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "InitWalk" () ((variant "InitWalk" (ConNamed (field "iwInputs" (TyCon "InitInputs")) (field "iwTop" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "iwImpls" (TyApp (TyCon "List") (TyCon "String"))) (field "iwImplsByKey" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iwOrphans" (TyApp (TyCon "List") (TyCon "String"))) (field "iwSeedPrefix" (TyCon "String")) (field "iwLocalMethods" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "rawNodes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "RawNode")))))
(DFunDef false "rawNodes" ((PVar "mid") (PVar "decls")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (ELit (LInt 0))) (EVar "decls")) (EListLit))))
(DTypeSig false "rawNodesGo" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "RawNode")))))))
(DFunDef false "rawNodesGo" (PWild PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DFunDef" PWild (PVar "n") (PVar "ps") (PVar "body") (PVar "site") PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "addClause") (EVar "n")) (EVar "ps")) (EVar "body")) (EVar "site")) (EVar "acc"))))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild) () (EBinOp "::" (EApp (EApp (EApp (EVar "bindingNode") (EVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (ETuple (EVar "ps") (EVar "body")))))) (EVar "clauses"))) (EApp (EVar "Some") (EVar "site"))) (EVar "acc2")))))) (EVar "acc")) (EVar "binds"))))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "methods" None) (rf "implOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "node") (ERecordCreate "RawNode" ((fa "rnodeName" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl#")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "")))) (fa "rnodeLabel" (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (ELit (LString "impl")) (EBinOp "::" (EVar "iface") (EApp (EApp (EMethodRef "map") (EVar "ppTyAtom")) (EVar "tys")))))) (fa "rnodeKind" (EVar "ImplNode")) (fa "rnodeArity" (ELit (LInt 0))) (fa "rnodeLoc" (EVar "None")) (fa "rnodeBodies" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "ImplMethod" PWild (PVar "ps") (PVar "body")) () (ETuple (EVar "ps") (EVar "body")))))) (EVar "methods"))) (fa "rnodeKey" (EApp (EApp (EVar "ifaceIdentity") (EVar "implOrigin")) (EVar "iface"))) (fa "rnodeOrphan" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "declaredIn") (EVar "mid")) (EVar "implOrigin"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "headDeclaredIn") (EVar "mid"))) (EVar "tys"))))) (fa "rnodeEncls" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "ImplMethod" (PVar "n") PWild PWild) () (EVar "n"))))) (EVar "methods")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "node") (EVar "acc"))))))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DTypeSig" PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DExtern" PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PRec "DData" ((rf "dataName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DUse" PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DProp" PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PCon "DTest" PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "ps") (PVar "body"))) PWild) () (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "defaultNode") (EApp (EApp (EVar "ifaceIdentity") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "name")) (EVar "n")) (EVar "ps")) (EVar "body")) (EVar "acc2"))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EVar "acc2"))))) (EVar "acc")) (EVar "methods"))))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PRec "DTypeAlias" ((rf "tyAliasName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "mid") (PVar "k") (PCons (PRec "DNewtype" ((rf "newtypeName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "mid")) (EVar "k")) (EVar "rest")) (EVar "acc")))
(DTypeSig false "addClause" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "RawNode"))))))))
(DFunDef false "addClause" ((PVar "n") (PVar "ps") (PVar "body") PWild (PCons (PVar "prev") (PVar "older"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "prev") "rnodeName") (EVar "n")) (EBinOp "/=" (EFieldAccess (EVar "prev") "rnodeKind") (EVar "ImplNode"))) (EBinOp "::" (ERecordUpdate (EVar "prev") ((fa "rnodeBodies" (EBinOp "++" (EFieldAccess (EVar "prev") "rnodeBodies") (EListLit (ETuple (EVar "ps") (EVar "body"))))))) (EVar "older")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "addClause" ((PVar "n") (PVar "ps") (PVar "body") (PVar "site") (PVar "acc")) (EBinOp "::" (EApp (EApp (EApp (EVar "bindingNode") (EVar "n")) (EListLit (ETuple (EVar "ps") (EVar "body")))) (EApp (EVar "Some") (EVar "site"))) (EVar "acc")))
(DTypeSig false "bindingNode" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "RawNode")))))
(DFunDef false "bindingNode" ((PVar "n") (PVar "bodies") (PVar "loc")) (ERecordCreate "RawNode" ((fa "rnodeName" (EVar "n")) (fa "rnodeLabel" (EVar "n")) (fa "rnodeKind" (EVar "FunctionNode")) (fa "rnodeArity" (EMatch (EVar "bodies") (arm (PCons (PTuple (PVar "ps") PWild) PWild) () (EApp (EMethodRef "length") (EVar "ps"))) (arm (PList) () (ELit (LInt 0))))) (fa "rnodeLoc" (EVar "loc")) (fa "rnodeBodies" (EVar "bodies")) (fa "rnodeKey" (ELit (LString ""))) (fa "rnodeOrphan" (EVar "False")) (fa "rnodeEncls" (EListLit (EVar "n"))))))
(DTypeSig false "defaultNode" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "RawNode")))))))
(DFunDef false "defaultNode" ((PVar "ifaceKey") (PVar "iface") (PVar "method") (PVar "ps") (PVar "body")) (ERecordCreate "RawNode" ((fa "rnodeName" (EApp (EApp (EVar "defaultReachKey") (EVar "ifaceKey")) (EVar "method"))) (fa "rnodeLabel" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "default ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "")))) (fa "rnodeKind" (EVar "DefaultNode")) (fa "rnodeArity" (EApp (EMethodRef "length") (EVar "ps"))) (fa "rnodeLoc" (EVar "None")) (fa "rnodeBodies" (EListLit (ETuple (EVar "ps") (EVar "body")))) (fa "rnodeKey" (EVar "ifaceKey")) (fa "rnodeOrphan" (EVar "False")) (fa "rnodeEncls" (EListLit (EVar "method"))))))
(DTypeSig false "declaredIn" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "Bool"))))
(DFunDef false "declaredIn" ((PVar "mid") (PCon "OriginModule" (PVar "m"))) (EBinOp "==" (EVar "m") (EVar "mid")))
(DFunDef false "declaredIn" (PWild PWild) (EVar "False"))
(DTypeSig false "headDeclaredIn" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PRec "TyCon" ((rf "tyConOrigin" None)) false)) (EApp (EApp (EVar "declaredIn") (EVar "mid")) (EVar "tyConOrigin")))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PCon "TyApp" (PVar "f") PWild)) (EApp (EApp (EVar "headDeclaredIn") (EVar "mid")) (EVar "f")))
(DFunDef false "headDeclaredIn" (PWild (PCon "TyVar" PWild)) (EVar "False"))
(DFunDef false "headDeclaredIn" (PWild (PCon "TyFun" PWild PWild)) (EVar "False"))
(DFunDef false "headDeclaredIn" (PWild (PCon "TyTuple" PWild)) (EVar "False"))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "headDeclaredIn") (EVar "mid")) (EVar "t")))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "headDeclaredIn") (EVar "mid")) (EVar "t")))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "headDeclaredIn") (EVar "mid")) (EVar "t")))
(DFunDef false "headDeclaredIn" ((PVar "mid") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "headDeclaredIn") (EVar "mid")) (EVar "t")))
(DFunDef false "headDeclaredIn" (PWild (PCon "TyRow" PWild PWild PWild)) (EVar "False"))
(DFunDef false "headDeclaredIn" (PWild (PCon "TyAuth" PWild PWild)) (EVar "False"))
(DTypeSig false "localDefaults" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "localDefaults" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "localDefaults" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaults") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "localDefaults" ((PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "bodies") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "ps") (PVar "body"))) PWild) () (EListLit (ETuple (EVar "ps") (EVar "body")))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EListLit))))) (EVar "methods"))) (DoExpr (EApp (EApp (EVar "localDefaults") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "ifaceIdentity") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "bodies")) (EVar "acc"))))))
(DFunDef false "localDefaults" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaults") (EVar "rest")) (EVar "acc")))
(DTypeSig false "localDefaultNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "localDefaultNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "localDefaultNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaultNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "localDefaultNames" ((PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" PWild) PWild) () (EListLit (EVar "n"))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EListLit))))) (EVar "methods"))) (DoExpr (EApp (EApp (EVar "localDefaultNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "ifaceIdentity") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "names")) (EVar "acc"))))))
(DFunDef false "localDefaultNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaultNames") (EVar "rest")) (EVar "acc")))
(DTypeSig false "localMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "localMethodNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "localMethodNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "localMethodNames" ((PCons (PRec "DInterface" ((rf "methods" None) (rf "ifaceOrigin" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EVar "rest")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "a")))))) (EVar "acc")) (EVar "methods"))))
(DFunDef false "localMethodNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EVar "rest")) (EVar "acc")))
(DTypeSig true "initGraphOf" (TyFun (TyCon "InitInputs") (TyCon "InitGraph")))
(DFunDef false "initGraphOf" ((PVar "inputs")) (EBlock (DoLet false false (PVar "raw") (EApp (EApp (EMethodRef "map") (EApp (EVar "classify") (EVar "inputs"))) (EApp (EApp (EVar "rawNodes") (EFieldAccess (EVar "inputs") "iiModule")) (EFieldAccess (EVar "inputs") "iiDecls")))) (DoLet false false (PVar "impls") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")))) (EVar "raw"))) (DoLet false false (PVar "w") (ERecordCreate "InitWalk" ((fa "iwInputs" (EVar "inputs")) (fa "iwTop" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "DefaultNode"))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "n") "rnodeArity")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "raw"))) (fa "iwImpls" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "rnodeName"))) (EVar "impls"))) (fa "iwImplsByKey" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "addSteps") (EFieldAccess (EVar "n") "rnodeKey")) (EListLit (EFieldAccess (EVar "n") "rnodeName"))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "impls")))) (fa "iwOrphans" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "rnodeName"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "rnodeOrphan"))) (EVar "impls")))) (fa "iwSeedPrefix" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "inputs") "iiModule"))) (ELit (LString "__")))) (fa "iwLocalMethods" (EApp (EApp (EVar "localMethodNames") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty")))))) (DoLet false false (PVar "defaults") (EApp (EApp (EVar "localDefaults") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty"))) (DoLet false false (PVar "defaultNames") (EApp (EApp (EVar "localDefaultNames") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty"))) (DoLet false false (PTuple (PVar "foreign") (PVar "unimported")) (EApp (EApp (EVar "foreignNodes") (EVar "inputs")) (EApp (EMethodRef "length") (EVar "raw")))) (DoExpr (ERecordCreate "InitGraph" ((fa "igraphNodes" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "walkNodes") (EVar "w")) (EVar "defaults")) (EVar "defaultNames")) (ELit (LInt 0))) (EVar "raw")) (EListLit)) (EVar "foreign"))) (fa "igraphNotInitialised" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeArity") (ELit (LInt 0))) (EBinOp "/=" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiExempt")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiConstrained")))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "raw"))) (fa "igraphUnimported" (EVar "unimported")))))))
(DTypeSig false "foreignNodes" (TyFun (TyCon "InitInputs") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "OrdMap") (TyCon "ForeignImpl"))))))
(DFunDef false "foreignNodes" ((PVar "inputs") (PVar "k0")) (EBlock (DoLet false false (PVar "imported") (EApp (EVar "M.entries") (EFieldAccess (EVar "inputs") "iiImportedReach"))) (DoLet false false (PVar "inherited") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EVar "snd") (EVar "row"))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "inputs") "iiInheritedReach")))) (DoLet false false (PVar "carried") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "carriedNode") (EApp (EVar "fst") (EVar "c")))) (EVar "c")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EVar "M.entries") (EFieldAccess (EVar "inputs") "iiCarried"))))) (DoLet false false (PVar "impls") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "fi")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "unimportedNode") (EVar "fi"))) (EVar "fi")) (EVar "acc")))) (EVar "omEmpty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EVar "M.entries") (EFieldAccess (EVar "inputs") "iiUnimported"))) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "imported"))) (EVar "inherited")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "c"))))) (EApp (EVar "M.entries") (EVar "carried")))))) (DoLet false false (PVar "carriedNodes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "n") (PTuple (PVar "fi") (PVar "fis"))) () (EApp (EApp (EApp (EApp (EVar "foreignNode") (EVar "n")) (EFieldAccess (EVar "fi") "fiLabel")) (EVar "ImportedNode")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "mention") (EApp (EVar "unimportedNode") (EVar "x"))) (EVar "ByUnimported")) (EVar "AtDeref")))) (EVar "fis"))))))) (EApp (EVar "M.entries") (EVar "carried")))) (DoLet false false (PVar "importNodes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "n") (PVar "fis")) () (EApp (EApp (EApp (EApp (EVar "foreignNode") (EApp (EVar "importedNode") (EVar "n"))) (EVar "n")) (EVar "ImportedNode")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fi")) (EApp (EApp (EApp (EVar "mention") (EApp (EVar "unimportedNode") (EVar "fi"))) (EVar "ByUnimported")) (EVar "AtDeref")))) (EVar "fis"))))))) (EVar "imported"))) (DoLet false false (PVar "implNodes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "n") (PVar "fi")) () (EApp (EApp (EApp (EApp (EVar "foreignNode") (EVar "n")) (EFieldAccess (EVar "fi") "fiLabel")) (EVar "UnimportedImplNode")) (EListLit)))))) (EApp (EVar "M.entries") (EVar "impls")))) (DoExpr (ETuple (EApp (EApp (EVar "numberFrom") (EVar "k0")) (EBinOp "++" (EBinOp "++" (EVar "importNodes") (EVar "carriedNodes")) (EVar "implNodes"))) (EVar "impls")))))
(DTypeSig false "foreignNode" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "InitNodeKind") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyCon "InitNode"))))))
(DFunDef false "foreignNode" ((PVar "n") (PVar "label") (PVar "kind") (PVar "mentions")) (ERecordCreate "InitNode" ((fa "inodeName" (EVar "n")) (fa "inodeLabel" (EVar "label")) (fa "inodeKind" (EVar "kind")) (fa "inodeOrder" (ELit (LInt 0))) (fa "inodeLoc" (EVar "None")) (fa "inodeMentions" (EVar "mentions")))))
(DTypeSig false "numberFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "List") (TyCon "InitNode")))))
(DFunDef false "numberFrom" (PWild (PList)) (EListLit))
(DFunDef false "numberFrom" ((PVar "k") (PCons (PVar "n") (PVar "rest"))) (EBinOp "::" (ERecordUpdate (EVar "n") ((fa "inodeOrder" (EVar "k")))) (EApp (EApp (EVar "numberFrom") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "importedNode" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "importedNode" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "imported#")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig false "unimportedNode" (TyFun (TyCon "ForeignImpl") (TyCon "String")))
(DFunDef false "unimportedNode" ((PVar "fi")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unimported#")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fi") "fiModule"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fi") "fiLabel"))) (ELit (LString ""))))
(DTypeSig false "carriedNode" (TyFun (TyCon "ForeignImpl") (TyCon "String")))
(DFunDef false "carriedNode" ((PVar "fi")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "carried#")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fi") "fiModule"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fi") "fiLabel"))) (ELit (LString ""))))
(DTypeSig false "classify" (TyFun (TyCon "InitInputs") (TyFun (TyCon "RawNode") (TyCon "RawNode"))))
(DFunDef false "classify" ((PVar "inputs") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "FunctionNode")) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeArity") (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiConstrained")))) (ERecordUpdate (EVar "n") ((fa "rnodeKind" (EVar "ValueNode")))) (EVar "n")))
(DTypeSig false "walkNodes" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "List") (TyCon "InitNode")))))))))
(DFunDef false "walkNodes" ((PVar "w") (PVar "defaults") (PVar "defaultNames") (PVar "k0") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc"))) (clause ((PVar "k") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "walkBodies") (EVar "w")) (EFieldAccess (EVar "n") "rnodeBodies")) (EListLit))) (DoLet false false (PTuple (PVar "walked") (PVar "encls")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (ETuple (EApp (EApp (EApp (EVar "walkBodies") (EVar "w")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "rnodeKey")) (EVar "defaults")))) (EVar "own")) (EBinOp "++" (EFieldAccess (EVar "n") "rnodeEncls") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "rnodeKey")) (EVar "defaultNames"))))) (ETuple (EVar "own") (EFieldAccess (EVar "n") "rnodeEncls")))) (DoLet false false (PVar "mentions") (EBinOp "|>" (EApp (EApp (EApp (EVar "siteMentions") (EVar "w")) (EVar "encls")) (EVar "walked")) (EApp (EApp (EVar "inheritedMentions") (EVar "w")) (EVar "n")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (ERecordCreate "InitNode" ((fa "inodeName" (EFieldAccess (EVar "n") "rnodeName")) (fa "inodeLabel" (EFieldAccess (EVar "n") "rnodeLabel")) (fa "inodeKind" (EFieldAccess (EVar "n") "rnodeKind")) (fa "inodeOrder" (EVar "k")) (fa "inodeLoc" (EFieldAccess (EVar "n") "rnodeLoc")) (fa "inodeMentions" (EApp (EVar "reverseL") (EVar "mentions"))))) (EVar "acc")))))))) (EApp (EApp (EApp (EVar "go") (EVar "k0")) (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "siteMentions" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "siteMentions" ((PVar "w") (PVar "encls") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "name")) (EBlock (DoLet false false (PVar "viaCarried") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc3") (PVar "c")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EApp (EVar "carriedNode") (EApp (EVar "fst") (EVar "c")))) (EVar "ByUnimported")) (EVar "AtDeref")) (EVar "acc3")))) (EVar "acc2")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiCarried"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc3") (PVar "fi")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EApp (EVar "unimportedNode") (EVar "fi"))) (EVar "ByUnimported")) (EVar "AtDeref")) (EVar "acc3")))) (EVar "viaCarried")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiUnimported")))))))) (EVar "acc")) (EVar "encls")))
(DTypeSig false "inheritedMentions" (TyFun (TyCon "InitWalk") (TyFun (TyCon "RawNode") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "inheritedMentions" ((PVar "w") (PVar "n") (PVar "acc")) (EIf (EBinOp "/=" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "method") (PVar "fis")) () (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "method")))) (EFieldAccess (EVar "n") "rnodeEncls")) (EVar "acc2") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc3") (PVar "fi")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EApp (EVar "unimportedNode") (EVar "fi"))) (EVar "ByUnimported")) (EVar "AtDeref")) (EVar "acc3")))) (EVar "acc2")) (EVar "fis"))))))) (EVar "acc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "rnodeKey")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiInheritedReach")))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "walkBodies" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "walkBodies" ((PVar "w") (PVar "bodies") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "b")) (EMatch (EVar "b") (arm (PTuple (PVar "ps") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "CtxReturn")) (EApp (EApp (EVar "bindPats") (EVar "ps")) (EVar "omEmpty"))) (EVar "body")) (EVar "acc2")))))) (EVar "acc")) (EVar "bodies")))
(DData Private "WalkCtx" () ((variant "CtxReturn" (ConPos)) (variant "CtxGuard" (ConPos)) (variant "CtxGuardBody" (ConPos)) (variant "CtxDeref" (ConPos)) (variant "CtxDelay" (ConPos))) ())
(DTypeSig false "namePos" (TyFun (TyCon "WalkCtx") (TyCon "InitPosition")))
(DFunDef false "namePos" ((PCon "CtxReturn")) (EVar "AtDeref"))
(DFunDef false "namePos" ((PCon "CtxGuard")) (EVar "AtStore"))
(DFunDef false "namePos" ((PCon "CtxGuardBody")) (EVar "AtGuard"))
(DFunDef false "namePos" ((PCon "CtxDeref")) (EVar "AtDeref"))
(DFunDef false "namePos" ((PCon "CtxDelay")) (EVar "AtDelay"))
(DTypeSig false "evalCtx" (TyFun (TyCon "WalkCtx") (TyCon "WalkCtx")))
(DFunDef false "evalCtx" ((PCon "CtxReturn")) (EVar "CtxDeref"))
(DFunDef false "evalCtx" ((PCon "CtxGuard")) (EVar "CtxDeref"))
(DFunDef false "evalCtx" ((PCon "CtxGuardBody")) (EVar "CtxGuardBody"))
(DFunDef false "evalCtx" ((PCon "CtxDeref")) (EVar "CtxDeref"))
(DFunDef false "evalCtx" ((PCon "CtxDelay")) (EVar "CtxDelay"))
(DTypeSig false "componentCtx" (TyFun (TyCon "WalkCtx") (TyCon "WalkCtx")))
(DFunDef false "componentCtx" ((PCon "CtxReturn")) (EVar "CtxGuard"))
(DFunDef false "componentCtx" ((PCon "CtxGuard")) (EVar "CtxGuard"))
(DFunDef false "componentCtx" ((PCon "CtxGuardBody")) (EVar "CtxGuardBody"))
(DFunDef false "componentCtx" ((PCon "CtxDeref")) (EVar "CtxDeref"))
(DFunDef false "componentCtx" ((PCon "CtxDelay")) (EVar "CtxDelay"))
(DTypeSig false "lambdaCtx" (TyFun (TyCon "WalkCtx") (TyCon "WalkCtx")))
(DFunDef false "lambdaCtx" ((PCon "CtxReturn")) (EVar "CtxGuardBody"))
(DFunDef false "lambdaCtx" ((PCon "CtxGuard")) (EVar "CtxGuardBody"))
(DFunDef false "lambdaCtx" ((PCon "CtxGuardBody")) (EVar "CtxGuardBody"))
(DFunDef false "lambdaCtx" ((PCon "CtxDeref")) (EVar "CtxDeref"))
(DFunDef false "lambdaCtx" ((PCon "CtxDelay")) (EVar "CtxDelay"))
(DTypeSig false "isGuarded" (TyFun (TyCon "WalkCtx") (TyCon "Bool")))
(DFunDef false "isGuarded" ((PCon "CtxReturn")) (EVar "True"))
(DFunDef false "isGuarded" ((PCon "CtxGuard")) (EVar "True"))
(DFunDef false "isGuarded" ((PCon "CtxGuardBody")) (EVar "False"))
(DFunDef false "isGuarded" ((PCon "CtxDeref")) (EVar "False"))
(DFunDef false "isGuarded" ((PCon "CtxDelay")) (EVar "False"))
(DTypeSig false "walk" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walk" (PWild PWild PWild (PCon "ELit" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVar" (PVar "n")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkApp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ELam" (PVar "ps") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "lambdaCtx") (EVar "ctx"))) (EApp (EApp (EVar "bindPats") (EVar "ps")) (EVar "bound"))) (EVar "body")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ELet" PWild (PVar "r") (PVar "p") (PVar "e1") (PVar "e2")) (PVar "acc")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "after")) (EVar "e2")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e1")) (EVar "acc"))))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMatch" (PVar "e0") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkArms") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "arms")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "c")) (EVar "acc")))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild) (PVar "acc")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "l")) (EVar "acc"))) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiBinopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "l")) (EVar "acc"))))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EUnOp" (PVar "op") (PVar "x") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiUnopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "x")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "l")) (EVar "acc")))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EFieldAccess" (PVar "e0") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ETuple" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EListLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EArrayLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERangeList" (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "a")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERangeArray" (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "a")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ESlice" (PVar "a") (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "slice"))) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EListLit (EVar "a") (EVar "lo") (EVar "hi"))) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ELetGroup" (PVar "binds") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "b2") (PVar "lb")) (EMatch (EVar "lb") (arm (PCon "LetBind" (PVar "n") PWild PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "b2")))))) (EVar "bound")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "inner")) (EVar "body")) (EApp (EApp (EApp (EApp (EApp (EVar "walkLetBinds") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "inner")) (EVar "binds")) (EVar "acc"))))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ESection" (PVar "s")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkSection") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "s")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EIndex" (PVar "a") (PVar "i")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "index"))) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EListLit (EVar "a") (EVar "i"))) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EHeadAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDo" (PVar "deferred") (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (EIf (EVar "deferred") (ELit (LString "deferThen")) (ELit (LString "andThen")))) (EApp (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "stmts")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EStringInterp" (PVar "parts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "display"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "p")) (EMatch (EVar "p") (arm (PCon "InterpStr" PWild) () (EVar "acc2")) (arm (PCon "InterpExpr" (PVar "e0")) () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc2")))))) (EVar "acc")) (EVar "parts"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "a")) (EMatch (EVar "a") (arm (PCon "GuardArm" (PVar "gs") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "walkGuarded") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "gs")) (EVar "body")) (EVar "acc2")))))) (EVar "acc")) (EVar "arms")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERecordCreate" PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVariantUpdate" PWild (PVar "e0") (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "fromEntries"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "kv")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EApp (EVar "snd") (EVar "kv"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EApp (EVar "fst") (EVar "kv"))) (EVar "acc2"))))) (EVar "acc")) (EVar "kvs"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "fromEntries"))) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EAsPat" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodRef" (PVar "n")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (ELit (LString ""))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictApp" (PVar "n")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "dictRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarAt" (PVar "n") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarId" (PVar "n") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodAt" (PVar "m") (PVar "seed") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "m")) (EVar "seed")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictAt" (PVar "n") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "dictRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ELoc" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDoOrigin" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") PWild (PCon "ENumLit" PWild PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "Some") (ELit (LString "fromInt")))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") PWild (PCon "EWideLit" PWild PWild PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "Some") (ELit (LString "fromInt")))) (EVar "acc")))
(DTypeSig false "walkAll" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkAll" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "es") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e")) (EVar "acc2")))) (EVar "acc")) (EVar "es")))
(DTypeSig false "walkFields" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkFields" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "fs") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "f")) (EMatch (EVar "f") (arm (PCon "FieldAssign" PWild (PVar "e")) () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e")) (EVar "acc2")))))) (EVar "acc")) (EVar "fs")))
(DTypeSig false "walkLetBinds" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkLetBinds" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "binds") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" PWild (PVar "clauses") PWild PWild) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc3") (PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EApp (EApp (EVar "bindPats") (EVar "ps")) (EVar "bound"))) (EVar "body")) (EVar "acc3")))))) (EVar "acc2")) (EVar "clauses")))))) (EVar "acc")) (EVar "binds")))
(DTypeSig false "walkArms" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkArms" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "arms") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "a")) (EMatch (EVar "a") (arm (PCon "Arm" (PVar "p") (PVar "gs") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "walkGuarded") (EVar "w")) (EVar "ctx")) (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (EVar "gs")) (EVar "body")) (EVar "acc2")))))) (EVar "acc")) (EVar "arms")))
(DTypeSig false "walkGuarded" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))))
(DFunDef false "walkGuarded" ((PVar "w") (PVar "ctx") (PVar "bound0") (PVar "xs0") (PVar "body") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "bound") (PList) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "body")) (EVar "acc"))) (clause ((PVar "bound") (PCons (PCon "GBool" (PVar "e")) (PVar "gs")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EVar "bound")) (EVar "gs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "gs")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (EVar "gs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "walkStmts" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkStmts" ((PVar "w") (PVar "ctx") (PVar "bound0") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EVar "acc")) (clause ((PVar "bound") (PList (PCon "DoExpr" (PVar "e"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e")) (EVar "acc"))) (clause ((PVar "bound") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "DoLet" PWild (PVar "r") (PVar "p") (PVar "e") PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "after")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e")) (EVar "acc")))))) (clause ((PVar "bound") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "bound"))) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "DoFieldAssign" PWild PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "walkSection" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Section") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecBare" (PVar "op")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EVar "acc")))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecRight" (PVar "op") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecLeft" (PVar "e") (PVar "op")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "sectionOp" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "sectionOp" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "op") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiBinopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiUnopMethod") (EVar "op"))) (EVar "acc")))))
(DData Private "AppShape" () ((variant "ShapeCtor" (ConPos)) (variant "ShapePartial" (ConPos)) (variant "ShapeDefer" (ConPos)) (variant "ShapeCall" (ConPos))) ())
(DTypeSig false "spine" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "spine" ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "args")) (EApp (EApp (EVar "spine") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args"))))
(DFunDef false "spine" ((PCon "ELoc" PWild (PVar "e")) (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EVar "args")))
(DFunDef false "spine" ((PCon "EDoOrigin" PWild (PVar "e")) (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EVar "args")))
(DFunDef false "spine" ((PCon "EHeadAnnot" (PVar "e") PWild) (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EVar "args")))
(DFunDef false "spine" ((PCon "EAnnot" (PVar "e") PWild) (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EVar "args")))
(DFunDef false "spine" ((PVar "e") (PVar "args")) (ETuple (EVar "e") (EVar "args")))
(DTypeSig false "walkApp" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkApp" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "e") (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "appShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "hd")) (EApp (EMethodRef "length") (EVar "args"))) (arm (PCon "ShapeCtor") () (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "args")) (EVar "acc"))) (arm (PCon "ShapePartial") () (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "hd")) (EVar "acc")))) (arm (PCon "ShapeDefer") () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "a")) (EApp (EApp (EApp (EApp (EVar "walkDeferArg") (EVar "w")) (EVar "bound")) (EVar "a")) (EVar "acc2")))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "hd")) (EVar "acc"))) (EVar "args"))) (arm (PCon "ShapeCall") () (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "hd")) (EVar "acc"))))))))
(DTypeSig false "walkDeferArg" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "walkDeferArg" ((PVar "w") (PVar "bound") (PVar "a") (PVar "acc")) (EMatch (EApp (EVar "directLambda") (EVar "a")) (arm (PCon "Some" (PTuple (PVar "ps") (PVar "body"))) () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "CtxDelay")) (EApp (EApp (EVar "bindPats") (EVar "ps")) (EVar "bound"))) (EVar "body")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "CtxDeref")) (EVar "bound")) (EVar "a")) (EVar "acc")))))
(DTypeSig false "directLambda" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))
(DFunDef false "directLambda" ((PCon "ELam" (PVar "ps") (PVar "body"))) (EApp (EVar "Some") (ETuple (EVar "ps") (EVar "body"))))
(DFunDef false "directLambda" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "directLambda") (EVar "e")))
(DFunDef false "directLambda" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "directLambda") (EVar "e")))
(DFunDef false "directLambda" (PWild) (EVar "None"))
(DTypeSig false "appShape" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyCon "AppShape")))))))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVar" (PVar "n")) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarId" (PVar "n") PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarAt" (PVar "n") PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictAt" (PVar "n") PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodAt" (PVar "m") (PLit (LString "")) PWild) PWild) (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EApp (EApp (EApp (EVar "isPreludeDefer") (EVar "w")) (EVar "bound")) (EVar "m"))) (EVar "ShapeDefer") (EVar "ShapeCall")))
(DFunDef false "appShape" (PWild PWild PWild PWild PWild) (EVar "ShapeCall"))
(DTypeSig false "nameShape" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "AppShape")))))))
(DFunDef false "nameShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "nargs")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "ShapeCall") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (arm (PCon "Some" (PVar "arity")) () (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EBinOp "<" (EVar "nargs") (EVar "arity"))) (EVar "ShapePartial") (EVar "ShapeCall"))) (arm (PCon "None") () (EIf (EApp (EVar "isCtorName") (EVar "n")) (EVar "ShapeCtor") (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EApp (EApp (EApp (EVar "isPreludeDefer") (EVar "w")) (EVar "bound")) (EVar "n"))) (EVar "ShapeDefer") (EVar "ShapeCall"))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "isPreludeDefer" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isPreludeDefer" ((PVar "w") (PVar "bound") (PVar "n")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "$core."))) (EVar "n")) (arm (PCon "Some" (PVar "bare")) () (EApp (EVar "isDeferSpelling") (EVar "bare"))) (arm (PCon "None") () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDeferSpelling") (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwLocalMethods")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiImportedValues")))))))
(DTypeSig false "isDeferSpelling" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDeferSpelling" ((PLit (LString "deferThen"))) (EVar "True"))
(DFunDef false "isDeferSpelling" ((PLit (LString "deferMap"))) (EVar "True"))
(DFunDef false "isDeferSpelling" ((PLit (LString "deferAp"))) (EVar "True"))
(DFunDef false "isDeferSpelling" ((PLit (LString "deferFlatMap"))) (EVar "True"))
(DFunDef false "isDeferSpelling" (PWild) (EVar "False"))
(DTypeSig false "isCtorName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorName" ((PVar "n")) (EMatch (EApp (EVar "nextChar") (EApp (EVar "startCursor") (EVar "n"))) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PTuple (PVar "c") PWild)) () (EIf (EApp (EVar "not") (EApp (EVar "charIsUpper") (EVar "c"))) (EVar "False") (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "."))) (EVar "n")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" PWild) () (EMatch (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "n"))) (arm (PCon "Some" (PVar "seg")) () (EApp (EVar "isCtorName") (EVar "seg"))) (arm (PCon "None") () (EVar "False")))))))))
(DTypeSig false "bareSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareSpelling" ((PVar "n")) (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "$core."))) (EVar "n"))))
(DTypeSig false "mention" (TyFun (TyCon "String") (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyCon "InitMention")))))
(DFunDef false "mention" ((PVar "t") (PVar "k") (PVar "p")) (ERecordCreate "InitMention" ((fa "mentionTarget" (EVar "t")) (fa "mentionKind" (EVar "k")) (fa "mentionPosition" (EVar "p")))))
(DTypeSig false "nameRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "nameRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "acc") (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "n")) (EVar "ByName")) (EApp (EVar "namePos") (EVar "ctx"))) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "viaMethod") (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "n")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "ByDispatch")) (EVar "pos")) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "importedRef") (EVar "w")) (EVar "pos")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "foreignRef") (EVar "w")) (EVar "pos")) (EVar "n")) (EVar "viaMethod"))))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "dictRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "dictRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "acc") (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "n")) (EVar "ByName")) (EApp (EVar "namePos") (EVar "ctx"))) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "viaDict") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiCalleeIfaces")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "ByDispatch")) (EVar "pos")) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "ByDispatch")) (EVar "pos")) (EVar "acc"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "importedRef") (EVar "w")) (EVar "pos")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "foreignRef") (EVar "w")) (EVar "pos")) (EVar "n")) (EVar "viaDict"))))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "methodRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))))
(DFunDef false "methodRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "m") (PVar "seed") (PVar "acc")) (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "asName") (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EVar "w") "iwTop")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "bound")))) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "m")) (EVar "ByName")) (EVar "pos")) (EVar "acc")) (EVar "acc"))) (DoLet false false (PVar "viaSeed") (EIf (EBinOp "==" (EVar "seed") (ELit (LString ""))) (EVar "asName") (EMatch (EApp (EApp (EVar "stripPrefix") (EFieldAccess (EVar "w") "iwSeedPrefix")) (EVar "seed")) (arm (PCon "Some" (PVar "local")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "local")) (EFieldAccess (EVar "w") "iwTop")))) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "local")) (EVar "ByName")) (EVar "pos")) (EVar "asName"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "foreignRef") (EVar "w")) (EVar "pos")) (EVar "seed")) (EVar "asName")))))) (DoExpr (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "ByDispatch")) (EVar "pos")) (EVar "keys")) (EVar "viaSeed"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "ByDispatch")) (EVar "pos")) (EVar "viaSeed")))))))
(DTypeSig false "sugarMethodRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "sugarMethodRef" ((PVar "w") (PVar "ctx") (PVar "m") (PVar "acc")) (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "ByDispatch")) (EApp (EVar "namePos") (EApp (EVar "evalCtx") (EVar "ctx")))) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "ByDispatch")) (EApp (EVar "namePos") (EApp (EVar "evalCtx") (EVar "ctx")))) (EVar "acc")))))
(DTypeSig false "operatorRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "operatorRef" (PWild PWild (PCon "None") (PVar "acc")) (EVar "acc"))
(DFunDef false "operatorRef" ((PVar "w") (PVar "ctx") (PCon "Some" (PVar "m")) (PVar "acc")) (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "ByOperator")) (EApp (EVar "namePos") (EApp (EVar "evalCtx") (EVar "ctx")))) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "foreignRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitPosition") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "foreignRef" ((PVar "w") (PVar "pos") (PVar "n") (PVar "acc")) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "w") "iwOrphans")) (EApp (EVar "isCtorName") (EVar "n"))) (EVar "acc") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "o")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "o")) (EVar "ByOrphan")) (EVar "pos")) (EVar "acc2")))) (EVar "acc")) (EFieldAccess (EVar "w") "iwOrphans"))))
(DTypeSig false "importedRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitPosition") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "importedRef" ((PVar "w") (PVar "pos") (PVar "n") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiImportedReach")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EApp (EVar "importedNode") (EVar "n"))) (EVar "ByUnimported")) (EVar "pos")) (EVar "acc")) (EVar "acc")))
(DTypeSig false "methodKeys" (TyFun (TyCon "InitWalk") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "methodKeys" ((PVar "w") (PVar "n")) (EBlock (DoLet false false (PVar "table") (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiMethodIfaces")) (DoLet false false (PVar "bare") (EApp (EVar "bareSpelling") (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "bare")) (EVar "table")) (arm (PCon "Some" (PVar "keys")) () (EApp (EVar "Some") (EVar "keys"))) (arm (PCon "None") () (EMatch (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "bare"))) (arm (PCon "Some" (PVar "seg")) ((GBool (EBinOp "/=" (EVar "seg") (EVar "bare")))) (EApp (EApp (EVar "omLookup") (EVar "seg")) (EVar "table"))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "dispatchTo" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "dispatchTo" ((PVar "w") (PVar "kind") (PVar "pos") (PVar "keys") (PVar "acc")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "w") "iwImpls")) (EVar "acc") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "key")) (EApp (EApp (EApp (EApp (EApp (EVar "dispatchKey") (EVar "w")) (EVar "kind")) (EVar "pos")) (EVar "key")) (EVar "acc2")))) (EVar "acc")) (EVar "keys"))))
(DTypeSig false "dispatchKey" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "dispatchKey" ((PVar "w") (PVar "kind") (PVar "pos") (PVar "key") (PVar "acc")) (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "kind")) (EVar "pos")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "closure") (EApp (EApp (EVar "optionOr") (EListLit (EVar "key"))) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiDispatchClosure")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "kind")) (EVar "pos")) (EVar "acc2")) (EApp (EApp (EApp (EApp (EVar "toImpls") (EIf (EBinOp "==" (EVar "k") (EVar "key")) (EVar "kind") (EVar "ByClosure"))) (EVar "pos")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "w") "iwImplsByKey")))) (EVar "acc2"))))) (EApp (EApp (EApp (EApp (EVar "toImpls") (EVar "kind")) (EVar "pos")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (ELit (LString ""))) (EFieldAccess (EVar "w") "iwImplsByKey")))) (EVar "acc"))) (EVar "closure")))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "toEvery" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "toEvery" ((PVar "w") (PVar "kind") (PVar "pos") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "toImpls") (EVar "kind")) (EVar "pos")) (EFieldAccess (EVar "w") "iwImpls")) (EVar "acc")))
(DTypeSig false "toImpls" (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "toImpls" ((PVar "kind") (PVar "pos") (PVar "impls") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "i")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "i")) (EVar "kind")) (EVar "pos")) (EVar "acc2")))) (EVar "acc")) (EVar "impls")))
(DTypeSig false "bindPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPats" ((PVar "ps") (PVar "bound")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "patBoundNames")) (EVar "ps"))) (EVar "bound")))
(DTypeSig false "bindPat" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPat" ((PVar "p") (PVar "bound")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBoundNames") (EVar "p"))) (EVar "bound")))
(DTypeSig true "initOrder" (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "initOrder" ((PVar "g")) (EApp (EApp (EApp (EVar "orderOf") (EVar "None")) (EApp (EVar "initialisedValues") (EVar "g"))) (EVar "g")))
(DTypeSig false "orderOf" (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "orderOf" (PWild (PList) PWild) (EListLit))
(DFunDef false "orderOf" (PWild (PList (PVar "v")) PWild) (EListLit (EFieldAccess (EVar "v") "inodeName")))
(DFunDef false "orderOf" ((PVar "shared") (PVar "values") (PVar "g")) (EBlock (DoLet false false (PVar "adj") (EMatch (EVar "shared") (arm (PCon "Some" (PVar "r")) () (EFieldAccess (EVar "r") "mrAdj")) (arm (PCon "None") () (EApp (EVar "adjacency") (EVar "g"))))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "reachedFrom") (EVar "adj")) (EVar "values")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoLet false false (PVar "compOf") (EMatch (EVar "shared") (arm (PCon "Some" (PVar "r")) () (EFieldAccess (EVar "r") "mrComp")) (arm (PCon "None") () (EFieldAccess (EApp (EApp (EVar "mayReachOver") (EVar "adj")) (EVar "reached")) "mrComp")))) (DoExpr (EApp (EApp (EApp (EVar "orderOver") (EVar "compOf")) (EVar "reached")) (EVar "g")))))
(DTypeSig false "orderOver" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "orderOver" ((PVar "compOf") (PVar "nodes") (PVar "g")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EApp (EVar "componentMembers") (EVar "compOf")) (EApp (EVar "reverseL") (EVar "nodes"))) (EMethodRef "empty"))) (DoLet false false (PVar "deps") (EApp (EApp (EApp (EVar "componentDeps") (EVar "compOf")) (EVar "nodes")) (EMethodRef "empty"))) (DoLet false false (PVar "indegree") (EApp (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "ds")) (EApp (EVar "M.size") (EVar "ds")))) (EVar "deps"))) (DoLet false false (PVar "dependents") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "s") (PVar "ds") (PVar "acc")) (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "d") PWild (PVar "acc2")) (EApp (EApp (EApp (EVar "M.set") (EVar "d")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "acc2"))))) (EVar "acc2")))) (EVar "acc")) (EVar "ds")))) (EMethodRef "empty")) (EVar "deps"))) (DoLet false false (PVar "ready") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "s") (PVar "ms") (PVar "acc")) (EIf (EBinOp "==" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "indegree"))) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "M.set") (EApp (EVar "firstOrder") (EVar "ms"))) (EVar "s")) (EVar "acc")) (EVar "acc")))) (EMethodRef "empty")) (EVar "members"))) (DoExpr (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kahn") (EVar "g")) (EVar "members")) (EVar "dependents")) (EVar "indegree")) (EVar "ready")) (EListLit))))))
(DTypeSig false "reachedFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "List") (TyCon "InitNode"))))))
(DFunDef false "reachedFrom" ((PVar "adj") (PVar "roots") (PVar "nodes")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EApp (EVar "reachClosure") (EVar "adj")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "inodeName"))) (EVar "roots"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "inodeName")) (EVar "seen")))) (EVar "nodes")))))
(DTypeSig false "reachClosure" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "reachClosure" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "reachClosure" ((PVar "adj") (PCons (PVar "x") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "seen")) (EApp (EApp (EApp (EVar "reachClosure") (EVar "adj")) (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "reachClosure") (EVar "adj")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EBinOp "::" (EVar "t") (EVar "acc")))) (EVar "rest")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "adj"))))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "seen"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DData Private "MayReach" () ((variant "MayReach" (ConNamed (field "mrAdj" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "mrComp" (TyApp (TyCon "OrdMap") (TyCon "Int")))))) ())
(DTypeSig false "mayReach" (TyFun (TyCon "InitGraph") (TyCon "MayReach")))
(DFunDef false "mayReach" ((PVar "g")) (EApp (EApp (EVar "mayReachOver") (EApp (EVar "adjacency") (EVar "g"))) (EFieldAccess (EVar "g") "igraphNodes")))
(DTypeSig false "adjacency" (TyFun (TyCon "InitGraph") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "adjacency" ((PVar "g")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "inodeName") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mentionTarget"))) (EFieldAccess (EVar "n") "inodeMentions"))))) (EFieldAccess (EVar "g") "igraphNodes"))) (EVar "omEmpty")))
(DTypeSig false "mayReachOver" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyCon "MayReach"))))
(DFunDef false "mayReachOver" ((PVar "adj") (PVar "nodes")) (ERecordCreate "MayReach" ((fa "mrAdj" (EVar "adj")) (fa "mrComp" (EApp (EApp (EApp (EVar "componentIndex") (EApp (EApp (EVar "tarjanSCCs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "inodeName"))) (EVar "nodes"))) (EVar "adj"))) (ELit (LInt 0))) (EVar "omEmpty"))))))
(DTypeSig false "componentIndex" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "componentIndex" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "componentIndex" ((PCons (PVar "c") (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "componentIndex") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "i")) (EVar "a")))) (EVar "acc")) (EVar "c"))))
(DTypeSig false "componentMembers" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode")))))))
(DFunDef false "componentMembers" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "componentMembers" ((PVar "compOf") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EVar "compOf")))) (DoExpr (EApp (EApp (EApp (EVar "componentMembers") (EVar "compOf")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "c")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "c")) (EVar "acc"))))) (EVar "acc"))))))
(DTypeSig false "componentDeps" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "componentDeps" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "componentDeps" ((PVar "compOf") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EVar "compOf")))) (DoLet false false (PVar "mine") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "s") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "compOf")) (arm (PCon "Some" (PVar "d")) () (EIf (EBinOp "==" (EVar "d") (EVar "c")) (EVar "s") (EApp (EApp (EApp (EVar "M.set") (EVar "d")) (ELit LUnit)) (EVar "s")))) (arm (PCon "None") () (EVar "s"))))) (EApp (EApp (EVar "optionOr") (EMethodRef "empty")) (EApp (EApp (EVar "M.get") (EVar "c")) (EVar "acc")))) (EFieldAccess (EVar "n") "inodeMentions"))) (DoExpr (EApp (EApp (EApp (EVar "componentDeps") (EVar "compOf")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "c")) (EVar "mine")) (EVar "acc"))))))
(DTypeSig false "firstOrder" (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyCon "Int")))
(DFunDef false "firstOrder" ((PList)) (ELit (LInt 0)))
(DFunDef false "firstOrder" ((PCons (PVar "n") PWild)) (EFieldAccess (EVar "n") "inodeOrder"))
(DTypeSig false "kahn" (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "kahn" ((PVar "g") (PVar "members") (PVar "dependents") (PVar "indegree") (PVar "ready") (PVar "out")) (EMatch (EApp (EVar "M.minView") (EVar "ready")) (arm (PCon "None") () (EVar "out")) (arm (PCon "Some" (PTuple PWild (PVar "s") (PVar "rest"))) () (EBlock (DoLet false false (PVar "ms") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "members")))) (DoLet false false (PVar "out2") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ValueNode")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "g") "igraphNotInitialised")))) (EBinOp "::" (EFieldAccess (EVar "n") "inodeName") (EVar "acc")) (EVar "acc")))) (EVar "out")) (EVar "ms"))) (DoLet false false (PTuple (PVar "indegree2") (PVar "ready2")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "st") (PVar "d")) (EMatch (EVar "st") (arm (PTuple (PVar "deg") (PVar "rdy")) () (EBlock (DoLet false false (PVar "left") (EBinOp "-" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "deg"))) (ELit (LInt 1)))) (DoLet false false (PVar "deg2") (EApp (EApp (EApp (EVar "M.set") (EVar "d")) (EVar "left")) (EVar "deg"))) (DoExpr (EIf (EBinOp "==" (EVar "left") (ELit (LInt 0))) (ETuple (EVar "deg2") (EApp (EApp (EApp (EVar "M.set") (EApp (EVar "firstOrder") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "members"))))) (EVar "d")) (EVar "rdy"))) (ETuple (EVar "deg2") (EVar "rdy"))))))))) (ETuple (EVar "indegree") (EVar "rest"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "dependents"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kahn") (EVar "g")) (EVar "members")) (EVar "dependents")) (EVar "indegree2")) (EVar "ready2")) (EVar "out2")))))))
