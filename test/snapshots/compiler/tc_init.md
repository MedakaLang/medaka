# META
source_lines=2299
stages=DESUGAR,MARK
# SOURCE
-- tc_init: the initialisation graph of one module's top-level values, the two rules read off
-- it (purity, value cycles) and the order it implies.
-- The nodes are the module's top-level bindings and one node per local `impl`; a node's
-- mentions are what its bodies may reach, each with the position the cycle rule reads.
-- `localCycles` reads the cycle rule off a local binding group the same way.
--
-- Spec: language-design "Top-level initialisation (L1)", I1 (order), I2 (purity), I3 (value
-- cycles), I6 (constrained nullary bindings).  The position split is OCaml `Rec_check`'s
-- Dereference/Guard/Delay modes lifted to the module graph, with Guard split in two: a value
-- has no pre-allocated block to backpatch, so a stored component is read at initialisation
-- and only a guarded lambda body is not.
--
-- The walk over-approximates by construction: a missing mention becomes an uninitialised read
-- once initialisation is strict, so every `Expr` and `Pat` arm is handled explicitly and an
-- unknown name or interface widens to every local impl rather than to nothing.  Every impl
-- a site can select is declared in the module's import closure (DICT-SEMANTICS §8 I5), so
-- it is initialised earlier and is not a node here.
--
-- Closure rule: this module may import `tc_types`, `tc_env` and the leaves below them; it may
-- not import `tc_groups`, which imports it, nor `tc_module`, `tc_stamp`, `tc_global`,
-- `typecheck`, or anything in `backend/`, `ir/`, `eval/`, `driver/` or `tools/`.

import types.tc_types.{ModuleCtx(..)}
import types.tc_class_env.{ceRowIface, ceRowMethods, ceRowOrd, ceRowSupers}
import types.tc_decl_envs.{
  ClassEnv(..), DeclEnvModule(..), DeclEnvs(..), MethodEnv(..), CeMethod(..)
}
import types.tc_method_env.{methodRowIface, originMethodName}
import types.tc_impl_env.{ieRowTriple, ieRowsRequiring, ieScopedFor, reachesOrd}
import types.tc_bindings.{ModuleBindings(..), ModuleSeed(..)}
import frontend.route.{anyRoute, routeWords}
import frontend.ast.{
  OpPlace(..),
  Arm(..),
  Constraint(..),
  Decl(..),
  DoStmt(..),
  EvId(..),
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
  Route(..),
  Section(..),
  Super(..),
  Ty(..),
  UsePath(..),
  ifaceIdentity,
  isUnminted,
  patBoundNames,
}
import list.{indexed, last, span}
import map as M
import string.{nextChar, split, splitOnce, startCursor, stripPrefix}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omFromPairs, omHasKey, omInsert, omLookup,
  omMapValues, omSize
}
import support.scc.{tarjanSCCs}
import support.util.{
  filterList,
  isEmptyL,
  isNonEmptyL,
  joinWith,
  lastSegment,
  reverseL,
}
import types.effect_rows.{renderAtoms, rowFlat}
import types.evidence_complete.{isInstanceKey}
import types.repr.{IfaceRef(..), Scheme(..), VecObl(..), ppTyAtom}
import types.route_key.{implRouteKeyWord}
import types.stored_reads.{
  StoredDef(..), StoredRead(..), StoredRow(..), StoredTable, StoredUse(..),
  DictReads(..), defaultOwner, defaultRowsOf, readsThrough, storeModule,
  storedMethodReads, storedRowOf, valueOwner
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
  -- a method as the module spells it -> the name its interface declares
  iiMethodOrigin : String -> String,
  -- interface key -> its reflexive-transitive dispatch closure: supers, the `requires` of
  -- every impl row of it, and the method-level constraints of its methods
  iiDispatchClosure : OrdMap (List String),
  -- constrained callee spelling -> its constraint interface keys (imported, then prelude)
  iiCalleeIfaces : OrdMap (List String),
  -- constrained callee spelling -> the owner its stored row is under (`valueOwner`)
  iiCalleeOwner : String -> Option String,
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
}

-- How a later rule may use a mention.  `AtDeref` is evaluated when the node runs (an
-- application head or argument, a scrutinee, a `let` right-hand side, an operand);
-- `AtStore` is stored when the node runs (a constructor, tuple, list or record component, or
-- an argument of an under-saturated local call), so a value it names is read then, a
-- definition without parameters it names is run then (`inodeRuns`), and a function it
-- names is not run; `AtGuard` is inside a lambda in such a position or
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
-- target impl's own interface; an operator or literal on it; or an interface of the site's
-- dispatch closure other than its own.
public export data InitEdgeKind =
  | ByName
  | ByDispatch
  | ByOperator
  | ByClosure
  deriving (Eq, Debug)

-- [mentionSite] is the dispatch site whose edge this is, `None` for an edge no site with
-- an id makes (a section, a sugar method, an id-less `EMethodRef` or `EDictApp`), which
-- `narrowSolvedSites` narrows by no route.  [mentionTarget] is a node, or a set of local
-- impls (`igraphImplSets`) that `atNodes` reads as one mention of each.
public export data InitMention = InitMention {
  mentionTarget : String,
  mentionKind : InitEdgeKind,
  mentionPosition : InitPosition,
  mentionSite : Option EvId,
  mentionUse : InitUse,
}

-- What a mention uses of its target when it stores it: the target itself; the method of
-- it; or, before `narrowSolvedSites` reads the stored rows, a dictionary the binding of
-- the owner is handed, `None` for a binding with no known owner.  `UseNothing` reaches
-- the target and evaluates nothing of it.
public export data InitUse =
  | UseTarget
  | UseMethod String
  | UseCallee (Option String)
  | UseNothing

-- A function node's body runs when it is called and a constrained nullary binding is a
-- function of its dictionaries (I6), so only a `ValueNode` is initialised.  A local
-- interface's default method body is no node: it runs as part of every impl that takes
-- it (`localDefaults`).
public export data InitNodeKind =
  | ValueNode
  | FunctionNode
  | ImplNode
  deriving (Eq, Debug)

-- [inodeOrder] is the node's source position among the module's nodes; [inodeLabel] is
-- how a diagnostic spells the node, `impl I T` for an impl.  [inodeRuns] holds, for each
-- definition of the node that a use evaluates with no argument (I6: a constrained nullary
-- binding, under "", and an impl's method without parameters), the mentions its body reads
-- when it is evaluated.
public export data InitNode = InitNode {
  inodeName : String,
  inodeLabel : String,
  inodeKind : InitNodeKind,
  inodeOrder : Int,
  inodeLoc : Option Loc,
  inodeMentions : List InitMention,
  inodeRuns : OrdMap (List InitMention),
}

-- [igraphNotInitialised] holds the value nodes I4 and I6 exempt from initialisation;
-- [igraphImplWords] maps each local impl's dictionary word (`implRouteKeyWord`) to its
-- node, and [igraphImplSets] each set of impls a mention may name to the nodes in it, in
-- source order: a site mentions a set once, whatever its size, so the walk does not visit
-- every impl at every site.  The rules and the order read mentions of nodes alone.
public export data InitGraph = InitGraph {
  igraphNodes : List InitNode,
  igraphNotInitialised : OrdMap Unit,
  igraphImplWords : OrdMap (List LocalImpl),
  igraphImplSets : OrdMap (List String),
}

-- A local impl's node, its place among the module's nodes and the set its interface puts
-- it in.
data LocalImpl = LocalImpl {
  limplName : String,
  limplPlace : Int,
  limplSet : String,
}

-- ── the rules ────────────────────────────────────────────────────────────────

-- A top-level value that breaks a rule, with the value's name and its binding's location:
-- I2 with the row it performs, as a signature would write it; I3 with the labels of the path
-- from the value back to itself.
public export data InitViolation =
  | ImpureValue String String (Option Loc)
  | CyclicValue String (List String) (List String) (Option Loc)

-- The rules over every initialised value node (not a function, an impl, `main` or a
-- constrained nullary binding), purity before cycles for each.
checkInitRules : InitInputs -> InitGraph -> List InitViolation
checkInitRules inputs g0 =
  let g = atNodes g0
  let values = initialisedValues g
  let reads = initReadsOf g
  rulesOver inputs g values reads (valueReach g reads values)

-- I3 over the members of a local binding group, read as the top level of a module that
-- declares nothing else: the group's values that evaluate themselves.  The tables are
-- empty because a local group declares no impl, so no dispatch site has an edge in it,
-- and the effects of a local value are its enclosing body's, so I2 does not apply.
export
localCycles : List LetBind -> List InitViolation
localCycles binds =
  let inputs = InitInputs {
    iiModule = "",
    iiDecls = [DLetGroup False binds],
    iiSchemes = omEmpty,
    iiMethodIfaces = omEmpty,
    iiMethodOrigin = identity,
    iiDispatchClosure = omEmpty,
    iiCalleeIfaces = omEmpty,
    iiCalleeOwner = _ => None,
    iiBinopMethod = _ => None,
    iiUnopMethod = _ => None,
    iiImportedValues = omEmpty,
    iiConstrained = omEmpty,
    iiExempt = omEmpty,
  }
  checkInitRules inputs (initGraphOf inputs)

-- The rules and the order of one graph, which share the may-reach components when the
-- rules compute them.
export
initRulesAndOrder : InitInputs -> InitGraph -> (List InitViolation, List String)
initRulesAndOrder inputs g0 =
  let g = atNodes g0
  let values = initialisedValues g
  let reads = initReadsOf g
  let reach = valueReach g reads values
  (rulesOver inputs g values reads reach, orderOf reach values g)

-- The value nodes that are initialised: not `main` (I4) and not a constrained nullary
-- binding (I6).
initialisedValues : InitGraph -> List InitNode
initialisedValues g = filter (isInitialised g) g.igraphNodes

-- What a stored mention reads: every value node's name, and what each node runs without an
-- argument (`inodeRuns`).
data InitReads = InitReads {
  irValues : OrdMap Unit,
  irRuns : OrdMap (OrdMap (List InitMention)),
}

initReadsOf : InitGraph -> InitReads
initReadsOf g = InitReads {
  irValues =
    fold
      (acc n =>
        if n.inodeKind == ValueNode then omInsert n.inodeName () acc else acc)
      omEmpty
      g.igraphNodes,
  irRuns =
    fold
      (acc n =>
        if omSize n.inodeRuns == 0 then
          acc
        else
          omInsert n.inodeName n.inodeRuns acc)
      omEmpty
      g.igraphNodes,
}

rulesOver : InitInputs ->
  InitGraph ->
  List InitNode ->
  InitReads ->
  Option MayReach ->
  List InitViolation
rulesOver inputs g values reads reach =
  let labels =
    fold
      (acc n =>
        if n.inodeKind == ImplNode then
          omInsert n.inodeName n.inodeLabel acc
        else
          acc)
      omEmpty
      g.igraphNodes
  let readers = option omEmpty (runReaders reads) reach
  let evaluates = readsAtInit reads readers
  let violations =
    flatMap
      (n => purityViolation inputs n ++ cycleViolation reach evaluates labels n)
      values
  match reach
    Some r => joinCycles r violations
    None => violations

-- One violation for each component: of the values of one component that evaluate
-- themselves, the first carries the names of the rest.
joinCycles : MayReach -> List InitViolation -> List InitViolation
joinCycles reach violations =
  let cycleOf name = option name intToString (omLookup name reach.mrComp)
  let members =
    fold
      (acc v => match v
        CyclicValue name _ _ _ =>
          let key = cycleOf name
          omInsert key (name :: optionOr [] (omLookup key acc)) acc
        ImpureValue _ _ _ => acc)
      omEmpty
      (reverseL violations)
  let joined v = match v
    CyclicValue name path _ loc =>
      match optionOr [] (omLookup (cycleOf name) members)
        first :: rest if first == name => Some (CyclicValue name path rest loc)
        _ => None
    ImpureValue _ _ _ => Some v
  filterMap joined violations

-- Whether a mention reads its target while its own node initialises: it evaluates the
-- target, it stores a value, or it stores a definition of [readers] (`runReaders`).
readsAtInit : InitReads -> OrdMap Unit -> InitMention -> Bool
readsAtInit reads readers m = match m.mentionPosition
  AtDeref => True
  AtStore =>
    omHasKey m.mentionTarget reads.irValues
      || option False (k => omHasKey k readers) (runOf m)
  AtGuard => False
  AtDelay => False

runKey : String -> String -> String
runKey node def = "\{node} \{def}"

-- The definition [m] runs where it stores one without parameters.
runOf : InitMention -> Option String
runOf m = match m.mentionUse
  UseTarget => Some (runKey m.mentionTarget "")
  UseMethod def => Some (runKey m.mentionTarget def)
  UseCallee _ => None
  UseNothing => None

-- The definitions (`runKey`) whose evaluation reads a node of their own node's component,
-- through the definitions it stores in turn.  A definition that leads back to a component
-- is a member of it, so no other one can read it.
runReaders : InitReads -> MayReach -> OrdMap Unit
runReaders reads reach =
  let inOwn node m =
    omLookup m.mentionTarget reach.mrComp == omLookup node reach.mrComp
  let runs =
    flatMap
      ((node, defs) =>
        map
          ((def, ms) => (runKey node def, filter (inOwn node) ms))
          (M.entries defs))
      (M.entries reads.irRuns)
  let direct = filter ((_, ms) => any (readsAtInit reads omEmpty) ms) runs
  let storedBy =
    fold
      (acc (key, ms) =>
        fold
          (acc2 m => match runOf m
            Some used =>
              omInsert used (key :: optionOr [] (omLookup used acc2)) acc2
            None => acc2)
          acc
          ms)
      omEmpty
      runs
  reachSet storedBy (map fst direct)

-- The may-reach components I3 reads, or `None` when every value is alone in its own.  A
-- value that reads no node at initialisation, or that no other node mentions, is alone in
-- its component, so the components are computed only when some node mentions a value that
-- reads one.
valueReach : InitGraph -> InitReads -> List InitNode -> Option MayReach
valueReach g reads values =
  let mayRead m =
    readsAtInit reads omEmpty m
      || m.mentionPosition == AtStore && omHasKey m.mentionTarget reads.irRuns
  let evaluating =
    fold
      (acc n =>
        if any mayRead n.inodeMentions then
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
-- and the node is a value (`AtStore`), or what it stores is run then and reads the node
-- (`inodeRuns`).  A stored function is not run, and an `AtGuard` or `AtDelay` mention is
-- not read until called.  [evaluates] tells such a read (`readsAtInit`).  The path is the
-- shortest one back to the value whose first hop is such a read; a later hop is any
-- mention inside the component, since a function or impl node's body may run when called.
cycleViolation : Option MayReach ->
  (InitMention -> Bool) ->
  OrdMap String ->
  InitNode ->
  List InitViolation
cycleViolation reach evaluates labels n =
  let c = do
    r <- reach
    omLookup n.inodeName r.mrComp
  let inGroup t = match reach
    Some r => omLookup t r.mrComp == c
    None => t == n.inodeName
  let starts =
    fold
      (acc m =>
        if inGroup m.mentionTarget && evaluates m then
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
          []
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
        expandFrontier
          (t => omLookup t reach.mrComp == c)
          reach.mrAdj
          frontier
          parents
      if omHasKey goal seen then
        unwindPath seen goal []
      else
        go (reverseL next) seen

-- One breadth-first level: the nodes [admit] lets through that [frontier] reaches over
-- [adj] and [parents] has not seen, newest first, with [parents] extended by each.
expandFrontier : (String -> Bool) ->
  OrdMap (List String) ->
  List String ->
  OrdMap (Option String) ->
  (List String, OrdMap (Option String))
expandFrontier admit adj frontier parents =
  fold
    (st x =>
      fold
        (st2 t => match st2
          (nx, ps) =>
            if admit t && not (omHasKey t ps) then
              (t :: nx, omInsert t (Some x) ps)
            else
              st2)
        st
        (optionOr [] (omLookup x adj)))
    ([], parents)
    frontier

unwindPath : OrdMap (Option String) -> String -> List String -> List String
unwindPath parents x acc = match omLookup x parents
  Some (Some p) => unwindPath parents p (x :: acc)
  _ => x :: acc

-- ── the input projection ─────────────────────────────────────────────────────

-- The inputs at the end of a module's check: [marked] is the tree `checkModuleFullDiags`
-- returns and [envs] the whole-graph declaration envelope.
export
initInputsAt : String ->
  ModuleSeed ->
  ModuleBindings ->
  List Decl ->
  ModuleCtx ->
  DeclEnvs ->
  (String -> Option String) ->
  (String -> Option String) ->
  (String -> Option String) ->
  InitInputs
initInputsAt mid seed bindings marked mctx envs binop unop calleeOwner =
  let constrained = constrainedOf mctx
  let dispatching = declaresImpl marked
  InitInputs {
    iiModule = mid,
    iiDecls = marked,
    iiSchemes = bindings.mbStandaloneSchemes,
    iiMethodIfaces =
      if dispatching || storesDefinition constrained marked then
        methodIfacesOf envs mid
      else
        omEmpty,
    iiMethodOrigin = originMethodName mctx,
    iiDispatchClosure =
      if dispatching then dispatchClosureOf envs mid else omEmpty,
    iiCalleeIfaces = if dispatching then calleeIfacesOf mctx else omEmpty,
    iiCalleeOwner = calleeOwner,
    iiBinopMethod = binop,
    iiUnopMethod = unop,
    iiImportedValues = seed.msImportedNames,
    iiConstrained = constrained,
    iiExempt = omInsert "main" () omEmpty,
  }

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

-- Each method name with the interfaces module [mid] reaches that declare it.  A
-- name is kept with none, which reads as a name that is no method: an interface
-- the module has no import path to gives its names nothing to dispatch to, and
-- the module's verdict may not turn on what else the program loads.
methodIfacesOf : DeclEnvs -> String -> OrdMap (List String)
methodIfacesOf envs mid =
  omMapValues
    (rows =>
      map
        (r => refKey (methodRowIface r))
        (filterList (r => reachesOrd mid envs r.mrOrd) rows))
    envs.deMethods.meByName

calleeIfacesOf : ModuleCtx -> OrdMap (List String)
calleeIfacesOf mctx =
  let keysOf obls = map (o => refKey o.voIface) obls
  let core =
    omMapValues keysOf mctx.mcGraph.crossRun.coreSchemeObligationsRef.value
  M.foldWithKey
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
-- closure for every key that has a step.  The impl rows are the ones module [mid] can
-- select (DICT-SEMANTICS §8 I5), and the interface rows those of the modules it
-- reaches: a `requires` of a row in scope names an interface its own module
-- imports, which [mid] then reaches too.
dispatchClosureOf : DeclEnvs -> String -> OrdMap (List String)
dispatchClosureOf envs mid =
  let withSupers =
    fold
      (acc row =>
        addSteps
          (refKey (ceRowIface row))
          (map (s => ifaceIdentity s.superOrigin s.superHead) (ceRowSupers row)
            ++ flatMap (m => tyConstraintKeys m.cmType []) (ceRowMethods row))
          acc)
      omEmpty
      (filterList (r => reachesOrd mid envs (ceRowOrd r)) envs.deIfaces.ceRows)
  let steps =
    fold
      (acc row => match ieRowTriple row
        (ir, _, reqs) =>
          addSteps
            (refKey ir)
            (map (q => ifaceIdentity q.requireOrigin q.requireHead) reqs)
            acc)
      withSupers
      (ieRowsRequiring (ieScopedFor mid envs envs.deImpls))
  M.foldWithKey
    (acc k _ => omInsert k (closureFrom steps [k] omEmpty []) acc)
    omEmpty
    steps

addSteps : String -> List a -> OrdMap (List a) -> OrdMap (List a)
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

-- One clause: the method it defines, "" for a binding, its parameters and its body.
data RawClause = RawClause {
  rcName : String,
  rcParams : List Pat,
  rcBody : Expr,
}

-- One node before its walk: [rnodeArity] is the declared parameter count, [rnodeKey] an
-- impl's interface key and [rnodeWord] its dictionary word.
data RawNode = RawNode {
  rnodeName : String,
  rnodeLabel : String,
  rnodeKind : InitNodeKind,
  rnodeArity : Int,
  rnodeLoc : Option Loc,
  rnodeBodies : List RawClause,
  rnodeKey : String,
  rnodeWord : String,
}

-- The walk's fixed context: the inputs, each local top-level binding's arity, the sets of
-- local impls (`igraphImplSets`), the set of each interface key that has one, and the
-- local method names.
data InitWalk = InitWalk {
  iwInputs : InitInputs,
  iwTop : OrdMap Int,
  iwImplSets : OrdMap (List String),
  iwSetOfKey : OrdMap String,
  iwLocalMethods : OrdMap Unit,
  -- whether the walk reads a definition for the module's importers (`storedDefsOf`): it
  -- keeps every use of a dictionary, whatever impls the module declares, and mentions no
  -- node
  iwForImporters : Bool,
}

-- The source-ordered raw nodes of [decls], a multi-clause function's run of `DFunDef`s
-- folded into one node.
rawNodes : List Decl -> List RawNode
rawNodes decls = reverseL (rawNodesGo 0 decls [])

rawNodesGo : Int -> List Decl -> List RawNode -> List RawNode
rawNodesGo _ [] acc = acc
rawNodesGo k ((DAttrib _ d) :: rest) acc = rawNodesGo k (d :: rest) acc
rawNodesGo k ((DFunDef _ n ps body site _) :: rest) acc =
  rawNodesGo k rest (addClause n ps body site acc)
rawNodesGo k ((DLetGroup _ binds) :: rest) acc =
  rawNodesGo
    k
    rest
    (fold
      (acc2 b => match b
        LetBind n clauses site _ =>
          bindingNode
              n
              (map
                (c => match c
                  FunClause ps body => RawClause "" ps body)
                clauses)
              (Some site)
            :: acc2)
      acc
      binds)
rawNodesGo k ((DImpl { iface, tys, methods, implOrigin }) :: rest) acc =
  let node = RawNode {
    rnodeName = "impl#\{intToString k}:\{iface}",
    rnodeLabel = joinWith " " ("impl" :: iface :: map ppTyAtom tys),
    rnodeKind = ImplNode,
    rnodeArity = 0,
    rnodeLoc = None,
    rnodeBodies =
      map
        (m => match m
          ImplMethod n ps body => RawClause n ps body)
        methods,
    rnodeKey = ifaceIdentity implOrigin iface,
    rnodeWord = implRouteKeyWord implOrigin iface tys None,
  }
  rawNodesGo (k + 1) rest (node :: acc)
rawNodesGo k ((DTypeSig _ _ _ _) :: rest) acc = rawNodesGo k rest acc
rawNodesGo k ((DExtern _) :: rest) acc = rawNodesGo k rest acc
rawNodesGo k ((DData { dataName = _ }) :: rest) acc = rawNodesGo k rest acc
rawNodesGo k ((DUse _ _ _) :: rest) acc = rawNodesGo k rest acc
rawNodesGo k ((DEffect _ _ _ _ _ _) :: rest) acc = rawNodesGo k rest acc
rawNodesGo k ((DProp _ _ _ _ _) :: rest) acc = rawNodesGo k rest acc
rawNodesGo k ((DTest _ _ _ _) :: rest) acc = rawNodesGo k rest acc
rawNodesGo k ((DInterface { name = _ }) :: rest) acc = rawNodesGo k rest acc
rawNodesGo k ((DTypeAlias { tyAliasName = _ }) :: rest) acc =
  rawNodesGo k rest acc
rawNodesGo k ((DNewtype { newtypeName = _ }) :: rest) acc =
  rawNodesGo k rest acc

-- A clause continuing the run of its function's clauses joins that node.
addClause : String -> List Pat -> Expr -> Loc -> List RawNode -> List RawNode
addClause n ps body _ (prev :: older)
  | prev.rnodeName == n && prev.rnodeKind /= ImplNode =
    -- Bound: one step per clause of one function.
    -- lint-disable-next-line rule-accumulator-append
    { prev | rnodeBodies = prev.rnodeBodies ++ [RawClause "" ps body] } :: older
addClause n ps body site acc =
  bindingNode n [RawClause "" ps body] (Some site) :: acc

bindingNode : String -> List RawClause -> Option Loc -> RawNode
bindingNode n bodies loc = RawNode {
  rnodeName = n,
  rnodeLabel = n,
  rnodeKind = FunctionNode,
  rnodeArity = match bodies
    c :: _ => length c.rcParams
    [] => 0,
  rnodeLoc = loc,
  rnodeBodies = bodies,
  rnodeKey = "",
  rnodeWord = "",
}

-- A local interface's default clauses, by interface key: a method's run as part of every
-- local impl of that interface that does not define the method.
localDefaults : List Decl -> OrdMap (List RawClause) -> OrdMap (List RawClause)
localDefaults [] acc = acc
localDefaults ((DAttrib _ d) :: rest) acc = localDefaults (d :: rest) acc
localDefaults ((DInterface { name, methods, ifaceOrigin }) :: rest) acc =
  let defaults =
    flatMap
      (m => match m
        IfaceMethod n _ (Some (MethodDefault clauses)) _ =>
          map
            (c => match c
              FunClause ps body => RawClause n ps body)
            clauses
        IfaceMethod _ _ None _ => [])
      methods
  localDefaults rest (omInsert (ifaceIdentity ifaceOrigin name) defaults acc)
localDefaults (_ :: rest) acc = localDefaults rest acc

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

-- The initialisation graph of a module's declarations: every node, with its mentions.
initGraphOf : InitInputs -> InitGraph
initGraphOf = graphBy (w defaults _ raw => walkNodes w defaults 0 raw [])

-- `initGraphOf` with the nodes no initialised value reaches left out, their bodies never
-- walked.  The rules and the order are the whole graph's: both depend only on the nodes
-- the values reach (`orderOf`, `valueReach`).
export
initValueGraphOf : InitInputs -> InitGraph
initValueGraphOf = graphBy walkReached

-- Whether [decls] bind a top-level name with no parameter, `main` aside: a module that
-- binds none has no value to order or to check.
export
bindsValue : List Decl -> Bool
bindsValue = any bindsValueHere

bindsValueHere : Decl -> Bool
bindsValueHere (DAttrib _ d) = bindsValueHere d
bindsValueHere (DFunDef _ n [] _ _ _) = n /= "main"
bindsValueHere (DLetGroup _ binds) =
  any
    (b => match b
      LetBind n clauses _ _ => n /= "main" && any isNullaryClause clauses)
    binds
bindsValueHere _ = False

isNullaryClause : FunClause -> Bool
isNullaryClause (FunClause ps _) = isEmptyL ps

graphBy : (InitWalk -> OrdMap (List RawClause) -> OrdMap Unit -> List RawNode -> List InitNode) ->
  InitInputs ->
  InitGraph
graphBy walkOver inputs =
  let raw = map (classify inputs) (rawNodes inputs.iiDecls)
  let impls = filter ((_, n) => n.rnodeKind == ImplNode) (indexed raw)
  let sets =
    fold
      (acc (_, n) =>
        addSteps
          everyImpl
          [n.rnodeName]
          (addSteps (implSetOf n.rnodeKey) [n.rnodeName] acc))
      omEmpty
      (reverseL impls)
  let w = InitWalk {
    iwInputs = inputs,
    iwTop =
      fold
        (acc n =>
          if n.rnodeKind == ImplNode then
            acc
          else
            omInsert n.rnodeName n.rnodeArity acc)
        omEmpty
        raw,
    iwImplSets = sets,
    iwSetOfKey =
      fold
        (acc (_, n) => omInsert n.rnodeKey (implSetOf n.rnodeKey) acc)
        omEmpty
        impls,
    iwLocalMethods = localMethodNames inputs.iiDecls omEmpty,
    iwForImporters = False,
  }
  let defaults = localDefaults inputs.iiDecls omEmpty
  let notInitialised =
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
      raw
  InitGraph {
    igraphNodes = walkOver w defaults notInitialised raw,
    igraphNotInitialised = notInitialised,
    igraphImplWords =
      fold
        (acc (k, n) =>
          let row = LocalImpl {
            limplName = n.rnodeName,
            limplPlace = k,
            limplSet = implSetOf n.rnodeKey,
          }
          addSteps n.rnodeWord [row] acc)
        omEmpty
        impls,
    igraphImplSets = sets,
  }

-- The names of the sets of local impls: every one, and those of the interface [key], the
-- unknown interface included.  No node is spelled with a space.
everyImpl : String
everyImpl = "every impl"

implSetOf : String -> String
implSetOf key = "impls of \{key}"

-- [g] with every mention of a set of impls read as one mention of each.
atNodes : InitGraph -> InitGraph
atNodes g =
  if omSize g.igraphImplSets == 0 then
    g
  else
    { g |
      igraphNodes =
        map
          (n => { n |
            inodeMentions =
              flatMap (nodeMentions g.igraphImplSets) n.inodeMentions,
            inodeRuns =
              omMapValues (flatMap (nodeMentions g.igraphImplSets)) n.inodeRuns,
          })
          g.igraphNodes,
      igraphImplSets = omEmpty,
    }

nodeMentions : OrdMap (List String) -> InitMention -> List InitMention
nodeMentions sets m = match omLookup m.mentionTarget sets
  None => [m]
  Some impls => map (i => { m | mentionTarget = i }) impls

-- What the stored rows of the modules a module reaches, its own among them, say to it:
-- the table, which of its rows to read, and whether the interface of a dictionary word
-- declares a method (`readsThrough`), by the module's `iiMethodIfaces`.
public export data StoredFacts = StoredFacts {
  sfTable : StoredTable,
  sfAdmits : StoredRow -> Bool,
  sfDeclares : String -> String -> Option Bool,
}

export
storedFactsAt : String ->
  OrdMap (List String) ->
  DeclEnvs ->
  StoredTable ->
  StoredFacts
storedFactsAt mid declarers envs table =
  let ords = envs.deOrdIndex
  StoredFacts {
    sfTable = table,
    sfAdmits =
      row =>
        option
          (row.srModule == mid)
          (reachesOrd mid envs)
          (omLookup row.srModule ords),
    sfDeclares = word method => declaresAt declarers word method,
  }

-- A dictionary word opens with its interface's key, up to its first `|`.
declaresAt : OrdMap (List String) -> String -> String -> Option Bool
declaresAt declarers word method =
  let iface = option word fst (splitOnce "|" word)
  match omLookup method declarers
    None => None
    Some keys if any (== iface) keys => Some True
    Some keys if any (== "") keys => None
    Some _ => Some False

-- [g] with each solved dispatch site's edges narrowed to the local impls its dictionaries
-- are built from: the impls the words of its routes name, which are the selected
-- instance, the instances its `requires` and the method's own constraints select, and
-- the supers each dictionary carries, at every depth.  The result mentions nodes alone
-- (`atNodes`).  A site whose routes [solved]
-- does not answer, or that hold a dictionary parameter, a projection or no route,
-- keeps every edge.  The dispatch closure holds every interface a solved route can
-- name, so narrowing only removes edges.  A mention that stores a dictionary's method, or
-- a binding handed one, becomes a mention of each definition without parameters that this
-- evaluates, by the rows of [facts].
export
narrowSolvedSites : (EvId -> Option (List Route)) ->
  StoredFacts ->
  InitGraph ->
  InitGraph
narrowSolvedSites solved facts g =
  if omSize g.igraphImplWords == 0 then
    g
  else
    atNodes { g |
      igraphNodes =
        map
          (n => { n |
            inodeMentions = narrowMentions solved facts g n.inodeMentions,
            inodeRuns = omMapValues (narrowMentions solved facts g) n.inodeRuns,
          })
          g.igraphNodes,
    }

-- The part of [g] that narrowing can change a verdict or the order through: the nodes an
-- initialised value may reach over any mention, or `None` when none of them has an edge
-- a dispatch site makes or stores a dictionary, so that `narrowSolvedSites` keeps every
-- edge they have.
-- Narrowing only removes edges, so a node no value may reach before it is reached by none
-- after, and the verdicts and the order depend only on the nodes the values reach
-- (`orderOf`, `valueReach`).
export
narrowablePart : InitGraph -> Option InitGraph
narrowablePart g =
  let values = initialisedValues g
  if omSize g.igraphImplWords == 0 || isEmptyL values then
    None
  else
    let reached = reachedFrom (adjacency g) values g.igraphNodes
    let narrows m = isSome m.mentionSite || isSome (storedUseOf m)
    if any (n => any narrows n.inodeMentions) reached then
      Some ({ g | igraphNodes = reached })
    else
      None

-- A site's mentions are adjacent: one reference adds them all.
narrowMentions : (EvId -> Option (List Route)) ->
  StoredFacts ->
  InitGraph ->
  List InitMention ->
  List InitMention
narrowMentions solved facts g ms0 = go ms0 []
  where
    go [] acc = reverseL acc
    go (m :: rest) acc = match m.mentionSite
      None => go rest (fold (a x => x :: a) acc (unsolvedUses facts m))
      Some ev =>
        let (run, after) = span (madeAt ev) (m :: rest)
        go after (fold (a x => x :: a) acc (narrowRun solved facts g ev run))

-- Whether [m] is an edge of site [ev].  `EvId` has no `Eq`; `tc_stamp.sameEvId` is the
-- other comparison of two of them, and `tc_stamp` is above this module.
madeAt : EvId -> InitMention -> Bool
madeAt (EvId mod n) m = match m.mentionSite
  Some (EvId mod2 n2) => n == n2 && mod == mod2
  None => False

narrowRun : (EvId -> Option (List Route)) ->
  StoredFacts ->
  InitGraph ->
  EvId ->
  List InitMention ->
  List InitMention
narrowRun solved facts g ev run =
  let routed = do
    routes <- solved ev
    words <- solvedRouteWords routes
    Some (routes, words)
  match routed
    None => flatMap (unsolvedUses facts) run
    Some (routes, ws) =>
      let impls = implsOfWords g.igraphImplWords ws
      let edges = flatMap (narrowMention g.igraphImplSets impls) run
      match filterMap storedUseOf edges
        [] => flatMap (unsolvedUses facts) edges
        use :: _ =>
          let reads = usesByNode facts g use routes
          flatMap (solvedUses reads) edges

-- What a store mention of a dictionary uses, `None` for any other mention.
storedUseOf : InitMention -> Option StoredUse
storedUseOf m = match (m.mentionPosition, m.mentionUse)
  (AtStore, UseMethod def) => Some (StoredMethod def)
  (AtStore, UseCallee (Some owner)) => Some (StoredOf owner "")
  _ => None

-- The uses a solved site makes of each local impl's node by storing [use] over [routes].
usesByNode : StoredFacts ->
  InitGraph ->
  StoredUse ->
  List Route ->
  OrdMap (List (InitPosition, InitUse))
usesByNode facts g use routes =
  let reads =
    readsThrough facts.sfTable facts.sfAdmits facts.sfDeclares use routes
  let nodes w =
    map (i => i.limplName) (optionOr [] (omLookup w g.igraphImplWords))
  let stored =
    fold
      (acc (w, def) =>
        fold
          (acc2 n => addSteps n [(AtStore, UseMethod def)] acc2)
          acc
          (nodes w))
      omEmpty
      reads.drAt
  fold
    (acc w =>
      fold (acc2 n => addSteps n [(AtDeref, UseNothing)] acc2) acc (nodes w))
    stored
    reads.drOutright

-- [m] as one mention for each use of its target in [uses], when it stores a dictionary.
solvedUses : OrdMap (List (InitPosition, InitUse)) ->
  InitMention ->
  List InitMention
solvedUses uses m = match storedUseOf m
  None => [m]
  Some _ => usesOf m (optionOr [] (omLookup m.mentionTarget uses))

usesOf : InitMention -> List (InitPosition, InitUse) -> List InitMention
usesOf m [] = [{ m | mentionUse = UseNothing }]
usesOf m uses =
  map ((pos, use) => { m | mentionPosition = pos, mentionUse = use }) uses

-- [m] at a site whose dictionaries are not solved: whatever instance it is handed, it may
-- read each method the stored one leads to through any of them.  A binding with no known
-- owner may read its dictionaries anywhere.
unsolvedUses : StoredFacts -> InitMention -> List InitMention
unsolvedUses facts m = match (m.mentionPosition, m.mentionUse)
  (AtStore, UseMethod def) => reading [def] False
  (AtStore, UseCallee None) => reading [] True
  (AtStore, UseCallee (Some owner)) => match storedRowOf owner "" facts.sfTable
    Some row => reading row.srMethods row.srOutright
    None => usesOf m []
  _ => [m]
  where
    reading methods direct =
      let (names, outright) =
        storedMethodReads facts.sfTable facts.sfAdmits methods
      let stored = map (n => (AtStore, UseMethod n)) names
      usesOf m (if direct || outright then
        (AtDeref, UseNothing) :: stored
      else
        stored)

-- The local impls the dictionary words [ws] name, each once, in source order.
implsOfWords : OrdMap (List LocalImpl) -> List String -> List LocalImpl
implsOfWords words ws =
  M.values
    (fold
      (acc i => M.insert i.limplPlace i acc)
      empty
      (flatMap (w => optionOr [] (omLookup w words)) ws))

-- [m] as one mention of each of [impls] it names, itself or in its set.
narrowMention : OrdMap (List String) ->
  List LocalImpl ->
  InitMention ->
  List InitMention
narrowMention sets impls m
  | omHasKey m.mentionTarget sets =
    map
      (i => { m | mentionTarget = i.limplName })
      (filter
        (i => m.mentionTarget == everyImpl || m.mentionTarget == i.limplSet)
        impls)
  | otherwise =
    filter (_ => any (i => i.limplName == m.mentionTarget) impls) [m]

-- The dictionary words of [routes], `None` once any part is unsolved.  A word without a
-- type part names a head, not an instance, and a scalar tag is no dictionary.
solvedRouteWords : List Route -> Option (List String)
solvedRouteWords routes = if anyRoute unsolved routes then None else Some (routeWords routes)
  where
    unsolved (RKey _ word _ _) = not (isInstanceKey word)
    unsolved (RScalar _) = False
    unsolved (RNone | RDict _ | RDictFwd _ | RProj _ _) = True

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
  OrdMap (List RawClause) ->
  Int ->
  List RawNode ->
  List InitNode ->
  List InitNode
walkNodes w defaults k0 xs0 acc0 = go k0 xs0 acc0
  where
    go _ [] acc = reverseL acc
    go k (n :: rest) acc = go (k + 1) rest (walkNode w defaults (k, n) :: acc)

-- The walked nodes of [raw] an initialised value reaches, the values included, in source
-- order; [notInitialised] names the value nodes that are never initialised.
walkReached : InitWalk ->
  OrdMap (List RawClause) ->
  OrdMap Unit ->
  List RawNode ->
  List InitNode
walkReached w defaults notInitialised raw = go (map fst roots) omEmpty empty
  where
    named = map (kn => ((snd kn).rnodeName, kn)) (indexed raw)
    byName = fold addNamed omEmpty (reverseL named)
    addNamed acc (name, kn) =
      omInsert name (kn :: optionOr [] (omLookup name acc)) acc
    roots =
      filter
        ((name, (_, n)) =>
          n.rnodeKind == ValueNode && not (omHasKey name notInitialised))
        named
    go [] _ walked = M.values walked
    go (name :: rest) seen walked
      | omHasKey name seen = go rest seen walked
      | (Some impls) <- omLookup name w.iwImplSets =
        go (impls ++ rest) (omInsert name () seen) walked
      | otherwise =
        let nodes =
          map (walkNode w defaults) (optionOr [] (omLookup name byName))
        go
          (fold pushTargets rest nodes)
          (omInsert name () seen)
          (fold (acc n => M.insert n.inodeOrder n acc) walked nodes)
    pushTargets work n =
      fold (acc m => m.mentionTarget :: acc) work n.inodeMentions

-- The node at place [k] of its module with its body's mentions.
walkNode : InitWalk -> OrdMap (List RawClause) -> (Int, RawNode) -> InitNode
walkNode w defaults (k, n) =
  let clauses =
    if n.rnodeKind == ImplNode then
      let defined = omFromNames (map (c => c.rcName) n.rnodeBodies) omEmpty
      let inherited =
        filter
          (d => not (omHasKey d.rcName defined))
          (optionOr [] (omLookup n.rnodeKey defaults))
      n.rnodeBodies ++ inherited
    else
      n.rnodeBodies
  InitNode {
    inodeName = n.rnodeName,
    inodeLabel = n.rnodeLabel,
    inodeKind = n.rnodeKind,
    inodeOrder = k,
    inodeLoc = n.rnodeLoc,
    inodeMentions = reverseL (walkClauses w clauses),
    inodeRuns = if n.rnodeKind == ValueNode then omEmpty else runsOf w clauses,
  }

walkClauses : InitWalk -> List RawClause -> List InitMention
walkClauses w clauses =
  fold
    (acc c => walk w CtxReturn (bindPats c.rcParams omEmpty) c.rcBody acc)
    []
    clauses

-- `inodeRuns` of a function or an impl with the clauses [clauses].
runsOf : InitWalk -> List RawClause -> OrdMap (List InitMention)
runsOf w clauses =
  fold
    (acc c => match evaluatedMentions w c.rcBody
      [] => acc
      ms => omInsert c.rcName ms acc)
    omEmpty
    (filter (c => isEmptyL c.rcParams) clauses)

-- What evaluating a definition with the body [body] reads.  The definition is evaluated
-- where it is stored, so a body that is a bare name stores what it names.
evaluatedMentions : InitWalk -> Expr -> List InitMention
evaluatedMentions w body = filter evaluated (walk w CtxGuard omEmpty body [])
  where
    evaluated m = match m.mentionPosition
      AtDeref => True
      AtStore => True
      AtGuard => False
      AtDelay => False

-- ── what a module's importers read by storing its definitions ───────────────

-- A definition without parameters of the module, by owner and method, before its sites
-- are solved; and each impl's word with its interface's key and the methods it defines.
export data StoredDefs = StoredDefs {
  sdsDefs : List (String, String, List InitMention),
  sdsImpls : List (String, String, OrdMap Unit),
}

-- Whether [decls] hold a definition a use evaluates with no argument (I6), or an impl,
-- which inherits its interface's default bodies.
storesDefinition : OrdMap Unit -> List Decl -> Bool
storesDefinition constrained = any storesHere
  where
    storesHere (DAttrib _ d) = storesHere d
    storesHere (DFunDef _ n [] _ _ _) = omHasKey n constrained
    storesHere (DLetGroup _ binds) =
      any
        (b => match b
          LetBind n clauses _ _ =>
            omHasKey n constrained && any isNullaryClause clauses)
        binds
    storesHere (DImpl { implOrigin = _ }) = True
    storesHere (DInterface { methods, ifaceOrigin = _ }) =
      any
        (m => match m
          IfaceMethod _ _ (Some (MethodDefault clauses)) _ =>
            any isNullaryClause clauses
          IfaceMethod _ _ None _ => False)
        methods
    storesHere _ = False

-- The definitions of a module that its importers' initialisation can evaluate by storing
-- them.
export
storedDefsOf : InitInputs -> StoredDefs
storedDefsOf inputs =
  let raw = rawNodes inputs.iiDecls
  let w = InitWalk {
    iwInputs = inputs,
    iwTop = fold addTop omEmpty raw,
    iwImplSets = omEmpty,
    iwSetOfKey = omEmpty,
    iwLocalMethods = localMethodNames inputs.iiDecls omEmpty,
    iwForImporters = True,
  }
  let defs owner clauses =
    flatMap
      (c =>
        if isEmptyL c.rcParams then
          [(owner, c.rcName, evaluatedMentions w c.rcBody)]
        else
          [])
      clauses
  let impls = filter (n => n.rnodeKind == ImplNode) raw
  let bindings =
    filter
      (n =>
        n.rnodeKind /= ImplNode && omHasKey n.rnodeName inputs.iiConstrained)
      raw
  let written =
    flatMap
        (n => defs (valueOwner inputs.iiModule n.rnodeName) n.rnodeBodies)
        bindings
      ++ flatMap (n => defs n.rnodeWord n.rnodeBodies) impls
      ++ flatMap
        ((key, clauses) => defs (defaultOwner key) clauses)
        (M.entries (localDefaults inputs.iiDecls omEmpty))
  StoredDefs {
    sdsDefs = filter ((_, _, ms) => isNonEmptyL ms) written,
    sdsImpls =
      map
        (n => (
          n.rnodeWord,
          n.rnodeKey,
          omFromNames (map (c => c.rcName) n.rnodeBodies) omEmpty,
        ))
        impls,
  }
  where
    addTop acc n =
      if n.rnodeKind == ImplNode then
        acc
      else
        omInsert n.rnodeName n.rnodeArity acc

-- [facts]' table with the rows of module [mid], whose definitions are [defs] and whose
-- sites [solved] answers for.  An impl's row for a method it inherits is its interface's
-- default's at the impl's own dictionary.
export
storeRowsOf : String ->
  (EvId -> Option (List Route)) ->
  StoredFacts ->
  StoredDefs ->
  StoredTable
storeRowsOf mid solved facts defs =
  let written =
    map
      ((owner, method, ms) => StoredDef {
        sdOwner = owner,
        sdMethod = method,
        sdReads = map (storedReadOf solved) ms,
      })
      defs.sdsDefs
  let defaults =
    fold
      (acc d => addSteps d.sdOwner [d.sdMethod] acc)
      omEmpty
      (filter (d => d.sdMethod /= "") written)
  let inherited =
    flatMap
      ((word, key, defined) =>
        let owner = defaultOwner key
        let methods =
          omFromNames
            (optionOr [] (omLookup owner defaults)
              ++ map (r => r.srMethod) (defaultRowsOf key facts.sfTable))
            omEmpty
        filterMap
          (m =>
            if omHasKey m defined then
              None
            else
              Some StoredDef {
                sdOwner = word,
                sdMethod = m,
                sdReads = [
                  StoredRead {
                    sdUse = StoredOf owner m,
                    sdStored = True,
                    sdRoutes = [RNone],
                  },
                ],
              })
          (M.keys methods))
      defs.sdsImpls
  match written ++ inherited
    [] => facts.sfTable
    all => storeModule mid facts.sfAdmits facts.sfDeclares all facts.sfTable

storedReadOf : (EvId -> Option (List Route)) -> InitMention -> StoredRead
storedReadOf solved m =
  let (use, stored) = match (m.mentionPosition, m.mentionUse)
    (AtStore, UseMethod def) => (StoredMethod def, True)
    (AtStore, UseCallee (Some owner)) => (StoredOf owner "", True)
    _ => (StoredMethod "", False)
  StoredRead {
    sdUse = use,
    sdStored = stored,
    sdRoutes =
      optionOr
        [RNone]
        (do
          ev <- m.mentionSite
          solved ev),
  }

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
walk w ctx bound (EBinOp op l r (OpPlace _ ev)) acc =
  if op == "::" then
    walk w (componentCtx ctx) bound r (walk w (componentCtx ctx) bound l acc)
  else
    operatorRef
      w
      ctx
      (siteOf ev)
      (w.iwInputs.iiBinopMethod op)
      (walk w (evalCtx ctx) bound r (walk w (evalCtx ctx) bound l acc))
walk w ctx bound (EUnOp op x (OpPlace _ ev)) acc =
  operatorRef
    w
    ctx
    (siteOf ev)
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
walk w ctx bound (ERecordCreate _ _ fs) acc =
  walkFields w (componentCtx ctx) bound fs acc
walk w ctx bound (ERecordUpdate e0 fs _) acc =
  walkFields w (componentCtx ctx) bound fs (walk w (evalCtx ctx) bound e0 acc)
walk w ctx bound (EVariantUpdate _ _ e0 fs) acc =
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
walk w ctx bound (EMethodRef n) acc = methodRef w ctx bound n None acc
walk w ctx bound (EDictApp n) acc = dictRef w ctx bound n None acc
walk w ctx bound (EVarAt n _) acc = nameRef w ctx bound n acc
walk w ctx bound (ERef n _) acc = nameRef w ctx bound n acc
walk w ctx bound (EMethodAt m _ ev) acc =
  methodRef w ctx bound m (siteOf ev) acc
walk w ctx bound (EDictAt n _ ev) acc = dictRef w ctx bound n (siteOf ev) acc
walk w ctx bound (ELoc _ e0) acc = walk w ctx bound e0 acc
walk w ctx bound (EDoOrigin _ e0) acc = walk w ctx bound e0 acc
walk w ctx _ (ENumLit _ ev _) acc =
  operatorRef w ctx (siteOf ev) (Some "fromInt") acc
walk w ctx _ (EWideLit _ _ ev _) acc =
  operatorRef w ctx (siteOf ev) (Some "fromInt") acc

-- The dispatch site an occurrence's id names: none for an unminted id.
siteOf : EvId -> Option EvId
siteOf ev = if isUnminted ev then None else Some ev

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

walkSection : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  Section ->
  List InitMention ->
  List InitMention
walkSection w ctx bound (SecBare op _) acc = sectionOp w ctx bound op acc
walkSection w ctx bound (SecRight op e _) acc =
  sectionOp w ctx bound op (walk w (evalCtx ctx) bound e acc)
walkSection w ctx bound (SecLeft e op _) acc =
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
      None
      (w.iwInputs.iiBinopMethod op)
      (operatorRef w ctx None (w.iwInputs.iiUnopMethod op) acc))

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
appShape w ctx bound (ERef n _) nargs = nameShape w ctx bound n nargs
appShape w ctx bound (EVarAt n _) nargs = nameShape w ctx bound n nargs
appShape w ctx bound (EDictAt n _ _) nargs = nameShape w ctx bound n nargs
appShape w ctx bound (EMethodAt m _ _) _ =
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
-- Not `name_scope.spellingNs`: importing it adds `frontend.name_scope` to this module's closure golden.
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
  mentionSite = None,
  mentionUse = UseTarget,
}

-- A plain name: a local binder reaches nothing, a top-level binding is a node, and any
-- other value may be a method.
nameRef : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  String ->
  List InitMention ->
  List InitMention
nameRef w ctx bound n acc
  | omHasKey n bound = acc
  | omHasKey n w.iwTop = topRef w ctx n None acc
  | otherwise =
    let pos = namePos ctx
    let viaMethod = match methodKeys w n
      Some keys =>
        dispatchTo
          w
          { prototype ByDispatch pos None |
            mentionUse = UseMethod (methodOf w n),
          }
          keys
          acc
      None => acc
    viaMethod

-- The top-level binding [n] of the module.  For the module's importers it is a use of the
-- dictionaries it is handed, and none when it takes none.
topRef : InitWalk ->
  WalkCtx ->
  String ->
  Option EvId ->
  List InitMention ->
  List InitMention
topRef w ctx n site acc
  | not w.iwForImporters = mention n ByName (namePos ctx) :: acc
  | omHasKey n w.iwInputs.iiConstrained =
    let owner = valueOwner w.iwInputs.iiModule n
    { prototype ByDispatch (namePos ctx) site |
        mentionUse = UseCallee (Some owner),
      }
      :: acc
  | otherwise = acc

-- A constrained call (`EDictAt`, or the id-less `EDictApp` with no [site]): a local
-- callee is a node; another reaches the local impls of its constraints' dispatch
-- closures, and every local impl when its constraints are unknown.
dictRef : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  String ->
  Option EvId ->
  List InitMention ->
  List InitMention
dictRef w ctx bound n site acc
  | omHasKey n bound = acc
  | omHasKey n w.iwTop = topRef w ctx n site acc
  | otherwise =
    let pos = namePos ctx
    let proto = match pos
      AtStore => { prototype ByDispatch pos site |
        mentionUse = UseCallee (w.iwInputs.iiCalleeOwner n),
      }
      _ => prototype ByDispatch pos site
    let viaDict = match omLookup n w.iwInputs.iiCalleeIfaces
      Some keys => dispatchTo w proto keys acc
      None => toEvery w proto acc
    viaDict

-- A method occurrence (`EMethodAt`, or the id-less `EMethodRef` with no [site]): a
-- top-level binding may share the method's spelling; the method reaches every local
-- impl when its spelling is unknown.
methodRef : InitWalk ->
  WalkCtx ->
  OrdMap Unit ->
  String ->
  Option EvId ->
  List InitMention ->
  List InitMention
methodRef w ctx bound m site acc =
  let pos = namePos ctx
  let asName =
    if omHasKey m w.iwTop && not (omHasKey m bound) then
      topRef w ctx m None acc
    else
      acc
  let proto =
    { prototype ByDispatch pos site | mentionUse = UseMethod (methodOf w m) }
  match methodKeys w m
    Some keys => dispatchTo w proto keys asName
    None => toEvery w proto asName

-- A method the desugarer introduced for sugar that survived to this tree.
sugarMethodRef : InitWalk ->
  WalkCtx ->
  String ->
  List InitMention ->
  List InitMention
sugarMethodRef w ctx m acc =
  let proto = prototype ByDispatch (namePos (evalCtx ctx)) None
  match methodKeys w m
    Some keys => dispatchTo w proto keys acc
    None => toEvery w proto acc

-- An operator or literal runs its method where it is evaluated.  A method no interface
-- declares has no impl to reach.  A section's operator carries no [site].
operatorRef : InitWalk ->
  WalkCtx ->
  Option EvId ->
  Option String ->
  List InitMention ->
  List InitMention
operatorRef _ _ _ None acc = acc
operatorRef w ctx site (Some m) acc = match methodKeys w m
  Some keys =>
    dispatchTo w (prototype ByOperator (namePos (evalCtx ctx)) site) keys acc
  None => acc

-- The method the spelling [n] names, as its interface declares it.
methodOf : InitWalk -> String -> String
methodOf w n = lastSegment (w.iwInputs.iiMethodOrigin n)

methodKeys : InitWalk -> String -> Option (List String)
methodKeys w n =
  let table = w.iwInputs.iiMethodIfaces
  let bare = bareSpelling (w.iwInputs.iiMethodOrigin n)
  match omLookup bare table
    Some keys => Some keys
    None => match last (split "." bare)
      Some seg if seg /= bare => omLookup seg table
      _ => None

-- An edge of [kind] at [pos] made by [site], its target not yet known: what `toSet`
-- copies once per set of impls reached.
prototype : InitEdgeKind -> InitPosition -> Option EvId -> InitMention
prototype kind pos site = InitMention {
  mentionTarget = "",
  mentionKind = kind,
  mentionPosition = pos,
  mentionSite = site,
  mentionUse = UseNothing,
}

-- The local impls a site dispatching on [keys] reaches: for each key, the impls of every
-- interface of its dispatch closure, and the impls whose interface is unknown.  Each
-- edge is a copy of [proto].
dispatchTo : InitWalk ->
  InitMention ->
  List String ->
  List InitMention ->
  List InitMention
dispatchTo w proto keys acc =
  if w.iwForImporters then
    proto :: acc
  else if omSize w.iwImplSets == 0 then
    acc
  else
    fold (acc2 key => dispatchKey w proto key acc2) acc keys

-- An interface key `ifaceIdentity` could not give (`""`) is an unknown interface.
knownIface : String -> Option String
knownIface "" = None
knownIface key = Some key

dispatchKey : InitWalk ->
  InitMention ->
  String ->
  List InitMention ->
  List InitMention
dispatchKey w proto key acc = match knownIface key
  None => toEvery w proto acc
  Some own =>
    let closure = optionOr [own] (omLookup own w.iwInputs.iiDispatchClosure)
    fold
      (acc2 k => match knownIface k
        None => toEvery w proto acc2
        Some other =>
          toSet
            w
            (if other == own then
              proto
            else
              { proto | mentionKind = ByClosure })
            other
            acc2)
      (toSet w proto "" acc)
      closure

toEvery : InitWalk -> InitMention -> List InitMention -> List InitMention
toEvery w proto acc
  | w.iwForImporters = proto :: acc
  | omSize w.iwImplSets == 0 = acc
  | otherwise = { proto | mentionTarget = everyImpl } :: acc

-- [proto] to the local impls of the interface [key], when it has one.
toSet : InitWalk ->
  InitMention ->
  String ->
  List InitMention ->
  List InitMention
toSet w proto key acc = match omLookup key w.iwSetOfKey
  Some set => { proto | mentionTarget = set } :: acc
  None => acc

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
-- ready component with the lowest `turnOf` first, and its members in source order.
export
initOrder : InitGraph -> List String
initOrder g0 =
  let g = atNodes g0
  orderOf None (initialisedValues g) g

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
    M.foldRightWithKey
      (s ds acc =>
        M.foldRightWithKey
          (d _ acc2 => M.insert d (s :: optionOr [] (M.get d acc2)) acc2)
          acc
          ds)
      empty
      deps
  let ready =
    M.foldRightWithKey
      (s ms acc =>
        if optionOr 0 (M.get s indegree) == 0 then
          M.insert (turnOf g ms) s acc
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
  let seen = reachSet adj (map (n => n.inodeName) roots)
  filter (n => omHasKey n.inodeName seen) nodes

reachSet : OrdMap (List String) -> List String -> OrdMap Unit
reachSet adj roots = omFromNames (closureFrom adj roots omEmpty []) omEmpty

-- The may-reach relation, every mention of every node and of every set of impls, and its strongly connected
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
    g.igraphImplSets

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
  componentMembers compOf rest (M.insert c (n :: optionOr [] (M.get c acc)) acc)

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
        Some d => if d == c then s else M.insert d () s
        None => s)
      (optionOr empty (M.get c acc))
      n.inodeMentions
  componentDeps compOf rest (M.insert c mine acc)

-- When a ready component runs among the others: at the position of its first initialised
-- value, and before every such component when it holds none.  Emitting a function runs
-- nothing, so where it is written never delays a value that reaches it.
turnOf : InitGraph -> List InitNode -> Int
turnOf g ms = match find (isInitialised g) ms
  Some v => v.inodeOrder
  None => match ms
    n :: _ => -1 - n.inodeOrder
    [] => -1

isInitialised : InitGraph -> InitNode -> Bool
isInitialised g n =
  n.inodeKind == ValueNode && not (omHasKey n.inodeName g.igraphNotInitialised)

kahn : InitGraph ->
  M.Map Int (List InitNode) ->
  M.Map Int (List Int) ->
  M.Map Int Int ->
  M.Map Int Int ->
  List String ->
  List String
kahn g members dependents indegree0 ready0 out0 = go indegree0 ready0 out0
  where
    go indegree ready out = match M.minView ready
      None => out
      Some (_, s, rest) =>
        let ms = optionOr [] (M.get s members)
        let out2 =
          fold
            (acc n => if isInitialised g n then n.inodeName :: acc else acc)
            out
            ms
        let (indegree2, ready2) =
          fold
            (st d => match st
              (deg, rdy) =>
                let left = optionOr 0 (M.get d deg) - 1
                let deg2 = M.insert d left deg
                if left == 0 then
                  (
                    deg2,
                    M.insert (turnOf g (optionOr [] (M.get d members))) d rdy,
                  )
                else
                  (deg2, rdy))
            (indegree, rest)
            (optionOr [] (M.get s dependents))
        go indegree2 ready2 out2
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" true))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceRowIface" false) (mem "ceRowMethods" false) (mem "ceRowOrd" false) (mem "ceRowSupers" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ClassEnv" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "MethodEnv" true) (mem "CeMethod" true))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "methodRowIface" false) (mem "originMethodName" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowTriple" false) (mem "ieRowsRequiring" false) (mem "ieScopedFor" false) (mem "reachesOrd" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ModuleBindings" true) (mem "ModuleSeed" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "anyRoute" false) (mem "routeWords" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "OpPlace" true) (mem "Arm" true) (mem "Constraint" true) (mem "Decl" true) (mem "DoStmt" true) (mem "EvId" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "Loc" false) (mem "MethodDefault" true) (mem "Pat" true) (mem "Require" true) (mem "Route" true) (mem "Section" true) (mem "Super" true) (mem "Ty" true) (mem "UsePath" true) (mem "ifaceIdentity" false) (mem "isUnminted" false) (mem "patBoundNames" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "last" false) (mem "span" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "nextChar" false) (mem "split" false) (mem "splitOnce" false) (mem "startCursor" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lastSegment" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "renderAtoms" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "isInstanceKey" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Scheme" true) (mem "VecObl" true) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "StoredDef" true) (mem "StoredRead" true) (mem "StoredRow" true) (mem "StoredTable" false) (mem "StoredUse" true) (mem "DictReads" true) (mem "defaultOwner" false) (mem "defaultRowsOf" false) (mem "readsThrough" false) (mem "storeModule" false) (mem "storedMethodReads" false) (mem "storedRowOf" false) (mem "valueOwner" false))))
(DData Public "InitInputs" () ((variant "InitInputs" (ConNamed (field "iiModule" (TyCon "String")) (field "iiDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "iiSchemes" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "iiMethodIfaces" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiMethodOrigin" (TyFun (TyCon "String") (TyCon "String"))) (field "iiDispatchClosure" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiCalleeIfaces" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiCalleeOwner" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "iiBinopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "iiUnopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "iiImportedValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iiConstrained" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iiExempt" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DData Public "InitPosition" () ((variant "AtDeref" (ConPos)) (variant "AtStore" (ConPos)) (variant "AtGuard" (ConPos)) (variant "AtDelay" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitPosition")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AtDeref") (PCon "AtDeref")) () (EVar "True")) (arm (PTuple (PCon "AtStore") (PCon "AtStore")) () (EVar "True")) (arm (PTuple (PCon "AtGuard") (PCon "AtGuard")) () (EVar "True")) (arm (PTuple (PCon "AtDelay") (PCon "AtDelay")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitPosition")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "AtDeref") () (ELit (LString "AtDeref"))) (arm (PCon "AtStore") () (ELit (LString "AtStore"))) (arm (PCon "AtGuard") () (ELit (LString "AtGuard"))) (arm (PCon "AtDelay") () (ELit (LString "AtDelay")))))))
(DData Public "InitEdgeKind" () ((variant "ByName" (ConPos)) (variant "ByDispatch" (ConPos)) (variant "ByOperator" (ConPos)) (variant "ByClosure" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitEdgeKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ByName") (PCon "ByName")) () (EVar "True")) (arm (PTuple (PCon "ByDispatch") (PCon "ByDispatch")) () (EVar "True")) (arm (PTuple (PCon "ByOperator") (PCon "ByOperator")) () (EVar "True")) (arm (PTuple (PCon "ByClosure") (PCon "ByClosure")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitEdgeKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ByName") () (ELit (LString "ByName"))) (arm (PCon "ByDispatch") () (ELit (LString "ByDispatch"))) (arm (PCon "ByOperator") () (ELit (LString "ByOperator"))) (arm (PCon "ByClosure") () (ELit (LString "ByClosure")))))))
(DData Public "InitMention" () ((variant "InitMention" (ConNamed (field "mentionTarget" (TyCon "String")) (field "mentionKind" (TyCon "InitEdgeKind")) (field "mentionPosition" (TyCon "InitPosition")) (field "mentionSite" (TyApp (TyCon "Option") (TyCon "EvId"))) (field "mentionUse" (TyCon "InitUse"))))) ())
(DData Public "InitUse" () ((variant "UseTarget" (ConPos)) (variant "UseMethod" (ConPos (TyCon "String"))) (variant "UseCallee" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "UseNothing" (ConPos))) ())
(DData Public "InitNodeKind" () ((variant "ValueNode" (ConPos)) (variant "FunctionNode" (ConPos)) (variant "ImplNode" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitNodeKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ValueNode") (PCon "ValueNode")) () (EVar "True")) (arm (PTuple (PCon "FunctionNode") (PCon "FunctionNode")) () (EVar "True")) (arm (PTuple (PCon "ImplNode") (PCon "ImplNode")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitNodeKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ValueNode") () (ELit (LString "ValueNode"))) (arm (PCon "FunctionNode") () (ELit (LString "FunctionNode"))) (arm (PCon "ImplNode") () (ELit (LString "ImplNode")))))))
(DData Public "InitNode" () ((variant "InitNode" (ConNamed (field "inodeName" (TyCon "String")) (field "inodeLabel" (TyCon "String")) (field "inodeKind" (TyCon "InitNodeKind")) (field "inodeOrder" (TyCon "Int")) (field "inodeLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "inodeMentions" (TyApp (TyCon "List") (TyCon "InitMention"))) (field "inodeRuns" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "InitMention"))))))) ())
(DData Public "InitGraph" () ((variant "InitGraph" (ConNamed (field "igraphNodes" (TyApp (TyCon "List") (TyCon "InitNode"))) (field "igraphNotInitialised" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "igraphImplWords" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LocalImpl")))) (field "igraphImplSets" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Private "LocalImpl" () ((variant "LocalImpl" (ConNamed (field "limplName" (TyCon "String")) (field "limplPlace" (TyCon "Int")) (field "limplSet" (TyCon "String"))))) ())
(DData Public "InitViolation" () ((variant "ImpureValue" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "CyclicValue" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig false "checkInitRules" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "checkInitRules" ((PVar "inputs") (PVar "g0")) (EBlock (DoLet false false (PVar "g") (EApp (EVar "atNodes") (EVar "g0"))) (DoLet false false (PVar "values") (EApp (EVar "initialisedValues") (EVar "g"))) (DoLet false false (PVar "reads") (EApp (EVar "initReadsOf") (EVar "g"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "rulesOver") (EVar "inputs")) (EVar "g")) (EVar "values")) (EVar "reads")) (EApp (EApp (EApp (EVar "valueReach") (EVar "g")) (EVar "reads")) (EVar "values"))))))
(DTypeSig true "localCycles" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "InitViolation"))))
(DFunDef false "localCycles" ((PVar "binds")) (EBlock (DoLet false false (PVar "inputs") (ERecordCreate "InitInputs" ((fa "iiModule" (ELit (LString ""))) (fa "iiDecls" (EListLit (EApp (EApp (EVar "DLetGroup") (EVar "False")) (EVar "binds")))) (fa "iiSchemes" (EVar "omEmpty")) (fa "iiMethodIfaces" (EVar "omEmpty")) (fa "iiMethodOrigin" (EVar "identity")) (fa "iiDispatchClosure" (EVar "omEmpty")) (fa "iiCalleeIfaces" (EVar "omEmpty")) (fa "iiCalleeOwner" (ELam (PWild) (EVar "None"))) (fa "iiBinopMethod" (ELam (PWild) (EVar "None"))) (fa "iiUnopMethod" (ELam (PWild) (EVar "None"))) (fa "iiImportedValues" (EVar "omEmpty")) (fa "iiConstrained" (EVar "omEmpty")) (fa "iiExempt" (EVar "omEmpty"))))) (DoExpr (EApp (EApp (EVar "checkInitRules") (EVar "inputs")) (EApp (EVar "initGraphOf") (EVar "inputs"))))))
(DTypeSig true "initRulesAndOrder" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyTuple (TyApp (TyCon "List") (TyCon "InitViolation")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "initRulesAndOrder" ((PVar "inputs") (PVar "g0")) (EBlock (DoLet false false (PVar "g") (EApp (EVar "atNodes") (EVar "g0"))) (DoLet false false (PVar "values") (EApp (EVar "initialisedValues") (EVar "g"))) (DoLet false false (PVar "reads") (EApp (EVar "initReadsOf") (EVar "g"))) (DoLet false false (PVar "reach") (EApp (EApp (EApp (EVar "valueReach") (EVar "g")) (EVar "reads")) (EVar "values"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "rulesOver") (EVar "inputs")) (EVar "g")) (EVar "values")) (EVar "reads")) (EVar "reach")) (EApp (EApp (EApp (EVar "orderOf") (EVar "reach")) (EVar "values")) (EVar "g"))))))
(DTypeSig false "initialisedValues" (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "InitNode"))))
(DFunDef false "initialisedValues" ((PVar "g")) (EApp (EApp (EVar "filter") (EApp (EVar "isInitialised") (EVar "g"))) (EFieldAccess (EVar "g") "igraphNodes")))
(DData Private "InitReads" () ((variant "InitReads" (ConNamed (field "irValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "irRuns" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "InitMention")))))))) ())
(DTypeSig false "initReadsOf" (TyFun (TyCon "InitGraph") (TyCon "InitReads")))
(DFunDef false "initReadsOf" ((PVar "g")) (ERecordCreate "InitReads" ((fa "irValues" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ValueNode")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes"))) (fa "irRuns" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "n") "inodeRuns")) (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "n") "inodeRuns")) (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes"))))))
(DTypeSig false "rulesOver" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyCon "InitReads") (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyApp (TyCon "List") (TyCon "InitViolation"))))))))
(DFunDef false "rulesOver" ((PVar "inputs") (PVar "g") (PVar "values") (PVar "reads") (PVar "reach")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ImplNode")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "n") "inodeLabel")) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoLet false false (PVar "readers") (EApp (EApp (EApp (EVar "option") (EVar "omEmpty")) (EApp (EVar "runReaders") (EVar "reads"))) (EVar "reach"))) (DoLet false false (PVar "evaluates") (EApp (EApp (EVar "readsAtInit") (EVar "reads")) (EVar "readers"))) (DoLet false false (PVar "violations") (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EBinOp "++" (EApp (EApp (EVar "purityViolation") (EVar "inputs")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "cycleViolation") (EVar "reach")) (EVar "evaluates")) (EVar "labels")) (EVar "n"))))) (EVar "values"))) (DoExpr (EMatch (EVar "reach") (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "joinCycles") (EVar "r")) (EVar "violations"))) (arm (PCon "None") () (EVar "violations"))))))
(DTypeSig false "joinCycles" (TyFun (TyCon "MayReach") (TyFun (TyApp (TyCon "List") (TyCon "InitViolation")) (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "joinCycles" ((PVar "reach") (PVar "violations")) (EBlock (DoLet false true (PVar "cycleOf") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "option") (EVar "name")) (EVar "intToString")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reach") "mrComp"))))) (DoLet false false (PVar "members") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "v")) (EMatch (EVar "v") (arm (PCon "CyclicValue" (PVar "name") PWild PWild PWild) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "cycleOf") (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))))) (EVar "acc"))))) (arm (PCon "ImpureValue" PWild PWild PWild) () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "violations")))) (DoLet false true (PVar "joined") (ELam ((PVar "v")) (EMatch (EVar "v") (arm (PCon "CyclicValue" (PVar "name") (PVar "path") PWild (PVar "loc")) () (EMatch (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "cycleOf") (EVar "name"))) (EVar "members"))) (arm (PCons (PVar "first") (PVar "rest")) ((GBool (EBinOp "==" (EVar "first") (EVar "name")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "CyclicValue") (EVar "name")) (EVar "path")) (EVar "rest")) (EVar "loc")))) (arm PWild () (EVar "None")))) (arm (PCon "ImpureValue" PWild PWild PWild) () (EApp (EVar "Some") (EVar "v")))))) (DoExpr (EApp (EApp (EVar "filterMap") (EVar "joined")) (EVar "violations")))))
(DTypeSig false "readsAtInit" (TyFun (TyCon "InitReads") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "InitMention") (TyCon "Bool")))))
(DFunDef false "readsAtInit" ((PVar "reads") (PVar "readers") (PVar "m")) (EMatch (EFieldAccess (EVar "m") "mentionPosition") (arm (PCon "AtDeref") () (EVar "True")) (arm (PCon "AtStore") () (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EFieldAccess (EVar "reads") "irValues")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "readers")))) (EApp (EVar "runOf") (EVar "m"))))) (arm (PCon "AtGuard") () (EVar "False")) (arm (PCon "AtDelay") () (EVar "False"))))
(DTypeSig false "runKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runKey" ((PVar "node") (PVar "def")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "node"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "def"))) (ELit (LString ""))))
(DTypeSig false "runOf" (TyFun (TyCon "InitMention") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "runOf" ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "mentionUse") (arm (PCon "UseTarget") () (EApp (EVar "Some") (EApp (EApp (EVar "runKey") (EFieldAccess (EVar "m") "mentionTarget")) (ELit (LString ""))))) (arm (PCon "UseMethod" (PVar "def")) () (EApp (EVar "Some") (EApp (EApp (EVar "runKey") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "def")))) (arm (PCon "UseCallee" PWild) () (EVar "None")) (arm (PCon "UseNothing") () (EVar "None"))))
(DTypeSig false "runReaders" (TyFun (TyCon "InitReads") (TyFun (TyCon "MayReach") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "runReaders" ((PVar "reads") (PVar "reach")) (EBlock (DoLet false true (PVar "inOwn") (ELam ((PVar "node")) (ELam ((PVar "m")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "mentionTarget")) (EFieldAccess (EVar "reach") "mrComp")) (EApp (EApp (EVar "omLookup") (EVar "node")) (EFieldAccess (EVar "reach") "mrComp")))))) (DoLet false false (PVar "runs") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "node") (PVar "defs"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "def") (PVar "ms"))) (ETuple (EApp (EApp (EVar "runKey") (EVar "node")) (EVar "def")) (EApp (EApp (EVar "filter") (EApp (EVar "inOwn") (EVar "node"))) (EVar "ms"))))) (EApp (EVar "M.entries") (EVar "defs"))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "reads") "irRuns")))) (DoLet false false (PVar "direct") (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "ms"))) (EApp (EApp (EVar "any") (EApp (EApp (EVar "readsAtInit") (EVar "reads")) (EVar "omEmpty"))) (EVar "ms")))) (EVar "runs"))) (DoLet false false (PVar "storedBy") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "key") (PVar "ms"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "m")) (EMatch (EApp (EVar "runOf") (EVar "m")) (arm (PCon "Some" (PVar "used")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "used")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "used")) (EVar "acc2"))))) (EVar "acc2"))) (arm (PCon "None") () (EVar "acc2"))))) (EVar "acc")) (EVar "ms")))) (EVar "omEmpty")) (EVar "runs"))) (DoExpr (EApp (EApp (EVar "reachSet") (EVar "storedBy")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "direct"))))))
(DTypeSig false "valueReach" (TyFun (TyCon "InitGraph") (TyFun (TyCon "InitReads") (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "Option") (TyCon "MayReach"))))))
(DFunDef false "valueReach" ((PVar "g") (PVar "reads") (PVar "values")) (EBlock (DoLet false true (PVar "mayRead") (ELam ((PVar "m")) (EBinOp "||" (EApp (EApp (EApp (EVar "readsAtInit") (EVar "reads")) (EVar "omEmpty")) (EVar "m")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "m") "mentionPosition") (EVar "AtStore")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EFieldAccess (EVar "reads") "irRuns")))))) (DoLet false false (PVar "evaluating") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EApp (EApp (EVar "any") (EVar "mayRead")) (EFieldAccess (EVar "n") "inodeMentions")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "values"))) (DoLet false false (PVar "entered") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "values")) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "m") "mentionTarget") (EFieldAccess (EVar "n") "inodeName")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "evaluating"))))) (EFieldAccess (EVar "n") "inodeMentions")))) (EFieldAccess (EVar "g") "igraphNodes")))) (DoExpr (EIf (EVar "entered") (EApp (EVar "Some") (EApp (EVar "mayReach") (EVar "g"))) (EVar "None")))))
(DTypeSig false "purityViolation" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitNode") (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "purityViolation" ((PVar "inputs") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "inputs") "iiSchemes")) (arm (PCon "Some" (PCon "Forall" PWild PWild PWild PWild (PVar "force") PWild)) () (EMatch (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "force"))) (arm (PList) () (EListLit)) (arm (PVar "labels") () (EListLit (EApp (EApp (EApp (EVar "ImpureValue") (EFieldAccess (EVar "n") "inodeName")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "labels")))) (ELit (LString ">")))) (EFieldAccess (EVar "n") "inodeLoc")))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "cycleViolation" (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyFun (TyFun (TyCon "InitMention") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "InitNode") (TyApp (TyCon "List") (TyCon "InitViolation")))))))
(DFunDef false "cycleViolation" ((PVar "reach") (PVar "evaluates") (PVar "labels") (PVar "n")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "$core.andThen") (EVar "reach")) (ELam ((PVar "r")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "r") "mrComp"))))) (DoLet false true (PVar "inGroup") (ELam ((PVar "t")) (EMatch (EVar "reach") (arm (PCon "Some" (PVar "r")) () (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "t")) (EFieldAccess (EVar "r") "mrComp")) (EVar "c"))) (arm (PCon "None") () (EBinOp "==" (EVar "t") (EFieldAccess (EVar "n") "inodeName")))))) (DoLet false false (PVar "starts") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EIf (EBinOp "&&" (EApp (EVar "inGroup") (EFieldAccess (EVar "m") "mentionTarget")) (EApp (EVar "evaluates") (EVar "m"))) (EBinOp "::" (EFieldAccess (EVar "m") "mentionTarget") (EVar "acc")) (EVar "acc")))) (EListLit)) (EFieldAccess (EVar "n") "inodeMentions"))) (DoExpr (EMatch (EVar "starts") (arm (PList) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "path") (EMatch (EVar "reach") (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EApp (EApp (EVar "pathBack") (EVar "r")) (EVar "c")) (EFieldAccess (EVar "n") "inodeName")) (EApp (EVar "reverseL") (EVar "starts")))) (arm (PCon "None") () (EListLit (EFieldAccess (EVar "n") "inodeName"))))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EVar "CyclicValue") (EFieldAccess (EVar "n") "inodeName")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "labels"))))) (EBinOp "::" (EFieldAccess (EVar "n") "inodeName") (EVar "path")))) (EListLit)) (EFieldAccess (EVar "n") "inodeLoc"))))))))))
(DTypeSig false "pathBack" (TyFun (TyCon "MayReach") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pathBack" ((PVar "reach") (PVar "c") (PVar "goal") (PVar "starts")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "goal")))) (EVar "starts")) (EListLit (EVar "goal")) (EApp (EApp (EApp (EApp (EApp (EVar "searchBack") (EVar "reach")) (EVar "c")) (EVar "goal")) (EVar "starts")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EVar "omInsert") (EVar "s")) (EVar "None")) (EVar "acc")))) (EVar "omEmpty")) (EVar "starts")))))
(DTypeSig false "searchBack" (TyFun (TyCon "MayReach") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "searchBack" ((PVar "reach") (PVar "c") (PVar "goal") (PVar "frontier0") (PVar "parents0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit (EVar "goal"))) (clause ((PVar "frontier") (PVar "parents")) (EBlock (DoLet false false (PTuple (PVar "next") (PVar "seen")) (EApp (EApp (EApp (EApp (EVar "expandFrontier") (ELam ((PVar "t")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "t")) (EFieldAccess (EVar "reach") "mrComp")) (EVar "c")))) (EFieldAccess (EVar "reach") "mrAdj")) (EVar "frontier")) (EVar "parents"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "goal")) (EVar "seen")) (EApp (EApp (EApp (EVar "unwindPath") (EVar "seen")) (EVar "goal")) (EListLit)) (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EVar "next"))) (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "frontier0")) (EVar "parents0"))))
(DTypeSig false "expandFrontier" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "expandFrontier" ((PVar "admit") (PVar "adj") (PVar "frontier") (PVar "parents")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "st") (PVar "x")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "st2") (PVar "t")) (EMatch (EVar "st2") (arm (PTuple (PVar "nx") (PVar "ps")) () (EIf (EBinOp "&&" (EApp (EVar "admit") (EVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "t")) (EVar "ps")))) (ETuple (EBinOp "::" (EVar "t") (EVar "nx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "t")) (EApp (EVar "Some") (EVar "x"))) (EVar "ps"))) (EVar "st2")))))) (EVar "st")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "adj")))))) (ETuple (EListLit) (EVar "parents"))) (EVar "frontier")))
(DTypeSig false "unwindPath" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unwindPath" ((PVar "parents") (PVar "x") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "parents")) (arm (PCon "Some" (PCon "Some" (PVar "p"))) () (EApp (EApp (EApp (EVar "unwindPath") (EVar "parents")) (EVar "p")) (EBinOp "::" (EVar "x") (EVar "acc")))) (arm PWild () (EBinOp "::" (EVar "x") (EVar "acc")))))
(DTypeSig true "initInputsAt" (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "InitInputs")))))))))))
(DFunDef false "initInputsAt" ((PVar "mid") (PVar "seed") (PVar "bindings") (PVar "marked") (PVar "mctx") (PVar "envs") (PVar "binop") (PVar "unop") (PVar "calleeOwner")) (EBlock (DoLet false false (PVar "constrained") (EApp (EVar "constrainedOf") (EVar "mctx"))) (DoLet false false (PVar "dispatching") (EApp (EVar "declaresImpl") (EVar "marked"))) (DoExpr (ERecordCreate "InitInputs" ((fa "iiModule" (EVar "mid")) (fa "iiDecls" (EVar "marked")) (fa "iiSchemes" (EFieldAccess (EVar "bindings") "mbStandaloneSchemes")) (fa "iiMethodIfaces" (EIf (EBinOp "||" (EVar "dispatching") (EApp (EApp (EVar "storesDefinition") (EVar "constrained")) (EVar "marked"))) (EApp (EApp (EVar "methodIfacesOf") (EVar "envs")) (EVar "mid")) (EVar "omEmpty"))) (fa "iiMethodOrigin" (EApp (EVar "originMethodName") (EVar "mctx"))) (fa "iiDispatchClosure" (EIf (EVar "dispatching") (EApp (EApp (EVar "dispatchClosureOf") (EVar "envs")) (EVar "mid")) (EVar "omEmpty"))) (fa "iiCalleeIfaces" (EIf (EVar "dispatching") (EApp (EVar "calleeIfacesOf") (EVar "mctx")) (EVar "omEmpty"))) (fa "iiCalleeOwner" (EVar "calleeOwner")) (fa "iiBinopMethod" (EVar "binop")) (fa "iiUnopMethod" (EVar "unop")) (fa "iiImportedValues" (EFieldAccess (EVar "seed") "msImportedNames")) (fa "iiConstrained" (EVar "constrained")) (fa "iiExempt" (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "main"))) (ELit LUnit)) (EVar "omEmpty"))))))))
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
(DTypeSig false "methodIfacesOf" (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "methodIfacesOf" ((PVar "envs") (PVar "mid")) (EApp (EApp (EVar "omMapValues") (ELam ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EVar "refKey") (EApp (EVar "methodRowIface") (EVar "r"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "reachesOrd") (EVar "mid")) (EVar "envs")) (EFieldAccess (EVar "r") "mrOrd")))) (EVar "rows"))))) (EFieldAccess (EFieldAccess (EVar "envs") "deMethods") "meByName")))
(DTypeSig false "calleeIfacesOf" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "calleeIfacesOf" ((PVar "mctx")) (EBlock (DoLet false true (PVar "keysOf") (ELam ((PVar "obls")) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EApp (EVar "refKey") (EFieldAccess (EVar "o") "voIface")))) (EVar "obls")))) (DoLet false false (PVar "core") (EApp (EApp (EVar "omMapValues") (EVar "keysOf")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "coreSchemeObligationsRef") "value"))) (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "n") (PVar "obls")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "keysOf") (EVar "obls"))) (EVar "acc")))) (EVar "core")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef") "value")))))
(DTypeSig false "constrainedOf" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "constrainedOf" ((PVar "mctx")) (EBlock (DoLet false false (PVar "ids") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef") "value")) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EVar "row") (arm (PTuple (PTuple (PVar "n") (PVar "bid")) (PVar "obls")) () (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "obls")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "ids")) (EApp (EVar "Some") (EVar "bid")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")))))
(DTypeSig false "dispatchClosureOf" (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dispatchClosureOf" ((PVar "envs") (PVar "mid")) (EBlock (DoLet false false (PVar "withSupers") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EApp (EApp (EApp (EVar "addSteps") (EApp (EVar "refKey") (EApp (EVar "ceRowIface") (EVar "row")))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "s") "superOrigin")) (EFieldAccess (EVar "s") "superHead")))) (EApp (EVar "ceRowSupers") (EVar "row"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "tyConstraintKeys") (EFieldAccess (EVar "m") "cmType")) (EListLit)))) (EApp (EVar "ceRowMethods") (EVar "row"))))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "reachesOrd") (EVar "mid")) (EVar "envs")) (EApp (EVar "ceRowOrd") (EVar "r"))))) (EFieldAccess (EFieldAccess (EVar "envs") "deIfaces") "ceRows")))) (DoLet false false (PVar "steps") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EApp (EVar "ieRowTriple") (EVar "row")) (arm (PTuple (PVar "ir") PWild (PVar "reqs")) () (EApp (EApp (EApp (EVar "addSteps") (EApp (EVar "refKey") (EVar "ir"))) (EApp (EApp (EVar "map") (ELam ((PVar "q")) (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "q") "requireOrigin")) (EFieldAccess (EVar "q") "requireHead")))) (EVar "reqs"))) (EVar "acc")))))) (EVar "withSupers")) (EApp (EVar "ieRowsRequiring") (EApp (EApp (EApp (EVar "ieScopedFor") (EVar "mid")) (EVar "envs")) (EFieldAccess (EVar "envs") "deImpls"))))) (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "k") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EListLit (EVar "k"))) (EVar "omEmpty")) (EListLit))) (EVar "acc")))) (EVar "omEmpty")) (EVar "steps")))))
(DTypeSig false "addSteps" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "addSteps" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "addSteps" ((PVar "k") (PVar "ks") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "acc")) (arm (PCon "Some" (PVar "old")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "++" (EVar "ks") (EVar "old"))) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "ks")) (EVar "acc")))))
(DTypeSig false "closureFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closureFrom" (PWild (PList) PWild (PVar "out")) (EVar "out"))
(DFunDef false "closureFrom" ((PVar "steps") (PCons (PVar "k") (PVar "rest")) (PVar "seen") (PVar "out")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EVar "rest")) (EVar "seen")) (EVar "out")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "steps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EBinOp "::" (EVar "n") (EVar "acc")))) (EVar "rest")) (EVar "next"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "k") (EVar "out"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DData Private "RawClause" () ((variant "RawClause" (ConNamed (field "rcName" (TyCon "String")) (field "rcParams" (TyApp (TyCon "List") (TyCon "Pat"))) (field "rcBody" (TyCon "Expr"))))) ())
(DData Private "RawNode" () ((variant "RawNode" (ConNamed (field "rnodeName" (TyCon "String")) (field "rnodeLabel" (TyCon "String")) (field "rnodeKind" (TyCon "InitNodeKind")) (field "rnodeArity" (TyCon "Int")) (field "rnodeLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "rnodeBodies" (TyApp (TyCon "List") (TyCon "RawClause"))) (field "rnodeKey" (TyCon "String")) (field "rnodeWord" (TyCon "String"))))) ())
(DData Private "InitWalk" () ((variant "InitWalk" (ConNamed (field "iwInputs" (TyCon "InitInputs")) (field "iwTop" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "iwImplSets" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iwSetOfKey" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "iwLocalMethods" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iwForImporters" (TyCon "Bool"))))) ())
(DTypeSig false "rawNodes" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "RawNode"))))
(DFunDef false "rawNodes" ((PVar "decls")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "rawNodesGo") (ELit (LInt 0))) (EVar "decls")) (EListLit))))
(DTypeSig false "rawNodesGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "RawNode"))))))
(DFunDef false "rawNodesGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DFunDef" PWild (PVar "n") (PVar "ps") (PVar "body") (PVar "site") PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "addClause") (EVar "n")) (EVar "ps")) (EVar "body")) (EVar "site")) (EVar "acc"))))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild) () (EBinOp "::" (EApp (EApp (EApp (EVar "bindingNode") (EVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (EApp (EApp (EApp (EVar "RawClause") (ELit (LString ""))) (EVar "ps")) (EVar "body")))))) (EVar "clauses"))) (EApp (EVar "Some") (EVar "site"))) (EVar "acc2")))))) (EVar "acc")) (EVar "binds"))))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "methods" None) (rf "implOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "node") (ERecordCreate "RawNode" ((fa "rnodeName" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl#")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "")))) (fa "rnodeLabel" (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (ELit (LString "impl")) (EBinOp "::" (EVar "iface") (EApp (EApp (EVar "map") (EVar "ppTyAtom")) (EVar "tys")))))) (fa "rnodeKind" (EVar "ImplNode")) (fa "rnodeArity" (ELit (LInt 0))) (fa "rnodeLoc" (EVar "None")) (fa "rnodeBodies" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "ImplMethod" (PVar "n") (PVar "ps") (PVar "body")) () (EApp (EApp (EApp (EVar "RawClause") (EVar "n")) (EVar "ps")) (EVar "body")))))) (EVar "methods"))) (fa "rnodeKey" (EApp (EApp (EVar "ifaceIdentity") (EVar "implOrigin")) (EVar "iface"))) (fa "rnodeWord" (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "implOrigin")) (EVar "iface")) (EVar "tys")) (EVar "None")))))) (DoExpr (EApp (EApp (EApp (EVar "rawNodesGo") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "node") (EVar "acc"))))))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DTypeSig" PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DExtern" PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PRec "DData" ((rf "dataName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DUse" PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DProp" PWild PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DTest" PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PRec "DInterface" ((rf "name" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PRec "DTypeAlias" ((rf "tyAliasName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PRec "DNewtype" ((rf "newtypeName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DTypeSig false "addClause" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "RawNode"))))))))
(DFunDef false "addClause" ((PVar "n") (PVar "ps") (PVar "body") PWild (PCons (PVar "prev") (PVar "older"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "prev") "rnodeName") (EVar "n")) (EBinOp "/=" (EFieldAccess (EVar "prev") "rnodeKind") (EVar "ImplNode"))) (EBinOp "::" (ERecordUpdate (EVar "prev") ((fa "rnodeBodies" (EBinOp "++" (EFieldAccess (EVar "prev") "rnodeBodies") (EListLit (EApp (EApp (EApp (EVar "RawClause") (ELit (LString ""))) (EVar "ps")) (EVar "body"))))))) (EVar "older")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "addClause" ((PVar "n") (PVar "ps") (PVar "body") (PVar "site") (PVar "acc")) (EBinOp "::" (EApp (EApp (EApp (EVar "bindingNode") (EVar "n")) (EListLit (EApp (EApp (EApp (EVar "RawClause") (ELit (LString ""))) (EVar "ps")) (EVar "body")))) (EApp (EVar "Some") (EVar "site"))) (EVar "acc")))
(DTypeSig false "bindingNode" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RawClause")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "RawNode")))))
(DFunDef false "bindingNode" ((PVar "n") (PVar "bodies") (PVar "loc")) (ERecordCreate "RawNode" ((fa "rnodeName" (EVar "n")) (fa "rnodeLabel" (EVar "n")) (fa "rnodeKind" (EVar "FunctionNode")) (fa "rnodeArity" (EMatch (EVar "bodies") (arm (PCons (PVar "c") PWild) () (EApp (EVar "length") (EFieldAccess (EVar "c") "rcParams"))) (arm (PList) () (ELit (LInt 0))))) (fa "rnodeLoc" (EVar "loc")) (fa "rnodeBodies" (EVar "bodies")) (fa "rnodeKey" (ELit (LString ""))) (fa "rnodeWord" (ELit (LString ""))))))
(DTypeSig false "localDefaults" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))))))
(DFunDef false "localDefaults" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "localDefaults" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaults") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "localDefaults" ((PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "defaults") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) () (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (EApp (EApp (EApp (EVar "RawClause") (EVar "n")) (EVar "ps")) (EVar "body")))))) (EVar "clauses"))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EListLit))))) (EVar "methods"))) (DoExpr (EApp (EApp (EVar "localDefaults") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "ifaceIdentity") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "defaults")) (EVar "acc"))))))
(DFunDef false "localDefaults" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaults") (EVar "rest")) (EVar "acc")))
(DTypeSig false "localMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "localMethodNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "localMethodNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "localMethodNames" ((PCons (PRec "DInterface" ((rf "methods" None) (rf "ifaceOrigin" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EVar "rest")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "a")))))) (EVar "acc")) (EVar "methods"))))
(DFunDef false "localMethodNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EVar "rest")) (EVar "acc")))
(DTypeSig false "initGraphOf" (TyFun (TyCon "InitInputs") (TyCon "InitGraph")))
(DFunDef false "initGraphOf" () (EApp (EVar "graphBy") (ELam ((PVar "w") (PVar "defaults") PWild (PVar "raw")) (EApp (EApp (EApp (EApp (EApp (EVar "walkNodes") (EVar "w")) (EVar "defaults")) (ELit (LInt 0))) (EVar "raw")) (EListLit)))))
(DTypeSig true "initValueGraphOf" (TyFun (TyCon "InitInputs") (TyCon "InitGraph")))
(DFunDef false "initValueGraphOf" () (EApp (EVar "graphBy") (EVar "walkReached")))
(DTypeSig true "bindsValue" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "bindsValue" () (EApp (EVar "any") (EVar "bindsValueHere")))
(DTypeSig false "bindsValueHere" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "bindsValueHere" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "bindsValueHere") (EVar "d")))
(DFunDef false "bindsValueHere" ((PCon "DFunDef" PWild (PVar "n") (PList) PWild PWild PWild)) (EBinOp "/=" (EVar "n") (ELit (LString "main"))))
(DFunDef false "bindsValueHere" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "any") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) () (EBinOp "&&" (EBinOp "/=" (EVar "n") (ELit (LString "main"))) (EApp (EApp (EVar "any") (EVar "isNullaryClause")) (EVar "clauses"))))))) (EVar "binds")))
(DFunDef false "bindsValueHere" (PWild) (EVar "False"))
(DTypeSig false "isNullaryClause" (TyFun (TyCon "FunClause") (TyCon "Bool")))
(DFunDef false "isNullaryClause" ((PCon "FunClause" (PVar "ps") PWild)) (EApp (EVar "isEmptyL") (EVar "ps")))
(DTypeSig false "graphBy" (TyFun (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "InitNode")))))) (TyFun (TyCon "InitInputs") (TyCon "InitGraph"))))
(DFunDef false "graphBy" ((PVar "walkOver") (PVar "inputs")) (EBlock (DoLet false false (PVar "raw") (EApp (EApp (EVar "map") (EApp (EVar "classify") (EVar "inputs"))) (EApp (EVar "rawNodes") (EFieldAccess (EVar "inputs") "iiDecls")))) (DoLet false false (PVar "impls") (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "n"))) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")))) (EApp (EVar "indexed") (EVar "raw")))) (DoLet false false (PVar "sets") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "n"))) (EApp (EApp (EApp (EVar "addSteps") (EVar "everyImpl")) (EListLit (EFieldAccess (EVar "n") "rnodeName"))) (EApp (EApp (EApp (EVar "addSteps") (EApp (EVar "implSetOf") (EFieldAccess (EVar "n") "rnodeKey"))) (EListLit (EFieldAccess (EVar "n") "rnodeName"))) (EVar "acc"))))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "impls")))) (DoLet false false (PVar "w") (ERecordCreate "InitWalk" ((fa "iwInputs" (EVar "inputs")) (fa "iwTop" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "n") "rnodeArity")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "raw"))) (fa "iwImplSets" (EVar "sets")) (fa "iwSetOfKey" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "n"))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeKey")) (EApp (EVar "implSetOf") (EFieldAccess (EVar "n") "rnodeKey"))) (EVar "acc")))) (EVar "omEmpty")) (EVar "impls"))) (fa "iwLocalMethods" (EApp (EApp (EVar "localMethodNames") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty"))) (fa "iwForImporters" (EVar "False"))))) (DoLet false false (PVar "defaults") (EApp (EApp (EVar "localDefaults") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty"))) (DoLet false false (PVar "notInitialised") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeArity") (ELit (LInt 0))) (EBinOp "/=" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiExempt")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiConstrained")))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "raw"))) (DoExpr (ERecordCreate "InitGraph" ((fa "igraphNodes" (EApp (EApp (EApp (EApp (EVar "walkOver") (EVar "w")) (EVar "defaults")) (EVar "notInitialised")) (EVar "raw"))) (fa "igraphNotInitialised" (EVar "notInitialised")) (fa "igraphImplWords" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "k") (PVar "n"))) (EBlock (DoLet false false (PVar "row") (ERecordCreate "LocalImpl" ((fa "limplName" (EFieldAccess (EVar "n") "rnodeName")) (fa "limplPlace" (EVar "k")) (fa "limplSet" (EApp (EVar "implSetOf") (EFieldAccess (EVar "n") "rnodeKey")))))) (DoExpr (EApp (EApp (EApp (EVar "addSteps") (EFieldAccess (EVar "n") "rnodeWord")) (EListLit (EVar "row"))) (EVar "acc")))))) (EVar "omEmpty")) (EVar "impls"))) (fa "igraphImplSets" (EVar "sets")))))))
(DTypeSig false "everyImpl" (TyCon "String"))
(DFunDef false "everyImpl" () (ELit (LString "every impl")))
(DTypeSig false "implSetOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "implSetOf" ((PVar "key")) (EBinOp "++" (EBinOp "++" (ELit (LString "impls of ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DTypeSig false "atNodes" (TyFun (TyCon "InitGraph") (TyCon "InitGraph")))
(DFunDef false "atNodes" ((PVar "g")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "g") "igraphImplSets")) (ELit (LInt 0))) (EVar "g") (ERecordUpdate (EVar "g") ((fa "igraphNodes" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ERecordUpdate (EVar "n") ((fa "inodeMentions" (EApp (EApp (EVar "flatMap") (EApp (EVar "nodeMentions") (EFieldAccess (EVar "g") "igraphImplSets"))) (EFieldAccess (EVar "n") "inodeMentions"))) (fa "inodeRuns" (EApp (EApp (EVar "omMapValues") (EApp (EVar "flatMap") (EApp (EVar "nodeMentions") (EFieldAccess (EVar "g") "igraphImplSets")))) (EFieldAccess (EVar "n") "inodeRuns"))))))) (EFieldAccess (EVar "g") "igraphNodes"))) (fa "igraphImplSets" (EVar "omEmpty"))))))
(DTypeSig false "nodeMentions" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "InitMention") (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "nodeMentions" ((PVar "sets") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "sets")) (arm (PCon "None") () (EListLit (EVar "m"))) (arm (PCon "Some" (PVar "impls")) () (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ERecordUpdate (EVar "m") ((fa "mentionTarget" (EVar "i")))))) (EVar "impls")))))
(DData Public "StoredFacts" () ((variant "StoredFacts" (ConNamed (field "sfTable" (TyCon "StoredTable")) (field "sfAdmits" (TyFun (TyCon "StoredRow") (TyCon "Bool"))) (field "sfDeclares" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))))))) ())
(DTypeSig true "storedFactsAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "StoredTable") (TyCon "StoredFacts"))))))
(DFunDef false "storedFactsAt" ((PVar "mid") (PVar "declarers") (PVar "envs") (PVar "table")) (EBlock (DoLet false false (PVar "ords") (EFieldAccess (EVar "envs") "deOrdIndex")) (DoExpr (ERecordCreate "StoredFacts" ((fa "sfTable" (EVar "table")) (fa "sfAdmits" (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "option") (EBinOp "==" (EFieldAccess (EVar "row") "srModule") (EVar "mid"))) (EApp (EApp (EVar "reachesOrd") (EVar "mid")) (EVar "envs"))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "row") "srModule")) (EVar "ords"))))) (fa "sfDeclares" (ELam ((PVar "word") (PVar "method")) (EApp (EApp (EApp (EVar "declaresAt") (EVar "declarers")) (EVar "word")) (EVar "method")))))))))
(DTypeSig false "declaresAt" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "declaresAt" ((PVar "declarers") (PVar "word") (PVar "method")) (EBlock (DoLet false false (PVar "iface") (EApp (EApp (EApp (EVar "option") (EVar "word")) (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "|"))) (EVar "word")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "declarers")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "keys")) ((GBool (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "iface")))) (EVar "keys")))) (EApp (EVar "Some") (EVar "True"))) (arm (PCon "Some" (PVar "keys")) ((GBool (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ""))))) (EVar "keys")))) (EVar "None")) (arm (PCon "Some" PWild) () (EApp (EVar "Some") (EVar "False")))))))
(DTypeSig true "narrowSolvedSites" (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "StoredFacts") (TyFun (TyCon "InitGraph") (TyCon "InitGraph")))))
(DFunDef false "narrowSolvedSites" ((PVar "solved") (PVar "facts") (PVar "g")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "g") "igraphImplWords")) (ELit (LInt 0))) (EVar "g") (EApp (EVar "atNodes") (ERecordUpdate (EVar "g") ((fa "igraphNodes" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ERecordUpdate (EVar "n") ((fa "inodeMentions" (EApp (EApp (EApp (EApp (EVar "narrowMentions") (EVar "solved")) (EVar "facts")) (EVar "g")) (EFieldAccess (EVar "n") "inodeMentions"))) (fa "inodeRuns" (EApp (EApp (EVar "omMapValues") (EApp (EApp (EApp (EVar "narrowMentions") (EVar "solved")) (EVar "facts")) (EVar "g"))) (EFieldAccess (EVar "n") "inodeRuns"))))))) (EFieldAccess (EVar "g") "igraphNodes"))))))))
(DTypeSig true "narrowablePart" (TyFun (TyCon "InitGraph") (TyApp (TyCon "Option") (TyCon "InitGraph"))))
(DFunDef false "narrowablePart" ((PVar "g")) (EBlock (DoLet false false (PVar "values") (EApp (EVar "initialisedValues") (EVar "g"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "g") "igraphImplWords")) (ELit (LInt 0))) (EApp (EVar "isEmptyL") (EVar "values"))) (EVar "None") (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "reachedFrom") (EApp (EVar "adjacency") (EVar "g"))) (EVar "values")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoLet false true (PVar "narrows") (ELam ((PVar "m")) (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "m") "mentionSite")) (EApp (EVar "isSome") (EApp (EVar "storedUseOf") (EVar "m")))))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "any") (EVar "narrows")) (EFieldAccess (EVar "n") "inodeMentions")))) (EVar "reached")) (EApp (EVar "Some") (ERecordUpdate (EVar "g") ((fa "igraphNodes" (EVar "reached"))))) (EVar "None"))))))))
(DTypeSig false "narrowMentions" (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "StoredFacts") (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "narrowMentions" ((PVar "solved") (PVar "facts") (PVar "g") (PVar "ms0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc"))) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "acc")) (EMatch (EFieldAccess (EVar "m") "mentionSite") (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EBinOp "::" (EVar "x") (EVar "a")))) (EVar "acc")) (EApp (EApp (EVar "unsolvedUses") (EVar "facts")) (EVar "m"))))) (arm (PCon "Some" (PVar "ev")) () (EBlock (DoLet false false (PTuple (PVar "run") (PVar "after")) (EApp (EApp (EVar "span") (EApp (EVar "madeAt") (EVar "ev"))) (EBinOp "::" (EVar "m") (EVar "rest")))) (DoExpr (EApp (EApp (EVar "go") (EVar "after")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EBinOp "::" (EVar "x") (EVar "a")))) (EVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "narrowRun") (EVar "solved")) (EVar "facts")) (EVar "g")) (EVar "ev")) (EVar "run"))))))))))) (EApp (EApp (EVar "go") (EVar "ms0")) (EListLit))))
(DTypeSig false "madeAt" (TyFun (TyCon "EvId") (TyFun (TyCon "InitMention") (TyCon "Bool"))))
(DFunDef false "madeAt" ((PCon "EvId" (PVar "mod") (PVar "n")) (PVar "m")) (EMatch (EFieldAccess (EVar "m") "mentionSite") (arm (PCon "Some" (PCon "EvId" (PVar "mod2") (PVar "n2"))) () (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "n2")) (EBinOp "==" (EVar "mod") (EVar "mod2")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "narrowRun" (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "StoredFacts") (TyFun (TyCon "InitGraph") (TyFun (TyCon "EvId") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "narrowRun" ((PVar "solved") (PVar "facts") (PVar "g") (PVar "ev") (PVar "run")) (EBlock (DoLet false false (PVar "routed") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "solved") (EVar "ev"))) (ELam ((PVar "routes")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "solvedRouteWords") (EVar "routes"))) (ELam ((PVar "words")) (EApp (EVar "Some") (ETuple (EVar "routes") (EVar "words")))))))) (DoExpr (EMatch (EVar "routed") (arm (PCon "None") () (EApp (EApp (EVar "flatMap") (EApp (EVar "unsolvedUses") (EVar "facts"))) (EVar "run"))) (arm (PCon "Some" (PTuple (PVar "routes") (PVar "ws"))) () (EBlock (DoLet false false (PVar "impls") (EApp (EApp (EVar "implsOfWords") (EFieldAccess (EVar "g") "igraphImplWords")) (EVar "ws"))) (DoLet false false (PVar "edges") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "narrowMention") (EFieldAccess (EVar "g") "igraphImplSets")) (EVar "impls"))) (EVar "run"))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EVar "storedUseOf")) (EVar "edges")) (arm (PList) () (EApp (EApp (EVar "flatMap") (EApp (EVar "unsolvedUses") (EVar "facts"))) (EVar "edges"))) (arm (PCons (PVar "use") PWild) () (EBlock (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EVar "usesByNode") (EVar "facts")) (EVar "g")) (EVar "use")) (EVar "routes"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "solvedUses") (EVar "reads"))) (EVar "edges")))))))))))))
(DTypeSig false "storedUseOf" (TyFun (TyCon "InitMention") (TyApp (TyCon "Option") (TyCon "StoredUse"))))
(DFunDef false "storedUseOf" ((PVar "m")) (EMatch (ETuple (EFieldAccess (EVar "m") "mentionPosition") (EFieldAccess (EVar "m") "mentionUse")) (arm (PTuple (PCon "AtStore") (PCon "UseMethod" (PVar "def"))) () (EApp (EVar "Some") (EApp (EVar "StoredMethod") (EVar "def")))) (arm (PTuple (PCon "AtStore") (PCon "UseCallee" (PCon "Some" (PVar "owner")))) () (EApp (EVar "Some") (EApp (EApp (EVar "StoredOf") (EVar "owner")) (ELit (LString ""))))) (arm PWild () (EVar "None"))))
(DTypeSig false "usesByNode" (TyFun (TyCon "StoredFacts") (TyFun (TyCon "InitGraph") (TyFun (TyCon "StoredUse") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "InitPosition") (TyCon "InitUse")))))))))
(DFunDef false "usesByNode" ((PVar "facts") (PVar "g") (PVar "use") (PVar "routes")) (EBlock (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EApp (EVar "readsThrough") (EFieldAccess (EVar "facts") "sfTable")) (EFieldAccess (EVar "facts") "sfAdmits")) (EFieldAccess (EVar "facts") "sfDeclares")) (EVar "use")) (EVar "routes"))) (DoLet false true (PVar "nodes") (ELam ((PVar "w")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EFieldAccess (EVar "i") "limplName"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "w")) (EFieldAccess (EVar "g") "igraphImplWords")))))) (DoLet false false (PVar "stored") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "w") (PVar "def"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "n")) (EApp (EApp (EApp (EVar "addSteps") (EVar "n")) (EListLit (ETuple (EVar "AtStore") (EApp (EVar "UseMethod") (EVar "def"))))) (EVar "acc2")))) (EVar "acc")) (EApp (EVar "nodes") (EVar "w"))))) (EVar "omEmpty")) (EFieldAccess (EVar "reads") "drAt"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "w")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "n")) (EApp (EApp (EApp (EVar "addSteps") (EVar "n")) (EListLit (ETuple (EVar "AtDeref") (EVar "UseNothing")))) (EVar "acc2")))) (EVar "acc")) (EApp (EVar "nodes") (EVar "w"))))) (EVar "stored")) (EFieldAccess (EVar "reads") "drOutright")))))
(DTypeSig false "solvedUses" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "InitPosition") (TyCon "InitUse")))) (TyFun (TyCon "InitMention") (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "solvedUses" ((PVar "uses") (PVar "m")) (EMatch (EApp (EVar "storedUseOf") (EVar "m")) (arm (PCon "None") () (EListLit (EVar "m"))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "usesOf") (EVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "uses")))))))
(DTypeSig false "usesOf" (TyFun (TyCon "InitMention") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "InitPosition") (TyCon "InitUse"))) (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "usesOf" ((PVar "m") (PList)) (EListLit (ERecordUpdate (EVar "m") ((fa "mentionUse" (EVar "UseNothing"))))))
(DFunDef false "usesOf" ((PVar "m") (PVar "uses")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "pos") (PVar "use"))) (ERecordUpdate (EVar "m") ((fa "mentionPosition" (EVar "pos")) (fa "mentionUse" (EVar "use")))))) (EVar "uses")))
(DTypeSig false "unsolvedUses" (TyFun (TyCon "StoredFacts") (TyFun (TyCon "InitMention") (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "unsolvedUses" ((PVar "facts") (PVar "m")) (ELetGroup ((lgb "reading" (clause ((PVar "methods") (PVar "direct")) (EBlock (DoLet false false (PTuple (PVar "names") (PVar "outright")) (EApp (EApp (EApp (EVar "storedMethodReads") (EFieldAccess (EVar "facts") "sfTable")) (EFieldAccess (EVar "facts") "sfAdmits")) (EVar "methods"))) (DoLet false false (PVar "stored") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "AtStore") (EApp (EVar "UseMethod") (EVar "n"))))) (EVar "names"))) (DoExpr (EApp (EApp (EVar "usesOf") (EVar "m")) (EIf (EBinOp "||" (EVar "direct") (EVar "outright")) (EBinOp "::" (ETuple (EVar "AtDeref") (EVar "UseNothing")) (EVar "stored")) (EVar "stored")))))))) (EMatch (ETuple (EFieldAccess (EVar "m") "mentionPosition") (EFieldAccess (EVar "m") "mentionUse")) (arm (PTuple (PCon "AtStore") (PCon "UseMethod" (PVar "def"))) () (EApp (EApp (EVar "reading") (EListLit (EVar "def"))) (EVar "False"))) (arm (PTuple (PCon "AtStore") (PCon "UseCallee" (PCon "None"))) () (EApp (EApp (EVar "reading") (EListLit)) (EVar "True"))) (arm (PTuple (PCon "AtStore") (PCon "UseCallee" (PCon "Some" (PVar "owner")))) () (EMatch (EApp (EApp (EApp (EVar "storedRowOf") (EVar "owner")) (ELit (LString ""))) (EFieldAccess (EVar "facts") "sfTable")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "reading") (EFieldAccess (EVar "row") "srMethods")) (EFieldAccess (EVar "row") "srOutright"))) (arm (PCon "None") () (EApp (EApp (EVar "usesOf") (EVar "m")) (EListLit))))) (arm PWild () (EListLit (EVar "m"))))))
(DTypeSig false "implsOfWords" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LocalImpl"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "LocalImpl")))))
(DFunDef false "implsOfWords" ((PVar "words") (PVar "ws")) (EApp (EVar "M.values") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "i")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "i") "limplPlace")) (EVar "i")) (EVar "acc")))) (EVar "empty")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "w")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "w")) (EVar "words"))))) (EVar "ws")))))
(DTypeSig false "narrowMention" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LocalImpl")) (TyFun (TyCon "InitMention") (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "narrowMention" ((PVar "sets") (PVar "impls") (PVar "m")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "sets")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ERecordUpdate (EVar "m") ((fa "mentionTarget" (EFieldAccess (EVar "i") "limplName")))))) (EApp (EApp (EVar "filter") (ELam ((PVar "i")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "m") "mentionTarget") (EVar "everyImpl")) (EBinOp "==" (EFieldAccess (EVar "m") "mentionTarget") (EFieldAccess (EVar "i") "limplSet"))))) (EVar "impls"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filter") (ELam (PWild) (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EBinOp "==" (EFieldAccess (EVar "i") "limplName") (EFieldAccess (EVar "m") "mentionTarget")))) (EVar "impls")))) (EListLit (EVar "m"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "solvedRouteWords" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "solvedRouteWords" ((PVar "routes")) (ELetGroup ((lgb "unsolved" (clause ((PCon "RKey" PWild (PVar "word") PWild PWild)) (EApp (EVar "not") (EApp (EVar "isInstanceKey") (EVar "word")))) (clause ((PCon "RScalar" PWild)) (EVar "False")) (clause ((POr (PCon "RNone") (PCon "RDict" PWild) (PCon "RDictFwd" PWild) (PCon "RProj" PWild PWild))) (EVar "True")))) (EIf (EApp (EApp (EVar "anyRoute") (EVar "unsolved")) (EVar "routes")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "routeWords") (EVar "routes"))))))
(DTypeSig false "classify" (TyFun (TyCon "InitInputs") (TyFun (TyCon "RawNode") (TyCon "RawNode"))))
(DFunDef false "classify" ((PVar "inputs") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "FunctionNode")) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeArity") (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiConstrained")))) (ERecordUpdate (EVar "n") ((fa "rnodeKind" (EVar "ValueNode")))) (EVar "n")))
(DTypeSig false "walkNodes" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "List") (TyCon "InitNode"))))))))
(DFunDef false "walkNodes" ((PVar "w") (PVar "defaults") (PVar "k0") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc"))) (clause ((PVar "k") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EApp (EApp (EApp (EVar "walkNode") (EVar "w")) (EVar "defaults")) (ETuple (EVar "k") (EVar "n"))) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "k0")) (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "walkReached" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "InitNode")))))))
(DFunDef false "walkReached" ((PVar "w") (PVar "defaults") (PVar "notInitialised") (PVar "raw")) (ELetGroup ((lgb "named" (clause () (EApp (EApp (EVar "map") (ELam ((PVar "kn")) (ETuple (EFieldAccess (EApp (EVar "snd") (EVar "kn")) "rnodeName") (EVar "kn")))) (EApp (EVar "indexed") (EVar "raw"))))) (lgb "byName" (clause () (EApp (EApp (EApp (EVar "fold") (EVar "addNamed")) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "named"))))) (lgb "addNamed" (clause ((PVar "acc") (PTuple (PVar "name") (PVar "kn"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "kn") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")))) (lgb "roots" (clause () (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "name") (PTuple PWild (PVar "n")))) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ValueNode")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "notInitialised")))))) (EVar "named")))) (lgb "go" (clause ((PList) PWild (PVar "walked")) (EApp (EVar "M.values") (EVar "walked"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen") (PVar "walked")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "walked")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "w") "iwImplSets")) (arm (PCon "Some" (PVar "impls")) () (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EVar "impls") (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EVar "walked"))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "nodes") (EApp (EApp (EVar "map") (EApp (EApp (EVar "walkNode") (EVar "w")) (EVar "defaults"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "byName"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "fold") (EVar "pushTargets")) (EVar "rest")) (EVar "nodes"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "n") "inodeOrder")) (EVar "n")) (EVar "acc")))) (EVar "walked")) (EVar "nodes"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "pushTargets" (clause ((PVar "work") (PVar "n")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EBinOp "::" (EFieldAccess (EVar "m") "mentionTarget") (EVar "acc")))) (EVar "work")) (EFieldAccess (EVar "n") "inodeMentions"))))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "roots"))) (EVar "omEmpty")) (EVar "empty"))))
(DTypeSig false "walkNode" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))) (TyFun (TyTuple (TyCon "Int") (TyCon "RawNode")) (TyCon "InitNode")))))
(DFunDef false "walkNode" ((PVar "w") (PVar "defaults") (PTuple (PVar "k") (PVar "n"))) (EBlock (DoLet false false (PVar "clauses") (EIf (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "rcName"))) (EFieldAccess (EVar "n") "rnodeBodies"))) (EVar "omEmpty"))) (DoLet false false (PVar "inherited") (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "d") "rcName")) (EVar "defined"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "rnodeKey")) (EVar "defaults"))))) (DoExpr (EBinOp "++" (EFieldAccess (EVar "n") "rnodeBodies") (EVar "inherited")))) (EFieldAccess (EVar "n") "rnodeBodies"))) (DoExpr (ERecordCreate "InitNode" ((fa "inodeName" (EFieldAccess (EVar "n") "rnodeName")) (fa "inodeLabel" (EFieldAccess (EVar "n") "rnodeLabel")) (fa "inodeKind" (EFieldAccess (EVar "n") "rnodeKind")) (fa "inodeOrder" (EVar "k")) (fa "inodeLoc" (EFieldAccess (EVar "n") "rnodeLoc")) (fa "inodeMentions" (EApp (EVar "reverseL") (EApp (EApp (EVar "walkClauses") (EVar "w")) (EVar "clauses")))) (fa "inodeRuns" (EIf (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ValueNode")) (EVar "omEmpty") (EApp (EApp (EVar "runsOf") (EVar "w")) (EVar "clauses")))))))))
(DTypeSig false "walkClauses" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "List") (TyCon "RawClause")) (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "walkClauses" ((PVar "w") (PVar "clauses")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "CtxReturn")) (EApp (EApp (EVar "bindPats") (EFieldAccess (EVar "c") "rcParams")) (EVar "omEmpty"))) (EFieldAccess (EVar "c") "rcBody")) (EVar "acc")))) (EListLit)) (EVar "clauses")))
(DTypeSig false "runsOf" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "List") (TyCon "RawClause")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "runsOf" ((PVar "w") (PVar "clauses")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EMatch (EApp (EApp (EVar "evaluatedMentions") (EVar "w")) (EFieldAccess (EVar "c") "rcBody")) (arm (PList) () (EVar "acc")) (arm (PVar "ms") () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "rcName")) (EVar "ms")) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "c") "rcParams")))) (EVar "clauses"))))
(DTypeSig false "evaluatedMentions" (TyFun (TyCon "InitWalk") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "evaluatedMentions" ((PVar "w") (PVar "body")) (ELetGroup ((lgb "evaluated" (clause ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "mentionPosition") (arm (PCon "AtDeref") () (EVar "True")) (arm (PCon "AtStore") () (EVar "True")) (arm (PCon "AtGuard") () (EVar "False")) (arm (PCon "AtDelay") () (EVar "False")))))) (EApp (EApp (EVar "filter") (EVar "evaluated")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "CtxGuard")) (EVar "omEmpty")) (EVar "body")) (EListLit)))))
(DData Abstract "StoredDefs" () ((variant "StoredDefs" (ConNamed (field "sdsDefs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "InitMention"))))) (field "sdsImpls" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))) ())
(DTypeSig false "storesDefinition" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "storesDefinition" ((PVar "constrained")) (ELetGroup ((lgb "storesHere" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "storesHere") (EVar "d"))) (clause ((PCon "DFunDef" PWild (PVar "n") (PList) PWild PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "constrained"))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "any") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) () (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "constrained")) (EApp (EApp (EVar "any") (EVar "isNullaryClause")) (EVar "clauses"))))))) (EVar "binds"))) (clause ((PRec "DImpl" ((rf "implOrigin" PWild)) false)) (EVar "True")) (clause ((PRec "DInterface" ((rf "methods" None) (rf "ifaceOrigin" PWild)) false)) (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) () (EApp (EApp (EVar "any") (EVar "isNullaryClause")) (EVar "clauses"))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EVar "False"))))) (EVar "methods"))) (clause (PWild) (EVar "False")))) (EApp (EVar "any") (EVar "storesHere"))))
(DTypeSig true "storedDefsOf" (TyFun (TyCon "InitInputs") (TyCon "StoredDefs")))
(DFunDef false "storedDefsOf" ((PVar "inputs")) (ELetGroup ((lgb "addTop" (clause ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "n") "rnodeArity")) (EVar "acc")))))) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "rawNodes") (EFieldAccess (EVar "inputs") "iiDecls"))) (DoLet false false (PVar "w") (ERecordCreate "InitWalk" ((fa "iwInputs" (EVar "inputs")) (fa "iwTop" (EApp (EApp (EApp (EVar "fold") (EVar "addTop")) (EVar "omEmpty")) (EVar "raw"))) (fa "iwImplSets" (EVar "omEmpty")) (fa "iwSetOfKey" (EVar "omEmpty")) (fa "iwLocalMethods" (EApp (EApp (EVar "localMethodNames") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty"))) (fa "iwForImporters" (EVar "True"))))) (DoLet false true (PVar "defs") (ELam ((PVar "owner")) (ELam ((PVar "clauses")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "c") "rcParams")) (EListLit (ETuple (EVar "owner") (EFieldAccess (EVar "c") "rcName") (EApp (EApp (EVar "evaluatedMentions") (EVar "w")) (EFieldAccess (EVar "c") "rcBody")))) (EListLit)))) (EVar "clauses"))))) (DoLet false false (PVar "impls") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")))) (EVar "raw"))) (DoLet false false (PVar "bindings") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiConstrained"))))) (EVar "raw"))) (DoLet false false (PVar "written") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "defs") (EApp (EApp (EVar "valueOwner") (EFieldAccess (EVar "inputs") "iiModule")) (EFieldAccess (EVar "n") "rnodeName"))) (EFieldAccess (EVar "n") "rnodeBodies")))) (EVar "bindings")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "defs") (EFieldAccess (EVar "n") "rnodeWord")) (EFieldAccess (EVar "n") "rnodeBodies")))) (EVar "impls"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "key") (PVar "clauses"))) (EApp (EApp (EVar "defs") (EApp (EVar "defaultOwner") (EVar "key"))) (EVar "clauses")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "localDefaults") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty")))))) (DoExpr (ERecordCreate "StoredDefs" ((fa "sdsDefs" (EApp (EApp (EVar "filter") (ELam ((PTuple PWild PWild (PVar "ms"))) (EApp (EVar "isNonEmptyL") (EVar "ms")))) (EVar "written"))) (fa "sdsImpls" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "rnodeWord") (EFieldAccess (EVar "n") "rnodeKey") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "rcName"))) (EFieldAccess (EVar "n") "rnodeBodies"))) (EVar "omEmpty"))))) (EVar "impls")))))))))
(DTypeSig true "storeRowsOf" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "StoredFacts") (TyFun (TyCon "StoredDefs") (TyCon "StoredTable"))))))
(DFunDef false "storeRowsOf" ((PVar "mid") (PVar "solved") (PVar "facts") (PVar "defs")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "owner") (PVar "method") (PVar "ms"))) (ERecordCreate "StoredDef" ((fa "sdOwner" (EVar "owner")) (fa "sdMethod" (EVar "method")) (fa "sdReads" (EApp (EApp (EVar "map") (EApp (EVar "storedReadOf") (EVar "solved"))) (EVar "ms"))))))) (EFieldAccess (EVar "defs") "sdsDefs"))) (DoLet false false (PVar "defaults") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "d")) (EApp (EApp (EApp (EVar "addSteps") (EFieldAccess (EVar "d") "sdOwner")) (EListLit (EFieldAccess (EVar "d") "sdMethod"))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EBinOp "/=" (EFieldAccess (EVar "d") "sdMethod") (ELit (LString ""))))) (EVar "written")))) (DoLet false false (PVar "inherited") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "word") (PVar "key") (PVar "defined"))) (EBlock (DoLet false false (PVar "owner") (EApp (EVar "defaultOwner") (EVar "key"))) (DoLet false false (PVar "methods") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EVar "defaults"))) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "srMethod"))) (EApp (EApp (EVar "defaultRowsOf") (EVar "key")) (EFieldAccess (EVar "facts") "sfTable"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "defined")) (EVar "None") (EApp (EVar "Some") (ERecordCreate "StoredDef" ((fa "sdOwner" (EVar "word")) (fa "sdMethod" (EVar "m")) (fa "sdReads" (EListLit (ERecordCreate "StoredRead" ((fa "sdUse" (EApp (EApp (EVar "StoredOf") (EVar "owner")) (EVar "m"))) (fa "sdStored" (EVar "True")) (fa "sdRoutes" (EListLit (EVar "RNone"))))))))))))) (EApp (EVar "M.keys") (EVar "methods"))))))) (EFieldAccess (EVar "defs") "sdsImpls"))) (DoExpr (EMatch (EBinOp "++" (EVar "written") (EVar "inherited")) (arm (PList) () (EFieldAccess (EVar "facts") "sfTable")) (arm (PVar "all") () (EApp (EApp (EApp (EApp (EApp (EVar "storeModule") (EVar "mid")) (EFieldAccess (EVar "facts") "sfAdmits")) (EFieldAccess (EVar "facts") "sfDeclares")) (EVar "all")) (EFieldAccess (EVar "facts") "sfTable")))))))
(DTypeSig false "storedReadOf" (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "InitMention") (TyCon "StoredRead"))))
(DFunDef false "storedReadOf" ((PVar "solved") (PVar "m")) (EBlock (DoLet false false (PTuple (PVar "use") (PVar "stored")) (EMatch (ETuple (EFieldAccess (EVar "m") "mentionPosition") (EFieldAccess (EVar "m") "mentionUse")) (arm (PTuple (PCon "AtStore") (PCon "UseMethod" (PVar "def"))) () (ETuple (EApp (EVar "StoredMethod") (EVar "def")) (EVar "True"))) (arm (PTuple (PCon "AtStore") (PCon "UseCallee" (PCon "Some" (PVar "owner")))) () (ETuple (EApp (EApp (EVar "StoredOf") (EVar "owner")) (ELit (LString ""))) (EVar "True"))) (arm PWild () (ETuple (EApp (EVar "StoredMethod") (ELit (LString ""))) (EVar "False"))))) (DoExpr (ERecordCreate "StoredRead" ((fa "sdUse" (EVar "use")) (fa "sdStored" (EVar "stored")) (fa "sdRoutes" (EApp (EApp (EVar "optionOr") (EListLit (EVar "RNone"))) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "m") "mentionSite")) (ELam ((PVar "ev")) (EApp (EVar "solved") (EVar "ev")))))))))))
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
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PCon "OpPlace" PWild (PVar "ev"))) (PVar "acc")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "l")) (EVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "siteOf") (EVar "ev"))) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiBinopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "l")) (EVar "acc"))))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EUnOp" (PVar "op") (PVar "x") (PCon "OpPlace" PWild (PVar "ev"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "siteOf") (EVar "ev"))) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiUnopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "x")) (EVar "acc"))))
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
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERecordCreate" PWild PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "fromEntries"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "kv")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EApp (EVar "snd") (EVar "kv"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EApp (EVar "fst") (EVar "kv"))) (EVar "acc2"))))) (EVar "acc")) (EVar "kvs"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "fromEntries"))) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EAsPat" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodRef" (PVar "n")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "None")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictApp" (PVar "n")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dictRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "None")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarAt" (PVar "n") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERef" (PVar "n") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodAt" (PVar "m") PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "m")) (EApp (EVar "siteOf") (EVar "ev"))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictAt" (PVar "n") PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dictRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EApp (EVar "siteOf") (EVar "ev"))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ELoc" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDoOrigin" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") PWild (PCon "ENumLit" PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "siteOf") (EVar "ev"))) (EApp (EVar "Some") (ELit (LString "fromInt")))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") PWild (PCon "EWideLit" PWild PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "siteOf") (EVar "ev"))) (EApp (EVar "Some") (ELit (LString "fromInt")))) (EVar "acc")))
(DTypeSig false "siteOf" (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyCon "EvId"))))
(DFunDef false "siteOf" ((PVar "ev")) (EIf (EApp (EVar "isUnminted") (EVar "ev")) (EVar "None") (EApp (EVar "Some") (EVar "ev"))))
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
(DFunDef false "walkStmts" ((PVar "w") (PVar "ctx") (PVar "bound0") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EVar "acc")) (clause ((PVar "bound") (PList (PCon "DoExpr" (PVar "e"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e")) (EVar "acc"))) (clause ((PVar "bound") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "DoLet" PWild (PVar "r") (PVar "p") (PVar "e") PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "after")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e")) (EVar "acc")))))) (clause ((PVar "bound") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "bound"))) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "walkSection" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Section") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecBare" (PVar "op") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EVar "acc")))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecRight" (PVar "op") (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecLeft" (PVar "e") (PVar "op") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "sectionOp" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "sectionOp" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "op") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EVar "None")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiBinopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EVar "None")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiUnopMethod") (EVar "op"))) (EVar "acc")))))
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
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERef" (PVar "n") PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarAt" (PVar "n") PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictAt" (PVar "n") PWild PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodAt" (PVar "m") PWild PWild) PWild) (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EApp (EApp (EApp (EVar "isPreludeDefer") (EVar "w")) (EVar "bound")) (EVar "m"))) (EVar "ShapeDefer") (EVar "ShapeCall")))
(DFunDef false "appShape" (PWild PWild PWild PWild PWild) (EVar "ShapeCall"))
(DTypeSig false "nameShape" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "AppShape")))))))
(DFunDef false "nameShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "nargs")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "ShapeCall") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (arm (PCon "Some" (PVar "arity")) () (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EBinOp "<" (EVar "nargs") (EVar "arity"))) (EVar "ShapePartial") (EVar "ShapeCall"))) (arm (PCon "None") () (EIf (EApp (EVar "isCtorName") (EVar "n")) (EVar "ShapeCtor") (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EApp (EApp (EApp (EVar "isPreludeDefer") (EVar "w")) (EVar "bound")) (EVar "n"))) (EVar "ShapeDefer") (EVar "ShapeCall"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DFunDef false "mention" ((PVar "t") (PVar "k") (PVar "p")) (ERecordCreate "InitMention" ((fa "mentionTarget" (EVar "t")) (fa "mentionKind" (EVar "k")) (fa "mentionPosition" (EVar "p")) (fa "mentionSite" (EVar "None")) (fa "mentionUse" (EVar "UseTarget")))))
(DTypeSig false "nameRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "nameRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "acc") (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (EApp (EApp (EApp (EApp (EApp (EVar "topRef") (EVar "w")) (EVar "ctx")) (EVar "n")) (EVar "None")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "viaMethod") (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "n")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (ERecordUpdate (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EVar "pos")) (EVar "None")) ((fa "mentionUse" (EApp (EVar "UseMethod") (EApp (EApp (EVar "methodOf") (EVar "w")) (EVar "n"))))))) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))) (DoExpr (EVar "viaMethod"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "topRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "EvId")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "topRef" ((PVar "w") (PVar "ctx") (PVar "n") (PVar "site") (PVar "acc")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "w") "iwForImporters")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "n")) (EVar "ByName")) (EApp (EVar "namePos") (EVar "ctx"))) (EVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiConstrained")) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "valueOwner") (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiModule")) (EVar "n"))) (DoExpr (EBinOp "::" (ERecordUpdate (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EApp (EVar "namePos") (EVar "ctx"))) (EVar "site")) ((fa "mentionUse" (EApp (EVar "UseCallee") (EApp (EVar "Some") (EVar "owner")))))) (EVar "acc")))) (EIf (EVar "otherwise") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "dictRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "EvId")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))))
(DFunDef false "dictRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "site") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "acc") (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (EApp (EApp (EApp (EApp (EApp (EVar "topRef") (EVar "w")) (EVar "ctx")) (EVar "n")) (EVar "site")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "proto") (EMatch (EVar "pos") (arm (PCon "AtStore") () (ERecordUpdate (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EVar "pos")) (EVar "site")) ((fa "mentionUse" (EApp (EVar "UseCallee") (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiCalleeOwner") (EVar "n"))))))) (arm PWild () (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EVar "pos")) (EVar "site"))))) (DoLet false false (PVar "viaDict") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiCalleeIfaces")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "proto")) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "proto")) (EVar "acc"))))) (DoExpr (EVar "viaDict"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "methodRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "EvId")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))))
(DFunDef false "methodRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "m") (PVar "site") (PVar "acc")) (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "asName") (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EVar "w") "iwTop")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "bound")))) (EApp (EApp (EApp (EApp (EApp (EVar "topRef") (EVar "w")) (EVar "ctx")) (EVar "m")) (EVar "None")) (EVar "acc")) (EVar "acc"))) (DoLet false false (PVar "proto") (ERecordUpdate (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EVar "pos")) (EVar "site")) ((fa "mentionUse" (EApp (EVar "UseMethod") (EApp (EApp (EVar "methodOf") (EVar "w")) (EVar "m"))))))) (DoExpr (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "proto")) (EVar "keys")) (EVar "asName"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "proto")) (EVar "asName")))))))
(DTypeSig false "sugarMethodRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "sugarMethodRef" ((PVar "w") (PVar "ctx") (PVar "m") (PVar "acc")) (EBlock (DoLet false false (PVar "proto") (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EApp (EVar "namePos") (EApp (EVar "evalCtx") (EVar "ctx")))) (EVar "None"))) (DoExpr (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "proto")) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "proto")) (EVar "acc")))))))
(DTypeSig false "operatorRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "Option") (TyCon "EvId")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "operatorRef" (PWild PWild PWild (PCon "None") (PVar "acc")) (EVar "acc"))
(DFunDef false "operatorRef" ((PVar "w") (PVar "ctx") (PVar "site") (PCon "Some" (PVar "m")) (PVar "acc")) (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EApp (EApp (EApp (EVar "prototype") (EVar "ByOperator")) (EApp (EVar "namePos") (EApp (EVar "evalCtx") (EVar "ctx")))) (EVar "site"))) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "methodOf" (TyFun (TyCon "InitWalk") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodOf" ((PVar "w") (PVar "n")) (EApp (EVar "lastSegment") (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiMethodOrigin") (EVar "n"))))
(DTypeSig false "methodKeys" (TyFun (TyCon "InitWalk") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "methodKeys" ((PVar "w") (PVar "n")) (EBlock (DoLet false false (PVar "table") (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiMethodIfaces")) (DoLet false false (PVar "bare") (EApp (EVar "bareSpelling") (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiMethodOrigin") (EVar "n")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "bare")) (EVar "table")) (arm (PCon "Some" (PVar "keys")) () (EApp (EVar "Some") (EVar "keys"))) (arm (PCon "None") () (EMatch (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "bare"))) (arm (PCon "Some" (PVar "seg")) ((GBool (EBinOp "/=" (EVar "seg") (EVar "bare")))) (EApp (EApp (EVar "omLookup") (EVar "seg")) (EVar "table"))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "prototype" (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyFun (TyApp (TyCon "Option") (TyCon "EvId")) (TyCon "InitMention")))))
(DFunDef false "prototype" ((PVar "kind") (PVar "pos") (PVar "site")) (ERecordCreate "InitMention" ((fa "mentionTarget" (ELit (LString ""))) (fa "mentionKind" (EVar "kind")) (fa "mentionPosition" (EVar "pos")) (fa "mentionSite" (EVar "site")) (fa "mentionUse" (EVar "UseNothing")))))
(DTypeSig false "dispatchTo" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitMention") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "dispatchTo" ((PVar "w") (PVar "proto") (PVar "keys") (PVar "acc")) (EIf (EFieldAccess (EVar "w") "iwForImporters") (EBinOp "::" (EVar "proto") (EVar "acc")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "w") "iwImplSets")) (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "key")) (EApp (EApp (EApp (EApp (EVar "dispatchKey") (EVar "w")) (EVar "proto")) (EVar "key")) (EVar "acc2")))) (EVar "acc")) (EVar "keys")))))
(DTypeSig false "knownIface" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "knownIface" ((PLit (LString ""))) (EVar "None"))
(DFunDef false "knownIface" ((PVar "key")) (EApp (EVar "Some") (EVar "key")))
(DTypeSig false "dispatchKey" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitMention") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "dispatchKey" ((PVar "w") (PVar "proto") (PVar "key") (PVar "acc")) (EMatch (EApp (EVar "knownIface") (EVar "key")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "proto")) (EVar "acc"))) (arm (PCon "Some" (PVar "own")) () (EBlock (DoLet false false (PVar "closure") (EApp (EApp (EVar "optionOr") (EListLit (EVar "own"))) (EApp (EApp (EVar "omLookup") (EVar "own")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiDispatchClosure")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "k")) (EMatch (EApp (EVar "knownIface") (EVar "k")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "proto")) (EVar "acc2"))) (arm (PCon "Some" (PVar "other")) () (EApp (EApp (EApp (EApp (EVar "toSet") (EVar "w")) (EIf (EBinOp "==" (EVar "other") (EVar "own")) (EVar "proto") (ERecordUpdate (EVar "proto") ((fa "mentionKind" (EVar "ByClosure")))))) (EVar "other")) (EVar "acc2")))))) (EApp (EApp (EApp (EApp (EVar "toSet") (EVar "w")) (EVar "proto")) (ELit (LString ""))) (EVar "acc"))) (EVar "closure")))))))
(DTypeSig false "toEvery" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitMention") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "toEvery" ((PVar "w") (PVar "proto") (PVar "acc")) (EIf (EFieldAccess (EVar "w") "iwForImporters") (EBinOp "::" (EVar "proto") (EVar "acc")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "w") "iwImplSets")) (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EBinOp "::" (ERecordUpdate (EVar "proto") ((fa "mentionTarget" (EVar "everyImpl")))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "toSet" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitMention") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "toSet" ((PVar "w") (PVar "proto") (PVar "key") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "w") "iwSetOfKey")) (arm (PCon "Some" (PVar "set")) () (EBinOp "::" (ERecordUpdate (EVar "proto") ((fa "mentionTarget" (EVar "set")))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "bindPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPats" ((PVar "ps") (PVar "bound")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "patBoundNames")) (EVar "ps"))) (EVar "bound")))
(DTypeSig false "bindPat" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPat" ((PVar "p") (PVar "bound")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBoundNames") (EVar "p"))) (EVar "bound")))
(DTypeSig true "initOrder" (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "initOrder" ((PVar "g0")) (EBlock (DoLet false false (PVar "g") (EApp (EVar "atNodes") (EVar "g0"))) (DoExpr (EApp (EApp (EApp (EVar "orderOf") (EVar "None")) (EApp (EVar "initialisedValues") (EVar "g"))) (EVar "g")))))
(DTypeSig false "orderOf" (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "orderOf" (PWild (PList) PWild) (EListLit))
(DFunDef false "orderOf" (PWild (PList (PVar "v")) PWild) (EListLit (EFieldAccess (EVar "v") "inodeName")))
(DFunDef false "orderOf" ((PVar "shared") (PVar "values") (PVar "g")) (EBlock (DoLet false false (PVar "adj") (EMatch (EVar "shared") (arm (PCon "Some" (PVar "r")) () (EFieldAccess (EVar "r") "mrAdj")) (arm (PCon "None") () (EApp (EVar "adjacency") (EVar "g"))))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "reachedFrom") (EVar "adj")) (EVar "values")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoLet false false (PVar "compOf") (EMatch (EVar "shared") (arm (PCon "Some" (PVar "r")) () (EFieldAccess (EVar "r") "mrComp")) (arm (PCon "None") () (EFieldAccess (EApp (EApp (EVar "mayReachOver") (EVar "adj")) (EVar "reached")) "mrComp")))) (DoExpr (EApp (EApp (EApp (EVar "orderOver") (EVar "compOf")) (EVar "reached")) (EVar "g")))))
(DTypeSig false "orderOver" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "orderOver" ((PVar "compOf") (PVar "nodes") (PVar "g")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EApp (EVar "componentMembers") (EVar "compOf")) (EApp (EVar "reverseL") (EVar "nodes"))) (EVar "empty"))) (DoLet false false (PVar "deps") (EApp (EApp (EApp (EVar "componentDeps") (EVar "compOf")) (EVar "nodes")) (EVar "empty"))) (DoLet false false (PVar "indegree") (EApp (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "ds")) (EApp (EVar "M.size") (EVar "ds")))) (EVar "deps"))) (DoLet false false (PVar "dependents") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "s") (PVar "ds") (PVar "acc")) (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "d") PWild (PVar "acc2")) (EApp (EApp (EApp (EVar "M.insert") (EVar "d")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "acc2"))))) (EVar "acc2")))) (EVar "acc")) (EVar "ds")))) (EVar "empty")) (EVar "deps"))) (DoLet false false (PVar "ready") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "s") (PVar "ms") (PVar "acc")) (EIf (EBinOp "==" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "indegree"))) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "M.insert") (EApp (EApp (EVar "turnOf") (EVar "g")) (EVar "ms"))) (EVar "s")) (EVar "acc")) (EVar "acc")))) (EVar "empty")) (EVar "members"))) (DoExpr (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kahn") (EVar "g")) (EVar "members")) (EVar "dependents")) (EVar "indegree")) (EVar "ready")) (EListLit))))))
(DTypeSig false "reachedFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "List") (TyCon "InitNode"))))))
(DFunDef false "reachedFrom" ((PVar "adj") (PVar "roots") (PVar "nodes")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "reachSet") (EVar "adj")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "inodeName"))) (EVar "roots")))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "inodeName")) (EVar "seen")))) (EVar "nodes")))))
(DTypeSig false "reachSet" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "reachSet" ((PVar "adj") (PVar "roots")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "adj")) (EVar "roots")) (EVar "omEmpty")) (EListLit))) (EVar "omEmpty")))
(DData Private "MayReach" () ((variant "MayReach" (ConNamed (field "mrAdj" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "mrComp" (TyApp (TyCon "OrdMap") (TyCon "Int")))))) ())
(DTypeSig false "mayReach" (TyFun (TyCon "InitGraph") (TyCon "MayReach")))
(DFunDef false "mayReach" ((PVar "g")) (EApp (EApp (EVar "mayReachOver") (EApp (EVar "adjacency") (EVar "g"))) (EFieldAccess (EVar "g") "igraphNodes")))
(DTypeSig false "adjacency" (TyFun (TyCon "InitGraph") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "adjacency" ((PVar "g")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "inodeName") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mentionTarget"))) (EFieldAccess (EVar "n") "inodeMentions"))))) (EFieldAccess (EVar "g") "igraphNodes"))) (EFieldAccess (EVar "g") "igraphImplSets")))
(DTypeSig false "mayReachOver" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyCon "MayReach"))))
(DFunDef false "mayReachOver" ((PVar "adj") (PVar "nodes")) (ERecordCreate "MayReach" ((fa "mrAdj" (EVar "adj")) (fa "mrComp" (EApp (EApp (EApp (EVar "componentIndex") (EApp (EApp (EVar "tarjanSCCs") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "inodeName"))) (EVar "nodes"))) (EVar "adj"))) (ELit (LInt 0))) (EVar "omEmpty"))))))
(DTypeSig false "componentIndex" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "componentIndex" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "componentIndex" ((PCons (PVar "c") (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "componentIndex") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "i")) (EVar "a")))) (EVar "acc")) (EVar "c"))))
(DTypeSig false "componentMembers" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode")))))))
(DFunDef false "componentMembers" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "componentMembers" ((PVar "compOf") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EVar "compOf")))) (DoExpr (EApp (EApp (EApp (EVar "componentMembers") (EVar "compOf")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "c")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "c")) (EVar "acc"))))) (EVar "acc"))))))
(DTypeSig false "componentDeps" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "componentDeps" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "componentDeps" ((PVar "compOf") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EVar "compOf")))) (DoLet false false (PVar "mine") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "s") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "compOf")) (arm (PCon "Some" (PVar "d")) () (EIf (EBinOp "==" (EVar "d") (EVar "c")) (EVar "s") (EApp (EApp (EApp (EVar "M.insert") (EVar "d")) (ELit LUnit)) (EVar "s")))) (arm (PCon "None") () (EVar "s"))))) (EApp (EApp (EVar "optionOr") (EVar "empty")) (EApp (EApp (EVar "M.get") (EVar "c")) (EVar "acc")))) (EFieldAccess (EVar "n") "inodeMentions"))) (DoExpr (EApp (EApp (EApp (EVar "componentDeps") (EVar "compOf")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "c")) (EVar "mine")) (EVar "acc"))))))
(DTypeSig false "turnOf" (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyCon "Int"))))
(DFunDef false "turnOf" ((PVar "g") (PVar "ms")) (EMatch (EApp (EApp (EVar "find") (EApp (EVar "isInitialised") (EVar "g"))) (EVar "ms")) (arm (PCon "Some" (PVar "v")) () (EFieldAccess (EVar "v") "inodeOrder")) (arm (PCon "None") () (EMatch (EVar "ms") (arm (PCons (PVar "n") PWild) () (EBinOp "-" (EUnOp "-" (ELit (LInt 1))) (EFieldAccess (EVar "n") "inodeOrder"))) (arm (PList) () (EUnOp "-" (ELit (LInt 1))))))))
(DTypeSig false "isInitialised" (TyFun (TyCon "InitGraph") (TyFun (TyCon "InitNode") (TyCon "Bool"))))
(DFunDef false "isInitialised" ((PVar "g") (PVar "n")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ValueNode")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "g") "igraphNotInitialised")))))
(DTypeSig false "kahn" (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "kahn" ((PVar "g") (PVar "members") (PVar "dependents") (PVar "indegree0") (PVar "ready0") (PVar "out0")) (ELetGroup ((lgb "go" (clause ((PVar "indegree") (PVar "ready") (PVar "out")) (EMatch (EApp (EVar "M.minView") (EVar "ready")) (arm (PCon "None") () (EVar "out")) (arm (PCon "Some" (PTuple PWild (PVar "s") (PVar "rest"))) () (EBlock (DoLet false false (PVar "ms") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "members")))) (DoLet false false (PVar "out2") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EApp (EApp (EVar "isInitialised") (EVar "g")) (EVar "n")) (EBinOp "::" (EFieldAccess (EVar "n") "inodeName") (EVar "acc")) (EVar "acc")))) (EVar "out")) (EVar "ms"))) (DoLet false false (PTuple (PVar "indegree2") (PVar "ready2")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "st") (PVar "d")) (EMatch (EVar "st") (arm (PTuple (PVar "deg") (PVar "rdy")) () (EBlock (DoLet false false (PVar "left") (EBinOp "-" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "deg"))) (ELit (LInt 1)))) (DoLet false false (PVar "deg2") (EApp (EApp (EApp (EVar "M.insert") (EVar "d")) (EVar "left")) (EVar "deg"))) (DoExpr (EIf (EBinOp "==" (EVar "left") (ELit (LInt 0))) (ETuple (EVar "deg2") (EApp (EApp (EApp (EVar "M.insert") (EApp (EApp (EVar "turnOf") (EVar "g")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "members"))))) (EVar "d")) (EVar "rdy"))) (ETuple (EVar "deg2") (EVar "rdy"))))))))) (ETuple (EVar "indegree") (EVar "rest"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "dependents"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "indegree2")) (EVar "ready2")) (EVar "out2"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "indegree0")) (EVar "ready0")) (EVar "out0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" true))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceRowIface" false) (mem "ceRowMethods" false) (mem "ceRowOrd" false) (mem "ceRowSupers" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ClassEnv" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "MethodEnv" true) (mem "CeMethod" true))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "methodRowIface" false) (mem "originMethodName" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowTriple" false) (mem "ieRowsRequiring" false) (mem "ieScopedFor" false) (mem "reachesOrd" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ModuleBindings" true) (mem "ModuleSeed" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "anyRoute" false) (mem "routeWords" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "OpPlace" true) (mem "Arm" true) (mem "Constraint" true) (mem "Decl" true) (mem "DoStmt" true) (mem "EvId" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "Loc" false) (mem "MethodDefault" true) (mem "Pat" true) (mem "Require" true) (mem "Route" true) (mem "Section" true) (mem "Super" true) (mem "Ty" true) (mem "UsePath" true) (mem "ifaceIdentity" false) (mem "isUnminted" false) (mem "patBoundNames" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "last" false) (mem "span" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "nextChar" false) (mem "split" false) (mem "splitOnce" false) (mem "startCursor" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lastSegment" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "renderAtoms" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "isInstanceKey" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Scheme" true) (mem "VecObl" true) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "StoredDef" true) (mem "StoredRead" true) (mem "StoredRow" true) (mem "StoredTable" false) (mem "StoredUse" true) (mem "DictReads" true) (mem "defaultOwner" false) (mem "defaultRowsOf" false) (mem "readsThrough" false) (mem "storeModule" false) (mem "storedMethodReads" false) (mem "storedRowOf" false) (mem "valueOwner" false))))
(DData Public "InitInputs" () ((variant "InitInputs" (ConNamed (field "iiModule" (TyCon "String")) (field "iiDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "iiSchemes" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "iiMethodIfaces" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiMethodOrigin" (TyFun (TyCon "String") (TyCon "String"))) (field "iiDispatchClosure" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiCalleeIfaces" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iiCalleeOwner" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "iiBinopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "iiUnopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "iiImportedValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iiConstrained" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iiExempt" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DData Public "InitPosition" () ((variant "AtDeref" (ConPos)) (variant "AtStore" (ConPos)) (variant "AtGuard" (ConPos)) (variant "AtDelay" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitPosition")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AtDeref") (PCon "AtDeref")) () (EVar "True")) (arm (PTuple (PCon "AtStore") (PCon "AtStore")) () (EVar "True")) (arm (PTuple (PCon "AtGuard") (PCon "AtGuard")) () (EVar "True")) (arm (PTuple (PCon "AtDelay") (PCon "AtDelay")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitPosition")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "AtDeref") () (ELit (LString "AtDeref"))) (arm (PCon "AtStore") () (ELit (LString "AtStore"))) (arm (PCon "AtGuard") () (ELit (LString "AtGuard"))) (arm (PCon "AtDelay") () (ELit (LString "AtDelay")))))))
(DData Public "InitEdgeKind" () ((variant "ByName" (ConPos)) (variant "ByDispatch" (ConPos)) (variant "ByOperator" (ConPos)) (variant "ByClosure" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitEdgeKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ByName") (PCon "ByName")) () (EVar "True")) (arm (PTuple (PCon "ByDispatch") (PCon "ByDispatch")) () (EVar "True")) (arm (PTuple (PCon "ByOperator") (PCon "ByOperator")) () (EVar "True")) (arm (PTuple (PCon "ByClosure") (PCon "ByClosure")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitEdgeKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ByName") () (ELit (LString "ByName"))) (arm (PCon "ByDispatch") () (ELit (LString "ByDispatch"))) (arm (PCon "ByOperator") () (ELit (LString "ByOperator"))) (arm (PCon "ByClosure") () (ELit (LString "ByClosure")))))))
(DData Public "InitMention" () ((variant "InitMention" (ConNamed (field "mentionTarget" (TyCon "String")) (field "mentionKind" (TyCon "InitEdgeKind")) (field "mentionPosition" (TyCon "InitPosition")) (field "mentionSite" (TyApp (TyCon "Option") (TyCon "EvId"))) (field "mentionUse" (TyCon "InitUse"))))) ())
(DData Public "InitUse" () ((variant "UseTarget" (ConPos)) (variant "UseMethod" (ConPos (TyCon "String"))) (variant "UseCallee" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "UseNothing" (ConPos))) ())
(DData Public "InitNodeKind" () ((variant "ValueNode" (ConPos)) (variant "FunctionNode" (ConPos)) (variant "ImplNode" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InitNodeKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ValueNode") (PCon "ValueNode")) () (EVar "True")) (arm (PTuple (PCon "FunctionNode") (PCon "FunctionNode")) () (EVar "True")) (arm (PTuple (PCon "ImplNode") (PCon "ImplNode")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InitNodeKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ValueNode") () (ELit (LString "ValueNode"))) (arm (PCon "FunctionNode") () (ELit (LString "FunctionNode"))) (arm (PCon "ImplNode") () (ELit (LString "ImplNode")))))))
(DData Public "InitNode" () ((variant "InitNode" (ConNamed (field "inodeName" (TyCon "String")) (field "inodeLabel" (TyCon "String")) (field "inodeKind" (TyCon "InitNodeKind")) (field "inodeOrder" (TyCon "Int")) (field "inodeLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "inodeMentions" (TyApp (TyCon "List") (TyCon "InitMention"))) (field "inodeRuns" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "InitMention"))))))) ())
(DData Public "InitGraph" () ((variant "InitGraph" (ConNamed (field "igraphNodes" (TyApp (TyCon "List") (TyCon "InitNode"))) (field "igraphNotInitialised" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "igraphImplWords" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LocalImpl")))) (field "igraphImplSets" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Private "LocalImpl" () ((variant "LocalImpl" (ConNamed (field "limplName" (TyCon "String")) (field "limplPlace" (TyCon "Int")) (field "limplSet" (TyCon "String"))))) ())
(DData Public "InitViolation" () ((variant "ImpureValue" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "CyclicValue" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig false "checkInitRules" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "checkInitRules" ((PVar "inputs") (PVar "g0")) (EBlock (DoLet false false (PVar "g") (EApp (EVar "atNodes") (EVar "g0"))) (DoLet false false (PVar "values") (EApp (EVar "initialisedValues") (EVar "g"))) (DoLet false false (PVar "reads") (EApp (EVar "initReadsOf") (EVar "g"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "rulesOver") (EVar "inputs")) (EVar "g")) (EVar "values")) (EVar "reads")) (EApp (EApp (EApp (EVar "valueReach") (EVar "g")) (EVar "reads")) (EVar "values"))))))
(DTypeSig true "localCycles" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "InitViolation"))))
(DFunDef false "localCycles" ((PVar "binds")) (EBlock (DoLet false false (PVar "inputs") (ERecordCreate "InitInputs" ((fa "iiModule" (ELit (LString ""))) (fa "iiDecls" (EListLit (EApp (EApp (EVar "DLetGroup") (EVar "False")) (EVar "binds")))) (fa "iiSchemes" (EVar "omEmpty")) (fa "iiMethodIfaces" (EVar "omEmpty")) (fa "iiMethodOrigin" (EVar "identity")) (fa "iiDispatchClosure" (EVar "omEmpty")) (fa "iiCalleeIfaces" (EVar "omEmpty")) (fa "iiCalleeOwner" (ELam (PWild) (EVar "None"))) (fa "iiBinopMethod" (ELam (PWild) (EVar "None"))) (fa "iiUnopMethod" (ELam (PWild) (EVar "None"))) (fa "iiImportedValues" (EVar "omEmpty")) (fa "iiConstrained" (EVar "omEmpty")) (fa "iiExempt" (EVar "omEmpty"))))) (DoExpr (EApp (EApp (EVar "checkInitRules") (EVar "inputs")) (EApp (EVar "initGraphOf") (EVar "inputs"))))))
(DTypeSig true "initRulesAndOrder" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyTuple (TyApp (TyCon "List") (TyCon "InitViolation")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "initRulesAndOrder" ((PVar "inputs") (PVar "g0")) (EBlock (DoLet false false (PVar "g") (EApp (EVar "atNodes") (EVar "g0"))) (DoLet false false (PVar "values") (EApp (EVar "initialisedValues") (EVar "g"))) (DoLet false false (PVar "reads") (EApp (EVar "initReadsOf") (EVar "g"))) (DoLet false false (PVar "reach") (EApp (EApp (EApp (EVar "valueReach") (EVar "g")) (EVar "reads")) (EVar "values"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "rulesOver") (EVar "inputs")) (EVar "g")) (EVar "values")) (EVar "reads")) (EVar "reach")) (EApp (EApp (EApp (EVar "orderOf") (EVar "reach")) (EVar "values")) (EVar "g"))))))
(DTypeSig false "initialisedValues" (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "InitNode"))))
(DFunDef false "initialisedValues" ((PVar "g")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "isInitialised") (EVar "g"))) (EFieldAccess (EVar "g") "igraphNodes")))
(DData Private "InitReads" () ((variant "InitReads" (ConNamed (field "irValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "irRuns" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "InitMention")))))))) ())
(DTypeSig false "initReadsOf" (TyFun (TyCon "InitGraph") (TyCon "InitReads")))
(DFunDef false "initReadsOf" ((PVar "g")) (ERecordCreate "InitReads" ((fa "irValues" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ValueNode")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes"))) (fa "irRuns" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "n") "inodeRuns")) (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "n") "inodeRuns")) (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes"))))))
(DTypeSig false "rulesOver" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyCon "InitReads") (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyApp (TyCon "List") (TyCon "InitViolation"))))))))
(DFunDef false "rulesOver" ((PVar "inputs") (PVar "g") (PVar "values") (PVar "reads") (PVar "reach")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ImplNode")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "n") "inodeLabel")) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoLet false false (PVar "readers") (EApp (EApp (EApp (EVar "option") (EVar "omEmpty")) (EApp (EVar "runReaders") (EVar "reads"))) (EVar "reach"))) (DoLet false false (PVar "evaluates") (EApp (EApp (EVar "readsAtInit") (EVar "reads")) (EVar "readers"))) (DoLet false false (PVar "violations") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EBinOp "++" (EApp (EApp (EVar "purityViolation") (EVar "inputs")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "cycleViolation") (EVar "reach")) (EVar "evaluates")) (EVar "labels")) (EVar "n"))))) (EVar "values"))) (DoExpr (EMatch (EVar "reach") (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "joinCycles") (EVar "r")) (EVar "violations"))) (arm (PCon "None") () (EVar "violations"))))))
(DTypeSig false "joinCycles" (TyFun (TyCon "MayReach") (TyFun (TyApp (TyCon "List") (TyCon "InitViolation")) (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "joinCycles" ((PVar "reach") (PVar "violations")) (EBlock (DoLet false true (PVar "cycleOf") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "option") (EVar "name")) (EVar "intToString")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reach") "mrComp"))))) (DoLet false false (PVar "members") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "v")) (EMatch (EVar "v") (arm (PCon "CyclicValue" (PVar "name") PWild PWild PWild) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "cycleOf") (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))))) (EVar "acc"))))) (arm (PCon "ImpureValue" PWild PWild PWild) () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "violations")))) (DoLet false true (PVar "joined") (ELam ((PVar "v")) (EMatch (EVar "v") (arm (PCon "CyclicValue" (PVar "name") (PVar "path") PWild (PVar "loc")) () (EMatch (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "cycleOf") (EVar "name"))) (EVar "members"))) (arm (PCons (PVar "first") (PVar "rest")) ((GBool (EBinOp "==" (EVar "first") (EVar "name")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "CyclicValue") (EVar "name")) (EVar "path")) (EVar "rest")) (EVar "loc")))) (arm PWild () (EVar "None")))) (arm (PCon "ImpureValue" PWild PWild PWild) () (EApp (EVar "Some") (EVar "v")))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EVar "joined")) (EVar "violations")))))
(DTypeSig false "readsAtInit" (TyFun (TyCon "InitReads") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "InitMention") (TyCon "Bool")))))
(DFunDef false "readsAtInit" ((PVar "reads") (PVar "readers") (PVar "m")) (EMatch (EFieldAccess (EVar "m") "mentionPosition") (arm (PCon "AtDeref") () (EVar "True")) (arm (PCon "AtStore") () (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EFieldAccess (EVar "reads") "irValues")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "readers")))) (EApp (EVar "runOf") (EVar "m"))))) (arm (PCon "AtGuard") () (EVar "False")) (arm (PCon "AtDelay") () (EVar "False"))))
(DTypeSig false "runKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runKey" ((PVar "node") (PVar "def")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "node"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "def"))) (ELit (LString ""))))
(DTypeSig false "runOf" (TyFun (TyCon "InitMention") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "runOf" ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "mentionUse") (arm (PCon "UseTarget") () (EApp (EVar "Some") (EApp (EApp (EVar "runKey") (EFieldAccess (EVar "m") "mentionTarget")) (ELit (LString ""))))) (arm (PCon "UseMethod" (PVar "def")) () (EApp (EVar "Some") (EApp (EApp (EVar "runKey") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "def")))) (arm (PCon "UseCallee" PWild) () (EVar "None")) (arm (PCon "UseNothing") () (EVar "None"))))
(DTypeSig false "runReaders" (TyFun (TyCon "InitReads") (TyFun (TyCon "MayReach") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "runReaders" ((PVar "reads") (PVar "reach")) (EBlock (DoLet false true (PVar "inOwn") (ELam ((PVar "node")) (ELam ((PVar "m")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "mentionTarget")) (EFieldAccess (EVar "reach") "mrComp")) (EApp (EApp (EVar "omLookup") (EVar "node")) (EFieldAccess (EVar "reach") "mrComp")))))) (DoLet false false (PVar "runs") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "node") (PVar "defs"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "def") (PVar "ms"))) (ETuple (EApp (EApp (EVar "runKey") (EVar "node")) (EVar "def")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "inOwn") (EVar "node"))) (EVar "ms"))))) (EApp (EVar "M.entries") (EVar "defs"))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "reads") "irRuns")))) (DoLet false false (PVar "direct") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "ms"))) (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "readsAtInit") (EVar "reads")) (EVar "omEmpty"))) (EVar "ms")))) (EVar "runs"))) (DoLet false false (PVar "storedBy") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "key") (PVar "ms"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "m")) (EMatch (EApp (EVar "runOf") (EVar "m")) (arm (PCon "Some" (PVar "used")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "used")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "used")) (EVar "acc2"))))) (EVar "acc2"))) (arm (PCon "None") () (EVar "acc2"))))) (EVar "acc")) (EVar "ms")))) (EVar "omEmpty")) (EVar "runs"))) (DoExpr (EApp (EApp (EVar "reachSet") (EVar "storedBy")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "direct"))))))
(DTypeSig false "valueReach" (TyFun (TyCon "InitGraph") (TyFun (TyCon "InitReads") (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "Option") (TyCon "MayReach"))))))
(DFunDef false "valueReach" ((PVar "g") (PVar "reads") (PVar "values")) (EBlock (DoLet false true (PVar "mayRead") (ELam ((PVar "m")) (EBinOp "||" (EApp (EApp (EApp (EVar "readsAtInit") (EVar "reads")) (EVar "omEmpty")) (EVar "m")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "m") "mentionPosition") (EVar "AtStore")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EFieldAccess (EVar "reads") "irRuns")))))) (DoLet false false (PVar "evaluating") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EApp (EApp (EDictApp "any") (EVar "mayRead")) (EFieldAccess (EVar "n") "inodeMentions")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "inodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "values"))) (DoLet false false (PVar "entered") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "values")) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "m") "mentionTarget") (EFieldAccess (EVar "n") "inodeName")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "evaluating"))))) (EFieldAccess (EVar "n") "inodeMentions")))) (EFieldAccess (EVar "g") "igraphNodes")))) (DoExpr (EIf (EVar "entered") (EApp (EVar "Some") (EApp (EVar "mayReach") (EVar "g"))) (EVar "None")))))
(DTypeSig false "purityViolation" (TyFun (TyCon "InitInputs") (TyFun (TyCon "InitNode") (TyApp (TyCon "List") (TyCon "InitViolation")))))
(DFunDef false "purityViolation" ((PVar "inputs") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "inputs") "iiSchemes")) (arm (PCon "Some" (PCon "Forall" PWild PWild PWild PWild (PVar "force") PWild)) () (EMatch (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "force"))) (arm (PList) () (EListLit)) (arm (PVar "labels") () (EListLit (EApp (EApp (EApp (EVar "ImpureValue") (EFieldAccess (EVar "n") "inodeName")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "labels")))) (ELit (LString ">")))) (EFieldAccess (EVar "n") "inodeLoc")))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "cycleViolation" (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyFun (TyFun (TyCon "InitMention") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "InitNode") (TyApp (TyCon "List") (TyCon "InitViolation")))))))
(DFunDef false "cycleViolation" ((PVar "reach") (PVar "evaluates") (PVar "labels") (PVar "n")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "$core.andThen") (EVar "reach")) (ELam ((PVar "r")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "r") "mrComp"))))) (DoLet false true (PVar "inGroup") (ELam ((PVar "t")) (EMatch (EVar "reach") (arm (PCon "Some" (PVar "r")) () (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "t")) (EFieldAccess (EVar "r") "mrComp")) (EVar "c"))) (arm (PCon "None") () (EBinOp "==" (EVar "t") (EFieldAccess (EVar "n") "inodeName")))))) (DoLet false false (PVar "starts") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EIf (EBinOp "&&" (EApp (EVar "inGroup") (EFieldAccess (EVar "m") "mentionTarget")) (EApp (EVar "evaluates") (EVar "m"))) (EBinOp "::" (EFieldAccess (EVar "m") "mentionTarget") (EVar "acc")) (EVar "acc")))) (EListLit)) (EFieldAccess (EVar "n") "inodeMentions"))) (DoExpr (EMatch (EVar "starts") (arm (PList) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "path") (EMatch (EVar "reach") (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EApp (EApp (EVar "pathBack") (EVar "r")) (EVar "c")) (EFieldAccess (EVar "n") "inodeName")) (EApp (EVar "reverseL") (EVar "starts")))) (arm (PCon "None") () (EListLit (EFieldAccess (EVar "n") "inodeName"))))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EVar "CyclicValue") (EFieldAccess (EVar "n") "inodeName")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "labels"))))) (EBinOp "::" (EFieldAccess (EVar "n") "inodeName") (EVar "path")))) (EListLit)) (EFieldAccess (EVar "n") "inodeLoc"))))))))))
(DTypeSig false "pathBack" (TyFun (TyCon "MayReach") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pathBack" ((PVar "reach") (PVar "c") (PVar "goal") (PVar "starts")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "goal")))) (EVar "starts")) (EListLit (EVar "goal")) (EApp (EApp (EApp (EApp (EApp (EVar "searchBack") (EVar "reach")) (EVar "c")) (EVar "goal")) (EVar "starts")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EVar "omInsert") (EVar "s")) (EVar "None")) (EVar "acc")))) (EVar "omEmpty")) (EVar "starts")))))
(DTypeSig false "searchBack" (TyFun (TyCon "MayReach") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "searchBack" ((PVar "reach") (PVar "c") (PVar "goal") (PVar "frontier0") (PVar "parents0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit (EVar "goal"))) (clause ((PVar "frontier") (PVar "parents")) (EBlock (DoLet false false (PTuple (PVar "next") (PVar "seen")) (EApp (EApp (EApp (EApp (EVar "expandFrontier") (ELam ((PVar "t")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "t")) (EFieldAccess (EVar "reach") "mrComp")) (EVar "c")))) (EFieldAccess (EVar "reach") "mrAdj")) (EVar "frontier")) (EVar "parents"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "goal")) (EVar "seen")) (EApp (EApp (EApp (EVar "unwindPath") (EVar "seen")) (EVar "goal")) (EListLit)) (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EVar "next"))) (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "frontier0")) (EVar "parents0"))))
(DTypeSig false "expandFrontier" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "expandFrontier" ((PVar "admit") (PVar "adj") (PVar "frontier") (PVar "parents")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "st") (PVar "x")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "st2") (PVar "t")) (EMatch (EVar "st2") (arm (PTuple (PVar "nx") (PVar "ps")) () (EIf (EBinOp "&&" (EApp (EVar "admit") (EVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "t")) (EVar "ps")))) (ETuple (EBinOp "::" (EVar "t") (EVar "nx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "t")) (EApp (EVar "Some") (EVar "x"))) (EVar "ps"))) (EVar "st2")))))) (EVar "st")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "adj")))))) (ETuple (EListLit) (EVar "parents"))) (EVar "frontier")))
(DTypeSig false "unwindPath" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unwindPath" ((PVar "parents") (PVar "x") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "parents")) (arm (PCon "Some" (PCon "Some" (PVar "p"))) () (EApp (EApp (EApp (EVar "unwindPath") (EVar "parents")) (EVar "p")) (EBinOp "::" (EVar "x") (EVar "acc")))) (arm PWild () (EBinOp "::" (EVar "x") (EVar "acc")))))
(DTypeSig true "initInputsAt" (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "InitInputs")))))))))))
(DFunDef false "initInputsAt" ((PVar "mid") (PVar "seed") (PVar "bindings") (PVar "marked") (PVar "mctx") (PVar "envs") (PVar "binop") (PVar "unop") (PVar "calleeOwner")) (EBlock (DoLet false false (PVar "constrained") (EApp (EVar "constrainedOf") (EVar "mctx"))) (DoLet false false (PVar "dispatching") (EApp (EVar "declaresImpl") (EVar "marked"))) (DoExpr (ERecordCreate "InitInputs" ((fa "iiModule" (EVar "mid")) (fa "iiDecls" (EVar "marked")) (fa "iiSchemes" (EFieldAccess (EVar "bindings") "mbStandaloneSchemes")) (fa "iiMethodIfaces" (EIf (EBinOp "||" (EVar "dispatching") (EApp (EApp (EVar "storesDefinition") (EVar "constrained")) (EVar "marked"))) (EApp (EApp (EVar "methodIfacesOf") (EVar "envs")) (EVar "mid")) (EVar "omEmpty"))) (fa "iiMethodOrigin" (EApp (EVar "originMethodName") (EVar "mctx"))) (fa "iiDispatchClosure" (EIf (EVar "dispatching") (EApp (EApp (EVar "dispatchClosureOf") (EVar "envs")) (EVar "mid")) (EVar "omEmpty"))) (fa "iiCalleeIfaces" (EIf (EVar "dispatching") (EApp (EVar "calleeIfacesOf") (EVar "mctx")) (EVar "omEmpty"))) (fa "iiCalleeOwner" (EVar "calleeOwner")) (fa "iiBinopMethod" (EVar "binop")) (fa "iiUnopMethod" (EVar "unop")) (fa "iiImportedValues" (EFieldAccess (EVar "seed") "msImportedNames")) (fa "iiConstrained" (EVar "constrained")) (fa "iiExempt" (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "main"))) (ELit LUnit)) (EVar "omEmpty"))))))))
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
(DTypeSig false "methodIfacesOf" (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "methodIfacesOf" ((PVar "envs") (PVar "mid")) (EApp (EApp (EVar "omMapValues") (ELam ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EVar "refKey") (EApp (EVar "methodRowIface") (EVar "r"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "reachesOrd") (EVar "mid")) (EVar "envs")) (EFieldAccess (EVar "r") "mrOrd")))) (EVar "rows"))))) (EFieldAccess (EFieldAccess (EVar "envs") "deMethods") "meByName")))
(DTypeSig false "calleeIfacesOf" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "calleeIfacesOf" ((PVar "mctx")) (EBlock (DoLet false true (PVar "keysOf") (ELam ((PVar "obls")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EApp (EVar "refKey") (EFieldAccess (EVar "o") "voIface")))) (EVar "obls")))) (DoLet false false (PVar "core") (EApp (EApp (EVar "omMapValues") (EVar "keysOf")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "coreSchemeObligationsRef") "value"))) (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "n") (PVar "obls")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "keysOf") (EVar "obls"))) (EVar "acc")))) (EVar "core")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef") "value")))))
(DTypeSig false "constrainedOf" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "constrainedOf" ((PVar "mctx")) (EBlock (DoLet false false (PVar "ids") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef") "value")) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EVar "row") (arm (PTuple (PTuple (PVar "n") (PVar "bid")) (PVar "obls")) () (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "obls")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "ids")) (EApp (EVar "Some") (EVar "bid")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")))))
(DTypeSig false "dispatchClosureOf" (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dispatchClosureOf" ((PVar "envs") (PVar "mid")) (EBlock (DoLet false false (PVar "withSupers") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EApp (EApp (EApp (EVar "addSteps") (EApp (EVar "refKey") (EApp (EVar "ceRowIface") (EVar "row")))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "s") "superOrigin")) (EFieldAccess (EVar "s") "superHead")))) (EApp (EVar "ceRowSupers") (EVar "row"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "tyConstraintKeys") (EFieldAccess (EVar "m") "cmType")) (EListLit)))) (EApp (EVar "ceRowMethods") (EVar "row"))))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "reachesOrd") (EVar "mid")) (EVar "envs")) (EApp (EVar "ceRowOrd") (EVar "r"))))) (EFieldAccess (EFieldAccess (EVar "envs") "deIfaces") "ceRows")))) (DoLet false false (PVar "steps") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EApp (EVar "ieRowTriple") (EVar "row")) (arm (PTuple (PVar "ir") PWild (PVar "reqs")) () (EApp (EApp (EApp (EVar "addSteps") (EApp (EVar "refKey") (EVar "ir"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "q") "requireOrigin")) (EFieldAccess (EVar "q") "requireHead")))) (EVar "reqs"))) (EVar "acc")))))) (EVar "withSupers")) (EApp (EVar "ieRowsRequiring") (EApp (EApp (EApp (EVar "ieScopedFor") (EVar "mid")) (EVar "envs")) (EFieldAccess (EVar "envs") "deImpls"))))) (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "k") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EListLit (EVar "k"))) (EVar "omEmpty")) (EListLit))) (EVar "acc")))) (EVar "omEmpty")) (EVar "steps")))))
(DTypeSig false "addSteps" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "addSteps" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "addSteps" ((PVar "k") (PVar "ks") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "acc")) (arm (PCon "Some" (PVar "old")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "++" (EVar "ks") (EVar "old"))) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "ks")) (EVar "acc")))))
(DTypeSig false "closureFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closureFrom" (PWild (PList) PWild (PVar "out")) (EVar "out"))
(DFunDef false "closureFrom" ((PVar "steps") (PCons (PVar "k") (PVar "rest")) (PVar "seen") (PVar "out")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EVar "rest")) (EVar "seen")) (EVar "out")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "steps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "steps")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EBinOp "::" (EVar "n") (EVar "acc")))) (EVar "rest")) (EVar "next"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "k") (EVar "out"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DData Private "RawClause" () ((variant "RawClause" (ConNamed (field "rcName" (TyCon "String")) (field "rcParams" (TyApp (TyCon "List") (TyCon "Pat"))) (field "rcBody" (TyCon "Expr"))))) ())
(DData Private "RawNode" () ((variant "RawNode" (ConNamed (field "rnodeName" (TyCon "String")) (field "rnodeLabel" (TyCon "String")) (field "rnodeKind" (TyCon "InitNodeKind")) (field "rnodeArity" (TyCon "Int")) (field "rnodeLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "rnodeBodies" (TyApp (TyCon "List") (TyCon "RawClause"))) (field "rnodeKey" (TyCon "String")) (field "rnodeWord" (TyCon "String"))))) ())
(DData Private "InitWalk" () ((variant "InitWalk" (ConNamed (field "iwInputs" (TyCon "InitInputs")) (field "iwTop" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "iwImplSets" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "iwSetOfKey" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "iwLocalMethods" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "iwForImporters" (TyCon "Bool"))))) ())
(DTypeSig false "rawNodes" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "RawNode"))))
(DFunDef false "rawNodes" ((PVar "decls")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "rawNodesGo") (ELit (LInt 0))) (EVar "decls")) (EListLit))))
(DTypeSig false "rawNodesGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "RawNode"))))))
(DFunDef false "rawNodesGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DFunDef" PWild (PVar "n") (PVar "ps") (PVar "body") (PVar "site") PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "addClause") (EVar "n")) (EVar "ps")) (EVar "body")) (EVar "site")) (EVar "acc"))))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild) () (EBinOp "::" (EApp (EApp (EApp (EVar "bindingNode") (EVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (EApp (EApp (EApp (EVar "RawClause") (ELit (LString ""))) (EVar "ps")) (EVar "body")))))) (EVar "clauses"))) (EApp (EVar "Some") (EVar "site"))) (EVar "acc2")))))) (EVar "acc")) (EVar "binds"))))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "methods" None) (rf "implOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "node") (ERecordCreate "RawNode" ((fa "rnodeName" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl#")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "")))) (fa "rnodeLabel" (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (ELit (LString "impl")) (EBinOp "::" (EVar "iface") (EApp (EApp (EMethodRef "map") (EVar "ppTyAtom")) (EVar "tys")))))) (fa "rnodeKind" (EVar "ImplNode")) (fa "rnodeArity" (ELit (LInt 0))) (fa "rnodeLoc" (EVar "None")) (fa "rnodeBodies" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "ImplMethod" (PVar "n") (PVar "ps") (PVar "body")) () (EApp (EApp (EApp (EVar "RawClause") (EVar "n")) (EVar "ps")) (EVar "body")))))) (EVar "methods"))) (fa "rnodeKey" (EApp (EApp (EVar "ifaceIdentity") (EVar "implOrigin")) (EVar "iface"))) (fa "rnodeWord" (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "implOrigin")) (EVar "iface")) (EVar "tys")) (EVar "None")))))) (DoExpr (EApp (EApp (EApp (EVar "rawNodesGo") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "node") (EVar "acc"))))))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DTypeSig" PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DExtern" PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PRec "DData" ((rf "dataName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DUse" PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DProp" PWild PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PCon "DTest" PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PRec "DInterface" ((rf "name" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PRec "DTypeAlias" ((rf "tyAliasName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DFunDef false "rawNodesGo" ((PVar "k") (PCons (PRec "DNewtype" ((rf "newtypeName" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "rawNodesGo") (EVar "k")) (EVar "rest")) (EVar "acc")))
(DTypeSig false "addClause" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "RawNode"))))))))
(DFunDef false "addClause" ((PVar "n") (PVar "ps") (PVar "body") PWild (PCons (PVar "prev") (PVar "older"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "prev") "rnodeName") (EVar "n")) (EBinOp "/=" (EFieldAccess (EVar "prev") "rnodeKind") (EVar "ImplNode"))) (EBinOp "::" (ERecordUpdate (EVar "prev") ((fa "rnodeBodies" (EBinOp "++" (EFieldAccess (EVar "prev") "rnodeBodies") (EListLit (EApp (EApp (EApp (EVar "RawClause") (ELit (LString ""))) (EVar "ps")) (EVar "body"))))))) (EVar "older")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "addClause" ((PVar "n") (PVar "ps") (PVar "body") (PVar "site") (PVar "acc")) (EBinOp "::" (EApp (EApp (EApp (EVar "bindingNode") (EVar "n")) (EListLit (EApp (EApp (EApp (EVar "RawClause") (ELit (LString ""))) (EVar "ps")) (EVar "body")))) (EApp (EVar "Some") (EVar "site"))) (EVar "acc")))
(DTypeSig false "bindingNode" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RawClause")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "RawNode")))))
(DFunDef false "bindingNode" ((PVar "n") (PVar "bodies") (PVar "loc")) (ERecordCreate "RawNode" ((fa "rnodeName" (EVar "n")) (fa "rnodeLabel" (EVar "n")) (fa "rnodeKind" (EVar "FunctionNode")) (fa "rnodeArity" (EMatch (EVar "bodies") (arm (PCons (PVar "c") PWild) () (EApp (EMethodRef "length") (EFieldAccess (EVar "c") "rcParams"))) (arm (PList) () (ELit (LInt 0))))) (fa "rnodeLoc" (EVar "loc")) (fa "rnodeBodies" (EVar "bodies")) (fa "rnodeKey" (ELit (LString ""))) (fa "rnodeWord" (ELit (LString ""))))))
(DTypeSig false "localDefaults" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))))))
(DFunDef false "localDefaults" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "localDefaults" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaults") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "localDefaults" ((PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) false) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "defaults") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (EApp (EApp (EApp (EVar "RawClause") (EVar "n")) (EVar "ps")) (EVar "body")))))) (EVar "clauses"))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EListLit))))) (EVar "methods"))) (DoExpr (EApp (EApp (EVar "localDefaults") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "ifaceIdentity") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "defaults")) (EVar "acc"))))))
(DFunDef false "localDefaults" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localDefaults") (EVar "rest")) (EVar "acc")))
(DTypeSig false "localMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "localMethodNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "localMethodNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "localMethodNames" ((PCons (PRec "DInterface" ((rf "methods" None) (rf "ifaceOrigin" PWild)) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EVar "rest")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "a")))))) (EVar "acc")) (EVar "methods"))))
(DFunDef false "localMethodNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "localMethodNames") (EVar "rest")) (EVar "acc")))
(DTypeSig false "initGraphOf" (TyFun (TyCon "InitInputs") (TyCon "InitGraph")))
(DFunDef false "initGraphOf" () (EApp (EVar "graphBy") (ELam ((PVar "w") (PVar "defaults") PWild (PVar "raw")) (EApp (EApp (EApp (EApp (EApp (EVar "walkNodes") (EVar "w")) (EVar "defaults")) (ELit (LInt 0))) (EVar "raw")) (EListLit)))))
(DTypeSig true "initValueGraphOf" (TyFun (TyCon "InitInputs") (TyCon "InitGraph")))
(DFunDef false "initValueGraphOf" () (EApp (EVar "graphBy") (EVar "walkReached")))
(DTypeSig true "bindsValue" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "bindsValue" () (EApp (EDictApp "any") (EVar "bindsValueHere")))
(DTypeSig false "bindsValueHere" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "bindsValueHere" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "bindsValueHere") (EVar "d")))
(DFunDef false "bindsValueHere" ((PCon "DFunDef" PWild (PVar "n") (PList) PWild PWild PWild)) (EBinOp "/=" (EVar "n") (ELit (LString "main"))))
(DFunDef false "bindsValueHere" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) () (EBinOp "&&" (EBinOp "/=" (EVar "n") (ELit (LString "main"))) (EApp (EApp (EDictApp "any") (EVar "isNullaryClause")) (EVar "clauses"))))))) (EVar "binds")))
(DFunDef false "bindsValueHere" (PWild) (EVar "False"))
(DTypeSig false "isNullaryClause" (TyFun (TyCon "FunClause") (TyCon "Bool")))
(DFunDef false "isNullaryClause" ((PCon "FunClause" (PVar "ps") PWild)) (EApp (EVar "isEmptyL") (EVar "ps")))
(DTypeSig false "graphBy" (TyFun (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "InitNode")))))) (TyFun (TyCon "InitInputs") (TyCon "InitGraph"))))
(DFunDef false "graphBy" ((PVar "walkOver") (PVar "inputs")) (EBlock (DoLet false false (PVar "raw") (EApp (EApp (EMethodRef "map") (EApp (EVar "classify") (EVar "inputs"))) (EApp (EVar "rawNodes") (EFieldAccess (EVar "inputs") "iiDecls")))) (DoLet false false (PVar "impls") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "n"))) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")))) (EApp (EVar "indexed") (EVar "raw")))) (DoLet false false (PVar "sets") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "n"))) (EApp (EApp (EApp (EVar "addSteps") (EVar "everyImpl")) (EListLit (EFieldAccess (EVar "n") "rnodeName"))) (EApp (EApp (EApp (EVar "addSteps") (EApp (EVar "implSetOf") (EFieldAccess (EVar "n") "rnodeKey"))) (EListLit (EFieldAccess (EVar "n") "rnodeName"))) (EVar "acc"))))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "impls")))) (DoLet false false (PVar "w") (ERecordCreate "InitWalk" ((fa "iwInputs" (EVar "inputs")) (fa "iwTop" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "n") "rnodeArity")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "raw"))) (fa "iwImplSets" (EVar "sets")) (fa "iwSetOfKey" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "n"))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeKey")) (EApp (EVar "implSetOf") (EFieldAccess (EVar "n") "rnodeKey"))) (EVar "acc")))) (EVar "omEmpty")) (EVar "impls"))) (fa "iwLocalMethods" (EApp (EApp (EVar "localMethodNames") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty"))) (fa "iwForImporters" (EVar "False"))))) (DoLet false false (PVar "defaults") (EApp (EApp (EVar "localDefaults") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty"))) (DoLet false false (PVar "notInitialised") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeArity") (ELit (LInt 0))) (EBinOp "/=" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiExempt")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiConstrained")))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeName")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "raw"))) (DoExpr (ERecordCreate "InitGraph" ((fa "igraphNodes" (EApp (EApp (EApp (EApp (EVar "walkOver") (EVar "w")) (EVar "defaults")) (EVar "notInitialised")) (EVar "raw"))) (fa "igraphNotInitialised" (EVar "notInitialised")) (fa "igraphImplWords" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "k") (PVar "n"))) (EBlock (DoLet false false (PVar "row") (ERecordCreate "LocalImpl" ((fa "limplName" (EFieldAccess (EVar "n") "rnodeName")) (fa "limplPlace" (EVar "k")) (fa "limplSet" (EApp (EVar "implSetOf") (EFieldAccess (EVar "n") "rnodeKey")))))) (DoExpr (EApp (EApp (EApp (EVar "addSteps") (EFieldAccess (EVar "n") "rnodeWord")) (EListLit (EVar "row"))) (EVar "acc")))))) (EVar "omEmpty")) (EVar "impls"))) (fa "igraphImplSets" (EVar "sets")))))))
(DTypeSig false "everyImpl" (TyCon "String"))
(DFunDef false "everyImpl" () (ELit (LString "every impl")))
(DTypeSig false "implSetOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "implSetOf" ((PVar "key")) (EBinOp "++" (EBinOp "++" (ELit (LString "impls of ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DTypeSig false "atNodes" (TyFun (TyCon "InitGraph") (TyCon "InitGraph")))
(DFunDef false "atNodes" ((PVar "g")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "g") "igraphImplSets")) (ELit (LInt 0))) (EVar "g") (ERecordUpdate (EVar "g") ((fa "igraphNodes" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ERecordUpdate (EVar "n") ((fa "inodeMentions" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "nodeMentions") (EFieldAccess (EVar "g") "igraphImplSets"))) (EFieldAccess (EVar "n") "inodeMentions"))) (fa "inodeRuns" (EApp (EApp (EVar "omMapValues") (EApp (EDictApp "flatMap") (EApp (EVar "nodeMentions") (EFieldAccess (EVar "g") "igraphImplSets")))) (EFieldAccess (EVar "n") "inodeRuns"))))))) (EFieldAccess (EVar "g") "igraphNodes"))) (fa "igraphImplSets" (EVar "omEmpty"))))))
(DTypeSig false "nodeMentions" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "InitMention") (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "nodeMentions" ((PVar "sets") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "sets")) (arm (PCon "None") () (EListLit (EVar "m"))) (arm (PCon "Some" (PVar "impls")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ERecordUpdate (EVar "m") ((fa "mentionTarget" (EVar "i")))))) (EVar "impls")))))
(DData Public "StoredFacts" () ((variant "StoredFacts" (ConNamed (field "sfTable" (TyCon "StoredTable")) (field "sfAdmits" (TyFun (TyCon "StoredRow") (TyCon "Bool"))) (field "sfDeclares" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))))))) ())
(DTypeSig true "storedFactsAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "StoredTable") (TyCon "StoredFacts"))))))
(DFunDef false "storedFactsAt" ((PVar "mid") (PVar "declarers") (PVar "envs") (PVar "table")) (EBlock (DoLet false false (PVar "ords") (EFieldAccess (EVar "envs") "deOrdIndex")) (DoExpr (ERecordCreate "StoredFacts" ((fa "sfTable" (EVar "table")) (fa "sfAdmits" (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "option") (EBinOp "==" (EFieldAccess (EVar "row") "srModule") (EVar "mid"))) (EApp (EApp (EVar "reachesOrd") (EVar "mid")) (EVar "envs"))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "row") "srModule")) (EVar "ords"))))) (fa "sfDeclares" (ELam ((PVar "word") (PVar "method")) (EApp (EApp (EApp (EVar "declaresAt") (EVar "declarers")) (EVar "word")) (EVar "method")))))))))
(DTypeSig false "declaresAt" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "declaresAt" ((PVar "declarers") (PVar "word") (PVar "method")) (EBlock (DoLet false false (PVar "iface") (EApp (EApp (EApp (EVar "option") (EVar "word")) (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "|"))) (EVar "word")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "declarers")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "keys")) ((GBool (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "iface")))) (EVar "keys")))) (EApp (EVar "Some") (EVar "True"))) (arm (PCon "Some" (PVar "keys")) ((GBool (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ""))))) (EVar "keys")))) (EVar "None")) (arm (PCon "Some" PWild) () (EApp (EVar "Some") (EVar "False")))))))
(DTypeSig true "narrowSolvedSites" (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "StoredFacts") (TyFun (TyCon "InitGraph") (TyCon "InitGraph")))))
(DFunDef false "narrowSolvedSites" ((PVar "solved") (PVar "facts") (PVar "g")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "g") "igraphImplWords")) (ELit (LInt 0))) (EVar "g") (EApp (EVar "atNodes") (ERecordUpdate (EVar "g") ((fa "igraphNodes" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ERecordUpdate (EVar "n") ((fa "inodeMentions" (EApp (EApp (EApp (EApp (EVar "narrowMentions") (EVar "solved")) (EVar "facts")) (EVar "g")) (EFieldAccess (EVar "n") "inodeMentions"))) (fa "inodeRuns" (EApp (EApp (EVar "omMapValues") (EApp (EApp (EApp (EVar "narrowMentions") (EVar "solved")) (EVar "facts")) (EVar "g"))) (EFieldAccess (EVar "n") "inodeRuns"))))))) (EFieldAccess (EVar "g") "igraphNodes"))))))))
(DTypeSig true "narrowablePart" (TyFun (TyCon "InitGraph") (TyApp (TyCon "Option") (TyCon "InitGraph"))))
(DFunDef false "narrowablePart" ((PVar "g")) (EBlock (DoLet false false (PVar "values") (EApp (EVar "initialisedValues") (EVar "g"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "g") "igraphImplWords")) (ELit (LInt 0))) (EApp (EVar "isEmptyL") (EVar "values"))) (EVar "None") (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "reachedFrom") (EApp (EVar "adjacency") (EVar "g"))) (EVar "values")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoLet false true (PVar "narrows") (ELam ((PVar "m")) (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "m") "mentionSite")) (EApp (EVar "isSome") (EApp (EVar "storedUseOf") (EVar "m")))))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EDictApp "any") (EVar "narrows")) (EFieldAccess (EVar "n") "inodeMentions")))) (EVar "reached")) (EApp (EVar "Some") (ERecordUpdate (EVar "g") ((fa "igraphNodes" (EVar "reached"))))) (EVar "None"))))))))
(DTypeSig false "narrowMentions" (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "StoredFacts") (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "narrowMentions" ((PVar "solved") (PVar "facts") (PVar "g") (PVar "ms0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc"))) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "acc")) (EMatch (EFieldAccess (EVar "m") "mentionSite") (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EBinOp "::" (EVar "x") (EVar "a")))) (EVar "acc")) (EApp (EApp (EVar "unsolvedUses") (EVar "facts")) (EVar "m"))))) (arm (PCon "Some" (PVar "ev")) () (EBlock (DoLet false false (PTuple (PVar "run") (PVar "after")) (EApp (EApp (EVar "span") (EApp (EVar "madeAt") (EVar "ev"))) (EBinOp "::" (EVar "m") (EVar "rest")))) (DoExpr (EApp (EApp (EVar "go") (EVar "after")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EBinOp "::" (EVar "x") (EVar "a")))) (EVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "narrowRun") (EVar "solved")) (EVar "facts")) (EVar "g")) (EVar "ev")) (EVar "run"))))))))))) (EApp (EApp (EVar "go") (EVar "ms0")) (EListLit))))
(DTypeSig false "madeAt" (TyFun (TyCon "EvId") (TyFun (TyCon "InitMention") (TyCon "Bool"))))
(DFunDef false "madeAt" ((PCon "EvId" (PVar "mod") (PVar "n")) (PVar "m")) (EMatch (EFieldAccess (EVar "m") "mentionSite") (arm (PCon "Some" (PCon "EvId" (PVar "mod2") (PVar "n2"))) () (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "n2")) (EBinOp "==" (EVar "mod") (EVar "mod2")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "narrowRun" (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "StoredFacts") (TyFun (TyCon "InitGraph") (TyFun (TyCon "EvId") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "narrowRun" ((PVar "solved") (PVar "facts") (PVar "g") (PVar "ev") (PVar "run")) (EBlock (DoLet false false (PVar "routed") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "solved") (EVar "ev"))) (ELam ((PVar "routes")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "solvedRouteWords") (EVar "routes"))) (ELam ((PVar "words")) (EApp (EVar "Some") (ETuple (EVar "routes") (EVar "words")))))))) (DoExpr (EMatch (EVar "routed") (arm (PCon "None") () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unsolvedUses") (EVar "facts"))) (EVar "run"))) (arm (PCon "Some" (PTuple (PVar "routes") (PVar "ws"))) () (EBlock (DoLet false false (PVar "impls") (EApp (EApp (EVar "implsOfWords") (EFieldAccess (EVar "g") "igraphImplWords")) (EVar "ws"))) (DoLet false false (PVar "edges") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "narrowMention") (EFieldAccess (EVar "g") "igraphImplSets")) (EVar "impls"))) (EVar "run"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "storedUseOf")) (EVar "edges")) (arm (PList) () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unsolvedUses") (EVar "facts"))) (EVar "edges"))) (arm (PCons (PVar "use") PWild) () (EBlock (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EVar "usesByNode") (EVar "facts")) (EVar "g")) (EVar "use")) (EVar "routes"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EVar "solvedUses") (EVar "reads"))) (EVar "edges")))))))))))))
(DTypeSig false "storedUseOf" (TyFun (TyCon "InitMention") (TyApp (TyCon "Option") (TyCon "StoredUse"))))
(DFunDef false "storedUseOf" ((PVar "m")) (EMatch (ETuple (EFieldAccess (EVar "m") "mentionPosition") (EFieldAccess (EVar "m") "mentionUse")) (arm (PTuple (PCon "AtStore") (PCon "UseMethod" (PVar "def"))) () (EApp (EVar "Some") (EApp (EVar "StoredMethod") (EVar "def")))) (arm (PTuple (PCon "AtStore") (PCon "UseCallee" (PCon "Some" (PVar "owner")))) () (EApp (EVar "Some") (EApp (EApp (EVar "StoredOf") (EVar "owner")) (ELit (LString ""))))) (arm PWild () (EVar "None"))))
(DTypeSig false "usesByNode" (TyFun (TyCon "StoredFacts") (TyFun (TyCon "InitGraph") (TyFun (TyCon "StoredUse") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "InitPosition") (TyCon "InitUse")))))))))
(DFunDef false "usesByNode" ((PVar "facts") (PVar "g") (PVar "use") (PVar "routes")) (EBlock (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EApp (EVar "readsThrough") (EFieldAccess (EVar "facts") "sfTable")) (EFieldAccess (EVar "facts") "sfAdmits")) (EFieldAccess (EVar "facts") "sfDeclares")) (EVar "use")) (EVar "routes"))) (DoLet false true (PVar "nodes") (ELam ((PVar "w")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EFieldAccess (EVar "i") "limplName"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "w")) (EFieldAccess (EVar "g") "igraphImplWords")))))) (DoLet false false (PVar "stored") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "w") (PVar "def"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "n")) (EApp (EApp (EApp (EVar "addSteps") (EVar "n")) (EListLit (ETuple (EVar "AtStore") (EApp (EVar "UseMethod") (EVar "def"))))) (EVar "acc2")))) (EVar "acc")) (EApp (EVar "nodes") (EVar "w"))))) (EVar "omEmpty")) (EFieldAccess (EVar "reads") "drAt"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "w")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "n")) (EApp (EApp (EApp (EVar "addSteps") (EVar "n")) (EListLit (ETuple (EVar "AtDeref") (EVar "UseNothing")))) (EVar "acc2")))) (EVar "acc")) (EApp (EVar "nodes") (EVar "w"))))) (EVar "stored")) (EFieldAccess (EVar "reads") "drOutright")))))
(DTypeSig false "solvedUses" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "InitPosition") (TyCon "InitUse")))) (TyFun (TyCon "InitMention") (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "solvedUses" ((PVar "uses") (PVar "m")) (EMatch (EApp (EVar "storedUseOf") (EVar "m")) (arm (PCon "None") () (EListLit (EVar "m"))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "usesOf") (EVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "uses")))))))
(DTypeSig false "usesOf" (TyFun (TyCon "InitMention") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "InitPosition") (TyCon "InitUse"))) (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "usesOf" ((PVar "m") (PList)) (EListLit (ERecordUpdate (EVar "m") ((fa "mentionUse" (EVar "UseNothing"))))))
(DFunDef false "usesOf" ((PVar "m") (PVar "uses")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "pos") (PVar "use"))) (ERecordUpdate (EVar "m") ((fa "mentionPosition" (EVar "pos")) (fa "mentionUse" (EVar "use")))))) (EVar "uses")))
(DTypeSig false "unsolvedUses" (TyFun (TyCon "StoredFacts") (TyFun (TyCon "InitMention") (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "unsolvedUses" ((PVar "facts") (PVar "m")) (ELetGroup ((lgb "reading" (clause ((PVar "methods") (PVar "direct")) (EBlock (DoLet false false (PTuple (PVar "names") (PVar "outright")) (EApp (EApp (EApp (EVar "storedMethodReads") (EFieldAccess (EVar "facts") "sfTable")) (EFieldAccess (EVar "facts") "sfAdmits")) (EVar "methods"))) (DoLet false false (PVar "stored") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "AtStore") (EApp (EVar "UseMethod") (EVar "n"))))) (EVar "names"))) (DoExpr (EApp (EApp (EVar "usesOf") (EVar "m")) (EIf (EBinOp "||" (EVar "direct") (EVar "outright")) (EBinOp "::" (ETuple (EVar "AtDeref") (EVar "UseNothing")) (EVar "stored")) (EVar "stored")))))))) (EMatch (ETuple (EFieldAccess (EVar "m") "mentionPosition") (EFieldAccess (EVar "m") "mentionUse")) (arm (PTuple (PCon "AtStore") (PCon "UseMethod" (PVar "def"))) () (EApp (EApp (EVar "reading") (EListLit (EVar "def"))) (EVar "False"))) (arm (PTuple (PCon "AtStore") (PCon "UseCallee" (PCon "None"))) () (EApp (EApp (EVar "reading") (EListLit)) (EVar "True"))) (arm (PTuple (PCon "AtStore") (PCon "UseCallee" (PCon "Some" (PVar "owner")))) () (EMatch (EApp (EApp (EApp (EVar "storedRowOf") (EVar "owner")) (ELit (LString ""))) (EFieldAccess (EVar "facts") "sfTable")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "reading") (EFieldAccess (EVar "row") "srMethods")) (EFieldAccess (EVar "row") "srOutright"))) (arm (PCon "None") () (EApp (EApp (EVar "usesOf") (EVar "m")) (EListLit))))) (arm PWild () (EListLit (EVar "m"))))))
(DTypeSig false "implsOfWords" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LocalImpl"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "LocalImpl")))))
(DFunDef false "implsOfWords" ((PVar "words") (PVar "ws")) (EApp (EVar "M.values") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "i")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "i") "limplPlace")) (EVar "i")) (EVar "acc")))) (EMethodRef "empty")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "w")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "w")) (EVar "words"))))) (EVar "ws")))))
(DTypeSig false "narrowMention" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LocalImpl")) (TyFun (TyCon "InitMention") (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "narrowMention" ((PVar "sets") (PVar "impls") (PVar "m")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "sets")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ERecordUpdate (EVar "m") ((fa "mentionTarget" (EFieldAccess (EVar "i") "limplName")))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "i")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "m") "mentionTarget") (EVar "everyImpl")) (EBinOp "==" (EFieldAccess (EVar "m") "mentionTarget") (EFieldAccess (EVar "i") "limplSet"))))) (EVar "impls"))) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "filter") (ELam (PWild) (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EBinOp "==" (EFieldAccess (EVar "i") "limplName") (EFieldAccess (EVar "m") "mentionTarget")))) (EVar "impls")))) (EListLit (EVar "m"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "solvedRouteWords" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "solvedRouteWords" ((PVar "routes")) (ELetGroup ((lgb "unsolved" (clause ((PCon "RKey" PWild (PVar "word") PWild PWild)) (EApp (EVar "not") (EApp (EVar "isInstanceKey") (EVar "word")))) (clause ((PCon "RScalar" PWild)) (EVar "False")) (clause ((POr (PCon "RNone") (PCon "RDict" PWild) (PCon "RDictFwd" PWild) (PCon "RProj" PWild PWild))) (EVar "True")))) (EIf (EApp (EApp (EVar "anyRoute") (EVar "unsolved")) (EVar "routes")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "routeWords") (EVar "routes"))))))
(DTypeSig false "classify" (TyFun (TyCon "InitInputs") (TyFun (TyCon "RawNode") (TyCon "RawNode"))))
(DFunDef false "classify" ((PVar "inputs") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "FunctionNode")) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeArity") (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiConstrained")))) (ERecordUpdate (EVar "n") ((fa "rnodeKind" (EVar "ValueNode")))) (EVar "n")))
(DTypeSig false "walkNodes" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "List") (TyCon "InitNode"))))))))
(DFunDef false "walkNodes" ((PVar "w") (PVar "defaults") (PVar "k0") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc"))) (clause ((PVar "k") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EApp (EApp (EApp (EVar "walkNode") (EVar "w")) (EVar "defaults")) (ETuple (EVar "k") (EVar "n"))) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "k0")) (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "walkReached" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "RawNode")) (TyApp (TyCon "List") (TyCon "InitNode")))))))
(DFunDef false "walkReached" ((PVar "w") (PVar "defaults") (PVar "notInitialised") (PVar "raw")) (ELetGroup ((lgb "named" (clause () (EApp (EApp (EMethodRef "map") (ELam ((PVar "kn")) (ETuple (EFieldAccess (EApp (EVar "snd") (EVar "kn")) "rnodeName") (EVar "kn")))) (EApp (EVar "indexed") (EVar "raw"))))) (lgb "byName" (clause () (EApp (EApp (EApp (EMethodRef "fold") (EVar "addNamed")) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "named"))))) (lgb "addNamed" (clause ((PVar "acc") (PTuple (PVar "name") (PVar "kn"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "kn") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")))) (lgb "roots" (clause () (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") (PTuple PWild (PVar "n")))) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ValueNode")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "notInitialised")))))) (EVar "named")))) (lgb "go" (clause ((PList) PWild (PVar "walked")) (EApp (EVar "M.values") (EVar "walked"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen") (PVar "walked")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "walked")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "w") "iwImplSets")) (arm (PCon "Some" (PVar "impls")) () (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EVar "impls") (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EVar "walked"))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "nodes") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "walkNode") (EVar "w")) (EVar "defaults"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "byName"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EMethodRef "fold") (EVar "pushTargets")) (EVar "rest")) (EVar "nodes"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "n") "inodeOrder")) (EVar "n")) (EVar "acc")))) (EVar "walked")) (EVar "nodes"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "pushTargets" (clause ((PVar "work") (PVar "n")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EBinOp "::" (EFieldAccess (EVar "m") "mentionTarget") (EVar "acc")))) (EVar "work")) (EFieldAccess (EVar "n") "inodeMentions"))))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "roots"))) (EVar "omEmpty")) (EMethodRef "empty"))))
(DTypeSig false "walkNode" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RawClause"))) (TyFun (TyTuple (TyCon "Int") (TyCon "RawNode")) (TyCon "InitNode")))))
(DFunDef false "walkNode" ((PVar "w") (PVar "defaults") (PTuple (PVar "k") (PVar "n"))) (EBlock (DoLet false false (PVar "clauses") (EIf (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "rcName"))) (EFieldAccess (EVar "n") "rnodeBodies"))) (EVar "omEmpty"))) (DoLet false false (PVar "inherited") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "d") "rcName")) (EVar "defined"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "rnodeKey")) (EVar "defaults"))))) (DoExpr (EBinOp "++" (EFieldAccess (EVar "n") "rnodeBodies") (EVar "inherited")))) (EFieldAccess (EVar "n") "rnodeBodies"))) (DoExpr (ERecordCreate "InitNode" ((fa "inodeName" (EFieldAccess (EVar "n") "rnodeName")) (fa "inodeLabel" (EFieldAccess (EVar "n") "rnodeLabel")) (fa "inodeKind" (EFieldAccess (EVar "n") "rnodeKind")) (fa "inodeOrder" (EVar "k")) (fa "inodeLoc" (EFieldAccess (EVar "n") "rnodeLoc")) (fa "inodeMentions" (EApp (EVar "reverseL") (EApp (EApp (EVar "walkClauses") (EVar "w")) (EVar "clauses")))) (fa "inodeRuns" (EIf (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ValueNode")) (EVar "omEmpty") (EApp (EApp (EVar "runsOf") (EVar "w")) (EVar "clauses")))))))))
(DTypeSig false "walkClauses" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "List") (TyCon "RawClause")) (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "walkClauses" ((PVar "w") (PVar "clauses")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "CtxReturn")) (EApp (EApp (EVar "bindPats") (EFieldAccess (EVar "c") "rcParams")) (EVar "omEmpty"))) (EFieldAccess (EVar "c") "rcBody")) (EVar "acc")))) (EListLit)) (EVar "clauses")))
(DTypeSig false "runsOf" (TyFun (TyCon "InitWalk") (TyFun (TyApp (TyCon "List") (TyCon "RawClause")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "runsOf" ((PVar "w") (PVar "clauses")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EMatch (EApp (EApp (EVar "evaluatedMentions") (EVar "w")) (EFieldAccess (EVar "c") "rcBody")) (arm (PList) () (EVar "acc")) (arm (PVar "ms") () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "rcName")) (EVar "ms")) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "c") "rcParams")))) (EVar "clauses"))))
(DTypeSig false "evaluatedMentions" (TyFun (TyCon "InitWalk") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "InitMention")))))
(DFunDef false "evaluatedMentions" ((PVar "w") (PVar "body")) (ELetGroup ((lgb "evaluated" (clause ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "mentionPosition") (arm (PCon "AtDeref") () (EVar "True")) (arm (PCon "AtStore") () (EVar "True")) (arm (PCon "AtGuard") () (EVar "False")) (arm (PCon "AtDelay") () (EVar "False")))))) (EApp (EApp (EMethodRef "filter") (EVar "evaluated")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "CtxGuard")) (EVar "omEmpty")) (EVar "body")) (EListLit)))))
(DData Abstract "StoredDefs" () ((variant "StoredDefs" (ConNamed (field "sdsDefs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "InitMention"))))) (field "sdsImpls" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))) ())
(DTypeSig false "storesDefinition" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "storesDefinition" ((PVar "constrained")) (ELetGroup ((lgb "storesHere" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "storesHere") (EVar "d"))) (clause ((PCon "DFunDef" PWild (PVar "n") (PList) PWild PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "constrained"))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) () (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "constrained")) (EApp (EApp (EDictApp "any") (EVar "isNullaryClause")) (EVar "clauses"))))))) (EVar "binds"))) (clause ((PRec "DImpl" ((rf "implOrigin" PWild)) false)) (EVar "True")) (clause ((PRec "DInterface" ((rf "methods" None) (rf "ifaceOrigin" PWild)) false)) (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) () (EApp (EApp (EDictApp "any") (EVar "isNullaryClause")) (EVar "clauses"))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EVar "False"))))) (EVar "methods"))) (clause (PWild) (EVar "False")))) (EApp (EDictApp "any") (EVar "storesHere"))))
(DTypeSig true "storedDefsOf" (TyFun (TyCon "InitInputs") (TyCon "StoredDefs")))
(DFunDef false "storedDefsOf" ((PVar "inputs")) (ELetGroup ((lgb "addTop" (clause ((PVar "acc") (PVar "n")) (EIf (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "n") "rnodeArity")) (EVar "acc")))))) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "rawNodes") (EFieldAccess (EVar "inputs") "iiDecls"))) (DoLet false false (PVar "w") (ERecordCreate "InitWalk" ((fa "iwInputs" (EVar "inputs")) (fa "iwTop" (EApp (EApp (EApp (EMethodRef "fold") (EVar "addTop")) (EVar "omEmpty")) (EVar "raw"))) (fa "iwImplSets" (EVar "omEmpty")) (fa "iwSetOfKey" (EVar "omEmpty")) (fa "iwLocalMethods" (EApp (EApp (EVar "localMethodNames") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty"))) (fa "iwForImporters" (EVar "True"))))) (DoLet false true (PVar "defs") (ELam ((PVar "owner")) (ELam ((PVar "clauses")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "c") "rcParams")) (EListLit (ETuple (EVar "owner") (EFieldAccess (EVar "c") "rcName") (EApp (EApp (EVar "evaluatedMentions") (EVar "w")) (EFieldAccess (EVar "c") "rcBody")))) (EListLit)))) (EVar "clauses"))))) (DoLet false false (PVar "impls") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "==" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")))) (EVar "raw"))) (DoLet false false (PVar "bindings") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "n") "rnodeKind") (EVar "ImplNode")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "rnodeName")) (EFieldAccess (EVar "inputs") "iiConstrained"))))) (EVar "raw"))) (DoLet false false (PVar "written") (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "defs") (EApp (EApp (EVar "valueOwner") (EFieldAccess (EVar "inputs") "iiModule")) (EFieldAccess (EVar "n") "rnodeName"))) (EFieldAccess (EVar "n") "rnodeBodies")))) (EVar "bindings")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "defs") (EFieldAccess (EVar "n") "rnodeWord")) (EFieldAccess (EVar "n") "rnodeBodies")))) (EVar "impls"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "key") (PVar "clauses"))) (EApp (EApp (EVar "defs") (EApp (EVar "defaultOwner") (EVar "key"))) (EVar "clauses")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "localDefaults") (EFieldAccess (EVar "inputs") "iiDecls")) (EVar "omEmpty")))))) (DoExpr (ERecordCreate "StoredDefs" ((fa "sdsDefs" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild PWild (PVar "ms"))) (EApp (EVar "isNonEmptyL") (EVar "ms")))) (EVar "written"))) (fa "sdsImpls" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "rnodeWord") (EFieldAccess (EVar "n") "rnodeKey") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "rcName"))) (EFieldAccess (EVar "n") "rnodeBodies"))) (EVar "omEmpty"))))) (EVar "impls")))))))))
(DTypeSig true "storeRowsOf" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "StoredFacts") (TyFun (TyCon "StoredDefs") (TyCon "StoredTable"))))))
(DFunDef false "storeRowsOf" ((PVar "mid") (PVar "solved") (PVar "facts") (PVar "defs")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "owner") (PVar "method") (PVar "ms"))) (ERecordCreate "StoredDef" ((fa "sdOwner" (EVar "owner")) (fa "sdMethod" (EVar "method")) (fa "sdReads" (EApp (EApp (EMethodRef "map") (EApp (EVar "storedReadOf") (EVar "solved"))) (EVar "ms"))))))) (EFieldAccess (EVar "defs") "sdsDefs"))) (DoLet false false (PVar "defaults") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "d")) (EApp (EApp (EApp (EVar "addSteps") (EFieldAccess (EVar "d") "sdOwner")) (EListLit (EFieldAccess (EVar "d") "sdMethod"))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EBinOp "/=" (EFieldAccess (EVar "d") "sdMethod") (ELit (LString ""))))) (EVar "written")))) (DoLet false false (PVar "inherited") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "word") (PVar "key") (PVar "defined"))) (EBlock (DoLet false false (PVar "owner") (EApp (EVar "defaultOwner") (EVar "key"))) (DoLet false false (PVar "methods") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EVar "defaults"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "srMethod"))) (EApp (EApp (EVar "defaultRowsOf") (EVar "key")) (EFieldAccess (EVar "facts") "sfTable"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "defined")) (EVar "None") (EApp (EVar "Some") (ERecordCreate "StoredDef" ((fa "sdOwner" (EVar "word")) (fa "sdMethod" (EVar "m")) (fa "sdReads" (EListLit (ERecordCreate "StoredRead" ((fa "sdUse" (EApp (EApp (EVar "StoredOf") (EVar "owner")) (EVar "m"))) (fa "sdStored" (EVar "True")) (fa "sdRoutes" (EListLit (EVar "RNone"))))))))))))) (EApp (EVar "M.keys") (EVar "methods"))))))) (EFieldAccess (EVar "defs") "sdsImpls"))) (DoExpr (EMatch (EBinOp "++" (EVar "written") (EVar "inherited")) (arm (PList) () (EFieldAccess (EVar "facts") "sfTable")) (arm (PVar "all") () (EApp (EApp (EApp (EApp (EApp (EVar "storeModule") (EVar "mid")) (EFieldAccess (EVar "facts") "sfAdmits")) (EFieldAccess (EVar "facts") "sfDeclares")) (EDictApp "all")) (EFieldAccess (EVar "facts") "sfTable")))))))
(DTypeSig false "storedReadOf" (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "InitMention") (TyCon "StoredRead"))))
(DFunDef false "storedReadOf" ((PVar "solved") (PVar "m")) (EBlock (DoLet false false (PTuple (PVar "use") (PVar "stored")) (EMatch (ETuple (EFieldAccess (EVar "m") "mentionPosition") (EFieldAccess (EVar "m") "mentionUse")) (arm (PTuple (PCon "AtStore") (PCon "UseMethod" (PVar "def"))) () (ETuple (EApp (EVar "StoredMethod") (EVar "def")) (EVar "True"))) (arm (PTuple (PCon "AtStore") (PCon "UseCallee" (PCon "Some" (PVar "owner")))) () (ETuple (EApp (EApp (EVar "StoredOf") (EVar "owner")) (ELit (LString ""))) (EVar "True"))) (arm PWild () (ETuple (EApp (EVar "StoredMethod") (ELit (LString ""))) (EVar "False"))))) (DoExpr (ERecordCreate "StoredRead" ((fa "sdUse" (EVar "use")) (fa "sdStored" (EVar "stored")) (fa "sdRoutes" (EApp (EApp (EVar "optionOr") (EListLit (EVar "RNone"))) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "m") "mentionSite")) (ELam ((PVar "ev")) (EApp (EVar "solved") (EVar "ev")))))))))))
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
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PCon "OpPlace" PWild (PVar "ev"))) (PVar "acc")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "l")) (EVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "siteOf") (EVar "ev"))) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiBinopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "l")) (EVar "acc"))))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EUnOp" (PVar "op") (PVar "x") (PCon "OpPlace" PWild (PVar "ev"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "siteOf") (EVar "ev"))) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiUnopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "x")) (EVar "acc"))))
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
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERecordCreate" PWild PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EApp (EVar "componentCtx") (EVar "ctx"))) (EVar "bound")) (EVar "fs")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "fromEntries"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "kv")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EApp (EVar "snd") (EVar "kv"))) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EApp (EVar "fst") (EVar "kv"))) (EVar "acc2"))))) (EVar "acc")) (EVar "kvs"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sugarMethodRef") (EVar "w")) (EVar "ctx")) (ELit (LString "fromEntries"))) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EAsPat" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "es")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodRef" (PVar "n")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "None")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictApp" (PVar "n")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dictRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "None")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarAt" (PVar "n") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERef" (PVar "n") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodAt" (PVar "m") PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "m")) (EApp (EVar "siteOf") (EVar "ev"))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictAt" (PVar "n") PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dictRef") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EApp (EVar "siteOf") (EVar "ev"))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ELoc" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDoOrigin" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e0")) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") PWild (PCon "ENumLit" PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "siteOf") (EVar "ev"))) (EApp (EVar "Some") (ELit (LString "fromInt")))) (EVar "acc")))
(DFunDef false "walk" ((PVar "w") (PVar "ctx") PWild (PCon "EWideLit" PWild PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EApp (EVar "siteOf") (EVar "ev"))) (EApp (EVar "Some") (ELit (LString "fromInt")))) (EVar "acc")))
(DTypeSig false "siteOf" (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyCon "EvId"))))
(DFunDef false "siteOf" ((PVar "ev")) (EIf (EApp (EVar "isUnminted") (EVar "ev")) (EVar "None") (EApp (EVar "Some") (EVar "ev"))))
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
(DFunDef false "walkStmts" ((PVar "w") (PVar "ctx") (PVar "bound0") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EVar "acc")) (clause ((PVar "bound") (PList (PCon "DoExpr" (PVar "e"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "e")) (EVar "acc"))) (clause ((PVar "bound") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))) (clause ((PVar "bound") (PCons (PCon "DoLet" PWild (PVar "r") (PVar "p") (PVar "e") PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "after")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e")) (EVar "acc")))))) (clause ((PVar "bound") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "bound"))) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "walkSection" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Section") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecBare" (PVar "op") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EVar "acc")))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecRight" (PVar "op") (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DFunDef false "walkSection" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "SecLeft" (PVar "e") (PVar "op") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "sectionOp") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "sectionOp" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "sectionOp" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "op") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "nameRef") (EVar "w")) (EApp (EVar "evalCtx") (EVar "ctx"))) (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EVar "None")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiBinopMethod") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EVar "operatorRef") (EVar "w")) (EVar "ctx")) (EVar "None")) (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiUnopMethod") (EVar "op"))) (EVar "acc")))))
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
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "ERef" (PVar "n") PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EVarAt" (PVar "n") PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EDictAt" (PVar "n") PWild PWild) (PVar "nargs")) (EApp (EApp (EApp (EApp (EApp (EVar "nameShape") (EVar "w")) (EVar "ctx")) (EVar "bound")) (EVar "n")) (EVar "nargs")))
(DFunDef false "appShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PCon "EMethodAt" (PVar "m") PWild PWild) PWild) (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EApp (EApp (EApp (EVar "isPreludeDefer") (EVar "w")) (EVar "bound")) (EVar "m"))) (EVar "ShapeDefer") (EVar "ShapeCall")))
(DFunDef false "appShape" (PWild PWild PWild PWild PWild) (EVar "ShapeCall"))
(DTypeSig false "nameShape" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "AppShape")))))))
(DFunDef false "nameShape" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "nargs")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "ShapeCall") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (arm (PCon "Some" (PVar "arity")) () (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EBinOp "<" (EVar "nargs") (EVar "arity"))) (EVar "ShapePartial") (EVar "ShapeCall"))) (arm (PCon "None") () (EIf (EApp (EVar "isCtorName") (EVar "n")) (EVar "ShapeCtor") (EIf (EBinOp "&&" (EApp (EVar "isGuarded") (EVar "ctx")) (EApp (EApp (EApp (EVar "isPreludeDefer") (EVar "w")) (EVar "bound")) (EVar "n"))) (EVar "ShapeDefer") (EVar "ShapeCall"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DFunDef false "mention" ((PVar "t") (PVar "k") (PVar "p")) (ERecordCreate "InitMention" ((fa "mentionTarget" (EVar "t")) (fa "mentionKind" (EVar "k")) (fa "mentionPosition" (EVar "p")) (fa "mentionSite" (EVar "None")) (fa "mentionUse" (EVar "UseTarget")))))
(DTypeSig false "nameRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "nameRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "acc") (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (EApp (EApp (EApp (EApp (EApp (EVar "topRef") (EVar "w")) (EVar "ctx")) (EVar "n")) (EVar "None")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "viaMethod") (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "n")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (ERecordUpdate (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EVar "pos")) (EVar "None")) ((fa "mentionUse" (EApp (EVar "UseMethod") (EApp (EApp (EVar "methodOf") (EVar "w")) (EVar "n"))))))) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))) (DoExpr (EVar "viaMethod"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "topRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "EvId")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "topRef" ((PVar "w") (PVar "ctx") (PVar "n") (PVar "site") (PVar "acc")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "w") "iwForImporters")) (EBinOp "::" (EApp (EApp (EApp (EVar "mention") (EVar "n")) (EVar "ByName")) (EApp (EVar "namePos") (EVar "ctx"))) (EVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiConstrained")) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "valueOwner") (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiModule")) (EVar "n"))) (DoExpr (EBinOp "::" (ERecordUpdate (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EApp (EVar "namePos") (EVar "ctx"))) (EVar "site")) ((fa "mentionUse" (EApp (EVar "UseCallee") (EApp (EVar "Some") (EVar "owner")))))) (EVar "acc")))) (EIf (EVar "otherwise") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "dictRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "EvId")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))))
(DFunDef false "dictRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "n") (PVar "site") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EVar "acc") (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "w") "iwTop")) (EApp (EApp (EApp (EApp (EApp (EVar "topRef") (EVar "w")) (EVar "ctx")) (EVar "n")) (EVar "site")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "proto") (EMatch (EVar "pos") (arm (PCon "AtStore") () (ERecordUpdate (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EVar "pos")) (EVar "site")) ((fa "mentionUse" (EApp (EVar "UseCallee") (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiCalleeOwner") (EVar "n"))))))) (arm PWild () (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EVar "pos")) (EVar "site"))))) (DoLet false false (PVar "viaDict") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiCalleeIfaces")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "proto")) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "proto")) (EVar "acc"))))) (DoExpr (EVar "viaDict"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "methodRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "EvId")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))))
(DFunDef false "methodRef" ((PVar "w") (PVar "ctx") (PVar "bound") (PVar "m") (PVar "site") (PVar "acc")) (EBlock (DoLet false false (PVar "pos") (EApp (EVar "namePos") (EVar "ctx"))) (DoLet false false (PVar "asName") (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EVar "w") "iwTop")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "bound")))) (EApp (EApp (EApp (EApp (EApp (EVar "topRef") (EVar "w")) (EVar "ctx")) (EVar "m")) (EVar "None")) (EVar "acc")) (EVar "acc"))) (DoLet false false (PVar "proto") (ERecordUpdate (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EVar "pos")) (EVar "site")) ((fa "mentionUse" (EApp (EVar "UseMethod") (EApp (EApp (EVar "methodOf") (EVar "w")) (EVar "m"))))))) (DoExpr (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "proto")) (EVar "keys")) (EVar "asName"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "proto")) (EVar "asName")))))))
(DTypeSig false "sugarMethodRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "sugarMethodRef" ((PVar "w") (PVar "ctx") (PVar "m") (PVar "acc")) (EBlock (DoLet false false (PVar "proto") (EApp (EApp (EApp (EVar "prototype") (EVar "ByDispatch")) (EApp (EVar "namePos") (EApp (EVar "evalCtx") (EVar "ctx")))) (EVar "None"))) (DoExpr (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EVar "proto")) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "proto")) (EVar "acc")))))))
(DTypeSig false "operatorRef" (TyFun (TyCon "InitWalk") (TyFun (TyCon "WalkCtx") (TyFun (TyApp (TyCon "Option") (TyCon "EvId")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))))
(DFunDef false "operatorRef" (PWild PWild PWild (PCon "None") (PVar "acc")) (EVar "acc"))
(DFunDef false "operatorRef" ((PVar "w") (PVar "ctx") (PVar "site") (PCon "Some" (PVar "m")) (PVar "acc")) (EMatch (EApp (EApp (EVar "methodKeys") (EVar "w")) (EVar "m")) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EVar "dispatchTo") (EVar "w")) (EApp (EApp (EApp (EVar "prototype") (EVar "ByOperator")) (EApp (EVar "namePos") (EApp (EVar "evalCtx") (EVar "ctx")))) (EVar "site"))) (EVar "keys")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "methodOf" (TyFun (TyCon "InitWalk") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodOf" ((PVar "w") (PVar "n")) (EApp (EVar "lastSegment") (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiMethodOrigin") (EVar "n"))))
(DTypeSig false "methodKeys" (TyFun (TyCon "InitWalk") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "methodKeys" ((PVar "w") (PVar "n")) (EBlock (DoLet false false (PVar "table") (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiMethodIfaces")) (DoLet false false (PVar "bare") (EApp (EVar "bareSpelling") (EApp (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiMethodOrigin") (EVar "n")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "bare")) (EVar "table")) (arm (PCon "Some" (PVar "keys")) () (EApp (EVar "Some") (EVar "keys"))) (arm (PCon "None") () (EMatch (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "bare"))) (arm (PCon "Some" (PVar "seg")) ((GBool (EBinOp "/=" (EVar "seg") (EVar "bare")))) (EApp (EApp (EVar "omLookup") (EVar "seg")) (EVar "table"))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "prototype" (TyFun (TyCon "InitEdgeKind") (TyFun (TyCon "InitPosition") (TyFun (TyApp (TyCon "Option") (TyCon "EvId")) (TyCon "InitMention")))))
(DFunDef false "prototype" ((PVar "kind") (PVar "pos") (PVar "site")) (ERecordCreate "InitMention" ((fa "mentionTarget" (ELit (LString ""))) (fa "mentionKind" (EVar "kind")) (fa "mentionPosition" (EVar "pos")) (fa "mentionSite" (EVar "site")) (fa "mentionUse" (EVar "UseNothing")))))
(DTypeSig false "dispatchTo" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitMention") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "dispatchTo" ((PVar "w") (PVar "proto") (PVar "keys") (PVar "acc")) (EIf (EFieldAccess (EVar "w") "iwForImporters") (EBinOp "::" (EVar "proto") (EVar "acc")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "w") "iwImplSets")) (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "key")) (EApp (EApp (EApp (EApp (EVar "dispatchKey") (EVar "w")) (EVar "proto")) (EVar "key")) (EVar "acc2")))) (EVar "acc")) (EVar "keys")))))
(DTypeSig false "knownIface" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "knownIface" ((PLit (LString ""))) (EVar "None"))
(DFunDef false "knownIface" ((PVar "key")) (EApp (EVar "Some") (EVar "key")))
(DTypeSig false "dispatchKey" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitMention") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "dispatchKey" ((PVar "w") (PVar "proto") (PVar "key") (PVar "acc")) (EMatch (EApp (EVar "knownIface") (EVar "key")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "proto")) (EVar "acc"))) (arm (PCon "Some" (PVar "own")) () (EBlock (DoLet false false (PVar "closure") (EApp (EApp (EVar "optionOr") (EListLit (EVar "own"))) (EApp (EApp (EVar "omLookup") (EVar "own")) (EFieldAccess (EFieldAccess (EVar "w") "iwInputs") "iiDispatchClosure")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "k")) (EMatch (EApp (EVar "knownIface") (EVar "k")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "toEvery") (EVar "w")) (EVar "proto")) (EVar "acc2"))) (arm (PCon "Some" (PVar "other")) () (EApp (EApp (EApp (EApp (EVar "toSet") (EVar "w")) (EIf (EBinOp "==" (EVar "other") (EVar "own")) (EVar "proto") (ERecordUpdate (EVar "proto") ((fa "mentionKind" (EVar "ByClosure")))))) (EVar "other")) (EVar "acc2")))))) (EApp (EApp (EApp (EApp (EVar "toSet") (EVar "w")) (EVar "proto")) (ELit (LString ""))) (EVar "acc"))) (EVar "closure")))))))
(DTypeSig false "toEvery" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitMention") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention"))))))
(DFunDef false "toEvery" ((PVar "w") (PVar "proto") (PVar "acc")) (EIf (EFieldAccess (EVar "w") "iwForImporters") (EBinOp "::" (EVar "proto") (EVar "acc")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "w") "iwImplSets")) (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EBinOp "::" (ERecordUpdate (EVar "proto") ((fa "mentionTarget" (EVar "everyImpl")))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "toSet" (TyFun (TyCon "InitWalk") (TyFun (TyCon "InitMention") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "InitMention")) (TyApp (TyCon "List") (TyCon "InitMention")))))))
(DFunDef false "toSet" ((PVar "w") (PVar "proto") (PVar "key") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "w") "iwSetOfKey")) (arm (PCon "Some" (PVar "set")) () (EBinOp "::" (ERecordUpdate (EVar "proto") ((fa "mentionTarget" (EVar "set")))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "bindPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPats" ((PVar "ps") (PVar "bound")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "patBoundNames")) (EVar "ps"))) (EVar "bound")))
(DTypeSig false "bindPat" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindPat" ((PVar "p") (PVar "bound")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBoundNames") (EVar "p"))) (EVar "bound")))
(DTypeSig true "initOrder" (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "initOrder" ((PVar "g0")) (EBlock (DoLet false false (PVar "g") (EApp (EVar "atNodes") (EVar "g0"))) (DoExpr (EApp (EApp (EApp (EVar "orderOf") (EVar "None")) (EApp (EVar "initialisedValues") (EVar "g"))) (EVar "g")))))
(DTypeSig false "orderOf" (TyFun (TyApp (TyCon "Option") (TyCon "MayReach")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "orderOf" (PWild (PList) PWild) (EListLit))
(DFunDef false "orderOf" (PWild (PList (PVar "v")) PWild) (EListLit (EFieldAccess (EVar "v") "inodeName")))
(DFunDef false "orderOf" ((PVar "shared") (PVar "values") (PVar "g")) (EBlock (DoLet false false (PVar "adj") (EMatch (EVar "shared") (arm (PCon "Some" (PVar "r")) () (EFieldAccess (EVar "r") "mrAdj")) (arm (PCon "None") () (EApp (EVar "adjacency") (EVar "g"))))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "reachedFrom") (EVar "adj")) (EVar "values")) (EFieldAccess (EVar "g") "igraphNodes"))) (DoLet false false (PVar "compOf") (EMatch (EVar "shared") (arm (PCon "Some" (PVar "r")) () (EFieldAccess (EVar "r") "mrComp")) (arm (PCon "None") () (EFieldAccess (EApp (EApp (EVar "mayReachOver") (EVar "adj")) (EVar "reached")) "mrComp")))) (DoExpr (EApp (EApp (EApp (EVar "orderOver") (EVar "compOf")) (EVar "reached")) (EVar "g")))))
(DTypeSig false "orderOver" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyCon "InitGraph") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "orderOver" ((PVar "compOf") (PVar "nodes") (PVar "g")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EApp (EVar "componentMembers") (EVar "compOf")) (EApp (EVar "reverseL") (EVar "nodes"))) (EMethodRef "empty"))) (DoLet false false (PVar "deps") (EApp (EApp (EApp (EVar "componentDeps") (EVar "compOf")) (EVar "nodes")) (EMethodRef "empty"))) (DoLet false false (PVar "indegree") (EApp (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "ds")) (EApp (EVar "M.size") (EVar "ds")))) (EVar "deps"))) (DoLet false false (PVar "dependents") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "s") (PVar "ds") (PVar "acc")) (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "d") PWild (PVar "acc2")) (EApp (EApp (EApp (EVar "M.insert") (EVar "d")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "acc2"))))) (EVar "acc2")))) (EVar "acc")) (EVar "ds")))) (EMethodRef "empty")) (EVar "deps"))) (DoLet false false (PVar "ready") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "s") (PVar "ms") (PVar "acc")) (EIf (EBinOp "==" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "indegree"))) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "M.insert") (EApp (EApp (EVar "turnOf") (EVar "g")) (EVar "ms"))) (EVar "s")) (EVar "acc")) (EVar "acc")))) (EMethodRef "empty")) (EVar "members"))) (DoExpr (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kahn") (EVar "g")) (EVar "members")) (EVar "dependents")) (EVar "indegree")) (EVar "ready")) (EListLit))))))
(DTypeSig false "reachedFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyApp (TyCon "List") (TyCon "InitNode"))))))
(DFunDef false "reachedFrom" ((PVar "adj") (PVar "roots") (PVar "nodes")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "reachSet") (EVar "adj")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "inodeName"))) (EVar "roots")))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "inodeName")) (EVar "seen")))) (EVar "nodes")))))
(DTypeSig false "reachSet" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "reachSet" ((PVar "adj") (PVar "roots")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EApp (EApp (EVar "closureFrom") (EVar "adj")) (EVar "roots")) (EVar "omEmpty")) (EListLit))) (EVar "omEmpty")))
(DData Private "MayReach" () ((variant "MayReach" (ConNamed (field "mrAdj" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "mrComp" (TyApp (TyCon "OrdMap") (TyCon "Int")))))) ())
(DTypeSig false "mayReach" (TyFun (TyCon "InitGraph") (TyCon "MayReach")))
(DFunDef false "mayReach" ((PVar "g")) (EApp (EApp (EVar "mayReachOver") (EApp (EVar "adjacency") (EVar "g"))) (EFieldAccess (EVar "g") "igraphNodes")))
(DTypeSig false "adjacency" (TyFun (TyCon "InitGraph") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "adjacency" ((PVar "g")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "inodeName") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mentionTarget"))) (EFieldAccess (EVar "n") "inodeMentions"))))) (EFieldAccess (EVar "g") "igraphNodes"))) (EFieldAccess (EVar "g") "igraphImplSets")))
(DTypeSig false "mayReachOver" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyCon "MayReach"))))
(DFunDef false "mayReachOver" ((PVar "adj") (PVar "nodes")) (ERecordCreate "MayReach" ((fa "mrAdj" (EVar "adj")) (fa "mrComp" (EApp (EApp (EApp (EVar "componentIndex") (EApp (EApp (EVar "tarjanSCCs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "inodeName"))) (EVar "nodes"))) (EVar "adj"))) (ELit (LInt 0))) (EVar "omEmpty"))))))
(DTypeSig false "componentIndex" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "componentIndex" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "componentIndex" ((PCons (PVar "c") (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "componentIndex") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "i")) (EVar "a")))) (EVar "acc")) (EVar "c"))))
(DTypeSig false "componentMembers" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode")))))))
(DFunDef false "componentMembers" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "componentMembers" ((PVar "compOf") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EVar "compOf")))) (DoExpr (EApp (EApp (EApp (EVar "componentMembers") (EVar "compOf")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "c")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "c")) (EVar "acc"))))) (EVar "acc"))))))
(DTypeSig false "componentDeps" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "componentDeps" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "componentDeps" ((PVar "compOf") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "n") "inodeName")) (EVar "compOf")))) (DoLet false false (PVar "mine") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "s") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "mentionTarget")) (EVar "compOf")) (arm (PCon "Some" (PVar "d")) () (EIf (EBinOp "==" (EVar "d") (EVar "c")) (EVar "s") (EApp (EApp (EApp (EVar "M.insert") (EVar "d")) (ELit LUnit)) (EVar "s")))) (arm (PCon "None") () (EVar "s"))))) (EApp (EApp (EVar "optionOr") (EMethodRef "empty")) (EApp (EApp (EVar "M.get") (EVar "c")) (EVar "acc")))) (EFieldAccess (EVar "n") "inodeMentions"))) (DoExpr (EApp (EApp (EApp (EVar "componentDeps") (EVar "compOf")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "c")) (EVar "mine")) (EVar "acc"))))))
(DTypeSig false "turnOf" (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyCon "List") (TyCon "InitNode")) (TyCon "Int"))))
(DFunDef false "turnOf" ((PVar "g") (PVar "ms")) (EMatch (EApp (EApp (EDictApp "find") (EApp (EVar "isInitialised") (EVar "g"))) (EVar "ms")) (arm (PCon "Some" (PVar "v")) () (EFieldAccess (EVar "v") "inodeOrder")) (arm (PCon "None") () (EMatch (EVar "ms") (arm (PCons (PVar "n") PWild) () (EBinOp "-" (EUnOp "-" (ELit (LInt 1))) (EFieldAccess (EVar "n") "inodeOrder"))) (arm (PList) () (EUnOp "-" (ELit (LInt 1))))))))
(DTypeSig false "isInitialised" (TyFun (TyCon "InitGraph") (TyFun (TyCon "InitNode") (TyCon "Bool"))))
(DFunDef false "isInitialised" ((PVar "g") (PVar "n")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "inodeKind") (EVar "ValueNode")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "n") "inodeName")) (EFieldAccess (EVar "g") "igraphNotInitialised")))))
(DTypeSig false "kahn" (TyFun (TyCon "InitGraph") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "InitNode"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "kahn" ((PVar "g") (PVar "members") (PVar "dependents") (PVar "indegree0") (PVar "ready0") (PVar "out0")) (ELetGroup ((lgb "go" (clause ((PVar "indegree") (PVar "ready") (PVar "out")) (EMatch (EApp (EVar "M.minView") (EVar "ready")) (arm (PCon "None") () (EVar "out")) (arm (PCon "Some" (PTuple PWild (PVar "s") (PVar "rest"))) () (EBlock (DoLet false false (PVar "ms") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "members")))) (DoLet false false (PVar "out2") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EIf (EApp (EApp (EVar "isInitialised") (EVar "g")) (EVar "n")) (EBinOp "::" (EFieldAccess (EVar "n") "inodeName") (EVar "acc")) (EVar "acc")))) (EVar "out")) (EVar "ms"))) (DoLet false false (PTuple (PVar "indegree2") (PVar "ready2")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "st") (PVar "d")) (EMatch (EVar "st") (arm (PTuple (PVar "deg") (PVar "rdy")) () (EBlock (DoLet false false (PVar "left") (EBinOp "-" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "deg"))) (ELit (LInt 1)))) (DoLet false false (PVar "deg2") (EApp (EApp (EApp (EVar "M.insert") (EVar "d")) (EVar "left")) (EVar "deg"))) (DoExpr (EIf (EBinOp "==" (EVar "left") (ELit (LInt 0))) (ETuple (EVar "deg2") (EApp (EApp (EApp (EVar "M.insert") (EApp (EApp (EVar "turnOf") (EVar "g")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "members"))))) (EVar "d")) (EVar "rdy"))) (ETuple (EVar "deg2") (EVar "rdy"))))))))) (ETuple (EVar "indegree") (EVar "rest"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "s")) (EVar "dependents"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "indegree2")) (EVar "ready2")) (EVar "out2"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "indegree0")) (EVar "ready0")) (EVar "out0"))))
