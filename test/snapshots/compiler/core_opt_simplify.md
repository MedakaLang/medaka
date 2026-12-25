# META
source_lines=1277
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
  bindPats,
  foldExpr,
  freeNames,
  guardBinders,
  isLambda,
  mapChildren,
  nodeCount,
  patBinders,
  rewriteExprScoped,
  rewriteProgram,
  rewriteProgramScoped,
}
import list.{findMap, get, group, indexed, mapWithIndex, sort, zipWith}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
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
-- enclosing scope (`simplifyExpr`), or takes no values.
public export data SimplifyFacts = SimplifyFacts {
  binders : Option BinderTypeTable,
  ctors : ConstructorFacts,
  values : OrdMap Bound,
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
    (settle (fires => rewriteProgramScoped (step facts fires)) maxRounds prog)

-- The facts the rules read about [prog]: its constructors and its top-level
-- values.
export
programFacts : Option BinderTypeTable -> CProgram -> SimplifyFacts
programFacts table prog =
  let ctors = planConstructors prog
  SimplifyFacts table ctors (valueTable ctors prog)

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
    ((ctor, args) => (name, Bound ctor (map (fieldRead False) args)))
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
fieldRead : Bool -> CExpr -> FieldRead
fieldRead _ (a@(CVar _ _)) = ReadAtom a
fieldRead _ (a@(CLit l)) = if sharedLit l then ReadAtom a else ReadNone
fieldRead moved (lam@(CLam _ _)) =
  ReadLam lam (moved || nodeCount lam <= copyBudget)
fieldRead _ _ = ReadNone

-- [x] rewritten by [rewrite] until a round fires no rule, or [rounds] run out.
settle : (Ref Int -> a -> a) -> Int -> a -> a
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
step _ fires scope (CIf cond yes no)
  | (Some taken) <- knownBool scope cond =
    fired fires (if taken then yes else no)
step _ fires _ (e@(CBinPrim op (CLit (LInt a)) (CLit (LInt b)) "Int" _)) =
  optionOr
    e
    (map (answer => fired fires (CLit (LBool answer))) (compareInts op a b))
-- A rule below can leave an application where a head stood.
step _ fires _ (CApp (CApp f inner _) args (CallSite _ tail loc)) =
  fired fires (CApp f (inner ++ args) (CallSite CallDynamic tail loc))
step _ fires _ (e@(CApp (CLam pats body) args _)) =
  optionOr e (map (out => fired fires out) (boundBlock pats args body))
step _ fires _ (CLet False (PVar y _ _) rhs (CDecision (CVar x _) arms tree))
  | x == y && not (armsRead x arms) = fired fires (CDecision rhs arms tree)
step facts fires _ (e@(CLet False (pat@(PVar y _ bid)) rhs body)) =
  match atomFor facts.binders bid rhs
    Some atom =>
      optionOr e (map (out => fired fires out) (substitute y atom body))
    None => match bindingRule facts.ctors y rhs body
      Some (Rebound True body2) => fired fires (CLet False pat rhs body2)
      Some (Rebound False body2) => fired fires body2
      None => e
step _ fires _ (e@(CLet False (PTuple pats) rhs body)) =
  optionOr
    e
    (map
      (stmts => fired fires (CBlock (stmts ++ [CSExpr body])))
      (splitTuple pats rhs body))
step facts fires _ (CBlock stmts) =
  CBlock
    (scrutineeLet
      fires
      (bindStmts facts.ctors fires (stepStmts facts.binders fires stmts)))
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
  out <- fieldsBlock ctor args arm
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
fieldsBlock : String -> List CExpr -> CArm -> Option CExpr
fieldsBlock ctor args (CArm (PCon c _ pats) [] body)
  | c == ctor = boundBlock pats args body
fieldsBlock _ _ _ = None

-- The block that binds each of [pats], a variable or a wildcard, to its
-- argument in order and ends in [body].  `None` when the counts differ or an
-- argument reads the name an earlier pattern binds.
boundBlock : List Pat -> List CExpr -> CExpr -> Option CExpr
boundBlock pats args body =
  if length pats == length args
    && all simpleComponent pats
    && laterFree pats args then
    Some (CBlock (zipWith (CSLet False) pats args ++ [CSExpr body]))
  else
    None

-- ── values read through a binding ─────────────────────────────────────────

-- What a rule at a `let` leaves: whether the `let` stays, and its new
-- continuation.
data Rebound = Rebound { keepsLet : Bool, continuation : CExpr }

-- R6 and R8 at a non-recursive `let` of [x] to [rhs] before [body].  `None`
-- when nothing changes.
bindingRule : ConstructorFacts -> String -> CExpr -> CExpr -> Option Rebound
bindingRule _ x (rhs@(CLam _ _)) body = map (Rebound
  False) (match applyOnce x rhs omEmpty body
  None => placeOnce x rhs body
  applied => applied)
bindingRule ctors x rhs body = do
  (ctor, args) <- knownCtor ctors rhs
  -- Only the reading of a lambda field asks whether the binding is dropped.
  let moved = any isLambda args && isValue ctors rhs && readCount x body == 1
  body2 <- throughBinding x (Bound ctor (map (fieldRead moved) args)) body
  Some (Rebound (not (isValue ctors rhs) || mentions [x] body2) body2)

-- The block rules of `bindingRule`, each `let` before the statements after it.
bindStmts : ConstructorFacts -> Ref Int -> List CStmt -> List CStmt
bindStmts ctors fires stmts = go stmts
  where
    go ((s@(CSLet False (PVar x _ _) rhs)) :: rest@(_ :: _)) =
      match bindingRule ctors x rhs (CBlock rest)
        Some (Rebound True (CBlock rest2)) => fired fires (s :: go rest2)
        Some (Rebound False (CBlock rest2)) => fired fires (go rest2)
        _ => s :: go rest
    go (s :: rest) = s :: go rest
    go [] = []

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
throughBinding : String -> Bound -> CExpr -> Option CExpr
throughBinding x bound body =
  if not (decidesOn x body) || assignsAny (x :: boundNames bound) body then
    None
  else
    rewriteOnce (readThrough x bound) body

-- Whether [e] holds a decision on a variable spelled [x], shadowed or not: the one node
-- `readThrough` rewrites.
decidesOn : String -> CExpr -> Bool
decidesOn x e = foldExpr (acc node => acc || isDecisionOn x node) False e

isDecisionOn : String -> CExpr -> Bool
isDecisionOn x (CDecision (CVar y _) _ _) = x == y
isDecisionOn _ _ = False

-- [body] rewritten by the scoped rule [f], which sets its flag when it fires.
-- `None` when it never did.
rewriteOnce : (Ref Bool -> OrdMap Unit -> CExpr -> CExpr) ->
  CExpr ->
  Option CExpr
rewriteOnce f body =
  let done = Ref False
  let out = rewriteExprScoped (f done) omEmpty body
  if !done then Some out else None

readThrough : String -> Bound -> Ref Bool -> OrdMap Unit -> CExpr -> CExpr
readThrough x bound done scope (e@(CDecision (CVar y _) arms tree))
  | y == x
    && not
      (omHasKey
        x
        scope) = match selectThrough bound (omInsert x () scope) arms tree
    Some out => block done out
    None => e
readThrough _ _ _ _ e = e

-- The names a bound value's fields read.
boundNames : Bound -> List String
boundNames (Bound _ reads) = flatMap readNames reads

readNames : FieldRead -> List String
readNames (ReadAtom a) = atomNames a
readNames (ReadLam lam _) = freeNames [] lam
readNames ReadNone = []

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
    selectThrough bound scope arms tree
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
    out <- selectThrough bound scope arms tree
    i <- selectedLeaf (boundCtor bound) tree
    Some (i, out)
valueArm _ _ _ _ _ = None

boundCtor : Bound -> String
boundCtor (Bound ctor _) = ctor

-- The arm a decision on [bound] selects, as a block that binds each atom field
-- by a `let` and reduces the arm's application of each lambda field.  [outer]
-- holds the names that a binder between the value's binding and the decision
-- gives another meaning; a field reading one of them is captured.
selectThrough : Bound -> OrdMap Unit -> List CArm -> CTree -> Option CExpr
selectThrough (Bound ctor reads) outer arms tree = do
  i <- selectedLeaf ctor tree
  arm <- get i arms
  readArm ctor reads outer arm

readArm : String -> List FieldRead -> OrdMap Unit -> CArm -> Option CExpr
readArm ctor reads outer (CArm (PCon c _ pats) [] body)
  | c == ctor && length pats == length reads && all simpleComponent pats = do
    (lets, body2) <- readFields (bindPats pats outer) pats reads body
    Some (CBlock (lets ++ [CSExpr body2]))
readArm _ _ _ _ = None

-- The `let`s that bind the atom fields in order, and [body] with each lambda
-- field reduced; [inner] adds the arm's own binders to the captured names.
readFields : OrdMap Unit ->
  List Pat ->
  List FieldRead ->
  CExpr ->
  Option (List CStmt, CExpr)
readFields inner pats0 reads0 body = go pats0 reads0
  where
    go (pat :: pats) (read :: reads) = do
      (lets, body2) <- go pats reads
      readField inner pat read lets body2
    go _ _ = Some ([], body)

readField : OrdMap Unit ->
  Pat ->
  FieldRead ->
  List CStmt ->
  CExpr ->
  Option (List CStmt, CExpr)
readField _ PWild _ lets body = Some (lets, body)
readField inner (pat@(PVar _ _ _)) (ReadAtom a) lets body =
  if capturedIn inner a then None else Some (CSLet False pat a :: lets, body)
readField _ (PVar p _ _) _ lets body
  | not (mentions [p] body) = Some (lets, body)
readField inner (PVar p _ _) (ReadLam lam True) lets body =
  map (body2 => (lets, body2)) (applyOnce p lam inner body)
readField _ _ _ _ _ = None

-- [body] with its one read of [x], the head of an application R6 reduces,
-- replaced by that reduction of [lam].  `None` when [x] is read anywhere else or
-- assigned, the body assigns a name [lam] reads, or a binder at the read or a
-- name in [outer] gives such a name another meaning.
applyOnce : String -> CExpr -> OrdMap Unit -> CExpr -> Option CExpr
applyOnce x (lam@(CLam pats lamBody)) outer body =
  let free = freeNames [] lam
  if readCount x body /= 1
    || any (n => omHasKey n outer) free
    || assignsAny free body then
    None
  else
    rewriteOnce (applyAt x pats lamBody free) body
applyOnce _ _ _ _ = None

-- [body] with its one read of [x], outside every lambda and local function,
-- replaced by [lam].  `None` when [x] is read or assigned anywhere else, the
-- body assigns a name [lam] reads, or a binder at the read gives [x] or such a
-- name another meaning.
export
placeOnce : String -> CExpr -> CExpr -> Option CExpr
placeOnce x lam body =
  let free = freeNames [] lam
  if readCount x body /= 1
    || outsideReads x body /= 1
    || assignsAny free body then
    None
  else
    rewriteOnce (placeAt x lam free) body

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
outsideReads : String -> CExpr -> Int
outsideReads _ (CLam _ _) = 0
outsideReads x (CLetGroup _ body) = outsideReads x body
outsideReads x e =
  let n = Ref (if touches [x] e then 1 else 0)
  let _ = mapChildren (countInto n x) e
  !n

countInto : Ref Int -> String -> CExpr -> CExpr
countInto n x child =
  n := !n + outsideReads x child
  child

applyAt : String ->
  List Pat ->
  CExpr ->
  List String ->
  Ref Bool ->
  OrdMap Unit ->
  CExpr ->
  CExpr
applyAt x pats lamBody free done scope (e@(CApp (CVar f _) args _))
  | f == x && not (omHasKey x scope) && not (any (n => omHasKey n scope) free) =
    optionOr e (map (out => block done out) (boundBlock pats args lamBody))
applyAt _ _ _ _ _ _ e = e

-- How many nodes of [e] read or assign [x], shadowed or not.
readCount : String -> CExpr -> Int
readCount x e = foldExpr (n node => if touches [x] node then n + 1 else n) 0 e

-- [e] assigns one of [names] somewhere.
assignsAny : List String -> CExpr -> Bool
assignsAny names e = foldExpr (acc node => acc || assignsIn names node) False e

assignsIn : List String -> CExpr -> Bool
assignsIn names (CBlock stmts) = any (assignsTo names) stmts
assignsIn _ _ = False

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
caseOfCase facts scope arms tree scrut = withinCopyBudget arms (pushedRoot scrut)
  where
    pushedRoot e = if resultForm e then pushed [] e else None
    -- [e] with its results replaced, and the arms they select in result order;
    -- [bound] holds the names bound on the way from the scrutinee to [e].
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
      if captures bound (get i arms) then None else Some (out, [i])
    pushedBlock bound lead result = do
      (result2, picked) <- pushed (bound ++ flatMap leadBinders lead) result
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

-- The names an inner arm binds for the body it runs: its pattern's and its
-- guards'.  An or-pattern candidate runs the body of the arm it shares, under
-- its own guards, so every arm's names are counted for every body.
armBinders : CArm -> List String
armBinders (CArm pat guards _) = patBinders pat ++ flatMap guardBinders guards
armBinders (CArmAlt pat guards _) =
  patBinders pat ++ flatMap guardBinders guards

-- The selected arm's body reads a name bound on the way to its new place.
captures : List String -> Option CArm -> Bool
captures bound (Some (CArm _ _ body)) = mentions bound body
captures _ _ = True

-- The pushed expression, when each arm that two or more results select is
-- small enough to copy: its extra copies together have at most `copyBudget`
-- nodes.  Only one copy runs, so a copy duplicates code, not work (GHC's
-- dupable alternatives).
withinCopyBudget : List CArm -> Option (CExpr, List Int) -> Option CExpr
withinCopyBudget arms (Some (out, picked))
  | all (copiesFit arms) (group (sort picked)) = Some out
withinCopyBudget _ _ = None

-- The arm selected once per entry of [same] fits its copies in `copyBudget`.
copiesFit : List CArm -> List Int -> Bool
copiesFit _ [_] = True
copiesFit arms (i :: rest) = match get i arms
  Some (CArm _ _ body) => length rest * nodeCount body <= copyBudget
  _ => False
copiesFit _ [] = True

-- R10 over a block: its last two statements, a `let` of a variable and a decision
-- on that variable whose arms do not read it, become the decision on the `let`'s
-- right-hand side.  Nothing runs between the two, so the value is computed at
-- the same point, once.
scrutineeLet : Ref Int -> List CStmt -> List CStmt
scrutineeLet fires stmts = match reverseL stmts
  (CSExpr (CDecision (CVar x _) arms tree)) :: (CSLet False (PVar y _ _) rhs) :: revLead =>
    if x == y && not (armsRead x arms) then
      fired fires (reverseL (CSExpr (CDecision rhs arms tree) :: revLead))
    else
      stmts
  _ => stmts

-- Some arm of a decision reads [x], in its pattern, a guard or its body.
armsRead : String -> List CArm -> Bool
armsRead x arms = mentions [x] (CDecision (CLit LUnit) arms (CTLeaf 0))

-- The comparison operators `CBinPrim` carries (`llvm_emit.intPred`).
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
stepStmts : Option BinderTypeTable -> Ref Int -> List CStmt -> List CStmt
stepStmts table fires stmts = attempt []
  where
    attempt kept =
      let walk = runPass table kept stmts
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
}

newPass : Unit -> Pass
newPass _ =
  Pass
    (Ref omEmpty)
    (Ref omEmpty)
    (Ref omEmpty)
    (Ref 0)
    (Ref 0)
    (Ref 0)
    (Ref None)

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
runPass : Option BinderTypeTable -> List Int -> List CStmt -> Walk
runPass table kept stmts =
  let ps = newPass ()
  let out = passStmts table kept ps stmts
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
  match splitCheck pats rhs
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
        if mentions leadNames (CBlock rest2) then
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
  else match rewriteExprScoped (applyRead ps) omEmpty (CBlock stmts)
    CBlock out => out
    _ => stmts

applyStmt : Pass -> CStmt -> CStmt
applyStmt ps s = match applyStmts ps [s]
  s2 :: _ => s2
  [] => s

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
substitute : String -> CExpr -> CExpr -> Option CExpr
substitute y atom body =
  if not (mentions (y :: atomNames atom) body) then
    Some body
  else
    let blocked = Ref False
    let out = rewriteExprScoped (replaceRead y atom blocked) omEmpty body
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

assignsTo : List String -> CStmt -> Bool
assignsTo names (CSAssign x _) = elem x names
assignsTo _ _ = False

-- ── tuple split ────────────────────────────────────────────────────────────

-- The statements that bind a tuple pattern's variables one at a time, for
-- `let [pats] = [rhs]` before [continuation].  [rhs] is a tuple, or a block that
-- ends in one; the block's leading statements run first and the components are
-- bound in order, a wildcard component still evaluated.  `None` when a pattern is
-- not a variable or a wildcard, the arity differs, a component reads an earlier
-- component's name (the `let`s would capture it), or [continuation] reads a name
-- a leading statement binds (it would now see it).
splitTuple : List Pat -> CExpr -> CExpr -> Option (List CStmt)
splitTuple pats rhs continuation = do
  (stmts, leadNames) <- splitCheck pats rhs
  if mentions leadNames continuation then None else Some stmts

-- The split statements and the names its leading statements bind, when the shape
-- allows a split at all.
splitCheck : List Pat -> CExpr -> Option (List CStmt, List String)
splitCheck pats rhs = do
  (lead, parts) <- tupleParts rhs
  if length parts == length pats
    && all simpleComponent pats
    && laterFree pats parts then
    Some (lead ++ zipWith (CSLet False) pats parts, flatMap leadBinders lead)
  else
    None

tupleParts : CExpr -> Option (List CStmt, List CExpr)
tupleParts (CTuple parts) = Some ([], parts)
tupleParts (CBlock stmts) = match reverseL stmts
  (CSExpr (CTuple parts)) :: revLead => Some (reverseL revLead, parts)
  _ => None
tupleParts _ = None

export
simpleComponent : Pat -> Bool
simpleComponent (PVar _ _ _) = True
simpleComponent PWild = True
simpleComponent _ = False

-- No component reads the name an earlier component binds.
laterFree : List Pat -> List CExpr -> Bool
laterFree ((PVar x _ _) :: pats) (_ :: parts) =
  not (any (mentions [x]) parts) && laterFree pats parts
laterFree (_ :: pats) (_ :: parts) = laterFree pats parts
laterFree _ _ = True

leadBinders : CStmt -> List String
leadBinders (CSLet _ pat _) = patBinders pat
leadBinders _ = []

-- [e] reads or assigns one of [names] anywhere, shadowed or not.  A method or
-- constrained-function occurrence reads its name from the scope.
mentions : List String -> CExpr -> Bool
mentions names e = foldExpr (acc n => acc || touches names n) False e

touches : List String -> CExpr -> Bool
touches names (CVar x _) = elem x names
touches names (CMethod x _) = elem x names
touches names (CDict x _) = elem x names
touches names (CBlock stmts) = any (assignsTo names) stmts
touches _ _ = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" false) (mem "Lit" true) (mem "Pat" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CallMode" true) (mem "CallSite" true) (mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CHead" true) (mem "CProgram" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "entryMethod" false) (mem "entryParts" false) (mem "litRuntimeType" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "guardBinders" false) (mem "isLambda" false) (mem "mapChildren" false) (mem "nodeCount" false) (mem "patBinders" false) (mem "rewriteExprScoped" false) (mem "rewriteProgram" false) (mem "rewriteProgramScoped" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "get" false) (mem "group" false) (mem "indexed" false) (mem "mapWithIndex" false) (mem "sort" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "binderRowIn" false))))
(DTypeSig false "maxRounds" (TyCon "Int"))
(DFunDef false "maxRounds" () (ELit (LInt 4)))
(DTypeSig false "copyBudget" (TyCon "Int"))
(DFunDef false "copyBudget" () (ELit (LInt 48)))
(DData Public "SimplifyFacts" () ((variant "SimplifyFacts" (ConNamed (field "binders" (TyApp (TyCon "Option") (TyCon "BinderTypeTable"))) (field "ctors" (TyCon "ConstructorFacts")) (field "values" (TyApp (TyCon "OrdMap") (TyCon "Bound")))))) ())
(DData Private "Bound" () ((variant "Bound" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "FieldRead"))))) ())
(DData Private "FieldRead" () ((variant "ReadAtom" (ConPos (TyCon "CExpr"))) (variant "ReadLam" (ConPos (TyCon "CExpr") (TyCon "Bool"))) (variant "ReadNone" (ConPos))) ())
(DTypeSig true "simplifyProgram" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "simplifyProgram" ((PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "programFacts") (EVar "table")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "rewriteProgram") (EApp (EVar "sameScrutinee") (EFieldAccess (EVar "facts") "ctors"))) (EApp (EApp (EApp (EVar "settle") (ELam ((PVar "fires")) (EApp (EVar "rewriteProgramScoped") (EApp (EApp (EVar "step") (EVar "facts")) (EVar "fires"))))) (EVar "maxRounds")) (EVar "prog"))))))
(DTypeSig true "programFacts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "SimplifyFacts"))))
(DFunDef false "programFacts" ((PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "ctors") (EApp (EVar "planConstructors") (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "SimplifyFacts") (EVar "table")) (EVar "ctors")) (EApp (EApp (EVar "valueTable") (EVar "ctors")) (EVar "prog"))))))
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
(DFunDef false "valueRow" ((PVar "ctors") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild)) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "ctor") (PVar "args"))) (ETuple (EVar "name") (EApp (EApp (EVar "Bound") (EVar "ctor")) (EApp (EApp (EVar "map") (EApp (EVar "fieldRead") (EVar "False"))) (EVar "args")))))) (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EApp (EVar "unStatic") (EVar "body")))))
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
(DTypeSig false "fieldRead" (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "FieldRead"))))
(DFunDef false "fieldRead" (PWild (PAs "a" (PCon "CVar" PWild PWild))) (EApp (EVar "ReadAtom") (EVar "a")))
(DFunDef false "fieldRead" (PWild (PAs "a" (PCon "CLit" (PVar "l")))) (EIf (EApp (EVar "sharedLit") (EVar "l")) (EApp (EVar "ReadAtom") (EVar "a")) (EVar "ReadNone")))
(DFunDef false "fieldRead" ((PVar "moved") (PAs "lam" (PCon "CLam" PWild PWild))) (EApp (EApp (EVar "ReadLam") (EVar "lam")) (EBinOp "||" (EVar "moved") (EBinOp "<=" (EApp (EVar "nodeCount") (EVar "lam")) (EVar "copyBudget")))))
(DFunDef false "fieldRead" (PWild PWild) (EVar "ReadNone"))
(DTypeSig false "settle" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "settle" ((PVar "rewrite") (PVar "rounds") (PVar "x")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EVar "x") (EBlock (DoLet false false (PVar "fires") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "out") (EApp (EApp (EVar "rewrite") (EVar "fires")) (EVar "x"))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "fires")) (ELit (LInt 0))) (EVar "out") (EApp (EApp (EApp (EVar "settle") (EVar "rewrite")) (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "out")))))))
(DTypeSig false "fired" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "fired" ((PVar "fires") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))
(DTypeSig false "step" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "step" (PWild (PVar "fires") (PVar "scope") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EMatch (EApp (EApp (EVar "knownBool") (EVar "scope")) (EVar "cond")) (arm (PCon "Some" (PVar "taken")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EIf (EVar "taken") (EVar "yes") (EVar "no")))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PAs "e" (PCon "CBinPrim" (PVar "op") (PCon "CLit" (PCon "LInt" (PVar "a"))) (PCon "CLit" (PCon "LInt" (PVar "b"))) (PLit (LString "Int")) PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "answer")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "answer")))))) (EApp (EApp (EApp (EVar "compareInts") (EVar "op")) (EVar "a")) (EVar "b")))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PCon "CApp" (PCon "CApp" (PVar "f") (PVar "inner") PWild) (PVar "args") (PCon "CallSite" PWild (PVar "tail") (PVar "loc")))) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EBinOp "++" (EVar "inner") (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "tail")) (EVar "loc")))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PAs "e" (PCon "CApp" (PCon "CLam" (PVar "pats") (PVar "body")) (PVar "args") PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EVar "boundBlock") (EVar "pats")) (EVar "args")) (EVar "body")))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "y") PWild PWild) (PVar "rhs") (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "armsRead") (EVar "x")) (EVar "arms")))) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EVar "CDecision") (EVar "rhs")) (EVar "arms")) (EVar "tree"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PAs "e" (PCon "CLet" (PCon "False") (PAs "pat" (PCon "PVar" (PVar "y") PWild (PVar "bid"))) (PVar "rhs") (PVar "body")))) (EMatch (EApp (EApp (EApp (EVar "atomFor") (EFieldAccess (EVar "facts") "binders")) (EVar "bid")) (EVar "rhs")) (arm (PCon "Some" (PVar "atom")) () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EVar "substitute") (EVar "y")) (EVar "atom")) (EVar "body"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "bindingRule") (EFieldAccess (EVar "facts") "ctors")) (EVar "y")) (EVar "rhs")) (EVar "body")) (arm (PCon "Some" (PCon "Rebound" (PCon "True") (PVar "body2"))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EVar "rhs")) (EVar "body2")))) (arm (PCon "Some" (PCon "Rebound" (PCon "False") (PVar "body2"))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "body2"))) (arm (PCon "None") () (EVar "e"))))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PAs "e" (PCon "CLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "stmts")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CBlock") (EBinOp "++" (EVar "stmts") (EListLit (EApp (EVar "CSExpr") (EVar "body")))))))) (EApp (EApp (EApp (EVar "splitTuple") (EVar "pats")) (EVar "rhs")) (EVar "body")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "scrutineeLet") (EVar "fires")) (EApp (EApp (EApp (EVar "bindStmts") (EFieldAccess (EVar "facts") "ctors")) (EVar "fires")) (EApp (EApp (EApp (EVar "stepStmts") (EFieldAccess (EVar "facts") "binders")) (EVar "fires")) (EVar "stmts"))))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PVar "scope") (PAs "e" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EMatch (EApp (EApp (EApp (EApp (EVar "knownDecision") (EVar "facts")) (EVar "scrut")) (EVar "arms")) (EVar "tree")) (arm (PCon "Some" (PVar "known")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "known"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "caseOfCase") (EVar "facts")) (EVar "scope")) (EVar "arms")) (EVar "tree")) (EVar "scrut")) (arm (PCon "Some" (PVar "out")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out"))) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EApp (EApp (EVar "topLevelDecision") (EVar "facts")) (EVar "scope")) (EVar "scrut")) (EVar "arms")) (EVar "tree")))))))))
(DFunDef false "step" (PWild PWild PWild (PVar "e")) (EVar "e"))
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
(DFunDef false "knownArm" ((PVar "facts") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "knownCtor") (EFieldAccess (EVar "facts") "ctors")) (EVar "scrut"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ctor") (PVar "args")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (ELam ((PVar "arm")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fieldsBlock") (EVar "ctor")) (EVar "args")) (EVar "arm"))) (ELam ((PVar "out")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "out"))))))))))))))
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
(DTypeSig false "fieldsBlock" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "fieldsBlock" ((PVar "ctor") (PVar "args") (PCon "CArm" (PCon "PCon" (PVar "c") PWild (PVar "pats")) (PList) (PVar "body"))) (EIf (EBinOp "==" (EVar "c") (EVar "ctor")) (EApp (EApp (EApp (EVar "boundBlock") (EVar "pats")) (EVar "args")) (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "fieldsBlock" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "boundBlock" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "boundBlock" ((PVar "pats") (PVar "args") (PVar "body")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "pats")) (EApp (EVar "length") (EVar "args"))) (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "args"))) (EApp (EVar "Some") (EApp (EVar "CBlock") (EBinOp "++" (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "args")) (EListLit (EApp (EVar "CSExpr") (EVar "body")))))) (EVar "None")))
(DData Private "Rebound" () ((variant "Rebound" (ConNamed (field "keepsLet" (TyCon "Bool")) (field "continuation" (TyCon "CExpr"))))) ())
(DTypeSig false "bindingRule" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Rebound")))))))
(DFunDef false "bindingRule" (PWild (PVar "x") (PAs "rhs" (PCon "CLam" PWild PWild)) (PVar "body")) (EApp (EApp (EVar "map") (EApp (EVar "Rebound") (EVar "False"))) (EMatch (EApp (EApp (EApp (EApp (EVar "applyOnce") (EVar "x")) (EVar "rhs")) (EVar "omEmpty")) (EVar "body")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "placeOnce") (EVar "x")) (EVar "rhs")) (EVar "body"))) (arm (PVar "applied") () (EVar "applied")))))
(DFunDef false "bindingRule" ((PVar "ctors") (PVar "x") (PVar "rhs") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ctor") (PVar "args")) () (ELet false (PVar "moved") (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "any") (EVar "isLambda")) (EVar "args")) (EApp (EApp (EVar "isValue") (EVar "ctors")) (EVar "rhs"))) (EBinOp "==" (EApp (EApp (EVar "readCount") (EVar "x")) (EVar "body")) (ELit (LInt 1)))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "throughBinding") (EVar "x")) (EApp (EApp (EVar "Bound") (EVar "ctor")) (EApp (EApp (EVar "map") (EApp (EVar "fieldRead") (EVar "moved"))) (EVar "args")))) (EVar "body"))) (ELam ((PVar "body2")) (EApp (EVar "Some") (EApp (EApp (EVar "Rebound") (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "isValue") (EVar "ctors")) (EVar "rhs"))) (EApp (EApp (EVar "mentions") (EListLit (EVar "x"))) (EVar "body2")))) (EVar "body2")))))))))))
(DTypeSig false "bindStmts" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "bindStmts" ((PVar "ctors") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "go" (clause ((PCons (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "x") PWild PWild) (PVar "rhs"))) (PAs "rest" (PCons PWild PWild)))) (EMatch (EApp (EApp (EApp (EApp (EVar "bindingRule") (EVar "ctors")) (EVar "x")) (EVar "rhs")) (EApp (EVar "CBlock") (EVar "rest"))) (arm (PCon "Some" (PCon "Rebound" (PCon "True") (PCon "CBlock" (PVar "rest2")))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "rest2"))))) (arm (PCon "Some" (PCon "Rebound" (PCon "False") (PCon "CBlock" (PVar "rest2")))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "go") (EVar "rest2")))) (arm PWild () (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "rest")))) (clause ((PList)) (EListLit)))) (EApp (EVar "go") (EVar "stmts"))))
(DTypeSig false "isValue" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isValue" (PWild (PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "isValue" (PWild (PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isValue" (PWild (PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isValue" ((PVar "ctors") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "isValue") (EVar "ctors")) (EVar "e")))
(DFunDef false "isValue" ((PVar "ctors") (PVar "e")) (EMatch (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EVar "e")) (arm (PCon "Some" (PTuple PWild (PVar "args"))) () (EApp (EApp (EVar "all") (EApp (EVar "isValue") (EVar "ctors"))) (EVar "args"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "throughBinding" (TyFun (TyCon "String") (TyFun (TyCon "Bound") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "throughBinding" ((PVar "x") (PVar "bound") (PVar "body")) (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "decidesOn") (EVar "x")) (EVar "body"))) (EApp (EApp (EVar "assignsAny") (EBinOp "::" (EVar "x") (EApp (EVar "boundNames") (EVar "bound")))) (EVar "body"))) (EVar "None") (EApp (EApp (EVar "rewriteOnce") (EApp (EApp (EVar "readThrough") (EVar "x")) (EVar "bound"))) (EVar "body"))))
(DTypeSig false "decidesOn" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "decidesOn" ((PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "isDecisionOn") (EVar "x")) (EVar "node"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isDecisionOn" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isDecisionOn" ((PVar "x") (PCon "CDecision" (PCon "CVar" (PVar "y") PWild) PWild PWild)) (EBinOp "==" (EVar "x") (EVar "y")))
(DFunDef false "isDecisionOn" (PWild PWild) (EVar "False"))
(DTypeSig false "rewriteOnce" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))
(DFunDef false "rewriteOnce" ((PVar "f") (PVar "body")) (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EVar "f") (EVar "done"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "done")) (EApp (EVar "Some") (EVar "out")) (EVar "None")))))
(DTypeSig false "readThrough" (TyFun (TyCon "String") (TyFun (TyCon "Bound") (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "readThrough" ((PVar "x") (PVar "bound") (PVar "done") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CVar" (PVar "y") PWild) (PVar "arms") (PVar "tree")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "y") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EMatch (EApp (EApp (EApp (EApp (EVar "selectThrough") (EVar "bound")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "scope"))) (EVar "arms")) (EVar "tree")) (arm (PCon "Some" (PVar "out")) () (EApp (EApp (EVar "block") (EVar "done")) (EVar "out"))) (arm (PCon "None") () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readThrough" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "boundNames" (TyFun (TyCon "Bound") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "boundNames" ((PCon "Bound" PWild (PVar "reads"))) (EApp (EApp (EVar "flatMap") (EVar "readNames")) (EVar "reads")))
(DTypeSig false "readNames" (TyFun (TyCon "FieldRead") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "readNames" ((PCon "ReadAtom" (PVar "a"))) (EApp (EVar "atomNames") (EVar "a")))
(DFunDef false "readNames" ((PCon "ReadLam" (PVar "lam") PWild)) (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "lam")))
(DFunDef false "readNames" ((PCon "ReadNone")) (EListLit))
(DTypeSig false "topLevelDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "topLevelDecision" ((PVar "facts") (PVar "scope") (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "facts") "values"))) (ELam ((PVar "bound")) (EApp (EApp (EApp (EApp (EVar "selectThrough") (EVar "bound")) (EVar "scope")) (EVar "arms")) (EVar "tree")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "topLevelDecision" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "valueArm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "CExpr")))))))))
(DFunDef false "valueArm" ((PVar "facts") (PVar "scope") (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "facts") "values"))) (ELam ((PVar "bound")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "selectThrough") (EVar "bound")) (EVar "scope")) (EVar "arms")) (EVar "tree"))) (ELam ((PVar "out")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EApp (EVar "boundCtor") (EVar "bound"))) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "out"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "valueArm" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "boundCtor" (TyFun (TyCon "Bound") (TyCon "String")))
(DFunDef false "boundCtor" ((PCon "Bound" (PVar "ctor") PWild)) (EVar "ctor"))
(DTypeSig false "selectThrough" (TyFun (TyCon "Bound") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "selectThrough" ((PCon "Bound" (PVar "ctor") (PVar "reads")) (PVar "outer") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (ELam ((PVar "arm")) (EApp (EApp (EApp (EApp (EVar "readArm") (EVar "ctor")) (EVar "reads")) (EVar "outer")) (EVar "arm")))))))
(DTypeSig false "readArm" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldRead")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "readArm" ((PVar "ctor") (PVar "reads") (PVar "outer") (PCon "CArm" (PCon "PCon" (PVar "c") PWild (PVar "pats")) (PList) (PVar "body"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "ctor")) (EBinOp "==" (EApp (EVar "length") (EVar "pats")) (EApp (EVar "length") (EVar "reads")))) (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "readFields") (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "outer"))) (EVar "pats")) (EVar "reads")) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lets") (PVar "body2")) () (EApp (EVar "Some") (EApp (EVar "CBlock") (EBinOp "++" (EVar "lets") (EListLit (EApp (EVar "CSExpr") (EVar "body2")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readArm" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "readFields" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "FieldRead")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr"))))))))
(DFunDef false "readFields" ((PVar "inner") (PVar "pats0") (PVar "reads0") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "pat") (PVar "pats")) (PCons (PVar "read") (PVar "reads"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "pats")) (EVar "reads"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lets") (PVar "body2")) () (EApp (EApp (EApp (EApp (EApp (EVar "readField") (EVar "inner")) (EVar "pat")) (EVar "read")) (EVar "lets")) (EVar "body2"))))))) (clause (PWild PWild) (EApp (EVar "Some") (ETuple (EListLit) (EVar "body")))))) (EApp (EApp (EVar "go") (EVar "pats0")) (EVar "reads0"))))
(DTypeSig false "readField" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyFun (TyCon "FieldRead") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr")))))))))
(DFunDef false "readField" (PWild (PCon "PWild") PWild (PVar "lets") (PVar "body")) (EApp (EVar "Some") (ETuple (EVar "lets") (EVar "body"))))
(DFunDef false "readField" ((PVar "inner") (PAs "pat" (PCon "PVar" PWild PWild PWild)) (PCon "ReadAtom" (PVar "a")) (PVar "lets") (PVar "body")) (EIf (EApp (EApp (EVar "capturedIn") (EVar "inner")) (EVar "a")) (EVar "None") (EApp (EVar "Some") (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "a")) (EVar "lets")) (EVar "body")))))
(DFunDef false "readField" (PWild (PCon "PVar" (PVar "p") PWild PWild) PWild (PVar "lets") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "mentions") (EListLit (EVar "p"))) (EVar "body"))) (EApp (EVar "Some") (ETuple (EVar "lets") (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readField" ((PVar "inner") (PCon "PVar" (PVar "p") PWild PWild) (PCon "ReadLam" (PVar "lam") (PCon "True")) (PVar "lets") (PVar "body")) (EApp (EApp (EVar "map") (ELam ((PVar "body2")) (ETuple (EVar "lets") (EVar "body2")))) (EApp (EApp (EApp (EApp (EVar "applyOnce") (EVar "p")) (EVar "lam")) (EVar "inner")) (EVar "body"))))
(DFunDef false "readField" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "applyOnce" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "applyOnce" ((PVar "x") (PAs "lam" (PCon "CLam" (PVar "pats") (PVar "lamBody"))) (PVar "outer") (PVar "body")) (EBlock (DoLet false false (PVar "free") (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "lam"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "readCount") (EVar "x")) (EVar "body")) (ELit (LInt 1))) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "outer")))) (EVar "free"))) (EApp (EApp (EVar "assignsAny") (EVar "free")) (EVar "body"))) (EVar "None") (EApp (EApp (EVar "rewriteOnce") (EApp (EApp (EApp (EApp (EVar "applyAt") (EVar "x")) (EVar "pats")) (EVar "lamBody")) (EVar "free"))) (EVar "body"))))))
(DFunDef false "applyOnce" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig true "placeOnce" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "placeOnce" ((PVar "x") (PVar "lam") (PVar "body")) (EBlock (DoLet false false (PVar "free") (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "lam"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "readCount") (EVar "x")) (EVar "body")) (ELit (LInt 1))) (EBinOp "/=" (EApp (EApp (EVar "outsideReads") (EVar "x")) (EVar "body")) (ELit (LInt 1)))) (EApp (EApp (EVar "assignsAny") (EVar "free")) (EVar "body"))) (EVar "None") (EApp (EApp (EVar "rewriteOnce") (EApp (EApp (EApp (EVar "placeAt") (EVar "x")) (EVar "lam")) (EVar "free"))) (EVar "body"))))))
(DTypeSig false "placeAt" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "placeAt" ((PVar "x") (PVar "lam") (PVar "free") (PVar "done") (PVar "scope") (PCon "CVar" (PVar "y") PWild)) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "y") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")))) (EVar "free")))) (EApp (EApp (EVar "block") (EVar "done")) (EVar "lam")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "placeAt" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "outsideReads" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "outsideReads" (PWild (PCon "CLam" PWild PWild)) (ELit (LInt 0)))
(DFunDef false "outsideReads" ((PVar "x") (PCon "CLetGroup" PWild (PVar "body"))) (EApp (EApp (EVar "outsideReads") (EVar "x")) (EVar "body")))
(DFunDef false "outsideReads" ((PVar "x") (PVar "e")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "Ref") (EIf (EApp (EApp (EVar "touches") (EListLit (EVar "x"))) (EVar "e")) (ELit (LInt 1)) (ELit (LInt 0))))) (DoLet false false PWild (EApp (EApp (EVar "mapChildren") (EApp (EApp (EVar "countInto") (EVar "n")) (EVar "x"))) (EVar "e"))) (DoExpr (EUnOp "!" (EVar "n")))))
(DTypeSig false "countInto" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "countInto" ((PVar "n") (PVar "x") (PVar "child")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "n")) (EBinOp "+" (EUnOp "!" (EVar "n")) (EApp (EApp (EVar "outsideReads") (EVar "x")) (EVar "child"))))) (DoExpr (EVar "child"))))
(DTypeSig false "applyAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))))
(DFunDef false "applyAt" ((PVar "x") (PVar "pats") (PVar "lamBody") (PVar "free") (PVar "done") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "f") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")))) (EVar "free")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EApp (EApp (EVar "block") (EVar "done")) (EVar "out")))) (EApp (EApp (EApp (EVar "boundBlock") (EVar "pats")) (EVar "args")) (EVar "lamBody")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "applyAt" (PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "readCount" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "readCount" ((PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EIf (EApp (EApp (EVar "touches") (EListLit (EVar "x"))) (EVar "node")) (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n")))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "assignsAny" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "assignsAny" ((PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "assignsIn") (EVar "names")) (EVar "node"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "assignsIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "assignsIn" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "assignsIn" (PWild PWild) (EVar "False"))
(DTypeSig false "caseOfCase" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "caseOfCase" ((PVar "facts") (PVar "scope") (PVar "arms") (PVar "tree") (PVar "scrut")) (ELetGroup ((lgb "pushedRoot" (clause ((PVar "e")) (EIf (EApp (EVar "resultForm") (EVar "e")) (EApp (EApp (EVar "pushed") (EListLit)) (EVar "e")) (EVar "None")))) (lgb "pushed" (clause ((PVar "bound") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "yes"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "yes2") (PVar "picksYes")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "no"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "no2") (PVar "picksNo")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EVar "yes2")) (EVar "no2")) (EBinOp "++" (EVar "picksYes") (EVar "picksNo"))))))))))))) (clause ((PVar "bound") (PCon "CDecision" (PVar "s") (PVar "inner") (PVar "t"))) (ELet false (PVar "armBound") (EBinOp "++" (EVar "bound") (EApp (EApp (EVar "flatMap") (EVar "armBinders")) (EVar "inner"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EApp (EApp (EVar "map") (EApp (EVar "pushedArm") (EVar "armBound"))) (EVar "inner")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "inner2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CDecision") (EVar "s")) (EVar "inner2")) (EVar "t")) (EVar "picked"))))))))) (clause ((PVar "bound") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "result")) (PVar "revLead")) () (EApp (EApp (EApp (EVar "pushedBlock") (EVar "bound")) (EApp (EVar "reverseL") (EVar "revLead"))) (EVar "result"))) (arm PWild () (EVar "None")))) (clause ((PVar "bound") (PVar "leaf")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "orElse") (EApp (EApp (EApp (EApp (EVar "knownArm") (EVar "facts")) (EVar "leaf")) (EVar "arms")) (EVar "tree"))) (EApp (EApp (EApp (EApp (EApp (EVar "valueArm") (EVar "facts")) (EApp (EApp (EVar "omFromNames") (EVar "bound")) (EVar "scope"))) (EVar "leaf")) (EVar "arms")) (EVar "tree")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "i") (PVar "out")) () (EIf (EApp (EApp (EVar "captures") (EVar "bound")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "out") (EListLit (EVar "i"))))))))))) (lgb "pushedBlock" (clause ((PVar "bound") (PVar "lead") (PVar "result")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EBinOp "++" (EVar "bound") (EApp (EApp (EVar "flatMap") (EVar "leadBinders")) (EVar "lead")))) (EVar "result"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "result2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EVar "CBlock") (EBinOp "++" (EVar "lead") (EListLit (EApp (EVar "CSExpr") (EVar "result2"))))) (EVar "picked"))))))))) (lgb "pushedArm" (clause ((PVar "bound") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "body2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EVar "body2")) (EVar "picked")))))))) (clause (PWild (PVar "alt")) (EApp (EVar "Some") (ETuple (EVar "alt") (EListLit)))))) (EApp (EApp (EVar "withinCopyBudget") (EVar "arms")) (EApp (EVar "pushedRoot") (EVar "scrut")))))
(DTypeSig false "resultForm" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "resultForm" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CBlock" PWild)) (EVar "True"))
(DFunDef false "resultForm" (PWild) (EVar "False"))
(DTypeSig false "collect" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Int"))))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "collect" ((PList)) (EApp (EVar "Some") (ETuple (EListLit) (EListLit))))
(DFunDef false "collect" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EVar "x")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "a") (PVar "picksHere")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EVar "xs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "rest") (PVar "picksRest")) () (EApp (EVar "Some") (ETuple (EBinOp "::" (EVar "a") (EVar "rest")) (EBinOp "++" (EVar "picksHere") (EVar "picksRest")))))))))))))
(DTypeSig false "armBinders" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armBinders" ((PCon "CArm" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EVar "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DFunDef false "armBinders" ((PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EVar "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DTypeSig false "captures" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "captures" ((PVar "bound") (PCon "Some" (PCon "CArm" PWild PWild (PVar "body")))) (EApp (EApp (EVar "mentions") (EVar "bound")) (EVar "body")))
(DFunDef false "captures" (PWild PWild) (EVar "True"))
(DTypeSig false "withinCopyBudget" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "CExpr")))))
(DFunDef false "withinCopyBudget" ((PVar "arms") (PCon "Some" (PTuple (PVar "out") (PVar "picked")))) (EIf (EApp (EApp (EVar "all") (EApp (EVar "copiesFit") (EVar "arms"))) (EApp (EVar "group") (EApp (EVar "sort") (EVar "picked")))) (EApp (EVar "Some") (EVar "out")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "withinCopyBudget" (PWild PWild) (EVar "None"))
(DTypeSig false "copiesFit" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "copiesFit" (PWild (PList PWild)) (EVar "True"))
(DFunDef false "copiesFit" ((PVar "arms") (PCons (PVar "i") (PVar "rest"))) (EMatch (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms")) (arm (PCon "Some" (PCon "CArm" PWild PWild (PVar "body"))) () (EBinOp "<=" (EBinOp "*" (EApp (EVar "length") (EVar "rest")) (EApp (EVar "nodeCount") (EVar "body"))) (EVar "copyBudget"))) (arm PWild () (EVar "False"))))
(DFunDef false "copiesFit" (PWild (PList)) (EVar "True"))
(DTypeSig false "scrutineeLet" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "scrutineeLet" ((PVar "fires") (PVar "stmts")) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree"))) (PCons (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild PWild) (PVar "rhs")) (PVar "revLead"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "armsRead") (EVar "x")) (EVar "arms")))) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "CDecision") (EVar "rhs")) (EVar "arms")) (EVar "tree"))) (EVar "revLead")))) (EVar "stmts"))) (arm PWild () (EVar "stmts"))))
(DTypeSig false "armsRead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "armsRead" ((PVar "x") (PVar "arms")) (EApp (EApp (EVar "mentions") (EListLit (EVar "x"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EVar "CLit") (EVar "LUnit"))) (EVar "arms")) (EApp (EVar "CTLeaf") (ELit (LInt 0))))))
(DTypeSig false "compareInts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "compareInts" ((PLit (LString "==")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "/=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "/=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "stepStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "stepStmts" ((PVar "table") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "attempt" (clause ((PVar "kept")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "runPass") (EVar "table")) (EVar "kept")) (EVar "stmts"))) (DoExpr (EMatch (EFieldAccess (EVar "walk") "walkRefused") (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (EFieldAccess (EVar "walk") "walkFired")))) (DoExpr (EFieldAccess (EVar "walk") "walkOut")))) (arm (PCon "Some" (PVar "ord")) () (EApp (EVar "attempt") (EBinOp "::" (EVar "ord") (EVar "kept")))))))))) (EApp (EVar "attempt") (EListLit))))
(DData Private "Pending" () ((variant "Pending" (ConNamed (field "atOrd" (TyCon "Int")) (field "atTick" (TyCon "Int")) (field "atAtom" (TyCon "CExpr"))))) ())
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "psEnv" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Pending")))) (field "psBound" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "psWatch" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "psTick" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psOrd" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psFired" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psRefused" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))))))) ())
(DTypeSig false "newPass" (TyFun (TyCon "Unit") (TyCon "Pass")))
(DFunDef false "newPass" (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Pass") (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EVar "None"))))
(DData Private "Walk" () ((variant "Walk" (ConNamed (field "walkOut" (TyApp (TyCon "List") (TyCon "CStmt"))) (field "walkFired" (TyCon "Int")) (field "walkRefused" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig false "runPass" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Walk")))))
(DFunDef false "runPass" ((PVar "table") (PVar "kept") (PVar "stmts")) (EBlock (DoLet false false (PVar "ps") (EApp (EVar "newPass") (ELit LUnit))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "stmts"))) (DoExpr (EApp (EApp (EApp (EVar "Walk") (EVar "out")) (EUnOp "!" (EFieldAccess (EVar "ps") "psFired"))) (EUnOp "!" (EFieldAccess (EVar "ps") "psRefused"))))))
(DTypeSig false "passStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "passStmts" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "passStmts" ((PVar "table") (PVar "kept") (PVar "ps") (PCons (PVar "s0") (PVar "rest"))) (EBlock (DoLet false false (PVar "tick") (EApp (EVar "nextTick") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "passStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EApp (EApp (EVar "applyStmt") (EVar "ps")) (EVar "s0"))) (EVar "rest")))))
(DTypeSig false "passStmt" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs"))) (PAs "rest" (PCons PWild PWild))) (EMatch (EApp (EApp (EApp (EVar "atomFor") (EVar "table")) (EVar "bid")) (EVar "rhs")) (arm (PCon "Some" (PVar "atom")) () (EBlock (DoLet false false (PVar "ord") (EApp (EVar "nextOrdinal") (EVar "ps"))) (DoExpr (EIf (EApp (EApp (EVar "elem") (EVar "ord")) (EVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "adopt") (EVar "ps")) (EVar "tick")) (EVar "ord")) (EVar "y")) (EVar "atom"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "rest")))))))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs"))) (PVar "rest")) (EMatch (EApp (EApp (EVar "splitCheck") (EVar "pats")) (EVar "rhs")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "stmts") (PVar "leadNames"))) () (EIf (EApp (EVar "isEmpty") (EVar "leadNames")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindStmt") (EVar "ps")) (EVar "tick")) (EVar "s"))) (DoLet false false (PVar "rest2") (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EVar "mentions") (EVar "leadNames")) (EApp (EVar "CBlock") (EVar "rest2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest2")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest2"))))))))))))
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
(DFunDef false "applyStmts" ((PVar "ps") (PVar "stmts")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (ELit (LInt 0))) (EVar "stmts") (EMatch (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EVar "applyRead") (EVar "ps"))) (EVar "omEmpty")) (EApp (EVar "CBlock") (EVar "stmts"))) (arm (PCon "CBlock" (PVar "out")) () (EVar "out")) (arm PWild () (EVar "stmts")))))
(DTypeSig false "applyStmt" (TyFun (TyCon "Pass") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "applyStmt" ((PVar "ps") (PVar "s")) (EMatch (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EListLit (EVar "s"))) (arm (PCons (PVar "s2") PWild) () (EVar "s2")) (arm (PList) () (EVar "s"))))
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
(DTypeSig false "substitute" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "substitute" ((PVar "y") (PVar "atom") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "mentions") (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom")))) (EVar "body"))) (EApp (EVar "Some") (EVar "body")) (EBlock (DoLet false false (PVar "blocked") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "replaceRead") (EVar "y")) (EVar "atom")) (EVar "blocked"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "blocked")) (EVar "None") (EApp (EVar "Some") (EVar "out")))))))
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
(DTypeSig false "assignsTo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "assignsTo" ((PVar "names") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "assignsTo" (PWild PWild) (EVar "False"))
(DTypeSig false "splitTuple" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "splitTuple" ((PVar "pats") (PVar "rhs") (PVar "continuation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitCheck") (EVar "pats")) (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "stmts") (PVar "leadNames")) () (EIf (EApp (EApp (EVar "mentions") (EVar "leadNames")) (EVar "continuation")) (EVar "None") (EApp (EVar "Some") (EVar "stmts"))))))))
(DTypeSig false "splitCheck" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "splitCheck" ((PVar "pats") (PVar "rhs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tupleParts") (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lead") (PVar "parts")) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "parts")) (EApp (EVar "length") (EVar "pats"))) (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts"))) (EApp (EVar "Some") (ETuple (EBinOp "++" (EVar "lead") (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "parts"))) (EApp (EApp (EVar "flatMap") (EVar "leadBinders")) (EVar "lead")))) (EVar "None")))))))
(DTypeSig false "tupleParts" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "tupleParts" ((PCon "CTuple" (PVar "parts"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "parts"))))
(DFunDef false "tupleParts" ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PCon "CTuple" (PVar "parts"))) (PVar "revLead")) () (EApp (EVar "Some") (ETuple (EApp (EVar "reverseL") (EVar "revLead")) (EVar "parts")))) (arm PWild () (EVar "None"))))
(DFunDef false "tupleParts" (PWild) (EVar "None"))
(DTypeSig true "simpleComponent" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "simpleComponent" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "simpleComponent" ((PCon "PWild")) (EVar "True"))
(DFunDef false "simpleComponent" (PWild) (EVar "False"))
(DTypeSig false "laterFree" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))
(DFunDef false "laterFree" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "pats")) (PCons PWild (PVar "parts"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "mentions") (EListLit (EVar "x")))) (EVar "parts"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts"))))
(DFunDef false "laterFree" ((PCons PWild (PVar "pats")) (PCons PWild (PVar "parts"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts")))
(DFunDef false "laterFree" (PWild PWild) (EVar "True"))
(DTypeSig false "leadBinders" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "leadBinders" ((PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EVar "patBinders") (EVar "pat")))
(DFunDef false "leadBinders" (PWild) (EListLit))
(DTypeSig false "mentions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "mentions" ((PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "touches") (EVar "names")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "touches" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "touches" ((PVar "names") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CMethod" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CDict" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "touches" (PWild PWild) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" false) (mem "Lit" true) (mem "Pat" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CallMode" true) (mem "CallSite" true) (mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CHead" true) (mem "CProgram" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "entryMethod" false) (mem "entryParts" false) (mem "litRuntimeType" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "guardBinders" false) (mem "isLambda" false) (mem "mapChildren" false) (mem "nodeCount" false) (mem "patBinders" false) (mem "rewriteExprScoped" false) (mem "rewriteProgram" false) (mem "rewriteProgramScoped" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "get" false) (mem "group" false) (mem "indexed" false) (mem "mapWithIndex" false) (mem "sort" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "binderRowIn" false))))
(DTypeSig false "maxRounds" (TyCon "Int"))
(DFunDef false "maxRounds" () (ELit (LInt 4)))
(DTypeSig false "copyBudget" (TyCon "Int"))
(DFunDef false "copyBudget" () (ELit (LInt 48)))
(DData Public "SimplifyFacts" () ((variant "SimplifyFacts" (ConNamed (field "binders" (TyApp (TyCon "Option") (TyCon "BinderTypeTable"))) (field "ctors" (TyCon "ConstructorFacts")) (field "values" (TyApp (TyCon "OrdMap") (TyCon "Bound")))))) ())
(DData Private "Bound" () ((variant "Bound" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "FieldRead"))))) ())
(DData Private "FieldRead" () ((variant "ReadAtom" (ConPos (TyCon "CExpr"))) (variant "ReadLam" (ConPos (TyCon "CExpr") (TyCon "Bool"))) (variant "ReadNone" (ConPos))) ())
(DTypeSig true "simplifyProgram" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "simplifyProgram" ((PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "programFacts") (EVar "table")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "rewriteProgram") (EApp (EVar "sameScrutinee") (EFieldAccess (EVar "facts") "ctors"))) (EApp (EApp (EApp (EVar "settle") (ELam ((PVar "fires")) (EApp (EVar "rewriteProgramScoped") (EApp (EApp (EVar "step") (EVar "facts")) (EVar "fires"))))) (EVar "maxRounds")) (EVar "prog"))))))
(DTypeSig true "programFacts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "SimplifyFacts"))))
(DFunDef false "programFacts" ((PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "ctors") (EApp (EVar "planConstructors") (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "SimplifyFacts") (EVar "table")) (EVar "ctors")) (EApp (EApp (EVar "valueTable") (EVar "ctors")) (EVar "prog"))))))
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
(DFunDef false "valueRow" ((PVar "ctors") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "ctor") (PVar "args"))) (ETuple (EVar "name") (EApp (EApp (EVar "Bound") (EVar "ctor")) (EApp (EApp (EMethodRef "map") (EApp (EVar "fieldRead") (EVar "False"))) (EVar "args")))))) (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EApp (EVar "unStatic") (EVar "body")))))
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
(DTypeSig false "fieldRead" (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "FieldRead"))))
(DFunDef false "fieldRead" (PWild (PAs "a" (PCon "CVar" PWild PWild))) (EApp (EVar "ReadAtom") (EVar "a")))
(DFunDef false "fieldRead" (PWild (PAs "a" (PCon "CLit" (PVar "l")))) (EIf (EApp (EVar "sharedLit") (EVar "l")) (EApp (EVar "ReadAtom") (EVar "a")) (EVar "ReadNone")))
(DFunDef false "fieldRead" ((PVar "moved") (PAs "lam" (PCon "CLam" PWild PWild))) (EApp (EApp (EVar "ReadLam") (EVar "lam")) (EBinOp "||" (EVar "moved") (EBinOp "<=" (EApp (EVar "nodeCount") (EVar "lam")) (EVar "copyBudget")))))
(DFunDef false "fieldRead" (PWild PWild) (EVar "ReadNone"))
(DTypeSig false "settle" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "settle" ((PVar "rewrite") (PVar "rounds") (PVar "x")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EVar "x") (EBlock (DoLet false false (PVar "fires") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "out") (EApp (EApp (EVar "rewrite") (EVar "fires")) (EVar "x"))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "fires")) (ELit (LInt 0))) (EVar "out") (EApp (EApp (EApp (EVar "settle") (EVar "rewrite")) (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "out")))))))
(DTypeSig false "fired" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "fired" ((PVar "fires") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))
(DTypeSig false "step" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "step" (PWild (PVar "fires") (PVar "scope") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EMatch (EApp (EApp (EVar "knownBool") (EVar "scope")) (EVar "cond")) (arm (PCon "Some" (PVar "taken")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EIf (EVar "taken") (EVar "yes") (EVar "no")))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PAs "e" (PCon "CBinPrim" (PVar "op") (PCon "CLit" (PCon "LInt" (PVar "a"))) (PCon "CLit" (PCon "LInt" (PVar "b"))) (PLit (LString "Int")) PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "answer")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "answer")))))) (EApp (EApp (EApp (EVar "compareInts") (EVar "op")) (EVar "a")) (EVar "b")))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PCon "CApp" (PCon "CApp" (PVar "f") (PVar "inner") PWild) (PVar "args") (PCon "CallSite" PWild (PVar "tail") (PVar "loc")))) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EBinOp "++" (EVar "inner") (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "tail")) (EVar "loc")))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PAs "e" (PCon "CApp" (PCon "CLam" (PVar "pats") (PVar "body")) (PVar "args") PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EVar "boundBlock") (EVar "pats")) (EVar "args")) (EVar "body")))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "y") PWild PWild) (PVar "rhs") (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "armsRead") (EVar "x")) (EVar "arms")))) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EVar "CDecision") (EVar "rhs")) (EVar "arms")) (EVar "tree"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PAs "e" (PCon "CLet" (PCon "False") (PAs "pat" (PCon "PVar" (PVar "y") PWild (PVar "bid"))) (PVar "rhs") (PVar "body")))) (EMatch (EApp (EApp (EApp (EVar "atomFor") (EFieldAccess (EVar "facts") "binders")) (EVar "bid")) (EVar "rhs")) (arm (PCon "Some" (PVar "atom")) () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EVar "substitute") (EVar "y")) (EVar "atom")) (EVar "body"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "bindingRule") (EFieldAccess (EVar "facts") "ctors")) (EVar "y")) (EVar "rhs")) (EVar "body")) (arm (PCon "Some" (PCon "Rebound" (PCon "True") (PVar "body2"))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EVar "rhs")) (EVar "body2")))) (arm (PCon "Some" (PCon "Rebound" (PCon "False") (PVar "body2"))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "body2"))) (arm (PCon "None") () (EVar "e"))))))
(DFunDef false "step" (PWild (PVar "fires") PWild (PAs "e" (PCon "CLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "stmts")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CBlock") (EBinOp "++" (EVar "stmts") (EListLit (EApp (EVar "CSExpr") (EVar "body")))))))) (EApp (EApp (EApp (EVar "splitTuple") (EVar "pats")) (EVar "rhs")) (EVar "body")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") PWild (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "scrutineeLet") (EVar "fires")) (EApp (EApp (EApp (EVar "bindStmts") (EFieldAccess (EVar "facts") "ctors")) (EVar "fires")) (EApp (EApp (EApp (EVar "stepStmts") (EFieldAccess (EVar "facts") "binders")) (EVar "fires")) (EVar "stmts"))))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PVar "scope") (PAs "e" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EMatch (EApp (EApp (EApp (EApp (EVar "knownDecision") (EVar "facts")) (EVar "scrut")) (EVar "arms")) (EVar "tree")) (arm (PCon "Some" (PVar "known")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "known"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "caseOfCase") (EVar "facts")) (EVar "scope")) (EVar "arms")) (EVar "tree")) (EVar "scrut")) (arm (PCon "Some" (PVar "out")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out"))) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EApp (EApp (EVar "topLevelDecision") (EVar "facts")) (EVar "scope")) (EVar "scrut")) (EVar "arms")) (EVar "tree")))))))))
(DFunDef false "step" (PWild PWild PWild (PVar "e")) (EVar "e"))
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
(DFunDef false "knownArm" ((PVar "facts") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "knownCtor") (EFieldAccess (EVar "facts") "ctors")) (EVar "scrut"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ctor") (PVar "args")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (ELam ((PVar "arm")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fieldsBlock") (EVar "ctor")) (EVar "args")) (EVar "arm"))) (ELam ((PVar "out")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "out"))))))))))))))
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
(DTypeSig false "fieldsBlock" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "fieldsBlock" ((PVar "ctor") (PVar "args") (PCon "CArm" (PCon "PCon" (PVar "c") PWild (PVar "pats")) (PList) (PVar "body"))) (EIf (EBinOp "==" (EVar "c") (EVar "ctor")) (EApp (EApp (EApp (EVar "boundBlock") (EVar "pats")) (EVar "args")) (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "fieldsBlock" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "boundBlock" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "boundBlock" ((PVar "pats") (PVar "args") (PVar "body")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "pats")) (EApp (EMethodRef "length") (EVar "args"))) (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "args"))) (EApp (EVar "Some") (EApp (EVar "CBlock") (EBinOp "++" (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "args")) (EListLit (EApp (EVar "CSExpr") (EVar "body")))))) (EVar "None")))
(DData Private "Rebound" () ((variant "Rebound" (ConNamed (field "keepsLet" (TyCon "Bool")) (field "continuation" (TyCon "CExpr"))))) ())
(DTypeSig false "bindingRule" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Rebound")))))))
(DFunDef false "bindingRule" (PWild (PVar "x") (PAs "rhs" (PCon "CLam" PWild PWild)) (PVar "body")) (EApp (EApp (EMethodRef "map") (EApp (EVar "Rebound") (EVar "False"))) (EMatch (EApp (EApp (EApp (EApp (EVar "applyOnce") (EVar "x")) (EVar "rhs")) (EVar "omEmpty")) (EVar "body")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "placeOnce") (EVar "x")) (EVar "rhs")) (EVar "body"))) (arm (PVar "applied") () (EVar "applied")))))
(DFunDef false "bindingRule" ((PVar "ctors") (PVar "x") (PVar "rhs") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ctor") (PVar "args")) () (ELet false (PVar "moved") (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "any") (EVar "isLambda")) (EVar "args")) (EApp (EApp (EVar "isValue") (EVar "ctors")) (EVar "rhs"))) (EBinOp "==" (EApp (EApp (EVar "readCount") (EVar "x")) (EVar "body")) (ELit (LInt 1)))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "throughBinding") (EVar "x")) (EApp (EApp (EVar "Bound") (EVar "ctor")) (EApp (EApp (EMethodRef "map") (EApp (EVar "fieldRead") (EVar "moved"))) (EVar "args")))) (EVar "body"))) (ELam ((PVar "body2")) (EApp (EVar "Some") (EApp (EApp (EVar "Rebound") (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "isValue") (EVar "ctors")) (EVar "rhs"))) (EApp (EApp (EVar "mentions") (EListLit (EVar "x"))) (EVar "body2")))) (EVar "body2")))))))))))
(DTypeSig false "bindStmts" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "bindStmts" ((PVar "ctors") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "go" (clause ((PCons (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "x") PWild PWild) (PVar "rhs"))) (PAs "rest" (PCons PWild PWild)))) (EMatch (EApp (EApp (EApp (EApp (EVar "bindingRule") (EVar "ctors")) (EVar "x")) (EVar "rhs")) (EApp (EVar "CBlock") (EVar "rest"))) (arm (PCon "Some" (PCon "Rebound" (PCon "True") (PCon "CBlock" (PVar "rest2")))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "rest2"))))) (arm (PCon "Some" (PCon "Rebound" (PCon "False") (PCon "CBlock" (PVar "rest2")))) () (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "go") (EVar "rest2")))) (arm PWild () (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "rest")))) (clause ((PList)) (EListLit)))) (EApp (EVar "go") (EVar "stmts"))))
(DTypeSig false "isValue" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isValue" (PWild (PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "isValue" (PWild (PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isValue" (PWild (PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isValue" ((PVar "ctors") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "isValue") (EVar "ctors")) (EVar "e")))
(DFunDef false "isValue" ((PVar "ctors") (PVar "e")) (EMatch (EApp (EApp (EVar "knownCtor") (EVar "ctors")) (EVar "e")) (arm (PCon "Some" (PTuple PWild (PVar "args"))) () (EApp (EApp (EDictApp "all") (EApp (EVar "isValue") (EVar "ctors"))) (EVar "args"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "throughBinding" (TyFun (TyCon "String") (TyFun (TyCon "Bound") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "throughBinding" ((PVar "x") (PVar "bound") (PVar "body")) (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "decidesOn") (EVar "x")) (EVar "body"))) (EApp (EApp (EVar "assignsAny") (EBinOp "::" (EVar "x") (EApp (EVar "boundNames") (EVar "bound")))) (EVar "body"))) (EVar "None") (EApp (EApp (EVar "rewriteOnce") (EApp (EApp (EVar "readThrough") (EVar "x")) (EVar "bound"))) (EVar "body"))))
(DTypeSig false "decidesOn" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "decidesOn" ((PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "isDecisionOn") (EVar "x")) (EVar "node"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isDecisionOn" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isDecisionOn" ((PVar "x") (PCon "CDecision" (PCon "CVar" (PVar "y") PWild) PWild PWild)) (EBinOp "==" (EVar "x") (EVar "y")))
(DFunDef false "isDecisionOn" (PWild PWild) (EVar "False"))
(DTypeSig false "rewriteOnce" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))
(DFunDef false "rewriteOnce" ((PVar "f") (PVar "body")) (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EVar "f") (EVar "done"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "done")) (EApp (EVar "Some") (EVar "out")) (EVar "None")))))
(DTypeSig false "readThrough" (TyFun (TyCon "String") (TyFun (TyCon "Bound") (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "readThrough" ((PVar "x") (PVar "bound") (PVar "done") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CVar" (PVar "y") PWild) (PVar "arms") (PVar "tree")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "y") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EMatch (EApp (EApp (EApp (EApp (EVar "selectThrough") (EVar "bound")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "scope"))) (EVar "arms")) (EVar "tree")) (arm (PCon "Some" (PVar "out")) () (EApp (EApp (EVar "block") (EVar "done")) (EVar "out"))) (arm (PCon "None") () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readThrough" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "boundNames" (TyFun (TyCon "Bound") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "boundNames" ((PCon "Bound" PWild (PVar "reads"))) (EApp (EApp (EDictApp "flatMap") (EVar "readNames")) (EVar "reads")))
(DTypeSig false "readNames" (TyFun (TyCon "FieldRead") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "readNames" ((PCon "ReadAtom" (PVar "a"))) (EApp (EVar "atomNames") (EVar "a")))
(DFunDef false "readNames" ((PCon "ReadLam" (PVar "lam") PWild)) (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "lam")))
(DFunDef false "readNames" ((PCon "ReadNone")) (EListLit))
(DTypeSig false "topLevelDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "topLevelDecision" ((PVar "facts") (PVar "scope") (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "facts") "values"))) (ELam ((PVar "bound")) (EApp (EApp (EApp (EApp (EVar "selectThrough") (EVar "bound")) (EVar "scope")) (EVar "arms")) (EVar "tree")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "topLevelDecision" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "valueArm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "CExpr")))))))))
(DFunDef false "valueArm" ((PVar "facts") (PVar "scope") (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "facts") "values"))) (ELam ((PVar "bound")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "selectThrough") (EVar "bound")) (EVar "scope")) (EVar "arms")) (EVar "tree"))) (ELam ((PVar "out")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EApp (EVar "boundCtor") (EVar "bound"))) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "out"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "valueArm" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "boundCtor" (TyFun (TyCon "Bound") (TyCon "String")))
(DFunDef false "boundCtor" ((PCon "Bound" (PVar "ctor") PWild)) (EVar "ctor"))
(DTypeSig false "selectThrough" (TyFun (TyCon "Bound") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "selectThrough" ((PCon "Bound" (PVar "ctor") (PVar "reads")) (PVar "outer") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (ELam ((PVar "arm")) (EApp (EApp (EApp (EApp (EVar "readArm") (EVar "ctor")) (EVar "reads")) (EVar "outer")) (EVar "arm")))))))
(DTypeSig false "readArm" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldRead")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "readArm" ((PVar "ctor") (PVar "reads") (PVar "outer") (PCon "CArm" (PCon "PCon" (PVar "c") PWild (PVar "pats")) (PList) (PVar "body"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "ctor")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "pats")) (EApp (EMethodRef "length") (EVar "reads")))) (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "readFields") (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "outer"))) (EVar "pats")) (EVar "reads")) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lets") (PVar "body2")) () (EApp (EVar "Some") (EApp (EVar "CBlock") (EBinOp "++" (EVar "lets") (EListLit (EApp (EVar "CSExpr") (EVar "body2")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readArm" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "readFields" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "FieldRead")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr"))))))))
(DFunDef false "readFields" ((PVar "inner") (PVar "pats0") (PVar "reads0") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "pat") (PVar "pats")) (PCons (PVar "read") (PVar "reads"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "pats")) (EVar "reads"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lets") (PVar "body2")) () (EApp (EApp (EApp (EApp (EApp (EVar "readField") (EVar "inner")) (EVar "pat")) (EVar "read")) (EVar "lets")) (EVar "body2"))))))) (clause (PWild PWild) (EApp (EVar "Some") (ETuple (EListLit) (EVar "body")))))) (EApp (EApp (EVar "go") (EVar "pats0")) (EVar "reads0"))))
(DTypeSig false "readField" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyFun (TyCon "FieldRead") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr")))))))))
(DFunDef false "readField" (PWild (PCon "PWild") PWild (PVar "lets") (PVar "body")) (EApp (EVar "Some") (ETuple (EVar "lets") (EVar "body"))))
(DFunDef false "readField" ((PVar "inner") (PAs "pat" (PCon "PVar" PWild PWild PWild)) (PCon "ReadAtom" (PVar "a")) (PVar "lets") (PVar "body")) (EIf (EApp (EApp (EVar "capturedIn") (EVar "inner")) (EVar "a")) (EVar "None") (EApp (EVar "Some") (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "a")) (EVar "lets")) (EVar "body")))))
(DFunDef false "readField" (PWild (PCon "PVar" (PVar "p") PWild PWild) PWild (PVar "lets") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "mentions") (EListLit (EVar "p"))) (EVar "body"))) (EApp (EVar "Some") (ETuple (EVar "lets") (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readField" ((PVar "inner") (PCon "PVar" (PVar "p") PWild PWild) (PCon "ReadLam" (PVar "lam") (PCon "True")) (PVar "lets") (PVar "body")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "body2")) (ETuple (EVar "lets") (EVar "body2")))) (EApp (EApp (EApp (EApp (EVar "applyOnce") (EVar "p")) (EVar "lam")) (EVar "inner")) (EVar "body"))))
(DFunDef false "readField" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "applyOnce" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "applyOnce" ((PVar "x") (PAs "lam" (PCon "CLam" (PVar "pats") (PVar "lamBody"))) (PVar "outer") (PVar "body")) (EBlock (DoLet false false (PVar "free") (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "lam"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "readCount") (EVar "x")) (EVar "body")) (ELit (LInt 1))) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "outer")))) (EVar "free"))) (EApp (EApp (EVar "assignsAny") (EVar "free")) (EVar "body"))) (EVar "None") (EApp (EApp (EVar "rewriteOnce") (EApp (EApp (EApp (EApp (EVar "applyAt") (EVar "x")) (EVar "pats")) (EVar "lamBody")) (EVar "free"))) (EVar "body"))))))
(DFunDef false "applyOnce" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig true "placeOnce" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "placeOnce" ((PVar "x") (PVar "lam") (PVar "body")) (EBlock (DoLet false false (PVar "free") (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "lam"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "readCount") (EVar "x")) (EVar "body")) (ELit (LInt 1))) (EBinOp "/=" (EApp (EApp (EVar "outsideReads") (EVar "x")) (EVar "body")) (ELit (LInt 1)))) (EApp (EApp (EVar "assignsAny") (EVar "free")) (EVar "body"))) (EVar "None") (EApp (EApp (EVar "rewriteOnce") (EApp (EApp (EApp (EVar "placeAt") (EVar "x")) (EVar "lam")) (EVar "free"))) (EVar "body"))))))
(DTypeSig false "placeAt" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "placeAt" ((PVar "x") (PVar "lam") (PVar "free") (PVar "done") (PVar "scope") (PCon "CVar" (PVar "y") PWild)) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "y") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")))) (EVar "free")))) (EApp (EApp (EVar "block") (EVar "done")) (EVar "lam")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "placeAt" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "outsideReads" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "outsideReads" (PWild (PCon "CLam" PWild PWild)) (ELit (LInt 0)))
(DFunDef false "outsideReads" ((PVar "x") (PCon "CLetGroup" PWild (PVar "body"))) (EApp (EApp (EVar "outsideReads") (EVar "x")) (EVar "body")))
(DFunDef false "outsideReads" ((PVar "x") (PVar "e")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "Ref") (EIf (EApp (EApp (EVar "touches") (EListLit (EVar "x"))) (EVar "e")) (ELit (LInt 1)) (ELit (LInt 0))))) (DoLet false false PWild (EApp (EApp (EVar "mapChildren") (EApp (EApp (EVar "countInto") (EVar "n")) (EVar "x"))) (EVar "e"))) (DoExpr (EUnOp "!" (EVar "n")))))
(DTypeSig false "countInto" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "countInto" ((PVar "n") (PVar "x") (PVar "child")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "n")) (EBinOp "+" (EUnOp "!" (EVar "n")) (EApp (EApp (EVar "outsideReads") (EVar "x")) (EVar "child"))))) (DoExpr (EVar "child"))))
(DTypeSig false "applyAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))))
(DFunDef false "applyAt" ((PVar "x") (PVar "pats") (PVar "lamBody") (PVar "free") (PVar "done") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "f") (EVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")))) (EVar "free")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EApp (EApp (EVar "block") (EVar "done")) (EVar "out")))) (EApp (EApp (EApp (EVar "boundBlock") (EVar "pats")) (EVar "args")) (EVar "lamBody")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "applyAt" (PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "readCount" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "readCount" ((PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EIf (EApp (EApp (EVar "touches") (EListLit (EVar "x"))) (EVar "node")) (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n")))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "assignsAny" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "assignsAny" ((PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "assignsIn") (EVar "names")) (EVar "node"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "assignsIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "assignsIn" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "assignsIn" (PWild PWild) (EVar "False"))
(DTypeSig false "caseOfCase" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))))
(DFunDef false "caseOfCase" ((PVar "facts") (PVar "scope") (PVar "arms") (PVar "tree") (PVar "scrut")) (ELetGroup ((lgb "pushedRoot" (clause ((PVar "e")) (EIf (EApp (EVar "resultForm") (EVar "e")) (EApp (EApp (EVar "pushed") (EListLit)) (EVar "e")) (EVar "None")))) (lgb "pushed" (clause ((PVar "bound") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "yes"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "yes2") (PVar "picksYes")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "no"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "no2") (PVar "picksNo")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EVar "yes2")) (EVar "no2")) (EBinOp "++" (EVar "picksYes") (EVar "picksNo"))))))))))))) (clause ((PVar "bound") (PCon "CDecision" (PVar "s") (PVar "inner") (PVar "t"))) (ELet false (PVar "armBound") (EBinOp "++" (EVar "bound") (EApp (EApp (EDictApp "flatMap") (EVar "armBinders")) (EVar "inner"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EApp (EApp (EMethodRef "map") (EApp (EVar "pushedArm") (EVar "armBound"))) (EVar "inner")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "inner2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CDecision") (EVar "s")) (EVar "inner2")) (EVar "t")) (EVar "picked"))))))))) (clause ((PVar "bound") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "result")) (PVar "revLead")) () (EApp (EApp (EApp (EVar "pushedBlock") (EVar "bound")) (EApp (EVar "reverseL") (EVar "revLead"))) (EVar "result"))) (arm PWild () (EVar "None")))) (clause ((PVar "bound") (PVar "leaf")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EApp (EApp (EVar "knownArm") (EVar "facts")) (EVar "leaf")) (EVar "arms")) (EVar "tree"))) (EApp (EApp (EApp (EApp (EApp (EVar "valueArm") (EVar "facts")) (EApp (EApp (EVar "omFromNames") (EVar "bound")) (EVar "scope"))) (EVar "leaf")) (EVar "arms")) (EVar "tree")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "i") (PVar "out")) () (EIf (EApp (EApp (EVar "captures") (EVar "bound")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "out") (EListLit (EVar "i"))))))))))) (lgb "pushedBlock" (clause ((PVar "bound") (PVar "lead") (PVar "result")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EBinOp "++" (EVar "bound") (EApp (EApp (EDictApp "flatMap") (EVar "leadBinders")) (EVar "lead")))) (EVar "result"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "result2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EVar "CBlock") (EBinOp "++" (EVar "lead") (EListLit (EApp (EVar "CSExpr") (EVar "result2"))))) (EVar "picked"))))))))) (lgb "pushedArm" (clause ((PVar "bound") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "body2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EVar "body2")) (EVar "picked")))))))) (clause (PWild (PVar "alt")) (EApp (EVar "Some") (ETuple (EVar "alt") (EListLit)))))) (EApp (EApp (EVar "withinCopyBudget") (EVar "arms")) (EApp (EVar "pushedRoot") (EVar "scrut")))))
(DTypeSig false "resultForm" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "resultForm" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CBlock" PWild)) (EVar "True"))
(DFunDef false "resultForm" (PWild) (EVar "False"))
(DTypeSig false "collect" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Int"))))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "collect" ((PList)) (EApp (EVar "Some") (ETuple (EListLit) (EListLit))))
(DFunDef false "collect" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EVar "x")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "a") (PVar "picksHere")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EVar "xs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "rest") (PVar "picksRest")) () (EApp (EVar "Some") (ETuple (EBinOp "::" (EVar "a") (EVar "rest")) (EBinOp "++" (EVar "picksHere") (EVar "picksRest")))))))))))))
(DTypeSig false "armBinders" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armBinders" ((PCon "CArm" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EDictApp "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DFunDef false "armBinders" ((PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EDictApp "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DTypeSig false "captures" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "captures" ((PVar "bound") (PCon "Some" (PCon "CArm" PWild PWild (PVar "body")))) (EApp (EApp (EVar "mentions") (EVar "bound")) (EVar "body")))
(DFunDef false "captures" (PWild PWild) (EVar "True"))
(DTypeSig false "withinCopyBudget" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "CExpr")))))
(DFunDef false "withinCopyBudget" ((PVar "arms") (PCon "Some" (PTuple (PVar "out") (PVar "picked")))) (EIf (EApp (EApp (EDictApp "all") (EApp (EVar "copiesFit") (EVar "arms"))) (EApp (EVar "group") (EApp (EVar "sort") (EVar "picked")))) (EApp (EVar "Some") (EVar "out")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "withinCopyBudget" (PWild PWild) (EVar "None"))
(DTypeSig false "copiesFit" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "copiesFit" (PWild (PList PWild)) (EVar "True"))
(DFunDef false "copiesFit" ((PVar "arms") (PCons (PVar "i") (PVar "rest"))) (EMatch (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms")) (arm (PCon "Some" (PCon "CArm" PWild PWild (PVar "body"))) () (EBinOp "<=" (EBinOp "*" (EApp (EMethodRef "length") (EVar "rest")) (EApp (EVar "nodeCount") (EVar "body"))) (EVar "copyBudget"))) (arm PWild () (EVar "False"))))
(DFunDef false "copiesFit" (PWild (PList)) (EVar "True"))
(DTypeSig false "scrutineeLet" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "scrutineeLet" ((PVar "fires") (PVar "stmts")) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) (PVar "arms") (PVar "tree"))) (PCons (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild PWild) (PVar "rhs")) (PVar "revLead"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "armsRead") (EVar "x")) (EVar "arms")))) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "CDecision") (EVar "rhs")) (EVar "arms")) (EVar "tree"))) (EVar "revLead")))) (EVar "stmts"))) (arm PWild () (EVar "stmts"))))
(DTypeSig false "armsRead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "armsRead" ((PVar "x") (PVar "arms")) (EApp (EApp (EVar "mentions") (EListLit (EVar "x"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EVar "CLit") (EVar "LUnit"))) (EVar "arms")) (EApp (EVar "CTLeaf") (ELit (LInt 0))))))
(DTypeSig false "compareInts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "compareInts" ((PLit (LString "==")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "/=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "/=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "stepStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "stepStmts" ((PVar "table") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "attempt" (clause ((PVar "kept")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "runPass") (EVar "table")) (EVar "kept")) (EVar "stmts"))) (DoExpr (EMatch (EFieldAccess (EVar "walk") "walkRefused") (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (EFieldAccess (EVar "walk") "walkFired")))) (DoExpr (EFieldAccess (EVar "walk") "walkOut")))) (arm (PCon "Some" (PVar "ord")) () (EApp (EVar "attempt") (EBinOp "::" (EVar "ord") (EVar "kept")))))))))) (EApp (EVar "attempt") (EListLit))))
(DData Private "Pending" () ((variant "Pending" (ConNamed (field "atOrd" (TyCon "Int")) (field "atTick" (TyCon "Int")) (field "atAtom" (TyCon "CExpr"))))) ())
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "psEnv" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Pending")))) (field "psBound" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "psWatch" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "psTick" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psOrd" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psFired" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psRefused" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))))))) ())
(DTypeSig false "newPass" (TyFun (TyCon "Unit") (TyCon "Pass")))
(DFunDef false "newPass" (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Pass") (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EVar "None"))))
(DData Private "Walk" () ((variant "Walk" (ConNamed (field "walkOut" (TyApp (TyCon "List") (TyCon "CStmt"))) (field "walkFired" (TyCon "Int")) (field "walkRefused" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig false "runPass" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Walk")))))
(DFunDef false "runPass" ((PVar "table") (PVar "kept") (PVar "stmts")) (EBlock (DoLet false false (PVar "ps") (EApp (EVar "newPass") (ELit LUnit))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "stmts"))) (DoExpr (EApp (EApp (EApp (EVar "Walk") (EVar "out")) (EUnOp "!" (EFieldAccess (EVar "ps") "psFired"))) (EUnOp "!" (EFieldAccess (EVar "ps") "psRefused"))))))
(DTypeSig false "passStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "passStmts" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "passStmts" ((PVar "table") (PVar "kept") (PVar "ps") (PCons (PVar "s0") (PVar "rest"))) (EBlock (DoLet false false (PVar "tick") (EApp (EVar "nextTick") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "passStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EApp (EApp (EVar "applyStmt") (EVar "ps")) (EVar "s0"))) (EVar "rest")))))
(DTypeSig false "passStmt" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs"))) (PAs "rest" (PCons PWild PWild))) (EMatch (EApp (EApp (EApp (EVar "atomFor") (EVar "table")) (EVar "bid")) (EVar "rhs")) (arm (PCon "Some" (PVar "atom")) () (EBlock (DoLet false false (PVar "ord") (EApp (EVar "nextOrdinal") (EVar "ps"))) (DoExpr (EIf (EApp (EApp (EDictApp "elem") (EVar "ord")) (EVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "adopt") (EVar "ps")) (EVar "tick")) (EVar "ord")) (EVar "y")) (EVar "atom"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "rest")))))))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs"))) (PVar "rest")) (EMatch (EApp (EApp (EVar "splitCheck") (EVar "pats")) (EVar "rhs")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "stmts") (PVar "leadNames"))) () (EIf (EApp (EMethodRef "isEmpty") (EVar "leadNames")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindStmt") (EVar "ps")) (EVar "tick")) (EVar "s"))) (DoLet false false (PVar "rest2") (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EVar "mentions") (EVar "leadNames")) (EApp (EVar "CBlock") (EVar "rest2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest2")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest2"))))))))))))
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
(DFunDef false "applyStmts" ((PVar "ps") (PVar "stmts")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (ELit (LInt 0))) (EVar "stmts") (EMatch (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EVar "applyRead") (EVar "ps"))) (EVar "omEmpty")) (EApp (EVar "CBlock") (EVar "stmts"))) (arm (PCon "CBlock" (PVar "out")) () (EVar "out")) (arm PWild () (EVar "stmts")))))
(DTypeSig false "applyStmt" (TyFun (TyCon "Pass") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "applyStmt" ((PVar "ps") (PVar "s")) (EMatch (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EListLit (EVar "s"))) (arm (PCons (PVar "s2") PWild) () (EVar "s2")) (arm (PList) () (EVar "s"))))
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
(DTypeSig false "substitute" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "substitute" ((PVar "y") (PVar "atom") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "mentions") (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom")))) (EVar "body"))) (EApp (EVar "Some") (EVar "body")) (EBlock (DoLet false false (PVar "blocked") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "replaceRead") (EVar "y")) (EVar "atom")) (EVar "blocked"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "blocked")) (EVar "None") (EApp (EVar "Some") (EVar "out")))))))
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
(DTypeSig false "assignsTo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "assignsTo" ((PVar "names") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "assignsTo" (PWild PWild) (EVar "False"))
(DTypeSig false "splitTuple" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "splitTuple" ((PVar "pats") (PVar "rhs") (PVar "continuation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitCheck") (EVar "pats")) (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "stmts") (PVar "leadNames")) () (EIf (EApp (EApp (EVar "mentions") (EVar "leadNames")) (EVar "continuation")) (EVar "None") (EApp (EVar "Some") (EVar "stmts"))))))))
(DTypeSig false "splitCheck" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "splitCheck" ((PVar "pats") (PVar "rhs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tupleParts") (EVar "rhs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lead") (PVar "parts")) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "parts")) (EApp (EMethodRef "length") (EVar "pats"))) (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts"))) (EApp (EVar "Some") (ETuple (EBinOp "++" (EVar "lead") (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "parts"))) (EApp (EApp (EDictApp "flatMap") (EVar "leadBinders")) (EVar "lead")))) (EVar "None")))))))
(DTypeSig false "tupleParts" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "tupleParts" ((PCon "CTuple" (PVar "parts"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "parts"))))
(DFunDef false "tupleParts" ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PCon "CTuple" (PVar "parts"))) (PVar "revLead")) () (EApp (EVar "Some") (ETuple (EApp (EVar "reverseL") (EVar "revLead")) (EVar "parts")))) (arm PWild () (EVar "None"))))
(DFunDef false "tupleParts" (PWild) (EVar "None"))
(DTypeSig true "simpleComponent" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "simpleComponent" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "simpleComponent" ((PCon "PWild")) (EVar "True"))
(DFunDef false "simpleComponent" (PWild) (EVar "False"))
(DTypeSig false "laterFree" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))
(DFunDef false "laterFree" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "pats")) (PCons PWild (PVar "parts"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "mentions") (EListLit (EVar "x")))) (EVar "parts"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts"))))
(DFunDef false "laterFree" ((PCons PWild (PVar "pats")) (PCons PWild (PVar "parts"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts")))
(DFunDef false "laterFree" (PWild PWild) (EVar "True"))
(DTypeSig false "leadBinders" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "leadBinders" ((PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EVar "patBinders") (EVar "pat")))
(DFunDef false "leadBinders" (PWild) (EListLit))
(DTypeSig false "mentions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "mentions" ((PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "touches") (EVar "names")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "touches" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "touches" ((PVar "names") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CMethod" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CDict" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "touches" (PWild PWild) (EVar "False"))
