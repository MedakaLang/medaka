# META
source_lines=630
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Addr(..), BinderId, Lit(..), Pat(..)}
import ir.constructor_facts.{
  ConstructorFacts,
  declaredCtorArity,
  planConstructors,
}
import ir.core_ir.{
  CArm(..),
  CExpr(..),
  CGuard(..),
  CHead(..),
  CProgram,
  CStmt(..),
  CTBranch(..),
  CTree(..),
  litRuntimeType,
}
import ir.core_walk.{
  foldExpr,
  patBinders,
  rewriteExpr,
  rewriteExprScoped,
  rewriteProgram,
}
import list.{findMap, get, group, sort, zipWith}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omHasKey,
  omInsert,
  omLookup,
  omSize,
}
import support.util.{reverseL}
import types.runtime_types.{BinderRow(..), BinderTypeTable, binderRowIn}
-- Core IR simplification: the local rewrites GHC's simplifier makes that move,
-- duplicate and drop no evaluation of anything but an atom.
--
-- - a non-recursive `let` of one variable to an atom is substituted into its
--   continuation and dropped, as GHC's simplifier does for a trivial
--   right-hand side;
-- - a comparison of two `Int` literals folds to a `Bool` literal;
-- - an `if` on a `Bool` literal, or on the lowered constructor `True`/`False`, becomes the branch it takes;
-- - a non-recursive `let` of a tuple of variables and wildcards to a tuple
--   becomes one `let` per component, as GHC's case-of-known-constructor does;
-- - a `match` on a saturated constructor application, or a nullary constructor,
--   becomes the arm its decision tree selects, the fields bound by one `let` each
--   in order, when that arm binds them by variables and wildcards alone;
-- - a `match` on an `if`, a `match` or a block whose every result is such a
--   constructor is pushed into those results, each becoming the arm it selects,
--   when no arm is selected twice and no selected arm reads a name bound on the
--   way to its result (GHC's case-of-case, without the join points that copying
--   an arm would need).  A `let` of such an `if` that the `match` then reads is
--   not rewritten: only the `if` written as the scrutinee is.
--
-- The rules run to a fixpoint, bounded at `maxRounds` rounds.  Arithmetic is not
-- folded: a fixed-width wrap and an `Int` overflow are obligations of the
-- engine, not of this pass.

-- How many rounds the rules get; each round is one bottom-up rewrite.
maxRounds : Int
maxRounds = 4

-- What the rules read: [binders] is the binder table of the program's facts
-- (`pfBinders`), with none no literal is substituted; [ctors] answers a
-- constructor's declared arity.
public export data SimplifyFacts = SimplifyFacts {
  binders : Option BinderTypeTable,
  ctors : ConstructorFacts,
}

-- [prog] simplified; [table] is the binder table of the program's facts.
export
simplifyProgram : Option BinderTypeTable -> CProgram -> CProgram
simplifyProgram table prog =
  let facts = SimplifyFacts table (planConstructors prog)
  settle (fires => rewriteProgram (step facts fires)) maxRounds prog

-- [e] simplified, for a pass that instantiates a body and wants it settled.
export
simplifyExpr : SimplifyFacts -> CExpr -> CExpr
simplifyExpr facts e =
  settle (fires => rewriteExpr (step facts fires)) maxRounds e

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

-- One rule at the root of [e].
step : SimplifyFacts -> Ref Int -> CExpr -> CExpr
step _ fires (CIf cond yes no)
  | (Some taken) <- knownBool cond = fired fires (if taken then yes else no)
step _ fires (e@(CBinPrim op (CLit (LInt a)) (CLit (LInt b)) "Int" _)) =
  optionOr
    e
    (map (answer => fired fires (CLit (LBool answer))) (compareInts op a b))
step facts fires (e@(CLet False (PVar y _ bid) rhs body)) = optionOr e (do
  atom <- atomFor facts.binders bid rhs
  body2 <- substitute y atom body
  Some (fired fires body2))
step _ fires (e@(CLet False (PTuple pats) rhs body)) =
  optionOr
    e
    (map
      (stmts => fired fires (CBlock (stmts ++ [CSExpr body])))
      (splitTuple pats rhs body))
step facts fires (CBlock stmts) = CBlock (stepStmts facts.binders fires stmts)
step facts fires (e@(CDecision scrut arms tree)) =
  match knownDecision facts scrut arms tree
    Some known => fired fires known
    None =>
      optionOr
        e
        (map (out => fired fires out) (caseOfCase facts arms tree scrut))
step _ _ e = e

-- The Bool a condition is known to be: a literal, or the lowered constructor
-- `True`/`False`.  Typed lowering stamps every `CVar` `AGlobal`, locals included,
-- so the stamp proves nothing; the rule is sound because no local binder can
-- spell a capitalised constructor name.
knownBool : CExpr -> Option Bool
knownBool (CLit (LBool b)) = Some b
knownBool (CVar "True" AGlobal) = Some True
knownBool (CVar "False" AGlobal) = Some False
knownBool _ = None

-- ── case of a known constructor ───────────────────────────────────────────

-- The arm [tree] selects for a scrutinee that is a saturated application of a
-- constructor, or a nullary one, as the block that binds the arm's fields.  `None`
-- when the scrutinee is not known, the walk meets a test of a field, a guard or a
-- failure, or the selected arm binds more than variables and wildcards.
knownDecision : SimplifyFacts -> CExpr -> List CArm -> CTree -> Option CExpr
knownDecision facts scrut arms tree =
  map (picked => snd picked) (knownArm facts scrut arms tree)

-- The index of the arm `knownDecision` selects, with its block.
knownArm : SimplifyFacts -> CExpr -> List CArm -> CTree -> Option (Int, CExpr)
knownArm facts scrut arms tree = do
  (ctor, args) <- knownCtor facts scrut
  i <- selectedLeaf ctor tree
  arm <- get i arms
  out <- fieldsBlock ctor args arm
  Some (i, out)

-- The constructor of a scrutinee and its arguments, when it is applied to exactly
-- its declared arity.  A local cannot spell a capitalised name, so the stamp on the
-- `CVar` is not consulted (see `knownBool`).
knownCtor : SimplifyFacts -> CExpr -> Option (String, List CExpr)
knownCtor facts (CVar c _) = match declaredCtorArity facts.ctors c
  Some 0 => Some (c, [])
  _ => None
knownCtor facts (CApp (CVar c _) args _)
  | declaredCtorArity facts.ctors c == Some (length args)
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
fieldsBlock ctor args (CArm (PCon c pats) [] body)
  | c == ctor
    && length pats == length args
    && all simpleComponent pats
    && laterFree pats args =
    Some (CBlock (zipWith (CSLet False) pats args ++ [CSExpr body]))
fieldsBlock _ _ _ = None

-- ── case of case ───────────────────────────────────────────────────────────

-- [scrut], an `if`, a `match` or a block, with each of its results replaced by
-- the arm of the decision on [arms] and [tree] that the result selects.  `None`
-- unless every result is a known constructor `knownArm` resolves, no arm is
-- selected by two results (its body would be copied), and no selected arm reads
-- a name bound on the way to its result (the binder would capture the read).
-- The scrutinee's own tests, guards, failures and statements stay where they
-- are, so everything runs in the order it did, and the arms no result selects
-- are dropped unrun.
caseOfCase : SimplifyFacts -> List CArm -> CTree -> CExpr -> Option CExpr
caseOfCase facts arms tree scrut = withoutCopies (pushedRoot scrut)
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
      (i, out) <- knownArm facts leaf arms tree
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

guardBinders : CGuard -> List String
guardBinders (CGBind pat _) = patBinders pat
guardBinders (CGBool _) = []

-- The selected arm's body reads a name bound on the way to its new place.
captures : List String -> Option CArm -> Bool
captures bound (Some (CArm _ _ body)) = mentions bound body
captures _ _ = True

-- The pushed expression, when no arm is selected by two results.
withoutCopies : Option (CExpr, List Int) -> Option CExpr
withoutCopies (Some (out, picked))
  | all (same => length same == 1) (group (sort picked)) = Some out
withoutCopies _ = None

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
      let (out, count, refused) = runPass table kept stmts
      if refused < 0 then
        fires := !fires + count
        out
      else
        attempt (refused :: kept)

-- A pending atom `let`: its ordinal among the candidates, the statement tick it
-- sat at, and the atom (already resolved through the pending atoms before it).
data Pending = Pending { atOrd : Int, atTick : Int, atAtom : CExpr }

-- The state of one walk over a block's statements.
-- - [psEnv]: the newest pending atom per name;
-- - [psBound]: the tick at which a block-level `let` last bound a name, so a
--   read after it sees another variable and an atom named by it is captured;
-- - [psWatch]: the pending atoms to refuse when a block assigns a name;
-- - [psRefused]: the lowest ordinal refused so far, -1 for none.
data Pass = Pass {
  psEnv : Ref (OrdMap Pending),
  psBound : Ref (OrdMap Int),
  psWatch : Ref (OrdMap (List Int)),
  psTick : Ref Int,
  psOrd : Ref Int,
  psFired : Ref Int,
  psRefused : Ref Int,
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
    (Ref (-1))

-- (statements, rules fired, lowest refused ordinal or -1).  The statements are
-- the answer only when nothing was refused.  [kept] are ordinals whose `let`
-- stays, so a refusal found by an earlier walk holds again.
runPass : Option BinderTypeTable ->
  List Int ->
  List CStmt ->
  (List CStmt, Int, Int)
runPass table kept stmts =
  let ps = newPass ()
  let out = passStmts table kept ps stmts
  (out, !ps.psFired, !ps.psRefused)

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
  forEach (watchName ps ord) (atomNames atom)

watchName : Pass -> Int -> String -> Unit
watchName ps ord n =
  let w = ps.psWatch
  w := omInsert n (ord :: optionOr [] (omLookup n !w)) !w

bindName : Pass -> Int -> String -> Unit
bindName ps tick n =
  let b = ps.psBound
  b := omInsert n tick !b

bindStmt : Pass -> Int -> CStmt -> Unit
bindStmt ps tick (CSLet _ pat _) = forEach (bindName ps tick) (patBinders pat)
bindStmt _ _ _ = ()

forEach : (a -> Unit) -> List a -> Unit
forEach _ [] = ()
forEach f (x :: xs) =
  f x
  forEach f xs

refuse : Pass -> Int -> Unit
refuse ps ord =
  let r = ps.psRefused
  if !r < 0 || ord < !r then r := ord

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
    if omHasKey v scope || reboundSince ps v p.atTick then
      e
    else if capturing ps scope p.atAtom p.atTick then
      refuse ps p.atOrd
      e
    else
      p.atAtom
applyRead ps _ (e@(CBlock stmts)) =
  forEach (noteAssign ps) stmts
  e
applyRead _ _ e = e

noteAssign : Pass -> CStmt -> Unit
noteAssign ps (CSAssign x _) = match omLookup x !ps.psWatch
  Some ords => forEach (refuse ps) ords
  None => ()
noteAssign _ _ = ()

reboundSince : Pass -> String -> Int -> Bool
reboundSince ps n tick = match omLookup n !ps.psBound
  Some t => t > tick
  None => False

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
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" false) (mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CHead" true) (mem "CProgram" false) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "litRuntimeType" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "patBinders" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false) (mem "rewriteProgram" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "get" false) (mem "group" false) (mem "sort" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "binderRowIn" false))))
(DTypeSig false "maxRounds" (TyCon "Int"))
(DFunDef false "maxRounds" () (ELit (LInt 4)))
(DData Public "SimplifyFacts" () ((variant "SimplifyFacts" (ConNamed (field "binders" (TyApp (TyCon "Option") (TyCon "BinderTypeTable"))) (field "ctors" (TyCon "ConstructorFacts"))))) ())
(DTypeSig true "simplifyProgram" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "simplifyProgram" ((PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "SimplifyFacts") (EVar "table")) (EApp (EVar "planConstructors") (EVar "prog")))) (DoExpr (EApp (EApp (EApp (EVar "settle") (ELam ((PVar "fires")) (EApp (EVar "rewriteProgram") (EApp (EApp (EVar "step") (EVar "facts")) (EVar "fires"))))) (EVar "maxRounds")) (EVar "prog")))))
(DTypeSig true "simplifyExpr" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "simplifyExpr" ((PVar "facts") (PVar "e")) (EApp (EApp (EApp (EVar "settle") (ELam ((PVar "fires")) (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "step") (EVar "facts")) (EVar "fires"))))) (EVar "maxRounds")) (EVar "e")))
(DTypeSig false "settle" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "settle" ((PVar "rewrite") (PVar "rounds") (PVar "x")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EVar "x") (EBlock (DoLet false false (PVar "fires") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "out") (EApp (EApp (EVar "rewrite") (EVar "fires")) (EVar "x"))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "fires")) (ELit (LInt 0))) (EVar "out") (EApp (EApp (EApp (EVar "settle") (EVar "rewrite")) (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "out")))))))
(DTypeSig false "fired" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "fired" ((PVar "fires") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))
(DTypeSig false "step" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "step" (PWild (PVar "fires") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EMatch (EApp (EVar "knownBool") (EVar "cond")) (arm (PCon "Some" (PVar "taken")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EIf (EVar "taken") (EVar "yes") (EVar "no")))) (arm PWild () (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DFunDef false "step" (PWild (PVar "fires") (PAs "e" (PCon "CBinPrim" (PVar "op") (PCon "CLit" (PCon "LInt" (PVar "a"))) (PCon "CLit" (PCon "LInt" (PVar "b"))) (PLit (LString "Int")) PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "answer")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "answer")))))) (EApp (EApp (EApp (EVar "compareInts") (EVar "op")) (EVar "a")) (EVar "b")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PAs "e" (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "atomFor") (EFieldAccess (EVar "facts") "binders")) (EVar "bid")) (EVar "rhs"))) (ELam ((PVar "atom")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "substitute") (EVar "y")) (EVar "atom")) (EVar "body"))) (ELam ((PVar "body2")) (EApp (EVar "Some") (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "body2")))))))))
(DFunDef false "step" (PWild (PVar "fires") (PAs "e" (PCon "CLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "stmts")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CBlock") (EBinOp "++" (EVar "stmts") (EListLit (EApp (EVar "CSExpr") (EVar "body")))))))) (EApp (EApp (EApp (EVar "splitTuple") (EVar "pats")) (EVar "rhs")) (EVar "body")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "stepStmts") (EFieldAccess (EVar "facts") "binders")) (EVar "fires")) (EVar "stmts"))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PAs "e" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EMatch (EApp (EApp (EApp (EApp (EVar "knownDecision") (EVar "facts")) (EVar "scrut")) (EVar "arms")) (EVar "tree")) (arm (PCon "Some" (PVar "known")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "known"))) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EApp (EVar "caseOfCase") (EVar "facts")) (EVar "arms")) (EVar "tree")) (EVar "scrut")))))))
(DFunDef false "step" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "knownBool" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "knownBool" ((PCon "CLit" (PCon "LBool" (PVar "b")))) (EApp (EVar "Some") (EVar "b")))
(DFunDef false "knownBool" ((PCon "CVar" (PLit (LString "True")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "True")))
(DFunDef false "knownBool" ((PCon "CVar" (PLit (LString "False")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "False")))
(DFunDef false "knownBool" (PWild) (EVar "None"))
(DTypeSig false "knownDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "knownDecision" ((PVar "facts") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "map") (ELam ((PVar "picked")) (EApp (EVar "snd") (EVar "picked")))) (EApp (EApp (EApp (EApp (EVar "knownArm") (EVar "facts")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))))
(DTypeSig false "knownArm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "CExpr"))))))))
(DFunDef false "knownArm" ((PVar "facts") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "knownCtor") (EVar "facts")) (EVar "scrut"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "ctor") (PVar "args")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (ELam ((PVar "arm")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fieldsBlock") (EVar "ctor")) (EVar "args")) (EVar "arm"))) (ELam ((PVar "out")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "out"))))))))))))))
(DTypeSig false "knownCtor" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "CExpr")))))))
(DFunDef false "knownCtor" ((PVar "facts") (PCon "CVar" (PVar "c") PWild)) (EMatch (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (arm (PCon "Some" (PLit (LInt 0))) () (EApp (EVar "Some") (ETuple (EVar "c") (EListLit)))) (arm PWild () (EVar "None"))))
(DFunDef false "knownCtor" ((PVar "facts") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EVar "length") (EVar "args")))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "args")))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "args"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))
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
(DFunDef false "fieldsBlock" ((PVar "ctor") (PVar "args") (PCon "CArm" (PCon "PCon" (PVar "c") (PVar "pats")) (PList) (PVar "body"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "ctor")) (EBinOp "==" (EApp (EVar "length") (EVar "pats")) (EApp (EVar "length") (EVar "args")))) (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "args"))) (EApp (EVar "Some") (EApp (EVar "CBlock") (EBinOp "++" (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "args")) (EListLit (EApp (EVar "CSExpr") (EVar "body")))))) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "fieldsBlock" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "caseOfCase" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "caseOfCase" ((PVar "facts") (PVar "arms") (PVar "tree") (PVar "scrut")) (ELetGroup ((lgb "pushedRoot" (clause ((PVar "e")) (EIf (EApp (EVar "resultForm") (EVar "e")) (EApp (EApp (EVar "pushed") (EListLit)) (EVar "e")) (EVar "None")))) (lgb "pushed" (clause ((PVar "bound") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "yes"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "yes2") (PVar "picksYes")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "no"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "no2") (PVar "picksNo")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EVar "yes2")) (EVar "no2")) (EBinOp "++" (EVar "picksYes") (EVar "picksNo"))))))))))))) (clause ((PVar "bound") (PCon "CDecision" (PVar "s") (PVar "inner") (PVar "t"))) (ELet false (PVar "armBound") (EBinOp "++" (EVar "bound") (EApp (EApp (EVar "flatMap") (EVar "armBinders")) (EVar "inner"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EApp (EApp (EVar "map") (EApp (EVar "pushedArm") (EVar "armBound"))) (EVar "inner")))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "inner2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CDecision") (EVar "s")) (EVar "inner2")) (EVar "t")) (EVar "picked"))))))))) (clause ((PVar "bound") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "result")) (PVar "revLead")) () (EApp (EApp (EApp (EVar "pushedBlock") (EVar "bound")) (EApp (EVar "reverseL") (EVar "revLead"))) (EVar "result"))) (arm PWild () (EVar "None")))) (clause ((PVar "bound") (PVar "leaf")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "knownArm") (EVar "facts")) (EVar "leaf")) (EVar "arms")) (EVar "tree"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "i") (PVar "out")) () (EIf (EApp (EApp (EVar "captures") (EVar "bound")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "out") (EListLit (EVar "i"))))))))))) (lgb "pushedBlock" (clause ((PVar "bound") (PVar "lead") (PVar "result")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EBinOp "++" (EVar "bound") (EApp (EApp (EVar "flatMap") (EVar "leadBinders")) (EVar "lead")))) (EVar "result"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "result2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EVar "CBlock") (EBinOp "++" (EVar "lead") (EListLit (EApp (EVar "CSExpr") (EVar "result2"))))) (EVar "picked"))))))))) (lgb "pushedArm" (clause ((PVar "bound") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "body"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "body2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EVar "body2")) (EVar "picked")))))))) (clause (PWild (PVar "alt")) (EApp (EVar "Some") (ETuple (EVar "alt") (EListLit)))))) (EApp (EVar "withoutCopies") (EApp (EVar "pushedRoot") (EVar "scrut")))))
(DTypeSig false "resultForm" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "resultForm" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CBlock" PWild)) (EVar "True"))
(DFunDef false "resultForm" (PWild) (EVar "False"))
(DTypeSig false "collect" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Int"))))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "collect" ((PList)) (EApp (EVar "Some") (ETuple (EListLit) (EListLit))))
(DFunDef false "collect" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EVar "x")) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "a") (PVar "picksHere")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EVar "xs"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "rest") (PVar "picksRest")) () (EApp (EVar "Some") (ETuple (EBinOp "::" (EVar "a") (EVar "rest")) (EBinOp "++" (EVar "picksHere") (EVar "picksRest")))))))))))))
(DTypeSig false "armBinders" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armBinders" ((PCon "CArm" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EVar "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DFunDef false "armBinders" ((PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EVar "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DTypeSig false "guardBinders" (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardBinders" ((PCon "CGBind" (PVar "pat") PWild)) (EApp (EVar "patBinders") (EVar "pat")))
(DFunDef false "guardBinders" ((PCon "CGBool" PWild)) (EListLit))
(DTypeSig false "captures" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "captures" ((PVar "bound") (PCon "Some" (PCon "CArm" PWild PWild (PVar "body")))) (EApp (EApp (EVar "mentions") (EVar "bound")) (EVar "body")))
(DFunDef false "captures" (PWild PWild) (EVar "True"))
(DTypeSig false "withoutCopies" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "withoutCopies" ((PCon "Some" (PTuple (PVar "out") (PVar "picked")))) (EIf (EApp (EApp (EVar "all") (ELam ((PVar "same")) (EBinOp "==" (EApp (EVar "length") (EVar "same")) (ELit (LInt 1))))) (EApp (EVar "group") (EApp (EVar "sort") (EVar "picked")))) (EApp (EVar "Some") (EVar "out")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "withoutCopies" (PWild) (EVar "None"))
(DTypeSig false "compareInts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "compareInts" ((PLit (LString "==")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "/=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "/=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "stepStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "stepStmts" ((PVar "table") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "attempt" (clause ((PVar "kept")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "count") (PVar "refused")) (EApp (EApp (EApp (EVar "runPass") (EVar "table")) (EVar "kept")) (EVar "stmts"))) (DoExpr (EIf (EBinOp "<" (EVar "refused") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (EVar "count")))) (DoExpr (EVar "out"))) (EApp (EVar "attempt") (EBinOp "::" (EVar "refused") (EVar "kept"))))))))) (EApp (EVar "attempt") (EListLit))))
(DData Private "Pending" () ((variant "Pending" (ConNamed (field "atOrd" (TyCon "Int")) (field "atTick" (TyCon "Int")) (field "atAtom" (TyCon "CExpr"))))) ())
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "psEnv" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Pending")))) (field "psBound" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "psWatch" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "psTick" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psOrd" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psFired" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psRefused" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DTypeSig false "newPass" (TyFun (TyCon "Unit") (TyCon "Pass")))
(DFunDef false "newPass" (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Pass") (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EUnOp "-" (ELit (LInt 1))))))
(DTypeSig false "runPass" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "runPass" ((PVar "table") (PVar "kept") (PVar "stmts")) (EBlock (DoLet false false (PVar "ps") (EApp (EVar "newPass") (ELit LUnit))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "stmts"))) (DoExpr (ETuple (EVar "out") (EUnOp "!" (EFieldAccess (EVar "ps") "psFired")) (EUnOp "!" (EFieldAccess (EVar "ps") "psRefused"))))))
(DTypeSig false "passStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "passStmts" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "passStmts" ((PVar "table") (PVar "kept") (PVar "ps") (PCons (PVar "s0") (PVar "rest"))) (EBlock (DoLet false false (PVar "tick") (EApp (EVar "nextTick") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "passStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EApp (EApp (EVar "applyStmt") (EVar "ps")) (EVar "s0"))) (EVar "rest")))))
(DTypeSig false "passStmt" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs"))) (PAs "rest" (PCons PWild PWild))) (EMatch (EApp (EApp (EApp (EVar "atomFor") (EVar "table")) (EVar "bid")) (EVar "rhs")) (arm (PCon "Some" (PVar "atom")) () (EBlock (DoLet false false (PVar "ord") (EApp (EVar "nextOrdinal") (EVar "ps"))) (DoExpr (EIf (EApp (EApp (EVar "elem") (EVar "ord")) (EVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "adopt") (EVar "ps")) (EVar "tick")) (EVar "ord")) (EVar "y")) (EVar "atom"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "rest")))))))) (arm PWild () (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs"))) (PVar "rest")) (EMatch (EApp (EApp (EVar "splitCheck") (EVar "pats")) (EVar "rhs")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "stmts") (PVar "leadNames"))) () (EIf (EApp (EVar "isEmpty") (EVar "leadNames")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest"))))) (EBlock (DoLet false false (PVar "rest2") (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EVar "mentions") (EVar "leadNames")) (EApp (EVar "CBlock") (EVar "rest2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest2")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest2"))))))))))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PVar "s") (PVar "rest")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest")))
(DTypeSig false "keepStmt" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))))
(DFunDef false "keepStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PVar "s") (PVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindStmt") (EVar "ps")) (EVar "tick")) (EVar "s"))) (DoExpr (EBinOp "::" (EVar "s") (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "rest"))))))
(DTypeSig false "nextTick" (TyFun (TyCon "Pass") (TyCon "Int")))
(DFunDef false "nextTick" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psTick")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EVar "r")))))
(DTypeSig false "nextOrdinal" (TyFun (TyCon "Pass") (TyCon "Int")))
(DFunDef false "nextOrdinal" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psOrd")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EVar "r")))))
(DTypeSig false "fire" (TyFun (TyCon "Pass") (TyCon "Unit")))
(DFunDef false "fire" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psFired")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1)))))))
(DTypeSig false "adopt" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Unit")))))))
(DFunDef false "adopt" ((PVar "ps") (PVar "tick") (PVar "ord") (PVar "y") (PVar "atom")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EVar "bindName") (EVar "ps")) (EVar "tick")) (EVar "y"))) (DoLet false false (PVar "env") (EFieldAccess (EVar "ps") "psEnv")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "y")) (EApp (EApp (EApp (EVar "Pending") (EVar "ord")) (EVar "tick")) (EVar "atom"))) (EUnOp "!" (EVar "env"))))) (DoExpr (EApp (EApp (EApp (EVar "watchName") (EVar "ps")) (EVar "ord")) (EVar "y"))) (DoExpr (EApp (EApp (EVar "forEach") (EApp (EApp (EVar "watchName") (EVar "ps")) (EVar "ord"))) (EApp (EVar "atomNames") (EVar "atom"))))))
(DTypeSig false "watchName" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "watchName" ((PVar "ps") (PVar "ord") (PVar "n")) (EBlock (DoLet false false (PVar "w") (EFieldAccess (EVar "ps") "psWatch")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "w")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "ord") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EUnOp "!" (EVar "w")))))) (EUnOp "!" (EVar "w")))))))
(DTypeSig false "bindName" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "bindName" ((PVar "ps") (PVar "tick") (PVar "n")) (EBlock (DoLet false false (PVar "b") (EFieldAccess (EVar "ps") "psBound")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "tick")) (EUnOp "!" (EVar "b")))))))
(DTypeSig false "bindStmt" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyCon "Unit")))))
(DFunDef false "bindStmt" ((PVar "ps") (PVar "tick") (PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EApp (EVar "forEach") (EApp (EApp (EVar "bindName") (EVar "ps")) (EVar "tick"))) (EApp (EVar "patBinders") (EVar "pat"))))
(DFunDef false "bindStmt" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "forEach" (TyFun (TyFun (TyVar "a") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "forEach" (PWild (PList)) (ELit LUnit))
(DFunDef false "forEach" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EBlock (DoExpr (EApp (EVar "f") (EVar "x"))) (DoExpr (EApp (EApp (EVar "forEach") (EVar "f")) (EVar "xs")))))
(DTypeSig false "refuse" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "refuse" ((PVar "ps") (PVar "ord")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psRefused")) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EUnOp "!" (EVar "r")) (ELit (LInt 0))) (EBinOp "<" (EVar "ord") (EUnOp "!" (EVar "r")))) (EApp (EApp (EVar "setRef") (EVar "r")) (EVar "ord")) (ELit LUnit)))))
(DTypeSig false "applyStmts" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "applyStmts" ((PVar "ps") (PVar "stmts")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (ELit (LInt 0))) (EVar "stmts") (EMatch (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EVar "applyRead") (EVar "ps"))) (EVar "omEmpty")) (EApp (EVar "CBlock") (EVar "stmts"))) (arm (PCon "CBlock" (PVar "out")) () (EVar "out")) (arm PWild () (EVar "stmts")))))
(DTypeSig false "applyStmt" (TyFun (TyCon "Pass") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "applyStmt" ((PVar "ps") (PVar "s")) (EMatch (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EListLit (EVar "s"))) (arm (PCons (PVar "s2") PWild) () (EVar "s2")) (arm (PList) () (EVar "s"))))
(DTypeSig false "applyRead" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "applyRead" ((PVar "ps") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "v") PWild))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "v")) (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "p")) () (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "v")) (EVar "scope")) (EApp (EApp (EApp (EVar "reboundSince") (EVar "ps")) (EVar "v")) (EFieldAccess (EVar "p") "atTick"))) (EVar "e") (EIf (EApp (EApp (EApp (EApp (EVar "capturing") (EVar "ps")) (EVar "scope")) (EFieldAccess (EVar "p") "atAtom")) (EFieldAccess (EVar "p") "atTick")) (EBlock (DoExpr (EApp (EApp (EVar "refuse") (EVar "ps")) (EFieldAccess (EVar "p") "atOrd"))) (DoExpr (EVar "e"))) (EFieldAccess (EVar "p") "atAtom"))))))
(DFunDef false "applyRead" ((PVar "ps") PWild (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EBlock (DoExpr (EApp (EApp (EVar "forEach") (EApp (EVar "noteAssign") (EVar "ps"))) (EVar "stmts"))) (DoExpr (EVar "e"))))
(DFunDef false "applyRead" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "noteAssign" (TyFun (TyCon "Pass") (TyFun (TyCon "CStmt") (TyCon "Unit"))))
(DFunDef false "noteAssign" ((PVar "ps") (PCon "CSAssign" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "ps") "psWatch"))) (arm (PCon "Some" (PVar "ords")) () (EApp (EApp (EVar "forEach") (EApp (EVar "refuse") (EVar "ps"))) (EVar "ords"))) (arm (PCon "None") () (ELit LUnit))))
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
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "n") PWild))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "y")) (EVar "scope")))) (EIf (EApp (EApp (EVar "capturedIn") (EVar "scope")) (EVar "atom")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EVar "atom")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") PWild (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EIf (EApp (EApp (EVar "any") (EApp (EVar "assignsTo") (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom"))))) (EVar "stmts")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "replaceRead" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "capturedIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "capturedIn" ((PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))
(DFunDef false "capturedIn" (PWild PWild) (EVar "False"))
(DTypeSig false "atomNames" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "atomNames" ((PCon "CVar" (PVar "x") PWild)) (EListLit (EVar "x")))
(DFunDef false "atomNames" (PWild) (EListLit))
(DTypeSig false "block" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "block" ((PVar "blocked") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "blocked")) (EVar "True"))) (DoExpr (EVar "x"))))
(DTypeSig false "assignsTo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "assignsTo" ((PVar "names") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "assignsTo" (PWild PWild) (EVar "False"))
(DTypeSig false "splitTuple" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "splitTuple" ((PVar "pats") (PVar "rhs") (PVar "continuation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitCheck") (EVar "pats")) (EVar "rhs"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "stmts") (PVar "leadNames")) () (EIf (EApp (EApp (EVar "mentions") (EVar "leadNames")) (EVar "continuation")) (EVar "None") (EApp (EVar "Some") (EVar "stmts"))))))))
(DTypeSig false "splitCheck" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "splitCheck" ((PVar "pats") (PVar "rhs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tupleParts") (EVar "rhs"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "lead") (PVar "parts")) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "parts")) (EApp (EVar "length") (EVar "pats"))) (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts"))) (EApp (EVar "Some") (ETuple (EBinOp "++" (EVar "lead") (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "parts"))) (EApp (EApp (EVar "flatMap") (EVar "leadBinders")) (EVar "lead")))) (EVar "None")))))))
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
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" false) (mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CHead" true) (mem "CProgram" false) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "litRuntimeType" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "patBinders" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false) (mem "rewriteProgram" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "get" false) (mem "group" false) (mem "sort" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "binderRowIn" false))))
(DTypeSig false "maxRounds" (TyCon "Int"))
(DFunDef false "maxRounds" () (ELit (LInt 4)))
(DData Public "SimplifyFacts" () ((variant "SimplifyFacts" (ConNamed (field "binders" (TyApp (TyCon "Option") (TyCon "BinderTypeTable"))) (field "ctors" (TyCon "ConstructorFacts"))))) ())
(DTypeSig true "simplifyProgram" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "simplifyProgram" ((PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "SimplifyFacts") (EVar "table")) (EApp (EVar "planConstructors") (EVar "prog")))) (DoExpr (EApp (EApp (EApp (EVar "settle") (ELam ((PVar "fires")) (EApp (EVar "rewriteProgram") (EApp (EApp (EVar "step") (EVar "facts")) (EVar "fires"))))) (EVar "maxRounds")) (EVar "prog")))))
(DTypeSig true "simplifyExpr" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "simplifyExpr" ((PVar "facts") (PVar "e")) (EApp (EApp (EApp (EVar "settle") (ELam ((PVar "fires")) (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "step") (EVar "facts")) (EVar "fires"))))) (EVar "maxRounds")) (EVar "e")))
(DTypeSig false "settle" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "settle" ((PVar "rewrite") (PVar "rounds") (PVar "x")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EVar "x") (EBlock (DoLet false false (PVar "fires") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "out") (EApp (EApp (EVar "rewrite") (EVar "fires")) (EVar "x"))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "fires")) (ELit (LInt 0))) (EVar "out") (EApp (EApp (EApp (EVar "settle") (EVar "rewrite")) (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "out")))))))
(DTypeSig false "fired" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "fired" ((PVar "fires") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))
(DTypeSig false "step" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "step" (PWild (PVar "fires") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EMatch (EApp (EVar "knownBool") (EVar "cond")) (arm (PCon "Some" (PVar "taken")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EIf (EVar "taken") (EVar "yes") (EVar "no")))) (arm PWild () (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DFunDef false "step" (PWild (PVar "fires") (PAs "e" (PCon "CBinPrim" (PVar "op") (PCon "CLit" (PCon "LInt" (PVar "a"))) (PCon "CLit" (PCon "LInt" (PVar "b"))) (PLit (LString "Int")) PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "answer")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "answer")))))) (EApp (EApp (EApp (EVar "compareInts") (EVar "op")) (EVar "a")) (EVar "b")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PAs "e" (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "atomFor") (EFieldAccess (EVar "facts") "binders")) (EVar "bid")) (EVar "rhs"))) (ELam ((PVar "atom")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "substitute") (EVar "y")) (EVar "atom")) (EVar "body"))) (ELam ((PVar "body2")) (EApp (EVar "Some") (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "body2")))))))))
(DFunDef false "step" (PWild (PVar "fires") (PAs "e" (PCon "CLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "stmts")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CBlock") (EBinOp "++" (EVar "stmts") (EListLit (EApp (EVar "CSExpr") (EVar "body")))))))) (EApp (EApp (EApp (EVar "splitTuple") (EVar "pats")) (EVar "rhs")) (EVar "body")))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "stepStmts") (EFieldAccess (EVar "facts") "binders")) (EVar "fires")) (EVar "stmts"))))
(DFunDef false "step" ((PVar "facts") (PVar "fires") (PAs "e" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EMatch (EApp (EApp (EApp (EApp (EVar "knownDecision") (EVar "facts")) (EVar "scrut")) (EVar "arms")) (EVar "tree")) (arm (PCon "Some" (PVar "known")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "known"))) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "out")))) (EApp (EApp (EApp (EApp (EVar "caseOfCase") (EVar "facts")) (EVar "arms")) (EVar "tree")) (EVar "scrut")))))))
(DFunDef false "step" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "knownBool" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "knownBool" ((PCon "CLit" (PCon "LBool" (PVar "b")))) (EApp (EVar "Some") (EVar "b")))
(DFunDef false "knownBool" ((PCon "CVar" (PLit (LString "True")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "True")))
(DFunDef false "knownBool" ((PCon "CVar" (PLit (LString "False")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "False")))
(DFunDef false "knownBool" (PWild) (EVar "None"))
(DTypeSig false "knownDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "knownDecision" ((PVar "facts") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "picked")) (EApp (EVar "snd") (EVar "picked")))) (EApp (EApp (EApp (EApp (EVar "knownArm") (EVar "facts")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))))
(DTypeSig false "knownArm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "CExpr"))))))))
(DFunDef false "knownArm" ((PVar "facts") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "knownCtor") (EVar "facts")) (EVar "scrut"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "ctor") (PVar "args")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectedLeaf") (EVar "ctor")) (EVar "tree"))) (ELam ((PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (ELam ((PVar "arm")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fieldsBlock") (EVar "ctor")) (EVar "args")) (EVar "arm"))) (ELam ((PVar "out")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "out"))))))))))))))
(DTypeSig false "knownCtor" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "CExpr")))))))
(DFunDef false "knownCtor" ((PVar "facts") (PCon "CVar" (PVar "c") PWild)) (EMatch (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (arm (PCon "Some" (PLit (LInt 0))) () (EApp (EVar "Some") (ETuple (EVar "c") (EListLit)))) (arm PWild () (EVar "None"))))
(DFunDef false "knownCtor" ((PVar "facts") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "args")))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "args")))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "args"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))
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
(DFunDef false "fieldsBlock" ((PVar "ctor") (PVar "args") (PCon "CArm" (PCon "PCon" (PVar "c") (PVar "pats")) (PList) (PVar "body"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "ctor")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "pats")) (EApp (EMethodRef "length") (EVar "args")))) (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "args"))) (EApp (EVar "Some") (EApp (EVar "CBlock") (EBinOp "++" (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "args")) (EListLit (EApp (EVar "CSExpr") (EVar "body")))))) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "fieldsBlock" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "caseOfCase" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr")))))))
(DFunDef false "caseOfCase" ((PVar "facts") (PVar "arms") (PVar "tree") (PVar "scrut")) (ELetGroup ((lgb "pushedRoot" (clause ((PVar "e")) (EIf (EApp (EVar "resultForm") (EVar "e")) (EApp (EApp (EVar "pushed") (EListLit)) (EVar "e")) (EVar "None")))) (lgb "pushed" (clause ((PVar "bound") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "yes"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "yes2") (PVar "picksYes")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "no"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "no2") (PVar "picksNo")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EVar "yes2")) (EVar "no2")) (EBinOp "++" (EVar "picksYes") (EVar "picksNo"))))))))))))) (clause ((PVar "bound") (PCon "CDecision" (PVar "s") (PVar "inner") (PVar "t"))) (ELet false (PVar "armBound") (EBinOp "++" (EVar "bound") (EApp (EApp (EDictApp "flatMap") (EVar "armBinders")) (EVar "inner"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EApp (EApp (EMethodRef "map") (EApp (EVar "pushedArm") (EVar "armBound"))) (EVar "inner")))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "inner2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CDecision") (EVar "s")) (EVar "inner2")) (EVar "t")) (EVar "picked"))))))))) (clause ((PVar "bound") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PVar "result")) (PVar "revLead")) () (EApp (EApp (EApp (EVar "pushedBlock") (EVar "bound")) (EApp (EVar "reverseL") (EVar "revLead"))) (EVar "result"))) (arm PWild () (EVar "None")))) (clause ((PVar "bound") (PVar "leaf")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "knownArm") (EVar "facts")) (EVar "leaf")) (EVar "arms")) (EVar "tree"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "i") (PVar "out")) () (EIf (EApp (EApp (EVar "captures") (EVar "bound")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms"))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "out") (EListLit (EVar "i"))))))))))) (lgb "pushedBlock" (clause ((PVar "bound") (PVar "lead") (PVar "result")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EBinOp "++" (EVar "bound") (EApp (EApp (EDictApp "flatMap") (EVar "leadBinders")) (EVar "lead")))) (EVar "result"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "result2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EVar "CBlock") (EBinOp "++" (EVar "lead") (EListLit (EApp (EVar "CSExpr") (EVar "result2"))))) (EVar "picked"))))))))) (lgb "pushedArm" (clause ((PVar "bound") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pushed") (EVar "bound")) (EVar "body"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "body2") (PVar "picked")) () (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EVar "body2")) (EVar "picked")))))))) (clause (PWild (PVar "alt")) (EApp (EVar "Some") (ETuple (EVar "alt") (EListLit)))))) (EApp (EVar "withoutCopies") (EApp (EVar "pushedRoot") (EVar "scrut")))))
(DTypeSig false "resultForm" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "resultForm" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "resultForm" ((PCon "CBlock" PWild)) (EVar "True"))
(DFunDef false "resultForm" (PWild) (EVar "False"))
(DTypeSig false "collect" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Int"))))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "collect" ((PList)) (EApp (EVar "Some") (ETuple (EListLit) (EListLit))))
(DFunDef false "collect" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EVar "x")) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "a") (PVar "picksHere")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collect") (EVar "xs"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "rest") (PVar "picksRest")) () (EApp (EVar "Some") (ETuple (EBinOp "::" (EVar "a") (EVar "rest")) (EBinOp "++" (EVar "picksHere") (EVar "picksRest")))))))))))))
(DTypeSig false "armBinders" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armBinders" ((PCon "CArm" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EDictApp "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DFunDef false "armBinders" ((PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EDictApp "flatMap") (EVar "guardBinders")) (EVar "guards"))))
(DTypeSig false "guardBinders" (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardBinders" ((PCon "CGBind" (PVar "pat") PWild)) (EApp (EVar "patBinders") (EVar "pat")))
(DFunDef false "guardBinders" ((PCon "CGBool" PWild)) (EListLit))
(DTypeSig false "captures" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "captures" ((PVar "bound") (PCon "Some" (PCon "CArm" PWild PWild (PVar "body")))) (EApp (EApp (EVar "mentions") (EVar "bound")) (EVar "body")))
(DFunDef false "captures" (PWild PWild) (EVar "True"))
(DTypeSig false "withoutCopies" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "withoutCopies" ((PCon "Some" (PTuple (PVar "out") (PVar "picked")))) (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "same")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "same")) (ELit (LInt 1))))) (EApp (EVar "group") (EApp (EVar "sort") (EVar "picked")))) (EApp (EVar "Some") (EVar "out")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "withoutCopies" (PWild) (EVar "None"))
(DTypeSig false "compareInts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "compareInts" ((PLit (LString "==")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "/=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "/=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "stepStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "stepStmts" ((PVar "table") (PVar "fires") (PVar "stmts")) (ELetGroup ((lgb "attempt" (clause ((PVar "kept")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "count") (PVar "refused")) (EApp (EApp (EApp (EVar "runPass") (EVar "table")) (EVar "kept")) (EVar "stmts"))) (DoExpr (EIf (EBinOp "<" (EVar "refused") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (EDictApp "count")))) (DoExpr (EVar "out"))) (EApp (EVar "attempt") (EBinOp "::" (EVar "refused") (EVar "kept"))))))))) (EApp (EVar "attempt") (EListLit))))
(DData Private "Pending" () ((variant "Pending" (ConNamed (field "atOrd" (TyCon "Int")) (field "atTick" (TyCon "Int")) (field "atAtom" (TyCon "CExpr"))))) ())
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "psEnv" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Pending")))) (field "psBound" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "psWatch" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "psTick" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psOrd" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psFired" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "psRefused" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DTypeSig false "newPass" (TyFun (TyCon "Unit") (TyCon "Pass")))
(DFunDef false "newPass" (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Pass") (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EUnOp "-" (ELit (LInt 1))))))
(DTypeSig false "runPass" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "runPass" ((PVar "table") (PVar "kept") (PVar "stmts")) (EBlock (DoLet false false (PVar "ps") (EApp (EVar "newPass") (ELit LUnit))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "stmts"))) (DoExpr (ETuple (EVar "out") (EUnOp "!" (EFieldAccess (EVar "ps") "psFired")) (EUnOp "!" (EFieldAccess (EVar "ps") "psRefused"))))))
(DTypeSig false "passStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "passStmts" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "passStmts" ((PVar "table") (PVar "kept") (PVar "ps") (PCons (PVar "s0") (PVar "rest"))) (EBlock (DoLet false false (PVar "tick") (EApp (EVar "nextTick") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "passStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EApp (EApp (EVar "applyStmt") (EVar "ps")) (EVar "s0"))) (EVar "rest")))))
(DTypeSig false "passStmt" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs"))) (PAs "rest" (PCons PWild PWild))) (EMatch (EApp (EApp (EApp (EVar "atomFor") (EVar "table")) (EVar "bid")) (EVar "rhs")) (arm (PCon "Some" (PVar "atom")) () (EBlock (DoLet false false (PVar "ord") (EApp (EVar "nextOrdinal") (EVar "ps"))) (DoExpr (EIf (EApp (EApp (EDictApp "elem") (EVar "ord")) (EVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "adopt") (EVar "ps")) (EVar "tick")) (EVar "ord")) (EVar "y")) (EVar "atom"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "rest")))))))) (arm PWild () (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PAs "s" (PCon "CSLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs"))) (PVar "rest")) (EMatch (EApp (EApp (EVar "splitCheck") (EVar "pats")) (EVar "rhs")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "stmts") (PVar "leadNames"))) () (EIf (EApp (EMethodRef "isEmpty") (EVar "leadNames")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest"))))) (EBlock (DoLet false false (PVar "rest2") (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EVar "mentions") (EVar "leadNames")) (EApp (EVar "CBlock") (EVar "rest2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest2")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EBinOp "++" (EVar "stmts") (EVar "rest2"))))))))))))
(DFunDef false "passStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PVar "s") (PVar "rest")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepStmt") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "tick")) (EVar "s")) (EVar "rest")))
(DTypeSig false "keepStmt" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))))))
(DFunDef false "keepStmt" ((PVar "table") (PVar "kept") (PVar "ps") (PVar "tick") (PVar "s") (PVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindStmt") (EVar "ps")) (EVar "tick")) (EVar "s"))) (DoExpr (EBinOp "::" (EVar "s") (EApp (EApp (EApp (EApp (EVar "passStmts") (EVar "table")) (EVar "kept")) (EVar "ps")) (EVar "rest"))))))
(DTypeSig false "nextTick" (TyFun (TyCon "Pass") (TyCon "Int")))
(DFunDef false "nextTick" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psTick")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EVar "r")))))
(DTypeSig false "nextOrdinal" (TyFun (TyCon "Pass") (TyCon "Int")))
(DFunDef false "nextOrdinal" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psOrd")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EVar "r")))))
(DTypeSig false "fire" (TyFun (TyCon "Pass") (TyCon "Unit")))
(DFunDef false "fire" ((PVar "ps")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psFired")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "r")) (EBinOp "+" (EUnOp "!" (EVar "r")) (ELit (LInt 1)))))))
(DTypeSig false "adopt" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Unit")))))))
(DFunDef false "adopt" ((PVar "ps") (PVar "tick") (PVar "ord") (PVar "y") (PVar "atom")) (EBlock (DoExpr (EApp (EVar "fire") (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EVar "bindName") (EVar "ps")) (EVar "tick")) (EVar "y"))) (DoLet false false (PVar "env") (EFieldAccess (EVar "ps") "psEnv")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "y")) (EApp (EApp (EApp (EVar "Pending") (EVar "ord")) (EVar "tick")) (EVar "atom"))) (EUnOp "!" (EVar "env"))))) (DoExpr (EApp (EApp (EApp (EVar "watchName") (EVar "ps")) (EVar "ord")) (EVar "y"))) (DoExpr (EApp (EApp (EVar "forEach") (EApp (EApp (EVar "watchName") (EVar "ps")) (EVar "ord"))) (EApp (EVar "atomNames") (EVar "atom"))))))
(DTypeSig false "watchName" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "watchName" ((PVar "ps") (PVar "ord") (PVar "n")) (EBlock (DoLet false false (PVar "w") (EFieldAccess (EVar "ps") "psWatch")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "w")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "ord") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EUnOp "!" (EVar "w")))))) (EUnOp "!" (EVar "w")))))))
(DTypeSig false "bindName" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "bindName" ((PVar "ps") (PVar "tick") (PVar "n")) (EBlock (DoLet false false (PVar "b") (EFieldAccess (EVar "ps") "psBound")) (DoExpr (EApp (EApp (EVar "setRef") (EVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "tick")) (EUnOp "!" (EVar "b")))))))
(DTypeSig false "bindStmt" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyFun (TyCon "CStmt") (TyCon "Unit")))))
(DFunDef false "bindStmt" ((PVar "ps") (PVar "tick") (PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EApp (EVar "forEach") (EApp (EApp (EVar "bindName") (EVar "ps")) (EVar "tick"))) (EApp (EVar "patBinders") (EVar "pat"))))
(DFunDef false "bindStmt" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "forEach" (TyFun (TyFun (TyVar "a") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "forEach" (PWild (PList)) (ELit LUnit))
(DFunDef false "forEach" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EBlock (DoExpr (EApp (EVar "f") (EVar "x"))) (DoExpr (EApp (EApp (EVar "forEach") (EVar "f")) (EVar "xs")))))
(DTypeSig false "refuse" (TyFun (TyCon "Pass") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "refuse" ((PVar "ps") (PVar "ord")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "ps") "psRefused")) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EUnOp "!" (EVar "r")) (ELit (LInt 0))) (EBinOp "<" (EVar "ord") (EUnOp "!" (EVar "r")))) (EApp (EApp (EVar "setRef") (EVar "r")) (EVar "ord")) (ELit LUnit)))))
(DTypeSig false "applyStmts" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "applyStmts" ((PVar "ps") (PVar "stmts")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (ELit (LInt 0))) (EVar "stmts") (EMatch (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EVar "applyRead") (EVar "ps"))) (EVar "omEmpty")) (EApp (EVar "CBlock") (EVar "stmts"))) (arm (PCon "CBlock" (PVar "out")) () (EVar "out")) (arm PWild () (EVar "stmts")))))
(DTypeSig false "applyStmt" (TyFun (TyCon "Pass") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "applyStmt" ((PVar "ps") (PVar "s")) (EMatch (EApp (EApp (EVar "applyStmts") (EVar "ps")) (EListLit (EVar "s"))) (arm (PCons (PVar "s2") PWild) () (EVar "s2")) (arm (PList) () (EVar "s"))))
(DTypeSig false "applyRead" (TyFun (TyCon "Pass") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "applyRead" ((PVar "ps") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "v") PWild))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "v")) (EUnOp "!" (EFieldAccess (EVar "ps") "psEnv"))) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "p")) () (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "v")) (EVar "scope")) (EApp (EApp (EApp (EVar "reboundSince") (EVar "ps")) (EVar "v")) (EFieldAccess (EVar "p") "atTick"))) (EVar "e") (EIf (EApp (EApp (EApp (EApp (EVar "capturing") (EVar "ps")) (EVar "scope")) (EFieldAccess (EVar "p") "atAtom")) (EFieldAccess (EVar "p") "atTick")) (EBlock (DoExpr (EApp (EApp (EVar "refuse") (EVar "ps")) (EFieldAccess (EVar "p") "atOrd"))) (DoExpr (EVar "e"))) (EFieldAccess (EVar "p") "atAtom"))))))
(DFunDef false "applyRead" ((PVar "ps") PWild (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EBlock (DoExpr (EApp (EApp (EVar "forEach") (EApp (EVar "noteAssign") (EVar "ps"))) (EVar "stmts"))) (DoExpr (EVar "e"))))
(DFunDef false "applyRead" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "noteAssign" (TyFun (TyCon "Pass") (TyFun (TyCon "CStmt") (TyCon "Unit"))))
(DFunDef false "noteAssign" ((PVar "ps") (PCon "CSAssign" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EFieldAccess (EVar "ps") "psWatch"))) (arm (PCon "Some" (PVar "ords")) () (EApp (EApp (EVar "forEach") (EApp (EVar "refuse") (EVar "ps"))) (EVar "ords"))) (arm (PCon "None") () (ELit LUnit))))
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
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "n") PWild))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "y")) (EVar "scope")))) (EIf (EApp (EApp (EVar "capturedIn") (EVar "scope")) (EVar "atom")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EVar "atom")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") PWild (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "assignsTo") (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom"))))) (EVar "stmts")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "replaceRead" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "capturedIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "capturedIn" ((PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))
(DFunDef false "capturedIn" (PWild PWild) (EVar "False"))
(DTypeSig false "atomNames" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "atomNames" ((PCon "CVar" (PVar "x") PWild)) (EListLit (EVar "x")))
(DFunDef false "atomNames" (PWild) (EListLit))
(DTypeSig false "block" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "block" ((PVar "blocked") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "blocked")) (EVar "True"))) (DoExpr (EVar "x"))))
(DTypeSig false "assignsTo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "assignsTo" ((PVar "names") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "assignsTo" (PWild PWild) (EVar "False"))
(DTypeSig false "splitTuple" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "splitTuple" ((PVar "pats") (PVar "rhs") (PVar "continuation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitCheck") (EVar "pats")) (EVar "rhs"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "stmts") (PVar "leadNames")) () (EIf (EApp (EApp (EVar "mentions") (EVar "leadNames")) (EVar "continuation")) (EVar "None") (EApp (EVar "Some") (EVar "stmts"))))))))
(DTypeSig false "splitCheck" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "splitCheck" ((PVar "pats") (PVar "rhs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tupleParts") (EVar "rhs"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "lead") (PVar "parts")) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "parts")) (EApp (EMethodRef "length") (EVar "pats"))) (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts"))) (EApp (EVar "Some") (ETuple (EBinOp "++" (EVar "lead") (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "parts"))) (EApp (EApp (EDictApp "flatMap") (EVar "leadBinders")) (EVar "lead")))) (EVar "None")))))))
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
