# META
source_lines=1693
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{
  Addr(..),
  BinderId,
  Loc(..),
  Pat(..),
  Route(..),
  noBinderId,
  noDeclLoc,
}
import ir.core_ir.{
  CallSite(..),
  CArm(..),
  CBind(..),
  CClause(..),
  CExpr(..),
  CGuard(..),
  CHead(..),
  CImplEntry,
  CProgram(..),
  CStmt(..),
  CTBranch(..),
  CTree(..),
  DeclFacts(..),
  FailSite(..),
  LinkedRows(..),
  MethodEvidence(..),
  entryArityKey,
  entryKey,
  entryMethod,
  entryParts,
  givenNames,
  instanceWord,
  leadingDictParams,
  linkedBody,
  linkedEntryBody,
}
import ir.core_walk.{
  armChildren,
  bindPats,
  clauseBody,
  foldExpr,
  freeNames,
  mapChildren,
  mapOwnedBodies,
  patBinders,
  readsFallthrough,
  renameBinders,
  rewriteExpr,
  rewriteExprScoped,
  stmtBinders,
}
import ir.constructor_facts.{declaredCtorArity, declaredCtorOwner}
import ir.core_opt_held.{
  Held(..),
  Store,
  allocations,
  hasIf,
  holdAll,
  holdParts,
  inlineMarker,
  mentions,
  opened,
  readsBound,
  renamedStmt,
  setAside,
  standsForLarge,
  walkHeld,
  withHeld,
}
import ir.core_opt_wrapper.{forwardsToWorker}
import ir.core_opt_simplify.{
  SimplifyFacts(..),
  coreOtherwise,
  programFacts,
  simpleComponent,
  simplifyExpr,
}
import list.{drop, findMap, get, indexed, last, take, zip}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omKeys, omLookup, omSize
}
import support.content_digest.{sha256Hex}
import support.util.{fallthroughName, lenKey, reverseL, startsWith}
import types.runtime_types.{
  BinderRow(..),
  BinderTypeTable,
  RuntimeType(..),
  binderRowIn,
}
-- Core IR inlining of small functions: a saturated call of a small top-level
-- function, or of a method occurrence whose evidence is a constant `RKey` and
-- supplies no dictionary (the call then names one impl entry), becomes a block
-- that binds each argument, in order, and then runs the callee's body, as GHC's
-- simplifier inlines an unfolding at a call site.
--
-- A callee is a top-level function, or an impl entry that is its method's only
-- entry at its instance (`entryTable`).  A function with several clauses, or a
-- method with one entry per clause, is a callee when its clauses make one
-- decision on one parameter (`mergedClauses`), as GHC matches the equations of
-- a function before it inlines one.  It has at least one
-- parameter, none a dictionary, each a variable or the one constructor of its
-- type applied to variables and wildcards (`admitsParam`).  It is not marked
-- `@noinline`, does not name itself (an entry: its own method at its own
-- instance), binds no dictionary, and has a body of at most `inlineBudget`
-- nodes.  A call is inlined only where `profitable` or, for an impl
-- entry, the P5 trial (`trialled`) says so, and the block it becomes is
-- simplified on the spot; a call met inside a trial's block is judged with the
-- whole block.
--
-- A variable parameter's argument is bound by a `let` that takes the
-- parameter's binder id, so it keeps the parameter's representation.  A
-- constructor parameter's argument is bound to a `$arg` temporary with no binder
-- id, and a decision on the temporary, which cannot fail, binds the fields
-- before the body (`callBlock`).  Every binder the body brings is renamed to a
-- name no other site uses.  So an argument is evaluated exactly once, before the
-- body, in order, and no name changes what it refers to:
-- `renameCapturingLocals` runs first, but it renames only a local binder that
-- spells a top-level binding, an impl method or a name an unfolding head reads,
-- so a local may still spell an extern no unfolding forwards to.  A call whose
-- callee reads a name a binder at the site rebinds is therefore left alone.
--
-- A guard chain that fails reads the fall-through sentinel, which resumes the
-- enclosing function's next clause; at a call site that is the caller's.  So a
-- callee's `| otherwise` arms are taken as decided, and a body that can still
-- fall through is not inlined.

-- The node budget of an inlined body.
export
inlineBudget : Int
inlineBudget = 48

-- The node budget of a body P6 inlines at every call.
export
smallBodyBudget : Int
smallBodyBudget = 16

-- Which calls the pass takes: those that pay by P1 to P5, those and every call
-- of a small body (P6), or those and every call through a function wrapper (P9,
-- P10).
public export data InlineReach =
  | PayingCalls
  | EverySmallCall
  | ThroughWrappers
  deriving (Eq, Debug)

-- How many inlinings may nest inside one inlined body.
export
inlineDepth : Int
inlineDepth = 6

-- How many inlinings one call site outside every inlined body may open in all,
-- so a chain of small functions that each call the next several times cannot
-- grow the program exponentially.
export
inlineSiteBudget : Int
inlineSiteBudget = 64

-- A function the pass may inline: its body with the `| otherwise` arms decided
-- (`skipOtherwise`).  [free] holds the names the body reads that its own binders
-- do not bind, parameters excepted; [branches] and [fallsThrough] say whether
-- the body has an `if` and reads the fall-through sentinel; [entry] says the
-- callee is an impl entry, the one kind P5 tries; [raises] says the body can
-- abort at a place that names no source location (`raisesUnsited`).  [forwards]
-- says the body is a wrapper's (`core_opt_wrapper.forwardsToWorker`), and
-- [unwraps] that it is a call of a field of a constructor parameter on atoms.
data Callee = Callee {
  ceParams : List Pat,
  ceBody : CExpr,
  ceSize : Int,
  ceFree : List String,
  ceSigned : Option RuntimeType,
  ceBranches : Bool,
  ceFallsThrough : Bool,
  ceEntry : Bool,
  ceRaises : Bool,
  ceForwards : Bool,
  ceUnwraps : Bool,
}

-- What the pass reads at every site.  [round], [fresh], which numbers the
-- inlinings of the owner being rewritten, and [tag], a digest of that owner's
-- word, give each inlining's binders their own suffix (`ownedBody`); [trial] is set while a
-- P5 trial builds its block, and a call nested in that block is then inlined
-- without being judged on its own, since the trial judges the whole.  Inside a
-- trial, [path] keys the body being walked and [ordinal] counts the calls met
-- in it, so each nested call has a key that names the same call in every run of
-- the trial; [refused] holds the keys a run refuses (`trialCall`).
data Inliner = Inliner {
  inReach : InlineReach,
  inCallees : OrdMap Callee,
  inDictCallees : OrdMap (Int, Callee),
  inEntries : OrdMap Callee,
  inFacts : SimplifyFacts,
  -- the binder table, the rows of the units before this one, and the callees
  -- already read from those rows (`foreignFunction`)
  inTable : Option BinderTypeTable,
  inLinked : LinkedRows,
  inForeign : Ref (OrdMap (Option Callee)),
  inForeignDict : Ref (OrdMap (Option (Int, Callee))),
  inForeignEntries : Ref (OrdMap (Option Callee)),
  inRound : String,
  inFresh : Ref Int,
  inOwner : Ref String,
  inTag : Ref String,
  inTrial : Ref Bool,
  inPath : String,
  inOrdinal : Ref Int,
  inRefused : Ref (OrdMap Unit),
}

-- Inline the profitable calls of [prog].  [noInline] names the top-level
-- functions a `@noinline` attribute marks; [table] is the binder table of the
-- program's facts (`pfBinders`).
export
inlineSmallCalls : List String -> Option BinderTypeTable -> CProgram -> CProgram
inlineSmallCalls = inlineCallsFor PayingCalls

-- `inlineSmallCalls` with the calls it takes chosen by [reach].
export
inlineCallsFor : InlineReach ->
  List String ->
  Option BinderTypeTable ->
  CProgram ->
  CProgram
inlineCallsFor = inlineRound ""

-- `inlineCallsFor` for a program an earlier round may have rewritten.  Each
-- round numbers an owner's sites from zero, so no two rounds over one program may
-- share a [round]: a binder one leaves could otherwise capture a name in an
-- argument the other binds.
export
inlineRound : String ->
  InlineReach ->
  List String ->
  Option BinderTypeTable ->
  CProgram ->
  CProgram
inlineRound round reach noInline table (prog@(CProgram _ _ _ _ _ declFacts)) =
  let facts = programFacts table prog
  let inliner = Inliner {
    inReach = reach,
    inCallees = calleeTable noInline table facts prog,
    inDictCallees = dictCalleeTable noInline table facts prog,
    inEntries = entryTable facts prog,
    inFacts = facts,
    inTable = table,
    inLinked = declFacts.factLinked,
    inForeign = Ref omEmpty,
    inForeignDict = Ref omEmpty,
    inForeignEntries = Ref omEmpty,
    inRound = round,
    inFresh = Ref 0,
    inOwner = Ref "",
    inTag = Ref "",
    inTrial = Ref False,
    inPath = "",
    inOrdinal = Ref 0,
    inRefused = Ref omEmpty,
  }
  let spent = Ref 0
  mapOwnedBodies (ownedBody inliner spent) prog

-- [body], one of [owner]'s, with its paying calls inlined.  An inlining is
-- numbered within its owner and named with a digest of the owner's word: a
-- number counted over the program would give every later function's binders
-- another name when an earlier function gains a call, and a static-argument copy
-- is named from the binders of the lambda it is made for
-- (`core_opt_static_args.siteKey`).  The digest keeps a name from meeting another
-- owner's, which `core_opt_lift` needs of a local function it lifts.
ownedBody : Inliner -> Ref Int -> String -> OrdMap Unit -> CExpr -> CExpr
ownedBody inliner spent owner scope body =
  enterOwner inliner owner
  withHeld inliner.inFacts.store body (_ =>
    rewriteExprScoped (visitSite inliner spent) scope body)

enterOwner : Inliner -> String -> Unit
enterOwner inliner owner
  | !inliner.inOwner == owner = ()
  | otherwise = startOwner inliner owner

startOwner : Inliner -> String -> Unit
startOwner inliner owner =
  inliner.inOwner := owner
  inliner.inTag := ""
  inliner.inFresh := 0

-- The digest of the owner's word, taken at the owner's first inlining: most
-- owners have none.
ownerTag : Inliner -> String
ownerTag inliner
  | !inliner.inTag /= "" = !inliner.inTag
  | otherwise =
    let tag = "$\{stringSlice 0 12 (sha256Hex !inliner.inOwner)}"
    inliner.inTag := tag
    tag

-- ── profitability ─────────────────────────────────────────────────────────

-- Where a call sits: taken apart by a tuple `let` of that size, the scrutinee of a
-- decision on these arms and tree, or anywhere else.
data Site = SiteTuple Int | SiteScrutinee (List CArm) CTree | SitePlain

-- Whether a call of [callee] on [args] pays for its body, at parity with the LLVM
-- emitter's own inlining.  [site] says where the call sits.
-- - P1: the callee is declared with a `U32` or `I32` result, which then stays in
--   a register;
-- - P2: the call is taken apart by a tuple `let` and the body builds a tuple of
--   that size, so `simplify` binds the components without building the tuple;
-- - P3: the body branches, and a literal argument lets `simplifyExpr` decide
--   every branch, as a guard refusing a negative literal amount does;
-- - P4: the call is the scrutinee of a decision and `simplify` then selects the
--   arm, so the constructor the body builds is never allocated;
-- - P5 (`trialled`, at any site): the block the call expands to, with its own
--   calls inlined and then simplified, allocates fewer closures and constructor
--   cells than the call's arguments and body did;
-- - P6 (`EverySmallCall` only): the body has at most `smallBodyBudget` nodes.
--   The LLVM emitter's output is inlined again by clang, so there P1 to P5 are
--   the calls only this pass can settle; bytecode runs as emitted, and a call
--   it keeps costs a frame every time it runs;
-- - P7: an argument is a lambda the body passes to another call, itself or
--   inside a lambda it passes, so a loop it reaches can be copied for it
--   (`specializeStaticArgs`), as GHC's inliner favours a lambda argument.  A
--   body that only calls the lambda gains one indirect call, which clang's
--   inlining can take as well.  An impl entry has to pass the lambda on when it
--   is called: one that returns a closure over it, as a state monad's bind does,
--   is judged by P5, whose block has the calls in that closure inlined;
-- - P8: the call has a source location and the body can abort at a place that has
--   none, as a library function's `panic` does.  The copy takes the call's
--   location (`inheritCalls`), so the message names the call at no cost to a run
--   that does not fail;
-- - P9 (`ThroughWrappers` only): the callee is a wrapper
--   (`core_opt_wrapper.splitWrappedFunctions`), so the block builds the closure
--   and the cell the call did, and where the value is taken apart at the site
--   `simplify` leaves a call of the worker in their place;
-- - P10 (`ThroughWrappers` only): the callee takes a constructor parameter apart
--   and its body calls a field of it, as a function that runs a wrapped function
--   does.  The block is a decision on the argument and that call, so a wrapper
--   built at the site meets it; clang inlines such a callee only inside its own
--   module.
profitable : Inliner ->
  OrdMap Unit ->
  Site ->
  CallSite ->
  Callee ->
  List CExpr ->
  Bool
profitable inliner scope site call callee args =
  callee.ceRaises && isSited call
    || returnsRaw32 callee
    || isTupleSite site callee
    || settledByLiterals inliner.inFacts scope callee args
    || settlesDecision inliner.inFacts scope site callee args
    || inliner.inReach == EverySmallCall && callee.ceSize <= smallBodyBudget
    || passesLambda inliner.inFacts callee args
    || inliner.inReach == ThroughWrappers
      && (callee.ceForwards || callee.ceUnwraps)

export
isSited : CallSite -> Bool
isSited (CallSite _ _ loc) = not (unsited loc)

unsited : Loc -> Bool
unsited (Loc file _ _ _ _) = file == ""

-- [body] runs, in its own activation, an abort or a division that names no
-- source location.
export
raisesUnsited : CExpr -> Bool
raisesUnsited (CLam _ _) = False
raisesUnsited (CApp (CVar name _) args (CallSite _ _ loc)) =
  unsited loc && elem name abortingExterns || any raisesUnsited args
raisesUnsited (CBinPrim op l r tag loc) =
  unsited loc && elem op ["/", "%"] && tag /= "Float" && not (isLiteral r)
    || raisesUnsited l
    || raisesUnsited r
raisesUnsited e = match coreChildren e
  Some kids => any raisesUnsited kids
  None => False

-- The externs a library body stops the program with.
export
abortingExterns : List String
abortingExterns =
  ["panic", "indexError", "indexErrorAt", "sliceError", "stringSliceBytes"]

passesLambda : SimplifyFacts -> Callee -> List CExpr -> Bool
passesLambda facts callee args =
  let passes = if callee.ceEntry then passesNow facts else passesOn
  any
    (pair => match pair
      (PVar v _ _, CLam _ _) => passes v callee.ceBody
      _ => False)
    (zip callee.ceParams args)

-- [v] is an argument of a call that [body] makes in its own activation, or is
-- read in a lambda that is an argument of a function so called.
passesNow : SimplifyFacts -> String -> CExpr -> Bool
passesNow _ _ (CLam _ _) = False
passesNow facts v e =
  not (buildsConstructor facts e) && passedHere v e
    || (match coreChildren e
      Some kids => any (passesNow facts v) kids
      None => False)

-- [v] is an argument of a call in [body], or is read in a lambda that is.
passesOn : String -> CExpr -> Bool
passesOn v body = foldExpr (acc e => acc || passedHere v e) False body

passedHere : String -> CExpr -> Bool
passedHere v (CApp _ args _) =
  any (arg => namesVariable v arg || lambdaReads v arg) args
passedHere _ _ = False

lambdaReads : String -> CExpr -> Bool
lambdaReads v (CLam _ body) =
  foldExpr (acc e => acc || namesVariable v e) False body
lambdaReads _ _ = False

namesVariable : String -> CExpr -> Bool
namesVariable v (CVar x _) = x == v
namesVariable _ _ = False

isTupleSite : Site -> Callee -> Bool
isTupleSite (SiteTuple n) callee = tupleArity callee.ceBody == Some n
isTupleSite _ _ = False

-- The decision the call scrutinizes no longer tests it once the body is bound to
-- the arguments and simplified.  The trial is run only for a body that branches
-- or is itself a constructor, the two shapes that can hand a constructor over.
settlesDecision : SimplifyFacts ->
  OrdMap Unit ->
  Site ->
  Callee ->
  List CExpr ->
  Bool
settlesDecision facts scope (SiteScrutinee arms tree) callee args =
  (callee.ceBranches || buildsConstructor facts callee.ceBody)
    && outerGone
      arms
      tree
      (simplifyExpr
        facts
        scope
        (CDecision (trialBlock callee args) arms (markFails tree)))
settlesDecision _ _ _ _ _ = False

-- The outer decision no longer tests the call's result.  Its tree is marked in
-- the trial (every failure leaf names `markLoc`), so a mark left in a decision of
-- the result is the outer decision itself, not a decision the callee brought.  A
-- tree with no failure leaf has no mark to leave, and the arm count stands in.
outerGone : List CArm -> CTree -> CExpr -> Bool
outerGone arms tree result =
  if treeMarked (markFails tree) then
    not (foldExpr (acc n => acc || carriesMark n) False result)
  else match result
    CDecision _ arms2 _ => length arms2 /= length arms
    _ => True

carriesMark : CExpr -> Bool
carriesMark (CDecision _ _ tree) = treeMarked tree
carriesMark _ = False

markLoc : Loc
markLoc = Loc "$inl-outer" 0 0 0 0

markFails : CTree -> CTree
markFails = mapFails (_ => NoArm markLoc)

-- [tree] with [f] applied to every failure leaf.
mapFails : (FailSite -> FailSite) -> CTree -> CTree
mapFails f (CTFail site) = CTFail (f site)
mapFails f (CTGuard i t) = CTGuard i (mapFails f t)
mapFails f (CTSwitch branches dflt) =
  CTSwitch (map (mapBranchFails f) branches) (mapFails f dflt)
mapFails f (CTDrop t) = CTDrop (mapFails f t)
mapFails _ (t@(CTLeaf _)) = t

mapBranchFails : (FailSite -> FailSite) -> CTBranch -> CTBranch
mapBranchFails f (CTBranch h t) = CTBranch h (mapFails f t)

-- Every failure leaf of [tree], branches first and the default last.
treeFails : CTree -> List FailSite
treeFails (CTFail site) = [site]
treeFails (CTGuard _ t) = treeFails t
treeFails (CTSwitch branches dflt) =
  flatMap branchFails branches ++ treeFails dflt
treeFails (CTDrop t) = treeFails t
treeFails (CTLeaf _) = []

branchFails : CTBranch -> List FailSite
branchFails (CTBranch _ t) = treeFails t

treeMarked : CTree -> Bool
treeMarked tree = any isMark (treeFails tree)

isMark : FailSite -> Bool
isMark (NoArm l) = l == markLoc
isMark _ = False

buildsConstructor : SimplifyFacts -> CExpr -> Bool
buildsConstructor facts (CVar c _) = isSome (declaredCtorArity facts.ctors c)
buildsConstructor facts (CApp (CVar c _) _ _) =
  isSome (declaredCtorArity facts.ctors c)
buildsConstructor _ _ = False

returnsRaw32 : Callee -> Bool
returnsRaw32 callee = match callee.ceSigned
  Some RTU32 => True
  Some RTI32 => True
  _ => False

-- The size of the tuple a body ends in.
tupleArity : CExpr -> Option Int
tupleArity (CTuple es) = Some (length es)
tupleArity (CBlock stmts) = match last stmts
  Some (CSExpr (CTuple es)) => Some (length es)
  _ => None
tupleArity _ = None

-- The callee's body, bound to [args], has no `if` left once simplified.  The trial
-- block is examined only, so its binders take one fixed suffix.
settledByLiterals : SimplifyFacts -> OrdMap Unit -> Callee -> List CExpr -> Bool
settledByLiterals facts scope callee args =
  callee.ceBranches
    && hasIf facts.store callee.ceBody
    && any isLiteral args
    && not
      (hasIf facts.store (simplifyExpr facts scope (trialBlock callee args)))

trialBlock : Callee -> List CExpr -> CExpr
trialBlock callee args =
  let (params, body) = expansion "$inl" callee
  callBlock "$inl" (Some noDeclLoc) params args body

isLiteral : CExpr -> Bool
isLiteral (CLit _) = True
isLiteral _ = False

-- The body has an `if` or a decision, so its result may be chosen by a test.
hasBranch : CExpr -> Bool
hasBranch e = foldExpr (acc n => acc || isBranch n) False e

isBranch : CExpr -> Bool
isBranch (CIf _ _ _) = True
isBranch (CDecision _ _ _) = True
isBranch _ = False

-- ── sites ─────────────────────────────────────────────────────────────────

-- `visit` at a node outside every inlined body, its large parts held.
visitSite : Inliner -> Ref Int -> OrdMap Unit -> CExpr -> CExpr
visitSite inliner spent scope e =
  visit inliner 0 spent scope (holdParts inliner.inFacts.store e)

-- One node of the walk at nesting [depth]; [spent] counts the inlinings the
-- enclosing outermost site has opened.
visit : Inliner -> Int -> Ref Int -> OrdMap Unit -> CExpr -> CExpr
visit inliner depth spent scope (e@(CApp (CVar f _) _ _)) =
  plainCall inliner depth spent scope (lookupFunction inliner scope f) e
visit inliner depth spent scope (e@(CApp (CMethod name ev) _ _)) =
  plainCall inliner depth spent scope (lookupEntry inliner name ev) e
visit inliner depth spent scope (e@(CApp (CDict f routes) _ _)) =
  plainCall
    inliner
    depth
    spent
    scope
    (lookupDictCallee inliner scope f (length routes))
    e
visit inliner depth spent scope (e@(CBlock stmts)) =
  if any destructuresCall stmts then
    CBlock (destructuredStmts inliner depth spent scope stmts)
  else
    e
visit inliner depth spent scope (CLet False pat rhs body) =
  CLet False pat (destructured inliner depth spent scope pat rhs) body
visit inliner depth spent scope (e@(CDecision (CApp (CVar f _) args _) _ _)) =
  scrutinized inliner depth spent scope (lookupFunction inliner scope f) args e
visit inliner depth spent scope (e@(CDecision (CApp (CMethod name ev) args _) _ _)) =
  scrutinized inliner depth spent scope (lookupEntry inliner name ev) args e
visit inliner depth spent scope (e@(CDecision (CApp (CDict f routes) args _) _ _)) =
  scrutinized
    inliner
    depth
    spent
    scope
    (lookupDictCallee inliner scope f (length routes))
    args
    e
visit _ _ _ _ e = e

-- The call [e] of [found], inlined where that pays; its large arguments are set
-- aside first, inlined or not, so no enclosing call simplifies them again.
plainCall : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  Option Callee ->
  CExpr ->
  CExpr
plainCall inliner depth spent scope (found@(Some _)) (CApp f args call) =
  let settled = map (asideArg inliner scope) args
  optionOr
    (CApp f settled call)
    (inlineAt inliner depth spent scope SitePlain call found settled)
plainCall _ _ _ _ _ e = e

-- An argument, simplified and set aside when it is large and no rule reads its
-- root; of a lambda, its body.  A trial sets nothing aside: it reads the marks
-- in what it builds (`paramMarks`).
asideArg : Inliner -> OrdMap Unit -> CExpr -> CExpr
asideArg inliner scope arg
  | !inliner.inTrial = arg
  | otherwise = match arg
    CLam pats body =>
      CLam pats (asideTerm inliner.inFacts (bindPats pats scope) body)
    _ => asideTerm inliner.inFacts scope arg

asideTerm : SimplifyFacts -> OrdMap Unit -> CExpr -> CExpr
asideTerm facts scope e
  | not (standsForLarge facts.store asideNodes e) = e
  | otherwise =
    let settled = settle facts scope e
    if hidesRoot facts scope (opened facts.store settled) then
      setAside facts.store settled
    else
      e

-- The fewest nodes an argument is set aside at.
asideNodes : Int
asideNodes = 32

-- No rule reads the root of [e], wherever an inlined call or a rule puts it:
-- its value is neither an atom, which R1 copies, nor a lambda, a constructor or
-- a tuple, which R4 to R8 take apart, and as a scrutinee it has a result R7
-- cannot select an arm for.
hidesRoot : SimplifyFacts -> OrdMap Unit -> CExpr -> Bool
hidesRoot facts scope (CBlock stmts) = match last stmts
  Some (CSExpr result) =>
    let inner = bindPats (map stmtPat stmts) scope
    hidesRoot facts inner (opened facts.store result)
  _ => False
hidesRoot facts scope (CIf _ yes no) =
  hidesResult facts scope yes || hidesResult facts scope no
hidesRoot facts scope (CDecision _ arms _) = any (hidesArm facts scope) arms
hidesRoot facts _ (CApp (CVar f _) _ _) =
  isNone (declaredCtorArity facts.ctors f)
hidesRoot _ _ (CApp _ _ _) = True
hidesRoot _ _ (CBinPrim _ _ _ _ _) = True
hidesRoot _ _ (CUnOp _ _ _ _) = True
hidesRoot _ _ (CFieldAccess _ _ _ _) = True
-- A value, or a shape a later rule may yet take apart: it stays in place.
-- lint-disable-next-line rule-walker-wildcard
hidesRoot _ _ _ = False

stmtPat : CStmt -> Pat
stmtPat (CSLet _ pat _) = pat
stmtPat _ = PWild

hidesArm : SimplifyFacts -> OrdMap Unit -> CArm -> Bool
hidesArm facts scope (CArm pat _ body) =
  hidesResult facts (bindPats [pat] scope) body
hidesArm _ _ _ = False

-- [e], a result of a branch, is one R7 cannot select an arm for.  A variable is
-- when it names a constructor or a top-level value.
hidesResult : SimplifyFacts -> OrdMap Unit -> CExpr -> Bool
hidesResult facts scope e = match opened facts.store e
  CVar x _ =>
    isNone (declaredCtorArity facts.ctors x)
      && (omHasKey x scope || not (omHasKey x facts.values))
  CLit _ => True
  CBlock stmts => match last stmts
    Some (CSExpr result) =>
      hidesResult facts (bindPats (map stmtPat stmts) scope) result
    _ => False
  result => hidesRoot facts scope result

-- The decision [e] with its scrutinee call, a call of [found] on [args], inlined
-- where that pays.
scrutinized : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  Option Callee ->
  List CExpr ->
  CExpr ->
  CExpr
scrutinized inliner depth spent scope found args (e@(CDecision (CApp _ _ call) arms tree)) =
  optionOr
    e
    (map
      (block => CDecision block arms tree)
      (inlineAt
        inliner
        depth
        spent
        scope
        (SiteScrutinee arms tree)
        call
        found
        args))
scrutinized _ _ _ _ _ _ e = e

-- The statements of a block with each tuple `let` of a call inlined where that
-- pays; each statement sees the binders of the ones before it.
destructuredStmts : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  List CStmt ->
  List CStmt
destructuredStmts inliner depth spent = go
  where
    go _ [] = []
    go s ((CSLet False pat rhs) :: rest) =
      CSLet False pat (destructured inliner depth spent s pat rhs)
        :: go (bindPats [pat] s) rest
    go s ((stmt@(CSLet True pat _)) :: rest) =
      stmt :: go (bindPats [pat] s) rest
    go s (stmt :: rest) = stmt :: go s rest

-- A statement `destructured` may rewrite.
destructuresCall : CStmt -> Bool
destructuresCall (CSLet False (PTuple _) (CApp (CVar _ _) _ _)) = True
destructuresCall _ = False

-- [rhs] of a non-recursive `let` of [pat], inlined when it is a call that a tuple
-- of variables and wildcards takes apart.
destructured : Inliner -> Int -> Ref Int -> OrdMap Unit -> Pat -> CExpr -> CExpr
destructured inliner depth spent scope (PTuple pats) (rhs@(CApp (CVar f _) args call))
  | all simpleComponent pats =
    optionOr
      rhs
      (inlineAt
        inliner
        depth
        spent
        scope
        (SiteTuple (length pats))
        call
        (lookupFunction inliner scope f)
        args)
destructured _ _ _ _ _ rhs = rhs

-- The callee a top-level function [f] names, unless a binder in [scope] rebinds it.
lookupFunction : Inliner -> OrdMap Unit -> String -> Option Callee
lookupFunction inliner scope f =
  if omHasKey f scope then
    None
  else match omLookup f inliner.inCallees
    Some callee => Some callee
    None => foreignFunction inliner f

-- The callee a function of another unit is, from the body its unit exposes
-- (`core_ir.linkedBody`).  Each name is judged once.
foreignFunction : Inliner -> String -> Option Callee
foreignFunction inliner f = match omLookup f !inliner.inForeign
  Some found => found
  None =>
    let found = do
      bind <- linkedBody inliner.inLinked f
      omLookup
        f
        (calleeRow omEmpty inliner.inTable inliner.inFacts bind omEmpty)
    inliner.inForeign := omInsert f found !inliner.inForeign
    found

foreignDictCallee : Inliner -> String -> Option (Int, Callee)
foreignDictCallee inliner f = match omLookup f !inliner.inForeignDict
  Some found => found
  None =>
    let found = do
      bind <- linkedBody inliner.inLinked f
      (count, stripped) <- unreadDictionaries bind
      let row =
        calleeRow omEmpty inliner.inTable inliner.inFacts stripped omEmpty
      map (callee => (count, callee)) (omLookup f row)
    inliner.inForeignDict := omInsert f found !inliner.inForeignDict
    found

foreignEntry : Inliner -> String -> String -> Option Callee
foreignEntry inliner method word =
  let key = entryRowKey method word
  match omLookup key !inliner.inForeignEntries
    Some found => found
    None =>
      let exposed = linkedEntryBody inliner.inLinked (entryArityKey method word)
      let found = match exposed
        Some [ent] =>
          omLookup key (entryRow inliner.inFacts omEmpty ent omEmpty)
        Some ents =>
          omLookup key (clausesRow inliner.inFacts key (reverseL ents) omEmpty)
        None => None
      inliner.inForeignEntries := omInsert key found !inliner.inForeignEntries
      found

-- The callee a constrained function [f] given [count] dictionaries names, when
-- its body reads none of them, unless a binder in [scope] rebinds it.
lookupDictCallee : Inliner -> OrdMap Unit -> String -> Int -> Option Callee
lookupDictCallee inliner scope f count =
  if omHasKey f scope then
    None
  else
    let row = match omLookup f inliner.inDictCallees
      Some own => Some own
      None => foreignDictCallee inliner f
    match row
      Some (n, callee) if n == count => Some callee
      _ => None

-- The entry a method occurrence names: its evidence is a constant `RKey` and
-- supplies no dictionary.
lookupEntry : Inliner -> String -> MethodEvidence -> Option Callee
lookupEntry inliner method ev = match ev.meDispatch
  RKey _ word _ _ =>
    if isEmpty ev.mePrereqs
      && isEmpty
        ev.meContext then match (omLookup
      (entryRowKey method word)
      inliner.inEntries)
      Some callee => Some callee
      None => foreignEntry inliner method word
    else
      None
  _ => None

-- The block a call of [found] on [args] becomes, when the call is `admitted` and
-- pays.  The body's own calls are inlined one level deeper, against the
-- enclosing site's budget.  Only an impl entry is tried by P5.
inlineAt : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  Site ->
  CallSite ->
  Option Callee ->
  List CExpr ->
  Option CExpr
inlineAt inliner depth spent scope site call found args =
  if !inliner.inTrial then
    trialCall inliner depth spent scope site call found args
  else do
    callee <- admitted inliner depth spent scope found args
    if profitable inliner scope site call callee args then
      Some (expand inliner depth spent scope (calleeAt call callee) args)
    else if callee.ceEntry then
      trialled inliner depth spent scope (calleeAt call callee) args
    else
      None

-- Inlining removes the dynamic caller from which an unsited call inherits.
-- Stamp only work evaluated by this activation, on every node that carries a
-- trap site. A closure gets its caller when applied.
calleeAt : CallSite -> Callee -> Callee
calleeAt (CallSite _ _ (Loc "" _ _ _ _)) callee = callee
calleeAt (CallSite _ _ loc) callee =
  { callee | ceBody = inheritCalls loc callee.ceBody }

inheritCalls : Loc -> CExpr -> CExpr
inheritCalls _ (e@(CLam _ _)) = e
inheritCalls loc (CLetGroup binds body) =
  CLetGroup (map (inheritValue loc) binds) (inheritCalls loc body)
inheritCalls loc (CApp head args (CallSite mode tail (Loc "" _ _ _ _))) =
  CApp
    (inheritCalls loc head)
    (map (inheritCalls loc) args)
    (CallSite mode tail loc)
inheritCalls loc (CBinPrim op l r tag site) =
  CBinPrim op (inheritCalls loc l) (inheritCalls loc r) tag (siteOr loc site)
inheritCalls loc (CUnOp op x tag site) =
  CUnOp op (inheritCalls loc x) tag (siteOr loc site)
inheritCalls loc (CDecision scrut arms tree) =
  mapChildren
    (inheritCalls loc)
    (CDecision scrut arms (mapFails (failAt loc) tree))
inheritCalls loc e = mapChildren (inheritCalls loc) e

siteOr : Loc -> Loc -> Loc
siteOr outer site = if unsited site then outer else site

failAt : Loc -> FailSite -> FailSite
failAt loc (NoArm site) = NoArm (siteOr loc site)
failAt loc (LetRefuted site) = LetRefuted (siteOr loc site)
failAt loc (VariantMiss site con) = VariantMiss (siteOr loc site) con

inheritValue : Loc -> CBind -> CBind
inheritValue loc (CBind name [CClause [] rhs] site id) =
  CBind name [CClause [] (inheritCalls loc rhs)] site id
inheritValue _ bind = bind

-- [found] when the call on [args] is saturated, the callee reads no name [scope]
-- rebinds, its body cannot fall through, and there is room for another inlining.
admitted : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  Option Callee ->
  List CExpr ->
  Option Callee
admitted inliner depth spent scope found args = do
  callee <- if hasRoom depth spent then found else None
  if length callee.ceParams == length args
    && not (any (x => omHasKey x scope) callee.ceFree)
    && not (fallsThrough inliner.inFacts scope callee args) then
    Some callee
  else
    None

-- A call met while a trial builds its block, which is judged as a whole: inlined
-- unless a run of the trial refused its key.  The decision that takes a
-- constructor parameter apart carries the key (`paramMark`), so a run whose
-- settled block still holds that decision names the call: its argument was not
-- a known constructor there, and the copy would remove nothing.  A callee P10
-- takes carries no key (`unsettled`): its copy stands whatever its argument is.
-- A call scrutinized or taken apart by a tuple was met first as a plain call.
trialCall : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  Site ->
  CallSite ->
  Option Callee ->
  List CExpr ->
  Option CExpr
trialCall inliner depth spent scope SitePlain call found args =
  let key = "\{inliner.inPath}.\{intToString !inliner.inOrdinal}"
  inliner.inOrdinal := !inliner.inOrdinal + 1
  if omHasKey key !inliner.inRefused then
    None
  else
    map
      (callee =>
        settle
          inliner.inFacts
          scope
          (unsettled
            { inliner | inPath = key }
            depth
            spent
            scope
            (paramMark key)
            (calleeAt call callee)
            args))
      (admitted inliner depth spent scope found args)
trialCall _ _ _ _ _ _ _ _ = None

-- P10 takes [callee] at every site.
takesUnwrap : Inliner -> Callee -> Bool
takesUnwrap inliner callee =
  inliner.inReach == ThroughWrappers && callee.ceUnwraps

-- P5: the expansion of the call, built as `expand` builds it, when simplifying
-- the block removes a closure or a cell: the block binds the arguments to the
-- body with its own calls inlined, and `settle` leaves it with fewer allocations
-- (`paysOff`).  A run that leaves a nested call's constructor parameter
-- undecided is run again with that call refused, up to `trialRuns` runs.
-- Each run starts from the site's budget and numbers as the trial found them; a
-- trial that fails gives the numbers back, which no kept binder carries.
trialled : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  Callee ->
  List CExpr ->
  Option CExpr
trialled inliner depth spent scope callee args
  | allocations inliner.inFacts.store (trialBlock callee args) == 0
    && not (hasCall callee.ceBody) = None
  | otherwise = run omEmpty trialRuns
  where
    numbered = !inliner.inFresh
    opened = !spent
    run refused runs =
      inliner.inFresh := numbered
      spent := opened
      inliner.inRefused := refused
      inliner.inTrial := True
      let raw =
        unsettled
          { inliner | inPath = trialRoot }
          depth
          spent
          scope
          noDeclLoc
          callee
          args
      inliner.inTrial := False
      let out = settle inliner.inFacts scope raw
      match paramMarks out
        [] =>
          if paysOff
            inliner.inFacts
            callee
            (allocations inliner.inFacts.store raw)
            (allocations inliner.inFacts.store out) then
            Some (holdAll inliner.inFacts.store out)
          else
            inliner.inFresh := numbered
            None
        marks =>
          if runs > 1 then
            run (omFromNames marks refused) (runs - 1)
          else
            inliner.inFresh := numbered
            None

-- How many times one trial may be run.
trialRuns : Int
trialRuns = 4

trialRoot : String
trialRoot = "$inl-param:t"

-- The failure site of the decision a call nested in a trial uses to take a
-- constructor parameter apart: it names the call's key.
paramMark : String -> Loc
paramMark key = Loc key 0 0 0 0

-- The keys of the nested calls whose constructor parameter [e] still decides.
paramMarks : CExpr -> List String
paramMarks e = foldExpr (acc n => decisionMarks n ++ acc) [] e

decisionMarks : CExpr -> List String
decisionMarks (CDecision _ _ tree) = treeMarks tree
decisionMarks _ = []

treeMarks : CTree -> List String
treeMarks tree = flatMap failKey (treeFails tree)

failKey : FailSite -> List String
failKey (LetRefuted (Loc key _ _ _ _)) =
  if startsWith trialRoot key then [key] else []
failKey _ = []

-- The block allocates fewer closures and cells than before simplification, or as
-- many and the callee is a constructor application: the call is then replaced by
-- a value the rules around it can read.
paysOff : SimplifyFacts -> Callee -> Int -> Int -> Bool
paysOff facts callee before after =
  after < before || after == before && buildsConstructor facts callee.ceBody

hasCall : CExpr -> Bool
hasCall body = foldExpr (acc n => acc || isCall n) False body

isCall : CExpr -> Bool
isCall (CApp _ _ _) = True
isCall _ = False

-- An outermost site always has room; a nested one while it is less than
-- `inlineDepth` deep and its site has opened fewer than `inlineSiteBudget`.
hasRoom : Int -> Ref Int -> Bool
hasRoom depth spent =
  depth == 0 || depth < inlineDepth && !spent < inlineSiteBudget

expand : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  Callee ->
  List CExpr ->
  CExpr
expand inliner depth spent scope callee args =
  let block = unsettled inliner depth spent scope noDeclLoc callee args
  let out = settle inliner.inFacts scope block
  if depth == 0 then holdAll inliner.inFacts.store out else out

-- The block a call becomes before it is simplified: the arguments bound, then the
-- body with its own calls inlined.  [fail] is the failure site of the decisions
-- that take constructor parameters apart.  A callee P10 takes gets decisions
-- without a test, which no rule needs to find again and no engine needs to run:
-- a constructor parameter's constructor is the only one of its type
-- (`admitsParam`).
unsettled : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  Loc ->
  Callee ->
  List CExpr ->
  CExpr
unsettled inliner depth spent scope fail callee args =
  let budget = if depth == 0 then Ref 0 else spent
  budget := !budget + 1
  let n = !inliner.inFresh
  inliner.inFresh := n + 1
  let suffix =
    "\{inlineMarker}\{inliner.inRound}\{intToString n}\{ownerTag inliner}"
  let (params, body) = expansion suffix callee
  let inner = bindPats params scope
  callBlock
    suffix
    (if takesUnwrap inliner callee then None else Some fail)
    params
    args
    (rewriteExprScoped
      (visit { inliner | inOrdinal = Ref 0 } (depth + 1) budget)
      inner
      body)

-- [block] simplified, and a block left holding one expression replaced by it.
-- The LLVM emitter keeps a raw `U32`, `I32` or `U64` value in a register through
-- operators and branches, but computes a block's value as a word, which boxes a
-- `U64`.  Reduction leaves two shapes that hide a constructor from the rules that
-- read a binding's value: a block of one expression, and a `let` of a block that
-- ends in the value.  `tidy` rewrites both, and the block is simplified once more
-- when it did.
settle : SimplifyFacts -> OrdMap Unit -> CExpr -> CExpr
settle facts scope block =
  let once = simplifyExpr facts scope block
  let moved = Ref 0
  let flat = rewriteExpr (tidy facts.store moved) once
  let settled = if !moved == 0 then once else simplifyExpr facts scope flat
  match rewriteExpr (tidy facts.store (Ref 0)) settled
    CBlock [CSExpr only] => opened facts.store only
    other => other

-- A block of one expression is that expression.  A `let` of a block whose other
-- statements bind only names an inlining renamed (each carries `inlineMarker`),
-- none read by the statements after the `let`, is the block's statements and a
-- `let` of its last expression.  An inlined body may shadow its own binder, and
-- both then carry one name, so such a read is of the outer one.
tidy : Store -> Ref Int -> CExpr -> CExpr
tidy st moved (CBlock [CSExpr e]) =
  moved := !moved + 1
  opened st e
tidy st moved (CBlock stmts) = CBlock (floated st moved stmts)
tidy st moved (e@(CVar _ (ALocal _ _))) = tidyHeld st moved e
tidy _ _ e = e

-- `tidy` at every node of the held term [e] stands for.
tidyHeld : Store -> Ref Int -> CExpr -> CExpr
tidyHeld st moved e =
  walkHeld st (h => h.heTidied) (own => rewriteExpr (tidy st own)) moved e

floated : Store -> Ref Int -> List CStmt -> List CStmt
floated st moved stmts = go stmts
  where
    go [] = []
    go ((stmt@(CSLet False pat (CBlock inner))) :: rest) =
      let after = go rest
      match floatable st inner
        Some (lead, e) if not (readsBound st (bindersOf lead) pat rest) =>
          moved := !moved + 1
          lead ++ (CSLet False pat e :: after)
        _ => stmt :: after
    go (stmt :: rest) = stmt :: go rest

bindersOf : List CStmt -> OrdMap Unit
bindersOf stmts = omFromNames (flatMap stmtBinders stmts) omEmpty

-- The statements before the last expression of a block, and that expression,
-- when there is at least one statement before it and each binds renamed names.
floatable : Store -> List CStmt -> Option (List CStmt, CExpr)
floatable st inner = match reverseL inner
  (CSExpr e) :: rest@(_ :: _) =>
    if all renamedStmt rest then Some (reverseL rest, opened st e) else None
  _ => None

-- The callee's parameters and body with every binder suffixed by [suffix].
expansion : String -> Callee -> (List Pat, CExpr)
expansion suffix callee =
  match (renameBinders
    (x => Some "\{x}\{suffix}")
    (CLam callee.ceParams callee.ceBody))
    CLam params body => (params, body)
    _ => panic "inline: renaming a lambda gave another node (internal error)"

-- The block a call becomes: one `let` per argument, in order, then the body.  A
-- parameter that is a constructor pattern takes its argument through a variable
-- named by [suffix], and a decision on it, before the body, selects the fields;
-- [fail] is that decision's failure site, and with none the decision binds the
-- fields without testing the constructor.
callBlock : String -> Option Loc -> List Pat -> List CExpr -> CExpr -> CExpr
callBlock suffix fail params args body =
  let (lets, wrap) = bindParams suffix fail params args
  CBlock (lets ++ statements (wrap body))

bindParams : String ->
  Option Loc ->
  List Pat ->
  List CExpr ->
  (List CStmt, CExpr -> CExpr)
bindParams suffix fail = go 0
  where
    go i (pat :: pats) (arg :: args) =
      let (lets, wrap) = go (i + 1) pats args
      match pat
        PCon c _ subs =>
          let tmp = "$arg\{intToString i}\{suffix}"
          (
            CSLet False (PVar tmp noDeclLoc noBinderId) arg :: lets,
            body =>
              CDecision
                (CVar tmp AGlobal)
                [CArm pat [] (wrap body)]
                (match fail
                  Some site =>
                    CTSwitch
                      [CTBranch (HCon c (length subs)) (CTLeaf 0)]
                      (CTFail (LetRefuted site))
                  None => CTLeaf 0),
          )
        _ => (CSLet False pat arg :: lets, wrap)
    go _ _ _ = ([], body => body)

statements : CExpr -> List CStmt
statements (CBlock stmts) = stmts
statements e = [CSExpr e]

-- The inlined block could read the fall-through sentinel: the callee's body
-- reads it, and its arguments do not decide every branch that leads there.
fallsThrough : SimplifyFacts -> OrdMap Unit -> Callee -> List CExpr -> Bool
fallsThrough facts scope callee args =
  callee.ceFallsThrough
    && mentions
      facts.store
      [fallthroughName]
      (simplifyExpr facts scope (trialBlock callee args))

-- [e] with each guard arm `if otherwise then a else b` replaced by `a`.
-- `otherwise` is the prelude's `True`, and a callee body reads it as the
-- top-level name, since `renameCapturingLocals` ran first, so the test always
-- holds.
export
skipOtherwise : CExpr -> CExpr
skipOtherwise e = rewriteExpr dropOtherwise e

dropOtherwise : CExpr -> CExpr
dropOtherwise (CIf (CVar o _) taken _)
  | o == coreOtherwise = taken
dropOtherwise e = e

-- ── the callee table ──────────────────────────────────────────────────────

calleeTable : List String ->
  Option BinderTypeTable ->
  SimplifyFacts ->
  CProgram ->
  OrdMap Callee
calleeTable noInline table facts (CProgram binds _ _ _ _ _) =
  let excluded = omFromNames noInline omEmpty
  fold (acc b => calleeRow excluded table facts b acc) omEmpty binds

calleeRow : OrdMap Unit ->
  Option BinderTypeTable ->
  SimplifyFacts ->
  CBind ->
  OrdMap Callee ->
  OrdMap Callee
calleeRow excluded table facts (CBind name clauses loc bid) acc
  | not (omHasKey name excluded) = match oneClause facts loc clauses
    Some (CClause pats body) => match candidate facts pats body
      Some callee =>
        if elem name callee.ceFree then
          acc
        else
          omInsert
            name
            { callee | ceSigned = signedReturn (binderRowIn table bid) }
            acc
      None => acc
    None => acc
calleeRow _ _ _ _ acc = acc

-- The constrained functions whose bodies read none of their dictionaries, each
-- with its dictionary count and as a callee of its other parameters.  A call
-- drops the dictionaries it passes, which building cannot fail or affect.  The
-- dictionary specializer's workers are such functions: their given is a
-- constant at every read.
dictCalleeTable : List String ->
  Option BinderTypeTable ->
  SimplifyFacts ->
  CProgram ->
  OrdMap (Int, Callee)
dictCalleeTable noInline table facts (CProgram binds _ _ _ _ _) =
  let excluded = omFromNames noInline omEmpty
  fold
    (acc (b@(CBind name _ _ _)) => match unreadDictionaries b
      Some (count, stripped) =>
        match omLookup name (calleeRow excluded table facts stripped omEmpty)
          Some callee => omInsert name (count, callee) acc
          None => acc
      None => acc)
    omEmpty
    binds

-- [b] without its leading dictionary parameters, with their count, when every
-- clause has the same number of them and reads none.
unreadDictionaries : CBind -> Option (Int, CBind)
unreadDictionaries (CBind name clauses loc bid) = match clauses
  (CClause pats _) :: _ =>
    let count = leadingDictParams pats
    if count > 0 && all (unreadIn count) clauses then
      Some (
        count,
        CBind
          name
          (map ((CClause ps body) => CClause (drop count ps) body) clauses)
          loc
          bid,
      )
    else
      None
  [] => None

unreadIn : Int -> CClause -> Bool
unreadIn count (CClause pats body) =
  leadingDictParams pats == count
    && not (readsDictionaries (flatMap patBinders (take count pats)) body)

readsDictionaries : List String -> CExpr -> Bool
readsDictionaries names body =
  foldExpr (acc e => acc || readsDictionaryHere names e) False body

readsDictionaryHere : List String -> CExpr -> Bool
readsDictionaryHere names (CMethod _ ev) =
  any
    (n => elem n names)
    (givenNames (ev.meDispatch :: ev.mePrereqs ++ ev.meContext))
readsDictionaryHere names (CDict _ routes) =
  any (n => elem n names) (givenNames routes)
readsDictionaryHere names (CVar x _) = elem x names
readsDictionaryHere _ _ = False

-- A function's clauses as one clause: its only clause, or the decision its
-- clauses make (`mergedClauses`).
oneClause : SimplifyFacts -> Loc -> List CClause -> Option CClause
oneClause _ _ [clause] = Some clause
oneClause facts loc clauses = mergedClauses facts loc clauses

-- The clauses of a function as one clause whose body is a decision, as GHC
-- matches a function's equations: every clause has the same parameter count, one
-- position (the column) holds each clause's pattern, the others only variables
-- and wildcards, and the column's patterns make an exhaustive switch
-- (`switchTree`).  Each arm binds its clause's other variables to the shared
-- parameters by `let`s before the clause's body.  A clause whose body reads the
-- fall-through sentinel resumes the next clause, which no decision arm can do, so
-- such a function is refused; so is one with a leading dictionary parameter.
mergedClauses : SimplifyFacts -> Loc -> List CClause -> Option CClause
mergedClauses facts loc clauses = do
  arity <- sharedArity clauses
  col <- testedColumn clauses arity
  tree <- switchTree facts loc (map (clauseParam col) clauses)
  if any clauseReadsFallthrough clauses || any takesDictionary clauses then
    None
  else
    Some
      (CClause
        (map (clauseParamVar clauses) [0..=arity - 1])
        (CDecision
          (CVar (clauseParamName col) AGlobal)
          (map (clauseArm col) clauses)
          tree))

-- The parameter count every clause shares, when it is at least one.
sharedArity : List CClause -> Option Int
sharedArity ((CClause pats _) :: rest) =
  let n = length pats
  if n > 0 && all ((CClause ps _) => length ps == n) rest then Some n else None
sharedArity [] = None

-- The one position at which some clause's pattern can fail, or the first when
-- none can.
testedColumn : List CClause -> Int -> Option Int
testedColumn clauses arity =
  match (filter
    (i => any (c => not (isVariable (clauseParam i c))) clauses)
    [0..=arity - 1])
    [] => Some 0
    [i] => Some i
    _ => None

isVariable : Pat -> Bool
isVariable (PVar _ _ _) = True
isVariable PWild = True
isVariable _ = False

clauseParam : Int -> CClause -> Pat
clauseParam i (CClause pats _) = optionOr PWild (get i pats)

clauseParamName : Int -> String
clauseParamName i = "$clause\{intToString i}"

-- The shared parameter at [i].  It takes the binder id of the first clause's
-- variable there, so it keeps that variable's representation.
clauseParamVar : List CClause -> Int -> Pat
clauseParamVar clauses i =
  let bid =
    optionOr noBinderId (findMap (c => varBinder (clauseParam i c)) clauses)
  PVar (clauseParamName i) noDeclLoc bid

varBinder : Pat -> Option BinderId
varBinder (PVar _ _ bid) = Some bid
varBinder _ = None

-- The arm of a clause: its pattern in the column, and a `let` of each other
-- variable parameter to the shared parameter at its position.
clauseArm : Int -> CClause -> CArm
clauseArm col (CClause pats body) =
  let lets = flatMap (paramLet col) (indexed pats)
  CArm (clauseParam col (CClause pats body)) [] (if isEmpty lets then
    body
  else
    CBlock (lets ++ statements body))

paramLet : Int -> (Int, Pat) -> List CStmt
paramLet col (i, pat@(PVar _ _ _)) =
  if i == col then [] else [CSLet False pat (CVar (clauseParamName i) AGlobal)]
paramLet _ _ = []

clauseReadsFallthrough : CClause -> Bool
clauseReadsFallthrough (CClause _ body) = readsFallthrough body

takesDictionary : CClause -> Bool
takesDictionary (CClause pats _) = leadingDictParams pats > 0

-- The decision tree of a column of patterns, each a constructor whose fields are
-- variables and wildcards, or a variable or wildcard.  A
-- head is tested once, by the first pattern that has it; the first variable is
-- the default, and the patterns after it are never reached.  Without a variable
-- the constructors must be every constructor of their type, so the switch's
-- default is never taken; it fails at [loc], the function's site.
switchTree : SimplifyFacts -> Loc -> List Pat -> Option CTree
switchTree facts loc pats = go omEmpty [] (indexed pats)
  where
    go seen branches ((i, pat) :: rest) =
      if isVariable pat then
        Some (if isEmpty branches then
          CTLeaf i
        else
          CTSwitch (reverseL branches) (CTLeaf i))
      else do
        (key, head) <- patternHead facts pat
        if omHasKey key seen then
          go seen branches rest
        else
          go (omInsert key () seen) (CTBranch head (CTLeaf i) :: branches) rest
    go seen branches [] =
      if coversRoster facts seen then
        Some (CTSwitch (reverseL branches) (CTFail (NoArm loc)))
      else
        None

-- The head a constructor pattern tests, with its constructor's name.  A literal
-- is refused: its column's shared parameter would need the literal's
-- representation.
patternHead : SimplifyFacts -> Pat -> Option (String, CHead)
patternHead facts (PCon c _ subs)
  | all isVariable subs
    && declaredCtorArity facts.ctors c == Some (length subs) =
    Some (c, HCon c (length subs))
patternHead _ _ = None

-- The constructors [seen] are every constructor of their one type.
coversRoster : SimplifyFacts -> OrdMap Unit -> Bool
coversRoster facts seen = match omKeys seen
  c :: _ => match declaredCtorOwner facts.ctors c
    Some owner => match omLookup owner facts.ctors.rosters
      Some roster =>
        length roster == omSize seen && all (r => omHasKey r seen) roster
      None => False
    None => False
  [] => False

-- A clause of [pats] and [body] the pass may inline: it has parameters, none a
-- dictionary, each a variable or a constructor pattern a decision can take
-- apart, and a body within the budget.  Its body has the `| otherwise` arms
-- decided.
candidate : SimplifyFacts -> List Pat -> CExpr -> Option Callee
candidate facts pats body =
  if leadingDictParams pats == 0
    && not (isEmpty pats)
    && all (admitsParam facts) pats
    && coreSize body <= inlineBudget
    && not (bindsDictionary body) then
    let guarded = skipOtherwise body
    Some Callee {
      ceParams = pats,
      ceBody = guarded,
      ceSize = coreSize guarded,
      ceFree = freeNames (flatMap patBinders pats) guarded,
      ceSigned = None,
      ceBranches = hasBranch guarded,
      ceFallsThrough = readsFallthrough guarded,
      ceEntry = False,
      ceRaises = raisesUnsited guarded,
      ceForwards = forwardsToWorker guarded,
      ceUnwraps = callsField pats guarded,
    }
  else
    None

-- [body] is a call, on atoms, of a variable that a constructor pattern of [pats]
-- binds.
callsField : List Pat -> CExpr -> Bool
callsField pats (CApp (CVar f _) args _) =
  elem f (flatMap fieldBinders pats) && all isAtomArg args
callsField _ _ = False

fieldBinders : Pat -> List String
fieldBinders (PCon _ _ subs) = flatMap patBinders subs
fieldBinders _ = []

isAtomArg : CExpr -> Bool
isAtomArg (CVar _ _) = True
isAtomArg (CLit _) = True
isAtomArg _ = False

-- The body binds a dictionary parameter, which a local function or lambda takes.
-- A dictionary is read by its binder's spelling from the evidence of a method
-- occurrence, which renaming does not follow.
bindsDictionary : CExpr -> Bool
bindsDictionary body =
  foldExpr (acc n => acc || bindsDictionaryHere n) False body

bindsDictionaryHere : CExpr -> Bool
bindsDictionaryHere (CLam pats _) = any namesDictionary pats
bindsDictionaryHere (CLetGroup binds _) = any bindTakesDictionary binds
bindsDictionaryHere _ = False

bindTakesDictionary : CBind -> Bool
bindTakesDictionary (CBind _ clauses _ _) = any clauseTakesDictionary clauses

clauseTakesDictionary : CClause -> Bool
clauseTakesDictionary (CClause pats _) = any namesDictionary pats

namesDictionary : Pat -> Bool
namesDictionary pat = any (startsWith "$dict") (patBinders pat)

-- A parameter the call block can bind: a variable, or the one constructor of its
-- type applied to variables and wildcards, which cannot fail to match.
admitsParam : SimplifyFacts -> Pat -> Bool
admitsParam _ (PVar _ _ _) = True
admitsParam facts (PCon c _ subs) =
  all simpleComponent subs
    && declaredCtorArity facts.ctors c == Some (length subs)
    && onlyConstructor facts c
admitsParam _ _ = False

onlyConstructor : SimplifyFacts -> String -> Bool
onlyConstructor facts c = match declaredCtorOwner facts.ctors c
  Some owner => match omLookup owner facts.ctors.rosters
    Some [_] => True
    _ => False
  None => False

-- The impl entries the pass may unfold, by the instance and method they define.
-- A method with more than one entry at an instance (one per clause) has a row
-- when its clauses make one decision (`mergedClauses`).
entryTable : SimplifyFacts -> CProgram -> OrdMap Callee
entryTable facts (CProgram _ _ _ impls _ _) =
  let repeated = repeatedKeys (map entryRowOf impls)
  let single = fold (acc ent => entryRow facts repeated ent acc) omEmpty impls
  let groups = fold (entryGroup repeated) omEmpty impls
  fold
    (acc key => clausesRow facts key (optionOr [] (omLookup key groups)) acc)
    single
    (omKeys groups)

-- [ent] added in front of its row's group, when its row is repeated.
entryGroup : OrdMap Unit ->
  OrdMap (List CImplEntry) ->
  CImplEntry ->
  OrdMap (List CImplEntry)
entryGroup repeated groups ent =
  let key = entryRowOf ent
  if omHasKey key repeated then
    omInsert key (ent :: optionOr [] (omLookup key groups)) groups
  else
    groups

-- The row of a method's entries at one instance, gathered last first.
clausesRow : SimplifyFacts ->
  String ->
  List CImplEntry ->
  OrdMap Callee ->
  OrdMap Callee
clausesRow facts key revEntries acc = match reverseL revEntries
  ents@(first :: _) =>
    match mergedClauses facts noDeclLoc (map entryClause ents)
      Some (CClause pats body) => match candidate facts pats body
        Some callee =>
          if callsOwnMethod first callee.ceBody then
            acc
          else
            omInsert key { callee | ceEntry = True } acc
        None => acc
      None => acc
  [] => acc

-- An impl entry as a clause of the function its row makes.
export
entryClause : CImplEntry -> CClause
entryClause ent =
  let (pats, body) = entryParts ent
  CClause pats body

-- The row key of an entry: the instance's route word, which `RKey` evidence
-- names, and the method, so two methods of one instance never share a row.
entryRowKey : String -> String -> String
entryRowKey method word = "\{lenKey word}\{method}"

entryRowOf : CImplEntry -> String
entryRowOf ent = entryRowKey (entryMethod ent) (entryKey ent)

-- The keys that occur more than once in [keys].
repeatedKeys : List String -> OrdMap Unit
repeatedKeys keys = snd (fold noteKey (omEmpty, omEmpty) keys)

noteKey : (OrdMap Unit, OrdMap Unit) -> String -> (OrdMap Unit, OrdMap Unit)
noteKey (seen, repeated) key =
  if omHasKey key seen then
    (seen, omInsert key () repeated)
  else
    (omInsert key () seen, repeated)

entryRow : SimplifyFacts ->
  OrdMap Unit ->
  CImplEntry ->
  OrdMap Callee ->
  OrdMap Callee
entryRow facts repeated ent acc =
  let key = entryRowOf ent
  if not (omHasKey key repeated) then match entryParts ent
    (pats, body) => match candidate facts pats body
      Some callee =>
        if callsOwnMethod ent callee.ceBody then
          acc
        else
          omInsert key { callee | ceEntry = True } acc
      None => acc
  else
    acc

-- The body names the method it defines at the instance it defines it for.
callsOwnMethod : CImplEntry -> CExpr -> Bool
callsOwnMethod ent body = foldExpr (acc n => acc || namesEntry ent n) False body

namesEntry : CImplEntry -> CExpr -> Bool
namesEntry ent (CMethod m ev) =
  m == entryMethod ent && instanceWord ev.meDispatch == Some (entryKey ent)
namesEntry _ _ = False

-- What a function declared with a type signature returns.
signedReturn : Option BinderRow -> Option RuntimeType
signedReturn (Some row) = if row.brSigned then row.brReturns else None
signedReturn None = None

-- The number of Core IR nodes in an expression, counted up to one past the
-- budget.  A node of any shape `coreChildren` does not list (an unlowered
-- match, a record) counts as over the budget, so its function is never inlined.
export
coreSize : CExpr -> Int
coreSize ex = coreSizeGo [ex] 0

coreSizeGo : List CExpr -> Int -> Int
coreSizeGo [] n = n
coreSizeGo (x :: rest) n =
  if n > inlineBudget then
    n
  else match coreChildren x
    Some kids => coreSizeGo (kids ++ rest) (n + 1)
    None => inlineBudget + 1

coreChildren : CExpr -> Option (List CExpr)
coreChildren (CLit _) = Some []
coreChildren (CVar _ _) = Some []
coreChildren (CApp f args _) = Some (f :: args)
coreChildren (CBinPrim _ l r _ _) = Some [l, r]
coreChildren (CUnOp _ x _ _) = Some [x]
coreChildren (CIf c t f) = Some [c, t, f]
coreChildren (CLet _ _ e1 e2) = Some [e1, e2]
coreChildren (CBlock stmts) = Some (stmtExprs stmts)
coreChildren (CTuple es) = Some es
coreChildren (CMethod _ _) = Some []
coreChildren (CDict _ _) = Some []
coreChildren (CStatic e) = Some [e]
coreChildren (CLam _ body) = Some [body]
coreChildren (CDecision scrut arms _) = Some (scrut :: flatMap armChildren arms)
coreChildren (CLetGroup binds body) = Some (flatMap bindExprs binds ++ [body])
coreChildren (CFieldAccess e _ _ _) = Some [e]
coreChildren (CList es) = Some es
coreChildren _ = None

bindExprs : CBind -> List CExpr
bindExprs (CBind _ clauses _ _) = map clauseBody clauses

stmtExprs : List CStmt -> List CExpr
stmtExprs [] = []
stmtExprs ((CSExpr x) :: rest) = x :: stmtExprs rest
stmtExprs ((CSLet _ _ x) :: rest) = x :: stmtExprs rest
stmtExprs ((CSAssign _ x) :: rest) = x :: stmtExprs rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" false) (mem "Loc" true) (mem "Pat" true) (mem "Route" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CallSite" true) (mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CHead" true) (mem "CImplEntry" false) (mem "CProgram" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "DeclFacts" true) (mem "FailSite" true) (mem "LinkedRows" true) (mem "MethodEvidence" true) (mem "entryArityKey" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "givenNames" false) (mem "instanceWord" false) (mem "leadingDictParams" false) (mem "linkedBody" false) (mem "linkedEntryBody" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "armChildren" false) (mem "bindPats" false) (mem "clauseBody" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "mapChildren" false) (mem "mapOwnedBodies" false) (mem "patBinders" false) (mem "readsFallthrough" false) (mem "renameBinders" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false) (mem "stmtBinders" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "declaredCtorArity" false) (mem "declaredCtorOwner" false))))
(DUse false (UseGroup ("ir" "core_opt_held") ((mem "Held" true) (mem "Store" false) (mem "allocations" false) (mem "hasIf" false) (mem "holdAll" false) (mem "holdParts" false) (mem "inlineMarker" false) (mem "mentions" false) (mem "opened" false) (mem "readsBound" false) (mem "renamedStmt" false) (mem "setAside" false) (mem "standsForLarge" false) (mem "walkHeld" false) (mem "withHeld" false))))
(DUse false (UseGroup ("ir" "core_opt_wrapper") ((mem "forwardsToWorker" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "SimplifyFacts" true) (mem "coreOtherwise" false) (mem "programFacts" false) (mem "simpleComponent" false) (mem "simplifyExpr" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "get" false) (mem "indexed" false) (mem "last" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "lenKey" false) (mem "reverseL" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "RuntimeType" true) (mem "binderRowIn" false))))
(DTypeSig true "inlineBudget" (TyCon "Int"))
(DFunDef false "inlineBudget" () (ELit (LInt 48)))
(DTypeSig true "smallBodyBudget" (TyCon "Int"))
(DFunDef false "smallBodyBudget" () (ELit (LInt 16)))
(DData Public "InlineReach" () ((variant "PayingCalls" (ConPos)) (variant "EverySmallCall" (ConPos)) (variant "ThroughWrappers" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InlineReach")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PayingCalls") (PCon "PayingCalls")) () (EVar "True")) (arm (PTuple (PCon "EverySmallCall") (PCon "EverySmallCall")) () (EVar "True")) (arm (PTuple (PCon "ThroughWrappers") (PCon "ThroughWrappers")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InlineReach")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PayingCalls") () (ELit (LString "PayingCalls"))) (arm (PCon "EverySmallCall") () (ELit (LString "EverySmallCall"))) (arm (PCon "ThroughWrappers") () (ELit (LString "ThroughWrappers")))))))
(DTypeSig true "inlineDepth" (TyCon "Int"))
(DFunDef false "inlineDepth" () (ELit (LInt 6)))
(DTypeSig true "inlineSiteBudget" (TyCon "Int"))
(DFunDef false "inlineSiteBudget" () (ELit (LInt 64)))
(DData Private "Callee" () ((variant "Callee" (ConNamed (field "ceParams" (TyApp (TyCon "List") (TyCon "Pat"))) (field "ceBody" (TyCon "CExpr")) (field "ceSize" (TyCon "Int")) (field "ceFree" (TyApp (TyCon "List") (TyCon "String"))) (field "ceSigned" (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (field "ceBranches" (TyCon "Bool")) (field "ceFallsThrough" (TyCon "Bool")) (field "ceEntry" (TyCon "Bool")) (field "ceRaises" (TyCon "Bool")) (field "ceForwards" (TyCon "Bool")) (field "ceUnwraps" (TyCon "Bool"))))) ())
(DData Private "Inliner" () ((variant "Inliner" (ConNamed (field "inReach" (TyCon "InlineReach")) (field "inCallees" (TyApp (TyCon "OrdMap") (TyCon "Callee"))) (field "inDictCallees" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Int") (TyCon "Callee")))) (field "inEntries" (TyApp (TyCon "OrdMap") (TyCon "Callee"))) (field "inFacts" (TyCon "SimplifyFacts")) (field "inTable" (TyApp (TyCon "Option") (TyCon "BinderTypeTable"))) (field "inLinked" (TyCon "LinkedRows")) (field "inForeign" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Callee"))))) (field "inForeignDict" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Callee")))))) (field "inForeignEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Callee"))))) (field "inRound" (TyCon "String")) (field "inFresh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "inOwner" (TyApp (TyCon "Ref") (TyCon "String"))) (field "inTag" (TyApp (TyCon "Ref") (TyCon "String"))) (field "inTrial" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "inPath" (TyCon "String")) (field "inOrdinal" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "inRefused" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig true "inlineSmallCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "inlineSmallCalls" () (EApp (EVar "inlineCallsFor") (EVar "PayingCalls")))
(DTypeSig true "inlineCallsFor" (TyFun (TyCon "InlineReach") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))))
(DFunDef false "inlineCallsFor" () (EApp (EVar "inlineRound") (ELit (LString ""))))
(DTypeSig true "inlineRound" (TyFun (TyCon "String") (TyFun (TyCon "InlineReach") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))))
(DFunDef false "inlineRound" ((PVar "round") (PVar "reach") (PVar "noInline") (PVar "table") (PAs "prog" (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declFacts")))) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "programFacts") (EVar "table")) (EVar "prog"))) (DoLet false false (PVar "inliner") (ERecordCreate "Inliner" ((fa "inReach" (EVar "reach")) (fa "inCallees" (EApp (EApp (EApp (EApp (EVar "calleeTable") (EVar "noInline")) (EVar "table")) (EVar "facts")) (EVar "prog"))) (fa "inDictCallees" (EApp (EApp (EApp (EApp (EVar "dictCalleeTable") (EVar "noInline")) (EVar "table")) (EVar "facts")) (EVar "prog"))) (fa "inEntries" (EApp (EApp (EVar "entryTable") (EVar "facts")) (EVar "prog"))) (fa "inFacts" (EVar "facts")) (fa "inTable" (EVar "table")) (fa "inLinked" (EFieldAccess (EVar "declFacts") "factLinked")) (fa "inForeign" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "inForeignDict" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "inForeignEntries" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "inRound" (EVar "round")) (fa "inFresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "inOwner" (EApp (EVar "Ref") (ELit (LString "")))) (fa "inTag" (EApp (EVar "Ref") (ELit (LString "")))) (fa "inTrial" (EApp (EVar "Ref") (EVar "False"))) (fa "inPath" (ELit (LString ""))) (fa "inOrdinal" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "inRefused" (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoLet false false (PVar "spent") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "mapOwnedBodies") (EApp (EApp (EVar "ownedBody") (EVar "inliner")) (EVar "spent"))) (EVar "prog")))))
(DTypeSig false "ownedBody" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "ownedBody" ((PVar "inliner") (PVar "spent") (PVar "owner") (PVar "scope") (PVar "body")) (EBlock (DoExpr (EApp (EApp (EVar "enterOwner") (EVar "inliner")) (EVar "owner"))) (DoExpr (EApp (EApp (EApp (EVar "withHeld") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "body")) (ELam (PWild) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EVar "visitSite") (EVar "inliner")) (EVar "spent"))) (EVar "scope")) (EVar "body")))))))
(DTypeSig false "enterOwner" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "enterOwner" ((PVar "inliner") (PVar "owner")) (EIf (EBinOp "==" (EUnOp "!" (EFieldAccess (EVar "inliner") "inOwner")) (EVar "owner")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EVar "startOwner") (EVar "inliner")) (EVar "owner")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "startOwner" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "startOwner" ((PVar "inliner") (PVar "owner")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inOwner")) (EVar "owner"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inTag")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inFresh")) (ELit (LInt 0))))))
(DTypeSig false "ownerTag" (TyFun (TyCon "Inliner") (TyCon "String")))
(DFunDef false "ownerTag" ((PVar "inliner")) (EIf (EBinOp "/=" (EUnOp "!" (EFieldAccess (EVar "inliner") "inTag")) (ELit (LString ""))) (EUnOp "!" (EFieldAccess (EVar "inliner") "inTag")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "tag") (EBinOp "++" (EBinOp "++" (ELit (LString "$")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 12))) (EApp (EVar "sha256Hex") (EUnOp "!" (EFieldAccess (EVar "inliner") "inOwner")))))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inTag")) (EVar "tag"))) (DoExpr (EVar "tag"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "Site" () ((variant "SiteTuple" (ConPos (TyCon "Int"))) (variant "SiteScrutinee" (ConPos (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree"))) (variant "SitePlain" (ConPos))) ())
(DTypeSig false "profitable" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Site") (TyFun (TyCon "CallSite") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))))
(DFunDef false "profitable" ((PVar "inliner") (PVar "scope") (PVar "site") (PVar "call") (PVar "callee") (PVar "args")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EFieldAccess (EVar "callee") "ceRaises") (EApp (EVar "isSited") (EVar "call"))) (EApp (EVar "returnsRaw32") (EVar "callee"))) (EApp (EApp (EVar "isTupleSite") (EVar "site")) (EVar "callee"))) (EApp (EApp (EApp (EApp (EVar "settledByLiterals") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "callee")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EVar "settlesDecision") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "site")) (EVar "callee")) (EVar "args"))) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "inliner") "inReach") (EVar "EverySmallCall")) (EBinOp "<=" (EFieldAccess (EVar "callee") "ceSize") (EVar "smallBodyBudget")))) (EApp (EApp (EApp (EVar "passesLambda") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "callee")) (EVar "args"))) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "inliner") "inReach") (EVar "ThroughWrappers")) (EBinOp "||" (EFieldAccess (EVar "callee") "ceForwards") (EFieldAccess (EVar "callee") "ceUnwraps")))))
(DTypeSig true "isSited" (TyFun (TyCon "CallSite") (TyCon "Bool")))
(DFunDef false "isSited" ((PCon "CallSite" PWild PWild (PVar "loc"))) (EApp (EVar "not") (EApp (EVar "unsited") (EVar "loc"))))
(DTypeSig false "unsited" (TyFun (TyCon "Loc") (TyCon "Bool")))
(DFunDef false "unsited" ((PCon "Loc" (PVar "file") PWild PWild PWild PWild)) (EBinOp "==" (EVar "file") (ELit (LString ""))))
(DTypeSig true "raisesUnsited" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "raisesUnsited" ((PCon "CLam" PWild PWild)) (EVar "False"))
(DFunDef false "raisesUnsited" ((PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc")))) (EBinOp "||" (EBinOp "&&" (EApp (EVar "unsited") (EVar "loc")) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "abortingExterns"))) (EApp (EApp (EVar "any") (EVar "raisesUnsited")) (EVar "args"))))
(DFunDef false "raisesUnsited" ((PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "loc"))) (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "unsited") (EVar "loc")) (EApp (EApp (EVar "elem") (EVar "op")) (EListLit (ELit (LString "/")) (ELit (LString "%"))))) (EBinOp "/=" (EVar "tag") (ELit (LString "Float")))) (EApp (EVar "not") (EApp (EVar "isLiteral") (EVar "r")))) (EApp (EVar "raisesUnsited") (EVar "l"))) (EApp (EVar "raisesUnsited") (EVar "r"))))
(DFunDef false "raisesUnsited" ((PVar "e")) (EMatch (EApp (EVar "coreChildren") (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EVar "any") (EVar "raisesUnsited")) (EVar "kids"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "abortingExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "abortingExterns" () (EListLit (ELit (LString "panic")) (ELit (LString "indexError")) (ELit (LString "indexErrorAt")) (ELit (LString "sliceError")) (ELit (LString "stringSliceBytes"))))
(DTypeSig false "passesLambda" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "passesLambda" ((PVar "facts") (PVar "callee") (PVar "args")) (EBlock (DoLet false false (PVar "passes") (EIf (EFieldAccess (EVar "callee") "ceEntry") (EApp (EVar "passesNow") (EVar "facts")) (EVar "passesOn"))) (DoExpr (EApp (EApp (EVar "any") (ELam ((PVar "pair")) (EMatch (EVar "pair") (arm (PTuple (PCon "PVar" (PVar "v") PWild PWild) (PCon "CLam" PWild PWild)) () (EApp (EApp (EVar "passes") (EVar "v")) (EFieldAccess (EVar "callee") "ceBody"))) (arm PWild () (EVar "False"))))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "callee") "ceParams")) (EVar "args"))))))
(DTypeSig false "passesNow" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "passesNow" (PWild PWild (PCon "CLam" PWild PWild)) (EVar "False"))
(DFunDef false "passesNow" ((PVar "facts") (PVar "v") (PVar "e")) (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "buildsConstructor") (EVar "facts")) (EVar "e"))) (EApp (EApp (EVar "passedHere") (EVar "v")) (EVar "e"))) (EMatch (EApp (EVar "coreChildren") (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EVar "any") (EApp (EApp (EVar "passesNow") (EVar "facts")) (EVar "v"))) (EVar "kids"))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "passesOn" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "passesOn" ((PVar "v") (PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "passedHere") (EVar "v")) (EVar "e"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "passedHere" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "passedHere" ((PVar "v") (PCon "CApp" PWild (PVar "args") PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "arg")) (EBinOp "||" (EApp (EApp (EVar "namesVariable") (EVar "v")) (EVar "arg")) (EApp (EApp (EVar "lambdaReads") (EVar "v")) (EVar "arg"))))) (EVar "args")))
(DFunDef false "passedHere" (PWild PWild) (EVar "False"))
(DTypeSig false "lambdaReads" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "lambdaReads" ((PVar "v") (PCon "CLam" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "namesVariable") (EVar "v")) (EVar "e"))))) (EVar "False")) (EVar "body")))
(DFunDef false "lambdaReads" (PWild PWild) (EVar "False"))
(DTypeSig false "namesVariable" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "namesVariable" ((PVar "v") (PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "v")))
(DFunDef false "namesVariable" (PWild PWild) (EVar "False"))
(DTypeSig false "isTupleSite" (TyFun (TyCon "Site") (TyFun (TyCon "Callee") (TyCon "Bool"))))
(DFunDef false "isTupleSite" ((PCon "SiteTuple" (PVar "n")) (PVar "callee")) (EBinOp "==" (EApp (EVar "tupleArity") (EFieldAccess (EVar "callee") "ceBody")) (EApp (EVar "Some") (EVar "n"))))
(DFunDef false "isTupleSite" (PWild PWild) (EVar "False"))
(DTypeSig false "settlesDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Site") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))))
(DFunDef false "settlesDecision" ((PVar "facts") (PVar "scope") (PCon "SiteScrutinee" (PVar "arms") (PVar "tree")) (PVar "callee") (PVar "args")) (EBinOp "&&" (EBinOp "||" (EFieldAccess (EVar "callee") "ceBranches") (EApp (EApp (EVar "buildsConstructor") (EVar "facts")) (EFieldAccess (EVar "callee") "ceBody"))) (EApp (EApp (EApp (EVar "outerGone") (EVar "arms")) (EVar "tree")) (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args"))) (EVar "arms")) (EApp (EVar "markFails") (EVar "tree")))))))
(DFunDef false "settlesDecision" (PWild PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "outerGone" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "outerGone" ((PVar "arms") (PVar "tree") (PVar "result")) (EIf (EApp (EVar "treeMarked") (EApp (EVar "markFails") (EVar "tree"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "carriesMark") (EVar "n"))))) (EVar "False")) (EVar "result"))) (EMatch (EVar "result") (arm (PCon "CDecision" PWild (PVar "arms2") PWild) () (EBinOp "/=" (EApp (EVar "length") (EVar "arms2")) (EApp (EVar "length") (EVar "arms")))) (arm PWild () (EVar "True")))))
(DTypeSig false "carriesMark" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "carriesMark" ((PCon "CDecision" PWild PWild (PVar "tree"))) (EApp (EVar "treeMarked") (EVar "tree")))
(DFunDef false "carriesMark" (PWild) (EVar "False"))
(DTypeSig false "markLoc" (TyCon "Loc"))
(DFunDef false "markLoc" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString "$inl-outer"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "markFails" (TyFun (TyCon "CTree") (TyCon "CTree")))
(DFunDef false "markFails" () (EApp (EVar "mapFails") (ELam (PWild) (EApp (EVar "NoArm") (EVar "markLoc")))))
(DTypeSig false "mapFails" (TyFun (TyFun (TyCon "FailSite") (TyCon "FailSite")) (TyFun (TyCon "CTree") (TyCon "CTree"))))
(DFunDef false "mapFails" ((PVar "f") (PCon "CTFail" (PVar "site"))) (EApp (EVar "CTFail") (EApp (EVar "f") (EVar "site"))))
(DFunDef false "mapFails" ((PVar "f") (PCon "CTGuard" (PVar "i") (PVar "t"))) (EApp (EApp (EVar "CTGuard") (EVar "i")) (EApp (EApp (EVar "mapFails") (EVar "f")) (EVar "t"))))
(DFunDef false "mapFails" ((PVar "f") (PCon "CTSwitch" (PVar "branches") (PVar "dflt"))) (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EVar "map") (EApp (EVar "mapBranchFails") (EVar "f"))) (EVar "branches"))) (EApp (EApp (EVar "mapFails") (EVar "f")) (EVar "dflt"))))
(DFunDef false "mapFails" ((PVar "f") (PCon "CTDrop" (PVar "t"))) (EApp (EVar "CTDrop") (EApp (EApp (EVar "mapFails") (EVar "f")) (EVar "t"))))
(DFunDef false "mapFails" (PWild (PAs "t" (PCon "CTLeaf" PWild))) (EVar "t"))
(DTypeSig false "mapBranchFails" (TyFun (TyFun (TyCon "FailSite") (TyCon "FailSite")) (TyFun (TyCon "CTBranch") (TyCon "CTBranch"))))
(DFunDef false "mapBranchFails" ((PVar "f") (PCon "CTBranch" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "CTBranch") (EVar "h")) (EApp (EApp (EVar "mapFails") (EVar "f")) (EVar "t"))))
(DTypeSig false "treeFails" (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "FailSite"))))
(DFunDef false "treeFails" ((PCon "CTFail" (PVar "site"))) (EListLit (EVar "site")))
(DFunDef false "treeFails" ((PCon "CTGuard" PWild (PVar "t"))) (EApp (EVar "treeFails") (EVar "t")))
(DFunDef false "treeFails" ((PCon "CTSwitch" (PVar "branches") (PVar "dflt"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "branchFails")) (EVar "branches")) (EApp (EVar "treeFails") (EVar "dflt"))))
(DFunDef false "treeFails" ((PCon "CTDrop" (PVar "t"))) (EApp (EVar "treeFails") (EVar "t")))
(DFunDef false "treeFails" ((PCon "CTLeaf" PWild)) (EListLit))
(DTypeSig false "branchFails" (TyFun (TyCon "CTBranch") (TyApp (TyCon "List") (TyCon "FailSite"))))
(DFunDef false "branchFails" ((PCon "CTBranch" PWild (PVar "t"))) (EApp (EVar "treeFails") (EVar "t")))
(DTypeSig false "treeMarked" (TyFun (TyCon "CTree") (TyCon "Bool")))
(DFunDef false "treeMarked" ((PVar "tree")) (EApp (EApp (EVar "any") (EVar "isMark")) (EApp (EVar "treeFails") (EVar "tree"))))
(DTypeSig false "isMark" (TyFun (TyCon "FailSite") (TyCon "Bool")))
(DFunDef false "isMark" ((PCon "NoArm" (PVar "l"))) (EBinOp "==" (EVar "l") (EVar "markLoc")))
(DFunDef false "isMark" (PWild) (EVar "False"))
(DTypeSig false "buildsConstructor" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "buildsConstructor" ((PVar "facts") (PCon "CVar" (PVar "c") PWild)) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c"))))
(DFunDef false "buildsConstructor" ((PVar "facts") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) PWild PWild)) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c"))))
(DFunDef false "buildsConstructor" (PWild PWild) (EVar "False"))
(DTypeSig false "returnsRaw32" (TyFun (TyCon "Callee") (TyCon "Bool")))
(DFunDef false "returnsRaw32" ((PVar "callee")) (EMatch (EFieldAccess (EVar "callee") "ceSigned") (arm (PCon "Some" (PCon "RTU32")) () (EVar "True")) (arm (PCon "Some" (PCon "RTI32")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "tupleArity" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "tupleArity" ((PCon "CTuple" (PVar "es"))) (EApp (EVar "Some") (EApp (EVar "length") (EVar "es"))))
(DFunDef false "tupleArity" ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "CSExpr" (PCon "CTuple" (PVar "es")))) () (EApp (EVar "Some") (EApp (EVar "length") (EVar "es")))) (arm PWild () (EVar "None"))))
(DFunDef false "tupleArity" (PWild) (EVar "None"))
(DTypeSig false "settledByLiterals" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))
(DFunDef false "settledByLiterals" ((PVar "facts") (PVar "scope") (PVar "callee") (PVar "args")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "callee") "ceBranches") (EApp (EApp (EVar "hasIf") (EFieldAccess (EVar "facts") "store")) (EFieldAccess (EVar "callee") "ceBody"))) (EApp (EApp (EVar "any") (EVar "isLiteral")) (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "hasIf") (EFieldAccess (EVar "facts") "store")) (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args")))))))
(DTypeSig false "trialBlock" (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "trialBlock" ((PVar "callee") (PVar "args")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "body")) (EApp (EApp (EVar "expansion") (ELit (LString "$inl"))) (EVar "callee"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "callBlock") (ELit (LString "$inl"))) (EApp (EVar "Some") (EVar "noDeclLoc"))) (EVar "params")) (EVar "args")) (EVar "body")))))
(DTypeSig false "isLiteral" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isLiteral" ((PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isLiteral" (PWild) (EVar "False"))
(DTypeSig false "hasBranch" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "hasBranch" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isBranch") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isBranch" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isBranch" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBranch" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBranch" (PWild) (EVar "False"))
(DTypeSig false "visitSite" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "visitSite" ((PVar "inliner") (PVar "spent") (PVar "scope") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "visit") (EVar "inliner")) (ELit (LInt 0))) (EVar "spent")) (EVar "scope")) (EApp (EApp (EVar "holdParts") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "e"))))
(DTypeSig false "visit" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "plainCall") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EVar "lookupFunction") (EVar "inliner")) (EVar "scope")) (EVar "f"))) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CMethod" (PVar "name") (PVar "ev")) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "plainCall") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EVar "lookupEntry") (EVar "inliner")) (EVar "name")) (EVar "ev"))) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "f") (PVar "routes")) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "plainCall") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EApp (EVar "lookupDictCallee") (EVar "inliner")) (EVar "scope")) (EVar "f")) (EApp (EVar "length") (EVar "routes")))) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EIf (EApp (EApp (EVar "any") (EVar "destructuresCall")) (EVar "stmts")) (EApp (EVar "CBlock") (EApp (EApp (EApp (EApp (EApp (EVar "destructuredStmts") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "stmts"))) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PCon "CLet" (PCon "False") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "destructured") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "pat")) (EVar "rhs"))) (EVar "body")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scrutinized") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EVar "lookupFunction") (EVar "inliner")) (EVar "scope")) (EVar "f"))) (EVar "args")) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CApp" (PCon "CMethod" (PVar "name") (PVar "ev")) (PVar "args") PWild) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scrutinized") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EVar "lookupEntry") (EVar "inliner")) (EVar "name")) (EVar "ev"))) (EVar "args")) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CApp" (PCon "CDict" (PVar "f") (PVar "routes")) (PVar "args") PWild) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scrutinized") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EApp (EVar "lookupDictCallee") (EVar "inliner")) (EVar "scope")) (EVar "f")) (EApp (EVar "length") (EVar "routes")))) (EVar "args")) (EVar "e")))
(DFunDef false "visit" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "plainCall" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "Callee")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "plainCall" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "found" (PCon "Some" PWild)) (PCon "CApp" (PVar "f") (PVar "args") (PVar "call"))) (EBlock (DoLet false false (PVar "settled") (EApp (EApp (EVar "map") (EApp (EApp (EVar "asideArg") (EVar "inliner")) (EVar "scope"))) (EVar "args"))) (DoExpr (EApp (EApp (EVar "optionOr") (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EVar "settled")) (EVar "call"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "SitePlain")) (EVar "call")) (EVar "found")) (EVar "settled"))))))
(DFunDef false "plainCall" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "asideArg" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "asideArg" ((PVar "inliner") (PVar "scope") (PVar "arg")) (EIf (EUnOp "!" (EFieldAccess (EVar "inliner") "inTrial")) (EVar "arg") (EIf (EVar "otherwise") (EMatch (EVar "arg") (arm (PCon "CLam" (PVar "pats") (PVar "body")) () (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EApp (EVar "asideTerm") (EFieldAccess (EVar "inliner") "inFacts")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "scope"))) (EVar "body")))) (arm PWild () (EApp (EApp (EApp (EVar "asideTerm") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "arg")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "asideTerm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "asideTerm" ((PVar "facts") (PVar "scope") (PVar "e")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "standsForLarge") (EFieldAccess (EVar "facts") "store")) (EVar "asideNodes")) (EVar "e"))) (EVar "e") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "settled") (EApp (EApp (EApp (EVar "settle") (EVar "facts")) (EVar "scope")) (EVar "e"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "hidesRoot") (EVar "facts")) (EVar "scope")) (EApp (EApp (EVar "opened") (EFieldAccess (EVar "facts") "store")) (EVar "settled"))) (EApp (EApp (EVar "setAside") (EFieldAccess (EVar "facts") "store")) (EVar "settled")) (EVar "e")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "asideNodes" (TyCon "Int"))
(DFunDef false "asideNodes" () (ELit (LInt 32)))
(DTypeSig false "hidesRoot" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "hidesRoot" ((PVar "facts") (PVar "scope") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "CSExpr" (PVar "result"))) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EApp (EApp (EVar "map") (EVar "stmtPat")) (EVar "stmts"))) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EVar "hidesRoot") (EVar "facts")) (EVar "inner")) (EApp (EApp (EVar "opened") (EFieldAccess (EVar "facts") "store")) (EVar "result")))))) (arm PWild () (EVar "False"))))
(DFunDef false "hidesRoot" ((PVar "facts") (PVar "scope") (PCon "CIf" PWild (PVar "yes") (PVar "no"))) (EBinOp "||" (EApp (EApp (EApp (EVar "hidesResult") (EVar "facts")) (EVar "scope")) (EVar "yes")) (EApp (EApp (EApp (EVar "hidesResult") (EVar "facts")) (EVar "scope")) (EVar "no"))))
(DFunDef false "hidesRoot" ((PVar "facts") (PVar "scope") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EVar "any") (EApp (EApp (EVar "hidesArm") (EVar "facts")) (EVar "scope"))) (EVar "arms")))
(DFunDef false "hidesRoot" ((PVar "facts") PWild (PCon "CApp" (PCon "CVar" (PVar "f") PWild) PWild PWild)) (EApp (EVar "isNone") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "f"))))
(DFunDef false "hidesRoot" (PWild PWild (PCon "CApp" PWild PWild PWild)) (EVar "True"))
(DFunDef false "hidesRoot" (PWild PWild (PCon "CBinPrim" PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "hidesRoot" (PWild PWild (PCon "CUnOp" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "hidesRoot" (PWild PWild (PCon "CFieldAccess" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "hidesRoot" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "stmtPat" (TyFun (TyCon "CStmt") (TyCon "Pat")))
(DFunDef false "stmtPat" ((PCon "CSLet" PWild (PVar "pat") PWild)) (EVar "pat"))
(DFunDef false "stmtPat" (PWild) (EVar "PWild"))
(DTypeSig false "hidesArm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyCon "Bool")))))
(DFunDef false "hidesArm" ((PVar "facts") (PVar "scope") (PCon "CArm" (PVar "pat") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "hidesResult") (EVar "facts")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "scope"))) (EVar "body")))
(DFunDef false "hidesArm" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "hidesResult" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "hidesResult" ((PVar "facts") (PVar "scope") (PVar "e")) (EMatch (EApp (EApp (EVar "opened") (EFieldAccess (EVar "facts") "store")) (EVar "e")) (arm (PCon "CVar" (PVar "x") PWild) () (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "x"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "facts") "values")))))) (arm (PCon "CLit" PWild) () (EVar "True")) (arm (PCon "CBlock" (PVar "stmts")) () (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "CSExpr" (PVar "result"))) () (EApp (EApp (EApp (EVar "hidesResult") (EVar "facts")) (EApp (EApp (EVar "bindPats") (EApp (EApp (EVar "map") (EVar "stmtPat")) (EVar "stmts"))) (EVar "scope"))) (EVar "result"))) (arm PWild () (EVar "False")))) (arm (PVar "result") () (EApp (EApp (EApp (EVar "hidesRoot") (EVar "facts")) (EVar "scope")) (EVar "result")))))
(DTypeSig false "scrutinized" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "Callee")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))))
(DFunDef false "scrutinized" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "found") (PVar "args") (PAs "e" (PCon "CDecision" (PCon "CApp" PWild PWild (PVar "call")) (PVar "arms") (PVar "tree")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "block")) (EApp (EApp (EApp (EVar "CDecision") (EVar "block")) (EVar "arms")) (EVar "tree")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EVar "SiteScrutinee") (EVar "arms")) (EVar "tree"))) (EVar "call")) (EVar "found")) (EVar "args")))))
(DFunDef false "scrutinized" (PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "destructuredStmts" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))))
(DFunDef false "destructuredStmts" ((PVar "inliner") (PVar "depth") (PVar "spent")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "s") (PCons (PCon "CSLet" (PCon "False") (PVar "pat") (PVar "rhs")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "destructured") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "s")) (EVar "pat")) (EVar "rhs"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "rest")))) (clause ((PVar "s") (PCons (PAs "stmt" (PCon "CSLet" (PCon "True") (PVar "pat") PWild)) (PVar "rest"))) (EBinOp "::" (EVar "stmt") (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "rest")))) (clause ((PVar "s") (PCons (PVar "stmt") (PVar "rest"))) (EBinOp "::" (EVar "stmt") (EApp (EApp (EVar "go") (EVar "s")) (EVar "rest")))))) (EVar "go")))
(DTypeSig false "destructuresCall" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "destructuresCall" ((PCon "CSLet" (PCon "False") (PCon "PTuple" PWild) (PCon "CApp" (PCon "CVar" PWild PWild) PWild PWild))) (EVar "True"))
(DFunDef false "destructuresCall" (PWild) (EVar "False"))
(DTypeSig false "destructured" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "destructured" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PCon "PTuple" (PVar "pats")) (PAs "rhs" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") (PVar "call")))) (EIf (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats")) (EApp (EApp (EVar "optionOr") (EVar "rhs")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EVar "SiteTuple") (EApp (EVar "length") (EVar "pats")))) (EVar "call")) (EApp (EApp (EApp (EVar "lookupFunction") (EVar "inliner")) (EVar "scope")) (EVar "f"))) (EVar "args"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "destructured" (PWild PWild PWild PWild PWild (PVar "rhs")) (EVar "rhs"))
(DTypeSig false "lookupFunction" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Callee"))))))
(DFunDef false "lookupFunction" ((PVar "inliner") (PVar "scope") (PVar "f")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EVar "None") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "inliner") "inCallees")) (arm (PCon "Some" (PVar "callee")) () (EApp (EVar "Some") (EVar "callee"))) (arm (PCon "None") () (EApp (EApp (EVar "foreignFunction") (EVar "inliner")) (EVar "f"))))))
(DTypeSig false "foreignFunction" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Callee")))))
(DFunDef false "foreignFunction" ((PVar "inliner") (PVar "f")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeign"))) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedBody") (EFieldAccess (EVar "inliner") "inLinked")) (EVar "f"))) (ELam ((PVar "bind")) (EApp (EApp (EVar "omLookup") (EVar "f")) (EApp (EApp (EApp (EApp (EApp (EVar "calleeRow") (EVar "omEmpty")) (EFieldAccess (EVar "inliner") "inTable")) (EFieldAccess (EVar "inliner") "inFacts")) (EVar "bind")) (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inForeign")) (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (EVar "found")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeign"))))) (DoExpr (EVar "found"))))))
(DTypeSig false "foreignDictCallee" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Callee"))))))
(DFunDef false "foreignDictCallee" ((PVar "inliner") (PVar "f")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeignDict"))) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedBody") (EFieldAccess (EVar "inliner") "inLinked")) (EVar "f"))) (ELam ((PVar "bind")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "unreadDictionaries") (EVar "bind"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "count") (PVar "stripped")) () (ELet false (PVar "row") (EApp (EApp (EApp (EApp (EApp (EVar "calleeRow") (EVar "omEmpty")) (EFieldAccess (EVar "inliner") "inTable")) (EFieldAccess (EVar "inliner") "inFacts")) (EVar "stripped")) (EVar "omEmpty")) (EApp (EApp (EVar "map") (ELam ((PVar "callee")) (ETuple (EVar "count") (EVar "callee")))) (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "row"))))))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inForeignDict")) (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (EVar "found")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeignDict"))))) (DoExpr (EVar "found"))))))
(DTypeSig false "foreignEntry" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Callee"))))))
(DFunDef false "foreignEntry" ((PVar "inliner") (PVar "method") (PVar "word")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "entryRowKey") (EVar "method")) (EVar "word"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeignEntries"))) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "exposed") (EApp (EApp (EVar "linkedEntryBody") (EFieldAccess (EVar "inliner") "inLinked")) (EApp (EApp (EVar "entryArityKey") (EVar "method")) (EVar "word")))) (DoLet false false (PVar "found") (EMatch (EVar "exposed") (arm (PCon "Some" (PList (PVar "ent"))) () (EApp (EApp (EVar "omLookup") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "entryRow") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "omEmpty")) (EVar "ent")) (EVar "omEmpty")))) (arm (PCon "Some" (PVar "ents")) () (EApp (EApp (EVar "omLookup") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "clausesRow") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "key")) (EApp (EVar "reverseL") (EVar "ents"))) (EVar "omEmpty")))) (arm (PCon "None") () (EVar "None")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inForeignEntries")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "found")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeignEntries"))))) (DoExpr (EVar "found"))))))))
(DTypeSig false "lookupDictCallee" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Callee")))))))
(DFunDef false "lookupDictCallee" ((PVar "inliner") (PVar "scope") (PVar "f") (PVar "count")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EVar "None") (EBlock (DoLet false false (PVar "row") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "inliner") "inDictCallees")) (arm (PCon "Some" (PVar "own")) () (EApp (EVar "Some") (EVar "own"))) (arm (PCon "None") () (EApp (EApp (EVar "foreignDictCallee") (EVar "inliner")) (EVar "f"))))) (DoExpr (EMatch (EVar "row") (arm (PCon "Some" (PTuple (PVar "n") (PVar "callee"))) ((GBool (EBinOp "==" (EVar "n") (EVar "count")))) (EApp (EVar "Some") (EVar "callee"))) (arm PWild () (EVar "None")))))))
(DTypeSig false "lookupEntry" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyApp (TyCon "Option") (TyCon "Callee"))))))
(DFunDef false "lookupEntry" ((PVar "inliner") (PVar "method") (PVar "ev")) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" PWild (PVar "word") PWild PWild) () (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EFieldAccess (EVar "ev") "mePrereqs")) (EApp (EVar "isEmpty") (EFieldAccess (EVar "ev") "meContext"))) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "entryRowKey") (EVar "method")) (EVar "word"))) (EFieldAccess (EVar "inliner") "inEntries")) (arm (PCon "Some" (PVar "callee")) () (EApp (EVar "Some") (EVar "callee"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "foreignEntry") (EVar "inliner")) (EVar "method")) (EVar "word")))) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig false "inlineAt" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Site") (TyFun (TyCon "CallSite") (TyFun (TyApp (TyCon "Option") (TyCon "Callee")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "CExpr")))))))))))
(DFunDef false "inlineAt" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "site") (PVar "call") (PVar "found") (PVar "args")) (EIf (EUnOp "!" (EFieldAccess (EVar "inliner") "inTrial")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "trialCall") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "site")) (EVar "call")) (EVar "found")) (EVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "admitted") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "found")) (EVar "args"))) (ELam ((PVar "callee")) (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EVar "profitable") (EVar "inliner")) (EVar "scope")) (EVar "site")) (EVar "call")) (EVar "callee")) (EVar "args")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "expand") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EVar "calleeAt") (EVar "call")) (EVar "callee"))) (EVar "args"))) (EIf (EFieldAccess (EVar "callee") "ceEntry") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "trialled") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EVar "calleeAt") (EVar "call")) (EVar "callee"))) (EVar "args")) (EVar "None")))))))
(DTypeSig false "calleeAt" (TyFun (TyCon "CallSite") (TyFun (TyCon "Callee") (TyCon "Callee"))))
(DFunDef false "calleeAt" ((PCon "CallSite" PWild PWild (PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild)) (PVar "callee")) (EVar "callee"))
(DFunDef false "calleeAt" ((PCon "CallSite" PWild PWild (PVar "loc")) (PVar "callee")) (ERecordUpdate (EVar "callee") ((fa "ceBody" (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EFieldAccess (EVar "callee") "ceBody"))))))
(DTypeSig false "inheritCalls" (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "inheritCalls" (PWild (PAs "e" (PCon "CLam" PWild PWild))) (EVar "e"))
(DFunDef false "inheritCalls" ((PVar "loc") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EApp (EVar "inheritValue") (EVar "loc"))) (EVar "binds"))) (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "body"))))
(DFunDef false "inheritCalls" ((PVar "loc") (PCon "CApp" (PVar "head") (PVar "args") (PCon "CallSite" (PVar "mode") (PVar "tail") (PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild)))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "head"))) (EApp (EApp (EVar "map") (EApp (EVar "inheritCalls") (EVar "loc"))) (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "tail")) (EVar "loc"))))
(DFunDef false "inheritCalls" ((PVar "loc") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "l"))) (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "r"))) (EVar "tag")) (EApp (EApp (EVar "siteOr") (EVar "loc")) (EVar "site"))))
(DFunDef false "inheritCalls" ((PVar "loc") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "x"))) (EVar "tag")) (EApp (EApp (EVar "siteOr") (EVar "loc")) (EVar "site"))))
(DFunDef false "inheritCalls" ((PVar "loc") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EVar "mapChildren") (EApp (EVar "inheritCalls") (EVar "loc"))) (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EApp (EApp (EVar "mapFails") (EApp (EVar "failAt") (EVar "loc"))) (EVar "tree")))))
(DFunDef false "inheritCalls" ((PVar "loc") (PVar "e")) (EApp (EApp (EVar "mapChildren") (EApp (EVar "inheritCalls") (EVar "loc"))) (EVar "e")))
(DTypeSig false "siteOr" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "siteOr" ((PVar "outer") (PVar "site")) (EIf (EApp (EVar "unsited") (EVar "site")) (EVar "outer") (EVar "site")))
(DTypeSig false "failAt" (TyFun (TyCon "Loc") (TyFun (TyCon "FailSite") (TyCon "FailSite"))))
(DFunDef false "failAt" ((PVar "loc") (PCon "NoArm" (PVar "site"))) (EApp (EVar "NoArm") (EApp (EApp (EVar "siteOr") (EVar "loc")) (EVar "site"))))
(DFunDef false "failAt" ((PVar "loc") (PCon "LetRefuted" (PVar "site"))) (EApp (EVar "LetRefuted") (EApp (EApp (EVar "siteOr") (EVar "loc")) (EVar "site"))))
(DFunDef false "failAt" ((PVar "loc") (PCon "VariantMiss" (PVar "site") (PVar "con"))) (EApp (EApp (EVar "VariantMiss") (EApp (EApp (EVar "siteOr") (EVar "loc")) (EVar "site"))) (EVar "con")))
(DTypeSig false "inheritValue" (TyFun (TyCon "Loc") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "inheritValue" ((PVar "loc") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "rhs"))) (PVar "site") (PVar "id"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EListLit)) (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "rhs"))))) (EVar "site")) (EVar "id")))
(DFunDef false "inheritValue" (PWild (PVar "bind")) (EVar "bind"))
(DTypeSig false "admitted" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "Callee")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "Callee")))))))))
(DFunDef false "admitted" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "found") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EApp (EVar "hasRoom") (EVar "depth")) (EVar "spent")) (EVar "found") (EVar "None"))) (ELam ((PVar "callee")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EFieldAccess (EVar "callee") "ceParams")) (EApp (EVar "length") (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EFieldAccess (EVar "callee") "ceFree")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "fallsThrough") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "callee")) (EVar "args")))) (EApp (EVar "Some") (EVar "callee")) (EVar "None")))))
(DTypeSig false "trialCall" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Site") (TyFun (TyCon "CallSite") (TyFun (TyApp (TyCon "Option") (TyCon "Callee")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "CExpr")))))))))))
(DFunDef false "trialCall" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PCon "SitePlain") (PVar "call") (PVar "found") (PVar "args")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "inliner") "inPath"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EUnOp "!" (EFieldAccess (EVar "inliner") "inOrdinal"))))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inOrdinal")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "inliner") "inOrdinal")) (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inRefused"))) (EVar "None") (EApp (EApp (EVar "map") (ELam ((PVar "callee")) (EApp (EApp (EApp (EVar "settle") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsettled") (ERecordUpdate (EVar "inliner") ((fa "inPath" (EVar "key"))))) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EVar "paramMark") (EVar "key"))) (EApp (EApp (EVar "calleeAt") (EVar "call")) (EVar "callee"))) (EVar "args"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "admitted") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "found")) (EVar "args")))))))
(DFunDef false "trialCall" (PWild PWild PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "takesUnwrap" (TyFun (TyCon "Inliner") (TyFun (TyCon "Callee") (TyCon "Bool"))))
(DFunDef false "takesUnwrap" ((PVar "inliner") (PVar "callee")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "inliner") "inReach") (EVar "ThroughWrappers")) (EFieldAccess (EVar "callee") "ceUnwraps")))
(DTypeSig false "trialled" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "CExpr")))))))))
(DFunDef false "trialled" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "callee") (PVar "args")) (ELetGroup ((lgb "numbered" (clause () (EUnOp "!" (EFieldAccess (EVar "inliner") "inFresh")))) (lgb "opened" (clause () (EUnOp "!" (EVar "spent")))) (lgb "run" (clause ((PVar "refused") (PVar "runs")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inFresh")) (EVar "numbered"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "spent")) (EVar "opened"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inRefused")) (EVar "refused"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inTrial")) (EVar "True"))) (DoLet false false (PVar "raw") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsettled") (ERecordUpdate (EVar "inliner") ((fa "inPath" (EVar "trialRoot"))))) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "noDeclLoc")) (EVar "callee")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inTrial")) (EVar "False"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "settle") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "raw"))) (DoExpr (EMatch (EApp (EVar "paramMarks") (EVar "out")) (arm (PList) () (EIf (EApp (EApp (EApp (EApp (EVar "paysOff") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "callee")) (EApp (EApp (EVar "allocations") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "raw"))) (EApp (EApp (EVar "allocations") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "out"))) (EApp (EVar "Some") (EApp (EApp (EVar "holdAll") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "out"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inFresh")) (EVar "numbered"))) (DoExpr (EVar "None"))))) (arm (PVar "marks") () (EIf (EBinOp ">" (EVar "runs") (ELit (LInt 1))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "omFromNames") (EVar "marks")) (EVar "refused"))) (EBinOp "-" (EVar "runs") (ELit (LInt 1)))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inFresh")) (EVar "numbered"))) (DoExpr (EVar "None"))))))))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "allocations") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args"))) (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "hasCall") (EFieldAccess (EVar "callee") "ceBody")))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "run") (EVar "omEmpty")) (EVar "trialRuns")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "trialRuns" (TyCon "Int"))
(DFunDef false "trialRuns" () (ELit (LInt 4)))
(DTypeSig false "trialRoot" (TyCon "String"))
(DFunDef false "trialRoot" () (ELit (LString "$inl-param:t")))
(DTypeSig false "paramMark" (TyFun (TyCon "String") (TyCon "Loc")))
(DFunDef false "paramMark" ((PVar "key")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "key")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "paramMarks" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "paramMarks" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "++" (EApp (EVar "decisionMarks") (EVar "n")) (EVar "acc")))) (EListLit)) (EVar "e")))
(DTypeSig false "decisionMarks" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "decisionMarks" ((PCon "CDecision" PWild PWild (PVar "tree"))) (EApp (EVar "treeMarks") (EVar "tree")))
(DFunDef false "decisionMarks" (PWild) (EListLit))
(DTypeSig false "treeMarks" (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "treeMarks" ((PVar "tree")) (EApp (EApp (EVar "flatMap") (EVar "failKey")) (EApp (EVar "treeFails") (EVar "tree"))))
(DTypeSig false "failKey" (TyFun (TyCon "FailSite") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failKey" ((PCon "LetRefuted" (PCon "Loc" (PVar "key") PWild PWild PWild PWild))) (EIf (EApp (EApp (EVar "startsWith") (EVar "trialRoot")) (EVar "key")) (EListLit (EVar "key")) (EListLit)))
(DFunDef false "failKey" (PWild) (EListLit))
(DTypeSig false "paysOff" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Callee") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "paysOff" ((PVar "facts") (PVar "callee") (PVar "before") (PVar "after")) (EBinOp "||" (EBinOp "<" (EVar "after") (EVar "before")) (EBinOp "&&" (EBinOp "==" (EVar "after") (EVar "before")) (EApp (EApp (EVar "buildsConstructor") (EVar "facts")) (EFieldAccess (EVar "callee") "ceBody")))))
(DTypeSig false "hasCall" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "hasCall" ((PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isCall") (EVar "n"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "isCall" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isCall" ((PCon "CApp" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isCall" (PWild) (EVar "False"))
(DTypeSig false "hasRoom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "hasRoom" ((PVar "depth") (PVar "spent")) (EBinOp "||" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "&&" (EBinOp "<" (EVar "depth") (EVar "inlineDepth")) (EBinOp "<" (EUnOp "!" (EVar "spent")) (EVar "inlineSiteBudget")))))
(DTypeSig false "expand" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))))))
(DFunDef false "expand" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "callee") (PVar "args")) (EBlock (DoLet false false (PVar "block") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsettled") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "noDeclLoc")) (EVar "callee")) (EVar "args"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "settle") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "block"))) (DoExpr (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "holdAll") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "out")) (EVar "out")))))
(DTypeSig false "unsettled" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Loc") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr")))))))))
(DFunDef false "unsettled" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "fail") (PVar "callee") (PVar "args")) (EBlock (DoLet false false (PVar "budget") (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "Ref") (ELit (LInt 0))) (EVar "spent"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "budget")) (EBinOp "+" (EUnOp "!" (EVar "budget")) (ELit (LInt 1))))) (DoLet false false (PVar "n") (EUnOp "!" (EFieldAccess (EVar "inliner") "inFresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inFresh")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoLet false false (PVar "suffix") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "inlineMarker"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "inliner") "inRound"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "ownerTag") (EVar "inliner")))) (ELit (LString "")))) (DoLet false false (PTuple (PVar "params") (PVar "body")) (EApp (EApp (EVar "expansion") (EVar "suffix")) (EVar "callee"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EVar "params")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "callBlock") (EVar "suffix")) (EIf (EApp (EApp (EVar "takesUnwrap") (EVar "inliner")) (EVar "callee")) (EVar "None") (EApp (EVar "Some") (EVar "fail")))) (EVar "params")) (EVar "args")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "visit") (ERecordUpdate (EVar "inliner") ((fa "inOrdinal" (EApp (EVar "Ref") (ELit (LInt 0))))))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "budget"))) (EVar "inner")) (EVar "body"))))))
(DTypeSig false "settle" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "settle" ((PVar "facts") (PVar "scope") (PVar "block")) (EBlock (DoLet false false (PVar "once") (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EVar "block"))) (DoLet false false (PVar "moved") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "flat") (EApp (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "tidy") (EFieldAccess (EVar "facts") "store")) (EVar "moved"))) (EVar "once"))) (DoLet false false (PVar "settled") (EIf (EBinOp "==" (EUnOp "!" (EVar "moved")) (ELit (LInt 0))) (EVar "once") (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EVar "flat")))) (DoExpr (EMatch (EApp (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "tidy") (EFieldAccess (EVar "facts") "store")) (EApp (EVar "Ref") (ELit (LInt 0))))) (EVar "settled")) (arm (PCon "CBlock" (PList (PCon "CSExpr" (PVar "only")))) () (EApp (EApp (EVar "opened") (EFieldAccess (EVar "facts") "store")) (EVar "only"))) (arm (PVar "other") () (EVar "other"))))))
(DTypeSig false "tidy" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "tidy" ((PVar "st") (PVar "moved") (PCon "CBlock" (PList (PCon "CSExpr" (PVar "e"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moved")) (EBinOp "+" (EUnOp "!" (EVar "moved")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "opened") (EVar "st")) (EVar "e")))))
(DFunDef false "tidy" ((PVar "st") (PVar "moved") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "floated") (EVar "st")) (EVar "moved")) (EVar "stmts"))))
(DFunDef false "tidy" ((PVar "st") (PVar "moved") (PAs "e" (PCon "CVar" PWild (PCon "ALocal" PWild PWild)))) (EApp (EApp (EApp (EVar "tidyHeld") (EVar "st")) (EVar "moved")) (EVar "e")))
(DFunDef false "tidy" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "tidyHeld" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "tidyHeld" ((PVar "st") (PVar "moved") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "walkHeld") (EVar "st")) (ELam ((PVar "h")) (EFieldAccess (EVar "h") "heTidied"))) (ELam ((PVar "own")) (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "tidy") (EVar "st")) (EVar "own"))))) (EVar "moved")) (EVar "e")))
(DTypeSig false "floated" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "floated" ((PVar "st") (PVar "moved") (PVar "stmts")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "stmt" (PCon "CSLet" (PCon "False") (PVar "pat") (PCon "CBlock" (PVar "inner")))) (PVar "rest"))) (EBlock (DoLet false false (PVar "after") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "floatable") (EVar "st")) (EVar "inner")) (arm (PCon "Some" (PTuple (PVar "lead") (PVar "e"))) ((GBool (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "readsBound") (EVar "st")) (EApp (EVar "bindersOf") (EVar "lead"))) (EVar "pat")) (EVar "rest"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moved")) (EBinOp "+" (EUnOp "!" (EVar "moved")) (ELit (LInt 1))))) (DoExpr (EBinOp "++" (EVar "lead") (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "e")) (EVar "after")))))) (arm PWild () (EBinOp "::" (EVar "stmt") (EVar "after"))))))) (clause ((PCons (PVar "stmt") (PVar "rest"))) (EBinOp "::" (EVar "stmt") (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "stmts"))))
(DTypeSig false "bindersOf" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "bindersOf" ((PVar "stmts")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "stmtBinders")) (EVar "stmts"))) (EVar "omEmpty")))
(DTypeSig false "floatable" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr"))))))
(DFunDef false "floatable" ((PVar "st") (PVar "inner")) (EMatch (EApp (EVar "reverseL") (EVar "inner")) (arm (PCons (PCon "CSExpr" (PVar "e")) (PAs "rest" (PCons PWild PWild))) () (EIf (EApp (EApp (EVar "all") (EVar "renamedStmt")) (EVar "rest")) (EApp (EVar "Some") (ETuple (EApp (EVar "reverseL") (EVar "rest")) (EApp (EApp (EVar "opened") (EVar "st")) (EVar "e")))) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig false "expansion" (TyFun (TyCon "String") (TyFun (TyCon "Callee") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "expansion" ((PVar "suffix") (PVar "callee")) (EMatch (EApp (EApp (EVar "renameBinders") (ELam ((PVar "x")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString "")))))) (EApp (EApp (EVar "CLam") (EFieldAccess (EVar "callee") "ceParams")) (EFieldAccess (EVar "callee") "ceBody"))) (arm (PCon "CLam" (PVar "params") (PVar "body")) () (ETuple (EVar "params") (EVar "body"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "inline: renaming a lambda gave another node (internal error)"))))))
(DTypeSig false "callBlock" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "callBlock" ((PVar "suffix") (PVar "fail") (PVar "params") (PVar "args") (PVar "body")) (EBlock (DoLet false false (PTuple (PVar "lets") (PVar "wrap")) (EApp (EApp (EApp (EApp (EVar "bindParams") (EVar "suffix")) (EVar "fail")) (EVar "params")) (EVar "args"))) (DoExpr (EApp (EVar "CBlock") (EBinOp "++" (EVar "lets") (EApp (EVar "statements") (EApp (EVar "wrap") (EVar "body"))))))))
(DTypeSig false "bindParams" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "bindParams" ((PVar "suffix") (PVar "fail")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PCons (PVar "pat") (PVar "pats")) (PCons (PVar "arg") (PVar "args"))) (EBlock (DoLet false false (PTuple (PVar "lets") (PVar "wrap")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "pats")) (EVar "args"))) (DoExpr (EMatch (EVar "pat") (arm (PCon "PCon" (PVar "c") PWild (PVar "subs")) () (EBlock (DoLet false false (PVar "tmp") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$arg")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "tmp")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "arg")) (EVar "lets")) (ELam ((PVar "body")) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "CVar") (EVar "tmp")) (EVar "AGlobal"))) (EListLit (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EListLit)) (EApp (EVar "wrap") (EVar "body"))))) (EMatch (EVar "fail") (arm (PCon "Some" (PVar "site")) () (EApp (EApp (EVar "CTSwitch") (EListLit (EApp (EApp (EVar "CTBranch") (EApp (EApp (EVar "HCon") (EVar "c")) (EApp (EVar "length") (EVar "subs")))) (EApp (EVar "CTLeaf") (ELit (LInt 0)))))) (EApp (EVar "CTFail") (EApp (EVar "LetRefuted") (EVar "site"))))) (arm (PCon "None") () (EApp (EVar "CTLeaf") (ELit (LInt 0))))))))))) (arm PWild () (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "arg")) (EVar "lets")) (EVar "wrap"))))))) (clause (PWild PWild PWild) (ETuple (EListLit) (ELam ((PVar "body")) (EVar "body")))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "statements" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CStmt"))))
(DFunDef false "statements" ((PCon "CBlock" (PVar "stmts"))) (EVar "stmts"))
(DFunDef false "statements" ((PVar "e")) (EListLit (EApp (EVar "CSExpr") (EVar "e"))))
(DTypeSig false "fallsThrough" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))
(DFunDef false "fallsThrough" ((PVar "facts") (PVar "scope") (PVar "callee") (PVar "args")) (EBinOp "&&" (EFieldAccess (EVar "callee") "ceFallsThrough") (EApp (EApp (EApp (EVar "mentions") (EFieldAccess (EVar "facts") "store")) (EListLit (EVar "fallthroughName"))) (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args"))))))
(DTypeSig true "skipOtherwise" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "skipOtherwise" ((PVar "e")) (EApp (EApp (EVar "rewriteExpr") (EVar "dropOtherwise")) (EVar "e")))
(DTypeSig false "dropOtherwise" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "dropOtherwise" ((PCon "CIf" (PCon "CVar" (PVar "o") PWild) (PVar "taken") PWild)) (EIf (EBinOp "==" (EVar "o") (EVar "coreOtherwise")) (EVar "taken") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "dropOtherwise" ((PVar "e")) (EVar "e"))
(DTypeSig false "calleeTable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Callee")))))))
(DFunDef false "calleeTable" ((PVar "noInline") (PVar "table") (PVar "facts") (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "excluded") (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "calleeRow") (EVar "excluded")) (EVar "table")) (EVar "facts")) (EVar "b")) (EVar "acc")))) (EVar "omEmpty")) (EVar "binds")))))
(DTypeSig false "calleeRow" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CBind") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Callee")) (TyApp (TyCon "OrdMap") (TyCon "Callee"))))))))
(DFunDef false "calleeRow" ((PVar "excluded") (PVar "table") (PVar "facts") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") (PVar "bid")) (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "excluded"))) (EMatch (EApp (EApp (EApp (EVar "oneClause") (EVar "facts")) (EVar "loc")) (EVar "clauses")) (arm (PCon "Some" (PCon "CClause" (PVar "pats") (PVar "body"))) () (EMatch (EApp (EApp (EApp (EVar "candidate") (EVar "facts")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PVar "callee")) () (EIf (EApp (EApp (EVar "elem") (EVar "name")) (EFieldAccess (EVar "callee") "ceFree")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ERecordUpdate (EVar "callee") ((fa "ceSigned" (EApp (EVar "signedReturn") (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid"))))))) (EVar "acc")))) (arm (PCon "None") () (EVar "acc")))) (arm (PCon "None") () (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "calleeRow" (PWild PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "dictCalleeTable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Int") (TyCon "Callee"))))))))
(DFunDef false "dictCalleeTable" ((PVar "noInline") (PVar "table") (PVar "facts") (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "excluded") (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EMatch (EApp (EVar "unreadDictionaries") (EVar "b")) (arm (PCon "Some" (PTuple (PVar "count") (PVar "stripped"))) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "calleeRow") (EVar "excluded")) (EVar "table")) (EVar "facts")) (EVar "stripped")) (EVar "omEmpty"))) (arm (PCon "Some" (PVar "callee")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "count") (EVar "callee"))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))) (arm (PCon "None") () (EVar "acc"))))) (EVar "omEmpty")) (EVar "binds")))))
(DTypeSig false "unreadDictionaries" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "CBind")))))
(DFunDef false "unreadDictionaries" ((PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") (PVar "bid"))) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EBlock (DoLet false false (PVar "count") (EApp (EVar "leadingDictParams") (EVar "pats"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "count") (ELit (LInt 0))) (EApp (EApp (EVar "all") (EApp (EVar "unreadIn") (EVar "count"))) (EVar "clauses"))) (EApp (EVar "Some") (ETuple (EVar "count") (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PCon "CClause" (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "CClause") (EApp (EApp (EVar "drop") (EVar "count")) (EVar "ps"))) (EVar "body")))) (EVar "clauses"))) (EVar "loc")) (EVar "bid")))) (EVar "None"))))) (arm (PList) () (EVar "None"))))
(DTypeSig false "unreadIn" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "unreadIn" ((PVar "count") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EVar "count")) (EApp (EVar "not") (EApp (EApp (EVar "readsDictionaries") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EApp (EApp (EVar "take") (EVar "count")) (EVar "pats")))) (EVar "body")))))
(DTypeSig false "readsDictionaries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "readsDictionaries" ((PVar "names") (PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "readsDictionaryHere") (EVar "names")) (EVar "e"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "readsDictionaryHere" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "readsDictionaryHere" ((PVar "names") (PCon "CMethod" PWild (PVar "ev"))) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "elem") (EVar "n")) (EVar "names")))) (EApp (EVar "givenNames") (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext"))))))
(DFunDef false "readsDictionaryHere" ((PVar "names") (PCon "CDict" PWild (PVar "routes"))) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "elem") (EVar "n")) (EVar "names")))) (EApp (EVar "givenNames") (EVar "routes"))))
(DFunDef false "readsDictionaryHere" ((PVar "names") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "readsDictionaryHere" (PWild PWild) (EVar "False"))
(DTypeSig false "oneClause" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyCon "CClause"))))))
(DFunDef false "oneClause" (PWild PWild (PList (PVar "clause"))) (EApp (EVar "Some") (EVar "clause")))
(DFunDef false "oneClause" ((PVar "facts") (PVar "loc") (PVar "clauses")) (EApp (EApp (EApp (EVar "mergedClauses") (EVar "facts")) (EVar "loc")) (EVar "clauses")))
(DTypeSig false "mergedClauses" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyCon "CClause"))))))
(DFunDef false "mergedClauses" ((PVar "facts") (PVar "loc") (PVar "clauses")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sharedArity") (EVar "clauses"))) (ELam ((PVar "arity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "testedColumn") (EVar "clauses")) (EVar "arity"))) (ELam ((PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "switchTree") (EVar "facts")) (EVar "loc")) (EApp (EApp (EVar "map") (EApp (EVar "clauseParam") (EVar "col"))) (EVar "clauses")))) (ELam ((PVar "tree")) (EIf (EBinOp "||" (EApp (EApp (EVar "any") (EVar "clauseReadsFallthrough")) (EVar "clauses")) (EApp (EApp (EVar "any") (EVar "takesDictionary")) (EVar "clauses"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "CClause") (EApp (EApp (EVar "map") (EApp (EVar "clauseParamVar") (EVar "clauses"))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "arity") (ELit (LInt 1))) true))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "CVar") (EApp (EVar "clauseParamName") (EVar "col"))) (EVar "AGlobal"))) (EApp (EApp (EVar "map") (EApp (EVar "clauseArm") (EVar "col"))) (EVar "clauses"))) (EVar "tree"))))))))))))
(DTypeSig false "sharedArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "sharedArity" ((PCons (PCon "CClause" (PVar "pats") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "length") (EVar "pats"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EVar "all") (ELam ((PCon "CClause" (PVar "ps") PWild)) (EBinOp "==" (EApp (EVar "length") (EVar "ps")) (EVar "n")))) (EVar "rest"))) (EApp (EVar "Some") (EVar "n")) (EVar "None")))))
(DFunDef false "sharedArity" ((PList)) (EVar "None"))
(DTypeSig false "testedColumn" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "testedColumn" ((PVar "clauses") (PVar "arity")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "i")) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EVar "isVariable") (EApp (EApp (EVar "clauseParam") (EVar "i")) (EVar "c")))))) (EVar "clauses")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "arity") (ELit (LInt 1))) true)) (arm (PList) () (EApp (EVar "Some") (ELit (LInt 0)))) (arm (PList (PVar "i")) () (EApp (EVar "Some") (EVar "i"))) (arm PWild () (EVar "None"))))
(DTypeSig false "isVariable" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isVariable" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isVariable" ((PCon "PWild")) (EVar "True"))
(DFunDef false "isVariable" (PWild) (EVar "False"))
(DTypeSig false "clauseParam" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Pat"))))
(DFunDef false "clauseParam" ((PVar "i") (PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EVar "optionOr") (EVar "PWild")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "pats"))))
(DTypeSig false "clauseParamName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "clauseParamName" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "$clause")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "clauseParamVar" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyCon "Pat"))))
(DFunDef false "clauseParamVar" ((PVar "clauses") (PVar "i")) (EBlock (DoLet false false (PVar "bid") (EApp (EApp (EVar "optionOr") (EVar "noBinderId")) (EApp (EApp (EVar "findMap") (ELam ((PVar "c")) (EApp (EVar "varBinder") (EApp (EApp (EVar "clauseParam") (EVar "i")) (EVar "c"))))) (EVar "clauses")))) (DoExpr (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "clauseParamName") (EVar "i"))) (EVar "noDeclLoc")) (EVar "bid")))))
(DTypeSig false "varBinder" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "BinderId"))))
(DFunDef false "varBinder" ((PCon "PVar" PWild PWild (PVar "bid"))) (EApp (EVar "Some") (EVar "bid")))
(DFunDef false "varBinder" (PWild) (EVar "None"))
(DTypeSig false "clauseArm" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "CArm"))))
(DFunDef false "clauseArm" ((PVar "col") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "lets") (EApp (EApp (EVar "flatMap") (EApp (EVar "paramLet") (EVar "col"))) (EApp (EVar "indexed") (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EVar "clauseParam") (EVar "col")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))) (EListLit)) (EIf (EApp (EVar "isEmpty") (EVar "lets")) (EVar "body") (EApp (EVar "CBlock") (EBinOp "++" (EVar "lets") (EApp (EVar "statements") (EVar "body")))))))))
(DTypeSig false "paramLet" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "paramLet" ((PVar "col") (PTuple (PVar "i") (PAs "pat" (PCon "PVar" PWild PWild PWild)))) (EIf (EBinOp "==" (EVar "i") (EVar "col")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EVar "CVar") (EApp (EVar "clauseParamName") (EVar "i"))) (EVar "AGlobal"))))))
(DFunDef false "paramLet" (PWild PWild) (EListLit))
(DTypeSig false "clauseReadsFallthrough" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "clauseReadsFallthrough" ((PCon "CClause" PWild (PVar "body"))) (EApp (EVar "readsFallthrough") (EVar "body")))
(DTypeSig false "takesDictionary" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "takesDictionary" ((PCon "CClause" (PVar "pats") PWild)) (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))))
(DTypeSig false "switchTree" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "CTree"))))))
(DFunDef false "switchTree" ((PVar "facts") (PVar "loc") (PVar "pats")) (ELetGroup ((lgb "go" (clause ((PVar "seen") (PVar "branches") (PCons (PTuple (PVar "i") (PVar "pat")) (PVar "rest"))) (EIf (EApp (EVar "isVariable") (EVar "pat")) (EApp (EVar "Some") (EIf (EApp (EVar "isEmpty") (EVar "branches")) (EApp (EVar "CTLeaf") (EVar "i")) (EApp (EApp (EVar "CTSwitch") (EApp (EVar "reverseL") (EVar "branches"))) (EApp (EVar "CTLeaf") (EVar "i"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "patternHead") (EVar "facts")) (EVar "pat"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "head")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "seen")) (EVar "branches")) (EVar "rest")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EApp (EApp (EVar "CTBranch") (EVar "head")) (EApp (EVar "CTLeaf") (EVar "i"))) (EVar "branches"))) (EVar "rest"))))))))) (clause ((PVar "seen") (PVar "branches") (PList)) (EIf (EApp (EApp (EVar "coversRoster") (EVar "facts")) (EVar "seen")) (EApp (EVar "Some") (EApp (EApp (EVar "CTSwitch") (EApp (EVar "reverseL") (EVar "branches"))) (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "loc"))))) (EVar "None"))))) (EApp (EApp (EApp (EVar "go") (EVar "omEmpty")) (EListLit)) (EApp (EVar "indexed") (EVar "pats")))))
(DTypeSig false "patternHead" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "CHead"))))))
(DFunDef false "patternHead" ((PVar "facts") (PCon "PCon" (PVar "c") PWild (PVar "subs"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "all") (EVar "isVariable")) (EVar "subs")) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EVar "length") (EVar "subs"))))) (EApp (EVar "Some") (ETuple (EVar "c") (EApp (EApp (EVar "HCon") (EVar "c")) (EApp (EVar "length") (EVar "subs"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "patternHead" (PWild PWild) (EVar "None"))
(DTypeSig false "coversRoster" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "coversRoster" ((PVar "facts") (PVar "seen")) (EMatch (EApp (EVar "omKeys") (EVar "seen")) (arm (PCons (PVar "c") PWild) () (EMatch (EApp (EApp (EVar "declaredCtorOwner") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (arm (PCon "Some" (PVar "owner")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EFieldAccess (EVar "facts") "ctors") "rosters")) (arm (PCon "Some" (PVar "roster")) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "roster")) (EApp (EVar "omSize") (EVar "seen"))) (EApp (EApp (EVar "all") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EVar "r")) (EVar "seen")))) (EVar "roster")))) (arm (PCon "None") () (EVar "False")))) (arm (PCon "None") () (EVar "False")))) (arm (PList) () (EVar "False"))))
(DTypeSig false "candidate" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Callee"))))))
(DFunDef false "candidate" ((PVar "facts") (PVar "pats") (PVar "body")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "pats")))) (EApp (EApp (EVar "all") (EApp (EVar "admitsParam") (EVar "facts"))) (EVar "pats"))) (EBinOp "<=" (EApp (EVar "coreSize") (EVar "body")) (EVar "inlineBudget"))) (EApp (EVar "not") (EApp (EVar "bindsDictionary") (EVar "body")))) (EBlock (DoLet false false (PVar "guarded") (EApp (EVar "skipOtherwise") (EVar "body"))) (DoExpr (EApp (EVar "Some") (ERecordCreate "Callee" ((fa "ceParams" (EVar "pats")) (fa "ceBody" (EVar "guarded")) (fa "ceSize" (EApp (EVar "coreSize") (EVar "guarded"))) (fa "ceFree" (EApp (EApp (EVar "freeNames") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "guarded"))) (fa "ceSigned" (EVar "None")) (fa "ceBranches" (EApp (EVar "hasBranch") (EVar "guarded"))) (fa "ceFallsThrough" (EApp (EVar "readsFallthrough") (EVar "guarded"))) (fa "ceEntry" (EVar "False")) (fa "ceRaises" (EApp (EVar "raisesUnsited") (EVar "guarded"))) (fa "ceForwards" (EApp (EVar "forwardsToWorker") (EVar "guarded"))) (fa "ceUnwraps" (EApp (EApp (EVar "callsField") (EVar "pats")) (EVar "guarded")))))))) (EVar "None")))
(DTypeSig false "callsField" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "callsField" ((PVar "pats") (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild)) (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "f")) (EApp (EApp (EVar "flatMap") (EVar "fieldBinders")) (EVar "pats"))) (EApp (EApp (EVar "all") (EVar "isAtomArg")) (EVar "args"))))
(DFunDef false "callsField" (PWild PWild) (EVar "False"))
(DTypeSig false "fieldBinders" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldBinders" ((PCon "PCon" PWild PWild (PVar "subs"))) (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "subs")))
(DFunDef false "fieldBinders" (PWild) (EListLit))
(DTypeSig false "isAtomArg" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isAtomArg" ((PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isAtomArg" ((PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isAtomArg" (PWild) (EVar "False"))
(DTypeSig false "bindsDictionary" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "bindsDictionary" ((PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "bindsDictionaryHere") (EVar "n"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "bindsDictionaryHere" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "bindsDictionaryHere" ((PCon "CLam" (PVar "pats") PWild)) (EApp (EApp (EVar "any") (EVar "namesDictionary")) (EVar "pats")))
(DFunDef false "bindsDictionaryHere" ((PCon "CLetGroup" (PVar "binds") PWild)) (EApp (EApp (EVar "any") (EVar "bindTakesDictionary")) (EVar "binds")))
(DFunDef false "bindsDictionaryHere" (PWild) (EVar "False"))
(DTypeSig false "bindTakesDictionary" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "bindTakesDictionary" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "any") (EVar "clauseTakesDictionary")) (EVar "clauses")))
(DTypeSig false "clauseTakesDictionary" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "clauseTakesDictionary" ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EVar "any") (EVar "namesDictionary")) (EVar "pats")))
(DTypeSig false "namesDictionary" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "namesDictionary" ((PVar "pat")) (EApp (EApp (EVar "any") (EApp (EVar "startsWith") (ELit (LString "$dict")))) (EApp (EVar "patBinders") (EVar "pat"))))
(DTypeSig false "admitsParam" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "admitsParam" (PWild (PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "admitsParam" ((PVar "facts") (PCon "PCon" (PVar "c") PWild (PVar "subs"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "subs")) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EVar "length") (EVar "subs"))))) (EApp (EApp (EVar "onlyConstructor") (EVar "facts")) (EVar "c"))))
(DFunDef false "admitsParam" (PWild PWild) (EVar "False"))
(DTypeSig false "onlyConstructor" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "onlyConstructor" ((PVar "facts") (PVar "c")) (EMatch (EApp (EApp (EVar "declaredCtorOwner") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (arm (PCon "Some" (PVar "owner")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EFieldAccess (EVar "facts") "ctors") "rosters")) (arm (PCon "Some" (PList PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "entryTable" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Callee")))))
(DFunDef false "entryTable" ((PVar "facts") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoLet false false (PVar "repeated") (EApp (EVar "repeatedKeys") (EApp (EApp (EVar "map") (EVar "entryRowOf")) (EVar "impls")))) (DoLet false false (PVar "single") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "ent")) (EApp (EApp (EApp (EApp (EVar "entryRow") (EVar "facts")) (EVar "repeated")) (EVar "ent")) (EVar "acc")))) (EVar "omEmpty")) (EVar "impls"))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "entryGroup") (EVar "repeated"))) (EVar "omEmpty")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "key")) (EApp (EApp (EApp (EApp (EVar "clausesRow") (EVar "facts")) (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups")))) (EVar "acc")))) (EVar "single")) (EApp (EVar "omKeys") (EVar "groups"))))))
(DTypeSig false "entryGroup" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyFun (TyCon "CImplEntry") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry")))))))
(DFunDef false "entryGroup" ((PVar "repeated") (PVar "groups") (PVar "ent")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "entryRowOf") (EVar "ent"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "repeated")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "ent") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups"))))) (EVar "groups")) (EVar "groups")))))
(DTypeSig false "clausesRow" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Callee")) (TyApp (TyCon "OrdMap") (TyCon "Callee")))))))
(DFunDef false "clausesRow" ((PVar "facts") (PVar "key") (PVar "revEntries") (PVar "acc")) (EMatch (EApp (EVar "reverseL") (EVar "revEntries")) (arm (PAs "ents" (PCons (PVar "first") PWild)) () (EMatch (EApp (EApp (EApp (EVar "mergedClauses") (EVar "facts")) (EVar "noDeclLoc")) (EApp (EApp (EVar "map") (EVar "entryClause")) (EVar "ents"))) (arm (PCon "Some" (PCon "CClause" (PVar "pats") (PVar "body"))) () (EMatch (EApp (EApp (EApp (EVar "candidate") (EVar "facts")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PVar "callee")) () (EIf (EApp (EApp (EVar "callsOwnMethod") (EVar "first")) (EFieldAccess (EVar "callee") "ceBody")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ERecordUpdate (EVar "callee") ((fa "ceEntry" (EVar "True"))))) (EVar "acc")))) (arm (PCon "None") () (EVar "acc")))) (arm (PCon "None") () (EVar "acc")))) (arm (PList) () (EVar "acc"))))
(DTypeSig true "entryClause" (TyFun (TyCon "CImplEntry") (TyCon "CClause")))
(DFunDef false "entryClause" ((PVar "ent")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "ent"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))
(DTypeSig false "entryRowKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryRowKey" ((PVar "method") (PVar "word")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "word")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig false "entryRowOf" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryRowOf" ((PVar "ent")) (EApp (EApp (EVar "entryRowKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent"))))
(DTypeSig false "repeatedKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "repeatedKeys" ((PVar "keys")) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EVar "noteKey")) (ETuple (EVar "omEmpty") (EVar "omEmpty"))) (EVar "keys"))))
(DTypeSig false "noteKey" (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "noteKey" ((PTuple (PVar "seen") (PVar "repeated")) (PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (ETuple (EVar "seen") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "repeated"))) (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen")) (EVar "repeated"))))
(DTypeSig false "entryRow" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CImplEntry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Callee")) (TyApp (TyCon "OrdMap") (TyCon "Callee")))))))
(DFunDef false "entryRow" ((PVar "facts") (PVar "repeated") (PVar "ent") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "entryRowOf") (EVar "ent"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "repeated"))) (EMatch (EApp (EVar "entryParts") (EVar "ent")) (arm (PTuple (PVar "pats") (PVar "body")) () (EMatch (EApp (EApp (EApp (EVar "candidate") (EVar "facts")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PVar "callee")) () (EIf (EApp (EApp (EVar "callsOwnMethod") (EVar "ent")) (EFieldAccess (EVar "callee") "ceBody")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ERecordUpdate (EVar "callee") ((fa "ceEntry" (EVar "True"))))) (EVar "acc")))) (arm (PCon "None") () (EVar "acc"))))) (EVar "acc")))))
(DTypeSig false "callsOwnMethod" (TyFun (TyCon "CImplEntry") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "callsOwnMethod" ((PVar "ent") (PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "namesEntry") (EVar "ent")) (EVar "n"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "namesEntry" (TyFun (TyCon "CImplEntry") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "namesEntry" ((PVar "ent") (PCon "CMethod" (PVar "m") (PVar "ev"))) (EBinOp "&&" (EBinOp "==" (EVar "m") (EApp (EVar "entryMethod") (EVar "ent"))) (EBinOp "==" (EApp (EVar "instanceWord") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "Some") (EApp (EVar "entryKey") (EVar "ent"))))))
(DFunDef false "namesEntry" (PWild PWild) (EVar "False"))
(DTypeSig false "signedReturn" (TyFun (TyApp (TyCon "Option") (TyCon "BinderRow")) (TyApp (TyCon "Option") (TyCon "RuntimeType"))))
(DFunDef false "signedReturn" ((PCon "Some" (PVar "row"))) (EIf (EFieldAccess (EVar "row") "brSigned") (EFieldAccess (EVar "row") "brReturns") (EVar "None")))
(DFunDef false "signedReturn" ((PCon "None")) (EVar "None"))
(DTypeSig true "coreSize" (TyFun (TyCon "CExpr") (TyCon "Int")))
(DFunDef false "coreSize" ((PVar "ex")) (EApp (EApp (EVar "coreSizeGo") (EListLit (EVar "ex"))) (ELit (LInt 0))))
(DTypeSig false "coreSizeGo" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "coreSizeGo" ((PList) (PVar "n")) (EVar "n"))
(DFunDef false "coreSizeGo" ((PCons (PVar "x") (PVar "rest")) (PVar "n")) (EIf (EBinOp ">" (EVar "n") (EVar "inlineBudget")) (EVar "n") (EMatch (EApp (EVar "coreChildren") (EVar "x")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EVar "coreSizeGo") (EBinOp "++" (EVar "kids") (EVar "rest"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (arm (PCon "None") () (EBinOp "+" (EVar "inlineBudget") (ELit (LInt 1)))))))
(DTypeSig false "coreChildren" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "coreChildren" ((PCon "CLit" PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CVar" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EApp (EVar "Some") (EBinOp "::" (EVar "f") (EVar "args"))))
(DFunDef false "coreChildren" ((PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EApp (EVar "Some") (EListLit (EVar "l") (EVar "r"))))
(DFunDef false "coreChildren" ((PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EVar "Some") (EListLit (EVar "x"))))
(DFunDef false "coreChildren" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EVar "Some") (EListLit (EVar "c") (EVar "t") (EVar "f"))))
(DFunDef false "coreChildren" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EApp (EVar "Some") (EListLit (EVar "e1") (EVar "e2"))))
(DFunDef false "coreChildren" ((PCon "CBlock" (PVar "stmts"))) (EApp (EVar "Some") (EApp (EVar "stmtExprs") (EVar "stmts"))))
(DFunDef false "coreChildren" ((PCon "CTuple" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "coreChildren" ((PCon "CMethod" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CDict" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "Some") (EListLit (EVar "e"))))
(DFunDef false "coreChildren" ((PCon "CLam" PWild (PVar "body"))) (EApp (EVar "Some") (EListLit (EVar "body"))))
(DFunDef false "coreChildren" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EApp (EVar "Some") (EBinOp "::" (EVar "scrut") (EApp (EApp (EVar "flatMap") (EVar "armChildren")) (EVar "arms")))))
(DFunDef false "coreChildren" ((PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "bindExprs")) (EVar "binds")) (EListLit (EVar "body")))))
(DFunDef false "coreChildren" ((PCon "CFieldAccess" (PVar "e") PWild PWild PWild)) (EApp (EVar "Some") (EListLit (EVar "e"))))
(DFunDef false "coreChildren" ((PCon "CList" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "coreChildren" (PWild) (EVar "None"))
(DTypeSig false "bindExprs" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "bindExprs" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "map") (EVar "clauseBody")) (EVar "clauses")))
(DTypeSig false "stmtExprs" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "stmtExprs" ((PList)) (EListLit))
(DFunDef false "stmtExprs" ((PCons (PCon "CSExpr" (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
(DFunDef false "stmtExprs" ((PCons (PCon "CSLet" PWild PWild (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
(DFunDef false "stmtExprs" ((PCons (PCon "CSAssign" PWild (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" false) (mem "Loc" true) (mem "Pat" true) (mem "Route" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CallSite" true) (mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CHead" true) (mem "CImplEntry" false) (mem "CProgram" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "DeclFacts" true) (mem "FailSite" true) (mem "LinkedRows" true) (mem "MethodEvidence" true) (mem "entryArityKey" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "givenNames" false) (mem "instanceWord" false) (mem "leadingDictParams" false) (mem "linkedBody" false) (mem "linkedEntryBody" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "armChildren" false) (mem "bindPats" false) (mem "clauseBody" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "mapChildren" false) (mem "mapOwnedBodies" false) (mem "patBinders" false) (mem "readsFallthrough" false) (mem "renameBinders" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false) (mem "stmtBinders" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "declaredCtorArity" false) (mem "declaredCtorOwner" false))))
(DUse false (UseGroup ("ir" "core_opt_held") ((mem "Held" true) (mem "Store" false) (mem "allocations" false) (mem "hasIf" false) (mem "holdAll" false) (mem "holdParts" false) (mem "inlineMarker" false) (mem "mentions" false) (mem "opened" false) (mem "readsBound" false) (mem "renamedStmt" false) (mem "setAside" false) (mem "standsForLarge" false) (mem "walkHeld" false) (mem "withHeld" false))))
(DUse false (UseGroup ("ir" "core_opt_wrapper") ((mem "forwardsToWorker" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "SimplifyFacts" true) (mem "coreOtherwise" false) (mem "programFacts" false) (mem "simpleComponent" false) (mem "simplifyExpr" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "get" false) (mem "indexed" false) (mem "last" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "lenKey" false) (mem "reverseL" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "RuntimeType" true) (mem "binderRowIn" false))))
(DTypeSig true "inlineBudget" (TyCon "Int"))
(DFunDef false "inlineBudget" () (ELit (LInt 48)))
(DTypeSig true "smallBodyBudget" (TyCon "Int"))
(DFunDef false "smallBodyBudget" () (ELit (LInt 16)))
(DData Public "InlineReach" () ((variant "PayingCalls" (ConPos)) (variant "EverySmallCall" (ConPos)) (variant "ThroughWrappers" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InlineReach")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PayingCalls") (PCon "PayingCalls")) () (EVar "True")) (arm (PTuple (PCon "EverySmallCall") (PCon "EverySmallCall")) () (EVar "True")) (arm (PTuple (PCon "ThroughWrappers") (PCon "ThroughWrappers")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "InlineReach")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PayingCalls") () (ELit (LString "PayingCalls"))) (arm (PCon "EverySmallCall") () (ELit (LString "EverySmallCall"))) (arm (PCon "ThroughWrappers") () (ELit (LString "ThroughWrappers")))))))
(DTypeSig true "inlineDepth" (TyCon "Int"))
(DFunDef false "inlineDepth" () (ELit (LInt 6)))
(DTypeSig true "inlineSiteBudget" (TyCon "Int"))
(DFunDef false "inlineSiteBudget" () (ELit (LInt 64)))
(DData Private "Callee" () ((variant "Callee" (ConNamed (field "ceParams" (TyApp (TyCon "List") (TyCon "Pat"))) (field "ceBody" (TyCon "CExpr")) (field "ceSize" (TyCon "Int")) (field "ceFree" (TyApp (TyCon "List") (TyCon "String"))) (field "ceSigned" (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (field "ceBranches" (TyCon "Bool")) (field "ceFallsThrough" (TyCon "Bool")) (field "ceEntry" (TyCon "Bool")) (field "ceRaises" (TyCon "Bool")) (field "ceForwards" (TyCon "Bool")) (field "ceUnwraps" (TyCon "Bool"))))) ())
(DData Private "Inliner" () ((variant "Inliner" (ConNamed (field "inReach" (TyCon "InlineReach")) (field "inCallees" (TyApp (TyCon "OrdMap") (TyCon "Callee"))) (field "inDictCallees" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Int") (TyCon "Callee")))) (field "inEntries" (TyApp (TyCon "OrdMap") (TyCon "Callee"))) (field "inFacts" (TyCon "SimplifyFacts")) (field "inTable" (TyApp (TyCon "Option") (TyCon "BinderTypeTable"))) (field "inLinked" (TyCon "LinkedRows")) (field "inForeign" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Callee"))))) (field "inForeignDict" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Callee")))))) (field "inForeignEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Callee"))))) (field "inRound" (TyCon "String")) (field "inFresh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "inOwner" (TyApp (TyCon "Ref") (TyCon "String"))) (field "inTag" (TyApp (TyCon "Ref") (TyCon "String"))) (field "inTrial" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "inPath" (TyCon "String")) (field "inOrdinal" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "inRefused" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig true "inlineSmallCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "inlineSmallCalls" () (EApp (EVar "inlineCallsFor") (EVar "PayingCalls")))
(DTypeSig true "inlineCallsFor" (TyFun (TyCon "InlineReach") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))))
(DFunDef false "inlineCallsFor" () (EApp (EVar "inlineRound") (ELit (LString ""))))
(DTypeSig true "inlineRound" (TyFun (TyCon "String") (TyFun (TyCon "InlineReach") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))))
(DFunDef false "inlineRound" ((PVar "round") (PVar "reach") (PVar "noInline") (PVar "table") (PAs "prog" (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declFacts")))) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "programFacts") (EVar "table")) (EVar "prog"))) (DoLet false false (PVar "inliner") (ERecordCreate "Inliner" ((fa "inReach" (EVar "reach")) (fa "inCallees" (EApp (EApp (EApp (EApp (EVar "calleeTable") (EVar "noInline")) (EVar "table")) (EVar "facts")) (EVar "prog"))) (fa "inDictCallees" (EApp (EApp (EApp (EApp (EVar "dictCalleeTable") (EVar "noInline")) (EVar "table")) (EVar "facts")) (EVar "prog"))) (fa "inEntries" (EApp (EApp (EVar "entryTable") (EVar "facts")) (EVar "prog"))) (fa "inFacts" (EVar "facts")) (fa "inTable" (EVar "table")) (fa "inLinked" (EFieldAccess (EVar "declFacts") "factLinked")) (fa "inForeign" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "inForeignDict" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "inForeignEntries" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "inRound" (EVar "round")) (fa "inFresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "inOwner" (EApp (EVar "Ref") (ELit (LString "")))) (fa "inTag" (EApp (EVar "Ref") (ELit (LString "")))) (fa "inTrial" (EApp (EVar "Ref") (EVar "False"))) (fa "inPath" (ELit (LString ""))) (fa "inOrdinal" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "inRefused" (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoLet false false (PVar "spent") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "mapOwnedBodies") (EApp (EApp (EVar "ownedBody") (EVar "inliner")) (EVar "spent"))) (EVar "prog")))))
(DTypeSig false "ownedBody" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "ownedBody" ((PVar "inliner") (PVar "spent") (PVar "owner") (PVar "scope") (PVar "body")) (EBlock (DoExpr (EApp (EApp (EVar "enterOwner") (EVar "inliner")) (EVar "owner"))) (DoExpr (EApp (EApp (EApp (EVar "withHeld") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "body")) (ELam (PWild) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EVar "visitSite") (EVar "inliner")) (EVar "spent"))) (EVar "scope")) (EVar "body")))))))
(DTypeSig false "enterOwner" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "enterOwner" ((PVar "inliner") (PVar "owner")) (EIf (EBinOp "==" (EUnOp "!" (EFieldAccess (EVar "inliner") "inOwner")) (EVar "owner")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EVar "startOwner") (EVar "inliner")) (EVar "owner")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "startOwner" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "startOwner" ((PVar "inliner") (PVar "owner")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inOwner")) (EVar "owner"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inTag")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inFresh")) (ELit (LInt 0))))))
(DTypeSig false "ownerTag" (TyFun (TyCon "Inliner") (TyCon "String")))
(DFunDef false "ownerTag" ((PVar "inliner")) (EIf (EBinOp "/=" (EUnOp "!" (EFieldAccess (EVar "inliner") "inTag")) (ELit (LString ""))) (EUnOp "!" (EFieldAccess (EVar "inliner") "inTag")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "tag") (EBinOp "++" (EBinOp "++" (ELit (LString "$")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 12))) (EApp (EVar "sha256Hex") (EUnOp "!" (EFieldAccess (EVar "inliner") "inOwner")))))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inTag")) (EVar "tag"))) (DoExpr (EVar "tag"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "Site" () ((variant "SiteTuple" (ConPos (TyCon "Int"))) (variant "SiteScrutinee" (ConPos (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree"))) (variant "SitePlain" (ConPos))) ())
(DTypeSig false "profitable" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Site") (TyFun (TyCon "CallSite") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))))
(DFunDef false "profitable" ((PVar "inliner") (PVar "scope") (PVar "site") (PVar "call") (PVar "callee") (PVar "args")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EFieldAccess (EVar "callee") "ceRaises") (EApp (EVar "isSited") (EVar "call"))) (EApp (EVar "returnsRaw32") (EVar "callee"))) (EApp (EApp (EVar "isTupleSite") (EVar "site")) (EVar "callee"))) (EApp (EApp (EApp (EApp (EVar "settledByLiterals") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "callee")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EVar "settlesDecision") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "site")) (EVar "callee")) (EVar "args"))) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "inliner") "inReach") (EVar "EverySmallCall")) (EBinOp "<=" (EFieldAccess (EVar "callee") "ceSize") (EVar "smallBodyBudget")))) (EApp (EApp (EApp (EVar "passesLambda") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "callee")) (EVar "args"))) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "inliner") "inReach") (EVar "ThroughWrappers")) (EBinOp "||" (EFieldAccess (EVar "callee") "ceForwards") (EFieldAccess (EVar "callee") "ceUnwraps")))))
(DTypeSig true "isSited" (TyFun (TyCon "CallSite") (TyCon "Bool")))
(DFunDef false "isSited" ((PCon "CallSite" PWild PWild (PVar "loc"))) (EApp (EVar "not") (EApp (EVar "unsited") (EVar "loc"))))
(DTypeSig false "unsited" (TyFun (TyCon "Loc") (TyCon "Bool")))
(DFunDef false "unsited" ((PCon "Loc" (PVar "file") PWild PWild PWild PWild)) (EBinOp "==" (EVar "file") (ELit (LString ""))))
(DTypeSig true "raisesUnsited" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "raisesUnsited" ((PCon "CLam" PWild PWild)) (EVar "False"))
(DFunDef false "raisesUnsited" ((PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc")))) (EBinOp "||" (EBinOp "&&" (EApp (EVar "unsited") (EVar "loc")) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "abortingExterns"))) (EApp (EApp (EDictApp "any") (EVar "raisesUnsited")) (EVar "args"))))
(DFunDef false "raisesUnsited" ((PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "loc"))) (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "unsited") (EVar "loc")) (EApp (EApp (EDictApp "elem") (EVar "op")) (EListLit (ELit (LString "/")) (ELit (LString "%"))))) (EBinOp "/=" (EVar "tag") (ELit (LString "Float")))) (EApp (EVar "not") (EApp (EVar "isLiteral") (EVar "r")))) (EApp (EVar "raisesUnsited") (EVar "l"))) (EApp (EVar "raisesUnsited") (EVar "r"))))
(DFunDef false "raisesUnsited" ((PVar "e")) (EMatch (EApp (EVar "coreChildren") (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EDictApp "any") (EVar "raisesUnsited")) (EVar "kids"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "abortingExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "abortingExterns" () (EListLit (ELit (LString "panic")) (ELit (LString "indexError")) (ELit (LString "indexErrorAt")) (ELit (LString "sliceError")) (ELit (LString "stringSliceBytes"))))
(DTypeSig false "passesLambda" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "passesLambda" ((PVar "facts") (PVar "callee") (PVar "args")) (EBlock (DoLet false false (PVar "passes") (EIf (EFieldAccess (EVar "callee") "ceEntry") (EApp (EVar "passesNow") (EVar "facts")) (EVar "passesOn"))) (DoExpr (EApp (EApp (EDictApp "any") (ELam ((PVar "pair")) (EMatch (EVar "pair") (arm (PTuple (PCon "PVar" (PVar "v") PWild PWild) (PCon "CLam" PWild PWild)) () (EApp (EApp (EVar "passes") (EVar "v")) (EFieldAccess (EVar "callee") "ceBody"))) (arm PWild () (EVar "False"))))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "callee") "ceParams")) (EVar "args"))))))
(DTypeSig false "passesNow" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "passesNow" (PWild PWild (PCon "CLam" PWild PWild)) (EVar "False"))
(DFunDef false "passesNow" ((PVar "facts") (PVar "v") (PVar "e")) (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "buildsConstructor") (EVar "facts")) (EVar "e"))) (EApp (EApp (EVar "passedHere") (EVar "v")) (EVar "e"))) (EMatch (EApp (EVar "coreChildren") (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "passesNow") (EVar "facts")) (EVar "v"))) (EVar "kids"))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "passesOn" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "passesOn" ((PVar "v") (PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "passedHere") (EVar "v")) (EVar "e"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "passedHere" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "passedHere" ((PVar "v") (PCon "CApp" PWild (PVar "args") PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "arg")) (EBinOp "||" (EApp (EApp (EVar "namesVariable") (EVar "v")) (EVar "arg")) (EApp (EApp (EVar "lambdaReads") (EVar "v")) (EVar "arg"))))) (EVar "args")))
(DFunDef false "passedHere" (PWild PWild) (EVar "False"))
(DTypeSig false "lambdaReads" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "lambdaReads" ((PVar "v") (PCon "CLam" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "namesVariable") (EVar "v")) (EVar "e"))))) (EVar "False")) (EVar "body")))
(DFunDef false "lambdaReads" (PWild PWild) (EVar "False"))
(DTypeSig false "namesVariable" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "namesVariable" ((PVar "v") (PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "v")))
(DFunDef false "namesVariable" (PWild PWild) (EVar "False"))
(DTypeSig false "isTupleSite" (TyFun (TyCon "Site") (TyFun (TyCon "Callee") (TyCon "Bool"))))
(DFunDef false "isTupleSite" ((PCon "SiteTuple" (PVar "n")) (PVar "callee")) (EBinOp "==" (EApp (EVar "tupleArity") (EFieldAccess (EVar "callee") "ceBody")) (EApp (EVar "Some") (EVar "n"))))
(DFunDef false "isTupleSite" (PWild PWild) (EVar "False"))
(DTypeSig false "settlesDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Site") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))))
(DFunDef false "settlesDecision" ((PVar "facts") (PVar "scope") (PCon "SiteScrutinee" (PVar "arms") (PVar "tree")) (PVar "callee") (PVar "args")) (EBinOp "&&" (EBinOp "||" (EFieldAccess (EVar "callee") "ceBranches") (EApp (EApp (EVar "buildsConstructor") (EVar "facts")) (EFieldAccess (EVar "callee") "ceBody"))) (EApp (EApp (EApp (EVar "outerGone") (EVar "arms")) (EVar "tree")) (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args"))) (EVar "arms")) (EApp (EVar "markFails") (EVar "tree")))))))
(DFunDef false "settlesDecision" (PWild PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "outerGone" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "outerGone" ((PVar "arms") (PVar "tree") (PVar "result")) (EIf (EApp (EVar "treeMarked") (EApp (EVar "markFails") (EVar "tree"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "carriesMark") (EVar "n"))))) (EVar "False")) (EVar "result"))) (EMatch (EVar "result") (arm (PCon "CDecision" PWild (PVar "arms2") PWild) () (EBinOp "/=" (EApp (EMethodRef "length") (EVar "arms2")) (EApp (EMethodRef "length") (EVar "arms")))) (arm PWild () (EVar "True")))))
(DTypeSig false "carriesMark" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "carriesMark" ((PCon "CDecision" PWild PWild (PVar "tree"))) (EApp (EVar "treeMarked") (EVar "tree")))
(DFunDef false "carriesMark" (PWild) (EVar "False"))
(DTypeSig false "markLoc" (TyCon "Loc"))
(DFunDef false "markLoc" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString "$inl-outer"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "markFails" (TyFun (TyCon "CTree") (TyCon "CTree")))
(DFunDef false "markFails" () (EApp (EVar "mapFails") (ELam (PWild) (EApp (EVar "NoArm") (EVar "markLoc")))))
(DTypeSig false "mapFails" (TyFun (TyFun (TyCon "FailSite") (TyCon "FailSite")) (TyFun (TyCon "CTree") (TyCon "CTree"))))
(DFunDef false "mapFails" ((PVar "f") (PCon "CTFail" (PVar "site"))) (EApp (EVar "CTFail") (EApp (EVar "f") (EVar "site"))))
(DFunDef false "mapFails" ((PVar "f") (PCon "CTGuard" (PVar "i") (PVar "t"))) (EApp (EApp (EVar "CTGuard") (EVar "i")) (EApp (EApp (EVar "mapFails") (EVar "f")) (EVar "t"))))
(DFunDef false "mapFails" ((PVar "f") (PCon "CTSwitch" (PVar "branches") (PVar "dflt"))) (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapBranchFails") (EVar "f"))) (EVar "branches"))) (EApp (EApp (EVar "mapFails") (EVar "f")) (EVar "dflt"))))
(DFunDef false "mapFails" ((PVar "f") (PCon "CTDrop" (PVar "t"))) (EApp (EVar "CTDrop") (EApp (EApp (EVar "mapFails") (EVar "f")) (EVar "t"))))
(DFunDef false "mapFails" (PWild (PAs "t" (PCon "CTLeaf" PWild))) (EVar "t"))
(DTypeSig false "mapBranchFails" (TyFun (TyFun (TyCon "FailSite") (TyCon "FailSite")) (TyFun (TyCon "CTBranch") (TyCon "CTBranch"))))
(DFunDef false "mapBranchFails" ((PVar "f") (PCon "CTBranch" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "CTBranch") (EVar "h")) (EApp (EApp (EVar "mapFails") (EVar "f")) (EVar "t"))))
(DTypeSig false "treeFails" (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "FailSite"))))
(DFunDef false "treeFails" ((PCon "CTFail" (PVar "site"))) (EListLit (EVar "site")))
(DFunDef false "treeFails" ((PCon "CTGuard" PWild (PVar "t"))) (EApp (EVar "treeFails") (EVar "t")))
(DFunDef false "treeFails" ((PCon "CTSwitch" (PVar "branches") (PVar "dflt"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "branchFails")) (EVar "branches")) (EApp (EVar "treeFails") (EVar "dflt"))))
(DFunDef false "treeFails" ((PCon "CTDrop" (PVar "t"))) (EApp (EVar "treeFails") (EVar "t")))
(DFunDef false "treeFails" ((PCon "CTLeaf" PWild)) (EListLit))
(DTypeSig false "branchFails" (TyFun (TyCon "CTBranch") (TyApp (TyCon "List") (TyCon "FailSite"))))
(DFunDef false "branchFails" ((PCon "CTBranch" PWild (PVar "t"))) (EApp (EVar "treeFails") (EVar "t")))
(DTypeSig false "treeMarked" (TyFun (TyCon "CTree") (TyCon "Bool")))
(DFunDef false "treeMarked" ((PVar "tree")) (EApp (EApp (EDictApp "any") (EVar "isMark")) (EApp (EVar "treeFails") (EVar "tree"))))
(DTypeSig false "isMark" (TyFun (TyCon "FailSite") (TyCon "Bool")))
(DFunDef false "isMark" ((PCon "NoArm" (PVar "l"))) (EBinOp "==" (EVar "l") (EVar "markLoc")))
(DFunDef false "isMark" (PWild) (EVar "False"))
(DTypeSig false "buildsConstructor" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "buildsConstructor" ((PVar "facts") (PCon "CVar" (PVar "c") PWild)) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c"))))
(DFunDef false "buildsConstructor" ((PVar "facts") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) PWild PWild)) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c"))))
(DFunDef false "buildsConstructor" (PWild PWild) (EVar "False"))
(DTypeSig false "returnsRaw32" (TyFun (TyCon "Callee") (TyCon "Bool")))
(DFunDef false "returnsRaw32" ((PVar "callee")) (EMatch (EFieldAccess (EVar "callee") "ceSigned") (arm (PCon "Some" (PCon "RTU32")) () (EVar "True")) (arm (PCon "Some" (PCon "RTI32")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "tupleArity" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "tupleArity" ((PCon "CTuple" (PVar "es"))) (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "es"))))
(DFunDef false "tupleArity" ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "CSExpr" (PCon "CTuple" (PVar "es")))) () (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "es")))) (arm PWild () (EVar "None"))))
(DFunDef false "tupleArity" (PWild) (EVar "None"))
(DTypeSig false "settledByLiterals" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))
(DFunDef false "settledByLiterals" ((PVar "facts") (PVar "scope") (PVar "callee") (PVar "args")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "callee") "ceBranches") (EApp (EApp (EVar "hasIf") (EFieldAccess (EVar "facts") "store")) (EFieldAccess (EVar "callee") "ceBody"))) (EApp (EApp (EDictApp "any") (EVar "isLiteral")) (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "hasIf") (EFieldAccess (EVar "facts") "store")) (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args")))))))
(DTypeSig false "trialBlock" (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "trialBlock" ((PVar "callee") (PVar "args")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "body")) (EApp (EApp (EVar "expansion") (ELit (LString "$inl"))) (EVar "callee"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "callBlock") (ELit (LString "$inl"))) (EApp (EVar "Some") (EVar "noDeclLoc"))) (EVar "params")) (EVar "args")) (EVar "body")))))
(DTypeSig false "isLiteral" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isLiteral" ((PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isLiteral" (PWild) (EVar "False"))
(DTypeSig false "hasBranch" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "hasBranch" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isBranch") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isBranch" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isBranch" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBranch" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBranch" (PWild) (EVar "False"))
(DTypeSig false "visitSite" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "visitSite" ((PVar "inliner") (PVar "spent") (PVar "scope") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "visit") (EVar "inliner")) (ELit (LInt 0))) (EVar "spent")) (EVar "scope")) (EApp (EApp (EVar "holdParts") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "e"))))
(DTypeSig false "visit" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "plainCall") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EVar "lookupFunction") (EVar "inliner")) (EVar "scope")) (EVar "f"))) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CMethod" (PVar "name") (PVar "ev")) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "plainCall") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EVar "lookupEntry") (EVar "inliner")) (EVar "name")) (EVar "ev"))) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "f") (PVar "routes")) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "plainCall") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EApp (EVar "lookupDictCallee") (EVar "inliner")) (EVar "scope")) (EVar "f")) (EApp (EMethodRef "length") (EVar "routes")))) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EIf (EApp (EApp (EDictApp "any") (EVar "destructuresCall")) (EVar "stmts")) (EApp (EVar "CBlock") (EApp (EApp (EApp (EApp (EApp (EVar "destructuredStmts") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "stmts"))) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PCon "CLet" (PCon "False") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "destructured") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "pat")) (EVar "rhs"))) (EVar "body")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scrutinized") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EVar "lookupFunction") (EVar "inliner")) (EVar "scope")) (EVar "f"))) (EVar "args")) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CApp" (PCon "CMethod" (PVar "name") (PVar "ev")) (PVar "args") PWild) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scrutinized") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EVar "lookupEntry") (EVar "inliner")) (EVar "name")) (EVar "ev"))) (EVar "args")) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CApp" (PCon "CDict" (PVar "f") (PVar "routes")) (PVar "args") PWild) PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scrutinized") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EApp (EApp (EVar "lookupDictCallee") (EVar "inliner")) (EVar "scope")) (EVar "f")) (EApp (EMethodRef "length") (EVar "routes")))) (EVar "args")) (EVar "e")))
(DFunDef false "visit" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "plainCall" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "Callee")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "plainCall" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "found" (PCon "Some" PWild)) (PCon "CApp" (PVar "f") (PVar "args") (PVar "call"))) (EBlock (DoLet false false (PVar "settled") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "asideArg") (EVar "inliner")) (EVar "scope"))) (EVar "args"))) (DoExpr (EApp (EApp (EVar "optionOr") (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EVar "settled")) (EVar "call"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "SitePlain")) (EVar "call")) (EVar "found")) (EVar "settled"))))))
(DFunDef false "plainCall" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "asideArg" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "asideArg" ((PVar "inliner") (PVar "scope") (PVar "arg")) (EIf (EUnOp "!" (EFieldAccess (EVar "inliner") "inTrial")) (EVar "arg") (EIf (EVar "otherwise") (EMatch (EVar "arg") (arm (PCon "CLam" (PVar "pats") (PVar "body")) () (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EApp (EVar "asideTerm") (EFieldAccess (EVar "inliner") "inFacts")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "scope"))) (EVar "body")))) (arm PWild () (EApp (EApp (EApp (EVar "asideTerm") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "arg")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "asideTerm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "asideTerm" ((PVar "facts") (PVar "scope") (PVar "e")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "standsForLarge") (EFieldAccess (EVar "facts") "store")) (EVar "asideNodes")) (EVar "e"))) (EVar "e") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "settled") (EApp (EApp (EApp (EVar "settle") (EVar "facts")) (EVar "scope")) (EVar "e"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "hidesRoot") (EVar "facts")) (EVar "scope")) (EApp (EApp (EVar "opened") (EFieldAccess (EVar "facts") "store")) (EVar "settled"))) (EApp (EApp (EVar "setAside") (EFieldAccess (EVar "facts") "store")) (EVar "settled")) (EVar "e")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "asideNodes" (TyCon "Int"))
(DFunDef false "asideNodes" () (ELit (LInt 32)))
(DTypeSig false "hidesRoot" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "hidesRoot" ((PVar "facts") (PVar "scope") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "CSExpr" (PVar "result"))) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EApp (EApp (EMethodRef "map") (EVar "stmtPat")) (EVar "stmts"))) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EVar "hidesRoot") (EVar "facts")) (EVar "inner")) (EApp (EApp (EVar "opened") (EFieldAccess (EVar "facts") "store")) (EVar "result")))))) (arm PWild () (EVar "False"))))
(DFunDef false "hidesRoot" ((PVar "facts") (PVar "scope") (PCon "CIf" PWild (PVar "yes") (PVar "no"))) (EBinOp "||" (EApp (EApp (EApp (EVar "hidesResult") (EVar "facts")) (EVar "scope")) (EVar "yes")) (EApp (EApp (EApp (EVar "hidesResult") (EVar "facts")) (EVar "scope")) (EVar "no"))))
(DFunDef false "hidesRoot" ((PVar "facts") (PVar "scope") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "hidesArm") (EVar "facts")) (EVar "scope"))) (EVar "arms")))
(DFunDef false "hidesRoot" ((PVar "facts") PWild (PCon "CApp" (PCon "CVar" (PVar "f") PWild) PWild PWild)) (EApp (EVar "isNone") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "f"))))
(DFunDef false "hidesRoot" (PWild PWild (PCon "CApp" PWild PWild PWild)) (EVar "True"))
(DFunDef false "hidesRoot" (PWild PWild (PCon "CBinPrim" PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "hidesRoot" (PWild PWild (PCon "CUnOp" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "hidesRoot" (PWild PWild (PCon "CFieldAccess" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "hidesRoot" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "stmtPat" (TyFun (TyCon "CStmt") (TyCon "Pat")))
(DFunDef false "stmtPat" ((PCon "CSLet" PWild (PVar "pat") PWild)) (EVar "pat"))
(DFunDef false "stmtPat" (PWild) (EVar "PWild"))
(DTypeSig false "hidesArm" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CArm") (TyCon "Bool")))))
(DFunDef false "hidesArm" ((PVar "facts") (PVar "scope") (PCon "CArm" (PVar "pat") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "hidesResult") (EVar "facts")) (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "scope"))) (EVar "body")))
(DFunDef false "hidesArm" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "hidesResult" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "hidesResult" ((PVar "facts") (PVar "scope") (PVar "e")) (EMatch (EApp (EApp (EVar "opened") (EFieldAccess (EVar "facts") "store")) (EVar "e")) (arm (PCon "CVar" (PVar "x") PWild) () (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "x"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "facts") "values")))))) (arm (PCon "CLit" PWild) () (EVar "True")) (arm (PCon "CBlock" (PVar "stmts")) () (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "CSExpr" (PVar "result"))) () (EApp (EApp (EApp (EVar "hidesResult") (EVar "facts")) (EApp (EApp (EVar "bindPats") (EApp (EApp (EMethodRef "map") (EVar "stmtPat")) (EVar "stmts"))) (EVar "scope"))) (EVar "result"))) (arm PWild () (EVar "False")))) (arm (PVar "result") () (EApp (EApp (EApp (EVar "hidesRoot") (EVar "facts")) (EVar "scope")) (EVar "result")))))
(DTypeSig false "scrutinized" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "Callee")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))))
(DFunDef false "scrutinized" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "found") (PVar "args") (PAs "e" (PCon "CDecision" (PCon "CApp" PWild PWild (PVar "call")) (PVar "arms") (PVar "tree")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "block")) (EApp (EApp (EApp (EVar "CDecision") (EVar "block")) (EVar "arms")) (EVar "tree")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EVar "SiteScrutinee") (EVar "arms")) (EVar "tree"))) (EVar "call")) (EVar "found")) (EVar "args")))))
(DFunDef false "scrutinized" (PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "destructuredStmts" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))))
(DFunDef false "destructuredStmts" ((PVar "inliner") (PVar "depth") (PVar "spent")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "s") (PCons (PCon "CSLet" (PCon "False") (PVar "pat") (PVar "rhs")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "destructured") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "s")) (EVar "pat")) (EVar "rhs"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "rest")))) (clause ((PVar "s") (PCons (PAs "stmt" (PCon "CSLet" (PCon "True") (PVar "pat") PWild)) (PVar "rest"))) (EBinOp "::" (EVar "stmt") (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "rest")))) (clause ((PVar "s") (PCons (PVar "stmt") (PVar "rest"))) (EBinOp "::" (EVar "stmt") (EApp (EApp (EVar "go") (EVar "s")) (EVar "rest")))))) (EVar "go")))
(DTypeSig false "destructuresCall" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "destructuresCall" ((PCon "CSLet" (PCon "False") (PCon "PTuple" PWild) (PCon "CApp" (PCon "CVar" PWild PWild) PWild PWild))) (EVar "True"))
(DFunDef false "destructuresCall" (PWild) (EVar "False"))
(DTypeSig false "destructured" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "destructured" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PCon "PTuple" (PVar "pats")) (PAs "rhs" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") (PVar "call")))) (EIf (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats")) (EApp (EApp (EVar "optionOr") (EVar "rhs")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EVar "SiteTuple") (EApp (EMethodRef "length") (EVar "pats")))) (EVar "call")) (EApp (EApp (EApp (EVar "lookupFunction") (EVar "inliner")) (EVar "scope")) (EVar "f"))) (EVar "args"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "destructured" (PWild PWild PWild PWild PWild (PVar "rhs")) (EVar "rhs"))
(DTypeSig false "lookupFunction" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Callee"))))))
(DFunDef false "lookupFunction" ((PVar "inliner") (PVar "scope") (PVar "f")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EVar "None") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "inliner") "inCallees")) (arm (PCon "Some" (PVar "callee")) () (EApp (EVar "Some") (EVar "callee"))) (arm (PCon "None") () (EApp (EApp (EVar "foreignFunction") (EVar "inliner")) (EVar "f"))))))
(DTypeSig false "foreignFunction" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Callee")))))
(DFunDef false "foreignFunction" ((PVar "inliner") (PVar "f")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeign"))) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedBody") (EFieldAccess (EVar "inliner") "inLinked")) (EVar "f"))) (ELam ((PVar "bind")) (EApp (EApp (EVar "omLookup") (EVar "f")) (EApp (EApp (EApp (EApp (EApp (EVar "calleeRow") (EVar "omEmpty")) (EFieldAccess (EVar "inliner") "inTable")) (EFieldAccess (EVar "inliner") "inFacts")) (EVar "bind")) (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inForeign")) (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (EVar "found")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeign"))))) (DoExpr (EVar "found"))))))
(DTypeSig false "foreignDictCallee" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Callee"))))))
(DFunDef false "foreignDictCallee" ((PVar "inliner") (PVar "f")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeignDict"))) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedBody") (EFieldAccess (EVar "inliner") "inLinked")) (EVar "f"))) (ELam ((PVar "bind")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "unreadDictionaries") (EVar "bind"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "count") (PVar "stripped")) () (ELet false (PVar "row") (EApp (EApp (EApp (EApp (EApp (EVar "calleeRow") (EVar "omEmpty")) (EFieldAccess (EVar "inliner") "inTable")) (EFieldAccess (EVar "inliner") "inFacts")) (EVar "stripped")) (EVar "omEmpty")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "callee")) (ETuple (EDictApp "count") (EVar "callee")))) (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "row"))))))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inForeignDict")) (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (EVar "found")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeignDict"))))) (DoExpr (EVar "found"))))))
(DTypeSig false "foreignEntry" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Callee"))))))
(DFunDef false "foreignEntry" ((PVar "inliner") (PVar "method") (PVar "word")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "entryRowKey") (EVar "method")) (EVar "word"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeignEntries"))) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "exposed") (EApp (EApp (EVar "linkedEntryBody") (EFieldAccess (EVar "inliner") "inLinked")) (EApp (EApp (EVar "entryArityKey") (EVar "method")) (EVar "word")))) (DoLet false false (PVar "found") (EMatch (EVar "exposed") (arm (PCon "Some" (PList (PVar "ent"))) () (EApp (EApp (EVar "omLookup") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "entryRow") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "omEmpty")) (EVar "ent")) (EVar "omEmpty")))) (arm (PCon "Some" (PVar "ents")) () (EApp (EApp (EVar "omLookup") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "clausesRow") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "key")) (EApp (EVar "reverseL") (EVar "ents"))) (EVar "omEmpty")))) (arm (PCon "None") () (EVar "None")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inForeignEntries")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "found")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inForeignEntries"))))) (DoExpr (EVar "found"))))))))
(DTypeSig false "lookupDictCallee" (TyFun (TyCon "Inliner") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Callee")))))))
(DFunDef false "lookupDictCallee" ((PVar "inliner") (PVar "scope") (PVar "f") (PVar "count")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EVar "None") (EBlock (DoLet false false (PVar "row") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "inliner") "inDictCallees")) (arm (PCon "Some" (PVar "own")) () (EApp (EVar "Some") (EVar "own"))) (arm (PCon "None") () (EApp (EApp (EVar "foreignDictCallee") (EVar "inliner")) (EVar "f"))))) (DoExpr (EMatch (EVar "row") (arm (PCon "Some" (PTuple (PVar "n") (PVar "callee"))) ((GBool (EBinOp "==" (EVar "n") (EDictApp "count")))) (EApp (EVar "Some") (EVar "callee"))) (arm PWild () (EVar "None")))))))
(DTypeSig false "lookupEntry" (TyFun (TyCon "Inliner") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyApp (TyCon "Option") (TyCon "Callee"))))))
(DFunDef false "lookupEntry" ((PVar "inliner") (PVar "method") (PVar "ev")) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" PWild (PVar "word") PWild PWild) () (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "ev") "mePrereqs")) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "ev") "meContext"))) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "entryRowKey") (EVar "method")) (EVar "word"))) (EFieldAccess (EVar "inliner") "inEntries")) (arm (PCon "Some" (PVar "callee")) () (EApp (EVar "Some") (EVar "callee"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "foreignEntry") (EVar "inliner")) (EVar "method")) (EVar "word")))) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig false "inlineAt" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Site") (TyFun (TyCon "CallSite") (TyFun (TyApp (TyCon "Option") (TyCon "Callee")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "CExpr")))))))))))
(DFunDef false "inlineAt" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "site") (PVar "call") (PVar "found") (PVar "args")) (EIf (EUnOp "!" (EFieldAccess (EVar "inliner") "inTrial")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "trialCall") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "site")) (EVar "call")) (EVar "found")) (EVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "admitted") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "found")) (EVar "args"))) (ELam ((PVar "callee")) (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EVar "profitable") (EVar "inliner")) (EVar "scope")) (EVar "site")) (EVar "call")) (EVar "callee")) (EVar "args")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "expand") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EVar "calleeAt") (EVar "call")) (EVar "callee"))) (EVar "args"))) (EIf (EFieldAccess (EVar "callee") "ceEntry") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "trialled") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EVar "calleeAt") (EVar "call")) (EVar "callee"))) (EVar "args")) (EVar "None")))))))
(DTypeSig false "calleeAt" (TyFun (TyCon "CallSite") (TyFun (TyCon "Callee") (TyCon "Callee"))))
(DFunDef false "calleeAt" ((PCon "CallSite" PWild PWild (PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild)) (PVar "callee")) (EVar "callee"))
(DFunDef false "calleeAt" ((PCon "CallSite" PWild PWild (PVar "loc")) (PVar "callee")) (ERecordUpdate (EVar "callee") ((fa "ceBody" (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EFieldAccess (EVar "callee") "ceBody"))))))
(DTypeSig false "inheritCalls" (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "inheritCalls" (PWild (PAs "e" (PCon "CLam" PWild PWild))) (EVar "e"))
(DFunDef false "inheritCalls" ((PVar "loc") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "inheritValue") (EVar "loc"))) (EVar "binds"))) (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "body"))))
(DFunDef false "inheritCalls" ((PVar "loc") (PCon "CApp" (PVar "head") (PVar "args") (PCon "CallSite" (PVar "mode") (PVar "tail") (PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild)))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "head"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "inheritCalls") (EVar "loc"))) (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "tail")) (EVar "loc"))))
(DFunDef false "inheritCalls" ((PVar "loc") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "l"))) (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "r"))) (EVar "tag")) (EApp (EApp (EVar "siteOr") (EVar "loc")) (EVar "site"))))
(DFunDef false "inheritCalls" ((PVar "loc") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "x"))) (EVar "tag")) (EApp (EApp (EVar "siteOr") (EVar "loc")) (EVar "site"))))
(DFunDef false "inheritCalls" ((PVar "loc") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EVar "mapChildren") (EApp (EVar "inheritCalls") (EVar "loc"))) (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EApp (EApp (EVar "mapFails") (EApp (EVar "failAt") (EVar "loc"))) (EVar "tree")))))
(DFunDef false "inheritCalls" ((PVar "loc") (PVar "e")) (EApp (EApp (EVar "mapChildren") (EApp (EVar "inheritCalls") (EVar "loc"))) (EVar "e")))
(DTypeSig false "siteOr" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "siteOr" ((PVar "outer") (PVar "site")) (EIf (EApp (EVar "unsited") (EVar "site")) (EVar "outer") (EVar "site")))
(DTypeSig false "failAt" (TyFun (TyCon "Loc") (TyFun (TyCon "FailSite") (TyCon "FailSite"))))
(DFunDef false "failAt" ((PVar "loc") (PCon "NoArm" (PVar "site"))) (EApp (EVar "NoArm") (EApp (EApp (EVar "siteOr") (EVar "loc")) (EVar "site"))))
(DFunDef false "failAt" ((PVar "loc") (PCon "LetRefuted" (PVar "site"))) (EApp (EVar "LetRefuted") (EApp (EApp (EVar "siteOr") (EVar "loc")) (EVar "site"))))
(DFunDef false "failAt" ((PVar "loc") (PCon "VariantMiss" (PVar "site") (PVar "con"))) (EApp (EApp (EVar "VariantMiss") (EApp (EApp (EVar "siteOr") (EVar "loc")) (EVar "site"))) (EVar "con")))
(DTypeSig false "inheritValue" (TyFun (TyCon "Loc") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "inheritValue" ((PVar "loc") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "rhs"))) (PVar "site") (PVar "id"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EListLit)) (EApp (EApp (EVar "inheritCalls") (EVar "loc")) (EVar "rhs"))))) (EVar "site")) (EVar "id")))
(DFunDef false "inheritValue" (PWild (PVar "bind")) (EVar "bind"))
(DTypeSig false "admitted" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "Callee")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "Callee")))))))))
(DFunDef false "admitted" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "found") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EApp (EVar "hasRoom") (EVar "depth")) (EVar "spent")) (EVar "found") (EVar "None"))) (ELam ((PVar "callee")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EFieldAccess (EVar "callee") "ceParams")) (EApp (EMethodRef "length") (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EFieldAccess (EVar "callee") "ceFree")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "fallsThrough") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "callee")) (EVar "args")))) (EApp (EVar "Some") (EVar "callee")) (EVar "None")))))
(DTypeSig false "trialCall" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Site") (TyFun (TyCon "CallSite") (TyFun (TyApp (TyCon "Option") (TyCon "Callee")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "CExpr")))))))))))
(DFunDef false "trialCall" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PCon "SitePlain") (PVar "call") (PVar "found") (PVar "args")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "inliner") "inPath"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EUnOp "!" (EFieldAccess (EVar "inliner") "inOrdinal"))))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inOrdinal")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "inliner") "inOrdinal")) (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "inliner") "inRefused"))) (EVar "None") (EApp (EApp (EMethodRef "map") (ELam ((PVar "callee")) (EApp (EApp (EApp (EVar "settle") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsettled") (ERecordUpdate (EVar "inliner") ((fa "inPath" (EVar "key"))))) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EVar "paramMark") (EVar "key"))) (EApp (EApp (EVar "calleeAt") (EVar "call")) (EVar "callee"))) (EVar "args"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "admitted") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "found")) (EVar "args")))))))
(DFunDef false "trialCall" (PWild PWild PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "takesUnwrap" (TyFun (TyCon "Inliner") (TyFun (TyCon "Callee") (TyCon "Bool"))))
(DFunDef false "takesUnwrap" ((PVar "inliner") (PVar "callee")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "inliner") "inReach") (EVar "ThroughWrappers")) (EFieldAccess (EVar "callee") "ceUnwraps")))
(DTypeSig false "trialled" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "CExpr")))))))))
(DFunDef false "trialled" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "callee") (PVar "args")) (ELetGroup ((lgb "numbered" (clause () (EUnOp "!" (EFieldAccess (EVar "inliner") "inFresh")))) (lgb "opened" (clause () (EUnOp "!" (EVar "spent")))) (lgb "run" (clause ((PVar "refused") (PVar "runs")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inFresh")) (EVar "numbered"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "spent")) (EVar "opened"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inRefused")) (EVar "refused"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inTrial")) (EVar "True"))) (DoLet false false (PVar "raw") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsettled") (ERecordUpdate (EVar "inliner") ((fa "inPath" (EVar "trialRoot"))))) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "noDeclLoc")) (EVar "callee")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inTrial")) (EVar "False"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "settle") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "raw"))) (DoExpr (EMatch (EApp (EVar "paramMarks") (EVar "out")) (arm (PList) () (EIf (EApp (EApp (EApp (EApp (EVar "paysOff") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "callee")) (EApp (EApp (EVar "allocations") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "raw"))) (EApp (EApp (EVar "allocations") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "out"))) (EApp (EVar "Some") (EApp (EApp (EVar "holdAll") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "out"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inFresh")) (EVar "numbered"))) (DoExpr (EVar "None"))))) (arm (PVar "marks") () (EIf (EBinOp ">" (EVar "runs") (ELit (LInt 1))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "omFromNames") (EVar "marks")) (EVar "refused"))) (EBinOp "-" (EVar "runs") (ELit (LInt 1)))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inFresh")) (EVar "numbered"))) (DoExpr (EVar "None"))))))))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "allocations") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args"))) (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "hasCall") (EFieldAccess (EVar "callee") "ceBody")))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "run") (EVar "omEmpty")) (EVar "trialRuns")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "trialRuns" (TyCon "Int"))
(DFunDef false "trialRuns" () (ELit (LInt 4)))
(DTypeSig false "trialRoot" (TyCon "String"))
(DFunDef false "trialRoot" () (ELit (LString "$inl-param:t")))
(DTypeSig false "paramMark" (TyFun (TyCon "String") (TyCon "Loc")))
(DFunDef false "paramMark" ((PVar "key")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "key")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "paramMarks" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "paramMarks" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "++" (EApp (EVar "decisionMarks") (EVar "n")) (EVar "acc")))) (EListLit)) (EVar "e")))
(DTypeSig false "decisionMarks" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "decisionMarks" ((PCon "CDecision" PWild PWild (PVar "tree"))) (EApp (EVar "treeMarks") (EVar "tree")))
(DFunDef false "decisionMarks" (PWild) (EListLit))
(DTypeSig false "treeMarks" (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "treeMarks" ((PVar "tree")) (EApp (EApp (EDictApp "flatMap") (EVar "failKey")) (EApp (EVar "treeFails") (EVar "tree"))))
(DTypeSig false "failKey" (TyFun (TyCon "FailSite") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failKey" ((PCon "LetRefuted" (PCon "Loc" (PVar "key") PWild PWild PWild PWild))) (EIf (EApp (EApp (EVar "startsWith") (EVar "trialRoot")) (EVar "key")) (EListLit (EVar "key")) (EListLit)))
(DFunDef false "failKey" (PWild) (EListLit))
(DTypeSig false "paysOff" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Callee") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "paysOff" ((PVar "facts") (PVar "callee") (PVar "before") (PVar "after")) (EBinOp "||" (EBinOp "<" (EVar "after") (EVar "before")) (EBinOp "&&" (EBinOp "==" (EVar "after") (EVar "before")) (EApp (EApp (EVar "buildsConstructor") (EVar "facts")) (EFieldAccess (EVar "callee") "ceBody")))))
(DTypeSig false "hasCall" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "hasCall" ((PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isCall") (EVar "n"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "isCall" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isCall" ((PCon "CApp" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isCall" (PWild) (EVar "False"))
(DTypeSig false "hasRoom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "hasRoom" ((PVar "depth") (PVar "spent")) (EBinOp "||" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "&&" (EBinOp "<" (EVar "depth") (EVar "inlineDepth")) (EBinOp "<" (EUnOp "!" (EVar "spent")) (EVar "inlineSiteBudget")))))
(DTypeSig false "expand" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))))))
(DFunDef false "expand" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "callee") (PVar "args")) (EBlock (DoLet false false (PVar "block") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsettled") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "noDeclLoc")) (EVar "callee")) (EVar "args"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "settle") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "scope")) (EVar "block"))) (DoExpr (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "holdAll") (EFieldAccess (EFieldAccess (EVar "inliner") "inFacts") "store")) (EVar "out")) (EVar "out")))))
(DTypeSig false "unsettled" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Loc") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr")))))))))
(DFunDef false "unsettled" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "fail") (PVar "callee") (PVar "args")) (EBlock (DoLet false false (PVar "budget") (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "Ref") (ELit (LInt 0))) (EVar "spent"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "budget")) (EBinOp "+" (EUnOp "!" (EVar "budget")) (ELit (LInt 1))))) (DoLet false false (PVar "n") (EUnOp "!" (EFieldAccess (EVar "inliner") "inFresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "inliner") "inFresh")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoLet false false (PVar "suffix") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "inlineMarker"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "inliner") "inRound"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "ownerTag") (EVar "inliner")))) (ELit (LString "")))) (DoLet false false (PTuple (PVar "params") (PVar "body")) (EApp (EApp (EVar "expansion") (EVar "suffix")) (EVar "callee"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EVar "params")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "callBlock") (EVar "suffix")) (EIf (EApp (EApp (EVar "takesUnwrap") (EVar "inliner")) (EVar "callee")) (EVar "None") (EApp (EVar "Some") (EVar "fail")))) (EVar "params")) (EVar "args")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "visit") (ERecordUpdate (EVar "inliner") ((fa "inOrdinal" (EApp (EVar "Ref") (ELit (LInt 0))))))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "budget"))) (EVar "inner")) (EVar "body"))))))
(DTypeSig false "settle" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "settle" ((PVar "facts") (PVar "scope") (PVar "block")) (EBlock (DoLet false false (PVar "once") (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EVar "block"))) (DoLet false false (PVar "moved") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "flat") (EApp (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "tidy") (EFieldAccess (EVar "facts") "store")) (EVar "moved"))) (EVar "once"))) (DoLet false false (PVar "settled") (EIf (EBinOp "==" (EUnOp "!" (EVar "moved")) (ELit (LInt 0))) (EVar "once") (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EDictApp "flat")))) (DoExpr (EMatch (EApp (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "tidy") (EFieldAccess (EVar "facts") "store")) (EApp (EVar "Ref") (ELit (LInt 0))))) (EVar "settled")) (arm (PCon "CBlock" (PList (PCon "CSExpr" (PVar "only")))) () (EApp (EApp (EVar "opened") (EFieldAccess (EVar "facts") "store")) (EVar "only"))) (arm (PVar "other") () (EVar "other"))))))
(DTypeSig false "tidy" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "tidy" ((PVar "st") (PVar "moved") (PCon "CBlock" (PList (PCon "CSExpr" (PVar "e"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moved")) (EBinOp "+" (EUnOp "!" (EVar "moved")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "opened") (EVar "st")) (EVar "e")))))
(DFunDef false "tidy" ((PVar "st") (PVar "moved") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "floated") (EVar "st")) (EVar "moved")) (EVar "stmts"))))
(DFunDef false "tidy" ((PVar "st") (PVar "moved") (PAs "e" (PCon "CVar" PWild (PCon "ALocal" PWild PWild)))) (EApp (EApp (EApp (EVar "tidyHeld") (EVar "st")) (EVar "moved")) (EVar "e")))
(DFunDef false "tidy" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "tidyHeld" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "tidyHeld" ((PVar "st") (PVar "moved") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "walkHeld") (EVar "st")) (ELam ((PVar "h")) (EFieldAccess (EVar "h") "heTidied"))) (ELam ((PVar "own")) (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "tidy") (EVar "st")) (EVar "own"))))) (EVar "moved")) (EVar "e")))
(DTypeSig false "floated" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "floated" ((PVar "st") (PVar "moved") (PVar "stmts")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "stmt" (PCon "CSLet" (PCon "False") (PVar "pat") (PCon "CBlock" (PVar "inner")))) (PVar "rest"))) (EBlock (DoLet false false (PVar "after") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "floatable") (EVar "st")) (EVar "inner")) (arm (PCon "Some" (PTuple (PVar "lead") (PVar "e"))) ((GBool (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "readsBound") (EVar "st")) (EApp (EVar "bindersOf") (EVar "lead"))) (EVar "pat")) (EVar "rest"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moved")) (EBinOp "+" (EUnOp "!" (EVar "moved")) (ELit (LInt 1))))) (DoExpr (EBinOp "++" (EVar "lead") (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "e")) (EVar "after")))))) (arm PWild () (EBinOp "::" (EVar "stmt") (EVar "after"))))))) (clause ((PCons (PVar "stmt") (PVar "rest"))) (EBinOp "::" (EVar "stmt") (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "stmts"))))
(DTypeSig false "bindersOf" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "bindersOf" ((PVar "stmts")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "stmtBinders")) (EVar "stmts"))) (EVar "omEmpty")))
(DTypeSig false "floatable" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr"))))))
(DFunDef false "floatable" ((PVar "st") (PVar "inner")) (EMatch (EApp (EVar "reverseL") (EVar "inner")) (arm (PCons (PCon "CSExpr" (PVar "e")) (PAs "rest" (PCons PWild PWild))) () (EIf (EApp (EApp (EDictApp "all") (EVar "renamedStmt")) (EVar "rest")) (EApp (EVar "Some") (ETuple (EApp (EVar "reverseL") (EVar "rest")) (EApp (EApp (EVar "opened") (EVar "st")) (EVar "e")))) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig false "expansion" (TyFun (TyCon "String") (TyFun (TyCon "Callee") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "expansion" ((PVar "suffix") (PVar "callee")) (EMatch (EApp (EApp (EVar "renameBinders") (ELam ((PVar "x")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString "")))))) (EApp (EApp (EVar "CLam") (EFieldAccess (EVar "callee") "ceParams")) (EFieldAccess (EVar "callee") "ceBody"))) (arm (PCon "CLam" (PVar "params") (PVar "body")) () (ETuple (EVar "params") (EVar "body"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "inline: renaming a lambda gave another node (internal error)"))))))
(DTypeSig false "callBlock" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "callBlock" ((PVar "suffix") (PVar "fail") (PVar "params") (PVar "args") (PVar "body")) (EBlock (DoLet false false (PTuple (PVar "lets") (PVar "wrap")) (EApp (EApp (EApp (EApp (EVar "bindParams") (EVar "suffix")) (EVar "fail")) (EVar "params")) (EVar "args"))) (DoExpr (EApp (EVar "CBlock") (EBinOp "++" (EVar "lets") (EApp (EVar "statements") (EApp (EVar "wrap") (EVar "body"))))))))
(DTypeSig false "bindParams" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "bindParams" ((PVar "suffix") (PVar "fail")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PCons (PVar "pat") (PVar "pats")) (PCons (PVar "arg") (PVar "args"))) (EBlock (DoLet false false (PTuple (PVar "lets") (PVar "wrap")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "pats")) (EVar "args"))) (DoExpr (EMatch (EVar "pat") (arm (PCon "PCon" (PVar "c") PWild (PVar "subs")) () (EBlock (DoLet false false (PVar "tmp") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$arg")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "tmp")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "arg")) (EVar "lets")) (ELam ((PVar "body")) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "CVar") (EVar "tmp")) (EVar "AGlobal"))) (EListLit (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EListLit)) (EApp (EVar "wrap") (EVar "body"))))) (EMatch (EVar "fail") (arm (PCon "Some" (PVar "site")) () (EApp (EApp (EVar "CTSwitch") (EListLit (EApp (EApp (EVar "CTBranch") (EApp (EApp (EVar "HCon") (EVar "c")) (EApp (EMethodRef "length") (EVar "subs")))) (EApp (EVar "CTLeaf") (ELit (LInt 0)))))) (EApp (EVar "CTFail") (EApp (EVar "LetRefuted") (EVar "site"))))) (arm (PCon "None") () (EApp (EVar "CTLeaf") (ELit (LInt 0))))))))))) (arm PWild () (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "arg")) (EVar "lets")) (EVar "wrap"))))))) (clause (PWild PWild PWild) (ETuple (EListLit) (ELam ((PVar "body")) (EVar "body")))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "statements" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CStmt"))))
(DFunDef false "statements" ((PCon "CBlock" (PVar "stmts"))) (EVar "stmts"))
(DFunDef false "statements" ((PVar "e")) (EListLit (EApp (EVar "CSExpr") (EVar "e"))))
(DTypeSig false "fallsThrough" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))
(DFunDef false "fallsThrough" ((PVar "facts") (PVar "scope") (PVar "callee") (PVar "args")) (EBinOp "&&" (EFieldAccess (EVar "callee") "ceFallsThrough") (EApp (EApp (EApp (EVar "mentions") (EFieldAccess (EVar "facts") "store")) (EListLit (EVar "fallthroughName"))) (EApp (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "scope")) (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args"))))))
(DTypeSig true "skipOtherwise" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "skipOtherwise" ((PVar "e")) (EApp (EApp (EVar "rewriteExpr") (EVar "dropOtherwise")) (EVar "e")))
(DTypeSig false "dropOtherwise" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "dropOtherwise" ((PCon "CIf" (PCon "CVar" (PVar "o") PWild) (PVar "taken") PWild)) (EIf (EBinOp "==" (EVar "o") (EVar "coreOtherwise")) (EVar "taken") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "dropOtherwise" ((PVar "e")) (EVar "e"))
(DTypeSig false "calleeTable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Callee")))))))
(DFunDef false "calleeTable" ((PVar "noInline") (PVar "table") (PVar "facts") (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "excluded") (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "calleeRow") (EVar "excluded")) (EVar "table")) (EVar "facts")) (EVar "b")) (EVar "acc")))) (EVar "omEmpty")) (EVar "binds")))))
(DTypeSig false "calleeRow" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CBind") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Callee")) (TyApp (TyCon "OrdMap") (TyCon "Callee"))))))))
(DFunDef false "calleeRow" ((PVar "excluded") (PVar "table") (PVar "facts") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") (PVar "bid")) (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "excluded"))) (EMatch (EApp (EApp (EApp (EVar "oneClause") (EVar "facts")) (EVar "loc")) (EVar "clauses")) (arm (PCon "Some" (PCon "CClause" (PVar "pats") (PVar "body"))) () (EMatch (EApp (EApp (EApp (EVar "candidate") (EVar "facts")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PVar "callee")) () (EIf (EApp (EApp (EDictApp "elem") (EVar "name")) (EFieldAccess (EVar "callee") "ceFree")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ERecordUpdate (EVar "callee") ((fa "ceSigned" (EApp (EVar "signedReturn") (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid"))))))) (EVar "acc")))) (arm (PCon "None") () (EVar "acc")))) (arm (PCon "None") () (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "calleeRow" (PWild PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "dictCalleeTable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Int") (TyCon "Callee"))))))))
(DFunDef false "dictCalleeTable" ((PVar "noInline") (PVar "table") (PVar "facts") (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "excluded") (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EMatch (EApp (EVar "unreadDictionaries") (EVar "b")) (arm (PCon "Some" (PTuple (PVar "count") (PVar "stripped"))) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "calleeRow") (EVar "excluded")) (EVar "table")) (EVar "facts")) (EVar "stripped")) (EVar "omEmpty"))) (arm (PCon "Some" (PVar "callee")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EDictApp "count") (EVar "callee"))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))) (arm (PCon "None") () (EVar "acc"))))) (EVar "omEmpty")) (EVar "binds")))))
(DTypeSig false "unreadDictionaries" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "CBind")))))
(DFunDef false "unreadDictionaries" ((PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") (PVar "bid"))) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EBlock (DoLet false false (PVar "count") (EApp (EVar "leadingDictParams") (EVar "pats"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EDictApp "count") (ELit (LInt 0))) (EApp (EApp (EDictApp "all") (EApp (EVar "unreadIn") (EDictApp "count"))) (EVar "clauses"))) (EApp (EVar "Some") (ETuple (EDictApp "count") (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "CClause" (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "CClause") (EApp (EApp (EVar "drop") (EDictApp "count")) (EVar "ps"))) (EVar "body")))) (EVar "clauses"))) (EVar "loc")) (EVar "bid")))) (EVar "None"))))) (arm (PList) () (EVar "None"))))
(DTypeSig false "unreadIn" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "unreadIn" ((PVar "count") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EDictApp "count")) (EApp (EVar "not") (EApp (EApp (EVar "readsDictionaries") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EApp (EApp (EVar "take") (EDictApp "count")) (EVar "pats")))) (EVar "body")))))
(DTypeSig false "readsDictionaries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "readsDictionaries" ((PVar "names") (PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "readsDictionaryHere") (EVar "names")) (EVar "e"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "readsDictionaryHere" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "readsDictionaryHere" ((PVar "names") (PCon "CMethod" PWild (PVar "ev"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "names")))) (EApp (EVar "givenNames") (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext"))))))
(DFunDef false "readsDictionaryHere" ((PVar "names") (PCon "CDict" PWild (PVar "routes"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "names")))) (EApp (EVar "givenNames") (EVar "routes"))))
(DFunDef false "readsDictionaryHere" ((PVar "names") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "readsDictionaryHere" (PWild PWild) (EVar "False"))
(DTypeSig false "oneClause" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyCon "CClause"))))))
(DFunDef false "oneClause" (PWild PWild (PList (PVar "clause"))) (EApp (EVar "Some") (EVar "clause")))
(DFunDef false "oneClause" ((PVar "facts") (PVar "loc") (PVar "clauses")) (EApp (EApp (EApp (EVar "mergedClauses") (EVar "facts")) (EVar "loc")) (EVar "clauses")))
(DTypeSig false "mergedClauses" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyCon "CClause"))))))
(DFunDef false "mergedClauses" ((PVar "facts") (PVar "loc") (PVar "clauses")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sharedArity") (EVar "clauses"))) (ELam ((PVar "arity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "testedColumn") (EVar "clauses")) (EVar "arity"))) (ELam ((PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "switchTree") (EVar "facts")) (EVar "loc")) (EApp (EApp (EMethodRef "map") (EApp (EVar "clauseParam") (EVar "col"))) (EVar "clauses")))) (ELam ((PVar "tree")) (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (EVar "clauseReadsFallthrough")) (EVar "clauses")) (EApp (EApp (EDictApp "any") (EVar "takesDictionary")) (EVar "clauses"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "CClause") (EApp (EApp (EMethodRef "map") (EApp (EVar "clauseParamVar") (EVar "clauses"))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "arity") (ELit (LInt 1))) true))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "CVar") (EApp (EVar "clauseParamName") (EVar "col"))) (EVar "AGlobal"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "clauseArm") (EVar "col"))) (EVar "clauses"))) (EVar "tree"))))))))))))
(DTypeSig false "sharedArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "sharedArity" ((PCons (PCon "CClause" (PVar "pats") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "n") (EApp (EMethodRef "length") (EVar "pats"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EDictApp "all") (ELam ((PCon "CClause" (PVar "ps") PWild)) (EBinOp "==" (EApp (EMethodRef "length") (EVar "ps")) (EVar "n")))) (EVar "rest"))) (EApp (EVar "Some") (EVar "n")) (EVar "None")))))
(DFunDef false "sharedArity" ((PList)) (EVar "None"))
(DTypeSig false "testedColumn" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "testedColumn" ((PVar "clauses") (PVar "arity")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "i")) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EVar "isVariable") (EApp (EApp (EVar "clauseParam") (EVar "i")) (EVar "c")))))) (EVar "clauses")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "arity") (ELit (LInt 1))) true)) (arm (PList) () (EApp (EVar "Some") (ELit (LInt 0)))) (arm (PList (PVar "i")) () (EApp (EVar "Some") (EVar "i"))) (arm PWild () (EVar "None"))))
(DTypeSig false "isVariable" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isVariable" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isVariable" ((PCon "PWild")) (EVar "True"))
(DFunDef false "isVariable" (PWild) (EVar "False"))
(DTypeSig false "clauseParam" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Pat"))))
(DFunDef false "clauseParam" ((PVar "i") (PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EVar "optionOr") (EVar "PWild")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "pats"))))
(DTypeSig false "clauseParamName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "clauseParamName" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "$clause")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "clauseParamVar" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyCon "Pat"))))
(DFunDef false "clauseParamVar" ((PVar "clauses") (PVar "i")) (EBlock (DoLet false false (PVar "bid") (EApp (EApp (EVar "optionOr") (EVar "noBinderId")) (EApp (EApp (EVar "findMap") (ELam ((PVar "c")) (EApp (EVar "varBinder") (EApp (EApp (EVar "clauseParam") (EVar "i")) (EVar "c"))))) (EVar "clauses")))) (DoExpr (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "clauseParamName") (EVar "i"))) (EVar "noDeclLoc")) (EVar "bid")))))
(DTypeSig false "varBinder" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "BinderId"))))
(DFunDef false "varBinder" ((PCon "PVar" PWild PWild (PVar "bid"))) (EApp (EVar "Some") (EVar "bid")))
(DFunDef false "varBinder" (PWild) (EVar "None"))
(DTypeSig false "clauseArm" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "CArm"))))
(DFunDef false "clauseArm" ((PVar "col") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "lets") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "paramLet") (EVar "col"))) (EApp (EVar "indexed") (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EVar "clauseParam") (EVar "col")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))) (EListLit)) (EIf (EApp (EMethodRef "isEmpty") (EVar "lets")) (EVar "body") (EApp (EVar "CBlock") (EBinOp "++" (EVar "lets") (EApp (EVar "statements") (EVar "body")))))))))
(DTypeSig false "paramLet" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "paramLet" ((PVar "col") (PTuple (PVar "i") (PAs "pat" (PCon "PVar" PWild PWild PWild)))) (EIf (EBinOp "==" (EVar "i") (EVar "col")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EVar "CVar") (EApp (EVar "clauseParamName") (EVar "i"))) (EVar "AGlobal"))))))
(DFunDef false "paramLet" (PWild PWild) (EListLit))
(DTypeSig false "clauseReadsFallthrough" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "clauseReadsFallthrough" ((PCon "CClause" PWild (PVar "body"))) (EApp (EVar "readsFallthrough") (EVar "body")))
(DTypeSig false "takesDictionary" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "takesDictionary" ((PCon "CClause" (PVar "pats") PWild)) (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))))
(DTypeSig false "switchTree" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "CTree"))))))
(DFunDef false "switchTree" ((PVar "facts") (PVar "loc") (PVar "pats")) (ELetGroup ((lgb "go" (clause ((PVar "seen") (PVar "branches") (PCons (PTuple (PVar "i") (PVar "pat")) (PVar "rest"))) (EIf (EApp (EVar "isVariable") (EVar "pat")) (EApp (EVar "Some") (EIf (EApp (EMethodRef "isEmpty") (EVar "branches")) (EApp (EVar "CTLeaf") (EVar "i")) (EApp (EApp (EVar "CTSwitch") (EApp (EVar "reverseL") (EVar "branches"))) (EApp (EVar "CTLeaf") (EVar "i"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "patternHead") (EVar "facts")) (EVar "pat"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "head")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "seen")) (EVar "branches")) (EVar "rest")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EApp (EApp (EVar "CTBranch") (EVar "head")) (EApp (EVar "CTLeaf") (EVar "i"))) (EVar "branches"))) (EVar "rest"))))))))) (clause ((PVar "seen") (PVar "branches") (PList)) (EIf (EApp (EApp (EVar "coversRoster") (EVar "facts")) (EVar "seen")) (EApp (EVar "Some") (EApp (EApp (EVar "CTSwitch") (EApp (EVar "reverseL") (EVar "branches"))) (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "loc"))))) (EVar "None"))))) (EApp (EApp (EApp (EVar "go") (EVar "omEmpty")) (EListLit)) (EApp (EVar "indexed") (EVar "pats")))))
(DTypeSig false "patternHead" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "CHead"))))))
(DFunDef false "patternHead" ((PVar "facts") (PCon "PCon" (PVar "c") PWild (PVar "subs"))) (EIf (EBinOp "&&" (EApp (EApp (EDictApp "all") (EVar "isVariable")) (EVar "subs")) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "subs"))))) (EApp (EVar "Some") (ETuple (EVar "c") (EApp (EApp (EVar "HCon") (EVar "c")) (EApp (EMethodRef "length") (EVar "subs"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "patternHead" (PWild PWild) (EVar "None"))
(DTypeSig false "coversRoster" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "coversRoster" ((PVar "facts") (PVar "seen")) (EMatch (EApp (EVar "omKeys") (EVar "seen")) (arm (PCons (PVar "c") PWild) () (EMatch (EApp (EApp (EVar "declaredCtorOwner") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (arm (PCon "Some" (PVar "owner")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EFieldAccess (EVar "facts") "ctors") "rosters")) (arm (PCon "Some" (PVar "roster")) () (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "roster")) (EApp (EVar "omSize") (EVar "seen"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EVar "r")) (EVar "seen")))) (EVar "roster")))) (arm (PCon "None") () (EVar "False")))) (arm (PCon "None") () (EVar "False")))) (arm (PList) () (EVar "False"))))
(DTypeSig false "candidate" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Callee"))))))
(DFunDef false "candidate" ((PVar "facts") (PVar "pats") (PVar "body")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "pats")))) (EApp (EApp (EDictApp "all") (EApp (EVar "admitsParam") (EVar "facts"))) (EVar "pats"))) (EBinOp "<=" (EApp (EVar "coreSize") (EVar "body")) (EVar "inlineBudget"))) (EApp (EVar "not") (EApp (EVar "bindsDictionary") (EVar "body")))) (EBlock (DoLet false false (PVar "guarded") (EApp (EVar "skipOtherwise") (EVar "body"))) (DoExpr (EApp (EVar "Some") (ERecordCreate "Callee" ((fa "ceParams" (EVar "pats")) (fa "ceBody" (EVar "guarded")) (fa "ceSize" (EApp (EVar "coreSize") (EVar "guarded"))) (fa "ceFree" (EApp (EApp (EVar "freeNames") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "guarded"))) (fa "ceSigned" (EVar "None")) (fa "ceBranches" (EApp (EVar "hasBranch") (EVar "guarded"))) (fa "ceFallsThrough" (EApp (EVar "readsFallthrough") (EVar "guarded"))) (fa "ceEntry" (EVar "False")) (fa "ceRaises" (EApp (EVar "raisesUnsited") (EVar "guarded"))) (fa "ceForwards" (EApp (EVar "forwardsToWorker") (EVar "guarded"))) (fa "ceUnwraps" (EApp (EApp (EVar "callsField") (EVar "pats")) (EVar "guarded")))))))) (EVar "None")))
(DTypeSig false "callsField" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "callsField" ((PVar "pats") (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild)) (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "f")) (EApp (EApp (EDictApp "flatMap") (EVar "fieldBinders")) (EVar "pats"))) (EApp (EApp (EDictApp "all") (EVar "isAtomArg")) (EVar "args"))))
(DFunDef false "callsField" (PWild PWild) (EVar "False"))
(DTypeSig false "fieldBinders" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldBinders" ((PCon "PCon" PWild PWild (PVar "subs"))) (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "subs")))
(DFunDef false "fieldBinders" (PWild) (EListLit))
(DTypeSig false "isAtomArg" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isAtomArg" ((PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isAtomArg" ((PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isAtomArg" (PWild) (EVar "False"))
(DTypeSig false "bindsDictionary" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "bindsDictionary" ((PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "bindsDictionaryHere") (EVar "n"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "bindsDictionaryHere" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "bindsDictionaryHere" ((PCon "CLam" (PVar "pats") PWild)) (EApp (EApp (EDictApp "any") (EVar "namesDictionary")) (EVar "pats")))
(DFunDef false "bindsDictionaryHere" ((PCon "CLetGroup" (PVar "binds") PWild)) (EApp (EApp (EDictApp "any") (EVar "bindTakesDictionary")) (EVar "binds")))
(DFunDef false "bindsDictionaryHere" (PWild) (EVar "False"))
(DTypeSig false "bindTakesDictionary" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "bindTakesDictionary" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "any") (EVar "clauseTakesDictionary")) (EVar "clauses")))
(DTypeSig false "clauseTakesDictionary" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "clauseTakesDictionary" ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EDictApp "any") (EVar "namesDictionary")) (EVar "pats")))
(DTypeSig false "namesDictionary" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "namesDictionary" ((PVar "pat")) (EApp (EApp (EDictApp "any") (EApp (EVar "startsWith") (ELit (LString "$dict")))) (EApp (EVar "patBinders") (EVar "pat"))))
(DTypeSig false "admitsParam" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "admitsParam" (PWild (PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "admitsParam" ((PVar "facts") (PCon "PCon" (PVar "c") PWild (PVar "subs"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "subs")) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "subs"))))) (EApp (EApp (EVar "onlyConstructor") (EVar "facts")) (EVar "c"))))
(DFunDef false "admitsParam" (PWild PWild) (EVar "False"))
(DTypeSig false "onlyConstructor" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "onlyConstructor" ((PVar "facts") (PVar "c")) (EMatch (EApp (EApp (EVar "declaredCtorOwner") (EFieldAccess (EVar "facts") "ctors")) (EVar "c")) (arm (PCon "Some" (PVar "owner")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EFieldAccess (EVar "facts") "ctors") "rosters")) (arm (PCon "Some" (PList PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "entryTable" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Callee")))))
(DFunDef false "entryTable" ((PVar "facts") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoLet false false (PVar "repeated") (EApp (EVar "repeatedKeys") (EApp (EApp (EMethodRef "map") (EVar "entryRowOf")) (EVar "impls")))) (DoLet false false (PVar "single") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "ent")) (EApp (EApp (EApp (EApp (EVar "entryRow") (EVar "facts")) (EVar "repeated")) (EVar "ent")) (EVar "acc")))) (EVar "omEmpty")) (EVar "impls"))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "entryGroup") (EVar "repeated"))) (EVar "omEmpty")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "key")) (EApp (EApp (EApp (EApp (EVar "clausesRow") (EVar "facts")) (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups")))) (EVar "acc")))) (EVar "single")) (EApp (EVar "omKeys") (EVar "groups"))))))
(DTypeSig false "entryGroup" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyFun (TyCon "CImplEntry") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry")))))))
(DFunDef false "entryGroup" ((PVar "repeated") (PVar "groups") (PVar "ent")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "entryRowOf") (EVar "ent"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "repeated")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "ent") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups"))))) (EVar "groups")) (EVar "groups")))))
(DTypeSig false "clausesRow" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Callee")) (TyApp (TyCon "OrdMap") (TyCon "Callee")))))))
(DFunDef false "clausesRow" ((PVar "facts") (PVar "key") (PVar "revEntries") (PVar "acc")) (EMatch (EApp (EVar "reverseL") (EVar "revEntries")) (arm (PAs "ents" (PCons (PVar "first") PWild)) () (EMatch (EApp (EApp (EApp (EVar "mergedClauses") (EVar "facts")) (EVar "noDeclLoc")) (EApp (EApp (EMethodRef "map") (EVar "entryClause")) (EVar "ents"))) (arm (PCon "Some" (PCon "CClause" (PVar "pats") (PVar "body"))) () (EMatch (EApp (EApp (EApp (EVar "candidate") (EVar "facts")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PVar "callee")) () (EIf (EApp (EApp (EVar "callsOwnMethod") (EVar "first")) (EFieldAccess (EVar "callee") "ceBody")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ERecordUpdate (EVar "callee") ((fa "ceEntry" (EVar "True"))))) (EVar "acc")))) (arm (PCon "None") () (EVar "acc")))) (arm (PCon "None") () (EVar "acc")))) (arm (PList) () (EVar "acc"))))
(DTypeSig true "entryClause" (TyFun (TyCon "CImplEntry") (TyCon "CClause")))
(DFunDef false "entryClause" ((PVar "ent")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "ent"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))
(DTypeSig false "entryRowKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryRowKey" ((PVar "method") (PVar "word")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "word")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig false "entryRowOf" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryRowOf" ((PVar "ent")) (EApp (EApp (EVar "entryRowKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent"))))
(DTypeSig false "repeatedKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "repeatedKeys" ((PVar "keys")) (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteKey")) (ETuple (EVar "omEmpty") (EVar "omEmpty"))) (EVar "keys"))))
(DTypeSig false "noteKey" (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "noteKey" ((PTuple (PVar "seen") (PVar "repeated")) (PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (ETuple (EVar "seen") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "repeated"))) (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen")) (EVar "repeated"))))
(DTypeSig false "entryRow" (TyFun (TyCon "SimplifyFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CImplEntry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Callee")) (TyApp (TyCon "OrdMap") (TyCon "Callee")))))))
(DFunDef false "entryRow" ((PVar "facts") (PVar "repeated") (PVar "ent") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "entryRowOf") (EVar "ent"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "repeated"))) (EMatch (EApp (EVar "entryParts") (EVar "ent")) (arm (PTuple (PVar "pats") (PVar "body")) () (EMatch (EApp (EApp (EApp (EVar "candidate") (EVar "facts")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PVar "callee")) () (EIf (EApp (EApp (EVar "callsOwnMethod") (EVar "ent")) (EFieldAccess (EVar "callee") "ceBody")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ERecordUpdate (EVar "callee") ((fa "ceEntry" (EVar "True"))))) (EVar "acc")))) (arm (PCon "None") () (EVar "acc"))))) (EVar "acc")))))
(DTypeSig false "callsOwnMethod" (TyFun (TyCon "CImplEntry") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "callsOwnMethod" ((PVar "ent") (PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "namesEntry") (EVar "ent")) (EVar "n"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "namesEntry" (TyFun (TyCon "CImplEntry") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "namesEntry" ((PVar "ent") (PCon "CMethod" (PVar "m") (PVar "ev"))) (EBinOp "&&" (EBinOp "==" (EVar "m") (EApp (EVar "entryMethod") (EVar "ent"))) (EBinOp "==" (EApp (EVar "instanceWord") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "Some") (EApp (EVar "entryKey") (EVar "ent"))))))
(DFunDef false "namesEntry" (PWild PWild) (EVar "False"))
(DTypeSig false "signedReturn" (TyFun (TyApp (TyCon "Option") (TyCon "BinderRow")) (TyApp (TyCon "Option") (TyCon "RuntimeType"))))
(DFunDef false "signedReturn" ((PCon "Some" (PVar "row"))) (EIf (EFieldAccess (EVar "row") "brSigned") (EFieldAccess (EVar "row") "brReturns") (EVar "None")))
(DFunDef false "signedReturn" ((PCon "None")) (EVar "None"))
(DTypeSig true "coreSize" (TyFun (TyCon "CExpr") (TyCon "Int")))
(DFunDef false "coreSize" ((PVar "ex")) (EApp (EApp (EVar "coreSizeGo") (EListLit (EVar "ex"))) (ELit (LInt 0))))
(DTypeSig false "coreSizeGo" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "coreSizeGo" ((PList) (PVar "n")) (EVar "n"))
(DFunDef false "coreSizeGo" ((PCons (PVar "x") (PVar "rest")) (PVar "n")) (EIf (EBinOp ">" (EVar "n") (EVar "inlineBudget")) (EVar "n") (EMatch (EApp (EVar "coreChildren") (EVar "x")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EVar "coreSizeGo") (EBinOp "++" (EVar "kids") (EVar "rest"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (arm (PCon "None") () (EBinOp "+" (EVar "inlineBudget") (ELit (LInt 1)))))))
(DTypeSig false "coreChildren" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "coreChildren" ((PCon "CLit" PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CVar" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EApp (EVar "Some") (EBinOp "::" (EVar "f") (EVar "args"))))
(DFunDef false "coreChildren" ((PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EApp (EVar "Some") (EListLit (EVar "l") (EVar "r"))))
(DFunDef false "coreChildren" ((PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EVar "Some") (EListLit (EVar "x"))))
(DFunDef false "coreChildren" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EVar "Some") (EListLit (EVar "c") (EVar "t") (EVar "f"))))
(DFunDef false "coreChildren" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EApp (EVar "Some") (EListLit (EVar "e1") (EVar "e2"))))
(DFunDef false "coreChildren" ((PCon "CBlock" (PVar "stmts"))) (EApp (EVar "Some") (EApp (EVar "stmtExprs") (EVar "stmts"))))
(DFunDef false "coreChildren" ((PCon "CTuple" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "coreChildren" ((PCon "CMethod" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CDict" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "Some") (EListLit (EVar "e"))))
(DFunDef false "coreChildren" ((PCon "CLam" PWild (PVar "body"))) (EApp (EVar "Some") (EListLit (EVar "body"))))
(DFunDef false "coreChildren" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EApp (EVar "Some") (EBinOp "::" (EVar "scrut") (EApp (EApp (EDictApp "flatMap") (EVar "armChildren")) (EVar "arms")))))
(DFunDef false "coreChildren" ((PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "bindExprs")) (EVar "binds")) (EListLit (EVar "body")))))
(DFunDef false "coreChildren" ((PCon "CFieldAccess" (PVar "e") PWild PWild PWild)) (EApp (EVar "Some") (EListLit (EVar "e"))))
(DFunDef false "coreChildren" ((PCon "CList" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "coreChildren" (PWild) (EVar "None"))
(DTypeSig false "bindExprs" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "bindExprs" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EMethodRef "map") (EVar "clauseBody")) (EVar "clauses")))
(DTypeSig false "stmtExprs" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "stmtExprs" ((PList)) (EListLit))
(DFunDef false "stmtExprs" ((PCons (PCon "CSExpr" (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
(DFunDef false "stmtExprs" ((PCons (PCon "CSLet" PWild PWild (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
(DFunDef false "stmtExprs" ((PCons (PCon "CSAssign" PWild (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
