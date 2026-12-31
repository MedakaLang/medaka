# META
source_lines=1797
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{
  Addr(..), BinderId, Lit(..), Pat(..), noBinderId, noDeclLoc
}
import ir.constructor_facts.{
  ConstructorFacts,
  declaredCtorArity,
  planConstructors,
}
import ir.core_ir.{
  CallMode(..),
  CallSite(..),
  CArm(..),
  CBind(..),
  CClause(..),
  CExpr(..),
  CHead(..),
  CProgram(..),
  CStmt(..),
  CTBranch(..),
  CTree(..),
  entryMethod,
  entryParts,
  litRuntimeType,
}
import ir.core_walk.{
  armBinders,
  bindPats,
  foldExpr,
  freeNames,
  foldKids,
  isLambda,
  mapBodies,
  patBinders,
  readName,
  rewriteExprScoped,
  rewriteProgram,
  stmtBinders,
  stmtExpr,
}
import ir.core_opt_held.{
  Held(..),
  Store,
  assigns,
  assignsTo,
  bodyOf,
  decidedIn,
  decidesOn,
  freeIn,
  freeKeys,
  heldAt,
  holdAll,
  mentions,
  newStore,
  noStore,
  opened,
  readCount,
  readsKeyOf,
  readsFree,
  readsName,
  renameInto,
  rewriteInto,
  sizeOf,
  touches,
  walkHeld,
  withHeld,
}
import list.{findMap, get, group, indexed, mapWithIndex, sort, zipWith}
import map.{Map, delete, empty, entries, insert, keys, union}
import map as M
import support.ordmap.{
  OrdMap,
  omEmpty,
  omDelete,
  omFromNames,
  omFromPairs,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
  omSize,
}
import support.scc.{tarjanSCCs}
import support.symbol_encoding.{encodePair}
import support.util.{preludeModuleId, reverseL}
import types.runtime_types.{BinderRow(..), BinderTypeTable, binderRowIn}
-- Core IR simplification: the local rewrites GHC's simplifier makes that
-- duplicate no work, and drop and reorder no evaluation of anything but an atom
-- or a value.
--
-- - (R1) a non-recursive `let` of one variable to an atom is substituted into
--   its continuation and dropped, as GHC's simplifier does for a trivial
--   right-hand side;
-- - (R2) a comparison of two `Int` literals folds to a `Bool` literal;
-- - (R3) an `if` on a `Bool` literal, or on the lowered constructor
--   `True`/`False`, becomes the branch it takes;
-- - (R4) a non-recursive `let` of a tuple of variables and wildcards to a tuple
--   becomes one `let` per component, as GHC's case-of-known-constructor does;
-- - (R5) a `match` on a saturated constructor application, or a nullary
--   constructor, becomes the arm its decision tree selects, the fields bound by
--   one `let` each in order, when that arm binds them by variables and wildcards
--   alone;
-- - (R6) an application of a lambda to exactly its parameters' count of
--   arguments becomes the block that binds each parameter, a variable or a
--   wildcard, to its argument by one `let` in order and ends in the lambda's
--   body; a non-recursive `let` of a lambda is reduced the same way at its one
--   read, when that read is the head of such an application, and dropped.  A
--   lambda read once elsewhere, outside every lambda and local function, is
--   substituted at that read, as GHC's simplifier substitutes a binder that
--   occurs once and not inside a lambda: it is a value, so building it later
--   changes nothing, and it is still built at most once;
-- - (R7) a `match` on an `if`, a `match` or a block whose every result is such a
--   constructor, or a top-level value R8 reads through, is pushed into those
--   results, each becoming the arm it selects, when no selected arm reads a name
--   bound on the way to its result and every arm selected more than once is
--   small enough to copy (GHC's case-of-case with dupable alternatives; a larger
--   arm would need a join point).  A `let` of such an `if` that the `match` then
--   reads is not rewritten: only the `if` written as the scrutinee is;
-- - (R8) a `match` on a name that a non-recursive `let`, or a top-level value,
--   binds to a saturated constructor application becomes the arm its decision
--   tree selects, with the fields read through the binding, as GHC's
--   exprIsConApp_maybe reads an unfolding: a variable or a literal field is
--   bound by a `let`, a lambda field is reduced by R6 at the arm's one
--   application of it, and an arm that reads any other field keeps the
--   decision.  A top-level value that may reach itself is not read through
--   (`valueTable`).  A `let` whose last read R8 removes is dropped when its
--   right-hand side is a value: a lambda, an atom, or a constructor applied to
--   values;
-- - (R9) an arm that rebuilds the constructor it matched from its own fields,
--   in order and unchanged, returns the scrutinee instead, as GHC's case
--   binder does: the scrutinee is a name, or is bound to one by a `let`
--   before the `match`, and the arm's fields become wildcards.  An arm whose
--   body an or-pattern alternative shares is kept, since the alternative's
--   scrutinee has another constructor.  Only the arm's own pattern reaches the
--   body, so the value is the one the arm would build, field for field: only
--   a type argument no field carries can differ, and no engine represents
--   one.  R9 runs once, over the whole program after the other rules settle,
--   and not in `simplifyExpr`: an arm it rewrites no longer ends in a
--   constructor, which R7 reads;
-- - (R10) a non-recursive `let` of a variable followed at once by a `match` on
--   that variable, whose arms do not read it, becomes the `match` on the `let`'s
--   right-hand side, which R5 and R7 then read, as GHC inlines a binding used
--   once.  The value is computed at the same point, once.
--
-- Work duplication.  A bound value is substituted only where it is consumed on
-- the spot.  A lambda lands only as the head of an application R6 reduces in the
-- same step, so no closure is allocated where it lands, under a lambda or not.
-- A constructor application is never substituted: a field that is not an atom
-- was evaluated where the value was bound, and an arm may not evaluate it again.
-- A lambda moves when that application is its binding's one read, and the
-- binding is then dropped.  A lambda that the binding keeps for other reads (a
-- top-level value's, or a local read more than once) is copied only when it has
-- at most `copyBudget` nodes: the copy duplicates code, not an allocation.  An
-- arm R7 copies lands on paths of which exactly one runs.  A recursive `let` is
-- neither substituted nor read through.
--
-- The rules run to a fixpoint, bounded at `maxRounds` rounds.  Arithmetic is not
-- folded: a fixed-width wrap and an `Int` overflow are obligations of the
-- engine, not of this pass.

-- How many rounds the rules get; each round is one bottom-up rewrite.
maxRounds : Int
maxRounds = 4

-- The node count of a lambda R8 may copy into an arm while its binding stays,
-- and of the extra copies of an arm R7 may make.
copyBudget : Int
copyBudget = 48

-- What the rules read: [binders] is the binder table of the program's facts
-- (`pfBinders`), with none no literal is substituted; [ctors] answers a
-- constructor's declared arity; [values] holds the top-level values R8 reads
-- through (`valueTable`).  A top-level name is read through only where no
-- enclosing binder rebinds it, so a walk over a fragment takes the fragment's
-- enclosing scope (`simplifyExpr`), or takes no values.  [store] has the held
-- terms of the expression at hand (`core_opt_held`).
public export data SimplifyFacts = SimplifyFacts {
  binders : Option BinderTypeTable,
  ctors : ConstructorFacts,
  values : OrdMap Bound,
  store : Store,
}

-- A value R8 reads through its binding: its constructor and each field.
data Bound = Bound String (List FieldRead)

-- How an arm may read one field of a bound value.
data FieldRead =
  -- a variable or a literal, bound by a `let` in the arm
  | ReadAtom CExpr
  -- a lambda, reduced at the arm's one application of it, when the flag allows
  -- it to land there
  | ReadLam CExpr Bool
  -- anything else, which the arm may not read
  | ReadNone

-- [prog] simplified; [table] is the binder table of the program's facts.
export
simplifyProgram : Option BinderTypeTable -> CProgram -> CProgram
simplifyProgram table prog =
  let facts = programFacts table prog
  rewriteProgram
    (sameScrutinee facts.ctors)
    (mapBodies (simplifyBody facts) prog)

-- A whole body simplified, a large one with its parts held.
simplifyBody : SimplifyFacts -> OrdMap Unit -> CExpr -> CExpr
simplifyBody facts scope body = withHeld facts.store body (_ =>
  simplifyExpr facts scope (holdAll facts.store body))

-- The facts the rules read about [prog]: its constructors and its top-level
-- values.
export
programFacts : Option BinderTypeTable -> CProgram -> SimplifyFacts
programFacts table prog =
  let ctors = planConstructors prog
  let values = valueTable ctors prog
  let fixed x = omHasKey x values || x == coreOtherwise
  SimplifyFacts table ctors values (newStore ctors fixed)

-- [e] simplified, for a pass that instantiates a body and wants it settled.
-- [scope] holds the binders that enclose [e]: a top-level value is read through
-- only where none of them rebinds its name.
export
simplifyExpr : SimplifyFacts -> OrdMap Unit -> CExpr -> CExpr
simplifyExpr facts scope e =
  settle (fires => rewriteExprScoped (step facts fires) scope) maxRounds e

-- Each top-level value with no parameters whose body is a saturated
-- constructor application, `CStatic` or not, by name, unless it may reach
-- itself.  A lambda field may be copied when it is within `copyBudget`.
--
-- The initialisation order holds a value after what it may reach unless both
-- are on one cycle.  Once every read of a value on a cycle is replaced by its
-- fields, nothing on the cycle reaches the value, and the order would no longer
-- hold.  A value on no cycle stays on none: a read through it replaces an edge
-- to it by edges to what it already reaches.
--
-- A value on a cycle whose every field names a top-level function is read
-- through all the same.  Its initialiser runs nothing
-- (`global_plan.ranAtInit` takes a function's name as stored), so the order
-- asks nothing of where it stands, and the functions stay on the cycle in its
-- place.
valueTable : ConstructorFacts -> CProgram -> OrdMap Bound
valueTable ctors prog =
  let binds = progBinds prog
  let rows = filterMap (valueRow ctors) binds
  let cyclic = cyclicValues prog (map fst rows)
  let functions = omFromNames (filterMap functionName binds) omEmpty
  fold
    (acc (name, row) =>
      if omHasKey name cyclic && not (storesFunctions functions row) then
        acc
      else
        omInsert name row acc)
    omEmpty
    rows

-- The name of a binding that takes parameters.
functionName : CBind -> Option String
functionName (CBind name ((CClause (_ :: _) _) :: _) _ _) = Some name
functionName _ = None

-- Every field of the value names one of [functions].
storesFunctions : OrdMap Unit -> Bound -> Bool
storesFunctions functions (Bound _ fields) =
  all (readsFunction functions) fields

readsFunction : OrdMap Unit -> FieldRead -> Bool
readsFunction functions (ReadAtom (CVar f _)) = omHasKey f functions
readsFunction _ _ = False

-- The top-level values whose one field is a lambda R8 copies into an arm that
-- applies it.
export
copiedLambdas : ConstructorFacts -> CProgram -> OrdMap Unit
copiedLambdas ctors prog = match filterMap (copiedRow ctors) (progBinds prog)
  [] => omEmpty
  names =>
    let cyclic = cyclicValues prog names
    omFromNames (filter (n => not (omHasKey n cyclic)) names) omEmpty

copiedRow : ConstructorFacts -> CBind -> Option String
copiedRow ctors b = match valueRow ctors b
  Some (name, Bound _ [ReadLam _ True]) => Some name
  _ => None

valueRow : ConstructorFacts -> CBind -> Option (String, Bound)
valueRow ctors (CBind name [CClause [] body] _ _) =
  map
    ((ctor, args) =>
      (name, Bound ctor (map (fieldRead (noStore ()) False) args)))
    (knownCtor ctors (unStatic body))
valueRow _ _ = None

progBinds : CProgram -> List CBind
progBinds (CProgram binds _ _ _ _ _) = binds

-- The values of [roots] that may reach themselves: a binding or an impl entry
-- reaches each top-level binding its body names and each method it calls, and a
-- method reaches each impl entry of it, in any module.  A dispatch reaches at
-- least the entries it reaches in `global_plan.mayReachGraph`, which reads its
-- evidence.
cyclicValues : CProgram -> List String -> OrdMap Unit
cyclicValues (CProgram binds _ _ impls _ _) roots =
  let bindIndex = fold (m b => omInsert (topName b) b m) omEmpty binds
  let entries = mapWithIndex (i e => ("impl " ++ intToString i, e)) impls
  let entryIndex = fold (m (key, e) => omInsert key e m) omEmpty entries
  let methods =
    fold
      (m (key, e) =>
        let node = "method " ++ entryMethod e
        omInsert node (key :: optionOr [] (omLookup node m)) m)
      omEmpty
      entries
  let successors node = match omLookup node bindIndex
    Some (CBind _ clauses _ _) => flatMap (clauseReach bindIndex) clauses
    None => match omLookup node entryIndex
      Some e =>
        let (params, body) = entryParts e
        bodyReach bindIndex params body
      None => optionOr [] (omLookup node methods)
  let adj = reachAll successors roots omEmpty
  fold
    (acc comp => match comp
      [n] =>
        if elem n (optionOr [] (omLookup n adj)) then omInsert n () acc else acc
      _ => omFromNames comp acc)
    omEmpty
    (tarjanSCCs (omKeys adj) adj)

-- The top-level bindings and the method nodes [body] may reach, [params]
-- bound.  A bare name the backend resolves to its `core` definition reaches it
-- (`global_plan.mentionTarget`).
bodyReach : OrdMap CBind -> List Pat -> CExpr -> List String
bodyReach bindIndex params body =
  filterMap (topTarget bindIndex) (freeNames (flatMap patBinders params) body)
    ++ foldExpr (acc e => methodNode e ++ acc) [] body

clauseReach : OrdMap CBind -> CClause -> List String
clauseReach bindIndex (CClause params body) = bodyReach bindIndex params body

topTarget : OrdMap CBind -> String -> Option String
topTarget bindIndex x =
  if omHasKey x bindIndex then
    Some x
  else
    let mangled = encodePair preludeModuleId x
    if omHasKey mangled bindIndex then Some mangled else None

methodNode : CExpr -> List String
methodNode (CMethod m _) = ["method " ++ m]
methodNode _ = []

-- The successors of every node reachable from [todo], by node.
reachAll : (String -> List String) ->
  List String ->
  OrdMap (List String) ->
  OrdMap (List String)
reachAll _ [] adj = adj
reachAll successors (n :: todo) adj =
  if omHasKey n adj then
    reachAll successors todo adj
  else
    let out = successors n
    reachAll successors (out ++ todo) (omInsert n out adj)

topName : CBind -> String
topName (CBind name _ _ _) = name

unStatic : CExpr -> CExpr
unStatic (CStatic e) = e
unStatic e = e

-- How a field may be read; [moved] says the binding is dropped once it is read,
-- so a lambda moves rather than being copied.
fieldRead : Store -> Bool -> CExpr -> FieldRead
fieldRead _ _ (a@(CVar _ _)) = ReadAtom a
fieldRead _ _ (a@(CLit l)) = if sharedLit l then ReadAtom a else ReadNone
fieldRead st moved (lam@(CLam _ _)) =
  ReadLam lam (moved || sizeOf st lam <= copyBudget)
fieldRead _ _ _ = ReadNone

-- [x] rewritten by [rewrite] until a round fires no rule, or [rounds] run out.
settle : (Ref Int -> CExpr -> CExpr) -> Int -> CExpr -> CExpr
settle rewrite rounds x =
  if rounds <= 0 then
    x
  else
    let fires = Ref 0
    let out = rewrite fires x
    if !fires == 0 then out else settle rewrite (rounds - 1) out

-- [x] after counting one rule firing in [fires].
fired : Ref Int -> a -> a
fired fires x =
  fires := !fires + 1
  x

-- One rule at the root of [e]; [scope] holds the binders enclosing it.
step : SimplifyFacts -> Ref Int -> OrdMap Unit -> CExpr -> CExpr
step facts fires scope (e@(CVar _ (ALocal _ _))) = stepHeld facts fires scope e
step facts fires scope (CIf cond yes no)
  | (Some taken) <- knownBool scope cond =
    fired fires (opened facts.store (if taken then yes else no))
step _ fires _ (e@(CBinPrim op (CLit (LInt a)) (CLit (LInt b)) "Int" _)) =
  optionOr
    e
    (map (answer => fired fires (CLit (LBool answer))) (compareInts op a b))
-- A rule below can leave an application where a head stood.  Every later stage
-- reads nested applications as one, which evaluates all its arguments before it
-- calls, so the head is called first by a `let` unless the arguments run nothing.
step facts fires _ (CApp (head@(CApp f inner _)) args (site@(CallSite _ tail loc)))
  | all (isValue facts.ctors) args =
    fired fires (CApp f (inner ++ args) (CallSite CallDynamic tail loc))
  | otherwise =
    fired
      fires
      (CLet
        False
        (PVar headTemp noDeclLoc noBinderId)
        head
        (CApp (CVar headTemp AGlobal) args site))
step facts fires _ (e@(CApp (CLam pats body) args _)) =
  optionOr
    e
    (map (out => fired fires out) (boundBlock facts.store pats args body))
step facts fires _ (CLet False (PVar y _ _) rhs (CDecision (CVar x _) arms tree))
  | x == y && not (armsRead facts.store x arms) =
    fired fires (CDecision rhs arms tree)
step facts fires _ (e@(CLet False (pat@(PVar y _ bid)) rhs body)) =
  match atomFor facts.binders bid rhs
    Some atom =>
      optionOr
        e
        (map (out => fired fires out) (substitute facts.store y atom body))
    None => match bindingRule facts y rhs body
      Some (Rebound True body2) => fired fires (CLet False pat rhs body2)
      Some (Rebound False body2) => fired fires body2
      None => e
step facts fires _ (e@(CLet False (PTuple pats) rhs body)) =
  optionOr
    e
    (map
      (stmts => fired fires (CBlock (stmts ++ [CSExpr body])))
      (splitTuple facts.store pats rhs body))
step facts fires _ (CBlock stmts) =
  CBlock
    (scrutineeLet
      facts.store
      fires
      (bindStmts facts fires (stepStmts facts fires stmts)))
step facts fires scope (e@(CDecision scrut arms tree)) =
  match knownDecision facts scrut arms tree
    Some known => fired fires known
    None => match caseOfCase facts scope arms tree scrut
      Some out => fired fires out
      None =>
        optionOr
          e
          (map
            (out => fired fires out)
            (topLevelDecision facts scope scrut arms tree))
step _ _ _ e = e

headTemp : String
headTemp = "$head"

-- `step` at every node of the held term [e] stands for.
stepHeld : SimplifyFacts -> Ref Int -> OrdMap Unit -> CExpr -> CExpr
stepHeld facts fires scope e =
  let round own = rewriteExprScoped (step facts own) scope
  walkHeld facts.store (h => h.heStepped) round fires e

-- The Bool a condition is known to be: a literal, the lowered constructor
-- `True`/`False`, or the prelude's `otherwise` where no binder in [scope]
-- rebinds it.  Typed lowering stamps every `CVar` `AGlobal`, locals included,
-- so the stamp proves nothing; the constructor rows are sound because no local
-- binder can spell a capitalised constructor name.  A program compiled apart
-- from the prelude cannot read `otherwise` through the value table, so it is
-- named here.
knownBool : OrdMap Unit -> CExpr -> Option Bool
knownBool _ (CLit (LBool b)) = Some b
knownBool _ (CVar "True" AGlobal) = Some True
knownBool _ (CVar "False" AGlobal) = Some False
knownBool scope (CVar x _)
  | x == coreOtherwise && not (omHasKey x scope) = Some True
knownBool _ _ = None

-- The prelude's `otherwise`, as a top-level read names it.
export
coreOtherwise : String
coreOtherwise = encodePair preludeModuleId "otherwise"

-- ── an arm that rebuilds its scrutinee ────────────────────────────────────

-- [e] with R9 applied when it is a decision with an arm that rebuilds its
-- scrutinee.
sameScrutinee : ConstructorFacts -> CExpr -> CExpr
sameScrutinee ctors (e@(CDecision scrut arms tree)) =
  optionOr e (sameArms ctors scrut arms tree)
sameScrutinee _ e = e

-- The decision with each arm that rebuilds its scrutinee returning it (R9).  A
-- scrutinee that is not a name is bound first, to a name made from the first
-- field of the first such arm, which no other arm reads.  An arm whose body an
-- or-pattern alternative shares is kept: the alternative reaches the body with
-- a scrutinee of another constructor.
sameArms : ConstructorFacts -> CExpr -> List CArm -> CTree -> Option CExpr
sameArms ctors scrut arms tree =
  let rebuilt = rebuiltAt ctors (flatMap altOwner arms)
  let numbered = indexed arms
  do
    field <- findMap rebuilt numbered
    match scrut
      CVar _ _ =>
        Some (CDecision scrut (map (sameArm rebuilt scrut) numbered) tree)
      _ =>
        let named = CVar "\{field}$same" AGlobal
        Some
          (CBlock [
            CSLet False (PVar "\{field}$same" noDeclLoc noBinderId) scrut,
            CSExpr (CDecision named (map (sameArm rebuilt named) numbered) tree),
          ])

-- `rebuiltField` of an arm numbered in its decision, none for an arm whose
-- index is in [shared].
rebuiltAt : ConstructorFacts -> List Int -> (Int, CArm) -> Option String
rebuiltAt ctors shared (i, arm) =
  if elem i shared then None else rebuiltField ctors arm

-- The index of the arm an or-pattern alternative shares the body of.
altOwner : CArm -> List Int
altOwner (CArmAlt _ _ owner) = [owner]
altOwner _ = []

-- [arm] returning [named] when [rebuilt] says it rebuilds its scrutinee.
sameArm : ((Int, CArm) -> Option String) -> CExpr -> (Int, CArm) -> CArm
sameArm rebuilt named (i, arm@(CArm (PCon c org pats) _ _)) =
  if isSome (rebuilt (i, arm)) then
    CArm (PCon c org (map (_ => PWild) pats)) [] named
  else
    arm
sameArm _ _ (_, arm) = arm

-- The first field binder of an arm with no guard whose body applies the
-- constructor it matched, saturated, to the arm's field binders in order.
rebuiltField : ConstructorFacts -> CArm -> Option String
rebuiltField ctors (CArm (PCon c _ (pats@((PVar x _ _) :: _))) [] (CApp (CVar c2 _) args _))
  | c2 == c
    && declaredCtorArity ctors c == Some (length pats)
    && length args == length pats
    && all sameField (zipWith (p a => (p, a)) pats args) = Some x
rebuiltField _ _ = None

sameField : (Pat, CExpr) -> Bool
sameField (PVar x _ _, CVar y _) = x == y
sameField _ = False

-- ── case of a known constructor ───────────────────────────────────────────

-- The arm [tree] selects for a scrutinee that is a saturated application of a
-- constructor, or a nullary one, as the block that binds the arm's fields.  `None`
-- when the scrutinee is not known, the walk meets a test of a field, a guard or a
-- failure, or the selected arm binds more than variables and wildcards.
knownDecision : SimplifyFacts -> CExpr -> List CArm -> CTree -> Option CExpr
knownDecision facts scrut arms tree = map snd (knownArm facts scrut arms tree)

-- The index of the arm `knownDecision` selects, with its block.
knownArm : SimplifyFacts -> CExpr -> List CArm -> CTree -> Option (Int, CExpr)
knownArm facts scrut arms tree = do
  (ctor, args) <- knownCtor facts.ctors scrut
  i <- selectedLeaf ctor tree
  arm <- get i arms
  out <- fieldsBlock facts.store ctor args arm
  Some (i, out)

-- The constructor of a scrutinee and its arguments, when it is applied to exactly
-- its declared arity.  A local cannot spell a capitalised name, so the stamp on the
-- `CVar` is not consulted (see `knownBool`).
knownCtor : ConstructorFacts -> CExpr -> Option (String, List CExpr)
knownCtor ctors (CVar c _) = match declaredCtorArity ctors c
  Some 0 => Some (c, [])
  _ => None
knownCtor ctors (CApp (CVar c _) args _)
  | declaredCtorArity ctors c == Some (length args)
    && not (isEmpty args) = Some (c, args)
knownCtor _ _ = None

-- The leaf [ctor] reaches: the matching branch of a switch on its head, else the
-- switch's default; a dropped column is skipped.
selectedLeaf : String -> CTree -> Option Int
selectedLeaf ctor (CTSwitch branches dflt) =
  if all conBranch branches then
    leafOf (optionOr dflt (findMap (branchFor ctor) branches))
  else
    None
selectedLeaf ctor (CTDrop t) = selectedLeaf ctor t
selectedLeaf _ (CTLeaf i) = Some i
selectedLeaf _ _ = None

-- The leaf of the tree under the head's switch.  A guard, a failure or a switch
-- on a field is a test this pass does not decide.
leafOf : CTree -> Option Int
leafOf (CTLeaf i) = Some i
leafOf (CTDrop t) = leafOf t
leafOf _ = None

conBranch : CTBranch -> Bool
conBranch (CTBranch (HCon _ _) _) = True
conBranch _ = False

branchFor : String -> CTBranch -> Option CTree
branchFor ctor (CTBranch (HCon c _) t) = if c == ctor then Some t else None
branchFor _ _ = None

-- The block that binds the fields of [arm] to [args] in order and ends in its body.
fieldsBlock : Store -> String -> List CExpr -> CArm -> Option CExpr
fieldsBlock st ctor args (CArm (PCon c _ pats) [] body)
  | c == ctor = boundBlock st pats args body
fieldsBlock _ _ _ _ = None

-- The block that binds each of [pats], a variable or a wildcard, to its
-- argument in order and ends in [body].  `None` when the counts differ or an
-- argument reads the name an earlier pattern binds.
boundBlock : Store -> List Pat -> List CExpr -> CExpr -> Option CExpr
boundBlock st pats args body =
  if length pats == length args
    && all simpleComponent pats
    && laterFree st pats args then
    Some (CBlock (zipWith (CSLet False) pats args ++ [CSExpr body]))
  else
    None

-- ── values read through a binding ─────────────────────────────────────────

-- What a rule at a `let` leaves: whether the `let` stays, and its new
-- continuation.
data Rebound = Rebound { keepsLet : Bool, continuation : CExpr }

-- R6 and R8 at a non-recursive `let` of [x] to [rhs] before [body].  `None`
-- when nothing changes.
bindingRule : SimplifyFacts -> String -> CExpr -> CExpr -> Option Rebound
bindingRule facts x rhs body = match reboundParts facts x rhs [body]
  Some (keeps, [Some body2]) => Some (Rebound keeps body2)
  _ => None

-- `bindingRule` before [parts], which hold every read of [x] between them: whether
-- the `let` stays, and each part a rule changed.
reboundParts : SimplifyFacts ->
  String ->
  CExpr ->
  List CExpr ->
  Option (Bool, List (Option CExpr))
reboundParts facts x (rhs@(CLam _ _)) parts =
  if readsAcross facts.store x parts /= 1 then
    None
  else do
    out <- anyChanged (map (takeLambda facts.store x rhs) parts)
    Some (False, out)
reboundParts facts x rhs parts = do
  let st = facts.store
  (ctor, args) <- knownCtor facts.ctors rhs
  -- Only the reading of a lambda field asks whether the binding is dropped.
  let value = isValue facts.ctors rhs
  let moved = any isLambda args && value && readsAcross st x parts == 1
  let bound = Bound ctor (map (fieldRead st moved) args)
  out <- anyChanged (map (throughBinding st x bound) parts)
  let after = zipWith (part part2 => optionOr part part2) parts out
  Some (not value || any (mentions st [x]) after, out)

readsAcross : Store -> String -> List CExpr -> Int
readsAcross st x parts = fold (n part => n + readCount st x part) 0 parts

-- [parts] unless every one of them is unchanged.
anyChanged : List (Option CExpr) -> Option (List (Option CExpr))
anyChanged parts = if any isSome parts then Some parts else None

takeLambda : Store -> String -> CExpr -> CExpr -> Option CExpr
takeLambda st x lam part = match applyOnce st x lam omEmpty part
  None => placeIfOnce st x lam part
  applied => applied

-- The block rules of `bindingRule`, each `let` before the statements after it.
-- `placeLambdas` gives a block of many lambda `let`s the same rules in one walk,
-- and `bindByReader` one with many constructor `let`s in a walk of the
-- statements that read each.
bindStmts : SimplifyFacts -> Ref Int -> List CStmt -> List CStmt
bindStmts facts fires stmts = match placeLambdas facts stmts
  Some (placed, count) =>
    fires := !fires + count
    placed
  None => match filterMap (ctorLet facts.ctors) stmts
    _ :: _ :: _ :: _ :: _ =>
      let opened = openLast facts.store stmts
      match bindByReader facts fires opened
        Some out => out
        None => go (Some (decidedIn facts.store (CBlock stmts))) opened
    _ => go None stmts
  where
    -- [decided] has the variables a decision in these statements is on, once a
    -- `let` of a constructor asked.  A rule that fires moves decisions and adds
    -- none on another variable, so the set stays an upper bound.
    go decided ((s@(CSLet False (PVar x _ _) rhs)) :: rest@(_ :: _))
      | isSome (knownCtor facts.ctors rhs) =
        let names = match decided
          Some known => known
          None => decidedIn facts.store (CBlock (s :: rest))
        if omHasKey x names then
          bindOne (Some names) s x rhs rest
        else
          s :: go (Some names) rest
      | isLambda rhs = bindOne decided s x rhs rest
    go decided (s :: rest) = s :: go decided rest
    go _ [] = []
    bindOne decided s x rhs rest = match bindingRule facts x rhs (CBlock rest)
      Some (Rebound True (CBlock rest2)) => fired fires (s :: go decided rest2)
      Some (Rebound False (CBlock rest2)) => fired fires (go decided rest2)
      _ => s :: go decided rest

-- ── the `let`s of a block, taken by the statements that read each ─────────

-- A block's statements by position, and the positions of the statements that
-- mention each name the block binds.  A rewrite may leave a position that
-- mentions the name no more.
data Readers = Readers {
  rdStmts : Ref (Map Int CStmt),
  rdAt : Ref (OrdMap (Map Int Unit)),
  rdBinds : OrdMap Int,
  rdStore : Store,
}

-- [stmts] by the rules of `bindingRule`, each `let` in order, with what follows
-- it cut down to the statements that read its name.
bindByReader : SimplifyFacts -> Ref Int -> List CStmt -> Option (List CStmt)
bindByReader facts fires stmts = do
  rd <- readersOf facts.store stmts
  Some (taken rd)
  where
    taken rd =
      each (bindAt facts fires rd) [0..length stmts - 1]
      map snd (entries !rd.rdStmts)

-- The readers in [stmts], unless a rule at a `let` could depend on a statement
-- that does not read its name: something is assigned, a name is bound twice, or
-- one is read ahead of its own `let`.  With none of these, no statement between
-- a `let` and a read of it rebinds the name or a name the `let`'s right-hand
-- side reads, so nothing there captures either.
readersOf : Store -> List CStmt -> Option Readers
readersOf st stmts = do
  let numbered = indexed stmts
  let bound = flatMap ((i, s) => map (x => (x, i)) (stmtBinders s)) numbered
  let binds = omFromPairs bound omEmpty
  if omSize binds < length bound || any changesState stmts then
    None
  else
    Some ()
  let rd = Readers {
    rdStmts = Ref (fold (m (i, s) => insert i s m) empty numbered),
    rdAt = Ref omEmpty,
    rdBinds = binds,
    rdStore = st,
  }
  if all (noteStmt rd) numbered then Some rd else None

changesState : CStmt -> Bool
changesState s =
  assigns s || foldExpr (acc e => acc || assignsHere e) False (stmtExpr s)

assignsHere : CExpr -> Bool
assignsHere (CBlock stmts) = any assigns stmts
assignsHere _ = False

-- Statement [i] recorded with the names it mentions, unless it mentions one
-- bound at or after it; a recursive `let` may read its own.
noteStmt : Readers -> (Int, CStmt) -> Bool
noteStmt rd (i, s) =
  let own = match s
    CSLet True _ _ => i
    _ => i - 1
  let inOrder = Ref True
  let note x = match omLookup x rd.rdBinds
    Some at => if at > own then inOrder := False else addReader rd i x
    None => ()
  each note (mentioned rd.rdStore (stmtExpr s))
  !inOrder

addReader : Readers -> Int -> String -> Unit
addReader rd i x =
  let at = optionOr empty (omLookup x !rd.rdAt)
  rd.rdAt := omInsert x (insert i () at) !rd.rdAt

-- The names [e] reads, bound in it or not, with repeats.
mentioned : Store -> CExpr -> List String
mentioned st e =
  foldExpr
    (acc node => match heldAt st node
      Some h => omKeys h.heReads ++ acc
      None => match readName node
        Some x => x :: acc
        None => acc)
    []
    e

-- The rule at statement [i], when it is a `let` the rules read through.
bindAt : SimplifyFacts -> Ref Int -> Readers -> Int -> Unit
bindAt facts fires rd i = match M.get i !rd.rdStmts
  Some (CSLet False (PVar x _ _) rhs) if readThroughLet facts rhs =>
    let at = keys (optionOr empty (omLookup x !rd.rdAt))
    let parts = filterMap (j => map (s => CBlock [s]) (M.get j !rd.rdStmts)) at
    match reboundParts facts x rhs parts
      Some (keeps, out) =>
        fires := !fires + 1
        let names = mentioned rd.rdStore rhs
        each
          ((j, part) => each (setStmt rd j names) part)
          (zipWith (j part => (j, part)) at out)
        if not keeps then rd.rdStmts := delete i !rd.rdStmts
      None => ()
  _ => ()

-- A right-hand side `bindingRule` has a rule for.
readThroughLet : SimplifyFacts -> CExpr -> Bool
readThroughLet facts rhs = isLambda rhs || isSome (knownCtor facts.ctors rhs)

-- Statement [j] is the one [part] holds, which may now mention [names] too.
setStmt : Readers -> Int -> List String -> CExpr -> Unit
setStmt rd j names (CBlock [s]) =
  rd.rdStmts := insert j s !rd.rdStmts
  each (x => if omHasKey x rd.rdBinds then addReader rd j x) names
setStmt _ _ _ _ = panic "simplify: a rule left a statement another shape"

-- [stmts] with the last one open: each constructor `let` above it may rewrite it,
-- and a held term is summed up again after every rewrite.
openLast : Store -> List CStmt -> List CStmt
openLast st stmts = match reverseL stmts
  (CSExpr last) :: revLead => reverseL (CSExpr (opened st last) :: revLead)
  _ => stmts

-- An expression whose evaluation has no effect and does no work but allocate.
isValue : ConstructorFacts -> CExpr -> Bool
isValue _ (CLam _ _) = True
isValue _ (CVar _ _) = True
isValue _ (CLit _) = True
isValue ctors (CStatic e) = isValue ctors e
isValue ctors e = match knownCtor ctors e
  Some (_, args) => all (isValue ctors) args
  None => False

-- [body] with each decision on [x], where no binder in [body] rebinds it, read
-- through [bound].  `None` when none is, or [body] assigns [x] or a name a
-- field reads.
throughBinding : Store -> String -> Bound -> CExpr -> Option CExpr
throughBinding st x bound body =
  if not (decidesOn st x body)
    || assignsAny (x :: boundNames st bound) body then
    None
  else
    rewriteOnce st x (readThrough st x bound) body

-- [body] rewritten by the scoped rule [f] at reads of [x], which sets its flag
-- when it fires.  `None` when it never did.
rewriteOnce : Store ->
  String ->
  (Ref Bool -> OrdMap Unit -> CExpr -> CExpr) ->
  CExpr ->
  Option CExpr
rewriteOnce st x f body =
  let done = Ref False
  let out = rewriteInto st (readsName x) (f done) omEmpty body
  if !done then Some out else None

readThrough : Store ->
  String ->
  Bound ->
  Ref Bool ->
  OrdMap Unit ->
  CExpr ->
  CExpr
readThrough st x bound done scope (e@(CDecision (CVar y _) arms tree))
  | y == x
    && not
      (omHasKey
        x
        scope) = match selectThrough st bound (omInsert x () scope) arms tree
    Some out => block done out
    None => e
readThrough _ _ _ _ _ e = e

-- The names a bound value's fields read.
boundNames : Store -> Bound -> List String
boundNames st (Bound _ reads) = flatMap (readNames st) reads

readNames : Store -> FieldRead -> List String
readNames _ (ReadAtom a) = atomNames a
readNames st (ReadLam lam _) = freeIn st lam
readNames _ ReadNone = []

-- R8 at a decision on a top-level value no binder in [scope] rebinds.
topLevelDecision : SimplifyFacts ->
  OrdMap Unit ->
  CExpr ->
  List CArm ->
  CTree ->
  Option CExpr
topLevelDecision facts scope (CVar x _) arms tree
  | not (omHasKey x scope) = do
    bound <- omLookup x facts.values
    selectThrough facts.store bound scope arms tree
topLevelDecision _ _ _ _ _ = None

-- The index of the arm a decision on a top-level value selects, with its block.
valueArm : SimplifyFacts ->
  OrdMap Unit ->
  CExpr ->
  List CArm ->
  CTree ->
  Option (Int, CExpr)
valueArm facts scope (CVar x _) arms tree
  | not (omHasKey x scope) = do
    bound <- omLookup x facts.values
    out <- selectThrough facts.store bound scope arms tree
    i <- selectedLeaf (boundCtor bound) tree
    Some (i, out)
valueArm _ _ _ _ _ = None

boundCtor : Bound -> String
boundCtor (Bound ctor _) = ctor

-- The arm a decision on [bound] selects, as a block that binds each atom field
-- by a `let` and reduces the arm's application of each lambda field.  [outer]
-- holds the names that a binder between the value's binding and the decision
-- gives another meaning; a field reading one of them is captured.
selectThrough : Store ->
  Bound ->
  OrdMap Unit ->
  List CArm ->
  CTree ->
  Option CExpr
selectThrough st (Bound ctor reads) outer arms tree = do
  i <- selectedLeaf ctor tree
  arm <- get i arms
  readArm st ctor reads outer arm

readArm : Store ->
  String ->
  List FieldRead ->
  OrdMap Unit ->
  CArm ->
  Option CExpr
readArm st ctor reads outer (CArm (PCon c _ pats) [] body)
  | c == ctor && length pats == length reads && all simpleComponent pats = do
    (lets, body2) <- readFields st (bindPats pats outer) pats reads body
    Some (CBlock (lets ++ [CSExpr body2]))
readArm _ _ _ _ _ = None

-- The `let`s that bind the atom fields in order, and [body] with each lambda
-- field reduced; [inner] adds the arm's own binders to the captured names.
readFields : Store ->
  OrdMap Unit ->
  List Pat ->
  List FieldRead ->
  CExpr ->
  Option (List CStmt, CExpr)
readFields st inner pats0 reads0 body = go pats0 reads0
  where
    go (pat :: pats) (read :: reads) = do
      (lets, body2) <- go pats reads
      readField st inner pat read lets body2
    go _ _ = Some ([], body)

readField : Store ->
  OrdMap Unit ->
  Pat ->
  FieldRead ->
  List CStmt ->
  CExpr ->
  Option (List CStmt, CExpr)
readField _ _ PWild _ lets body = Some (lets, body)
readField _ inner (pat@(PVar _ _ _)) (ReadAtom a) lets body =
  if capturedIn inner a then None else Some (CSLet False pat a :: lets, body)
readField st _ (PVar p _ _) _ lets body
  | not (mentions st [p] body) = Some (lets, body)
readField st inner (PVar p _ _) (ReadLam lam True) lets body =
  map (body2 => (lets, body2)) (applyOnce st p lam inner body)
readField _ _ _ _ _ _ = None

-- [body] with its one read of [x], the head of an application R6 reduces,
-- replaced by that reduction of [lam].  `None` when [x] is read anywhere else or
-- assigned, the body assigns a name [lam] reads, or a binder at the read or a
-- name in [outer] gives such a name another meaning.
applyOnce : Store -> String -> CExpr -> OrdMap Unit -> CExpr -> Option CExpr
applyOnce st x (lam@(CLam pats lamBody)) outer body
  | readCount st x body == 1 =
    let free = freeIn st lam
    if any (n => omHasKey n outer) free || assignsAny free body then
      None
    else
      rewriteOnce st x (applyAt st x pats lamBody free) body
applyOnce _ _ _ _ _ = None

-- [body] with its one read of [x], outside every lambda and local function,
-- replaced by [lam].  `None` when [x] is read or assigned anywhere else, the
-- body assigns a name [lam] reads, or a binder at the read gives [x] or such a
-- name another meaning.
export
placeOnce : String -> CExpr -> CExpr -> Option CExpr
placeOnce = placeIfOnce (noStore ())

placeIfOnce : Store -> String -> CExpr -> CExpr -> Option CExpr
placeIfOnce st x lam body
  | readCount st x body == 1 && outsideReads st x body == 1 =
    let free = freeIn st lam
    if assignsAny free body then
      None
    else
      rewriteOnce st x (placeAt x lam free) body
  | otherwise = None

placeAt : String ->
  CExpr ->
  List String ->
  Ref Bool ->
  OrdMap Unit ->
  CExpr ->
  CExpr
placeAt x lam free done scope (CVar y _)
  | y == x && not (omHasKey x scope) && not (any (n => omHasKey n scope) free) =
    block done lam
placeAt _ _ _ _ _ e = e

-- How many nodes of [e] outside every lambda and local function read or assign
-- [x].
outsideReads : Store -> String -> CExpr -> Int
outsideReads st x e0 = go e0
  where
    go (CLam _ _) = 0
    go (CLetGroup _ body) = go body
    go e = match heldAt st e
      Some h => if readsName x h then go (bodyOf st h) else 0
      None => foldKids (n kid => n + go kid) (if touches [x] e then 1 else 0) e

applyAt : Store ->
  String ->
  List Pat ->
  CExpr ->
  List String ->
  Ref Bool ->
  OrdMap Unit ->
  CExpr ->
  CExpr
applyAt st x pats lamBody free done scope (e@(CApp (CVar f _) args _))
  | f == x && not (omHasKey x scope) && not (any (n => omHasKey n scope) free) =
    optionOr e (map (out => block done out) (boundBlock st pats args lamBody))
applyAt _ _ _ _ _ _ _ e = e

-- [e] assigns one of [names] somewhere.
assignsAny : List String -> CExpr -> Bool
assignsAny names e = foldExpr (acc node => acc || assignsIn names node) False e

assignsIn : List String -> CExpr -> Bool
assignsIn names (CBlock stmts) = any (assignsTo names) stmts
assignsIn _ _ = False

-- ── the lambdas of a block, placed in one walk ────────────────────────────

-- The fewest `let`s of a lambda for which `placeLambdas` walks a block.  Below
-- it a walk per `let` costs less than the walk that finds every read.
batchLeast : Int
batchLeast = 4

-- The one read of a lambda's `let`: whether an application is headed by it, and
-- whether a lambda or local function lies between.
data ReadPlace = ReadPlace { rpHead : Bool, rpUnder : Bool }

-- The reads of the lambda `let`s of a block, found in one walk.
-- - [rsLets]: the statement each `let` stands at;
-- - [rsCount], [rsPlace]: how often each name is read, and where it was last;
-- - [rsReaders]: the statements that read one;
-- - [rsCells]: the names a `let` of a known constructor binds;
-- - [rsOther]: a shape the one walk does not follow, so the `let`s are taken in
--   turn: an assignment, a decision on one of [rsCells], a name read at or
--   before its own `let`, a `let` whose right-hand side is one of the names.
data Reads = Reads {
  rsLets : OrdMap Int,
  rsCount : Ref (OrdMap Int),
  rsPlace : Ref (OrdMap ReadPlace),
  rsReaders : Ref (OrdMap Unit),
  rsCells : OrdMap Unit,
  rsOther : Ref Bool,
}

-- A lambda whose `let`, at statement [plAt], is dropped once its read takes it;
-- [plFree] holds the names it reads and does not bind.
data Placing = Placing {
  plAt : Int,
  plLam : CExpr,
  plFree : OrdMap Unit,
  plPlace : ReadPlace,
  plDone : Ref Bool,
}

-- What the rewriting walk carries: the lambdas passed, the statement that last
-- bound each name, the lambdas the current statement took, and whether a read
-- met a case only the one-at-a-time rule decides.
data Placer = Placer {
  prLams : Ref (OrdMap Placing),
  prBound : Ref (OrdMap Int),
  prTaken : Ref (List (String, Placing)),
  prNames : OrdMap Int,
  prCount : Ref Int,
  prStuck : Ref Bool,
  prStore : Store,
}

-- [stmts] with every `let` of a lambda that `bindingRule` drops placed at its
-- one read, as taking the `let`s in order does, and how many there were.  The
-- `let`s are independent: a lambda placed in a later statement adds reads of
-- names bound before its own `let` only, and reduction drops no read, so the
-- counts of one walk hold throughout.  A constructor's `let` that a decision
-- reads can drop an arm and its reads, so a block with one is left to the rules
-- in turn, as is one [rsOther] describes.
placeLambdas : SimplifyFacts -> List CStmt -> Option (List CStmt, Int)
placeLambdas facts stmts = do
  let numbered = indexed stmts
  let lets = filterMap lambdaLet numbered
  if length lets < batchLeast then None else Some ()
  let cells = omFromNames (filterMap (ctorLet facts.ctors) stmts) omEmpty
  let reads = readsOf facts.store (omFromPairs lets omEmpty) cells numbered
  if omSize reads.rsLets < length lets || !reads.rsOther then
    None
  else
    let once = onceRead reads
    if omSize once == 0 then
      Some (stmts, 0)
    else
      let pr = Placer {
        prLams = Ref omEmpty,
        prBound = Ref omEmpty,
        prTaken = Ref [],
        prNames = reads.rsLets,
        prCount = Ref 0,
        prStuck = Ref False,
        prStore = facts.store,
      }
      let out = map (placeStmt pr once !reads.rsReaders) numbered
      if !pr.prStuck then
        None
      else
        Some (filterMap (keptStmt !pr.prLams) out, !pr.prCount)

lambdaLet : (Int, CStmt) -> Option (String, Int)
lambdaLet (i, CSLet False (PVar x _ _) (CLam _ _)) = Some (x, i)
lambdaLet _ = None

ctorLet : ConstructorFacts -> CStmt -> Option String
ctorLet ctors (CSLet False (PVar x _ _) rhs) =
  map (_ => x) (knownCtor ctors rhs)
ctorLet _ _ = None

-- The reads of the `let`s [lets] in a block's statements.
readsOf : Store -> OrdMap Int -> OrdMap Unit -> List (Int, CStmt) -> Reads
readsOf st lets cells stmts =
  let rs = Reads {
    rsLets = lets,
    rsCount = Ref omEmpty,
    rsPlace = Ref omEmpty,
    rsReaders = Ref omEmpty,
    rsCells = cells,
    rsOther = Ref False,
  }
  each (scanStmt st rs) stmts
  rs

scanStmt : Store -> Reads -> (Int, CStmt) -> Unit
scanStmt st rs (j, stmt) =
  if startsOther rs stmt then
    rs.rsOther := True
  else
    scanReads st rs j False (stmtExpr stmt)

startsOther : Reads -> CStmt -> Bool
startsOther _ (CSAssign _ _) = True
startsOther rs (CSLet _ _ (CVar x _)) = omHasKey x rs.rsLets
startsOther _ _ = False

-- [under] says a lambda or local function lies between statement [j] and the
-- node.
scanReads : Store -> Reads -> Int -> Bool -> CExpr -> Unit
scanReads st rs j under0 e0 = go under0 e0
  where
    go under (CApp (CVar x _) args _) =
      noteRead rs j x (ReadPlace True under)
      each (go under) args
    go _ (CLam _ body) = go True body
    go under (CLetGroup binds body) =
      each ((CBind _ clauses _ _) => each goClause clauses) binds
      go under body
    go under e = match heldAt st e
      Some h =>
        if readsKeyOf rs.rsLets h || readsKeyOf rs.rsCells h then
          go under (bodyOf st h)
      None =>
        noteOther rs e
        match readName e
          Some x => noteRead rs j x (ReadPlace False under)
          None => foldKids (_ kid => go under kid) () e
    goClause (CClause _ rhs) = go True rhs

-- [e] has a shape at its root that the one walk does not follow.
noteOther : Reads -> CExpr -> Unit
noteOther rs (CBlock stmts) = if any assigns stmts then rs.rsOther := True
noteOther rs (CDecision (CVar x _) _ _) =
  if omHasKey x rs.rsCells then rs.rsOther := True
noteOther _ _ = ()

noteRead : Reads -> Int -> String -> ReadPlace -> Unit
noteRead rs j x place = match omLookup x rs.rsLets
  Some i =>
    if j <= i then rs.rsOther := True
    rs.rsCount :=
      omInsert x (1 + optionOr 0 (omLookup x !rs.rsCount)) !rs.rsCount
    rs.rsPlace := omInsert x place !rs.rsPlace
    rs.rsReaders := omInsert (intToString j) () !rs.rsReaders
  None => ()

-- The names read once, where `applyOnce` or `placeOnce` may take the lambda.
onceRead : Reads -> OrdMap ReadPlace
onceRead rs =
  let counts = !rs.rsCount
  omFromPairs
    (filter
      ((x, place) =>
        omLookup x counts == Some 1 && (place.rpHead || not place.rpUnder))
      (entries !rs.rsPlace))
    omEmpty

-- Statement [j] with the lambdas passed so far placed at the reads it holds;
-- its own lambda, when [once] has it, is then ready for a later one.
placeStmt : Placer ->
  OrdMap ReadPlace ->
  OrdMap Unit ->
  (Int, CStmt) ->
  (Int, CStmt)
placeStmt pr once readers (j, stmt) =
  pr.prTaken := []
  let out =
    if omHasKey (intToString j) readers then placeIn pr once stmt else stmt
  match (lambdaLet (j, stmt), out)
    (Some (x, _), CSLet _ _ lam) => match omLookup x once
      Some place =>
        let placing =
          Placing
            j
            lam
            (freeAfter pr.prStore !pr.prTaken (stmtExpr stmt))
            place
            (Ref False)
        pr.prLams := omInsert x placing !pr.prLams
      None => ()
    _ => ()
  each (n => pr.prBound := omInsert n j !pr.prBound) (stmtBinders stmt)
  (j, out)

placeIn : Placer -> OrdMap ReadPlace -> CStmt -> CStmt
placeIn pr once stmt =
  let entered = readsKeyOf once
  match rewriteInto pr.prStore entered (placeRead pr) omEmpty (CBlock [stmt])
    CBlock (s :: _) => s
    _ => stmt

-- The names a statement's lambda [lam] reads once it holds [taken].
freeAfter : Store -> List (String, Placing) -> CExpr -> OrdMap Unit
freeAfter st taken lam =
  fold
    (acc (x, placing) => union placing.plFree (omDelete x acc))
    (omFromNames (freeIn st lam) omEmpty)
    taken

-- The one read of a lambda, replaced as `applyAt` or `placeAt` replaces it.  A
-- read a binder captures stays, and so does its `let`.
placeRead : Placer -> OrdMap Unit -> CExpr -> CExpr
placeRead pr scope (e@(CApp (CVar x _) args site)) = match placingAt pr scope x
  Some (placing@(Placing { plLam = (CLam pats body) })) =>
    if length pats == length args && all simpleComponent pats then
      if laterFree pr.prStore pats args
        && not (any (n => omHasKey n pr.prNames) (flatMap patBinders pats)) then
        let _ = take pr x placing
        CBlock (zipWith (CSLet False) pats args ++ [CSExpr body])
      else
        block pr.prStuck e
    else if placing.plPlace.rpUnder then
      e
    else
      CApp (take pr x placing) args site
  _ => e
placeRead pr scope (e@(CVar x _)) = match placingAt pr scope x
  Some placing if not placing.plPlace.rpHead => take pr x placing
  _ => e
placeRead _ _ e = e

take : Placer -> String -> Placing -> CExpr
take pr x placing =
  placing.plDone := True
  pr.prCount := !pr.prCount + 1
  pr.prTaken := (x, placing) :: !pr.prTaken
  placing.plLam

-- The lambda the read of [x] names, unless a binder passed since its `let`
-- gives [x] or a name the lambda reads another meaning.
placingAt : Placer -> OrdMap Unit -> String -> Option Placing
placingAt pr scope x = do
  placing <- omLookup x !pr.prLams
  let rebound n =
    omHasKey n scope || optionOr 0 (omLookup n !pr.prBound) > placing.plAt
  if rebound x || any rebound (omKeys placing.plFree) then
    None
  else
    Some placing

-- A statement that stays: every one but the `let` of a lambda its read took.
keptStmt : OrdMap Placing -> (Int, CStmt) -> Option CStmt
keptStmt lams (j, stmt) = match lambdaLet (j, stmt)
  Some (x, _) => match omLookup x lams
    Some placing if !placing.plDone => None
    _ => Some stmt
  None => Some stmt

-- ── case of case ───────────────────────────────────────────────────────────

-- [scrut], an `if`, a `match` or a block, with each of its results replaced by
-- the arm of the decision on [arms] and [tree] that the result selects.  `None`
-- unless every result is a known constructor `knownArm` resolves, an arm
-- selected by two results is within the copy budget, and no selected arm reads
-- a name bound on the way to its result (the binder would capture the read).
-- The scrutinee's own tests, guards, failures and statements stay where they
-- are, so everything runs in the order it did, and the arms no result selects
-- are dropped unrun.
caseOfCase : SimplifyFacts ->
  OrdMap Unit ->
  List CArm ->
  CTree ->
  CExpr ->
  Option CExpr
caseOfCase facts scope arms tree scrut = withinCopyBudget st arms (pushedRoot scrut)
  where
    st = facts.store
    pushedRoot e = if resultForm e then pushed [] e else None
    -- [e] with its results replaced, and the arms they select in result order;
    -- [bound] holds the names bound on the way from the scrutinee to [e].
    pushed bound (e@(CVar _ (ALocal _ _)))
      | (Some h) <- heldAt st e = pushed bound (bodyOf st h)
    pushed bound (CIf cond yes no) = do
      (yes2, picksYes) <- pushed bound yes
      (no2, picksNo) <- pushed bound no
      Some (CIf cond yes2 no2, picksYes ++ picksNo)
    pushed bound (CDecision s inner t) = do
      let armBound = bound ++ flatMap armBinders inner
      (inner2, picked) <- collect (map (pushedArm armBound) inner)
      Some (CDecision s inner2 t, picked)
    pushed bound (CBlock stmts) = match reverseL stmts
      (CSExpr result) :: revLead => pushedBlock bound (reverseL revLead) result
      _ => None
    pushed bound leaf = do
      (i, out) <- orElse
        (knownArm facts leaf arms tree)
        (valueArm facts (omFromNames bound scope) leaf arms tree)
      if captures st bound (get i arms) then None else Some (out, [i])
    pushedBlock bound lead result = do
      (result2, picked) <- pushed (bound ++ flatMap stmtBinders lead) result
      Some (CBlock (lead ++ [CSExpr result2]), picked)
    pushedArm bound (CArm pat guards body) = do
      (body2, picked) <- pushed bound body
      Some (CArm pat guards body2, picked)
    pushedArm _ alt = Some (alt, [])

resultForm : CExpr -> Bool
resultForm (CIf _ _ _) = True
resultForm (CDecision _ _ _) = True
resultForm (CBlock _) = True
resultForm _ = False

-- The first parts in order and the second parts concatenated, when every one is
-- present.
collect : List (Option (a, List Int)) -> Option (List a, List Int)
collect [] = Some ([], [])
collect (x :: xs) = do
  (a, picksHere) <- x
  (rest, picksRest) <- collect xs
  Some (a :: rest, picksHere ++ picksRest)

-- The selected arm's body reads a name bound on the way to its new place.
captures : Store -> List String -> Option CArm -> Bool
captures st bound (Some (CArm _ _ body)) = mentions st bound body
captures _ _ _ = True

-- The pushed expression, when each arm that two or more results select is
-- small enough to copy: its extra copies together have at most `copyBudget`
-- nodes.  Only one copy runs, so a copy duplicates code, not work (GHC's
-- dupable alternatives).
withinCopyBudget : Store ->
  List CArm ->
  Option (CExpr, List Int) ->
  Option CExpr
withinCopyBudget st arms (Some (out, picked))
  | all (copiesFit st arms) (group (sort picked)) = Some out
withinCopyBudget _ _ _ = None

-- The arm selected once per entry of [same] fits its copies in `copyBudget`.
copiesFit : Store -> List CArm -> List Int -> Bool
copiesFit _ _ [_] = True
copiesFit st arms (i :: rest) = match get i arms
  Some (CArm _ _ body) => length rest * sizeOf st body <= copyBudget
  _ => False
copiesFit _ _ [] = True

-- R10 over a block: its last two statements, a `let` of a variable and a decision
-- on that variable whose arms do not read it, become the decision on the `let`'s
-- right-hand side.  Nothing runs between the two, so the value is computed at
-- the same point, once.
scrutineeLet : Store -> Ref Int -> List CStmt -> List CStmt
scrutineeLet st fires stmts = match reverseL stmts
  (CSExpr last) :: (CSLet False (PVar y _ _) rhs) :: revLead =>
    match opened st last
      CDecision (CVar x _) arms tree if x == y && not (armsRead st x arms) =>
        fired fires (reverseL (CSExpr (CDecision rhs arms tree) :: revLead))
      _ => stmts
  _ => stmts

-- Some arm of a decision reads [x], in its pattern, a guard or its body.
armsRead : Store -> String -> List CArm -> Bool
armsRead st x arms = mentions st [x] (CDecision (CLit LUnit) arms (CTLeaf 0))

-- The comparison operators `CBinPrim` carries (`llvm_emit_ops.intPred`).
compareInts : String -> Int -> Int -> Option Bool
compareInts "==" a b = Some (a == b)
compareInts "/=" a b = Some (a /= b)
compareInts "<" a b = Some (a < b)
compareInts "<=" a b = Some (a <= b)
compareInts ">" a b = Some (a > b)
compareInts ">=" a b = Some (a >= b)
compareInts _ _ _ = None

-- The statements of a block with the `let` rules applied to each statement and
-- the statements after it.  The atom lets of a block are substituted by one walk
-- of its statements that carries the pending atoms (see `runPass`).  A `let` the
-- walk finds it may not substitute is named by its ordinal among the candidate
-- lets, and the block is walked again with that `let` kept.
stepStmts : SimplifyFacts -> Ref Int -> List CStmt -> List CStmt
stepStmts facts fires stmts = attempt []
  where
    attempt kept =
      let walk = runPass facts kept stmts
      match walk.walkRefused
        None =>
          fires := !fires + walk.walkFired
          walk.walkOut
        Some ord => attempt (ord :: kept)

-- A pending atom `let`: its ordinal among the candidates, the statement tick it
-- sat at, and the atom (already resolved through the pending atoms before it).
data Pending = Pending { atOrd : Int, atTick : Int, atAtom : CExpr }

-- The state of one walk over a block's statements.
-- - [psEnv]: the newest pending atom per name;
-- - [psBound]: the tick at which a block-level `let` last bound a name, so a
--   read after it sees another variable and an atom named by it is captured;
-- - [psWatch]: the pending atoms to refuse when a block assigns a name;
-- - [psRefused]: the lowest ordinal refused so far.
data Pass = Pass {
  psEnv : Ref (OrdMap Pending),
  psBound : Ref (OrdMap Int),
  psWatch : Ref (OrdMap (List Int)),
  psTick : Ref Int,
  psOrd : Ref Int,
  psFired : Ref Int,
  psRefused : Ref (Option Int),
  psStore : Store,
}

newPass : Store -> Pass
newPass st =
  Pass
    (Ref omEmpty)
    (Ref omEmpty)
    (Ref omEmpty)
    (Ref 0)
    (Ref 0)
    (Ref 0)
    (Ref None)
    st

-- What one walk produced: its statements, the rules it fired, and the lowest
-- ordinal it refused.
data Walk = Walk {
  walkOut : List CStmt,
  walkFired : Int,
  walkRefused : Option Int,
}

-- A walk of [stmts] that keeps the candidate `let`s whose ordinals are in
-- [kept].  Its statements are the answer only when it refused nothing.  Which
-- `let`s are candidates depends on the substitutions made before them, so an
-- ordinal can name another `let` on a later walk and a refusal found earlier need
-- not recur; a refused ordinal is never one already kept, so each retry keeps one
-- more and the retries end.
runPass : SimplifyFacts -> List Int -> List CStmt -> Walk
runPass facts kept stmts =
  let ps = newPass facts.store
  let out = passStmts facts.binders kept ps stmts
  Walk out !ps.psFired !ps.psRefused

-- [stmts] in order.  Each statement is rewritten by the pending atoms when it is
-- reached, so a statement is seen as the one-`let`-at-a-time rewrite would see
-- it: every atom before it already substituted.
passStmts : Option BinderTypeTable ->
  List Int ->
  Pass ->
  List CStmt ->
  List CStmt
passStmts _ _ _ [] = []
passStmts table kept ps (s0 :: rest) =
  let tick = nextTick ps
  passStmt table kept ps tick (applyStmt ps s0) rest

passStmt : Option BinderTypeTable ->
  List Int ->
  Pass ->
  Int ->
  CStmt ->
  List CStmt ->
  List CStmt
passStmt table kept ps tick (s@(CSLet False (PVar y _ bid) rhs)) (rest@(_ :: _))
  | (Some atom) <- atomFor table bid rhs =
    let ord = nextOrdinal ps
    if elem ord kept then
      keepStmt table kept ps tick s rest
    else
      adopt ps tick ord y atom
      passStmts table kept ps rest
passStmt table kept ps tick (s@(CSLet False (PTuple pats) rhs)) rest =
  match splitCheck ps.psStore pats rhs
    None => keepStmt table kept ps tick s rest
    Some (stmts, leadNames) =>
      if isEmpty leadNames then
        fire ps
        passStmts table kept ps (stmts ++ rest)
      else
        -- The rest is rewritten before the split statements are walked, so the
        -- pattern's names are bound first: a read of one of them is another
        -- variable, and an atom named by one is captured.
        bindStmt ps tick s
        let rest2 = applyStmts ps rest
        if mentions ps.psStore leadNames (CBlock rest2) then
          keepStmt table kept ps tick s rest2
        else
          fire ps
          passStmts table kept ps (stmts ++ rest2)
passStmt table kept ps tick s rest = keepStmt table kept ps tick s rest

keepStmt : Option BinderTypeTable ->
  List Int ->
  Pass ->
  Int ->
  CStmt ->
  List CStmt ->
  List CStmt
keepStmt table kept ps tick s rest =
  bindStmt ps tick s
  s :: passStmts table kept ps rest

nextTick : Pass -> Int
nextTick ps =
  let r = ps.psTick
  r := !r + 1
  !r

nextOrdinal : Pass -> Int
nextOrdinal ps =
  let r = ps.psOrd
  r := !r + 1
  !r

fire : Pass -> Unit
fire ps =
  let r = ps.psFired
  r := !r + 1

-- The `let` of [y] to [atom] at [tick] is dropped; its reads are replaced as the
-- later statements are reached.
adopt : Pass -> Int -> Int -> String -> CExpr -> Unit
adopt ps tick ord y atom =
  fire ps
  bindName ps tick y
  let env = ps.psEnv
  env := omInsert y (Pending ord tick atom) !env
  watchName ps ord y
  each (watchName ps ord) (atomNames atom)

watchName : Pass -> Int -> String -> Unit
watchName ps ord n =
  let w = ps.psWatch
  w := omInsert n (ord :: optionOr [] (omLookup n !w)) !w

bindName : Pass -> Int -> String -> Unit
bindName ps tick n =
  let b = ps.psBound
  b := omInsert n tick !b

bindStmt : Pass -> Int -> CStmt -> Unit
bindStmt ps tick (CSLet _ pat _) = each (bindName ps tick) (patBinders pat)
bindStmt _ _ _ = ()

refuse : Pass -> Int -> Unit
refuse ps ord =
  let r = ps.psRefused
  r := Some (optionOr ord (map (min ord) !r))

-- [stmts] with the pending atoms substituted, refusing those that cannot be.
applyStmts : Pass -> List CStmt -> List CStmt
applyStmts ps stmts =
  if omSize !ps.psEnv == 0 then
    stmts
  else
    let taken = pendingReads ps
    match renameInto ps.psStore taken (applyRead ps) omEmpty (CBlock stmts)
      CBlock out => out
      _ => stmts

applyStmt : Pass -> CStmt -> CStmt
applyStmt ps s = match applyStmts ps [s]
  s2 :: _ => s2
  [] => s

-- The free reads of a held term that `applyRead` replaces, each with its atom.
pendingReads : Pass -> OrdMap Unit -> Held -> OrdMap CExpr
pendingReads ps scope h =
  fold
    (acc (y, p) =>
      if capturing ps scope (CVar y AGlobal) p.atTick then
        acc
      else if capturing ps scope p.atAtom p.atTick then
        refuse ps p.atOrd
        acc
      else
        omInsert y p.atAtom acc)
    omEmpty
    (freeKeys !ps.psEnv h)

-- The pending atom of a read, or a block that assigns a watched name.  [scope]
-- holds the binders passed since the walk began, which is the statement's.
applyRead : Pass -> OrdMap Unit -> CExpr -> CExpr
applyRead ps scope (e@(CVar v _)) = match omLookup v !ps.psEnv
  None => e
  Some p =>
    if capturing ps scope e p.atTick then
      e
    else if capturing ps scope p.atAtom p.atTick then
      refuse ps p.atOrd
      e
    else
      p.atAtom
applyRead ps _ (e@(CBlock stmts)) =
  each (noteAssign ps) stmts
  e
applyRead _ _ e = e

noteAssign : Pass -> CStmt -> Unit
noteAssign ps (CSAssign x _) = match omLookup x !ps.psWatch
  Some ords => each (refuse ps) ords
  None => ()
noteAssign _ _ = ()

reboundSince : Pass -> String -> Int -> Bool
reboundSince ps n tick = match omLookup n !ps.psBound
  Some t => t > tick
  None => False

-- The variable [e] names, where [scope] holds, a binder other than the one it
-- named at [tick]: an enclosing binder or a block-level `let` after [tick].  For
-- a read, it is another variable; for an atom, a substitution would capture it.
capturing : Pass -> OrdMap Unit -> CExpr -> Int -> Bool
capturing ps scope (CVar x _) tick = omHasKey x scope || reboundSince ps x tick
capturing _ _ _ _ = False

-- ── atom substitution ──────────────────────────────────────────────────────

-- The atom a `let` of [rhs] to the binder [bid] may substitute.  A variable
-- always may.  A literal may when the binder's row states the runtime type the
-- literal has: an integer literal is written the same at every numeric type, so
-- the binder `let k = 3` can hold a `Float`, `U8` or `Int`, and replacing its
-- reads by `3` would give them another representation.  A string or a float is
-- not substituted, since each read would carry its own copy.
atomFor : Option BinderTypeTable -> BinderId -> CExpr -> Option CExpr
atomFor _ _ (rhs@(CVar _ _)) = Some rhs
atomFor table bid (rhs@(CLit l)) =
  if sharedLit l && statesType table bid l then Some rhs else None
atomFor _ _ _ = None

sharedLit : Lit -> Bool
sharedLit (LString _) = False
sharedLit (LFloat _) = False
sharedLit _ = True

statesType : Option BinderTypeTable -> BinderId -> Lit -> Bool
statesType table bid l = match binderRowIn table bid
  Some row => row.brType == litRuntimeType l
  None => False

-- [body] with each read of [y] replaced by [atom], or `None` when that is not
-- sound: a read sits under a binder of the atom's own name, which would capture
-- it, or the body assigns to [y] or to the atom.  A read under a binder of [y]
-- is another variable and stays.  A body that mentions neither name is returned
-- as it is, so a dead `let` costs a walk, not a rebuild of the rest of the block.
substitute : Store -> String -> CExpr -> CExpr -> Option CExpr
substitute st y atom body =
  if not (mentions st (y :: atomNames atom) body) then
    Some body
  else
    let blocked = Ref False
    let taken scope h =
      if not (readsFree y h) || omHasKey y scope then
        omEmpty
      else if capturedIn scope atom then
        block blocked omEmpty
      else
        omInsert y atom omEmpty
    let out = renameInto st taken (replaceRead y atom blocked) omEmpty body
    if !blocked then None else Some out

replaceRead : String -> CExpr -> Ref Bool -> OrdMap Unit -> CExpr -> CExpr
replaceRead y atom blocked scope (e@(CVar n _))
  | n == y && not (omHasKey y scope) =
    if capturedIn scope atom then block blocked e else atom
replaceRead y atom blocked _ (e@(CBlock stmts))
  | any (assignsTo (y :: atomNames atom)) stmts = block blocked e
replaceRead _ _ _ _ e = e

capturedIn : OrdMap Unit -> CExpr -> Bool
capturedIn scope (CVar x _) = omHasKey x scope
capturedIn _ _ = False

atomNames : CExpr -> List String
atomNames (CVar x _) = [x]
atomNames _ = []

block : Ref Bool -> a -> a
block blocked x =
  blocked := True
  x

-- ── tuple split ────────────────────────────────────────────────────────────

-- The statements that bind a tuple pattern's variables one at a time, for
-- `let [pats] = [rhs]` before [continuation].  [rhs] is a tuple, or a block that
-- ends in one; the block's leading statements run first and the components are
-- bound in order, a wildcard component still evaluated.  `None` when a pattern is
-- not a variable or a wildcard, the arity differs, a component reads an earlier
-- component's name (the `let`s would capture it), or [continuation] reads a name
-- a leading statement binds (it would now see it).
splitTuple : Store -> List Pat -> CExpr -> CExpr -> Option (List CStmt)
splitTuple st pats rhs continuation = do
  (stmts, leadNames) <- splitCheck st pats rhs
  if mentions st leadNames continuation then None else Some stmts

-- The split statements and the names its leading statements bind, when the shape
-- allows a split at all.
splitCheck : Store -> List Pat -> CExpr -> Option (List CStmt, List String)
splitCheck st pats rhs = do
  (lead, parts) <- tupleParts st rhs
  if length parts == length pats
    && all simpleComponent pats
    && laterFree st pats parts then
    Some (lead ++ zipWith (CSLet False) pats parts, flatMap stmtBinders lead)
  else
    None

tupleParts : Store -> CExpr -> Option (List CStmt, List CExpr)
tupleParts _ (CTuple parts) = Some ([], parts)
tupleParts st (CBlock stmts) = match reverseL stmts
  (CSExpr last) :: revLead => match opened st last
    CTuple parts => Some (reverseL revLead, parts)
    _ => None
  _ => None
tupleParts _ _ = None

export
simpleComponent : Pat -> Bool
simpleComponent (PVar _ _ _) = True
simpleComponent PWild = True
simpleComponent _ = False

-- No component reads the name an earlier component binds.
laterFree : Store -> List Pat -> List CExpr -> Bool
laterFree st ((PVar x _ _) :: pats) (_ :: parts) =
  not (any (mentions st [x]) parts) && laterFree st pats parts
laterFree st (_ :: pats) (_ :: parts) = laterFree st pats parts
laterFree _ _ _ = True
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" false) (mem "Lit" true) (mem "Pat" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CallMode" true) (mem "CallSite" true) (mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CHead" true) (mem "CProgram" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "entryMethod" false) (mem "entryParts" false) (mem "litRuntimeType" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "armBinders" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "foldKids" false) (mem "isLambda" false) (mem "mapBodies" false) (mem "patBinders" false) (mem "readName" false) (mem "rewriteExprScoped" false) (mem "rewriteProgram" false) (mem "stmtBinders" false) (mem "stmtExpr" false))))
(DUse false (UseGroup ("ir" "core_opt_held") ((mem "Held" true) (mem "Store" false) (mem "assigns" false) (mem "assignsTo" false) (mem "bodyOf" false) (mem "decidedIn" false) (mem "decidesOn" false) (mem "freeIn" false) (mem "freeKeys" false) (mem "heldAt" false) (mem "holdAll" false) (mem "mentions" false) (mem "newStore" false) (mem "noStore" false) (mem "opened" false) (mem "readCount" false) (mem "readsKeyOf" false) (mem "readsFree" false) (mem "readsName" false) (mem "renameInto" false) (mem "rewriteInto" false) (mem "sizeOf" false) (mem "touches" false) (mem "walkHeld" false) (mem "withHeld" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "get" false) (mem "group" false) (mem "indexed" false) (mem "mapWithIndex" false) (mem "sort" false) (mem "zipWith" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "delete" false) (mem "empty" false) (mem "entries" false) (mem "insert" false) (mem "keys" false) (mem "union" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omDelete" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "binderRowIn" false))))
(DTypeSig false "maxRounds" (TyCon "Int"))
(DFunDef false "maxRounds" () (ELit (LInt 4)))
(DTypeSig false "copyBudget" (TyCon "Int"))
(DFunDef false "copyBudget" () (ELit (LInt 48)))
(DData Public "SimplifyFacts" () ((variant "SimplifyFacts" (ConNamed (field "binders" (TyApp (TyCon "Option") (TyCon "BinderTypeTable"))) (field "ctors" (TyCon "ConstructorFacts")) (field "values" (TyApp (TyCon "OrdMap") (TyCon "Bound"))) (field "store" (TyCon "Store"))))) ())
(DData Private "Bound" () ((variant "Bound" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "FieldRead"))))) ())
(DData Private "FieldRead" () ((variant "ReadAtom" (ConPos (TyCon "CExpr"))) (variant "ReadLam" (ConPos (TyCon "CExpr") (TyCon "Bool"))) (variant "ReadNone" (ConPos))) ())
(DTypeSig true "simplifyProgram" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "simplifyProgram" ((PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "programFacts") (EVar "table")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "rewriteProgram") (EApp (EVar "sameScrutinee") (EFieldAccess (EVar "facts") "ctors"))) (EApp (EApp (EVar "mapBodies") (EApp (EVar "simplifyBody") (EVar "facts"))) (EVar "prog"))))))
(DTypeSig false "simplifyBody" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "simplifyBody" ((PVar "facts") (PVar "scope") (PVar "body")) (EApp (EApp (EApp (EVar "withHeld") (EFieldAccess (EVar "facts") "store")) (EVar "body")) (ELam (PWild) (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EApp (EApp (EVar "holdAll") (EFieldAccess (EVar "facts") "store")) (EVar "body"))))))
(DTypeSig true "programFacts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "SimplifyFacts"))))
(DFunDef false "programFacts" ((PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "ctors") (EApp (EVar "planConstructors") (EVar "prog"))) (DoLet false false (PVar "values") (EApp (EApp (EVar "valueTable") (EVar "ctors")) (EVar "prog"))) (DoLet false true (PVar "fixed") (ELam ((PVar "x")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "values")) (EBinOp "==" (EVar "x") (EVar "coreOtherwise"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "SimplifyFacts") (EVar "table")) (EVar "ctors")) (EVar "values")) (EApp (EApp (EVar "newStore") (EVar "ctors")) (EVar "fixed"))))))
(DTypeSig true "simplifyExpr" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "simplifyExpr" ((PVar "facts") (PVar "scope") (PVar "e")) (EApp (EApp (EApp (EVar "settle") (ELam ((PVar "fires")) (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EVar "step") (EVar "facts")) (EVar "fires"))) (EVar "scope")))) (EVar "maxRounds")) (EVar "e")))
(DTypeSig false "valueTable" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Bound")))))
(DFunDef false "valueTable" ((PVar "ctors") (PVar "prog")) (EBlock (DoLet false false (PVar "binds") (EApp (EVar "progBinds") (EVar "prog"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterMap") (EApp (EVar "valueRow") (EVar "ctors"))) (EVar "binds"))) (DoLet false false (PVar "cyclic") (EApp (EApp (EVar "cyclicValues") (EVar "prog")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "rows")))) (DoLet false false (PVar "functions") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "functionName")) (EVar "binds"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "row"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "cyclic")) (EApp (EVar "not") (EApp (EApp (EVar "storesFunctions") (EVar "functions")) (EVar "row")))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "row")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "rows")))))
(DTypeSig false "functionName" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "functionName" ((PCon "CBind" (PVar "name") (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild) PWild PWild)) (EApp (EVar "Some") (EVar "name")))
(DFunDef false "functionName" (PWild) (EVar "None"))
(DTypeSig false "storesFunctions" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bound") (TyCon "Bool"))))
(DFunDef false "storesFunctions" ((PVar "functions") (PCon "Bound" PWild (PVar "fields"))) (EApp (EApp (EVar "all") (EApp (EVar "readsFunction") (EVar "functions"))) (EVar "fields")))
(DTypeSig false "readsFunction" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FieldRead") (TyCon "Bool"))))
(DFunDef false "readsFunction" ((PVar "functions") (PCon "ReadAtom" (PCon "CVar" (PVar "f") PWild))) (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "functions")))
(DFunDef false "readsFunction" (PWild PWild) (EVar "False"))
(DTypeSig true "copiedLambdas" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "copiedLambdas" ((PVar "ctors") (PVar "prog")) (EMatch (EApp (EApp (EVar "filterMap") (EApp (EVar "copiedRow") (EVar "ctors"))) (EApp (EVar "progBinds") (EVar "prog"))) (arm (PList) () (EVar "omEmpty")) (arm (PVar "names") () (EBlock (DoLet false false (PVar "cyclic") (EApp (EApp (EVar "cyclicValues") (EVar "prog")) (EVar "names"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "cyclic"))))) (EVar "names"))) (EVar "omEmpty")))))))
(DTypeSig false "copiedRow" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "copiedRow" ((PVar "ctors") (PVar "b")) (EMatch (EApp (EApp (EVar "valueRow") (EVar "ctors")) (EVar "b")) (arm (PCon "Some" (PTuple (PVar "name") (PCon "Bound" PWild (PList (PCon "ReadLam" PWild (PCon "True")))))) () (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "valueRow" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Bound"))))))
(DFunDef false "valueRow" ((PVar "ctors") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild)) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "ctor") (PVar "args"))) (ETuple (EVar "name") (EApp (EApp (EVar "Bound") (EVar "ctor")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "fieldRead") (EApp (EVar "noStore") (ELit LUnit))) (EVar "False"))) (EVar "args")))))) (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EApp (EVar "unStatic") (EVar "body")))))
(DFunDef false "valueRow" (PWild PWild) (EVar "None"))
(DTypeSig false "progBinds" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "CBind"))))
(DFunDef false "progBinds" ((PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild)) (EVar "binds"))
(DTypeSig false "cyclicValues" (TyFun (TyCon "CProgram") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "cyclicValues" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild) (PVar "roots")) (EBlock (DoLet false false (PVar "bindIndex") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "topName") (EVar "b"))) (EVar "b")) (EVar "m")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "e")) (ETuple (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "intToString") (EVar "i"))) (EVar "e")))) (EVar "impls"))) (DoLet false false (PVar "entryIndex") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PVar "e"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "e")) (EVar "m")))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false false (PVar "methods") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PVar "e"))) (EBlock (DoLet false false (PVar "node") (EBinOp "++" (ELit (LString "method ")) (EApp (EVar "entryMethod") (EVar "e")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "node")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "m"))))) (EVar "m")))))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false true (PVar "successors") (ELam ((PVar "node")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "bindIndex")) (arm (PCon "Some" (PCon "CBind" PWild (PVar "clauses") PWild PWild)) () (EApp (EApp (EVar "flatMap") (EApp (EVar "clauseReach") (EVar "bindIndex"))) (EVar "clauses"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "entryIndex")) (arm (PCon "Some" (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "params") (PVar "body")) (EApp (EVar "entryParts") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "bodyReach") (EVar "bindIndex")) (EVar "params")) (EVar "body"))))) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "methods"))))))))) (DoLet false false (PVar "adj") (EApp (EApp (EApp (EVar "reachAll") (EVar "successors")) (EVar "roots")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "comp")) (EMatch (EVar "comp") (arm (PList (PVar "n")) () (EIf (EApp (EApp (EVar "elem") (EVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "adj")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc")) (EVar "acc"))) (arm PWild () (EApp (EApp (EVar "omFromNames") (EVar "comp")) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EVar "tarjanSCCs") (EApp (EVar "omKeys") (EVar "adj"))) (EVar "adj"))))))
(DTypeSig false "bodyReach" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "bodyReach" ((PVar "bindIndex") (PVar "params") (PVar "body")) (EBinOp "++" (EApp (EApp (EVar "filterMap") (EApp (EVar "topTarget") (EVar "bindIndex"))) (EApp (EApp (EVar "freeNames") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "params"))) (EVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "++" (EApp (EVar "methodNode") (EVar "e")) (EVar "acc")))) (EListLit)) (EVar "body"))))
(DTypeSig false "clauseReach" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyCon "CClause") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "clauseReach" ((PVar "bindIndex") (PCon "CClause" (PVar "params") (PVar "body"))) (EApp (EApp (EApp (EVar "bodyReach") (EVar "bindIndex")) (EVar "params")) (EVar "body")))
(DTypeSig false "topTarget" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "topTarget" ((PVar "bindIndex") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bindIndex")) (EApp (EVar "Some") (EVar "x")) (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (EVar "preludeModuleId")) (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "mangled")) (EVar "bindIndex")) (EApp (EVar "Some") (EVar "mangled")) (EVar "None"))))))
(DTypeSig false "methodNode" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodNode" ((PCon "CMethod" (PVar "m") PWild)) (EListLit (EBinOp "++" (ELit (LString "method ")) (EVar "m"))))
(DFunDef false "methodNode" (PWild) (EListLit))
(DTypeSig false "reachAll" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "reachAll" (PWild (PList) (PVar "adj")) (EVar "adj"))
(DFunDef false "reachAll" ((PVar "successors") (PCons (PVar "n") (PVar "todo")) (PVar "adj")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "adj")) (EApp (EApp (EApp (EVar "reachAll") (EVar "successors")) (EVar "todo")) (EVar "adj")) (EBlock (DoLet false false (PVar "out") (EApp (EVar "successors") (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "reachAll") (EVar "successors")) (EBinOp "++" (EVar "out") (EVar "todo"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "out")) (EVar "adj")))))))
(DTypeSig false "topName" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "topName" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))
(DTypeSig false "unStatic" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "unStatic" ((PCon "CStatic" (PVar "e"))) (EVar "e"))
(DFunDef false "unStatic" ((PVar "e")) (EVar "e"))
(DTypeSig false "fieldRead" (TyFun (TyCon "Store") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "FieldRead")))))
(DFunDef false "fieldRead" (PWild PWild (PAs "a" (PCon "CVar" PWild PWild))) (EApp (EVar "ReadAtom") (EVar "a")))
(DFunDef false "fieldRead" (PWild PWild (PAs "a" (PCon "CLit" (PVar "l")))) (EIf (EApp (EVar "sharedLit") (EVar "l")) (EApp (EVar "ReadAtom") (EVar "a")) (EVar "ReadNone")))
(DFunDef false "fieldRead" ((PVar "st") (PVar "moved") (PAs "lam" (PCon "CLam" PWild PWild))) (EApp (EApp (EVar "ReadLam") (EVar "lam")) (EBinOp "||" (EVar "moved") (EBinOp "<=" (EApp (EApp (EVar "sizeOf") (EVar "st")) (EVar "lam")) (EVar "copyBudget")))))
(DFunDef false "fieldRead" (PWild PWild PWild) (EVar "ReadNone"))
(DTypeSig false "settle" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "settle" ((PVar "rewrite") (PVar "rounds") (PVar "x")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EVar "x") (EBlock (DoLet false false (PVar "fires") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "out") (EApp (EApp (EVar "rewrite") (EVar "fires")) (EVar "x"))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "fires")) (ELit (LInt 0))) (EVar "out") (EApp (EApp (EApp (EVar "settle") (EVar "rewrite")) (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "out")))))))
(DTypeSig false "fired" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "fired" ((PVar "fires") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))
(DTypeSig false "step" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PVar "scope") (PAs "e" (PCon "CVar" PWild (PCon "ALocal" PWild PWild)))) (EApp (EApp (EApp (EApp (EVar "stepHeld") (EVar "facts")) (EVar "fires")) (EVar "scope")) (EVar "e")))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PVar "scope") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EMatch (EApp (EApp (EVar "knownBool") (EVar "scope")) (EVar "cond")) (arm (PCon "Some" (PVar "taken")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EVar "opened") (EFieldAccess (EVar "facts") "store")) (EIf (EVar "taken") (EVar "yes") (EVar "no"))))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PAs "e" (PCon "CBinPrim" (PVar "op") (PCon "CLit" (PCon "LInt" (PVar "a"))) (PCon "CLit" (PCon "LInt" (PVar "b"))) (PLit (LString "Int")) PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "answer")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "answer")))))) (EApp (EApp (EApp (EVar "compareInts") (EVar "op")) (EVar "a")) (EVar "b")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PCon "CApp" (PAs "head" (PCon "CApp" (PVar "f") (PVar "inner") PWild)) (PVar "args") (PAs "site" (PCon "CallSite" PWild (PVar "tail") (PVar "loc"))))) (EIf (EApp (EApp (EVar "all") (EApp (EVar "isValue") (EFieldAccess (EVar "facts") "ctors"))) (EVar "args")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EBinOp "++" (EVar "inner") (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "tail")) (EVar "loc")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "headTemp")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "head")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "headTemp")) (EVar "AGlobal"))) (EVar "args")) (EVar "site")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PAs "e" (PCon "CApp" (PCon "CLam" (PVar "pats") (PVar "body")) (PVar "args") PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EApp (EVar "boundBlock") (EFieldAccess (EVar "facts") "store")) (EVar "pats")) (EVar "args")) (EVar "body")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "y") PWild PWild) (PVar "rhs") (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "armsRead") (EFieldAccess (EVar "facts") "store")) (EVar "x")) (EVar "arms")))) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EVar "CDecision") (EVar "rhs")) (EVar "arms")) (EVar "tree"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PAs "e" (PCon "CLet" (PCon "False") (PAs "pat" (PCon "PVar" (PVar "y") PWild (PVar "bid"))) (PVar "rhs") (PVar "body")))) (EMatch (EApp (EApp (EApp (EVar "atomFor") (EFieldAccess (EVar "facts") "binders")) (EVar "bid")) (EVar "rhs")) (arm (PCon "Some" (PVar "atom")) () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EApp (EVar "substitute") (EFieldAccess (EVar "facts") "store")) (EVar "y")) (EVar "atom")) (EVar "body"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "bindingRule") (EVar "facts")) (EVar "y")) (EVar "rhs")) (EVar "body")) (arm (PCon "Some" (PCon "Rebound" (PCon "True") (PVar "body2"))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EVar "rhs")) (EVar "body2")))) (arm (PCon "Some" (PCon "Rebound" (PCon "False") (PVar "body2"))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "body2"))) (arm (PCon "None") () (EVar "e"))))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PAs "e" (PCon "CLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "stmts")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CBlock") (EBinOp "++" (EVar "stmts") (EListLit (EApp (EVar "CSExpr") (EVar "body")))))))) (EApp (EApp (EApp (EApp (EVar "splitTuple") (EFieldAccess (EVar "facts") "store")) (EVar "pats")) (EVar "rhs")) (EVar "body")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "scrutineeLet") (EFieldAccess (EVar "facts") "store")) (EVar "fires")) (EApp (EApp (EApp (EVar "bindStmts") (EVar "facts")) (EVar "fires")) (EApp (EApp (EApp (EVar "stepStmts") (EVar "facts")) (EVar "fires")) (EVar "stmts"))))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PVar "scope") (PAs "e" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EMatch (EApp (EApp (EApp (EApp (EVar "knownDecision") (EVar "facts")) (EVar "scrut")) (EVar "arms")) (EVar "tree")) (arm (PCon "Some" (PVar "known")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "known"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "caseOfCase") (EVar "facts")) (EVar "scope")) (EVar "arms")) (EVar "tree")) (EVar "scrut")) (arm (PCon "Some" (PVar "out")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out"))) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EApp (EApp (EVar "topLevelDecision") (EVar "facts")) (EVar "scope")) (EVar "scrut")) (EVar "arms")) (EVar "tree")))))))))
(DFunDef false "step" (PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "headTemp" (TyCon "String"))
(DFunDef false "headTemp" () (ELit (LString "$head")))
(DTypeSig false "stepHeld" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "stepHeld" ((PVar "facts") (PVar "fires") (PVar "scope") (PVar "e")) (EBlock (DoLet false true (PVar "round") (ELam ((PVar "own")) (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EVar "step") (EVar "facts")) (EVar "own"))) (EVar "scope")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "walkHeld") (EFieldAccess (EVar "facts") "store")) (ELam ((PVar "h")) (EFieldAccess (EVar "h") "heStepped"))) (EVar "round")) (EVar "fires")) (EVar "e")))))
(DTypeSig false "knownBool" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "knownBool" (PWild (PCon "CLit" (PCon "LBool" (PVar "b")))) (EApp (EVar "Some") (EVar "b")))
(DFunDef false "knownBool" (PWild (PCon "CVar" (PLit (LString "True")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "True")))
(DFunDef false "knownBool" (PWild (PCon "CVar" (PLit (LString "False")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "False")))
(DFunDef false "knownBool" ((PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "coreOtherwise")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "Some") (EVar "True")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "knownBool" (PWild PWild) (EVar "None"))
(DTypeSig true "coreOtherwise" (TyCon "String"))
(DFunDef false "coreOtherwise" () (EApp (EApp (EVar "encodePair") (EVar "preludeModuleId")) (ELit (LString "otherwise"))))
(DTypeSig false "sameScrutinee" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "sameScrutinee" ((PVar "ctors") (PAs "e" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "sameArms") (EVar "ctors")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))))
(DFunDef false "sameScrutinee" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "sameArms" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "sameArms" ((PVar "ctors") (PVar "scrut") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "rebuilt") (EApp (EApp (EVar "rebuiltAt") (EVar "ctors")) (EApp (EApp (EVar "flatMap") (EVar "altOwner")) (EVar "arms")))) (DoLet false false (PVar "numbered") (EApp (EVar "indexed") (EVar "arms"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findMap") (EVar "rebuilt")) (EVar "numbered"))) (ELam ((PVar "field")) (EMatch (EVar "scrut") (arm (PCon "CVar" PWild PWild) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "sameArm") (EVar "rebuilt")) (EVar "scrut"))) (EVar "numbered"))) (EVar "tree")))) (arm PWild () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "CVar") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "field"))) (ELit (LString "$same")))) (EVar "AGlobal"))) (DoExpr (EApp (EVar "Some") (EApp (EVar "CBlock") (EListLit (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "field"))) (ELit (LString "$same")))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "scrut")) (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "CDecision") (EVar "named")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "sameArm") (EVar "rebuilt")) (EVar "named"))) (EVar "numbered"))) (EVar "tree")))))))))))))))
(DTypeSig false "rebuiltAt" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "rebuiltAt" ((PVar "ctors") (PVar "shared") (PTuple (PVar "i") (PVar "arm"))) (EIf (EApp (EApp (EVar "elem") (EVar "i")) (EVar "shared")) (EVar "None") (EApp (EApp (EVar "rebuiltField") (EVar "ctors")) (EVar "arm"))))
(DTypeSig false "altOwner" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "altOwner" ((PCon "CArmAlt" PWild PWild (PVar "owner"))) (EListLit (EVar "owner")))
(DFunDef false "altOwner" (PWild) (EListLit))
(DTypeSig false "sameArm" (TyFun (TyFun (TyTuple (TyCon "Int") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "CExpr") (TyFun (TyTuple (TyCon "Int") (TyCon "CArm")) (TyCon "CArm")))))
(DFunDef false "sameArm" ((PVar "rebuilt") (PVar "named") (PTuple (PVar "i") (PAs "arm" (PCon "CArm" (PCon "PCon" (PVar "c") (PVar "org") (PVar "pats")) PWild PWild)))) (EIf (EApp (EVar "isSome") (EApp (EVar "rebuilt") (ETuple (EVar "i") (EVar "arm")))) (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "PWild"))) (EVar "pats")))) (EListLit)) (EVar "named")) (EVar "arm")))
(DFunDef false "sameArm" (PWild PWild (PTuple PWild (PVar "arm"))) (EVar "arm"))
(DTypeSig false "rebuiltField" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "rebuiltField" ((PVar "ctors") (PCon "CArm" (PCon "PCon" (PVar "c") PWild (PAs "pats" (PCons (PCon "PVar" (PVar "x") PWild PWild) PWild))) (PList) (PCon "CApp" (PCon "CVar" (PVar "c2") PWild) (PVar "args") PWild))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c2") (EVar "c")) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EVar "length") (EVar "pats"))))) (EBinOp "==" (EApp (EVar "length") (EVar "args")) (EApp (EVar "length") (EVar "pats")))) (EApp (EApp (EVar "all") (EVar "sameField")) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "p") (PVar "a")) (ETuple (EVar "p") (EVar "a")))) (EVar "pats")) (EVar "args")))) (EApp (EVar "Some") (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "rebuiltField" (PWild PWild) (EVar "None"))
(DTypeSig false "sameField" (TyFun (TyTuple (TyCon "Pat") (TyCon "CExpr")) (TyCon "Bool")))
(DFunDef false "sameField" ((PTuple (PCon "PVar" (PVar "x") PWild PWild) (PCon "CVar" (PVar "y") PWild))) (EBinOp "==" (EVar "x") (EVar "y")))
(DFunDef false "sameField" (PWild) (EVar "False"))
(DTypeSig false "knownDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "knownDecision" ((PVar "facts") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EApp (EApp (EVar "knownArm") (EVar "facts")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))))
(DTypeSig false "knownArm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "CExpr"))))))))
(DFunDef false "knownArm" ((PVar "facts") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "knownCtor") (EFieldAccess (EVar "facts") "ctors")) (EVar "scrut"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ctor") (PVar "args")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (ELam ((PVar "arm")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "fieldsBlock") (EFieldAccess (EVar "facts") "store")) (EVar "ctor")) (EVar "args")) (EVar "arm"))) (ELam ((PVar "out")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "out"))))))))))))))
(DTypeSig false "knownCtor" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "CExpr")))))))
(DFunDef false "knownCtor" ((PVar "ctors") (PCon "CVar" (PVar "c") PWild)) (EMatch (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (arm (PCon "Some" (PLit (LInt 0))) () (EApp (EVar "Some") (ETuple (EVar "c") (EListLit)))) (arm PWild () (EVar "None"))))
(DFunDef false "knownCtor" ((PVar "ctors") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EVar "length") (EVar "args")))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "args")))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "args"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "knownCtor" (PWild PWild) (EVar "None"))
(DTypeSig false "selectedLeaf" (TyFun (TyCon "String") (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "selectedLeaf" ((PVar "ctor") (PCon "CTSwitch" (PVar "branches") (PVar "dflt"))) (EIf (EApp (EApp (EVar "all") (EVar "conBranch")) (EVar "branches")) (EApp (EVar "leafOf") (EApp (EApp (EVar "optionOr") (EVar "dflt")) (EApp (EApp (EVar "findMap") (EApp (EVar "branchFor") (EVar "ctor"))) (EVar "branches")))) (EVar "None")))
(DFunDef false "selectedLeaf" ((PVar "ctor") (PCon "CTDrop" (PVar "t"))) (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "t")))
(DFunDef false "selectedLeaf" (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EVar "Some") (EVar "i")))
(DFunDef false "selectedLeaf" (PWild PWild) (EVar "None"))
(DTypeSig false "leafOf" (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "leafOf" ((PCon "CTLeaf" (PVar "i"))) (EApp (EVar "Some") (EVar "i")))
(DFunDef false "leafOf" ((PCon "CTDrop" (PVar "t"))) (EApp (EVar "leafOf") (EVar "t")))
(DFunDef false "leafOf" (PWild) (EVar "None"))
(DTypeSig false "conBranch" (TyFun (TyCon "CTBranch") (TyCon "Bool")))
(DFunDef false "conBranch" ((PCon "CTBranch" (PCon "HCon" PWild PWild) PWild)) (EVar "True"))
(DFunDef false "conBranch" (PWild) (EVar "False"))
(DTypeSig false "branchFor" (TyFun (TyCon "String") (TyFun (TyCon "CTBranch") (TyApp (TyCon "Option") (TyCon "CTree")))))
(DFunDef false "branchFor" ((PVar "ctor") (PCon "CTBranch" (PCon "HCon" (PVar "c") PWild) (PVar "t"))) (EIf (EBinOp "==" (EVar "c") (EVar "ctor")) (EApp (EVar "Some") (EVar "t")) (EVar "None")))
(DFunDef false "branchFor" (PWild PWild) (EVar "None"))
(DTypeSig false "fieldsBlock" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "fieldsBlock" ((PVar "st") (PVar "ctor") (PVar "args") (PCon "CArm" (PCon "PCon" (PVar "c") PWild (PVar "pats")) (PList) (PVar "body"))) (EIf (EBinOp "==" (EVar "c") (EVar "ctor")) (EApp (EApp (EApp (EApp (EVar "boundBlock") (EVar "st")) (EVar "pats")) (EVar "args")) (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "fieldsBlock" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "boundBlock" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "boundBlock" ((PVar "st") (PVar "pats") (PVar "args") (PVar "body")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "pats")) (EApp (EVar "length") (EVar "args"))) (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EApp (EVar "laterFree") (EVar "st")) (EVar "pats")) (EVar "args"))) (EApp (EVar "Some") (EApp (EVar "CBlock") (EBinOp "++" (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "args")) (EListLit (EApp (EVar "CSExpr") (EVar "body")))))) (EVar "None")))
(DData Private "Rebound" () ((variant "Rebound" (ConNamed (field "keepsLet" (TyCon "Bool")) (field "continuation" (TyCon "CExpr"))))) ())
(DTypeSig false "bindingRule" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Rebound")))))))
(DFunDef false "bindingRule" ((PVar "facts") (PVar "x") (PVar "rhs") (PVar "body")) (EMatch (EApp (EApp (EApp (EApp (EVar "reboundParts") (EVar "facts")) (EVar "x")) (EVar "rhs")) (EListLit (EVar "body"))) (arm (PCon "Some" (PTuple (PVar "keeps") (PList (PCon "Some" (PVar "body2"))))) () (EApp (EVar "Some") (EApp (EApp (EVar "Rebound") (EVar "keeps")) (EVar "body2")))) (arm PWild () (EVar "None"))))
(DTypeSig false "reboundParts" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))))
(DFunDef false "reboundParts" ((PVar "facts") (PVar "x") (PAs "rhs" (PCon "CLam" PWild PWild)) (PVar "parts")) (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "readsAcross") (EFieldAccess (EVar "facts") "store")) (EVar "x")) (EVar "parts")) (ELit (LInt 1))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "anyChanged") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "takeLambda") (EFieldAccess (EVar "facts") "store")) (EVar "x")) (EVar "rhs"))) (EVar "parts")))) (ELam ((PVar "out")) (EApp (EVar "Some") (ETuple (EVar "False") (EVar "out")))))))
(DFunDef false "reboundParts" ((PVar "facts") (PVar "x") (PVar "rhs") (PVar "parts")) (ELet false (PVar "st") (EFieldAccess (EVar "facts") "store") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "knownCtor") (EFieldAccess (EVar "facts") "ctors")) (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ctor") (PVar "args")) () (ELet false (PVar "value") (EApp (EApp (EVar "isValue") (EFieldAccess (EVar "facts") "ctors")) (EVar "rhs")) (ELet false (PVar "moved") (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "any") (EVar "isLambda")) (EVar "args")) (EVar "value")) (EBinOp "==" (EApp (EApp (EApp (EVar "readsAcross") (EVar "st")) (EVar "x")) (EVar "parts")) (ELit (LInt 1)))) (ELet false (PVar "bound") (EApp (EApp (EVar "Bound") (EVar "ctor")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "fieldRead") (EVar "st")) (EVar "moved"))) (EVar "args"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "anyChanged") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "throughBinding") (EVar "st")) (EVar "x")) (EVar "bound"))) (EVar "parts")))) (ELam ((PVar "out")) (ELet false (PVar "after") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "part") (PVar "part2")) (EApp (EApp (EVar "optionOr") (EVar "part")) (EVar "part2")))) (EVar "parts")) (EVar "out")) (EApp (EVar "Some") (ETuple (EBinOp "||" (EApp (EVar "not") (EVar "value")) (EApp (EApp (EVar "any") (EApp (EApp (EVar "mentions") (EVar "st")) (EListLit (EVar "x")))) (EVar "after"))) (EVar "out")))))))))))))))
(DTypeSig false "readsAcross" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Int")))))
(DFunDef false "readsAcross" ((PVar "st") (PVar "x") (PVar "parts")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "part")) (EBinOp "+" (EVar "n") (EApp (EApp (EApp (EVar "readCount") (EVar "st")) (EVar "x")) (EVar "part"))))) (ELit (LInt 0))) (EVar "parts")))
(DTypeSig false "anyChanged" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "CExpr"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "anyChanged" ((PVar "parts")) (EIf (EApp (EApp (EVar "any") (EVar "isSome")) (EVar "parts")) (EApp (EVar "Some") (EVar "parts")) (EVar "None")))
(DTypeSig false "takeLambda" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "takeLambda" ((PVar "st") (PVar "x") (PVar "lam") (PVar "part")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "applyOnce") (EVar "st")) (EVar "x")) (EVar "lam")) (EVar "omEmpty")) (EVar "part")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "placeIfOnce") (EVar "st")) (EVar "x")) (EVar "lam")) (EVar "part"))) (arm (PVar "applied") () (EVar "applied"))))
(DTypeSig false "bindStmts" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "bindStmts" ((PVar "facts") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "go" (clause ((PVar "decided") (PCons (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "x") PWild PWild) (PVar "rhs"))) (PAs "rest" (PCons PWild PWild)))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "knownCtor") (EFieldAccess (EVar "facts") "ctors")) (EVar "rhs"))) (EBlock (DoLet false false (PVar "names") (EMatch (EVar "decided") (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EApp (EApp (EVar "decidedIn") (EFieldAccess (EVar "facts") "store")) (EApp (EVar "CBlock") (EBinOp "::" (EVar "s") (EVar "rest"))))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "names")) (EApp (EApp (EApp (EApp (EApp (EVar "bindOne") (EApp (EVar "Some") (EVar "names"))) (EVar "s")) (EVar "x")) (EVar "rhs")) (EVar "rest")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "names"))) (EVar "rest")))))) (EIf (EApp (EVar "isLambda") (EVar "rhs")) (EApp (EApp (EApp (EApp (EApp (EVar "bindOne") (EVar "decided")) (EVar "s")) (EVar "x")) (EVar "rhs")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PVar "decided") (PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EVar "decided")) (EVar "rest")))) (clause (PWild (PList)) (EListLit))) (lgb "bindOne" (clause ((PVar "decided") (PVar "s") (PVar "x") (PVar "rhs") (PVar "rest")) (EMatch (EApp (EApp (EApp (EApp (EVar "bindingRule") (EVar "facts")) (EVar "x")) (EVar "rhs")) (EApp (EVar "CBlock") (EVar "rest"))) (arm (PCon "Some" (PCon "Rebound" (PCon "True") (PCon "CBlock" (PVar "rest2")))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EVar "decided")) (EVar "rest2"))))) (arm (PCon "Some" (PCon "Rebound" (PCon "False") (PCon "CBlock" (PVar "rest2")))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EVar "go") (EVar "decided")) (EVar "rest2")))) (arm PWild () (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EVar "decided")) (EVar "rest")))))))) (EMatch (EApp (EApp (EVar "placeLambdas") (EVar "facts")) (EVar "stmts")) (arm (PCon "Some" (PTuple (PVar "placed") (PVar "count"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (EVar "count")))) (DoExpr (EVar "placed")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "filterMap") (EApp (EVar "ctorLet") (EFieldAccess (EVar "facts") "ctors"))) (EVar "stmts")) (arm (PCons PWild (PCons PWild (PCons PWild (PCons PWild PWild)))) () (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "openLast") (EFieldAccess (EVar "facts") "store")) (EVar "stmts"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "bindByReader") (EVar "facts")) (EVar "fires")) (EVar "opened")) (arm (PCon "Some" (PVar "out")) () (EVar "out")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (EApp (EApp (EVar "decidedIn") (EFieldAccess (EVar "facts") "store")) (EApp (EVar "CBlock") (EVar "stmts"))))) (EVar "opened"))))))) (arm PWild () (EApp (EApp (EVar "go") (EVar "None")) (EVar "stmts"))))))))
(DData Private "Readers" () ((variant "Readers" (ConNamed (field "rdStmts" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "CStmt")))) (field "rdAt" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) (field "rdBinds" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "rdStore" (TyCon "Store"))))) ())
(DTypeSig false "bindByReader" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "bindByReader" ((PVar "facts") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "taken" (clause ((PVar "rd")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "bindAt") (EVar "facts")) (EVar "fires")) (EVar "rd"))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EApp (EVar "length") (EVar "stmts")) (ELit (LInt 1))) false))) (DoExpr (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "entries") (EUnOp "!" (EFieldAccess (EVar "rd") "rdStmts"))))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readersOf") (EFieldAccess (EVar "facts") "store")) (EVar "stmts"))) (ELam ((PVar "rd")) (EApp (EVar "Some") (EApp (EVar "taken") (EVar "rd")))))))
(DTypeSig false "readersOf" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyCon "Readers")))))
(DFunDef false "readersOf" ((PVar "st") (PVar "stmts")) (ELet false (PVar "numbered") (EApp (EVar "indexed") (EVar "stmts")) (ELet false (PVar "bound") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "i") (PVar "s"))) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "i")))) (EApp (EVar "stmtBinders") (EVar "s"))))) (EVar "numbered")) (ELet false (PVar "binds") (EApp (EApp (EVar "omFromPairs") (EVar "bound")) (EVar "omEmpty")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "omSize") (EVar "binds")) (EApp (EVar "length") (EVar "bound"))) (EApp (EApp (EVar "any") (EVar "changesState")) (EVar "stmts"))) (EVar "None") (EApp (EVar "Some") (ELit LUnit)))) (ELam (PWild) (ELet false (PVar "rd") (ERecordCreate "Readers" ((fa "rdStmts" (EApp (EVar "Ref") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "i") (PVar "s"))) (EApp (EApp (EApp (EVar "insert") (EVar "i")) (EVar "s")) (EVar "m")))) (EVar "empty")) (EVar "numbered")))) (fa "rdAt" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "rdBinds" (EVar "binds")) (fa "rdStore" (EVar "st")))) (EIf (EApp (EApp (EVar "all") (EApp (EVar "noteStmt") (EVar "rd"))) (EVar "numbered")) (EApp (EVar "Some") (EVar "rd")) (EVar "None")))))))))
(DTypeSig false "changesState" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "changesState" ((PVar "s")) (EBinOp "||" (EApp (EVar "assigns") (EVar "s")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EVar "assignsHere") (EVar "e"))))) (EVar "False")) (EApp (EVar "stmtExpr") (EVar "s")))))
(DTypeSig false "assignsHere" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "assignsHere" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EVar "assigns")) (EVar "stmts")))
(DFunDef false "assignsHere" (PWild) (EVar "False"))
(DTypeSig false "noteStmt" (TyFun (TyCon "Readers") (TyFun (TyTuple (TyCon "Int") (TyCon "CStmt")) (TyCon "Bool"))))
(DFunDef false "noteStmt" ((PVar "rd") (PTuple (PVar "i") (PVar "s"))) (EBlock (DoLet false false (PVar "own") (EMatch (EVar "s") (arm (PCon "CSLet" (PCon "True") PWild PWild) () (EVar "i")) (arm PWild () (EBinOp "-" (EVar "i") (ELit (LInt 1)))))) (DoLet false false (PVar "inOrder") (EApp (EVar "Ref") (EVar "True"))) (DoLet false true (PVar "note") (ELam ((PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "rd") "rdBinds")) (arm (PCon "Some" (PVar "at")) () (EIf (EBinOp ">" (EVar "at") (EVar "own")) (EApp (EApp (EVar "$setRef") (EVar "inOrder")) (EVar "False")) (EApp (EApp (EApp (EVar "addReader") (EVar "rd")) (EVar "i")) (EVar "x")))) (arm (PCon "None") () (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "each") (EVar "note")) (EApp (EApp (EVar "mentioned") (EFieldAccess (EVar "rd") "rdStore")) (EApp (EVar "stmtExpr") (EVar "s"))))) (DoExpr (EUnOp "!" (EVar "inOrder")))))
(DTypeSig false "addReader" (TyFun (TyCon "Readers") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "addReader" ((PVar "rd") (PVar "i") (PVar "x")) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "optionOr") (EVar "empty")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdAt"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rd") "rdAt")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "insert") (EVar "i")) (ELit LUnit)) (EVar "at"))) (EUnOp "!" (EFieldAccess (EVar "rd") "rdAt")))))))
(DTypeSig false "mentioned" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mentioned" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EApp (EVar "omKeys") (EFieldAccess (EVar "h") "heReads")) (EVar "acc"))) (arm (PCon "None") () (EMatch (EApp (EVar "readName") (EVar "node")) (arm (PCon "Some" (PVar "x")) () (EBinOp "::" (EVar "x") (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))))) (EListLit)) (EVar "e")))
(DTypeSig false "bindAt" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Readers") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "bindAt" ((PVar "facts") (PVar "fires") (PVar "rd") (PVar "i")) (EMatch (EApp (EApp (EVar "M.get") (EVar "i")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdStmts"))) (arm (PCon "Some" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "x") PWild PWild) (PVar "rhs"))) ((GBool (EApp (EApp (EVar "readThroughLet") (EVar "facts")) (EVar "rhs")))) (EBlock (DoLet false false (PVar "at") (EApp (EVar "keys") (EApp (EApp (EVar "optionOr") (EVar "empty")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdAt")))))) (DoLet false false (PVar "parts") (EApp (EApp (EVar "filterMap") (ELam ((PVar "j")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "CBlock") (EListLit (EVar "s"))))) (EApp (EApp (EVar "M.get") (EVar "j")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdStmts")))))) (EVar "at"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "reboundParts") (EVar "facts")) (EVar "x")) (EVar "rhs")) (EVar "parts")) (arm (PCon "Some" (PTuple (PVar "keeps") (PVar "out"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (ELit (LInt 1))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "mentioned") (EFieldAccess (EVar "rd") "rdStore")) (EVar "rhs"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "j") (PVar "part"))) (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "setStmt") (EVar "rd")) (EVar "j")) (EVar "names"))) (EVar "part")))) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "j") (PVar "part")) (ETuple (EVar "j") (EVar "part")))) (EVar "at")) (EVar "out")))) (DoExpr (EIf (EApp (EVar "not") (EVar "keeps")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rd") "rdStmts")) (EApp (EApp (EVar "delete") (EVar "i")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdStmts")))) (ELit LUnit))))) (arm (PCon "None") () (ELit LUnit)))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "readThroughLet" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "readThroughLet" ((PVar "facts") (PVar "rhs")) (EBinOp "||" (EApp (EVar "isLambda") (EVar "rhs")) (EApp (EVar "isSome") (EApp (EApp (EVar "knownCtor") (EFieldAccess (EVar "facts") "ctors")) (EVar "rhs")))))
(DTypeSig false "setStmt" (TyFun (TyCon "Readers") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "setStmt" ((PVar "rd") (PVar "j") (PVar "names") (PCon "CBlock" (PList (PVar "s")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rd") "rdStmts")) (EApp (EApp (EApp (EVar "insert") (EVar "j")) (EVar "s")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdStmts"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "rd") "rdBinds")) (EApp (EApp (EApp (EVar "addReader") (EVar "rd")) (EVar "j")) (EVar "x")) (ELit LUnit)))) (EVar "names")))))
(DFunDef false "setStmt" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "simplify: a rule left a statement another shape"))))
(DTypeSig false "openLast" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "openLast" ((PVar "st") (PVar "stmts")) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "last")) (PVar "revLead")) () (EApp (EVar "reverseL") (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EVar "opened") (EVar "st")) (EVar "last"))) (EVar "revLead")))) (arm PWild () (EVar "stmts"))))
(DTypeSig false "isValue" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isValue" (PWild (PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "isValue" (PWild (PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isValue" (PWild (PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isValue" ((PVar "ctors") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "isValue") (EVar "ctors")) (EVar "e")))
(DFunDef false "isValue" ((PVar "ctors") (PVar "e")) (EMatch (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EVar "e")) (arm (PCon "Some" (PTuple PWild (PVar "args"))) () (EApp (EApp (EVar "all") (EApp (EVar "isValue") (EVar "ctors"))) (EVar "args"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "throughBinding" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "Bound") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "throughBinding" ((PVar "st") (PVar "x") (PVar "bound") (PVar "body")) (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EApp (EVar "decidesOn") (EVar "st")) (EVar "x")) (EVar "body"))) (EApp (EApp (EVar "assignsAny") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "boundNames") (EVar "st")) (EVar "bound")))) (EVar "body"))) (EVar "None") (EApp (EApp (EApp (EApp (EVar "rewriteOnce") (EVar "st")) (EVar "x")) (EApp (EApp (EApp (EVar "readThrough") (EVar "st")) (EVar "x")) (EVar "bound"))) (EVar "body"))))
(DTypeSig false "rewriteOnce" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "rewriteOnce" ((PVar "st") (PVar "x") (PVar "f") (PVar "body")) (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EApp (EVar "rewriteInto") (EVar "st")) (EApp (EVar "readsName") (EVar "x"))) (EApp (EVar "f") (EVar "done"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "done")) (EApp (EVar "Some") (EVar "out")) (EVar "None")))))
(DTypeSig false "readThrough" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "Bound") (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "readThrough" ((PVar "st") (PVar "x") (PVar "bound") (PVar "done") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CVar" (PVar "y") PWild) (PVar "arms") (PVar "tree")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "y") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "selectThrough") (EVar "st")) (EVar "bound")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "scope"))) (EVar "arms")) (EVar "tree")) (arm (PCon "Some" (PVar "out")) () (EApp (EApp (EVar "block") (EVar "done")) (EVar "out"))) (arm (PCon "None") () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readThrough" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "boundNames" (TyFun (TyCon "Store") (TyFun (TyCon "Bound") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "boundNames" ((PVar "st") (PCon "Bound" PWild (PVar "reads"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "readNames") (EVar "st"))) (EVar "reads")))
(DTypeSig false "readNames" (TyFun (TyCon "Store") (TyFun (TyCon "FieldRead") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "readNames" (PWild (PCon "ReadAtom" (PVar "a"))) (EApp (EVar "atomNames") (EVar "a")))
(DFunDef false "readNames" ((PVar "st") (PCon "ReadLam" (PVar "lam") PWild)) (EApp (EApp (EVar "freeIn") (EVar "st")) (EVar "lam")))
(DFunDef false "readNames" (PWild (PCon "ReadNone")) (EListLit))
(DTypeSig false "topLevelDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "topLevelDecision" ((PVar "facts") (PVar "scope") (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "facts") "values"))) (ELam ((PVar "bound")) (EApp (EApp (EApp (EApp (EApp (EVar "selectThrough") (EFieldAccess (EVar "facts") "store")) (EVar "bound")) (EVar "scope")) (EVar "arms")) (EVar "tree")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "topLevelDecision" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "valueArm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "CExpr")))))))))
(DFunDef false "valueArm" ((PVar "facts") (PVar "scope") (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "facts") "values"))) (ELam ((PVar "bound")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "selectThrough") (EFieldAccess (EVar "facts") "store")) (EVar "bound")) (EVar "scope")) (EVar "arms")) (EVar "tree"))) (ELam ((PVar "out")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EApp (EVar "boundCtor") (EVar "bound"))) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "out"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "valueArm" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "boundCtor" (TyFun (TyCon "Bound") (TyCon "String")))
(DFunDef false "boundCtor" ((PCon "Bound" (PVar "ctor") PWild)) (EVar "ctor"))
(DTypeSig false "selectThrough" (TyFun (TyCon "Store") (TyFun (TyCon "Bound") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "selectThrough" ((PVar "st") (PCon "Bound" (PVar "ctor") (PVar "reads")) (PVar "outer") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (ELam ((PVar "arm")) (EApp (EApp (EApp (EApp (EApp (EVar "readArm") (EVar "st")) (EVar "ctor")) (EVar "reads")) (EVar "outer")) (EVar "arm")))))))
(DTypeSig false "readArm" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldRead")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "readArm" ((PVar "st") (PVar "ctor") (PVar "reads") (PVar "outer") (PCon "CArm" (PCon "PCon" (PVar "c") PWild (PVar "pats")) (PList) (PVar "body"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "ctor")) (EBinOp "==" (EApp (EVar "length") (EVar "pats")) (EApp (EVar "length") (EVar "reads")))) (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "readFields") (EVar "st")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "outer"))) (EVar "pats")) (EVar "reads")) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lets") (PVar "body2")) () (EApp (EVar "Some") (EApp (EVar "CBlock") (EBinOp "++" (EVar "lets") (EListLit (EApp (EVar "CSExpr") (EVar "body2")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readArm" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "readFields" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "FieldRead")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr")))))))))
(DFunDef false "readFields" ((PVar "st") (PVar "inner") (PVar "pats0") (PVar "reads0") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "pat") (PVar "pats")) (PCons (PVar "read") (PVar "reads"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "pats")) (EVar "reads"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lets") (PVar "body2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "readField") (EVar "st")) (EVar "inner")) (EVar "pat")) (EVar "read")) (EVar "lets")) (EVar "body2"))))))) (clause (PWild PWild) (EApp (EVar "Some") (ETuple (EListLit) (EVar "body")))))) (EApp (EApp (EVar "go") (EVar "pats0")) (EVar "reads0"))))
(DTypeSig false "readField" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyFun (TyCon "FieldRead") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr"))))))))))
(DFunDef false "readField" (PWild PWild (PCon "PWild") PWild (PVar "lets") (PVar "body")) (EApp (EVar "Some") (ETuple (EVar "lets") (EVar "body"))))
(DFunDef false "readField" (PWild (PVar "inner") (PAs "pat" (PCon "PVar" PWild PWild PWild)) (PCon "ReadAtom" (PVar "a")) (PVar "lets") (PVar "body")) (EIf (EApp (EApp (EVar "capturedIn") (EVar "inner")) (EVar "a")) (EVar "None") (EApp (EVar "Some") (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "a")) (EVar "lets")) (EVar "body")))))
(DFunDef false "readField" ((PVar "st") PWild (PCon "PVar" (PVar "p") PWild PWild) PWild (PVar "lets") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "mentions") (EVar "st")) (EListLit (EVar "p"))) (EVar "body"))) (EApp (EVar "Some") (ETuple (EVar "lets") (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readField" ((PVar "st") (PVar "inner") (PCon "PVar" (PVar "p") PWild PWild) (PCon "ReadLam" (PVar "lam") (PCon "True")) (PVar "lets") (PVar "body")) (EApp (EApp (EVar "map") (ELam ((PVar "body2")) (ETuple (EVar "lets") (EVar "body2")))) (EApp (EApp (EApp (EApp (EApp (EVar "applyOnce") (EVar "st")) (EVar "p")) (EVar "lam")) (EVar "inner")) (EVar "body"))))
(DFunDef false "readField" (PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "applyOnce" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "applyOnce" ((PVar "st") (PVar "x") (PAs "lam" (PCon "CLam" (PVar "pats") (PVar "lamBody"))) (PVar "outer") (PVar "body")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "readCount") (EVar "st")) (EVar "x")) (EVar "body")) (ELit (LInt 1))) (EBlock (DoLet false false (PVar "free") (EApp (EApp (EVar "freeIn") (EVar "st")) (EVar "lam"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "outer")))) (EVar "free")) (EApp (EApp (EVar "assignsAny") (EVar "free")) (EVar "body"))) (EVar "None") (EApp (EApp (EApp (EApp (EVar "rewriteOnce") (EVar "st")) (EVar "x")) (EApp (EApp (EApp (EApp (EApp (EVar "applyAt") (EVar "st")) (EVar "x")) (EVar "pats")) (EVar "lamBody")) (EVar "free"))) (EVar "body"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "applyOnce" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig true "placeOnce" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "placeOnce" () (EApp (EVar "placeIfOnce") (EApp (EVar "noStore") (ELit LUnit))))
(DTypeSig false "placeIfOnce" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "placeIfOnce" ((PVar "st") (PVar "x") (PVar "lam") (PVar "body")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "readCount") (EVar "st")) (EVar "x")) (EVar "body")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EApp (EVar "outsideReads") (EVar "st")) (EVar "x")) (EVar "body")) (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "free") (EApp (EApp (EVar "freeIn") (EVar "st")) (EVar "lam"))) (DoExpr (EIf (EApp (EApp (EVar "assignsAny") (EVar "free")) (EVar "body")) (EVar "None") (EApp (EApp (EApp (EApp (EVar "rewriteOnce") (EVar "st")) (EVar "x")) (EApp (EApp (EApp (EVar "placeAt") (EVar "x")) (EVar "lam")) (EVar "free"))) (EVar "body"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "placeAt" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "placeAt" ((PVar "x") (PVar "lam") (PVar "free") (PVar "done") (PVar "scope") (PCon "CVar" (PVar "y") PWild)) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "y") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")))) (EVar "free")))) (EApp (EApp (EVar "block") (EVar "done")) (EVar "lam")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "placeAt" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "outsideReads" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "outsideReads" ((PVar "st") (PVar "x") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PCon "CLam" PWild PWild)) (ELit (LInt 0))) (clause ((PCon "CLetGroup" PWild (PVar "body"))) (EApp (EVar "go") (EVar "body"))) (clause ((PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EIf (EApp (EApp (EVar "readsName") (EVar "x")) (EVar "h")) (EApp (EVar "go") (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h"))) (ELit (LInt 0)))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "foldKids") (ELam ((PVar "n") (PVar "kid")) (EBinOp "+" (EVar "n") (EApp (EVar "go") (EVar "kid"))))) (EIf (EApp (EApp (EVar "touches") (EListLit (EVar "x"))) (EVar "e")) (ELit (LInt 1)) (ELit (LInt 0)))) (EVar "e"))))))) (EApp (EVar "go") (EVar "e0"))))
(DTypeSig false "applyAt" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))))
(DFunDef false "applyAt" ((PVar "st") (PVar "x") (PVar "pats") (PVar "lamBody") (PVar "free") (PVar "done") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "f") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")))) (EVar "free")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EApp (EApp (EVar "block") (EVar "done")) (EVar "out")))) (EApp (EApp (EApp (EApp (EVar "boundBlock") (EVar "st")) (EVar "pats")) (EVar "args")) (EVar "lamBody")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "applyAt" (PWild PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "assignsAny" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "assignsAny" ((PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "assignsIn") (EVar "names")) (EVar "node"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "assignsIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "assignsIn" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "assignsIn" (PWild PWild) (EVar "False"))
(DTypeSig false "batchLeast" (TyCon "Int"))
(DFunDef false "batchLeast" () (ELit (LInt 4)))
(DData Private "ReadPlace" () ((variant "ReadPlace" (ConNamed (field "rpHead" (TyCon "Bool")) (field "rpUnder" (TyCon "Bool"))))) ())
(DData Private "Reads" () ((variant "Reads" (ConNamed (field "rsLets" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "rsCount" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "rsPlace" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ReadPlace")))) (field "rsReaders" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "rsCells" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rsOther" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Private "Placing" () ((variant "Placing" (ConNamed (field "plAt" (TyCon "Int")) (field "plLam" (TyCon "CExpr")) (field "plFree" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "plPlace" (TyCon "ReadPlace")) (field "plDone" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Private "Placer" () ((variant "Placer" (ConNamed (field "prLams" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Placing")))) (field "prBound" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "prTaken" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Placing"))))) (field "prNames" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "prCount" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "prStuck" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "prStore" (TyCon "Store"))))) ())
(DTypeSig false "placeLambdas" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Int"))))))
(DFunDef false "placeLambdas" ((PVar "facts") (PVar "stmts")) (ELet false (PVar "numbered") (EApp (EVar "indexed") (EVar "stmts")) (ELet false (PVar "lets") (EApp (EApp (EVar "filterMap") (EVar "lambdaLet")) (EVar "numbered")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "<" (EApp (EVar "length") (EVar "lets")) (EVar "batchLeast")) (EVar "None") (EApp (EVar "Some") (ELit LUnit)))) (ELam (PWild) (ELet false (PVar "cells") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EApp (EVar "ctorLet") (EFieldAccess (EVar "facts") "ctors"))) (EVar "stmts"))) (EVar "omEmpty")) (ELet false (PVar "reads") (EApp (EApp (EApp (EApp (EVar "readsOf") (EFieldAccess (EVar "facts") "store")) (EApp (EApp (EVar "omFromPairs") (EVar "lets")) (EVar "omEmpty"))) (EVar "cells")) (EVar "numbered")) (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "omSize") (EFieldAccess (EVar "reads") "rsLets")) (EApp (EVar "length") (EVar "lets"))) (EUnOp "!" (EFieldAccess (EVar "reads") "rsOther"))) (EVar "None") (EBlock (DoLet false false (PVar "once") (EApp (EVar "onceRead") (EVar "reads"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "once")) (ELit (LInt 0))) (EApp (EVar "Some") (ETuple (EVar "stmts") (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "pr") (ERecordCreate "Placer" ((fa "prLams" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "prBound" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "prTaken" (EApp (EVar "Ref") (EListLit))) (fa "prNames" (EFieldAccess (EVar "reads") "rsLets")) (fa "prCount" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "prStuck" (EApp (EVar "Ref") (EVar "False"))) (fa "prStore" (EFieldAccess (EVar "facts") "store"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "placeStmt") (EVar "pr")) (EVar "once")) (EUnOp "!" (EFieldAccess (EVar "reads") "rsReaders")))) (EVar "numbered"))) (DoExpr (EIf (EUnOp "!" (EFieldAccess (EVar "pr") "prStuck")) (EVar "None") (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "filterMap") (EApp (EVar "keptStmt") (EUnOp "!" (EFieldAccess (EVar "pr") "prLams")))) (EVar "out")) (EUnOp "!" (EFieldAccess (EVar "pr") "prCount"))))))))))))))))))
(DTypeSig false "lambdaLet" (TyFun (TyTuple (TyCon "Int") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "lambdaLet" ((PTuple (PVar "i") (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "x") PWild PWild) (PCon "CLam" PWild PWild)))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "i"))))
(DFunDef false "lambdaLet" (PWild) (EVar "None"))
(DTypeSig false "ctorLet" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CStmt") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "ctorLet" ((PVar "ctors") (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "x") PWild PWild) (PVar "rhs"))) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "x"))) (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EVar "rhs"))))
(DFunDef false "ctorLet" (PWild PWild) (EVar "None"))
(DTypeSig false "readsOf" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "CStmt"))) (TyCon "Reads"))))))
(DFunDef false "readsOf" ((PVar "st") (PVar "lets") (PVar "cells") (PVar "stmts")) (EBlock (DoLet false false (PVar "rs") (ERecordCreate "Reads" ((fa "rsLets" (EVar "lets")) (fa "rsCount" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "rsPlace" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "rsReaders" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "rsCells" (EVar "cells")) (fa "rsOther" (EApp (EVar "Ref") (EVar "False")))))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "scanStmt") (EVar "st")) (EVar "rs"))) (EVar "stmts"))) (DoExpr (EVar "rs"))))
(DTypeSig false "scanStmt" (TyFun (TyCon "Store") (TyFun (TyCon "Reads") (TyFun (TyTuple (TyCon "Int") (TyCon "CStmt")) (TyCon "Unit")))))
(DFunDef false "scanStmt" ((PVar "st") (PVar "rs") (PTuple (PVar "j") (PVar "stmt"))) (EIf (EApp (EApp (EVar "startsOther") (EVar "rs")) (EVar "stmt")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsOther")) (EVar "True")) (EApp (EApp (EApp (EApp (EApp (EVar "scanReads") (EVar "st")) (EVar "rs")) (EVar "j")) (EVar "False")) (EApp (EVar "stmtExpr") (EVar "stmt")))))
(DTypeSig false "startsOther" (TyFun (TyCon "Reads") (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "startsOther" (PWild (PCon "CSAssign" PWild PWild)) (EVar "True"))
(DFunDef false "startsOther" ((PVar "rs") (PCon "CSLet" PWild PWild (PCon "CVar" (PVar "x") PWild))) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "rs") "rsLets")))
(DFunDef false "startsOther" (PWild PWild) (EVar "False"))
(DTypeSig false "scanReads" (TyFun (TyCon "Store") (TyFun (TyCon "Reads") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "Unit")))))))
(DFunDef false "scanReads" ((PVar "st") (PVar "rs") (PVar "j") (PVar "under0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "under") (PCon "CApp" (PCon "CVar" (PVar "x") PWild) (PVar "args") PWild)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "noteRead") (EVar "rs")) (EVar "j")) (EVar "x")) (EApp (EApp (EVar "ReadPlace") (EVar "True")) (EVar "under")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "go") (EVar "under"))) (EVar "args"))))) (clause (PWild (PCon "CLam" PWild (PVar "body"))) (EApp (EApp (EVar "go") (EVar "True")) (EVar "body"))) (clause ((PVar "under") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "each") (EVar "goClause")) (EVar "clauses")))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "go") (EVar "under")) (EVar "body"))))) (clause ((PVar "under") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EIf (EBinOp "||" (EApp (EApp (EVar "readsKeyOf") (EFieldAccess (EVar "rs") "rsLets")) (EVar "h")) (EApp (EApp (EVar "readsKeyOf") (EFieldAccess (EVar "rs") "rsCells")) (EVar "h"))) (EApp (EApp (EVar "go") (EVar "under")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h"))) (ELit LUnit))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "noteOther") (EVar "rs")) (EVar "e"))) (DoExpr (EMatch (EApp (EVar "readName") (EVar "e")) (arm (PCon "Some" (PVar "x")) () (EApp (EApp (EApp (EApp (EVar "noteRead") (EVar "rs")) (EVar "j")) (EVar "x")) (EApp (EApp (EVar "ReadPlace") (EVar "False")) (EVar "under")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "foldKids") (ELam (PWild (PVar "kid")) (EApp (EApp (EVar "go") (EVar "under")) (EVar "kid")))) (ELit LUnit)) (EVar "e")))))))))) (lgb "goClause" (clause ((PCon "CClause" PWild (PVar "rhs"))) (EApp (EApp (EVar "go") (EVar "True")) (EVar "rhs"))))) (EApp (EApp (EVar "go") (EVar "under0")) (EVar "e0"))))
(DTypeSig false "noteOther" (TyFun (TyCon "Reads") (TyFun (TyCon "CExpr") (TyCon "Unit"))))
(DFunDef false "noteOther" ((PVar "rs") (PCon "CBlock" (PVar "stmts"))) (EIf (EApp (EApp (EVar "any") (EVar "assigns")) (EVar "stmts")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsOther")) (EVar "True")) (ELit LUnit)))
(DFunDef false "noteOther" ((PVar "rs") (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) PWild PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "rs") "rsCells")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsOther")) (EVar "True")) (ELit LUnit)))
(DFunDef false "noteOther" (PWild PWild) (ELit LUnit))
(DTypeSig false "noteRead" (TyFun (TyCon "Reads") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "ReadPlace") (TyCon "Unit"))))))
(DFunDef false "noteRead" ((PVar "rs") (PVar "j") (PVar "x") (PVar "place")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "rs") "rsLets")) (arm (PCon "Some" (PVar "i")) () (EBlock (DoExpr (EIf (EBinOp "<=" (EVar "j") (EVar "i")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsOther")) (EVar "True")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsCount")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "rs") "rsCount")))))) (EUnOp "!" (EFieldAccess (EVar "rs") "rsCount"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsPlace")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "place")) (EUnOp "!" (EFieldAccess (EVar "rs") "rsPlace"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsReaders")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "j"))) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "rs") "rsReaders"))))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "onceRead" (TyFun (TyCon "Reads") (TyApp (TyCon "OrdMap") (TyCon "ReadPlace"))))
(DFunDef false "onceRead" ((PVar "rs")) (EBlock (DoLet false false (PVar "counts") (EUnOp "!" (EFieldAccess (EVar "rs") "rsCount"))) (DoExpr (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "x") (PVar "place"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "counts")) (EApp (EVar "Some") (ELit (LInt 1)))) (EBinOp "||" (EFieldAccess (EVar "place") "rpHead") (EApp (EVar "not") (EFieldAccess (EVar "place") "rpUnder")))))) (EApp (EVar "entries") (EUnOp "!" (EFieldAccess (EVar "rs") "rsPlace"))))) (EVar "omEmpty")))))
(DTypeSig false "placeStmt" (TyFun (TyCon "Placer") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ReadPlace")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "Int") (TyCon "CStmt")) (TyTuple (TyCon "Int") (TyCon "CStmt")))))))
(DFunDef false "placeStmt" ((PVar "pr") (PVar "once") (PVar "readers") (PTuple (PVar "j") (PVar "stmt"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "pr") "prTaken")) (EListLit))) (DoLet false false (PVar "out") (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "j"))) (EVar "readers")) (EApp (EApp (EApp (EVar "placeIn") (EVar "pr")) (EVar "once")) (EVar "stmt")) (EVar "stmt"))) (DoExpr (EMatch (ETuple (EApp (EVar "lambdaLet") (ETuple (EVar "j") (EVar "stmt"))) (EVar "out")) (arm (PTuple (PCon "Some" (PTuple (PVar "x") PWild)) (PCon "CSLet" PWild PWild (PVar "lam"))) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "once")) (arm (PCon "Some" (PVar "place")) () (EBlock (DoLet false false (PVar "placing") (EApp (EApp (EApp (EApp (EApp (EVar "Placing") (EVar "j")) (EVar "lam")) (EApp (EApp (EApp (EVar "freeAfter") (EFieldAccess (EVar "pr") "prStore")) (EUnOp "!" (EFieldAccess (EVar "pr") "prTaken"))) (EApp (EVar "stmtExpr") (EVar "stmt")))) (EVar "place")) (EApp (EVar "Ref") (EVar "False")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "pr") "prLams")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "placing")) (EUnOp "!" (EFieldAccess (EVar "pr") "prLams"))))))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "n")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "pr") "prBound")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "j")) (EUnOp "!" (EFieldAccess (EVar "pr") "prBound")))))) (EApp (EVar "stmtBinders") (EVar "stmt")))) (DoExpr (ETuple (EVar "j") (EVar "out")))))
(DTypeSig false "placeIn" (TyFun (TyCon "Placer") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ReadPlace")) (TyFun (TyCon "CStmt") (TyCon "CStmt")))))
(DFunDef false "placeIn" ((PVar "pr") (PVar "once") (PVar "stmt")) (EBlock (DoLet false false (PVar "entered") (EApp (EVar "readsKeyOf") (EVar "once"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "rewriteInto") (EFieldAccess (EVar "pr") "prStore")) (EVar "entered")) (EApp (EVar "placeRead") (EVar "pr"))) (EVar "omEmpty")) (EApp (EVar "CBlock") (EListLit (EVar "stmt")))) (arm (PCon "CBlock" (PCons (PVar "s") PWild)) () (EVar "s")) (arm PWild () (EVar "stmt"))))))
(DTypeSig false "freeAfter" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Placing"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "freeAfter" ((PVar "st") (PVar "taken") (PVar "lam")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "x") (PVar "placing"))) (EApp (EApp (EVar "union") (EFieldAccess (EVar "placing") "plFree")) (EApp (EApp (EVar "omDelete") (EVar "x")) (EVar "acc"))))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "freeIn") (EVar "st")) (EVar "lam"))) (EVar "omEmpty"))) (EVar "taken")))
(DTypeSig false "placeRead" (TyFun (TyCon "Placer") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "placeRead" ((PVar "pr") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "x") PWild) (PVar "args") (PVar "site")))) (EMatch (EApp (EApp (EApp (EVar "placingAt") (EVar "pr")) (EVar "scope")) (EVar "x")) (arm (PCon "Some" (PAs "placing" (PRec "Placing" ((rf "plLam" (PCon "CLam" (PVar "pats") (PVar "body")))) false))) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "pats")) (EApp (EVar "length") (EVar "args"))) (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats"))) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "laterFree") (EFieldAccess (EVar "pr") "prStore")) (EVar "pats")) (EVar "args")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "pr") "prNames")))) (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "take") (EVar "pr")) (EVar "x")) (EVar "placing"))) (DoExpr (EApp (EVar "CBlock") (EBinOp "++" (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "args")) (EListLit (EApp (EVar "CSExpr") (EVar "body"))))))) (EApp (EApp (EVar "block") (EFieldAccess (EVar "pr") "prStuck")) (EVar "e"))) (EIf (EFieldAccess (EFieldAccess (EVar "placing") "plPlace") "rpUnder") (EVar "e") (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EApp (EVar "take") (EVar "pr")) (EVar "x")) (EVar "placing"))) (EVar "args")) (EVar "site"))))) (arm PWild () (EVar "e"))))
(DFunDef false "placeRead" ((PVar "pr") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "x") PWild))) (EMatch (EApp (EApp (EApp (EVar "placingAt") (EVar "pr")) (EVar "scope")) (EVar "x")) (arm (PCon "Some" (PVar "placing")) ((GBool (EApp (EVar "not") (EFieldAccess (EFieldAccess (EVar "placing") "plPlace") "rpHead")))) (EApp (EApp (EApp (EVar "take") (EVar "pr")) (EVar "x")) (EVar "placing"))) (arm PWild () (EVar "e"))))
(DFunDef false "placeRead" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "take" (TyFun (TyCon "Placer") (TyFun (TyCon "String") (TyFun (TyCon "Placing") (TyCon "CExpr")))))
(DFunDef false "take" ((PVar "pr") (PVar "x") (PVar "placing")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "placing") "plDone")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "pr") "prCount")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "pr") "prCount")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "pr") "prTaken")) (EBinOp "::" (ETuple (EVar "x") (EVar "placing")) (EUnOp "!" (EFieldAccess (EVar "pr") "prTaken"))))) (DoExpr (EFieldAccess (EVar "placing") "plLam"))))
(DTypeSig false "placingAt" (TyFun (TyCon "Placer") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Placing"))))))
(DFunDef false "placingAt" ((PVar "pr") (PVar "scope") (PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "pr") "prLams")))) (ELam ((PVar "placing")) (ELet false (PVar "rebound") (ELam ((PVar "n")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")) (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "n")) (EUnOp "!" (EFieldAccess (EVar "pr") "prBound")))) (EFieldAccess (EVar "placing") "plAt")))) (EIf (EBinOp "||" (EApp (EVar "rebound") (EVar "x")) (EApp (EApp (EVar "any") (EVar "rebound")) (EApp (EVar "omKeys") (EFieldAccess (EVar "placing") "plFree")))) (EVar "None") (EApp (EVar "Some") (EVar "placing")))))))
(DTypeSig false "keptStmt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Placing")) (TyFun (TyTuple (TyCon "Int") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyCon "CStmt")))))
(DFunDef false "keptStmt" ((PVar "lams") (PTuple (PVar "j") (PVar "stmt"))) (EMatch (EApp (EVar "lambdaLet") (ETuple (EVar "j") (EVar "stmt"))) (arm (PCon "Some" (PTuple (PVar "x") PWild)) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "lams")) (arm (PCon "Some" (PVar "placing")) ((GBool (EUnOp "!" (EFieldAccess (EVar "placing") "plDone")))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EVar "stmt"))))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "stmt")))))
(DTypeSig false "caseOfCase" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "caseOfCase" ((PVar "facts") (PVar "scope") (PVar "arms") (PVar "tree") (PVar "scrut")) (ELetGroup ((lgb "st" (clause () (EFieldAccess (EVar "facts") "store"))) (lgb "pushedRoot" (clause ((PVar "e")) (EIf (EApp (EVar "resultForm") (EVar "e")) (EApp (EApp (EVar "pushed") (EListLit)) (EVar "e")) (EVar "None")))) (lgb "pushed" (clause ((PVar "bound") (PAs "e" (PCon "CVar" PWild (PCon "ALocal" PWild PWild)))) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "pushed") (EVar "bound")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h")))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PVar "bound") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "yes"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "yes2") (PVar "picksYes")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "no"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "no2") (PVar "picksNo")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EVar "yes2")) (EVar "no2")) (EBinOp "++" (EVar "picksYes") (EVar "picksNo"))))))))))))) (clause ((PVar "bound") (PCon "CDecision" (PVar "s") (PVar "inner") (PVar "t"))) (ELet false (PVar "armBound") (EBinOp "++" (EVar "bound") (EApp (EApp (EVar "flatMap") (EVar "armBinders")) (EVar "inner"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EApp (EApp (EVar "map") (EApp (EVar "pushedArm") (EVar "armBound"))) (EVar "inner")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "inner2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CDecision") (EVar "s")) (EVar "inner2")) (EVar "t")) (EVar "picked"))))))))) (clause ((PVar "bound") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "result")) (PVar "revLead")) () (EApp (EApp (EApp (EVar "pushedBlock") (EVar "bound")) (EApp (EVar "reverseL") (EVar "revLead"))) (EVar "result"))) (arm PWild () (EVar "None")))) (clause ((PVar "bound") (PVar "leaf")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "orElse") (EApp (EApp (EApp (EApp (EVar "knownArm") (EVar "facts")) (EVar "leaf")) (EVar "arms")) (EVar "tree"))) (EApp (EApp (EApp (EApp (EApp (EVar "valueArm") (EVar "facts")) (EApp (EApp (EVar "omFromNames") (EVar "bound")) (EVar "scope"))) (EVar "leaf")) (EVar "arms")) (EVar "tree")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "i") (PVar "out")) () (EIf (EApp (EApp (EApp (EVar "captures") (EVar "st")) (EVar "bound")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "out") (EListLit (EVar "i"))))))))))) (lgb "pushedBlock" (clause ((PVar "bound") (PVar "lead") (PVar "result")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EBinOp "++" (EVar "bound") (EApp (EApp (EVar "flatMap") (EVar "stmtBinders")) (EVar "lead")))) (EVar "result"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "result2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EVar "CBlock") (EBinOp "++" (EVar "lead") (EListLit (EApp (EVar "CSExpr") (EVar "result2"))))) (EVar "picked"))))))))) (lgb "pushedArm" (clause ((PVar "bound") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "body2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EVar "body2")) (EVar "picked")))))))) (clause (PWild (PVar "alt")) (EApp (EVar "Some") (ETuple (EVar "alt") (EListLit)))))) (EApp (EApp (EApp (EVar "withinCopyBudget") (EVar "st")) (EVar "arms")) (EApp (EVar "pushedRoot") (EVar "scrut")))))
(DTypeSig false "resultForm" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "resultForm" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CBlock" PWild)) (EVar "True"))
(DFunDef false "resultForm" (PWild) (EVar "False"))
(DTypeSig false "collect" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Int"))))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "collect" ((PList)) (EApp (EVar "Some") (ETuple (EListLit) (EListLit))))
(DFunDef false "collect" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EVar "x")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "a") (PVar "picksHere")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EVar "xs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "rest") (PVar "picksRest")) () (EApp (EVar "Some") (ETuple (EBinOp "::" (EVar "a") (EVar "rest")) (EBinOp "++" (EVar "picksHere") (EVar "picksRest")))))))))))))
(DTypeSig false "captures" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "CArm")) (TyCon "Bool")))))
(DFunDef false "captures" ((PVar "st") (PVar "bound") (PCon "Some" (PCon "CArm" PWild PWild (PVar "body")))) (EApp (EApp (EApp (EVar "mentions") (EVar "st")) (EVar "bound")) (EVar "body")))
(DFunDef false "captures" (PWild PWild PWild) (EVar "True"))
(DTypeSig false "withinCopyBudget" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "withinCopyBudget" ((PVar "st") (PVar "arms") (PCon "Some" (PTuple (PVar "out") (PVar "picked")))) (EIf (EApp (EApp (EVar "all") (EApp (EApp (EVar "copiesFit") (EVar "st")) (EVar "arms"))) (EApp (EVar "group") (EApp (EVar "sort") (EVar "picked")))) (EApp (EVar "Some") (EVar "out")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "withinCopyBudget" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "copiesFit" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))))
(DFunDef false "copiesFit" (PWild PWild (PList PWild)) (EVar "True"))
(DFunDef false "copiesFit" ((PVar "st") (PVar "arms") (PCons (PVar "i") (PVar "rest"))) (EMatch (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms")) (arm (PCon "Some" (PCon "CArm" PWild PWild (PVar "body"))) () (EBinOp "<=" (EBinOp "*" (EApp (EVar "length") (EVar "rest")) (EApp (EApp (EVar "sizeOf") (EVar "st")) (EVar "body"))) (EVar "copyBudget"))) (arm PWild () (EVar "False"))))
(DFunDef false "copiesFit" (PWild PWild (PList)) (EVar "True"))
(DTypeSig false "scrutineeLet" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "scrutineeLet" ((PVar "st") (PVar "fires") (PVar "stmts")) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "last")) (PCons (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild PWild) (PVar "rhs")) (PVar "revLead"))) () (EMatch (EApp (EApp (EVar "opened") (EVar "st")) (EVar "last")) (arm (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "armsRead") (EVar "st")) (EVar "x")) (EVar "arms")))))) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "CDecision") (EVar "rhs")) (EVar "arms")) (EVar "tree"))) (EVar "revLead"))))) (arm PWild () (EVar "stmts")))) (arm PWild () (EVar "stmts"))))
(DTypeSig false "armsRead" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))
(DFunDef false "armsRead" ((PVar "st") (PVar "x") (PVar "arms")) (EApp (EApp (EApp (EVar "mentions") (EVar "st")) (EListLit (EVar "x"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EVar "CLit") (EVar "LUnit"))) (EVar "arms")) (EApp (EVar "CTLeaf") (ELit (LInt 0))))))
(DTypeSig false "compareInts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "compareInts" ((PLit (LString "==")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "/=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "/=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "stepStmts" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "stepStmts" ((PVar "facts") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "attempt" (clause ((PVar "kept")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "runPass") (EVar "facts")) (EVar "kept")) (EVar "stmts"))) (DoExpr (EMatch (EFieldAccess (EVar "walk") "walkRefused") (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (EFieldAccess (EVar "walk") "walkFired")))) (DoExpr (EFieldAccess (EVar "walk") "walkOut")))) (arm (PCon "Some" (PVar "ord")) () (EApp (EVar "attempt") (EBinOp "::" (EVar "ord") (EVar "kept")))))))))) (EApp (EVar "attempt") (EListLit))))
(DData Private "Pending" () ((variant "Pending" (ConNamed (field "atOrd" (TyCon "Int")) (field "atTick" (TyCon "Int")) (field "atAtom" (TyCon "CExpr"))))) ())
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "psEnv" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Pending")))) (field "psBound" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "psWatch" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "psTick" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psOrd" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psFired" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psRefused" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int")))) (field "psStore" (TyCon "Store"))))) ())
(DTypeSig false "newPass" (TyFun (TyCon "Store") (TyCon "Pass")))
(DFunDef false "newPass" ((PVar "st")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Pass") (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EVar "None"))) (EVar "st")))
(DData Private "Walk" () ((variant "Walk" (ConNamed (field "walkOut" (TyApp (TyCon "List") (TyCon "CStmt"))) (field "walkFired" (TyCon "Int")) (field "walkRefused" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig false "runPass" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Walk")))))
(DFunDef false "runPass" ((PVar "facts") (PVar "kept") (PVar "stmts")) (EBlock (DoLet false false (PVar "ps") (EApp (EVar "newPass") (EFieldAccess (EVar "facts") "store"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EVar "passStmts") (EFieldAccess (EVar "facts") "binders")) (EVar "kept")) (EVar "ps")) (EVar "stmts"))) (DoExpr (EApp (EApp (EApp (EVar "Walk") (EVar "out")) (EUnOp "!" (EFieldAccess (EVar "ps") "psFired"))) (EUnOp "!" (EFieldAccess (EVar "ps") "psRefused"))))))
(DTypeSig false "passStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "passStmts" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "passStmts" ((PVar "table") (PVar "kept") (PVar "ps") (PCons (PVar "s0") (PVar "rest"))) (EBlock (DoLet false false (PVar "tick") (EApp (EVar "nextTick") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "passStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EApp (EApp (EVar "applyStmt") (EVar "ps")) (EVar "s0"))) (EVar "rest")))))
(DTypeSig false "passStmt" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs"))) (PAs "rest" (PCons PWild PWild))) (EMatch (EApp (EApp (EApp (EVar "atomFor") (EVar "table")) (EVar "bid")) (EVar "rhs")) (arm (PCon "Some" (PVar "atom")) () (EBlock (DoLet false false (PVar "ord") (EApp (EVar "nextOrdinal") (EVar "ps"))) (DoExpr (EIf (EApp (EApp (EVar "elem") (EVar "ord")) (EVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "adopt") (EVar "ps")) (EVar "tick")) (EVar "ord")) (EVar "y")) (EVar "atom"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "rest")))))))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs"))) (PVar "rest")) (EMatch (EApp (EApp (EApp (EVar "splitCheck") (EFieldAccess (EVar "ps") "psStore")) (EVar "pats")) (EVar "rhs")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "stmts") (PVar "leadNames"))) () (EIf (EApp (EVar "isEmpty") (EVar "leadNames")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindStmt") (EVar "ps")) (EVar "tick")) (EVar "s"))) (DoLet false false (PVar "rest2") (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "mentions") (EFieldAccess (EVar "ps") "psStore")) (EVar "leadNames")) (EApp (EVar "CBlock") (EVar "rest2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest2")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest2"))))))))))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PVar "s") (PVar "rest")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest")))
(DTypeSig false "keepStmt" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))))
(DFunDef false "keepStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PVar "s") (PVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindStmt") (EVar "ps")) (EVar "tick")) (EVar "s"))) (DoExpr (EBinOp "::" (EVar "s") (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "rest"))))))
(DTypeSig false "nextTick" (TyFun (TyCon "Pass") (TyCon "Int")))
(DFunDef false "nextTick" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psTick")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EVar "r")))))
(DTypeSig false "nextOrdinal" (TyFun (TyCon "Pass") (TyCon "Int")))
(DFunDef false "nextOrdinal" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psOrd")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EVar "r")))))
(DTypeSig false "fire" (TyFun (TyCon "Pass") (TyCon "Unit")))
(DFunDef false "fire" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psFired")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1)))))))
(DTypeSig false "adopt" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Unit")))))))
(DFunDef false "adopt" ((PVar "ps") (PVar "tick") (PVar "ord") (PVar "y") (PVar "atom")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EVar "bindName") (EVar "ps")) (EVar "tick")) (EVar "y"))) (DoLet false false (PVar "env") (EFieldAccess (EVar "ps") "psEnv")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "y")) (EApp (EApp (EApp (EVar "Pending") (EVar "ord")) (EVar "tick")) (EVar "atom"))) (EUnOp "!" (EVar "env"))))) (DoExpr (EApp (EApp (EApp (EVar "watchName") (EVar "ps")) (EVar "ord")) (EVar "y"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "watchName") (EVar "ps")) (EVar "ord"))) (EApp (EVar "atomNames") (EVar "atom"))))))
(DTypeSig false "watchName" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "watchName" ((PVar "ps") (PVar "ord") (PVar "n")) (EBlock (DoLet false false (PVar "w") (EFieldAccess (EVar "ps") "psWatch")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "w")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "ord") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EUnOp "!" (EVar "w")))))) (EUnOp "!" (EVar "w")))))))
(DTypeSig false "bindName" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "bindName" ((PVar "ps") (PVar "tick") (PVar "n")) (EBlock (DoLet false false (PVar "b") (EFieldAccess (EVar "ps") "psBound")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "tick")) (EUnOp "!" (EVar "b")))))))
(DTypeSig false "bindStmt" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyCon "Unit")))))
(DFunDef false "bindStmt" ((PVar "ps") (PVar "tick") (PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EApp (EVar "each") (EApp (EApp (EVar "bindName") (EVar "ps")) (EVar "tick"))) (EApp (EVar "patBinders") (EVar "pat"))))
(DFunDef false "bindStmt" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "refuse" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "refuse" ((PVar "ps") (PVar "ord")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psRefused")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (EVar "ord")) (EApp (EApp (EVar "map") (EApp (EVar "min") (EVar "ord"))) (EUnOp "!" (EVar "r")))))))))
(DTypeSig false "applyStmts" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "applyStmts" ((PVar "ps") (PVar "stmts")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (ELit (LInt 0))) (EVar "stmts") (EBlock (DoLet false false (PVar "taken") (EApp (EVar "pendingReads") (EVar "ps"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "renameInto") (EFieldAccess (EVar "ps") "psStore")) (EVar "taken")) (EApp (EVar "applyRead") (EVar "ps"))) (EVar "omEmpty")) (EApp (EVar "CBlock") (EVar "stmts"))) (arm (PCon "CBlock" (PVar "out")) () (EVar "out")) (arm PWild () (EVar "stmts")))))))
(DTypeSig false "applyStmt" (TyFun (TyCon "Pass") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "applyStmt" ((PVar "ps") (PVar "s")) (EMatch (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EListLit (EVar "s"))) (arm (PCons (PVar "s2") PWild) () (EVar "s2")) (arm (PList) () (EVar "s"))))
(DTypeSig false "pendingReads" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Held") (TyApp (TyCon "OrdMap") (TyCon "CExpr"))))))
(DFunDef false "pendingReads" ((PVar "ps") (PVar "scope") (PVar "h")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "y") (PVar "p"))) (EIf (EApp (EApp (EApp (EApp (EVar "capturing") (EVar "ps")) (EVar "scope")) (EApp (EApp (EVar "CVar") (EVar "y")) (EVar "AGlobal"))) (EFieldAccess (EVar "p") "atTick")) (EVar "acc") (EIf (EApp (EApp (EApp (EApp (EVar "capturing") (EVar "ps")) (EVar "scope")) (EFieldAccess (EVar "p") "atAtom")) (EFieldAccess (EVar "p") "atTick")) (EBlock (DoExpr (EApp (EApp (EVar "refuse") (EVar "ps")) (EFieldAccess (EVar "p") "atOrd"))) (DoExpr (EVar "acc"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "y")) (EFieldAccess (EVar "p") "atAtom")) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EVar "freeKeys") (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (EVar "h"))))
(DTypeSig false "applyRead" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "applyRead" ((PVar "ps") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "v") PWild))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "v")) (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "p")) () (EIf (EApp (EApp (EApp (EApp (EVar "capturing") (EVar "ps")) (EVar "scope")) (EVar "e")) (EFieldAccess (EVar "p") "atTick")) (EVar "e") (EIf (EApp (EApp (EApp (EApp (EVar "capturing") (EVar "ps")) (EVar "scope")) (EFieldAccess (EVar "p") "atAtom")) (EFieldAccess (EVar "p") "atTick")) (EBlock (DoExpr (EApp (EApp (EVar "refuse") (EVar "ps")) (EFieldAccess (EVar "p") "atOrd"))) (DoExpr (EVar "e"))) (EFieldAccess (EVar "p") "atAtom"))))))
(DFunDef false "applyRead" ((PVar "ps") PWild (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "noteAssign") (EVar "ps"))) (EVar "stmts"))) (DoExpr (EVar "e"))))
(DFunDef false "applyRead" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "noteAssign" (TyFun (TyCon "Pass") (TyFun (TyCon "CStmt") (TyCon "Unit"))))
(DFunDef false "noteAssign" ((PVar "ps") (PCon "CSAssign" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "ps") "psWatch"))) (arm (PCon "Some" (PVar "ords")) () (EApp (EApp (EVar "each") (EApp (EVar "refuse") (EVar "ps"))) (EVar "ords"))) (arm (PCon "None") () (ELit LUnit))))
(DFunDef false "noteAssign" (PWild PWild) (ELit LUnit))
(DTypeSig false "reboundSince" (TyFun (TyCon "Pass") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "reboundSince" ((PVar "ps") (PVar "n") (PVar "tick")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EUnOp "!" (EFieldAccess (EVar "ps") "psBound"))) (arm (PCon "Some" (PVar "t")) () (EBinOp ">" (EVar "t") (EVar "tick"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "capturing" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "capturing" ((PVar "ps") (PVar "scope") (PCon "CVar" (PVar "x") PWild) (PVar "tick")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")) (EApp (EApp (EApp (EVar "reboundSince") (EVar "ps")) (EVar "x")) (EVar "tick"))))
(DFunDef false "capturing" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "atomFor" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "BinderId") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "atomFor" (PWild PWild (PAs "rhs" (PCon "CVar" PWild PWild))) (EApp (EVar "Some") (EVar "rhs")))
(DFunDef false "atomFor" ((PVar "table") (PVar "bid") (PAs "rhs" (PCon "CLit" (PVar "l")))) (EIf (EBinOp "&&" (EApp (EVar "sharedLit") (EVar "l")) (EApp (EApp (EApp (EVar "statesType") (EVar "table")) (EVar "bid")) (EVar "l"))) (EApp (EVar "Some") (EVar "rhs")) (EVar "None")))
(DFunDef false "atomFor" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "sharedLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "sharedLit" ((PCon "LString" PWild)) (EVar "False"))
(DFunDef false "sharedLit" ((PCon "LFloat" PWild)) (EVar "False"))
(DFunDef false "sharedLit" (PWild) (EVar "True"))
(DTypeSig false "statesType" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Lit") (TyCon "Bool")))))
(DFunDef false "statesType" ((PVar "table") (PVar "bid") (PVar "l")) (EMatch (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid")) (arm (PCon "Some" (PVar "row")) () (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EApp (EVar "litRuntimeType") (EVar "l")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "substitute" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "substitute" ((PVar "st") (PVar "y") (PVar "atom") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "mentions") (EVar "st")) (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom")))) (EVar "body"))) (EApp (EVar "Some") (EVar "body")) (EBlock (DoLet false false (PVar "blocked") (EApp (EVar "Ref") (EVar "False"))) (DoLet false true (PVar "taken") (ELam ((PVar "scope")) (ELam ((PVar "h")) (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "readsFree") (EVar "y")) (EVar "h"))) (EApp (EApp (EVar "omHasKey") (EVar "y")) (EVar "scope"))) (EVar "omEmpty") (EIf (EApp (EApp (EVar "capturedIn") (EVar "scope")) (EVar "atom")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "omEmpty")) (EApp (EApp (EApp (EVar "omInsert") (EVar "y")) (EVar "atom")) (EVar "omEmpty"))))))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EApp (EVar "renameInto") (EVar "st")) (EVar "taken")) (EApp (EApp (EApp (EVar "replaceRead") (EVar "y")) (EVar "atom")) (EVar "blocked"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "blocked")) (EVar "None") (EApp (EVar "Some") (EVar "out")))))))
(DTypeSig false "replaceRead" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "n") PWild))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "y")) (EVar "scope")))) (EIf (EApp (EApp (EVar "capturedIn") (EVar "scope")) (EVar "atom")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EVar "atom")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") PWild (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EIf (EApp (EApp (EVar "any") (EApp (EVar "assignsTo") (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom"))))) (EVar "stmts")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "replaceRead" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "capturedIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "capturedIn" ((PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))
(DFunDef false "capturedIn" (PWild PWild) (EVar "False"))
(DTypeSig false "atomNames" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "atomNames" ((PCon "CVar" (PVar "x") PWild)) (EListLit (EVar "x")))
(DFunDef false "atomNames" (PWild) (EListLit))
(DTypeSig false "block" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "block" ((PVar "blocked") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "blocked")) (EVar "True"))) (DoExpr (EVar "x"))))
(DTypeSig false "splitTuple" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt"))))))))
(DFunDef false "splitTuple" ((PVar "st") (PVar "pats") (PVar "rhs") (PVar "continuation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "splitCheck") (EVar "st")) (EVar "pats")) (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "stmts") (PVar "leadNames")) () (EIf (EApp (EApp (EApp (EVar "mentions") (EVar "st")) (EVar "leadNames")) (EVar "continuation")) (EVar "None") (EApp (EVar "Some") (EVar "stmts"))))))))
(DTypeSig false "splitCheck" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "splitCheck" ((PVar "st") (PVar "pats") (PVar "rhs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "tupleParts") (EVar "st")) (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lead") (PVar "parts")) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "parts")) (EApp (EVar "length") (EVar "pats"))) (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EApp (EVar "laterFree") (EVar "st")) (EVar "pats")) (EVar "parts"))) (EApp (EVar "Some") (ETuple (EBinOp "++" (EVar "lead") (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "parts"))) (EApp (EApp (EVar "flatMap") (EVar "stmtBinders")) (EVar "lead")))) (EVar "None")))))))
(DTypeSig false "tupleParts" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr")))))))
(DFunDef false "tupleParts" (PWild (PCon "CTuple" (PVar "parts"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "parts"))))
(DFunDef false "tupleParts" ((PVar "st") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "last")) (PVar "revLead")) () (EMatch (EApp (EApp (EVar "opened") (EVar "st")) (EVar "last")) (arm (PCon "CTuple" (PVar "parts")) () (EApp (EVar "Some") (ETuple (EApp (EVar "reverseL") (EVar "revLead")) (EVar "parts")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DFunDef false "tupleParts" (PWild PWild) (EVar "None"))
(DTypeSig true "simpleComponent" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "simpleComponent" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "simpleComponent" ((PCon "PWild")) (EVar "True"))
(DFunDef false "simpleComponent" (PWild) (EVar "False"))
(DTypeSig false "laterFree" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "laterFree" ((PVar "st") (PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "pats")) (PCons PWild (PVar "parts"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EApp (EVar "mentions") (EVar "st")) (EListLit (EVar "x")))) (EVar "parts"))) (EApp (EApp (EApp (EVar "laterFree") (EVar "st")) (EVar "pats")) (EVar "parts"))))
(DFunDef false "laterFree" ((PVar "st") (PCons PWild (PVar "pats")) (PCons PWild (PVar "parts"))) (EApp (EApp (EApp (EVar "laterFree") (EVar "st")) (EVar "pats")) (EVar "parts")))
(DFunDef false "laterFree" (PWild PWild PWild) (EVar "True"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" false) (mem "Lit" true) (mem "Pat" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CallMode" true) (mem "CallSite" true) (mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CHead" true) (mem "CProgram" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "entryMethod" false) (mem "entryParts" false) (mem "litRuntimeType" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "armBinders" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "foldKids" false) (mem "isLambda" false) (mem "mapBodies" false) (mem "patBinders" false) (mem "readName" false) (mem "rewriteExprScoped" false) (mem "rewriteProgram" false) (mem "stmtBinders" false) (mem "stmtExpr" false))))
(DUse false (UseGroup ("ir" "core_opt_held") ((mem "Held" true) (mem "Store" false) (mem "assigns" false) (mem "assignsTo" false) (mem "bodyOf" false) (mem "decidedIn" false) (mem "decidesOn" false) (mem "freeIn" false) (mem "freeKeys" false) (mem "heldAt" false) (mem "holdAll" false) (mem "mentions" false) (mem "newStore" false) (mem "noStore" false) (mem "opened" false) (mem "readCount" false) (mem "readsKeyOf" false) (mem "readsFree" false) (mem "readsName" false) (mem "renameInto" false) (mem "rewriteInto" false) (mem "sizeOf" false) (mem "touches" false) (mem "walkHeld" false) (mem "withHeld" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "get" false) (mem "group" false) (mem "indexed" false) (mem "mapWithIndex" false) (mem "sort" false) (mem "zipWith" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "delete" false) (mem "empty" false) (mem "entries" false) (mem "insert" false) (mem "keys" false) (mem "union" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omDelete" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "binderRowIn" false))))
(DTypeSig false "maxRounds" (TyCon "Int"))
(DFunDef false "maxRounds" () (ELit (LInt 4)))
(DTypeSig false "copyBudget" (TyCon "Int"))
(DFunDef false "copyBudget" () (ELit (LInt 48)))
(DData Public "SimplifyFacts" () ((variant "SimplifyFacts" (ConNamed (field "binders" (TyApp (TyCon "Option") (TyCon "BinderTypeTable"))) (field "ctors" (TyCon "ConstructorFacts")) (field "values" (TyApp (TyCon "OrdMap") (TyCon "Bound"))) (field "store" (TyCon "Store"))))) ())
(DData Private "Bound" () ((variant "Bound" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "FieldRead"))))) ())
(DData Private "FieldRead" () ((variant "ReadAtom" (ConPos (TyCon "CExpr"))) (variant "ReadLam" (ConPos (TyCon "CExpr") (TyCon "Bool"))) (variant "ReadNone" (ConPos))) ())
(DTypeSig true "simplifyProgram" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "simplifyProgram" ((PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "programFacts") (EVar "table")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "rewriteProgram") (EApp (EVar "sameScrutinee") (EFieldAccess (EVar "facts") "ctors"))) (EApp (EApp (EVar "mapBodies") (EApp (EVar "simplifyBody") (EVar "facts"))) (EVar "prog"))))))
(DTypeSig false "simplifyBody" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "simplifyBody" ((PVar "facts") (PVar "scope") (PVar "body")) (EApp (EApp (EApp (EVar "withHeld") (EFieldAccess (EVar "facts") "store")) (EVar "body")) (ELam (PWild) (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EApp (EApp (EVar "holdAll") (EFieldAccess (EVar "facts") "store")) (EVar "body"))))))
(DTypeSig true "programFacts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "SimplifyFacts"))))
(DFunDef false "programFacts" ((PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "ctors") (EApp (EVar "planConstructors") (EVar "prog"))) (DoLet false false (PVar "values") (EApp (EApp (EVar "valueTable") (EVar "ctors")) (EVar "prog"))) (DoLet false true (PVar "fixed") (ELam ((PVar "x")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "values")) (EBinOp "==" (EVar "x") (EVar "coreOtherwise"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "SimplifyFacts") (EVar "table")) (EVar "ctors")) (EVar "values")) (EApp (EApp (EVar "newStore") (EVar "ctors")) (EVar "fixed"))))))
(DTypeSig true "simplifyExpr" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "simplifyExpr" ((PVar "facts") (PVar "scope") (PVar "e")) (EApp (EApp (EApp (EVar "settle") (ELam ((PVar "fires")) (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EVar "step") (EVar "facts")) (EVar "fires"))) (EVar "scope")))) (EVar "maxRounds")) (EVar "e")))
(DTypeSig false "valueTable" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Bound")))))
(DFunDef false "valueTable" ((PVar "ctors") (PVar "prog")) (EBlock (DoLet false false (PVar "binds") (EApp (EVar "progBinds") (EVar "prog"))) (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "valueRow") (EVar "ctors"))) (EVar "binds"))) (DoLet false false (PVar "cyclic") (EApp (EApp (EVar "cyclicValues") (EVar "prog")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "rows")))) (DoLet false false (PVar "functions") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "functionName")) (EVar "binds"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "row"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "cyclic")) (EApp (EVar "not") (EApp (EApp (EVar "storesFunctions") (EVar "functions")) (EVar "row")))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "row")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "rows")))))
(DTypeSig false "functionName" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "functionName" ((PCon "CBind" (PVar "name") (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild) PWild PWild)) (EApp (EVar "Some") (EVar "name")))
(DFunDef false "functionName" (PWild) (EVar "None"))
(DTypeSig false "storesFunctions" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bound") (TyCon "Bool"))))
(DFunDef false "storesFunctions" ((PVar "functions") (PCon "Bound" PWild (PVar "fields"))) (EApp (EApp (EDictApp "all") (EApp (EVar "readsFunction") (EVar "functions"))) (EVar "fields")))
(DTypeSig false "readsFunction" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FieldRead") (TyCon "Bool"))))
(DFunDef false "readsFunction" ((PVar "functions") (PCon "ReadAtom" (PCon "CVar" (PVar "f") PWild))) (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "functions")))
(DFunDef false "readsFunction" (PWild PWild) (EVar "False"))
(DTypeSig true "copiedLambdas" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "copiedLambdas" ((PVar "ctors") (PVar "prog")) (EMatch (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "copiedRow") (EVar "ctors"))) (EApp (EVar "progBinds") (EVar "prog"))) (arm (PList) () (EVar "omEmpty")) (arm (PVar "names") () (EBlock (DoLet false false (PVar "cyclic") (EApp (EApp (EVar "cyclicValues") (EVar "prog")) (EVar "names"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "cyclic"))))) (EVar "names"))) (EVar "omEmpty")))))))
(DTypeSig false "copiedRow" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "copiedRow" ((PVar "ctors") (PVar "b")) (EMatch (EApp (EApp (EVar "valueRow") (EVar "ctors")) (EVar "b")) (arm (PCon "Some" (PTuple (PVar "name") (PCon "Bound" PWild (PList (PCon "ReadLam" PWild (PCon "True")))))) () (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "valueRow" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Bound"))))))
(DFunDef false "valueRow" ((PVar "ctors") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "ctor") (PVar "args"))) (ETuple (EVar "name") (EApp (EApp (EVar "Bound") (EVar "ctor")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "fieldRead") (EApp (EVar "noStore") (ELit LUnit))) (EVar "False"))) (EVar "args")))))) (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EApp (EVar "unStatic") (EVar "body")))))
(DFunDef false "valueRow" (PWild PWild) (EVar "None"))
(DTypeSig false "progBinds" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "CBind"))))
(DFunDef false "progBinds" ((PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild)) (EVar "binds"))
(DTypeSig false "cyclicValues" (TyFun (TyCon "CProgram") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "cyclicValues" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild) (PVar "roots")) (EBlock (DoLet false false (PVar "bindIndex") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "topName") (EVar "b"))) (EVar "b")) (EVar "m")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "e")) (ETuple (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "intToString") (EVar "i"))) (EVar "e")))) (EVar "impls"))) (DoLet false false (PVar "entryIndex") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PVar "e"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "e")) (EVar "m")))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false false (PVar "methods") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "key") (PVar "e"))) (EBlock (DoLet false false (PVar "node") (EBinOp "++" (ELit (LString "method ")) (EApp (EVar "entryMethod") (EVar "e")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "node")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "m"))))) (EVar "m")))))) (EVar "omEmpty")) (EVar "entries"))) (DoLet false true (PVar "successors") (ELam ((PVar "node")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "bindIndex")) (arm (PCon "Some" (PCon "CBind" PWild (PVar "clauses") PWild PWild)) () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "clauseReach") (EVar "bindIndex"))) (EVar "clauses"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "entryIndex")) (arm (PCon "Some" (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "params") (PVar "body")) (EApp (EVar "entryParts") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "bodyReach") (EVar "bindIndex")) (EVar "params")) (EVar "body"))))) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "node")) (EVar "methods"))))))))) (DoLet false false (PVar "adj") (EApp (EApp (EApp (EVar "reachAll") (EVar "successors")) (EVar "roots")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "comp")) (EMatch (EVar "comp") (arm (PList (PVar "n")) () (EIf (EApp (EApp (EDictApp "elem") (EVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "adj")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc")) (EVar "acc"))) (arm PWild () (EApp (EApp (EVar "omFromNames") (EVar "comp")) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EVar "tarjanSCCs") (EApp (EVar "omKeys") (EVar "adj"))) (EVar "adj"))))))
(DTypeSig false "bodyReach" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "bodyReach" ((PVar "bindIndex") (PVar "params") (PVar "body")) (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "topTarget") (EVar "bindIndex"))) (EApp (EApp (EVar "freeNames") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "params"))) (EVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "++" (EApp (EVar "methodNode") (EVar "e")) (EVar "acc")))) (EListLit)) (EVar "body"))))
(DTypeSig false "clauseReach" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyCon "CClause") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "clauseReach" ((PVar "bindIndex") (PCon "CClause" (PVar "params") (PVar "body"))) (EApp (EApp (EApp (EVar "bodyReach") (EVar "bindIndex")) (EVar "params")) (EVar "body")))
(DTypeSig false "topTarget" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "topTarget" ((PVar "bindIndex") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bindIndex")) (EApp (EVar "Some") (EVar "x")) (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (EVar "preludeModuleId")) (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "mangled")) (EVar "bindIndex")) (EApp (EVar "Some") (EVar "mangled")) (EVar "None"))))))
(DTypeSig false "methodNode" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodNode" ((PCon "CMethod" (PVar "m") PWild)) (EListLit (EBinOp "++" (ELit (LString "method ")) (EVar "m"))))
(DFunDef false "methodNode" (PWild) (EListLit))
(DTypeSig false "reachAll" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "reachAll" (PWild (PList) (PVar "adj")) (EVar "adj"))
(DFunDef false "reachAll" ((PVar "successors") (PCons (PVar "n") (PVar "todo")) (PVar "adj")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "adj")) (EApp (EApp (EApp (EVar "reachAll") (EVar "successors")) (EVar "todo")) (EVar "adj")) (EBlock (DoLet false false (PVar "out") (EApp (EVar "successors") (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "reachAll") (EVar "successors")) (EBinOp "++" (EVar "out") (EVar "todo"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "out")) (EVar "adj")))))))
(DTypeSig false "topName" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "topName" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))
(DTypeSig false "unStatic" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "unStatic" ((PCon "CStatic" (PVar "e"))) (EVar "e"))
(DFunDef false "unStatic" ((PVar "e")) (EVar "e"))
(DTypeSig false "fieldRead" (TyFun (TyCon "Store") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "FieldRead")))))
(DFunDef false "fieldRead" (PWild PWild (PAs "a" (PCon "CVar" PWild PWild))) (EApp (EVar "ReadAtom") (EVar "a")))
(DFunDef false "fieldRead" (PWild PWild (PAs "a" (PCon "CLit" (PVar "l")))) (EIf (EApp (EVar "sharedLit") (EVar "l")) (EApp (EVar "ReadAtom") (EVar "a")) (EVar "ReadNone")))
(DFunDef false "fieldRead" ((PVar "st") (PVar "moved") (PAs "lam" (PCon "CLam" PWild PWild))) (EApp (EApp (EVar "ReadLam") (EVar "lam")) (EBinOp "||" (EVar "moved") (EBinOp "<=" (EApp (EApp (EVar "sizeOf") (EVar "st")) (EVar "lam")) (EVar "copyBudget")))))
(DFunDef false "fieldRead" (PWild PWild PWild) (EVar "ReadNone"))
(DTypeSig false "settle" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "settle" ((PVar "rewrite") (PVar "rounds") (PVar "x")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EVar "x") (EBlock (DoLet false false (PVar "fires") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "out") (EApp (EApp (EVar "rewrite") (EVar "fires")) (EVar "x"))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "fires")) (ELit (LInt 0))) (EVar "out") (EApp (EApp (EApp (EVar "settle") (EVar "rewrite")) (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "out")))))))
(DTypeSig false "fired" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "fired" ((PVar "fires") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))
(DTypeSig false "step" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PVar "scope") (PAs "e" (PCon "CVar" PWild (PCon "ALocal" PWild PWild)))) (EApp (EApp (EApp (EApp (EVar "stepHeld") (EVar "facts")) (EVar "fires")) (EVar "scope")) (EVar "e")))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PVar "scope") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EMatch (EApp (EApp (EVar "knownBool") (EVar "scope")) (EVar "cond")) (arm (PCon "Some" (PVar "taken")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EVar "opened") (EFieldAccess (EVar "facts") "store")) (EIf (EVar "taken") (EVar "yes") (EVar "no"))))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PAs "e" (PCon "CBinPrim" (PVar "op") (PCon "CLit" (PCon "LInt" (PVar "a"))) (PCon "CLit" (PCon "LInt" (PVar "b"))) (PLit (LString "Int")) PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "answer")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "answer")))))) (EApp (EApp (EApp (EVar "compareInts") (EVar "op")) (EVar "a")) (EVar "b")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PCon "CApp" (PAs "head" (PCon "CApp" (PVar "f") (PVar "inner") PWild)) (PVar "args") (PAs "site" (PCon "CallSite" PWild (PVar "tail") (PVar "loc"))))) (EIf (EApp (EApp (EDictApp "all") (EApp (EVar "isValue") (EFieldAccess (EVar "facts") "ctors"))) (EVar "args")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EBinOp "++" (EVar "inner") (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "tail")) (EVar "loc")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "headTemp")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "head")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "headTemp")) (EVar "AGlobal"))) (EVar "args")) (EVar "site")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PAs "e" (PCon "CApp" (PCon "CLam" (PVar "pats") (PVar "body")) (PVar "args") PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EApp (EVar "boundBlock") (EFieldAccess (EVar "facts") "store")) (EVar "pats")) (EVar "args")) (EVar "body")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "y") PWild PWild) (PVar "rhs") (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "armsRead") (EFieldAccess (EVar "facts") "store")) (EVar "x")) (EVar "arms")))) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EVar "CDecision") (EVar "rhs")) (EVar "arms")) (EVar "tree"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PAs "e" (PCon "CLet" (PCon "False") (PAs "pat" (PCon "PVar" (PVar "y") PWild (PVar "bid"))) (PVar "rhs") (PVar "body")))) (EMatch (EApp (EApp (EApp (EVar "atomFor") (EFieldAccess (EVar "facts") "binders")) (EVar "bid")) (EVar "rhs")) (arm (PCon "Some" (PVar "atom")) () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EApp (EVar "substitute") (EFieldAccess (EVar "facts") "store")) (EVar "y")) (EVar "atom")) (EVar "body"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "bindingRule") (EVar "facts")) (EVar "y")) (EVar "rhs")) (EVar "body")) (arm (PCon "Some" (PCon "Rebound" (PCon "True") (PVar "body2"))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EVar "rhs")) (EVar "body2")))) (arm (PCon "Some" (PCon "Rebound" (PCon "False") (PVar "body2"))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "body2"))) (arm (PCon "None") () (EVar "e"))))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PAs "e" (PCon "CLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "stmts")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CBlock") (EBinOp "++" (EVar "stmts") (EListLit (EApp (EVar "CSExpr") (EVar "body")))))))) (EApp (EApp (EApp (EApp (EVar "splitTuple") (EFieldAccess (EVar "facts") "store")) (EVar "pats")) (EVar "rhs")) (EVar "body")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "scrutineeLet") (EFieldAccess (EVar "facts") "store")) (EVar "fires")) (EApp (EApp (EApp (EVar "bindStmts") (EVar "facts")) (EVar "fires")) (EApp (EApp (EApp (EVar "stepStmts") (EVar "facts")) (EVar "fires")) (EVar "stmts"))))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PVar "scope") (PAs "e" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EMatch (EApp (EApp (EApp (EApp (EVar "knownDecision") (EVar "facts")) (EVar "scrut")) (EVar "arms")) (EVar "tree")) (arm (PCon "Some" (PVar "known")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "known"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "caseOfCase") (EVar "facts")) (EVar "scope")) (EVar "arms")) (EVar "tree")) (EVar "scrut")) (arm (PCon "Some" (PVar "out")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out"))) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EApp (EApp (EVar "topLevelDecision") (EVar "facts")) (EVar "scope")) (EVar "scrut")) (EVar "arms")) (EVar "tree")))))))))
(DFunDef false "step" (PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "headTemp" (TyCon "String"))
(DFunDef false "headTemp" () (ELit (LString "$head")))
(DTypeSig false "stepHeld" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "stepHeld" ((PVar "facts") (PVar "fires") (PVar "scope") (PVar "e")) (EBlock (DoLet false true (PVar "round") (ELam ((PVar "own")) (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EVar "step") (EVar "facts")) (EVar "own"))) (EVar "scope")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "walkHeld") (EFieldAccess (EVar "facts") "store")) (ELam ((PVar "h")) (EFieldAccess (EVar "h") "heStepped"))) (EVar "round")) (EVar "fires")) (EVar "e")))))
(DTypeSig false "knownBool" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "knownBool" (PWild (PCon "CLit" (PCon "LBool" (PVar "b")))) (EApp (EVar "Some") (EVar "b")))
(DFunDef false "knownBool" (PWild (PCon "CVar" (PLit (LString "True")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "True")))
(DFunDef false "knownBool" (PWild (PCon "CVar" (PLit (LString "False")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "False")))
(DFunDef false "knownBool" ((PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "coreOtherwise")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "Some") (EVar "True")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "knownBool" (PWild PWild) (EVar "None"))
(DTypeSig true "coreOtherwise" (TyCon "String"))
(DFunDef false "coreOtherwise" () (EApp (EApp (EVar "encodePair") (EVar "preludeModuleId")) (ELit (LString "otherwise"))))
(DTypeSig false "sameScrutinee" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "sameScrutinee" ((PVar "ctors") (PAs "e" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "sameArms") (EVar "ctors")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))))
(DFunDef false "sameScrutinee" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "sameArms" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "sameArms" ((PVar "ctors") (PVar "scrut") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "rebuilt") (EApp (EApp (EVar "rebuiltAt") (EVar "ctors")) (EApp (EApp (EDictApp "flatMap") (EVar "altOwner")) (EVar "arms")))) (DoLet false false (PVar "numbered") (EApp (EVar "indexed") (EVar "arms"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findMap") (EVar "rebuilt")) (EVar "numbered"))) (ELam ((PVar "field")) (EMatch (EVar "scrut") (arm (PCon "CVar" PWild PWild) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "sameArm") (EVar "rebuilt")) (EVar "scrut"))) (EVar "numbered"))) (EVar "tree")))) (arm PWild () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "CVar") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "field"))) (ELit (LString "$same")))) (EVar "AGlobal"))) (DoExpr (EApp (EVar "Some") (EApp (EVar "CBlock") (EListLit (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "field"))) (ELit (LString "$same")))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "scrut")) (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "CDecision") (EVar "named")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "sameArm") (EVar "rebuilt")) (EVar "named"))) (EVar "numbered"))) (EVar "tree")))))))))))))))
(DTypeSig false "rebuiltAt" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "rebuiltAt" ((PVar "ctors") (PVar "shared") (PTuple (PVar "i") (PVar "arm"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "shared")) (EVar "None") (EApp (EApp (EVar "rebuiltField") (EVar "ctors")) (EVar "arm"))))
(DTypeSig false "altOwner" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "altOwner" ((PCon "CArmAlt" PWild PWild (PVar "owner"))) (EListLit (EVar "owner")))
(DFunDef false "altOwner" (PWild) (EListLit))
(DTypeSig false "sameArm" (TyFun (TyFun (TyTuple (TyCon "Int") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "CExpr") (TyFun (TyTuple (TyCon "Int") (TyCon "CArm")) (TyCon "CArm")))))
(DFunDef false "sameArm" ((PVar "rebuilt") (PVar "named") (PTuple (PVar "i") (PAs "arm" (PCon "CArm" (PCon "PCon" (PVar "c") (PVar "org") (PVar "pats")) PWild PWild)))) (EIf (EApp (EVar "isSome") (EApp (EVar "rebuilt") (ETuple (EVar "i") (EVar "arm")))) (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "PWild"))) (EVar "pats")))) (EListLit)) (EVar "named")) (EVar "arm")))
(DFunDef false "sameArm" (PWild PWild (PTuple PWild (PVar "arm"))) (EVar "arm"))
(DTypeSig false "rebuiltField" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "rebuiltField" ((PVar "ctors") (PCon "CArm" (PCon "PCon" (PVar "c") PWild (PAs "pats" (PCons (PCon "PVar" (PVar "x") PWild PWild) PWild))) (PList) (PCon "CApp" (PCon "CVar" (PVar "c2") PWild) (PVar "args") PWild))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c2") (EVar "c")) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "pats"))))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "args")) (EApp (EMethodRef "length") (EVar "pats")))) (EApp (EApp (EDictApp "all") (EVar "sameField")) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "p") (PVar "a")) (ETuple (EVar "p") (EVar "a")))) (EVar "pats")) (EVar "args")))) (EApp (EVar "Some") (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "rebuiltField" (PWild PWild) (EVar "None"))
(DTypeSig false "sameField" (TyFun (TyTuple (TyCon "Pat") (TyCon "CExpr")) (TyCon "Bool")))
(DFunDef false "sameField" ((PTuple (PCon "PVar" (PVar "x") PWild PWild) (PCon "CVar" (PVar "y") PWild))) (EBinOp "==" (EVar "x") (EVar "y")))
(DFunDef false "sameField" (PWild) (EVar "False"))
(DTypeSig false "knownDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "knownDecision" ((PVar "facts") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EApp (EApp (EVar "knownArm") (EVar "facts")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))))
(DTypeSig false "knownArm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "CExpr"))))))))
(DFunDef false "knownArm" ((PVar "facts") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "knownCtor") (EFieldAccess (EVar "facts") "ctors")) (EVar "scrut"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ctor") (PVar "args")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (ELam ((PVar "arm")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "fieldsBlock") (EFieldAccess (EVar "facts") "store")) (EVar "ctor")) (EVar "args")) (EVar "arm"))) (ELam ((PVar "out")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "out"))))))))))))))
(DTypeSig false "knownCtor" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "CExpr")))))))
(DFunDef false "knownCtor" ((PVar "ctors") (PCon "CVar" (PVar "c") PWild)) (EMatch (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (arm (PCon "Some" (PLit (LInt 0))) () (EApp (EVar "Some") (ETuple (EVar "c") (EListLit)))) (arm PWild () (EVar "None"))))
(DFunDef false "knownCtor" ((PVar "ctors") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "args")))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "args")))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "args"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "knownCtor" (PWild PWild) (EVar "None"))
(DTypeSig false "selectedLeaf" (TyFun (TyCon "String") (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "selectedLeaf" ((PVar "ctor") (PCon "CTSwitch" (PVar "branches") (PVar "dflt"))) (EIf (EApp (EApp (EDictApp "all") (EVar "conBranch")) (EVar "branches")) (EApp (EVar "leafOf") (EApp (EApp (EVar "optionOr") (EVar "dflt")) (EApp (EApp (EVar "findMap") (EApp (EVar "branchFor") (EVar "ctor"))) (EVar "branches")))) (EVar "None")))
(DFunDef false "selectedLeaf" ((PVar "ctor") (PCon "CTDrop" (PVar "t"))) (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "t")))
(DFunDef false "selectedLeaf" (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EVar "Some") (EVar "i")))
(DFunDef false "selectedLeaf" (PWild PWild) (EVar "None"))
(DTypeSig false "leafOf" (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "leafOf" ((PCon "CTLeaf" (PVar "i"))) (EApp (EVar "Some") (EVar "i")))
(DFunDef false "leafOf" ((PCon "CTDrop" (PVar "t"))) (EApp (EVar "leafOf") (EVar "t")))
(DFunDef false "leafOf" (PWild) (EVar "None"))
(DTypeSig false "conBranch" (TyFun (TyCon "CTBranch") (TyCon "Bool")))
(DFunDef false "conBranch" ((PCon "CTBranch" (PCon "HCon" PWild PWild) PWild)) (EVar "True"))
(DFunDef false "conBranch" (PWild) (EVar "False"))
(DTypeSig false "branchFor" (TyFun (TyCon "String") (TyFun (TyCon "CTBranch") (TyApp (TyCon "Option") (TyCon "CTree")))))
(DFunDef false "branchFor" ((PVar "ctor") (PCon "CTBranch" (PCon "HCon" (PVar "c") PWild) (PVar "t"))) (EIf (EBinOp "==" (EVar "c") (EVar "ctor")) (EApp (EVar "Some") (EVar "t")) (EVar "None")))
(DFunDef false "branchFor" (PWild PWild) (EVar "None"))
(DTypeSig false "fieldsBlock" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "fieldsBlock" ((PVar "st") (PVar "ctor") (PVar "args") (PCon "CArm" (PCon "PCon" (PVar "c") PWild (PVar "pats")) (PList) (PVar "body"))) (EIf (EBinOp "==" (EVar "c") (EVar "ctor")) (EApp (EApp (EApp (EApp (EVar "boundBlock") (EVar "st")) (EVar "pats")) (EVar "args")) (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "fieldsBlock" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "boundBlock" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "boundBlock" ((PVar "st") (PVar "pats") (PVar "args") (PVar "body")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "pats")) (EApp (EMethodRef "length") (EVar "args"))) (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EApp (EVar "laterFree") (EVar "st")) (EVar "pats")) (EVar "args"))) (EApp (EVar "Some") (EApp (EVar "CBlock") (EBinOp "++" (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "args")) (EListLit (EApp (EVar "CSExpr") (EVar "body")))))) (EVar "None")))
(DData Private "Rebound" () ((variant "Rebound" (ConNamed (field "keepsLet" (TyCon "Bool")) (field "continuation" (TyCon "CExpr"))))) ())
(DTypeSig false "bindingRule" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Rebound")))))))
(DFunDef false "bindingRule" ((PVar "facts") (PVar "x") (PVar "rhs") (PVar "body")) (EMatch (EApp (EApp (EApp (EApp (EVar "reboundParts") (EVar "facts")) (EVar "x")) (EVar "rhs")) (EListLit (EVar "body"))) (arm (PCon "Some" (PTuple (PVar "keeps") (PList (PCon "Some" (PVar "body2"))))) () (EApp (EVar "Some") (EApp (EApp (EVar "Rebound") (EVar "keeps")) (EVar "body2")))) (arm PWild () (EVar "None"))))
(DTypeSig false "reboundParts" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))))
(DFunDef false "reboundParts" ((PVar "facts") (PVar "x") (PAs "rhs" (PCon "CLam" PWild PWild)) (PVar "parts")) (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "readsAcross") (EFieldAccess (EVar "facts") "store")) (EVar "x")) (EVar "parts")) (ELit (LInt 1))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "anyChanged") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "takeLambda") (EFieldAccess (EVar "facts") "store")) (EVar "x")) (EVar "rhs"))) (EVar "parts")))) (ELam ((PVar "out")) (EApp (EVar "Some") (ETuple (EVar "False") (EVar "out")))))))
(DFunDef false "reboundParts" ((PVar "facts") (PVar "x") (PVar "rhs") (PVar "parts")) (ELet false (PVar "st") (EFieldAccess (EVar "facts") "store") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "knownCtor") (EFieldAccess (EVar "facts") "ctors")) (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ctor") (PVar "args")) () (ELet false (PVar "value") (EApp (EApp (EVar "isValue") (EFieldAccess (EVar "facts") "ctors")) (EVar "rhs")) (ELet false (PVar "moved") (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "any") (EVar "isLambda")) (EVar "args")) (EVar "value")) (EBinOp "==" (EApp (EApp (EApp (EVar "readsAcross") (EVar "st")) (EVar "x")) (EVar "parts")) (ELit (LInt 1)))) (ELet false (PVar "bound") (EApp (EApp (EVar "Bound") (EVar "ctor")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "fieldRead") (EVar "st")) (EVar "moved"))) (EVar "args"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "anyChanged") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "throughBinding") (EVar "st")) (EVar "x")) (EVar "bound"))) (EVar "parts")))) (ELam ((PVar "out")) (ELet false (PVar "after") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "part") (PVar "part2")) (EApp (EApp (EVar "optionOr") (EVar "part")) (EVar "part2")))) (EVar "parts")) (EVar "out")) (EApp (EVar "Some") (ETuple (EBinOp "||" (EApp (EVar "not") (EVar "value")) (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "mentions") (EVar "st")) (EListLit (EVar "x")))) (EVar "after"))) (EVar "out")))))))))))))))
(DTypeSig false "readsAcross" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Int")))))
(DFunDef false "readsAcross" ((PVar "st") (PVar "x") (PVar "parts")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "part")) (EBinOp "+" (EVar "n") (EApp (EApp (EApp (EVar "readCount") (EVar "st")) (EVar "x")) (EVar "part"))))) (ELit (LInt 0))) (EVar "parts")))
(DTypeSig false "anyChanged" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "CExpr"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "anyChanged" ((PVar "parts")) (EIf (EApp (EApp (EDictApp "any") (EVar "isSome")) (EVar "parts")) (EApp (EVar "Some") (EVar "parts")) (EVar "None")))
(DTypeSig false "takeLambda" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "takeLambda" ((PVar "st") (PVar "x") (PVar "lam") (PVar "part")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "applyOnce") (EVar "st")) (EVar "x")) (EVar "lam")) (EVar "omEmpty")) (EVar "part")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "placeIfOnce") (EVar "st")) (EVar "x")) (EVar "lam")) (EVar "part"))) (arm (PVar "applied") () (EVar "applied"))))
(DTypeSig false "bindStmts" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "bindStmts" ((PVar "facts") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "go" (clause ((PVar "decided") (PCons (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "x") PWild PWild) (PVar "rhs"))) (PAs "rest" (PCons PWild PWild)))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "knownCtor") (EFieldAccess (EVar "facts") "ctors")) (EVar "rhs"))) (EBlock (DoLet false false (PVar "names") (EMatch (EVar "decided") (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EApp (EApp (EVar "decidedIn") (EFieldAccess (EVar "facts") "store")) (EApp (EVar "CBlock") (EBinOp "::" (EVar "s") (EVar "rest"))))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "names")) (EApp (EApp (EApp (EApp (EApp (EVar "bindOne") (EApp (EVar "Some") (EVar "names"))) (EVar "s")) (EVar "x")) (EVar "rhs")) (EVar "rest")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "names"))) (EVar "rest")))))) (EIf (EApp (EVar "isLambda") (EVar "rhs")) (EApp (EApp (EApp (EApp (EApp (EVar "bindOne") (EVar "decided")) (EVar "s")) (EVar "x")) (EVar "rhs")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PVar "decided") (PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EVar "decided")) (EVar "rest")))) (clause (PWild (PList)) (EListLit))) (lgb "bindOne" (clause ((PVar "decided") (PVar "s") (PVar "x") (PVar "rhs") (PVar "rest")) (EMatch (EApp (EApp (EApp (EApp (EVar "bindingRule") (EVar "facts")) (EVar "x")) (EVar "rhs")) (EApp (EVar "CBlock") (EVar "rest"))) (arm (PCon "Some" (PCon "Rebound" (PCon "True") (PCon "CBlock" (PVar "rest2")))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EVar "decided")) (EVar "rest2"))))) (arm (PCon "Some" (PCon "Rebound" (PCon "False") (PCon "CBlock" (PVar "rest2")))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EVar "go") (EVar "decided")) (EVar "rest2")))) (arm PWild () (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EVar "decided")) (EVar "rest")))))))) (EMatch (EApp (EApp (EVar "placeLambdas") (EVar "facts")) (EVar "stmts")) (arm (PCon "Some" (PTuple (PVar "placed") (PVar "count"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (EDictApp "count")))) (DoExpr (EVar "placed")))) (arm (PCon "None") () (EMatch (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "ctorLet") (EFieldAccess (EVar "facts") "ctors"))) (EVar "stmts")) (arm (PCons PWild (PCons PWild (PCons PWild (PCons PWild PWild)))) () (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "openLast") (EFieldAccess (EVar "facts") "store")) (EVar "stmts"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "bindByReader") (EVar "facts")) (EVar "fires")) (EVar "opened")) (arm (PCon "Some" (PVar "out")) () (EVar "out")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (EApp (EApp (EVar "decidedIn") (EFieldAccess (EVar "facts") "store")) (EApp (EVar "CBlock") (EVar "stmts"))))) (EVar "opened"))))))) (arm PWild () (EApp (EApp (EVar "go") (EVar "None")) (EVar "stmts"))))))))
(DData Private "Readers" () ((variant "Readers" (ConNamed (field "rdStmts" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "CStmt")))) (field "rdAt" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) (field "rdBinds" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "rdStore" (TyCon "Store"))))) ())
(DTypeSig false "bindByReader" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "bindByReader" ((PVar "facts") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "taken" (clause ((PVar "rd")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "bindAt") (EVar "facts")) (EVar "fires")) (EVar "rd"))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EApp (EMethodRef "length") (EVar "stmts")) (ELit (LInt 1))) false))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "entries") (EUnOp "!" (EFieldAccess (EVar "rd") "rdStmts"))))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readersOf") (EFieldAccess (EVar "facts") "store")) (EVar "stmts"))) (ELam ((PVar "rd")) (EApp (EVar "Some") (EApp (EVar "taken") (EVar "rd")))))))
(DTypeSig false "readersOf" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyCon "Readers")))))
(DFunDef false "readersOf" ((PVar "st") (PVar "stmts")) (ELet false (PVar "numbered") (EApp (EVar "indexed") (EVar "stmts")) (ELet false (PVar "bound") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "i") (PVar "s"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "i")))) (EApp (EVar "stmtBinders") (EVar "s"))))) (EVar "numbered")) (ELet false (PVar "binds") (EApp (EApp (EVar "omFromPairs") (EVar "bound")) (EVar "omEmpty")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "omSize") (EVar "binds")) (EApp (EMethodRef "length") (EVar "bound"))) (EApp (EApp (EDictApp "any") (EVar "changesState")) (EVar "stmts"))) (EVar "None") (EApp (EVar "Some") (ELit LUnit)))) (ELam (PWild) (ELet false (PVar "rd") (ERecordCreate "Readers" ((fa "rdStmts" (EApp (EVar "Ref") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "i") (PVar "s"))) (EApp (EApp (EApp (EVar "insert") (EVar "i")) (EVar "s")) (EVar "m")))) (EMethodRef "empty")) (EVar "numbered")))) (fa "rdAt" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "rdBinds" (EVar "binds")) (fa "rdStore" (EVar "st")))) (EIf (EApp (EApp (EDictApp "all") (EApp (EVar "noteStmt") (EVar "rd"))) (EVar "numbered")) (EApp (EVar "Some") (EVar "rd")) (EVar "None")))))))))
(DTypeSig false "changesState" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "changesState" ((PVar "s")) (EBinOp "||" (EApp (EVar "assigns") (EVar "s")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EVar "assignsHere") (EVar "e"))))) (EVar "False")) (EApp (EVar "stmtExpr") (EVar "s")))))
(DTypeSig false "assignsHere" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "assignsHere" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EVar "assigns")) (EVar "stmts")))
(DFunDef false "assignsHere" (PWild) (EVar "False"))
(DTypeSig false "noteStmt" (TyFun (TyCon "Readers") (TyFun (TyTuple (TyCon "Int") (TyCon "CStmt")) (TyCon "Bool"))))
(DFunDef false "noteStmt" ((PVar "rd") (PTuple (PVar "i") (PVar "s"))) (EBlock (DoLet false false (PVar "own") (EMatch (EVar "s") (arm (PCon "CSLet" (PCon "True") PWild PWild) () (EVar "i")) (arm PWild () (EBinOp "-" (EVar "i") (ELit (LInt 1)))))) (DoLet false false (PVar "inOrder") (EApp (EVar "Ref") (EVar "True"))) (DoLet false true (PVar "note") (ELam ((PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "rd") "rdBinds")) (arm (PCon "Some" (PVar "at")) () (EIf (EBinOp ">" (EVar "at") (EVar "own")) (EApp (EApp (EVar "$setRef") (EVar "inOrder")) (EVar "False")) (EApp (EApp (EApp (EVar "addReader") (EVar "rd")) (EVar "i")) (EVar "x")))) (arm (PCon "None") () (ELit LUnit))))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "note")) (EApp (EApp (EVar "mentioned") (EFieldAccess (EVar "rd") "rdStore")) (EApp (EVar "stmtExpr") (EVar "s"))))) (DoExpr (EUnOp "!" (EVar "inOrder")))))
(DTypeSig false "addReader" (TyFun (TyCon "Readers") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "addReader" ((PVar "rd") (PVar "i") (PVar "x")) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "optionOr") (EMethodRef "empty")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdAt"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rd") "rdAt")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "insert") (EVar "i")) (ELit LUnit)) (EVar "at"))) (EUnOp "!" (EFieldAccess (EVar "rd") "rdAt")))))))
(DTypeSig false "mentioned" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mentioned" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EApp (EVar "omKeys") (EFieldAccess (EVar "h") "heReads")) (EVar "acc"))) (arm (PCon "None") () (EMatch (EApp (EVar "readName") (EVar "node")) (arm (PCon "Some" (PVar "x")) () (EBinOp "::" (EVar "x") (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))))) (EListLit)) (EVar "e")))
(DTypeSig false "bindAt" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Readers") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "bindAt" ((PVar "facts") (PVar "fires") (PVar "rd") (PVar "i")) (EMatch (EApp (EApp (EVar "M.get") (EVar "i")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdStmts"))) (arm (PCon "Some" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "x") PWild PWild) (PVar "rhs"))) ((GBool (EApp (EApp (EVar "readThroughLet") (EVar "facts")) (EVar "rhs")))) (EBlock (DoLet false false (PVar "at") (EApp (EVar "keys") (EApp (EApp (EVar "optionOr") (EMethodRef "empty")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdAt")))))) (DoLet false false (PVar "parts") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "j")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "CBlock") (EListLit (EVar "s"))))) (EApp (EApp (EVar "M.get") (EVar "j")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdStmts")))))) (EVar "at"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "reboundParts") (EVar "facts")) (EVar "x")) (EVar "rhs")) (EVar "parts")) (arm (PCon "Some" (PTuple (PVar "keeps") (PVar "out"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (ELit (LInt 1))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "mentioned") (EFieldAccess (EVar "rd") "rdStore")) (EVar "rhs"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "j") (PVar "part"))) (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "setStmt") (EVar "rd")) (EVar "j")) (EVar "names"))) (EVar "part")))) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "j") (PVar "part")) (ETuple (EVar "j") (EVar "part")))) (EVar "at")) (EVar "out")))) (DoExpr (EIf (EApp (EVar "not") (EVar "keeps")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rd") "rdStmts")) (EApp (EApp (EVar "delete") (EVar "i")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdStmts")))) (ELit LUnit))))) (arm (PCon "None") () (ELit LUnit)))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "readThroughLet" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "readThroughLet" ((PVar "facts") (PVar "rhs")) (EBinOp "||" (EApp (EVar "isLambda") (EVar "rhs")) (EApp (EVar "isSome") (EApp (EApp (EVar "knownCtor") (EFieldAccess (EVar "facts") "ctors")) (EVar "rhs")))))
(DTypeSig false "setStmt" (TyFun (TyCon "Readers") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "setStmt" ((PVar "rd") (PVar "j") (PVar "names") (PCon "CBlock" (PList (PVar "s")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rd") "rdStmts")) (EApp (EApp (EApp (EVar "insert") (EVar "j")) (EVar "s")) (EUnOp "!" (EFieldAccess (EVar "rd") "rdStmts"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "rd") "rdBinds")) (EApp (EApp (EApp (EVar "addReader") (EVar "rd")) (EVar "j")) (EVar "x")) (ELit LUnit)))) (EVar "names")))))
(DFunDef false "setStmt" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "simplify: a rule left a statement another shape"))))
(DTypeSig false "openLast" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "openLast" ((PVar "st") (PVar "stmts")) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "last")) (PVar "revLead")) () (EApp (EVar "reverseL") (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EVar "opened") (EVar "st")) (EVar "last"))) (EVar "revLead")))) (arm PWild () (EVar "stmts"))))
(DTypeSig false "isValue" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isValue" (PWild (PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "isValue" (PWild (PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isValue" (PWild (PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isValue" ((PVar "ctors") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "isValue") (EVar "ctors")) (EVar "e")))
(DFunDef false "isValue" ((PVar "ctors") (PVar "e")) (EMatch (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EVar "e")) (arm (PCon "Some" (PTuple PWild (PVar "args"))) () (EApp (EApp (EDictApp "all") (EApp (EVar "isValue") (EVar "ctors"))) (EVar "args"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "throughBinding" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "Bound") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "throughBinding" ((PVar "st") (PVar "x") (PVar "bound") (PVar "body")) (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EApp (EVar "decidesOn") (EVar "st")) (EVar "x")) (EVar "body"))) (EApp (EApp (EVar "assignsAny") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "boundNames") (EVar "st")) (EVar "bound")))) (EVar "body"))) (EVar "None") (EApp (EApp (EApp (EApp (EVar "rewriteOnce") (EVar "st")) (EVar "x")) (EApp (EApp (EApp (EVar "readThrough") (EVar "st")) (EVar "x")) (EVar "bound"))) (EVar "body"))))
(DTypeSig false "rewriteOnce" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "rewriteOnce" ((PVar "st") (PVar "x") (PVar "f") (PVar "body")) (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EApp (EVar "rewriteInto") (EVar "st")) (EApp (EVar "readsName") (EVar "x"))) (EApp (EVar "f") (EVar "done"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "done")) (EApp (EVar "Some") (EVar "out")) (EVar "None")))))
(DTypeSig false "readThrough" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "Bound") (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "readThrough" ((PVar "st") (PVar "x") (PVar "bound") (PVar "done") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CVar" (PVar "y") PWild) (PVar "arms") (PVar "tree")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "y") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "selectThrough") (EVar "st")) (EVar "bound")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "scope"))) (EVar "arms")) (EVar "tree")) (arm (PCon "Some" (PVar "out")) () (EApp (EApp (EVar "block") (EVar "done")) (EVar "out"))) (arm (PCon "None") () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readThrough" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "boundNames" (TyFun (TyCon "Store") (TyFun (TyCon "Bound") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "boundNames" ((PVar "st") (PCon "Bound" PWild (PVar "reads"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "readNames") (EVar "st"))) (EVar "reads")))
(DTypeSig false "readNames" (TyFun (TyCon "Store") (TyFun (TyCon "FieldRead") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "readNames" (PWild (PCon "ReadAtom" (PVar "a"))) (EApp (EVar "atomNames") (EVar "a")))
(DFunDef false "readNames" ((PVar "st") (PCon "ReadLam" (PVar "lam") PWild)) (EApp (EApp (EVar "freeIn") (EVar "st")) (EVar "lam")))
(DFunDef false "readNames" (PWild (PCon "ReadNone")) (EListLit))
(DTypeSig false "topLevelDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "topLevelDecision" ((PVar "facts") (PVar "scope") (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "facts") "values"))) (ELam ((PVar "bound")) (EApp (EApp (EApp (EApp (EApp (EVar "selectThrough") (EFieldAccess (EVar "facts") "store")) (EVar "bound")) (EVar "scope")) (EVar "arms")) (EVar "tree")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "topLevelDecision" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "valueArm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "CExpr")))))))))
(DFunDef false "valueArm" ((PVar "facts") (PVar "scope") (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "facts") "values"))) (ELam ((PVar "bound")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "selectThrough") (EFieldAccess (EVar "facts") "store")) (EVar "bound")) (EVar "scope")) (EVar "arms")) (EVar "tree"))) (ELam ((PVar "out")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EApp (EVar "boundCtor") (EVar "bound"))) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "out"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "valueArm" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "boundCtor" (TyFun (TyCon "Bound") (TyCon "String")))
(DFunDef false "boundCtor" ((PCon "Bound" (PVar "ctor") PWild)) (EVar "ctor"))
(DTypeSig false "selectThrough" (TyFun (TyCon "Store") (TyFun (TyCon "Bound") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "selectThrough" ((PVar "st") (PCon "Bound" (PVar "ctor") (PVar "reads")) (PVar "outer") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (ELam ((PVar "arm")) (EApp (EApp (EApp (EApp (EApp (EVar "readArm") (EVar "st")) (EVar "ctor")) (EVar "reads")) (EVar "outer")) (EVar "arm")))))))
(DTypeSig false "readArm" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldRead")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "readArm" ((PVar "st") (PVar "ctor") (PVar "reads") (PVar "outer") (PCon "CArm" (PCon "PCon" (PVar "c") PWild (PVar "pats")) (PList) (PVar "body"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "ctor")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "pats")) (EApp (EMethodRef "length") (EVar "reads")))) (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "readFields") (EVar "st")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "outer"))) (EVar "pats")) (EVar "reads")) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lets") (PVar "body2")) () (EApp (EVar "Some") (EApp (EVar "CBlock") (EBinOp "++" (EVar "lets") (EListLit (EApp (EVar "CSExpr") (EVar "body2")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readArm" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "readFields" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "FieldRead")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr")))))))))
(DFunDef false "readFields" ((PVar "st") (PVar "inner") (PVar "pats0") (PVar "reads0") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "pat") (PVar "pats")) (PCons (PVar "read") (PVar "reads"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "pats")) (EVar "reads"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lets") (PVar "body2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "readField") (EVar "st")) (EVar "inner")) (EVar "pat")) (EVar "read")) (EVar "lets")) (EVar "body2"))))))) (clause (PWild PWild) (EApp (EVar "Some") (ETuple (EListLit) (EVar "body")))))) (EApp (EApp (EVar "go") (EVar "pats0")) (EVar "reads0"))))
(DTypeSig false "readField" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyFun (TyCon "FieldRead") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr"))))))))))
(DFunDef false "readField" (PWild PWild (PCon "PWild") PWild (PVar "lets") (PVar "body")) (EApp (EVar "Some") (ETuple (EVar "lets") (EVar "body"))))
(DFunDef false "readField" (PWild (PVar "inner") (PAs "pat" (PCon "PVar" PWild PWild PWild)) (PCon "ReadAtom" (PVar "a")) (PVar "lets") (PVar "body")) (EIf (EApp (EApp (EVar "capturedIn") (EVar "inner")) (EVar "a")) (EVar "None") (EApp (EVar "Some") (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "a")) (EVar "lets")) (EVar "body")))))
(DFunDef false "readField" ((PVar "st") PWild (PCon "PVar" (PVar "p") PWild PWild) PWild (PVar "lets") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "mentions") (EVar "st")) (EListLit (EVar "p"))) (EVar "body"))) (EApp (EVar "Some") (ETuple (EVar "lets") (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readField" ((PVar "st") (PVar "inner") (PCon "PVar" (PVar "p") PWild PWild) (PCon "ReadLam" (PVar "lam") (PCon "True")) (PVar "lets") (PVar "body")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "body2")) (ETuple (EVar "lets") (EVar "body2")))) (EApp (EApp (EApp (EApp (EApp (EVar "applyOnce") (EVar "st")) (EVar "p")) (EVar "lam")) (EVar "inner")) (EVar "body"))))
(DFunDef false "readField" (PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "applyOnce" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "applyOnce" ((PVar "st") (PVar "x") (PAs "lam" (PCon "CLam" (PVar "pats") (PVar "lamBody"))) (PVar "outer") (PVar "body")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "readCount") (EVar "st")) (EVar "x")) (EVar "body")) (ELit (LInt 1))) (EBlock (DoLet false false (PVar "free") (EApp (EApp (EVar "freeIn") (EVar "st")) (EVar "lam"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "outer")))) (EVar "free")) (EApp (EApp (EVar "assignsAny") (EVar "free")) (EVar "body"))) (EVar "None") (EApp (EApp (EApp (EApp (EVar "rewriteOnce") (EVar "st")) (EVar "x")) (EApp (EApp (EApp (EApp (EApp (EVar "applyAt") (EVar "st")) (EVar "x")) (EVar "pats")) (EVar "lamBody")) (EVar "free"))) (EVar "body"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "applyOnce" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig true "placeOnce" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "placeOnce" () (EApp (EVar "placeIfOnce") (EApp (EVar "noStore") (ELit LUnit))))
(DTypeSig false "placeIfOnce" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "placeIfOnce" ((PVar "st") (PVar "x") (PVar "lam") (PVar "body")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "readCount") (EVar "st")) (EVar "x")) (EVar "body")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EApp (EVar "outsideReads") (EVar "st")) (EVar "x")) (EVar "body")) (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "free") (EApp (EApp (EVar "freeIn") (EVar "st")) (EVar "lam"))) (DoExpr (EIf (EApp (EApp (EVar "assignsAny") (EVar "free")) (EVar "body")) (EVar "None") (EApp (EApp (EApp (EApp (EVar "rewriteOnce") (EVar "st")) (EVar "x")) (EApp (EApp (EApp (EVar "placeAt") (EVar "x")) (EVar "lam")) (EVar "free"))) (EVar "body"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "placeAt" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "placeAt" ((PVar "x") (PVar "lam") (PVar "free") (PVar "done") (PVar "scope") (PCon "CVar" (PVar "y") PWild)) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "y") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")))) (EVar "free")))) (EApp (EApp (EVar "block") (EVar "done")) (EVar "lam")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "placeAt" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "outsideReads" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "outsideReads" ((PVar "st") (PVar "x") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PCon "CLam" PWild PWild)) (ELit (LInt 0))) (clause ((PCon "CLetGroup" PWild (PVar "body"))) (EApp (EVar "go") (EVar "body"))) (clause ((PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EIf (EApp (EApp (EVar "readsName") (EVar "x")) (EVar "h")) (EApp (EVar "go") (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h"))) (ELit (LInt 0)))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "foldKids") (ELam ((PVar "n") (PVar "kid")) (EBinOp "+" (EVar "n") (EApp (EVar "go") (EVar "kid"))))) (EIf (EApp (EApp (EVar "touches") (EListLit (EVar "x"))) (EVar "e")) (ELit (LInt 1)) (ELit (LInt 0)))) (EVar "e"))))))) (EApp (EVar "go") (EVar "e0"))))
(DTypeSig false "applyAt" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))))
(DFunDef false "applyAt" ((PVar "st") (PVar "x") (PVar "pats") (PVar "lamBody") (PVar "free") (PVar "done") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "f") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")))) (EVar "free")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EApp (EApp (EVar "block") (EVar "done")) (EVar "out")))) (EApp (EApp (EApp (EApp (EVar "boundBlock") (EVar "st")) (EVar "pats")) (EVar "args")) (EVar "lamBody")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "applyAt" (PWild PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "assignsAny" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "assignsAny" ((PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "assignsIn") (EVar "names")) (EVar "node"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "assignsIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "assignsIn" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "assignsIn" (PWild PWild) (EVar "False"))
(DTypeSig false "batchLeast" (TyCon "Int"))
(DFunDef false "batchLeast" () (ELit (LInt 4)))
(DData Private "ReadPlace" () ((variant "ReadPlace" (ConNamed (field "rpHead" (TyCon "Bool")) (field "rpUnder" (TyCon "Bool"))))) ())
(DData Private "Reads" () ((variant "Reads" (ConNamed (field "rsLets" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "rsCount" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "rsPlace" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ReadPlace")))) (field "rsReaders" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "rsCells" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rsOther" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Private "Placing" () ((variant "Placing" (ConNamed (field "plAt" (TyCon "Int")) (field "plLam" (TyCon "CExpr")) (field "plFree" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "plPlace" (TyCon "ReadPlace")) (field "plDone" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Private "Placer" () ((variant "Placer" (ConNamed (field "prLams" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Placing")))) (field "prBound" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "prTaken" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Placing"))))) (field "prNames" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "prCount" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "prStuck" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "prStore" (TyCon "Store"))))) ())
(DTypeSig false "placeLambdas" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Int"))))))
(DFunDef false "placeLambdas" ((PVar "facts") (PVar "stmts")) (ELet false (PVar "numbered") (EApp (EVar "indexed") (EVar "stmts")) (ELet false (PVar "lets") (EApp (EApp (EMethodRef "filterMap") (EVar "lambdaLet")) (EVar "numbered")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "<" (EApp (EMethodRef "length") (EVar "lets")) (EVar "batchLeast")) (EVar "None") (EApp (EVar "Some") (ELit LUnit)))) (ELam (PWild) (ELet false (PVar "cells") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "ctorLet") (EFieldAccess (EVar "facts") "ctors"))) (EVar "stmts"))) (EVar "omEmpty")) (ELet false (PVar "reads") (EApp (EApp (EApp (EApp (EVar "readsOf") (EFieldAccess (EVar "facts") "store")) (EApp (EApp (EVar "omFromPairs") (EVar "lets")) (EVar "omEmpty"))) (EVar "cells")) (EVar "numbered")) (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "omSize") (EFieldAccess (EVar "reads") "rsLets")) (EApp (EMethodRef "length") (EVar "lets"))) (EUnOp "!" (EFieldAccess (EVar "reads") "rsOther"))) (EVar "None") (EBlock (DoLet false false (PVar "once") (EApp (EVar "onceRead") (EVar "reads"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "once")) (ELit (LInt 0))) (EApp (EVar "Some") (ETuple (EVar "stmts") (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "pr") (ERecordCreate "Placer" ((fa "prLams" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "prBound" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "prTaken" (EApp (EVar "Ref") (EListLit))) (fa "prNames" (EFieldAccess (EVar "reads") "rsLets")) (fa "prCount" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "prStuck" (EApp (EVar "Ref") (EVar "False"))) (fa "prStore" (EFieldAccess (EVar "facts") "store"))))) (DoLet false false (PVar "out") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "placeStmt") (EVar "pr")) (EVar "once")) (EUnOp "!" (EFieldAccess (EVar "reads") "rsReaders")))) (EVar "numbered"))) (DoExpr (EIf (EUnOp "!" (EFieldAccess (EVar "pr") "prStuck")) (EVar "None") (EApp (EVar "Some") (ETuple (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "keptStmt") (EUnOp "!" (EFieldAccess (EVar "pr") "prLams")))) (EVar "out")) (EUnOp "!" (EFieldAccess (EVar "pr") "prCount"))))))))))))))))))
(DTypeSig false "lambdaLet" (TyFun (TyTuple (TyCon "Int") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "lambdaLet" ((PTuple (PVar "i") (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "x") PWild PWild) (PCon "CLam" PWild PWild)))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "i"))))
(DFunDef false "lambdaLet" (PWild) (EVar "None"))
(DTypeSig false "ctorLet" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CStmt") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "ctorLet" ((PVar "ctors") (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "x") PWild PWild) (PVar "rhs"))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "x"))) (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EVar "rhs"))))
(DFunDef false "ctorLet" (PWild PWild) (EVar "None"))
(DTypeSig false "readsOf" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "CStmt"))) (TyCon "Reads"))))))
(DFunDef false "readsOf" ((PVar "st") (PVar "lets") (PVar "cells") (PVar "stmts")) (EBlock (DoLet false false (PVar "rs") (ERecordCreate "Reads" ((fa "rsLets" (EVar "lets")) (fa "rsCount" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "rsPlace" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "rsReaders" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "rsCells" (EVar "cells")) (fa "rsOther" (EApp (EVar "Ref") (EVar "False")))))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "scanStmt") (EVar "st")) (EVar "rs"))) (EVar "stmts"))) (DoExpr (EVar "rs"))))
(DTypeSig false "scanStmt" (TyFun (TyCon "Store") (TyFun (TyCon "Reads") (TyFun (TyTuple (TyCon "Int") (TyCon "CStmt")) (TyCon "Unit")))))
(DFunDef false "scanStmt" ((PVar "st") (PVar "rs") (PTuple (PVar "j") (PVar "stmt"))) (EIf (EApp (EApp (EVar "startsOther") (EVar "rs")) (EVar "stmt")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsOther")) (EVar "True")) (EApp (EApp (EApp (EApp (EApp (EVar "scanReads") (EVar "st")) (EVar "rs")) (EVar "j")) (EVar "False")) (EApp (EVar "stmtExpr") (EVar "stmt")))))
(DTypeSig false "startsOther" (TyFun (TyCon "Reads") (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "startsOther" (PWild (PCon "CSAssign" PWild PWild)) (EVar "True"))
(DFunDef false "startsOther" ((PVar "rs") (PCon "CSLet" PWild PWild (PCon "CVar" (PVar "x") PWild))) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "rs") "rsLets")))
(DFunDef false "startsOther" (PWild PWild) (EVar "False"))
(DTypeSig false "scanReads" (TyFun (TyCon "Store") (TyFun (TyCon "Reads") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "Unit")))))))
(DFunDef false "scanReads" ((PVar "st") (PVar "rs") (PVar "j") (PVar "under0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "under") (PCon "CApp" (PCon "CVar" (PVar "x") PWild) (PVar "args") PWild)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "noteRead") (EVar "rs")) (EVar "j")) (EVar "x")) (EApp (EApp (EVar "ReadPlace") (EVar "True")) (EVar "under")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "go") (EVar "under"))) (EVar "args"))))) (clause (PWild (PCon "CLam" PWild (PVar "body"))) (EApp (EApp (EVar "go") (EVar "True")) (EVar "body"))) (clause ((PVar "under") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "each") (EVar "goClause")) (EVar "clauses")))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "go") (EVar "under")) (EVar "body"))))) (clause ((PVar "under") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EIf (EBinOp "||" (EApp (EApp (EVar "readsKeyOf") (EFieldAccess (EVar "rs") "rsLets")) (EVar "h")) (EApp (EApp (EVar "readsKeyOf") (EFieldAccess (EVar "rs") "rsCells")) (EVar "h"))) (EApp (EApp (EVar "go") (EVar "under")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h"))) (ELit LUnit))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "noteOther") (EVar "rs")) (EVar "e"))) (DoExpr (EMatch (EApp (EVar "readName") (EVar "e")) (arm (PCon "Some" (PVar "x")) () (EApp (EApp (EApp (EApp (EVar "noteRead") (EVar "rs")) (EVar "j")) (EVar "x")) (EApp (EApp (EVar "ReadPlace") (EVar "False")) (EVar "under")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "foldKids") (ELam (PWild (PVar "kid")) (EApp (EApp (EVar "go") (EVar "under")) (EVar "kid")))) (ELit LUnit)) (EVar "e")))))))))) (lgb "goClause" (clause ((PCon "CClause" PWild (PVar "rhs"))) (EApp (EApp (EVar "go") (EVar "True")) (EVar "rhs"))))) (EApp (EApp (EVar "go") (EVar "under0")) (EVar "e0"))))
(DTypeSig false "noteOther" (TyFun (TyCon "Reads") (TyFun (TyCon "CExpr") (TyCon "Unit"))))
(DFunDef false "noteOther" ((PVar "rs") (PCon "CBlock" (PVar "stmts"))) (EIf (EApp (EApp (EDictApp "any") (EVar "assigns")) (EVar "stmts")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsOther")) (EVar "True")) (ELit LUnit)))
(DFunDef false "noteOther" ((PVar "rs") (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) PWild PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "rs") "rsCells")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsOther")) (EVar "True")) (ELit LUnit)))
(DFunDef false "noteOther" (PWild PWild) (ELit LUnit))
(DTypeSig false "noteRead" (TyFun (TyCon "Reads") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "ReadPlace") (TyCon "Unit"))))))
(DFunDef false "noteRead" ((PVar "rs") (PVar "j") (PVar "x") (PVar "place")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "rs") "rsLets")) (arm (PCon "Some" (PVar "i")) () (EBlock (DoExpr (EIf (EBinOp "<=" (EVar "j") (EVar "i")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsOther")) (EVar "True")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsCount")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "rs") "rsCount")))))) (EUnOp "!" (EFieldAccess (EVar "rs") "rsCount"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsPlace")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "place")) (EUnOp "!" (EFieldAccess (EVar "rs") "rsPlace"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "rs") "rsReaders")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "j"))) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "rs") "rsReaders"))))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "onceRead" (TyFun (TyCon "Reads") (TyApp (TyCon "OrdMap") (TyCon "ReadPlace"))))
(DFunDef false "onceRead" ((PVar "rs")) (EBlock (DoLet false false (PVar "counts") (EUnOp "!" (EFieldAccess (EVar "rs") "rsCount"))) (DoExpr (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "x") (PVar "place"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "counts")) (EApp (EVar "Some") (ELit (LInt 1)))) (EBinOp "||" (EFieldAccess (EVar "place") "rpHead") (EApp (EVar "not") (EFieldAccess (EVar "place") "rpUnder")))))) (EApp (EVar "entries") (EUnOp "!" (EFieldAccess (EVar "rs") "rsPlace"))))) (EVar "omEmpty")))))
(DTypeSig false "placeStmt" (TyFun (TyCon "Placer") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ReadPlace")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "Int") (TyCon "CStmt")) (TyTuple (TyCon "Int") (TyCon "CStmt")))))))
(DFunDef false "placeStmt" ((PVar "pr") (PVar "once") (PVar "readers") (PTuple (PVar "j") (PVar "stmt"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "pr") "prTaken")) (EListLit))) (DoLet false false (PVar "out") (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "j"))) (EVar "readers")) (EApp (EApp (EApp (EVar "placeIn") (EVar "pr")) (EVar "once")) (EVar "stmt")) (EVar "stmt"))) (DoExpr (EMatch (ETuple (EApp (EVar "lambdaLet") (ETuple (EVar "j") (EVar "stmt"))) (EVar "out")) (arm (PTuple (PCon "Some" (PTuple (PVar "x") PWild)) (PCon "CSLet" PWild PWild (PVar "lam"))) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "once")) (arm (PCon "Some" (PVar "place")) () (EBlock (DoLet false false (PVar "placing") (EApp (EApp (EApp (EApp (EApp (EVar "Placing") (EVar "j")) (EVar "lam")) (EApp (EApp (EApp (EVar "freeAfter") (EFieldAccess (EVar "pr") "prStore")) (EUnOp "!" (EFieldAccess (EVar "pr") "prTaken"))) (EApp (EVar "stmtExpr") (EVar "stmt")))) (EVar "place")) (EApp (EVar "Ref") (EVar "False")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "pr") "prLams")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "placing")) (EUnOp "!" (EFieldAccess (EVar "pr") "prLams"))))))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "n")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "pr") "prBound")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "j")) (EUnOp "!" (EFieldAccess (EVar "pr") "prBound")))))) (EApp (EVar "stmtBinders") (EVar "stmt")))) (DoExpr (ETuple (EVar "j") (EVar "out")))))
(DTypeSig false "placeIn" (TyFun (TyCon "Placer") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ReadPlace")) (TyFun (TyCon "CStmt") (TyCon "CStmt")))))
(DFunDef false "placeIn" ((PVar "pr") (PVar "once") (PVar "stmt")) (EBlock (DoLet false false (PVar "entered") (EApp (EVar "readsKeyOf") (EVar "once"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "rewriteInto") (EFieldAccess (EVar "pr") "prStore")) (EVar "entered")) (EApp (EVar "placeRead") (EVar "pr"))) (EVar "omEmpty")) (EApp (EVar "CBlock") (EListLit (EVar "stmt")))) (arm (PCon "CBlock" (PCons (PVar "s") PWild)) () (EVar "s")) (arm PWild () (EVar "stmt"))))))
(DTypeSig false "freeAfter" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Placing"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "freeAfter" ((PVar "st") (PVar "taken") (PVar "lam")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "x") (PVar "placing"))) (EApp (EApp (EVar "union") (EFieldAccess (EVar "placing") "plFree")) (EApp (EApp (EVar "omDelete") (EVar "x")) (EVar "acc"))))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "freeIn") (EVar "st")) (EVar "lam"))) (EVar "omEmpty"))) (EVar "taken")))
(DTypeSig false "placeRead" (TyFun (TyCon "Placer") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "placeRead" ((PVar "pr") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "x") PWild) (PVar "args") (PVar "site")))) (EMatch (EApp (EApp (EApp (EVar "placingAt") (EVar "pr")) (EVar "scope")) (EVar "x")) (arm (PCon "Some" (PAs "placing" (PRec "Placing" ((rf "plLam" (PCon "CLam" (PVar "pats") (PVar "body")))) false))) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "pats")) (EApp (EMethodRef "length") (EVar "args"))) (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats"))) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "laterFree") (EFieldAccess (EVar "pr") "prStore")) (EVar "pats")) (EVar "args")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "pr") "prNames")))) (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "take") (EVar "pr")) (EVar "x")) (EVar "placing"))) (DoExpr (EApp (EVar "CBlock") (EBinOp "++" (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "args")) (EListLit (EApp (EVar "CSExpr") (EVar "body"))))))) (EApp (EApp (EVar "block") (EFieldAccess (EVar "pr") "prStuck")) (EVar "e"))) (EIf (EFieldAccess (EFieldAccess (EVar "placing") "plPlace") "rpUnder") (EVar "e") (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EApp (EVar "take") (EVar "pr")) (EVar "x")) (EVar "placing"))) (EVar "args")) (EVar "site"))))) (arm PWild () (EVar "e"))))
(DFunDef false "placeRead" ((PVar "pr") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "x") PWild))) (EMatch (EApp (EApp (EApp (EVar "placingAt") (EVar "pr")) (EVar "scope")) (EVar "x")) (arm (PCon "Some" (PVar "placing")) ((GBool (EApp (EVar "not") (EFieldAccess (EFieldAccess (EVar "placing") "plPlace") "rpHead")))) (EApp (EApp (EApp (EVar "take") (EVar "pr")) (EVar "x")) (EVar "placing"))) (arm PWild () (EVar "e"))))
(DFunDef false "placeRead" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "take" (TyFun (TyCon "Placer") (TyFun (TyCon "String") (TyFun (TyCon "Placing") (TyCon "CExpr")))))
(DFunDef false "take" ((PVar "pr") (PVar "x") (PVar "placing")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "placing") "plDone")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "pr") "prCount")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "pr") "prCount")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "pr") "prTaken")) (EBinOp "::" (ETuple (EVar "x") (EVar "placing")) (EUnOp "!" (EFieldAccess (EVar "pr") "prTaken"))))) (DoExpr (EFieldAccess (EVar "placing") "plLam"))))
(DTypeSig false "placingAt" (TyFun (TyCon "Placer") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Placing"))))))
(DFunDef false "placingAt" ((PVar "pr") (PVar "scope") (PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "pr") "prLams")))) (ELam ((PVar "placing")) (ELet false (PVar "rebound") (ELam ((PVar "n")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")) (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "n")) (EUnOp "!" (EFieldAccess (EVar "pr") "prBound")))) (EFieldAccess (EVar "placing") "plAt")))) (EIf (EBinOp "||" (EApp (EVar "rebound") (EVar "x")) (EApp (EApp (EDictApp "any") (EVar "rebound")) (EApp (EVar "omKeys") (EFieldAccess (EVar "placing") "plFree")))) (EVar "None") (EApp (EVar "Some") (EVar "placing")))))))
(DTypeSig false "keptStmt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Placing")) (TyFun (TyTuple (TyCon "Int") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyCon "CStmt")))))
(DFunDef false "keptStmt" ((PVar "lams") (PTuple (PVar "j") (PVar "stmt"))) (EMatch (EApp (EVar "lambdaLet") (ETuple (EVar "j") (EVar "stmt"))) (arm (PCon "Some" (PTuple (PVar "x") PWild)) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "lams")) (arm (PCon "Some" (PVar "placing")) ((GBool (EUnOp "!" (EFieldAccess (EVar "placing") "plDone")))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EVar "stmt"))))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "stmt")))))
(DTypeSig false "caseOfCase" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "caseOfCase" ((PVar "facts") (PVar "scope") (PVar "arms") (PVar "tree") (PVar "scrut")) (ELetGroup ((lgb "st" (clause () (EFieldAccess (EVar "facts") "store"))) (lgb "pushedRoot" (clause ((PVar "e")) (EIf (EApp (EVar "resultForm") (EVar "e")) (EApp (EApp (EVar "pushed") (EListLit)) (EVar "e")) (EVar "None")))) (lgb "pushed" (clause ((PVar "bound") (PAs "e" (PCon "CVar" PWild (PCon "ALocal" PWild PWild)))) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "pushed") (EVar "bound")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h")))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PVar "bound") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "yes"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "yes2") (PVar "picksYes")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "no"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "no2") (PVar "picksNo")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EVar "yes2")) (EVar "no2")) (EBinOp "++" (EVar "picksYes") (EVar "picksNo"))))))))))))) (clause ((PVar "bound") (PCon "CDecision" (PVar "s") (PVar "inner") (PVar "t"))) (ELet false (PVar "armBound") (EBinOp "++" (EVar "bound") (EApp (EApp (EDictApp "flatMap") (EVar "armBinders")) (EVar "inner"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EApp (EApp (EMethodRef "map") (EApp (EVar "pushedArm") (EVar "armBound"))) (EVar "inner")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "inner2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CDecision") (EVar "s")) (EVar "inner2")) (EVar "t")) (EVar "picked"))))))))) (clause ((PVar "bound") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "result")) (PVar "revLead")) () (EApp (EApp (EApp (EVar "pushedBlock") (EVar "bound")) (EApp (EVar "reverseL") (EVar "revLead"))) (EVar "result"))) (arm PWild () (EVar "None")))) (clause ((PVar "bound") (PVar "leaf")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EApp (EApp (EVar "knownArm") (EVar "facts")) (EVar "leaf")) (EVar "arms")) (EVar "tree"))) (EApp (EApp (EApp (EApp (EApp (EVar "valueArm") (EVar "facts")) (EApp (EApp (EVar "omFromNames") (EVar "bound")) (EVar "scope"))) (EVar "leaf")) (EVar "arms")) (EVar "tree")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "i") (PVar "out")) () (EIf (EApp (EApp (EApp (EVar "captures") (EVar "st")) (EVar "bound")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "out") (EListLit (EVar "i"))))))))))) (lgb "pushedBlock" (clause ((PVar "bound") (PVar "lead") (PVar "result")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EBinOp "++" (EVar "bound") (EApp (EApp (EDictApp "flatMap") (EVar "stmtBinders")) (EVar "lead")))) (EVar "result"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "result2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EVar "CBlock") (EBinOp "++" (EVar "lead") (EListLit (EApp (EVar "CSExpr") (EVar "result2"))))) (EVar "picked"))))))))) (lgb "pushedArm" (clause ((PVar "bound") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "body2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EVar "body2")) (EVar "picked")))))))) (clause (PWild (PVar "alt")) (EApp (EVar "Some") (ETuple (EVar "alt") (EListLit)))))) (EApp (EApp (EApp (EVar "withinCopyBudget") (EVar "st")) (EVar "arms")) (EApp (EVar "pushedRoot") (EVar "scrut")))))
(DTypeSig false "resultForm" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "resultForm" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CBlock" PWild)) (EVar "True"))
(DFunDef false "resultForm" (PWild) (EVar "False"))
(DTypeSig false "collect" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Int"))))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "collect" ((PList)) (EApp (EVar "Some") (ETuple (EListLit) (EListLit))))
(DFunDef false "collect" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EVar "x")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "a") (PVar "picksHere")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EVar "xs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "rest") (PVar "picksRest")) () (EApp (EVar "Some") (ETuple (EBinOp "::" (EVar "a") (EVar "rest")) (EBinOp "++" (EVar "picksHere") (EVar "picksRest")))))))))))))
(DTypeSig false "captures" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "CArm")) (TyCon "Bool")))))
(DFunDef false "captures" ((PVar "st") (PVar "bound") (PCon "Some" (PCon "CArm" PWild PWild (PVar "body")))) (EApp (EApp (EApp (EVar "mentions") (EVar "st")) (EVar "bound")) (EVar "body")))
(DFunDef false "captures" (PWild PWild PWild) (EVar "True"))
(DTypeSig false "withinCopyBudget" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "withinCopyBudget" ((PVar "st") (PVar "arms") (PCon "Some" (PTuple (PVar "out") (PVar "picked")))) (EIf (EApp (EApp (EDictApp "all") (EApp (EApp (EVar "copiesFit") (EVar "st")) (EVar "arms"))) (EApp (EVar "group") (EApp (EVar "sort") (EVar "picked")))) (EApp (EVar "Some") (EVar "out")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "withinCopyBudget" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "copiesFit" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))))
(DFunDef false "copiesFit" (PWild PWild (PList PWild)) (EVar "True"))
(DFunDef false "copiesFit" ((PVar "st") (PVar "arms") (PCons (PVar "i") (PVar "rest"))) (EMatch (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms")) (arm (PCon "Some" (PCon "CArm" PWild PWild (PVar "body"))) () (EBinOp "<=" (EBinOp "*" (EApp (EMethodRef "length") (EVar "rest")) (EApp (EApp (EVar "sizeOf") (EVar "st")) (EVar "body"))) (EVar "copyBudget"))) (arm PWild () (EVar "False"))))
(DFunDef false "copiesFit" (PWild PWild (PList)) (EVar "True"))
(DTypeSig false "scrutineeLet" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "scrutineeLet" ((PVar "st") (PVar "fires") (PVar "stmts")) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "last")) (PCons (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild PWild) (PVar "rhs")) (PVar "revLead"))) () (EMatch (EApp (EApp (EVar "opened") (EVar "st")) (EVar "last")) (arm (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "armsRead") (EVar "st")) (EVar "x")) (EVar "arms")))))) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "CDecision") (EVar "rhs")) (EVar "arms")) (EVar "tree"))) (EVar "revLead"))))) (arm PWild () (EVar "stmts")))) (arm PWild () (EVar "stmts"))))
(DTypeSig false "armsRead" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool")))))
(DFunDef false "armsRead" ((PVar "st") (PVar "x") (PVar "arms")) (EApp (EApp (EApp (EVar "mentions") (EVar "st")) (EListLit (EVar "x"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EVar "CLit") (EVar "LUnit"))) (EVar "arms")) (EApp (EVar "CTLeaf") (ELit (LInt 0))))))
(DTypeSig false "compareInts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "compareInts" ((PLit (LString "==")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "/=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "/=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "stepStmts" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "stepStmts" ((PVar "facts") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "attempt" (clause ((PVar "kept")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "runPass") (EVar "facts")) (EVar "kept")) (EVar "stmts"))) (DoExpr (EMatch (EFieldAccess (EVar "walk") "walkRefused") (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (EFieldAccess (EVar "walk") "walkFired")))) (DoExpr (EFieldAccess (EVar "walk") "walkOut")))) (arm (PCon "Some" (PVar "ord")) () (EApp (EVar "attempt") (EBinOp "::" (EVar "ord") (EVar "kept")))))))))) (EApp (EVar "attempt") (EListLit))))
(DData Private "Pending" () ((variant "Pending" (ConNamed (field "atOrd" (TyCon "Int")) (field "atTick" (TyCon "Int")) (field "atAtom" (TyCon "CExpr"))))) ())
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "psEnv" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Pending")))) (field "psBound" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "psWatch" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "psTick" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psOrd" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psFired" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psRefused" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int")))) (field "psStore" (TyCon "Store"))))) ())
(DTypeSig false "newPass" (TyFun (TyCon "Store") (TyCon "Pass")))
(DFunDef false "newPass" ((PVar "st")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Pass") (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EVar "None"))) (EVar "st")))
(DData Private "Walk" () ((variant "Walk" (ConNamed (field "walkOut" (TyApp (TyCon "List") (TyCon "CStmt"))) (field "walkFired" (TyCon "Int")) (field "walkRefused" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig false "runPass" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Walk")))))
(DFunDef false "runPass" ((PVar "facts") (PVar "kept") (PVar "stmts")) (EBlock (DoLet false false (PVar "ps") (EApp (EVar "newPass") (EFieldAccess (EVar "facts") "store"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EVar "passStmts") (EFieldAccess (EVar "facts") "binders")) (EVar "kept")) (EVar "ps")) (EVar "stmts"))) (DoExpr (EApp (EApp (EApp (EVar "Walk") (EVar "out")) (EUnOp "!" (EFieldAccess (EVar "ps") "psFired"))) (EUnOp "!" (EFieldAccess (EVar "ps") "psRefused"))))))
(DTypeSig false "passStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "passStmts" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "passStmts" ((PVar "table") (PVar "kept") (PVar "ps") (PCons (PVar "s0") (PVar "rest"))) (EBlock (DoLet false false (PVar "tick") (EApp (EVar "nextTick") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "passStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EApp (EApp (EVar "applyStmt") (EVar "ps")) (EVar "s0"))) (EVar "rest")))))
(DTypeSig false "passStmt" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs"))) (PAs "rest" (PCons PWild PWild))) (EMatch (EApp (EApp (EApp (EVar "atomFor") (EVar "table")) (EVar "bid")) (EVar "rhs")) (arm (PCon "Some" (PVar "atom")) () (EBlock (DoLet false false (PVar "ord") (EApp (EVar "nextOrdinal") (EVar "ps"))) (DoExpr (EIf (EApp (EApp (EDictApp "elem") (EVar "ord")) (EVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "adopt") (EVar "ps")) (EVar "tick")) (EVar "ord")) (EVar "y")) (EVar "atom"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "rest")))))))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs"))) (PVar "rest")) (EMatch (EApp (EApp (EApp (EVar "splitCheck") (EFieldAccess (EVar "ps") "psStore")) (EVar "pats")) (EVar "rhs")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "stmts") (PVar "leadNames"))) () (EIf (EApp (EMethodRef "isEmpty") (EVar "leadNames")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindStmt") (EVar "ps")) (EVar "tick")) (EVar "s"))) (DoLet false false (PVar "rest2") (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "mentions") (EFieldAccess (EVar "ps") "psStore")) (EVar "leadNames")) (EApp (EVar "CBlock") (EVar "rest2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest2")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest2"))))))))))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PVar "s") (PVar "rest")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest")))
(DTypeSig false "keepStmt" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))))
(DFunDef false "keepStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PVar "s") (PVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindStmt") (EVar "ps")) (EVar "tick")) (EVar "s"))) (DoExpr (EBinOp "::" (EVar "s") (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "rest"))))))
(DTypeSig false "nextTick" (TyFun (TyCon "Pass") (TyCon "Int")))
(DFunDef false "nextTick" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psTick")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EVar "r")))))
(DTypeSig false "nextOrdinal" (TyFun (TyCon "Pass") (TyCon "Int")))
(DFunDef false "nextOrdinal" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psOrd")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EVar "r")))))
(DTypeSig false "fire" (TyFun (TyCon "Pass") (TyCon "Unit")))
(DFunDef false "fire" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psFired")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1)))))))
(DTypeSig false "adopt" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Unit")))))))
(DFunDef false "adopt" ((PVar "ps") (PVar "tick") (PVar "ord") (PVar "y") (PVar "atom")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EVar "bindName") (EVar "ps")) (EVar "tick")) (EVar "y"))) (DoLet false false (PVar "env") (EFieldAccess (EVar "ps") "psEnv")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "y")) (EApp (EApp (EApp (EVar "Pending") (EVar "ord")) (EVar "tick")) (EVar "atom"))) (EUnOp "!" (EVar "env"))))) (DoExpr (EApp (EApp (EApp (EVar "watchName") (EVar "ps")) (EVar "ord")) (EVar "y"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "watchName") (EVar "ps")) (EVar "ord"))) (EApp (EVar "atomNames") (EVar "atom"))))))
(DTypeSig false "watchName" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "watchName" ((PVar "ps") (PVar "ord") (PVar "n")) (EBlock (DoLet false false (PVar "w") (EFieldAccess (EVar "ps") "psWatch")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "w")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "ord") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EUnOp "!" (EVar "w")))))) (EUnOp "!" (EVar "w")))))))
(DTypeSig false "bindName" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "bindName" ((PVar "ps") (PVar "tick") (PVar "n")) (EBlock (DoLet false false (PVar "b") (EFieldAccess (EVar "ps") "psBound")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "tick")) (EUnOp "!" (EVar "b")))))))
(DTypeSig false "bindStmt" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyCon "Unit")))))
(DFunDef false "bindStmt" ((PVar "ps") (PVar "tick") (PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "bindName") (EVar "ps")) (EVar "tick"))) (EApp (EVar "patBinders") (EVar "pat"))))
(DFunDef false "bindStmt" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "refuse" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "refuse" ((PVar "ps") (PVar "ord")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psRefused")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (EVar "ord")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "min") (EVar "ord"))) (EUnOp "!" (EVar "r")))))))))
(DTypeSig false "applyStmts" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "applyStmts" ((PVar "ps") (PVar "stmts")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (ELit (LInt 0))) (EVar "stmts") (EBlock (DoLet false false (PVar "taken") (EApp (EVar "pendingReads") (EVar "ps"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "renameInto") (EFieldAccess (EVar "ps") "psStore")) (EVar "taken")) (EApp (EVar "applyRead") (EVar "ps"))) (EVar "omEmpty")) (EApp (EVar "CBlock") (EVar "stmts"))) (arm (PCon "CBlock" (PVar "out")) () (EVar "out")) (arm PWild () (EVar "stmts")))))))
(DTypeSig false "applyStmt" (TyFun (TyCon "Pass") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "applyStmt" ((PVar "ps") (PVar "s")) (EMatch (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EListLit (EVar "s"))) (arm (PCons (PVar "s2") PWild) () (EVar "s2")) (arm (PList) () (EVar "s"))))
(DTypeSig false "pendingReads" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Held") (TyApp (TyCon "OrdMap") (TyCon "CExpr"))))))
(DFunDef false "pendingReads" ((PVar "ps") (PVar "scope") (PVar "h")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "y") (PVar "p"))) (EIf (EApp (EApp (EApp (EApp (EVar "capturing") (EVar "ps")) (EVar "scope")) (EApp (EApp (EVar "CVar") (EVar "y")) (EVar "AGlobal"))) (EFieldAccess (EVar "p") "atTick")) (EVar "acc") (EIf (EApp (EApp (EApp (EApp (EVar "capturing") (EVar "ps")) (EVar "scope")) (EFieldAccess (EVar "p") "atAtom")) (EFieldAccess (EVar "p") "atTick")) (EBlock (DoExpr (EApp (EApp (EVar "refuse") (EVar "ps")) (EFieldAccess (EVar "p") "atOrd"))) (DoExpr (EVar "acc"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "y")) (EFieldAccess (EVar "p") "atAtom")) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EVar "freeKeys") (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (EVar "h"))))
(DTypeSig false "applyRead" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "applyRead" ((PVar "ps") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "v") PWild))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "v")) (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "p")) () (EIf (EApp (EApp (EApp (EApp (EVar "capturing") (EVar "ps")) (EVar "scope")) (EVar "e")) (EFieldAccess (EVar "p") "atTick")) (EVar "e") (EIf (EApp (EApp (EApp (EApp (EVar "capturing") (EVar "ps")) (EVar "scope")) (EFieldAccess (EVar "p") "atAtom")) (EFieldAccess (EVar "p") "atTick")) (EBlock (DoExpr (EApp (EApp (EVar "refuse") (EVar "ps")) (EFieldAccess (EVar "p") "atOrd"))) (DoExpr (EVar "e"))) (EFieldAccess (EVar "p") "atAtom"))))))
(DFunDef false "applyRead" ((PVar "ps") PWild (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "noteAssign") (EVar "ps"))) (EVar "stmts"))) (DoExpr (EVar "e"))))
(DFunDef false "applyRead" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "noteAssign" (TyFun (TyCon "Pass") (TyFun (TyCon "CStmt") (TyCon "Unit"))))
(DFunDef false "noteAssign" ((PVar "ps") (PCon "CSAssign" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "ps") "psWatch"))) (arm (PCon "Some" (PVar "ords")) () (EApp (EApp (EDictApp "each") (EApp (EVar "refuse") (EVar "ps"))) (EVar "ords"))) (arm (PCon "None") () (ELit LUnit))))
(DFunDef false "noteAssign" (PWild PWild) (ELit LUnit))
(DTypeSig false "reboundSince" (TyFun (TyCon "Pass") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "reboundSince" ((PVar "ps") (PVar "n") (PVar "tick")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EUnOp "!" (EFieldAccess (EVar "ps") "psBound"))) (arm (PCon "Some" (PVar "t")) () (EBinOp ">" (EVar "t") (EVar "tick"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "capturing" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "capturing" ((PVar "ps") (PVar "scope") (PCon "CVar" (PVar "x") PWild) (PVar "tick")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")) (EApp (EApp (EApp (EVar "reboundSince") (EVar "ps")) (EVar "x")) (EVar "tick"))))
(DFunDef false "capturing" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "atomFor" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "BinderId") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "atomFor" (PWild PWild (PAs "rhs" (PCon "CVar" PWild PWild))) (EApp (EVar "Some") (EVar "rhs")))
(DFunDef false "atomFor" ((PVar "table") (PVar "bid") (PAs "rhs" (PCon "CLit" (PVar "l")))) (EIf (EBinOp "&&" (EApp (EVar "sharedLit") (EVar "l")) (EApp (EApp (EApp (EVar "statesType") (EVar "table")) (EVar "bid")) (EVar "l"))) (EApp (EVar "Some") (EVar "rhs")) (EVar "None")))
(DFunDef false "atomFor" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "sharedLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "sharedLit" ((PCon "LString" PWild)) (EVar "False"))
(DFunDef false "sharedLit" ((PCon "LFloat" PWild)) (EVar "False"))
(DFunDef false "sharedLit" (PWild) (EVar "True"))
(DTypeSig false "statesType" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Lit") (TyCon "Bool")))))
(DFunDef false "statesType" ((PVar "table") (PVar "bid") (PVar "l")) (EMatch (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid")) (arm (PCon "Some" (PVar "row")) () (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EApp (EVar "litRuntimeType") (EVar "l")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "substitute" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "substitute" ((PVar "st") (PVar "y") (PVar "atom") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "mentions") (EVar "st")) (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom")))) (EVar "body"))) (EApp (EVar "Some") (EVar "body")) (EBlock (DoLet false false (PVar "blocked") (EApp (EVar "Ref") (EVar "False"))) (DoLet false true (PVar "taken") (ELam ((PVar "scope")) (ELam ((PVar "h")) (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "readsFree") (EVar "y")) (EVar "h"))) (EApp (EApp (EVar "omHasKey") (EVar "y")) (EVar "scope"))) (EVar "omEmpty") (EIf (EApp (EApp (EVar "capturedIn") (EVar "scope")) (EVar "atom")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "omEmpty")) (EApp (EApp (EApp (EVar "omInsert") (EVar "y")) (EVar "atom")) (EVar "omEmpty"))))))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EApp (EVar "renameInto") (EVar "st")) (EVar "taken")) (EApp (EApp (EApp (EVar "replaceRead") (EVar "y")) (EVar "atom")) (EVar "blocked"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "blocked")) (EVar "None") (EApp (EVar "Some") (EVar "out")))))))
(DTypeSig false "replaceRead" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "n") PWild))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "y")) (EVar "scope")))) (EIf (EApp (EApp (EVar "capturedIn") (EVar "scope")) (EVar "atom")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EVar "atom")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") PWild (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "assignsTo") (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom"))))) (EVar "stmts")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "replaceRead" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "capturedIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "capturedIn" ((PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))
(DFunDef false "capturedIn" (PWild PWild) (EVar "False"))
(DTypeSig false "atomNames" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "atomNames" ((PCon "CVar" (PVar "x") PWild)) (EListLit (EVar "x")))
(DFunDef false "atomNames" (PWild) (EListLit))
(DTypeSig false "block" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "block" ((PVar "blocked") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "blocked")) (EVar "True"))) (DoExpr (EVar "x"))))
(DTypeSig false "splitTuple" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt"))))))))
(DFunDef false "splitTuple" ((PVar "st") (PVar "pats") (PVar "rhs") (PVar "continuation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "splitCheck") (EVar "st")) (EVar "pats")) (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "stmts") (PVar "leadNames")) () (EIf (EApp (EApp (EApp (EVar "mentions") (EVar "st")) (EVar "leadNames")) (EVar "continuation")) (EVar "None") (EApp (EVar "Some") (EVar "stmts"))))))))
(DTypeSig false "splitCheck" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "splitCheck" ((PVar "st") (PVar "pats") (PVar "rhs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "tupleParts") (EVar "st")) (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lead") (PVar "parts")) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "parts")) (EApp (EMethodRef "length") (EVar "pats"))) (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EApp (EVar "laterFree") (EVar "st")) (EVar "pats")) (EVar "parts"))) (EApp (EVar "Some") (ETuple (EBinOp "++" (EVar "lead") (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "parts"))) (EApp (EApp (EDictApp "flatMap") (EVar "stmtBinders")) (EVar "lead")))) (EVar "None")))))))
(DTypeSig false "tupleParts" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr")))))))
(DFunDef false "tupleParts" (PWild (PCon "CTuple" (PVar "parts"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "parts"))))
(DFunDef false "tupleParts" ((PVar "st") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "last")) (PVar "revLead")) () (EMatch (EApp (EApp (EVar "opened") (EVar "st")) (EVar "last")) (arm (PCon "CTuple" (PVar "parts")) () (EApp (EVar "Some") (ETuple (EApp (EVar "reverseL") (EVar "revLead")) (EVar "parts")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DFunDef false "tupleParts" (PWild PWild) (EVar "None"))
(DTypeSig true "simpleComponent" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "simpleComponent" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "simpleComponent" ((PCon "PWild")) (EVar "True"))
(DFunDef false "simpleComponent" (PWild) (EVar "False"))
(DTypeSig false "laterFree" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "laterFree" ((PVar "st") (PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "pats")) (PCons PWild (PVar "parts"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "mentions") (EVar "st")) (EListLit (EVar "x")))) (EVar "parts"))) (EApp (EApp (EApp (EVar "laterFree") (EVar "st")) (EVar "pats")) (EVar "parts"))))
(DFunDef false "laterFree" ((PVar "st") (PCons PWild (PVar "pats")) (PCons PWild (PVar "parts"))) (EApp (EApp (EApp (EVar "laterFree") (EVar "st")) (EVar "pats")) (EVar "parts")))
(DFunDef false "laterFree" (PWild PWild PWild) (EVar "True"))
