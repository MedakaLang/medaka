# META
source_lines=727
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Addr(..), Pat(..), RecPatField(..)}
import ir.core_ir.{
  CArm(..),
  CBind(..),
  CClause(..),
  CExpr(..),
  CField(..),
  CGuard(..),
  CImplBody(..),
  CImplEntry(..),
  CProgram(..),
  CStmt(..),
  DeclFacts,
  MethodEvidence(..),
  entryBody,
  entryKey,
  givenNames,
  implOwner,
  leadingDictParams,
}
import ir.core_walk.{
  bindName,
  bindNames,
  bindPats,
  clauseBody,
  fieldExpr,
  foldExpr,
  rewriteExpr,
}
import ir.core_opt_static.{isFunctionBind}
import ir.let_group.{byCycle}
import list.{get, reverse}
import map.{entries}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omFromPairs,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
  restrictedPairs,
}
import types.symbol_origins.{SymbolOrigin(..), moduleOwner}
-- Core IR lambda lifting of local functions, as GHC's late lambda lifting does
-- for a binding its goodToLift test admits: a let-group function becomes a top-level
-- function under its own name, its binder id and clauses kept, with one trailing
-- parameter per local it captures, and every call passes those locals.  The
-- emitters then see a direct call of a top-level function: no closure is built
-- on entry to the enclosing function, and a self call can be a tail call.
--
-- Members that reference one another (a strongly connected run of the group's
-- references, which the group itself need not be) are lifted together, each
-- taking the captures of the whole run.  A member of a run is lifted when:
-- - every occurrence, in the group's body and in the clauses of its run, is the
--   head of an application of exactly its clause arity, counted from the
--   arguments; a member with dictionary parameters of its own is applied
--   through a `CDict` and counts its arity without them;
-- - the closures its occurrences sit in stay small.  A closure that calls the
--   member holds one word for it before the lift and the run's captures after.
--   With at most one capture no closure grows.  With more, every such closure
--   must be one that a pass through the group builds at most once, and the words
--   they gain together may not pass the size of the member's own closure, which
--   the lift saves (`closuresPay`);
-- - none of its captures is a member lifted beside it: the group is judged again
--   once those are gone, with their captures in place of their names;
-- - it is a function (`core_opt_static.isFunctionBind`); its own dictionaries
--   stay leading while the captures trail;
-- - its parameters and captures number at most `liftArityCap`;
-- - at no call does a binder between the group and the call rebind a captured
--   name, since the call passes each capture by name;
-- - the run names no captured local as a `CDict` head, which only a function in
--   scope can answer;
-- - the program defines its name once, so the lifted name is unique.
--
-- A capture is a name its clauses read and the scope at the group binds: a
-- variable, a sibling outside the run or an enclosing local function, or a
-- dictionary named by a route (`givenNames`), whether in a `CMethod` or in the
-- routes of a `CDict`.  Every `CVar` carries `AGlobal` at this point, so
-- the scope is tracked here, by the rules of `core_walk.rewriteExprScoped`.  A
-- capture parameter is a `PVar` that takes the captured binder's id, so it keeps
-- that binder's runtime type, and a call passes it as a `CVar` of the same name.
-- A clause whose own patterns bind the captured name cannot read the capture, and
-- there the parameter takes a name nothing reads.

-- The most parameters plus captures a lifted function takes: the six argument
-- registers of the SysV calling convention.
export
liftArityCap : Int
liftArityCap = 6

-- What a lifting walk carries: the names the program binds more than once and
-- the lifted functions, newest first.
-- [owner] is the top-level function being walked, or inside an impl the
-- `moduleOwner` of the module that declares it; each lifted function is kept
-- with the owner it came out of.
data Lifter = Lifter {
  copied : OrdMap Unit,
  lifted : Ref (List (CBind, String)),
  owner : Ref String,
}

-- A captured local and the parameter that binds it.
data Capture = Capture { capName : String, capParam : Pat }

-- An admitted member and its captures.
data Lifted = Lifted { source : CBind, captures : List Capture }

-- A member's clause arity and how many of its leading parameters are its own
-- dictionaries.
data Shape = Shape { arity : Int, ndict : Int }

-- How a call of a member must look: its argument count, counted without the
-- member's own dictionaries, and whether a `CDict` heads it.
-- [passed] are the captures the lifted call takes, [runId] names the member's
-- run by its first member, and [runUses] counts the run's occurrences.
data CallShape = CallShape {
  argCount : Int,
  wantsDict : Bool,
  passed : List String,
  runId : String,
  runWidth : Int,
  runUses : Ref Uses,
}

-- The variable an application is headed by, and whether a `CDict` heads it.
data Head = Head { headVar : String, viaDict : Bool }

-- Lift every admitted local function of [prog].  Each lifted function gets a
-- generated symbol origin, since `core_validate` requires one of every
-- top-level function.
export
liftLocalFunctions : CProgram -> CProgram
liftLocalFunctions (CProgram binds ctorArs ctorTypes impls mctx facts) =
  let lf = Lifter {
    copied = copiedNames binds impls,
    lifted = Ref [],
    owner = Ref "",
  }
  let binds2 = map (liftOwned lf) binds
  let impls2 = map (liftEntryOwned lf facts) impls
  let lifted = reverse !lf.lifted
  CProgram
    (binds2 ++ map fst lifted)
    ctorArs
    ctorTypes
    impls2
    mctx
    (withLiftedOrigins lifted facts)

-- Whether [b] is lifted from its group inside [root], where the only locals
-- in scope outside [root] are the ones [root] binds: a top-level clause is
-- passed as a `CLam` of its parameters and body.  The pass also refuses a name
-- the program defines twice, which one expression cannot show.
export
liftable : CBind -> CExpr -> Bool
liftable b root = foldScoped (admittedAt b) rootCtx False root

admittedAt : CBind -> Ctx -> Bool -> CExpr -> Bool
admittedAt b c found (CLetGroup binds body) =
  found
    || elem (bindName b) (bindNames binds)
      && omHasKey
        (bindName b)
        (admit (omFromNames (bindNames binds) c.bound) omEmpty binds body)
admittedAt _ _ found _ = found

withLiftedOrigins : List (CBind, String) -> DeclFacts -> DeclFacts
withLiftedOrigins lifted facts = match facts.factSymbolOrigins
  None => facts
  Some origins =>
    let functions =
      fold
        (acc (b, owner) =>
          let name = bindName b
          let parts = if owner == "" then [name] else [name, owner]
          omInsert name (GeneratedOrigin "lifted-local" parts) acc)
        origins.functions
        lifted
    { facts | factSymbolOrigins = Some ({ origins | functions = functions }) }

-- ── admission ─────────────────────────────────────────────────────────────

-- The captures of each member of the group [binds] over [body] that is lifted;
-- [scope] holds the locals bound at the group, its members included.  Members
-- that reference one another are lifted together, with the captures of them all.
-- One walk of the group judges the calls of every run.
admit : OrdMap a -> OrdMap Unit -> List CBind -> CExpr -> OrdMap (List String)
admit scope copied binds body =
  let read = map (b => (b, freeNames (bindClauses b))) binds
  let candidates = filterMap (candidate scope copied) (byCycle omKeys read)
  let calls = omFromPairs (flatMap runCalls candidates) omEmpty
  if not (isEmpty candidates) then noteCalls calls binds body
  fold admitRun omEmpty candidates

-- [acc] with [run], if its calls allow the lift and neither it nor a run admitted
-- before it captures a member of the other.
admitRun : OrdMap (List String) -> Run -> OrdMap (List String)
admitRun acc run
  | liftsRun (length run.ruCaptures) !run.ruUses
    && not (any (x => omHasKey x acc) run.ruCaptures)
    && not (any (capturesOneOf (bindNames run.ruMembers)) acc) =
    omFromPairs (map (b => (bindName b, run.ruCaptures)) run.ruMembers) acc
  | otherwise = acc

capturesOneOf : List String -> List String -> Bool
capturesOneOf members captures = any (x => elem x members) captures

-- A run the lift takes when its calls allow it.
data Run = Run {
  ruMembers : List CBind,
  ruCaptures : List String,
  ruUses : Ref Uses,
}

-- [run], each member with the names it reads, unless its own shape refuses it.
candidate : OrdMap a -> OrdMap Unit -> List (CBind, OrdMap Bool) -> Option Run
candidate scope copied run = do
  let binds = map fst run
  shapes <- allShapes binds
  let members = bindNames binds
  let free = fold readBoth omEmpty (map snd run)
  let captures =
    filter (x => not (elem x members) && omHasKey x scope) (omKeys free)
  if any (x => omHasKey x copied) members
    || any (sh => sh.arity + length captures > liftArityCap) shapes
    || any (x => omLookup x free == Some True) captures then
    None
  else
    Some (Run binds captures (Ref (Uses 0 0 0 False)))

-- The names either of two members reads, `True` for one that either reads as the
-- head of a `CDict`.
readBoth : OrdMap Bool -> OrdMap Bool -> OrdMap Bool
readBoth one two =
  fold
    (acc (x, dictHead) =>
      omInsert x (dictHead || omLookup x acc == Some True) acc)
    one
    (entries two)

runCalls : Run -> List (String, CallShape)
runCalls run =
  filterMap
    (b =>
      map
        (sh => (
          bindName b,
          CallShape {
            argCount = sh.arity - sh.ndict,
            wantsDict = sh.ndict > 0,
            passed = run.ruCaptures,
            runId = optionOr "" (get 0 (bindNames run.ruMembers)),
            runWidth = length run.ruCaptures,
            runUses = run.ruUses,
          },
        ))
        (shapeOf b))
    run.ruMembers

-- The clause arity of [b] and how many of its leading parameters are its own
-- dictionaries, if its clauses share one arity and a call can name an argument.
shapeOf : CBind -> Option Shape
shapeOf (b@(CBind _ clauses _ _)) = do
  arity <- clauseArity clauses
  let ndict = match clauses
    (CClause pats _) :: _ => leadingDictParams pats
    [] => 0
  if isFunctionBind b then Some (Shape arity ndict) else None

allShapes : List CBind -> Option (List Shape)
allShapes run =
  let shapes = filterMap shapeOf run
  if length shapes == length run then Some shapes else None

-- The pattern count every clause shares, if they share one.
clauseArity : List CClause -> Option Int
clauseArity [] = None
clauseArity ((CClause pats _) :: rest) =
  let arity = length pats
  if all ((CClause ps _) => length ps == arity) rest then Some arity else None

-- Every name [clauses] read and do not bind themselves, `True` for one that is
-- the head of a `CDict`.
freeNames : List CClause -> OrdMap Bool
freeNames clauses =
  fold
    (acc (CClause pats body) =>
      foldScoped noteFree { rootCtx | bound = bindPats pats omEmpty } acc body)
    omEmpty
    clauses

noteFree : Ctx -> OrdMap Bool -> CExpr -> OrdMap Bool
noteFree c acc (CVar x _) = noteName c False acc x
noteFree c acc (CMethod _ ev) =
  fold
    (noteName c False)
    acc
    (givenNames (ev.meDispatch :: ev.mePrereqs ++ ev.meContext))
noteFree c acc (CDict x routes) =
  fold (noteName c False) (noteName c True acc x) (givenNames routes)
noteFree _ acc _ = acc

noteName : Ctx -> Bool -> OrdMap Bool -> String -> OrdMap Bool
noteName c dictHead acc x =
  if omHasKey x c.bound then
    acc
  else
    omInsert x (dictHead || omLookup x acc == Some True) acc

-- How the run's occurrences stand: the saturated calls, the variables, the
-- calls that sit in a closure outside the run, and whether one occurrence
-- refuses the lift outright.
data Uses = Uses { calls : Int, vars : Int, closed : Int, refused : Bool }

liftsRun : Int -> Uses -> Bool
liftsRun captures uses =
  not uses.refused
    && uses.vars == uses.calls
    && closuresPay captures uses.closed

-- Whether [closed] closures that hold [captures] words in place of one gain no
-- more than the member's closure takes: a header, two entries and its captures.
closuresPay : Int -> Int -> Bool
closuresPay captures closed = closed * (captures - 1) <= captures + 3

-- Count every occurrence of a member of [calls] in [body] and in the clauses of
-- [binds] with its run.
noteCalls : OrdMap CallShape -> List CBind -> CExpr -> Unit
noteCalls calls binds body =
  each
    ((CBind member clauses _ _) =>
      each
        ((CClause pats clauseBody) =>
          foldScoped
            (c _ e => noteUse calls (Some member) c e)
            { rootCtx | bound = bindPats pats omEmpty }
            ()
            clauseBody)
        clauses)
    binds
  foldScoped (c _ e => noteUse calls None c e) rootCtx () body

-- One node of the clauses of [member], or of the group's body.
noteUse : OrdMap CallShape -> Option String -> Ctx -> CExpr -> Unit
noteUse calls _ c (CVar x _) = noteVar calls c x
noteUse calls _ c (CDict x _) = noteVar calls c x
noteUse calls member c (CApp h args _) = match headName h
  Some head => match omLookup head.headVar calls
    Some call =>
      let u = !call.runUses
      if head.viaDict == call.wantsDict
        && length args == call.argCount
        && not (any (y => omHasKey y c.bound) call.passed)
        && (call.runWidth <= 1 || closureDepth calls member call c <= 1) then
        call.runUses := { u |
          calls = u.calls + 1,
          closed = u.closed + closureDepth calls member call c,
        }
      else
        call.runUses := { u | refused = True }
    None => ()
  None => ()
noteUse _ _ _ _ = ()

-- How many closures lie between the group and a call in the clauses of [member],
-- or in the group's body.  A closure inside a member is built on every call of
-- that member, so it counts as nested in a second one.
closureDepth : OrdMap CallShape -> Option String -> CallShape -> Ctx -> Int
closureDepth _ None _ c = c.closures
closureDepth calls (Some member) call c = match omLookup member calls
  Some own if own.runId == call.runId =>
    if c.closures == 0 then 0 else c.closures + 1
  _ => c.closures + 1

noteVar : OrdMap CallShape -> Ctx -> String -> Unit
noteVar calls c x = match omLookup x calls
  Some call =>
    let u = !call.runUses
    call.runUses :=
      { u | vars = u.vars + 1, refused = u.refused || omHasKey x c.bound }
  None => ()

headName : CExpr -> Option Head
headName (CVar x _) = Some (Head x False)
headName (CDict x _) = Some (Head x True)
headName _ = None

-- The names copied passes left defined more than once.
copiedNames : List CBind -> List CImplEntry -> OrdMap Unit
copiedNames binds impls =
  let bodies =
    flatMap (b => map clauseBody (bindClauses b)) binds ++ map entryBody impls
  let counts = fold (foldExpr countMembers) omEmpty bodies
  omFromNames
    (filter (x => omLookup x counts /= Some 1) (omKeys counts))
    omEmpty

countMembers : OrdMap Int -> CExpr -> OrdMap Int
countMembers acc (CLetGroup binds _) =
  fold
    (counts x => omInsert x (1 + optionOr 0 (omLookup x counts)) counts)
    acc
    (bindNames binds)
countMembers acc _ = acc

bindClauses : CBind -> List CClause
bindClauses (CBind _ clauses _ _) = clauses

-- ── the scoped fold ───────────────────────────────────────────────────────

-- Where a node sits, counted from where the fold started: the names bound on
-- the way, and how many lambdas and let-group functions lie between.
data Ctx = Ctx { bound : OrdMap Unit, closures : Int }

rootCtx : Ctx
rootCtx = Ctx { bound = omEmpty, closures = 0 }

within : List Pat -> Ctx -> Ctx
within pats c = { c | bound = bindPats pats c.bound }

-- Fold [f] over every node, a node before its children, each with its context.
foldScoped : (Ctx -> a -> CExpr -> a) -> Ctx -> a -> CExpr -> a
foldScoped f c acc e =
  fold
    (acc2 (c2, child) => foldScoped f c2 acc2 child)
    (f c acc e)
    (scopedChildren c e)

-- The immediate sub-expressions with the context each one sees.  The scope
-- rules are `core_walk.rewriteExprScoped`'s, and an assignment rebinds its name
-- for the statements after it.
scopedChildren : Ctx -> CExpr -> List (Ctx, CExpr)
scopedChildren _ (CLit _) = []
scopedChildren _ (CVar _ _) = []
scopedChildren c (CApp h args _) = at c (h :: args)
scopedChildren c (CLam pats body) =
  let inner = within pats c
  [({ inner | closures = inner.closures + 1 }, body)]
scopedChildren c (CLet isRec pat rhs body) =
  let inner = within [pat] c
  [(if isRec then inner else c, rhs), (inner, body)]
scopedChildren c (CLetGroup binds body) =
  let inner = { c | bound = omFromNames (bindNames binds) c.bound }
  flatMap (memberChildren { inner | closures = inner.closures + 1 }) binds
    ++ [(inner, body)]
scopedChildren c (CMatch scrut arms) =
  (c, scrut) :: flatMap (armChildren c) arms
scopedChildren c (CDecision scrut arms _) =
  (c, scrut) :: flatMap (armChildren c) arms
scopedChildren c (CIf cond t e) = at c [cond, t, e]
scopedChildren c (CBinPrim _ l r _ _) = at c [l, r]
scopedChildren c (CUnOp _ x _ _) = [(c, x)]
scopedChildren c (CTuple es) = at c es
scopedChildren c (CList es) = at c es
scopedChildren c (CRecord _ fields) = at c (map fieldExpr fields)
scopedChildren c (CFieldAccess x _ _ _) = [(c, x)]
scopedChildren c (CRecordUpdate _ base fields) =
  at c (base :: map fieldExpr fields)
scopedChildren c (CVariantUpdate _ base fields) =
  at c (base :: map fieldExpr fields)
scopedChildren c (CArray es) = at c es
scopedChildren c (CRangeList lo hi _) = at c [lo, hi]
scopedChildren c (CRangeArray lo hi _) = at c [lo, hi]
scopedChildren c (CBlock stmts) = stmtChildren c stmts
scopedChildren _ (CMethod _ _) = []
scopedChildren _ (CDict _ _) = []
scopedChildren c (CStatic e) = [(c, e)]

at : Ctx -> List CExpr -> List (Ctx, CExpr)
at c es = map (e => (c, e)) es

memberChildren : Ctx -> CBind -> List (Ctx, CExpr)
memberChildren c (CBind _ clauses _ _) =
  map ((CClause pats body) => (within pats c, body)) clauses

armChildren : Ctx -> CArm -> List (Ctx, CExpr)
armChildren c (CArm pat guards body) =
  let (guarded, inner) = guardChildren (within [pat] c) guards
  guarded ++ [(inner, body)]
armChildren c (CArmAlt pat guards _) =
  fst (guardChildren (within [pat] c) guards)

guardChildren : Ctx -> List CGuard -> (List (Ctx, CExpr), Ctx)
guardChildren c [] = ([], c)
guardChildren c ((CGBool e) :: rest) =
  let (more, out) = guardChildren c rest
  ((c, e) :: more, out)
guardChildren c ((CGBind p e) :: rest) =
  let (more, out) = guardChildren (within [p] c) rest
  ((c, e) :: more, out)

stmtChildren : Ctx -> List CStmt -> List (Ctx, CExpr)
stmtChildren _ [] = []
stmtChildren c ((CSExpr e) :: rest) = (c, e) :: stmtChildren c rest
stmtChildren c ((CSAssign x e) :: rest) =
  (c, e) :: stmtChildren { c | bound = omInsert x () c.bound } rest
stmtChildren c ((CSLet isRec pat e) :: rest) =
  let inner = within [pat] c
  (if isRec then inner else c, e) :: stmtChildren inner rest

-- ── the rewrite ───────────────────────────────────────────────────────────

-- [s] maps each local in scope to the parameter a capture of it would take.
liftOwned : Lifter -> CBind -> CBind
liftOwned lf b =
  lf.owner := bindName b
  liftMember lf omEmpty b

liftEntryOwned : Lifter -> DeclFacts -> CImplEntry -> CImplEntry
liftEntryOwned lf facts ent =
  lf.owner := match implOwner facts (entryKey ent)
    Some mid => moduleOwner mid
    None => ""
  liftImpl lf ent

liftMember : Lifter -> OrdMap Pat -> CBind -> CBind
liftMember lf s (CBind name clauses site bid) =
  CBind name (map (liftClause lf s) clauses) site bid

liftClause : Lifter -> OrdMap Pat -> CClause -> CClause
liftClause lf s (CClause pats body) =
  CClause pats (liftIn lf (withBinders pats s) body)

liftImpl : Lifter -> CImplEntry -> CImplEntry
liftImpl lf (CImplEntry n score arity (CImplTagged tag key iface sym ps pats body)) =
  CImplEntry
    n
    score
    arity
    (CImplTagged
      tag
      key
      iface
      sym
      ps
      pats
      (liftIn lf (withBinders pats omEmpty) body))
liftImpl lf (CImplEntry n score arity (CImplDefault iface tag key sym ps pats body)) =
  CImplEntry
    n
    score
    arity
    (CImplDefault
      iface
      tag
      key
      sym
      ps
      pats
      (liftIn lf (withBinders pats omEmpty) body))

-- Lift the admitted members of a group, then judge the members left again, as a
-- lifted sibling is no longer a capture.  A group that lifts nothing has its
-- insides lifted.
liftGroup : Lifter -> OrdMap Pat -> List CBind -> CExpr -> CExpr
liftGroup lf s binds body =
  let inner = omFromPairs (map memberParam binds) s
  let admitted = admit inner lf.copied binds body
  let lifts =
    filterMap
      (b =>
        map
          (captures => Lifted {
            source = b,
            captures =
              map ((x, p) => Capture x p) (restrictedPairs captures inner),
          })
          (omLookup (bindName b) admitted))
      binds
  match lifts
    [] => CLetGroup (map (liftMember lf inner) binds) (liftIn lf inner body)
    _ =>
      let pass =
        rewriteExpr (passCaptures (omFromPairs (map captureArgs lifts) omEmpty))
      each (emitLifted lf pass) lifts
      let gone = omFromNames (map (l => bindName l.source) lifts) omEmpty
      liftIn lf s (match filter (b => not (omHasKey (bindName b) gone)) binds
        [] => pass body
        kept => CLetGroup (map (passMember pass) kept) (pass body))

passMember : (CExpr -> CExpr) -> CBind -> CBind
passMember pass (CBind name clauses site bid) =
  CBind
    name
    (map ((CClause pats body) => CClause pats (pass body)) clauses)
    site
    bid

-- The lifted function, its own groups lifted in turn, with each capture a
-- trailing parameter of every clause.
emitLifted : Lifter -> (CExpr -> CExpr) -> Lifted -> Unit
emitLifted lf pass (Lifted (CBind name clauses site bid) captures) =
  let top =
    liftMember
      lf
      omEmpty
      (CBind
        name
        (map
          ((CClause pats body) =>
            CClause
              (pats ++ map (captureParam (bindPats pats omEmpty)) captures)
              (pass body))
          clauses)
        site
        bid)
  lf.lifted := (top, !lf.owner) :: !lf.lifted

-- The parameter that takes [c] in a clause whose own patterns bind [own].
captureParam : OrdMap Unit -> Capture -> Pat
captureParam own c = match c.capParam
  PVar x site bid if omHasKey x own => PVar "$unread$\{x}" site bid
  p => p

captureArgs : Lifted -> (String, List CExpr)
captureArgs l =
  (bindName l.source, map (c => CVar c.capName AGlobal) l.captures)

passCaptures : OrdMap (List CExpr) -> CExpr -> CExpr
passCaptures extra (e@(CApp (CVar f addr) args site)) = match omLookup f extra
  Some more => CApp (CVar f addr) (args ++ more) site
  None => e
passCaptures extra (e@(CApp (CDict f routes) args site)) =
  match omLookup f extra
    Some more => CApp (CDict f routes) (args ++ more) site
    None => e
passCaptures _ e = e

memberParam : CBind -> (String, Pat)
memberParam (CBind name _ site bid) = (name, PVar name site bid)

withBinders : List Pat -> OrdMap Pat -> OrdMap Pat
withBinders pats s = omFromPairs (flatMap binderParams pats) s

-- Each name [p] binds, with a variable pattern that has its site and id.
binderParams : Pat -> List (String, Pat)
binderParams (p@(PVar x _ _)) = [(x, p)]
binderParams (PAs x site bid p) = (x, PVar x site bid) :: binderParams p
binderParams (PCon _ _ ps) = flatMap binderParams ps
binderParams (PCons a b) = binderParams a ++ binderParams b
binderParams (PTuple ps) = flatMap binderParams ps
binderParams (PList ps) = flatMap binderParams ps
binderParams (POr (p :: _)) = binderParams p
binderParams (POr []) = []
binderParams (PRec _ _ fields _) = flatMap fieldParams fields
binderParams (PAnn p _ | PLoc _ p) = binderParams p
binderParams PWild = []
binderParams (PLit _) = []
binderParams (PRng _ _ _) = []

fieldParams : RecPatField -> List (String, Pat)
fieldParams (RecPatField label site bid None) = [(label, PVar label site bid)]
fieldParams (RecPatField _ _ _ (Some p)) = binderParams p

-- The scoped rebuild; a let-group is where the lifting happens.
liftIn : Lifter -> OrdMap Pat -> CExpr -> CExpr
liftIn _ _ (CLit l) = CLit l
liftIn _ _ (CVar x addr) = CVar x addr
liftIn lf s (CApp h args site) =
  CApp (liftIn lf s h) (map (liftIn lf s) args) site
liftIn lf s (CLam pats body) = CLam pats (liftIn lf (withBinders pats s) body)
liftIn lf s (CLet isRec pat rhs body) =
  let inner = withBinders [pat] s
  CLet
    isRec
    pat
    (liftIn lf (if isRec then inner else s) rhs)
    (liftIn lf inner body)
liftIn lf s (CLetGroup binds body) = liftGroup lf s binds body
liftIn lf s (CMatch scrut arms) =
  CMatch (liftIn lf s scrut) (map (liftArm lf s) arms)
liftIn lf s (CDecision scrut arms tree) =
  CDecision (liftIn lf s scrut) (map (liftArm lf s) arms) tree
liftIn lf s (CIf c t e) = CIf (liftIn lf s c) (liftIn lf s t) (liftIn lf s e)
liftIn lf s (CBinPrim op l r tag site) =
  CBinPrim op (liftIn lf s l) (liftIn lf s r) tag site
liftIn lf s (CUnOp op x tag loc) = CUnOp op (liftIn lf s x) tag loc
liftIn lf s (CTuple es) = CTuple (map (liftIn lf s) es)
liftIn lf s (CList es) = CList (map (liftIn lf s) es)
liftIn lf s (CRecord name fields) = CRecord name (map (liftField lf s) fields)
liftIn lf s (CFieldAccess x label name ord) =
  CFieldAccess (liftIn lf s x) label name ord
liftIn lf s (CRecordUpdate name base fields) =
  CRecordUpdate name (liftIn lf s base) (map (liftField lf s) fields)
liftIn lf s (CVariantUpdate con base fields) =
  CVariantUpdate con (liftIn lf s base) (map (liftField lf s) fields)
liftIn lf s (CArray es) = CArray (map (liftIn lf s) es)
liftIn lf s (CRangeList lo hi incl) =
  CRangeList (liftIn lf s lo) (liftIn lf s hi) incl
liftIn lf s (CRangeArray lo hi incl) =
  CRangeArray (liftIn lf s lo) (liftIn lf s hi) incl
liftIn lf s (CBlock stmts) = CBlock (liftStmts lf s stmts)
liftIn _ _ (CMethod name ev) = CMethod name ev
liftIn _ _ (CDict name routes) = CDict name routes
liftIn lf s (CStatic e) = CStatic (liftIn lf s e)

liftField : Lifter -> OrdMap Pat -> CField -> CField
liftField lf s (CField label ord e) = CField label ord (liftIn lf s e)

liftArm : Lifter -> OrdMap Pat -> CArm -> CArm
liftArm lf s (CArm pat guards body) =
  let (guards2, inner) = liftGuards lf (withBinders [pat] s) guards
  CArm pat guards2 (liftIn lf inner body)
liftArm lf s (CArmAlt pat guards owner) =
  CArmAlt pat (fst (liftGuards lf (withBinders [pat] s) guards)) owner

liftGuards : Lifter -> OrdMap Pat -> List CGuard -> (List CGuard, OrdMap Pat)
liftGuards _ s [] = ([], s)
liftGuards lf s ((CGBool e) :: rest) =
  let (more, out) = liftGuards lf s rest
  (CGBool (liftIn lf s e) :: more, out)
liftGuards lf s ((CGBind p e) :: rest) =
  let (more, out) = liftGuards lf (withBinders [p] s) rest
  (CGBind p (liftIn lf s e) :: more, out)

liftStmts : Lifter -> OrdMap Pat -> List CStmt -> List CStmt
liftStmts _ _ [] = []
liftStmts lf s ((CSExpr e) :: rest) =
  CSExpr (liftIn lf s e) :: liftStmts lf s rest
liftStmts lf s ((CSAssign x e) :: rest) =
  CSAssign x (liftIn lf s e) :: liftStmts lf s rest
liftStmts lf s ((CSLet isRec pat e) :: rest) =
  let inner = withBinders [pat] s
  CSLet isRec pat (liftIn lf (if isRec then inner else s) e)
    :: liftStmts lf inner rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Pat" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CStmt" true) (mem "DeclFacts" false) (mem "MethodEvidence" true) (mem "entryBody" false) (mem "entryKey" false) (mem "givenNames" false) (mem "implOwner" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindNames" false) (mem "bindPats" false) (mem "clauseBody" false) (mem "fieldExpr" false) (mem "foldExpr" false) (mem "rewriteExpr" false))))
(DUse false (UseGroup ("ir" "core_opt_static") ((mem "isFunctionBind" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "byCycle" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "reverse" false))))
(DUse false (UseGroup ("map") ((mem "entries" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "restrictedPairs" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true) (mem "moduleOwner" false))))
(DTypeSig true "liftArityCap" (TyCon "Int"))
(DFunDef false "liftArityCap" () (ELit (LInt 6)))
(DData Private "Lifter" () ((variant "Lifter" (ConNamed (field "copied" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "lifted" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyCon "String"))))) (field "owner" (TyApp (TyCon "Ref") (TyCon "String")))))) ())
(DData Private "Capture" () ((variant "Capture" (ConNamed (field "capName" (TyCon "String")) (field "capParam" (TyCon "Pat"))))) ())
(DData Private "Lifted" () ((variant "Lifted" (ConNamed (field "source" (TyCon "CBind")) (field "captures" (TyApp (TyCon "List") (TyCon "Capture")))))) ())
(DData Private "Shape" () ((variant "Shape" (ConNamed (field "arity" (TyCon "Int")) (field "ndict" (TyCon "Int"))))) ())
(DData Private "CallShape" () ((variant "CallShape" (ConNamed (field "argCount" (TyCon "Int")) (field "wantsDict" (TyCon "Bool")) (field "passed" (TyApp (TyCon "List") (TyCon "String"))) (field "runId" (TyCon "String")) (field "runWidth" (TyCon "Int")) (field "runUses" (TyApp (TyCon "Ref") (TyCon "Uses")))))) ())
(DData Private "Head" () ((variant "Head" (ConNamed (field "headVar" (TyCon "String")) (field "viaDict" (TyCon "Bool"))))) ())
(DTypeSig true "liftLocalFunctions" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "liftLocalFunctions" ((PCon "CProgram" (PVar "binds") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "lf") (ERecordCreate "Lifter" ((fa "copied" (EApp (EApp (EVar "copiedNames") (EVar "binds")) (EVar "impls"))) (fa "lifted" (EApp (EVar "Ref") (EListLit))) (fa "owner" (EApp (EVar "Ref") (ELit (LString ""))))))) (DoLet false false (PVar "binds2") (EApp (EApp (EVar "map") (EApp (EVar "liftOwned") (EVar "lf"))) (EVar "binds"))) (DoLet false false (PVar "impls2") (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftEntryOwned") (EVar "lf")) (EVar "facts"))) (EVar "impls"))) (DoLet false false (PVar "lifted") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "lf") "lifted")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "binds2") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "lifted")))) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "impls2")) (EVar "mctx")) (EApp (EApp (EVar "withLiftedOrigins") (EVar "lifted")) (EVar "facts"))))))
(DTypeSig true "liftable" (TyFun (TyCon "CBind") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "liftable" ((PVar "b") (PVar "root")) (EApp (EApp (EApp (EApp (EVar "foldScoped") (EApp (EVar "admittedAt") (EVar "b"))) (EVar "rootCtx")) (EVar "False")) (EVar "root")))
(DTypeSig false "admittedAt" (TyFun (TyCon "CBind") (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "admittedAt" ((PVar "b") (PVar "c") (PVar "found") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBinOp "||" (EVar "found") (EBinOp "&&" (EApp (EApp (EVar "elem") (EApp (EVar "bindName") (EVar "b"))) (EApp (EVar "bindNames") (EVar "binds"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "b"))) (EApp (EApp (EApp (EApp (EVar "admit") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EFieldAccess (EVar "c") "bound"))) (EVar "omEmpty")) (EVar "binds")) (EVar "body"))))))
(DFunDef false "admittedAt" (PWild PWild (PVar "found") PWild) (EVar "found"))
(DTypeSig false "withLiftedOrigins" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyCon "String"))) (TyFun (TyCon "DeclFacts") (TyCon "DeclFacts"))))
(DFunDef false "withLiftedOrigins" ((PVar "lifted") (PVar "facts")) (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EVar "facts")) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "b") (PVar "owner"))) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "b"))) (DoLet false false (PVar "parts") (EIf (EBinOp "==" (EVar "owner") (ELit (LString ""))) (EListLit (EVar "name")) (EListLit (EVar "name") (EVar "owner")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "GeneratedOrigin") (ELit (LString "lifted-local"))) (EVar "parts"))) (EVar "acc")))))) (EFieldAccess (EVar "origins") "functions")) (EVar "lifted"))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions")))))))))))))
(DTypeSig false "admit" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "admit" ((PVar "scope") (PVar "copied") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EApp (EVar "freeNames") (EApp (EVar "bindClauses") (EVar "b")))))) (EVar "binds"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "candidate") (EVar "scope")) (EVar "copied"))) (EApp (EApp (EVar "byCycle") (EVar "omKeys")) (EVar "read")))) (DoLet false false (PVar "calls") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "flatMap") (EVar "runCalls")) (EVar "candidates"))) (EVar "omEmpty"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "candidates"))) (EApp (EApp (EApp (EVar "noteCalls") (EVar "calls")) (EVar "binds")) (EVar "body")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "admitRun")) (EVar "omEmpty")) (EVar "candidates")))))
(DTypeSig false "admitRun" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Run") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "admitRun" ((PVar "acc") (PVar "run")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "liftsRun") (EApp (EVar "length") (EFieldAccess (EVar "run") "ruCaptures"))) (EUnOp "!" (EFieldAccess (EVar "run") "ruUses"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "acc")))) (EFieldAccess (EVar "run") "ruCaptures")))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "capturesOneOf") (EApp (EVar "bindNames") (EFieldAccess (EVar "run") "ruMembers")))) (EVar "acc")))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "bindName") (EVar "b")) (EFieldAccess (EVar "run") "ruCaptures")))) (EFieldAccess (EVar "run") "ruMembers"))) (EVar "acc")) (EIf (EVar "otherwise") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "capturesOneOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "capturesOneOf" ((PVar "members") (PVar "captures")) (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "members")))) (EVar "captures")))
(DData Private "Run" () ((variant "Run" (ConNamed (field "ruMembers" (TyApp (TyCon "List") (TyCon "CBind"))) (field "ruCaptures" (TyApp (TyCon "List") (TyCon "String"))) (field "ruUses" (TyApp (TyCon "Ref") (TyCon "Uses")))))) ())
(DTypeSig false "candidate" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Bool")))) (TyApp (TyCon "Option") (TyCon "Run"))))))
(DFunDef false "candidate" ((PVar "scope") (PVar "copied") (PVar "run")) (ELet false (PVar "binds") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "run")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "allShapes") (EVar "binds"))) (ELam ((PVar "shapes")) (ELet false (PVar "members") (EApp (EVar "bindNames") (EVar "binds")) (ELet false (PVar "free") (EApp (EApp (EApp (EVar "fold") (EVar "readBoth")) (EVar "omEmpty")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "run"))) (ELet false (PVar "captures") (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "x")) (EVar "members"))) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EApp (EVar "omKeys") (EVar "free"))) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "copied")))) (EVar "members")) (EApp (EApp (EVar "any") (ELam ((PVar "sh")) (EBinOp ">" (EBinOp "+" (EFieldAccess (EVar "sh") "arity") (EApp (EVar "length") (EVar "captures"))) (EVar "liftArityCap")))) (EVar "shapes"))) (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "free")) (EApp (EVar "Some") (EVar "True"))))) (EVar "captures"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Run") (EVar "binds")) (EVar "captures")) (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EVar "Uses") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "False")))))))))))))
(DTypeSig false "readBoth" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyApp (TyCon "OrdMap") (TyCon "Bool")))))
(DFunDef false "readBoth" ((PVar "one") (PVar "two")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "x") (PVar "dictHead"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "||" (EVar "dictHead") (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "acc")) (EApp (EVar "Some") (EVar "True"))))) (EVar "acc")))) (EVar "one")) (EApp (EVar "entries") (EVar "two"))))
(DTypeSig false "runCalls" (TyFun (TyCon "Run") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CallShape")))))
(DFunDef false "runCalls" ((PVar "run")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (ELam ((PVar "sh")) (ETuple (EApp (EVar "bindName") (EVar "b")) (ERecordCreate "CallShape" ((fa "argCount" (EBinOp "-" (EFieldAccess (EVar "sh") "arity") (EFieldAccess (EVar "sh") "ndict"))) (fa "wantsDict" (EBinOp ">" (EFieldAccess (EVar "sh") "ndict") (ELit (LInt 0)))) (fa "passed" (EFieldAccess (EVar "run") "ruCaptures")) (fa "runId" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "get") (ELit (LInt 0))) (EApp (EVar "bindNames") (EFieldAccess (EVar "run") "ruMembers"))))) (fa "runWidth" (EApp (EVar "length") (EFieldAccess (EVar "run") "ruCaptures"))) (fa "runUses" (EFieldAccess (EVar "run") "ruUses"))))))) (EApp (EVar "shapeOf") (EVar "b"))))) (EFieldAccess (EVar "run") "ruMembers")))
(DTypeSig false "shapeOf" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "Shape"))))
(DFunDef false "shapeOf" ((PAs "b" (PCon "CBind" PWild (PVar "clauses") PWild PWild))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "clauseArity") (EVar "clauses"))) (ELam ((PVar "arity")) (ELet false (PVar "ndict") (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EApp (EVar "leadingDictParams") (EVar "pats"))) (arm (PList) () (ELit (LInt 0)))) (EIf (EApp (EVar "isFunctionBind") (EVar "b")) (EApp (EVar "Some") (EApp (EApp (EVar "Shape") (EVar "arity")) (EVar "ndict"))) (EVar "None"))))))
(DTypeSig false "allShapes" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Shape")))))
(DFunDef false "allShapes" ((PVar "run")) (EBlock (DoLet false false (PVar "shapes") (EApp (EApp (EVar "filterMap") (EVar "shapeOf")) (EVar "run"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "length") (EVar "shapes")) (EApp (EVar "length") (EVar "run"))) (EApp (EVar "Some") (EVar "shapes")) (EVar "None")))))
(DTypeSig false "clauseArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "clauseArity" ((PList)) (EVar "None"))
(DFunDef false "clauseArity" ((PCons (PCon "CClause" (PVar "pats") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "length") (EVar "pats"))) (DoExpr (EIf (EApp (EApp (EVar "all") (ELam ((PCon "CClause" (PVar "ps") PWild)) (EBinOp "==" (EApp (EVar "length") (EVar "ps")) (EVar "arity")))) (EVar "rest")) (EApp (EVar "Some") (EVar "arity")) (EVar "None")))))
(DTypeSig false "freeNames" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "OrdMap") (TyCon "Bool"))))
(DFunDef false "freeNames" ((PVar "clauses")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "foldScoped") (EVar "noteFree")) (ERecordUpdate (EVar "rootCtx") ((fa "bound" (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty")))))) (EVar "acc")) (EVar "body")))) (EVar "omEmpty")) (EVar "clauses")))
(DTypeSig false "noteFree" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Bool"))))))
(DFunDef false "noteFree" ((PVar "c") (PVar "acc") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "noteName") (EVar "c")) (EVar "False")) (EVar "acc")) (EVar "x")))
(DFunDef false "noteFree" ((PVar "c") (PVar "acc") (PCon "CMethod" PWild (PVar "ev"))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "noteName") (EVar "c")) (EVar "False"))) (EVar "acc")) (EApp (EVar "givenNames") (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext"))))))
(DFunDef false "noteFree" ((PVar "c") (PVar "acc") (PCon "CDict" (PVar "x") (PVar "routes"))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "noteName") (EVar "c")) (EVar "False"))) (EApp (EApp (EApp (EApp (EVar "noteName") (EVar "c")) (EVar "True")) (EVar "acc")) (EVar "x"))) (EApp (EVar "givenNames") (EVar "routes"))))
(DFunDef false "noteFree" (PWild (PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "noteName" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Bool")))))))
(DFunDef false "noteName" ((PVar "c") (PVar "dictHead") (PVar "acc") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "c") "bound")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "||" (EVar "dictHead") (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "acc")) (EApp (EVar "Some") (EVar "True"))))) (EVar "acc"))))
(DData Private "Uses" () ((variant "Uses" (ConNamed (field "calls" (TyCon "Int")) (field "vars" (TyCon "Int")) (field "closed" (TyCon "Int")) (field "refused" (TyCon "Bool"))))) ())
(DTypeSig false "liftsRun" (TyFun (TyCon "Int") (TyFun (TyCon "Uses") (TyCon "Bool"))))
(DFunDef false "liftsRun" ((PVar "captures") (PVar "uses")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "uses") "refused")) (EBinOp "==" (EFieldAccess (EVar "uses") "vars") (EFieldAccess (EVar "uses") "calls"))) (EApp (EApp (EVar "closuresPay") (EVar "captures")) (EFieldAccess (EVar "uses") "closed"))))
(DTypeSig false "closuresPay" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "closuresPay" ((PVar "captures") (PVar "closed")) (EBinOp "<=" (EBinOp "*" (EVar "closed") (EBinOp "-" (EVar "captures") (ELit (LInt 1)))) (EBinOp "+" (EVar "captures") (ELit (LInt 3)))))
(DTypeSig false "noteCalls" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CallShape")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "noteCalls" ((PVar "calls") (PVar "binds") (PVar "body")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "CBind" (PVar "member") (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "each") (ELam ((PCon "CClause" (PVar "pats") (PVar "clauseBody"))) (EApp (EApp (EApp (EApp (EVar "foldScoped") (ELam ((PVar "c") PWild (PVar "e")) (EApp (EApp (EApp (EApp (EVar "noteUse") (EVar "calls")) (EApp (EVar "Some") (EVar "member"))) (EVar "c")) (EVar "e")))) (ERecordUpdate (EVar "rootCtx") ((fa "bound" (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty")))))) (ELit LUnit)) (EVar "clauseBody")))) (EVar "clauses")))) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldScoped") (ELam ((PVar "c") PWild (PVar "e")) (EApp (EApp (EApp (EApp (EVar "noteUse") (EVar "calls")) (EVar "None")) (EVar "c")) (EVar "e")))) (EVar "rootCtx")) (ELit LUnit)) (EVar "body")))))
(DTypeSig false "noteUse" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CallShape")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Ctx") (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "noteUse" ((PVar "calls") PWild (PVar "c") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "noteVar") (EVar "calls")) (EVar "c")) (EVar "x")))
(DFunDef false "noteUse" ((PVar "calls") PWild (PVar "c") (PCon "CDict" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "noteVar") (EVar "calls")) (EVar "c")) (EVar "x")))
(DFunDef false "noteUse" ((PVar "calls") (PVar "member") (PVar "c") (PCon "CApp" (PVar "h") (PVar "args") PWild)) (EMatch (EApp (EVar "headName") (EVar "h")) (arm (PCon "Some" (PVar "head")) () (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "head") "headVar")) (EVar "calls")) (arm (PCon "Some" (PVar "call")) () (EBlock (DoLet false false (PVar "u") (EUnOp "!" (EFieldAccess (EVar "call") "runUses"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "head") "viaDict") (EFieldAccess (EVar "call") "wantsDict")) (EBinOp "==" (EApp (EVar "length") (EVar "args")) (EFieldAccess (EVar "call") "argCount"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "y")) (EApp (EApp (EVar "omHasKey") (EVar "y")) (EFieldAccess (EVar "c") "bound")))) (EFieldAccess (EVar "call") "passed")))) (EBinOp "||" (EBinOp "<=" (EFieldAccess (EVar "call") "runWidth") (ELit (LInt 1))) (EBinOp "<=" (EApp (EApp (EApp (EApp (EVar "closureDepth") (EVar "calls")) (EVar "member")) (EVar "call")) (EVar "c")) (ELit (LInt 1))))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "call") "runUses")) (ERecordUpdate (EVar "u") ((fa "calls" (EBinOp "+" (EFieldAccess (EVar "u") "calls") (ELit (LInt 1)))) (fa "closed" (EBinOp "+" (EFieldAccess (EVar "u") "closed") (EApp (EApp (EApp (EApp (EVar "closureDepth") (EVar "calls")) (EVar "member")) (EVar "call")) (EVar "c"))))))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "call") "runUses")) (ERecordUpdate (EVar "u") ((fa "refused" (EVar "True"))))))))) (arm (PCon "None") () (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit))))
(DFunDef false "noteUse" (PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "closureDepth" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CallShape")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "CallShape") (TyFun (TyCon "Ctx") (TyCon "Int"))))))
(DFunDef false "closureDepth" (PWild (PCon "None") PWild (PVar "c")) (EFieldAccess (EVar "c") "closures"))
(DFunDef false "closureDepth" ((PVar "calls") (PCon "Some" (PVar "member")) (PVar "call") (PVar "c")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "member")) (EVar "calls")) (arm (PCon "Some" (PVar "own")) ((GBool (EBinOp "==" (EFieldAccess (EVar "own") "runId") (EFieldAccess (EVar "call") "runId")))) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "closures") (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "+" (EFieldAccess (EVar "c") "closures") (ELit (LInt 1))))) (arm PWild () (EBinOp "+" (EFieldAccess (EVar "c") "closures") (ELit (LInt 1))))))
(DTypeSig false "noteVar" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CallShape")) (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteVar" ((PVar "calls") (PVar "c") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "calls")) (arm (PCon "Some" (PVar "call")) () (EBlock (DoLet false false (PVar "u") (EUnOp "!" (EFieldAccess (EVar "call") "runUses"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "call") "runUses")) (ERecordUpdate (EVar "u") ((fa "vars" (EBinOp "+" (EFieldAccess (EVar "u") "vars") (ELit (LInt 1)))) (fa "refused" (EBinOp "||" (EFieldAccess (EVar "u") "refused") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "c") "bound")))))))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "headName" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Head"))))
(DFunDef false "headName" ((PCon "CVar" (PVar "x") PWild)) (EApp (EVar "Some") (EApp (EApp (EVar "Head") (EVar "x")) (EVar "False"))))
(DFunDef false "headName" ((PCon "CDict" (PVar "x") PWild)) (EApp (EVar "Some") (EApp (EApp (EVar "Head") (EVar "x")) (EVar "True"))))
(DFunDef false "headName" (PWild) (EVar "None"))
(DTypeSig false "copiedNames" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "copiedNames" ((PVar "binds") (PVar "impls")) (EBlock (DoLet false false (PVar "bodies") (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (EVar "clauseBody")) (EApp (EVar "bindClauses") (EVar "b"))))) (EVar "binds")) (EApp (EApp (EVar "map") (EVar "entryBody")) (EVar "impls")))) (DoLet false false (PVar "counts") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "foldExpr") (EVar "countMembers"))) (EVar "omEmpty")) (EVar "bodies"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "counts")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EVar "omKeys") (EVar "counts")))) (EVar "omEmpty")))))
(DTypeSig false "countMembers" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "countMembers" ((PVar "acc") (PCon "CLetGroup" (PVar "binds") PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "counts") (PVar "x")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "counts"))))) (EVar "counts")))) (EVar "acc")) (EApp (EVar "bindNames") (EVar "binds"))))
(DFunDef false "countMembers" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "bindClauses" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "CClause"))))
(DFunDef false "bindClauses" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EVar "clauses"))
(DData Private "Ctx" () ((variant "Ctx" (ConNamed (field "bound" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "closures" (TyCon "Int"))))) ())
(DTypeSig false "rootCtx" (TyCon "Ctx"))
(DFunDef false "rootCtx" () (ERecordCreate "Ctx" ((fa "bound" (EVar "omEmpty")) (fa "closures" (ELit (LInt 0))))))
(DTypeSig false "within" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Ctx") (TyCon "Ctx"))))
(DFunDef false "within" ((PVar "pats") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "bound" (EApp (EApp (EVar "bindPats") (EVar "pats")) (EFieldAccess (EVar "c") "bound"))))))
(DTypeSig false "foldScoped" (TyFun (TyFun (TyCon "Ctx") (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyCon "Ctx") (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))))))
(DFunDef false "foldScoped" ((PVar "f") (PVar "c") (PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PTuple (PVar "c2") (PVar "child"))) (EApp (EApp (EApp (EApp (EVar "foldScoped") (EVar "f")) (EVar "c2")) (EVar "acc2")) (EVar "child")))) (EApp (EApp (EApp (EVar "f") (EVar "c")) (EVar "acc")) (EVar "e"))) (EApp (EApp (EVar "scopedChildren") (EVar "c")) (EVar "e"))))
(DTypeSig false "scopedChildren" (TyFun (TyCon "Ctx") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))))))
(DFunDef false "scopedChildren" (PWild (PCon "CLit" PWild)) (EListLit))
(DFunDef false "scopedChildren" (PWild (PCon "CVar" PWild PWild)) (EListLit))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CApp" (PVar "h") (PVar "args") PWild)) (EApp (EApp (EVar "at") (EVar "c")) (EBinOp "::" (EVar "h") (EVar "args"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CLam" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "within") (EVar "pats")) (EVar "c"))) (DoExpr (EListLit (ETuple (ERecordUpdate (EVar "inner") ((fa "closures" (EBinOp "+" (EFieldAccess (EVar "inner") "closures") (ELit (LInt 1)))))) (EVar "body"))))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "within") (EListLit (EVar "pat"))) (EVar "c"))) (DoExpr (EListLit (ETuple (EIf (EVar "isRec") (EVar "inner") (EVar "c")) (EVar "rhs")) (ETuple (EVar "inner") (EVar "body"))))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (ERecordUpdate (EVar "c") ((fa "bound" (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EFieldAccess (EVar "c") "bound")))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "memberChildren") (ERecordUpdate (EVar "inner") ((fa "closures" (EBinOp "+" (EFieldAccess (EVar "inner") "closures") (ELit (LInt 1)))))))) (EVar "binds")) (EListLit (ETuple (EVar "inner") (EVar "body")))))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "::" (ETuple (EVar "c") (EVar "scrut")) (EApp (EApp (EVar "flatMap") (EApp (EVar "armChildren") (EVar "c"))) (EVar "arms"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "::" (ETuple (EVar "c") (EVar "scrut")) (EApp (EApp (EVar "flatMap") (EApp (EVar "armChildren") (EVar "c"))) (EVar "arms"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CIf" (PVar "cond") (PVar "t") (PVar "e"))) (EApp (EApp (EVar "at") (EVar "c")) (EListLit (EVar "cond") (EVar "t") (EVar "e"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EApp (EApp (EVar "at") (EVar "c")) (EListLit (EVar "l") (EVar "r"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EListLit (ETuple (EVar "c") (EVar "x"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EVar "at") (EVar "c")) (EVar "es")))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "at") (EVar "c")) (EVar "es")))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "at") (EVar "c")) (EApp (EApp (EVar "map") (EVar "fieldExpr")) (EVar "fields"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CFieldAccess" (PVar "x") PWild PWild PWild)) (EListLit (ETuple (EVar "c") (EVar "x"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EVar "at") (EVar "c")) (EBinOp "::" (EVar "base") (EApp (EApp (EVar "map") (EVar "fieldExpr")) (EVar "fields")))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EVar "at") (EVar "c")) (EBinOp "::" (EVar "base") (EApp (EApp (EVar "map") (EVar "fieldExpr")) (EVar "fields")))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CArray" (PVar "es"))) (EApp (EApp (EVar "at") (EVar "c")) (EVar "es")))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "at") (EVar "c")) (EListLit (EVar "lo") (EVar "hi"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "at") (EVar "c")) (EListLit (EVar "lo") (EVar "hi"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "stmtChildren") (EVar "c")) (EVar "stmts")))
(DFunDef false "scopedChildren" (PWild (PCon "CMethod" PWild PWild)) (EListLit))
(DFunDef false "scopedChildren" (PWild (PCon "CDict" PWild PWild)) (EListLit))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CStatic" (PVar "e"))) (EListLit (ETuple (EVar "c") (EVar "e"))))
(DTypeSig false "at" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))))))
(DFunDef false "at" ((PVar "c") (PVar "es")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EVar "c") (EVar "e")))) (EVar "es")))
(DTypeSig false "memberChildren" (TyFun (TyCon "Ctx") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))))))
(DFunDef false "memberChildren" ((PVar "c") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (ETuple (EApp (EApp (EVar "within") (EVar "pats")) (EVar "c")) (EVar "body")))) (EVar "clauses")))
(DTypeSig false "armChildren" (TyFun (TyCon "Ctx") (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))))))
(DFunDef false "armChildren" ((PVar "c") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "guarded") (PVar "inner")) (EApp (EApp (EVar "guardChildren") (EApp (EApp (EVar "within") (EListLit (EVar "pat"))) (EVar "c"))) (EVar "guards"))) (DoExpr (EBinOp "++" (EVar "guarded") (EListLit (ETuple (EVar "inner") (EVar "body")))))))
(DFunDef false "armChildren" ((PVar "c") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EVar "fst") (EApp (EApp (EVar "guardChildren") (EApp (EApp (EVar "within") (EListLit (EVar "pat"))) (EVar "c"))) (EVar "guards"))))
(DTypeSig false "guardChildren" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))) (TyCon "Ctx")))))
(DFunDef false "guardChildren" ((PVar "c") (PList)) (ETuple (EListLit) (EVar "c")))
(DFunDef false "guardChildren" ((PVar "c") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EVar "guardChildren") (EVar "c")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "c") (EVar "e")) (EVar "more")) (EVar "out")))))
(DFunDef false "guardChildren" ((PVar "c") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EVar "guardChildren") (EApp (EApp (EVar "within") (EListLit (EVar "p"))) (EVar "c"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "c") (EVar "e")) (EVar "more")) (EVar "out")))))
(DTypeSig false "stmtChildren" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))))))
(DFunDef false "stmtChildren" (PWild (PList)) (EListLit))
(DFunDef false "stmtChildren" ((PVar "c") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "c") (EVar "e")) (EApp (EApp (EVar "stmtChildren") (EVar "c")) (EVar "rest"))))
(DFunDef false "stmtChildren" ((PVar "c") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "c") (EVar "e")) (EApp (EApp (EVar "stmtChildren") (ERecordUpdate (EVar "c") ((fa "bound" (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EFieldAccess (EVar "c") "bound")))))) (EVar "rest"))))
(DFunDef false "stmtChildren" ((PVar "c") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "within") (EListLit (EVar "pat"))) (EVar "c"))) (DoExpr (EBinOp "::" (ETuple (EIf (EVar "isRec") (EVar "inner") (EVar "c")) (EVar "e")) (EApp (EApp (EVar "stmtChildren") (EVar "inner")) (EVar "rest"))))))
(DTypeSig false "liftOwned" (TyFun (TyCon "Lifter") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "liftOwned" ((PVar "lf") (PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lf") "owner")) (EApp (EVar "bindName") (EVar "b")))) (DoExpr (EApp (EApp (EApp (EVar "liftMember") (EVar "lf")) (EVar "omEmpty")) (EVar "b")))))
(DTypeSig false "liftEntryOwned" (TyFun (TyCon "Lifter") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))))
(DFunDef false "liftEntryOwned" ((PVar "lf") (PVar "facts") (PVar "ent")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lf") "owner")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EApp (EVar "entryKey") (EVar "ent"))) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "moduleOwner") (EVar "mid"))) (arm (PCon "None") () (ELit (LString "")))))) (DoExpr (EApp (EApp (EVar "liftImpl") (EVar "lf")) (EVar "ent")))))
(DTypeSig false "liftMember" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "liftMember" ((PVar "lf") (PVar "s") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftClause") (EVar "lf")) (EVar "s"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "liftClause" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "liftClause" ((PVar "lf") (PVar "s") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DTypeSig false "liftImpl" (TyFun (TyCon "Lifter") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "liftImpl" ((PVar "lf") (PCon "CImplEntry" (PVar "n") (PVar "score") (PVar "arity") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "score")) (EVar "arity")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "ps")) (EVar "pats")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DFunDef false "liftImpl" ((PVar "lf") (PCon "CImplEntry" (PVar "n") (PVar "score") (PVar "arity") (PCon "CImplDefault" (PVar "iface") (PVar "tag") (PVar "key") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "score")) (EVar "arity")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "iface")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "ps")) (EVar "pats")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DTypeSig false "liftGroup" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "liftGroup" ((PVar "lf") (PVar "s") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "memberParam")) (EVar "binds"))) (EVar "s"))) (DoLet false false (PVar "admitted") (EApp (EApp (EApp (EApp (EVar "admit") (EVar "inner")) (EFieldAccess (EVar "lf") "copied")) (EVar "binds")) (EVar "body"))) (DoLet false false (PVar "lifts") (EApp (EApp (EVar "filterMap") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (ELam ((PVar "captures")) (ERecordCreate "Lifted" ((fa "source" (EVar "b")) (fa "captures" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "x") (PVar "p"))) (EApp (EApp (EVar "Capture") (EVar "x")) (EVar "p")))) (EApp (EApp (EVar "restrictedPairs") (EVar "captures")) (EVar "inner")))))))) (EApp (EApp (EVar "omLookup") (EApp (EVar "bindName") (EVar "b"))) (EVar "admitted"))))) (EVar "binds"))) (DoExpr (EMatch (EVar "lifts") (arm (PList) () (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftMember") (EVar "lf")) (EVar "inner"))) (EVar "binds"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "inner")) (EVar "body")))) (arm PWild () (EBlock (DoLet false false (PVar "pass") (EApp (EVar "rewriteExpr") (EApp (EVar "passCaptures") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "captureArgs")) (EVar "lifts"))) (EVar "omEmpty"))))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "emitLifted") (EVar "lf")) (EVar "pass"))) (EVar "lifts"))) (DoLet false false (PVar "gone") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EApp (EVar "bindName") (EFieldAccess (EVar "l") "source")))) (EVar "lifts"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "b"))) (EVar "gone"))))) (EVar "binds")) (arm (PList) () (EApp (EVar "pass") (EVar "body"))) (arm (PVar "kept") () (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EApp (EVar "passMember") (EVar "pass"))) (EVar "kept"))) (EApp (EVar "pass") (EVar "body")))))))))))))
(DTypeSig false "passMember" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "passMember" ((PVar "pass") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EVar "pass") (EVar "body"))))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "emitLifted" (TyFun (TyCon "Lifter") (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "Lifted") (TyCon "Unit")))))
(DFunDef false "emitLifted" ((PVar "lf") (PVar "pass") (PCon "Lifted" (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid")) (PVar "captures"))) (EBlock (DoLet false false (PVar "top") (EApp (EApp (EApp (EVar "liftMember") (EVar "lf")) (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "pats") (EApp (EApp (EVar "map") (EApp (EVar "captureParam") (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty")))) (EVar "captures")))) (EApp (EVar "pass") (EVar "body"))))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lf") "lifted")) (EBinOp "::" (ETuple (EVar "top") (EUnOp "!" (EFieldAccess (EVar "lf") "owner"))) (EUnOp "!" (EFieldAccess (EVar "lf") "lifted")))))))
(DTypeSig false "captureParam" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Capture") (TyCon "Pat"))))
(DFunDef false "captureParam" ((PVar "own") (PVar "c")) (EMatch (EFieldAccess (EVar "c") "capParam") (arm (PCon "PVar" (PVar "x") (PVar "site") (PVar "bid")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "own")))) (EApp (EApp (EApp (EVar "PVar") (EBinOp "++" (EBinOp "++" (ELit (LString "$unread$")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "")))) (EVar "site")) (EVar "bid"))) (arm (PVar "p") () (EVar "p"))))
(DTypeSig false "captureArgs" (TyFun (TyCon "Lifted") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "captureArgs" ((PVar "l")) (ETuple (EApp (EVar "bindName") (EFieldAccess (EVar "l") "source")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "CVar") (EFieldAccess (EVar "c") "capName")) (EVar "AGlobal")))) (EFieldAccess (EVar "l") "captures"))))
(DTypeSig false "passCaptures" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CExpr"))) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "passCaptures" ((PVar "extra") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") (PVar "addr")) (PVar "args") (PVar "site")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "extra")) (arm (PCon "Some" (PVar "more")) () (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "f")) (EVar "addr"))) (EBinOp "++" (EVar "args") (EVar "more"))) (EVar "site"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "passCaptures" ((PVar "extra") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "f") (PVar "routes")) (PVar "args") (PVar "site")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "extra")) (arm (PCon "Some" (PVar "more")) () (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "f")) (EVar "routes"))) (EBinOp "++" (EVar "args") (EVar "more"))) (EVar "site"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "passCaptures" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "memberParam" (TyFun (TyCon "CBind") (TyTuple (TyCon "String") (TyCon "Pat"))))
(DFunDef false "memberParam" ((PCon "CBind" (PVar "name") PWild (PVar "site") (PVar "bid"))) (ETuple (EVar "name") (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "site")) (EVar "bid"))))
(DTypeSig false "withBinders" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyApp (TyCon "OrdMap") (TyCon "Pat")))))
(DFunDef false "withBinders" ((PVar "pats") (PVar "s")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "flatMap") (EVar "binderParams")) (EVar "pats"))) (EVar "s")))
(DTypeSig false "binderParams" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Pat")))))
(DFunDef false "binderParams" ((PAs "p" (PCon "PVar" (PVar "x") PWild PWild))) (EListLit (ETuple (EVar "x") (EVar "p"))))
(DFunDef false "binderParams" ((PCon "PAs" (PVar "x") (PVar "site") (PVar "bid") (PVar "p"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "site")) (EVar "bid"))) (EApp (EVar "binderParams") (EVar "p"))))
(DFunDef false "binderParams" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "binderParams")) (EVar "ps")))
(DFunDef false "binderParams" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "binderParams") (EVar "a")) (EApp (EVar "binderParams") (EVar "b"))))
(DFunDef false "binderParams" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "binderParams")) (EVar "ps")))
(DFunDef false "binderParams" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "binderParams")) (EVar "ps")))
(DFunDef false "binderParams" ((PCon "POr" (PCons (PVar "p") PWild))) (EApp (EVar "binderParams") (EVar "p")))
(DFunDef false "binderParams" ((PCon "POr" (PList))) (EListLit))
(DFunDef false "binderParams" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "flatMap") (EVar "fieldParams")) (EVar "fields")))
(DFunDef false "binderParams" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "binderParams") (EVar "p")))
(DFunDef false "binderParams" ((PCon "PWild")) (EListLit))
(DFunDef false "binderParams" ((PCon "PLit" PWild)) (EListLit))
(DFunDef false "binderParams" ((PCon "PRng" PWild PWild PWild)) (EListLit))
(DTypeSig false "fieldParams" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Pat")))))
(DFunDef false "fieldParams" ((PCon "RecPatField" (PVar "label") (PVar "site") (PVar "bid") (PCon "None"))) (EListLit (ETuple (EVar "label") (EApp (EApp (EApp (EVar "PVar") (EVar "label")) (EVar "site")) (EVar "bid")))))
(DFunDef false "fieldParams" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "binderParams") (EVar "p")))
(DTypeSig false "liftIn" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "liftIn" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "liftIn" (PWild PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "h"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s"))) (EVar "args"))) (EVar "site")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "withBinders") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "isRec")) (EVar "pat")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "rhs"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "liftGroup") (EVar "lf")) (EVar "s")) (EVar "binds")) (EVar "body")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftArm") (EVar "lf")) (EVar "s"))) (EVar "arms"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftArm") (EVar "lf")) (EVar "s"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "c"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "t"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "l"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s"))) (EVar "es"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s"))) (EVar "es"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftField") (EVar "lf")) (EVar "s"))) (EVar "fields"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftField") (EVar "lf")) (EVar "s"))) (EVar "fields"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftField") (EVar "lf")) (EVar "s"))) (EVar "fields"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s"))) (EVar "es"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "liftStmts") (EVar "lf")) (EVar "s")) (EVar "stmts"))))
(DFunDef false "liftIn" (PWild PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "liftIn" (PWild PWild (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))))
(DTypeSig false "liftField" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyCon "CField") (TyCon "CField")))))
(DFunDef false "liftField" ((PVar "lf") (PVar "s") (PCon "CField" (PVar "label") (PVar "ord") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "label")) (EVar "ord")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))))
(DTypeSig false "liftArm" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyCon "CArm") (TyCon "CArm")))))
(DFunDef false "liftArm" ((PVar "lf") (PVar "s") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "guards2") (PVar "inner")) (EApp (EApp (EApp (EVar "liftGuards") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards2")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "liftArm" ((PVar "lf") (PVar "s") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "liftGuards") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards")))) (EVar "owner")))
(DTypeSig false "liftGuards" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "CGuard")) (TyApp (TyCon "OrdMap") (TyCon "Pat")))))))
(DFunDef false "liftGuards" (PWild (PVar "s") (PList)) (ETuple (EListLit) (EVar "s")))
(DFunDef false "liftGuards" ((PVar "lf") (PVar "s") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "liftGuards") (EVar "lf")) (EVar "s")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "CGBool") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DFunDef false "liftGuards" ((PVar "lf") (PVar "s") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "liftGuards") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EListLit (EVar "p"))) (EVar "s"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "CGBind") (EVar "p")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DTypeSig false "liftStmts" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "liftStmts" (PWild PWild (PList)) (EListLit))
(DFunDef false "liftStmts" ((PVar "lf") (PVar "s") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "liftStmts") (EVar "lf")) (EVar "s")) (EVar "rest"))))
(DFunDef false "liftStmts" ((PVar "lf") (PVar "s") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "liftStmts") (EVar "lf")) (EVar "s")) (EVar "rest"))))
(DFunDef false "liftStmts" ((PVar "lf") (PVar "s") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "withBinders") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "isRec")) (EVar "pat")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "e"))) (EApp (EApp (EApp (EVar "liftStmts") (EVar "lf")) (EVar "inner")) (EVar "rest"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Pat" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CStmt" true) (mem "DeclFacts" false) (mem "MethodEvidence" true) (mem "entryBody" false) (mem "entryKey" false) (mem "givenNames" false) (mem "implOwner" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindNames" false) (mem "bindPats" false) (mem "clauseBody" false) (mem "fieldExpr" false) (mem "foldExpr" false) (mem "rewriteExpr" false))))
(DUse false (UseGroup ("ir" "core_opt_static") ((mem "isFunctionBind" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "byCycle" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "reverse" false))))
(DUse false (UseGroup ("map") ((mem "entries" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "restrictedPairs" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true) (mem "moduleOwner" false))))
(DTypeSig true "liftArityCap" (TyCon "Int"))
(DFunDef false "liftArityCap" () (ELit (LInt 6)))
(DData Private "Lifter" () ((variant "Lifter" (ConNamed (field "copied" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "lifted" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyCon "String"))))) (field "owner" (TyApp (TyCon "Ref") (TyCon "String")))))) ())
(DData Private "Capture" () ((variant "Capture" (ConNamed (field "capName" (TyCon "String")) (field "capParam" (TyCon "Pat"))))) ())
(DData Private "Lifted" () ((variant "Lifted" (ConNamed (field "source" (TyCon "CBind")) (field "captures" (TyApp (TyCon "List") (TyCon "Capture")))))) ())
(DData Private "Shape" () ((variant "Shape" (ConNamed (field "arity" (TyCon "Int")) (field "ndict" (TyCon "Int"))))) ())
(DData Private "CallShape" () ((variant "CallShape" (ConNamed (field "argCount" (TyCon "Int")) (field "wantsDict" (TyCon "Bool")) (field "passed" (TyApp (TyCon "List") (TyCon "String"))) (field "runId" (TyCon "String")) (field "runWidth" (TyCon "Int")) (field "runUses" (TyApp (TyCon "Ref") (TyCon "Uses")))))) ())
(DData Private "Head" () ((variant "Head" (ConNamed (field "headVar" (TyCon "String")) (field "viaDict" (TyCon "Bool"))))) ())
(DTypeSig true "liftLocalFunctions" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "liftLocalFunctions" ((PCon "CProgram" (PVar "binds") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "lf") (ERecordCreate "Lifter" ((fa "copied" (EApp (EApp (EVar "copiedNames") (EVar "binds")) (EVar "impls"))) (fa "lifted" (EApp (EVar "Ref") (EListLit))) (fa "owner" (EApp (EVar "Ref") (ELit (LString ""))))))) (DoLet false false (PVar "binds2") (EApp (EApp (EMethodRef "map") (EApp (EVar "liftOwned") (EVar "lf"))) (EVar "binds"))) (DoLet false false (PVar "impls2") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftEntryOwned") (EVar "lf")) (EVar "facts"))) (EVar "impls"))) (DoLet false false (PVar "lifted") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "lf") "lifted")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "binds2") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "lifted")))) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "impls2")) (EVar "mctx")) (EApp (EApp (EVar "withLiftedOrigins") (EVar "lifted")) (EVar "facts"))))))
(DTypeSig true "liftable" (TyFun (TyCon "CBind") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "liftable" ((PVar "b") (PVar "root")) (EApp (EApp (EApp (EApp (EVar "foldScoped") (EApp (EVar "admittedAt") (EVar "b"))) (EVar "rootCtx")) (EVar "False")) (EVar "root")))
(DTypeSig false "admittedAt" (TyFun (TyCon "CBind") (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "admittedAt" ((PVar "b") (PVar "c") (PVar "found") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBinOp "||" (EVar "found") (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EApp (EVar "bindName") (EVar "b"))) (EApp (EVar "bindNames") (EVar "binds"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "b"))) (EApp (EApp (EApp (EApp (EVar "admit") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EFieldAccess (EVar "c") "bound"))) (EVar "omEmpty")) (EVar "binds")) (EVar "body"))))))
(DFunDef false "admittedAt" (PWild PWild (PVar "found") PWild) (EVar "found"))
(DTypeSig false "withLiftedOrigins" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyCon "String"))) (TyFun (TyCon "DeclFacts") (TyCon "DeclFacts"))))
(DFunDef false "withLiftedOrigins" ((PVar "lifted") (PVar "facts")) (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EVar "facts")) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "b") (PVar "owner"))) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "b"))) (DoLet false false (PVar "parts") (EIf (EBinOp "==" (EVar "owner") (ELit (LString ""))) (EListLit (EVar "name")) (EListLit (EVar "name") (EVar "owner")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "GeneratedOrigin") (ELit (LString "lifted-local"))) (EVar "parts"))) (EVar "acc")))))) (EFieldAccess (EVar "origins") "functions")) (EVar "lifted"))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions")))))))))))))
(DTypeSig false "admit" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "admit" ((PVar "scope") (PVar "copied") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EApp (EVar "freeNames") (EApp (EVar "bindClauses") (EVar "b")))))) (EVar "binds"))) (DoLet false false (PVar "candidates") (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "candidate") (EVar "scope")) (EVar "copied"))) (EApp (EApp (EVar "byCycle") (EVar "omKeys")) (EVar "read")))) (DoLet false false (PVar "calls") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EDictApp "flatMap") (EVar "runCalls")) (EVar "candidates"))) (EVar "omEmpty"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "candidates"))) (EApp (EApp (EApp (EVar "noteCalls") (EVar "calls")) (EVar "binds")) (EVar "body")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EVar "admitRun")) (EVar "omEmpty")) (EVar "candidates")))))
(DTypeSig false "admitRun" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Run") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "admitRun" ((PVar "acc") (PVar "run")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "liftsRun") (EApp (EMethodRef "length") (EFieldAccess (EVar "run") "ruCaptures"))) (EUnOp "!" (EFieldAccess (EVar "run") "ruUses"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "acc")))) (EFieldAccess (EVar "run") "ruCaptures")))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "capturesOneOf") (EApp (EVar "bindNames") (EFieldAccess (EVar "run") "ruMembers")))) (EVar "acc")))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "bindName") (EVar "b")) (EFieldAccess (EVar "run") "ruCaptures")))) (EFieldAccess (EVar "run") "ruMembers"))) (EVar "acc")) (EIf (EVar "otherwise") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "capturesOneOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "capturesOneOf" ((PVar "members") (PVar "captures")) (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "members")))) (EVar "captures")))
(DData Private "Run" () ((variant "Run" (ConNamed (field "ruMembers" (TyApp (TyCon "List") (TyCon "CBind"))) (field "ruCaptures" (TyApp (TyCon "List") (TyCon "String"))) (field "ruUses" (TyApp (TyCon "Ref") (TyCon "Uses")))))) ())
(DTypeSig false "candidate" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Bool")))) (TyApp (TyCon "Option") (TyCon "Run"))))))
(DFunDef false "candidate" ((PVar "scope") (PVar "copied") (PVar "run")) (ELet false (PVar "binds") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "run")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "allShapes") (EVar "binds"))) (ELam ((PVar "shapes")) (ELet false (PVar "members") (EApp (EVar "bindNames") (EVar "binds")) (ELet false (PVar "free") (EApp (EApp (EApp (EMethodRef "fold") (EVar "readBoth")) (EVar "omEmpty")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "run"))) (ELet false (PVar "captures") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "members"))) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EApp (EVar "omKeys") (EVar "free"))) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "copied")))) (EVar "members")) (EApp (EApp (EDictApp "any") (ELam ((PVar "sh")) (EBinOp ">" (EBinOp "+" (EFieldAccess (EVar "sh") "arity") (EApp (EMethodRef "length") (EVar "captures"))) (EVar "liftArityCap")))) (EVar "shapes"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "free")) (EApp (EVar "Some") (EVar "True"))))) (EVar "captures"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Run") (EVar "binds")) (EVar "captures")) (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EVar "Uses") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "False")))))))))))))
(DTypeSig false "readBoth" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyApp (TyCon "OrdMap") (TyCon "Bool")))))
(DFunDef false "readBoth" ((PVar "one") (PVar "two")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "x") (PVar "dictHead"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "||" (EVar "dictHead") (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "acc")) (EApp (EVar "Some") (EVar "True"))))) (EVar "acc")))) (EVar "one")) (EApp (EVar "entries") (EVar "two"))))
(DTypeSig false "runCalls" (TyFun (TyCon "Run") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CallShape")))))
(DFunDef false "runCalls" ((PVar "run")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "sh")) (ETuple (EApp (EVar "bindName") (EVar "b")) (ERecordCreate "CallShape" ((fa "argCount" (EBinOp "-" (EFieldAccess (EVar "sh") "arity") (EFieldAccess (EVar "sh") "ndict"))) (fa "wantsDict" (EBinOp ">" (EFieldAccess (EVar "sh") "ndict") (ELit (LInt 0)))) (fa "passed" (EFieldAccess (EVar "run") "ruCaptures")) (fa "runId" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "get") (ELit (LInt 0))) (EApp (EVar "bindNames") (EFieldAccess (EVar "run") "ruMembers"))))) (fa "runWidth" (EApp (EMethodRef "length") (EFieldAccess (EVar "run") "ruCaptures"))) (fa "runUses" (EFieldAccess (EVar "run") "ruUses"))))))) (EApp (EVar "shapeOf") (EVar "b"))))) (EFieldAccess (EVar "run") "ruMembers")))
(DTypeSig false "shapeOf" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "Shape"))))
(DFunDef false "shapeOf" ((PAs "b" (PCon "CBind" PWild (PVar "clauses") PWild PWild))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "clauseArity") (EVar "clauses"))) (ELam ((PVar "arity")) (ELet false (PVar "ndict") (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EApp (EVar "leadingDictParams") (EVar "pats"))) (arm (PList) () (ELit (LInt 0)))) (EIf (EApp (EVar "isFunctionBind") (EVar "b")) (EApp (EVar "Some") (EApp (EApp (EVar "Shape") (EVar "arity")) (EVar "ndict"))) (EVar "None"))))))
(DTypeSig false "allShapes" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Shape")))))
(DFunDef false "allShapes" ((PVar "run")) (EBlock (DoLet false false (PVar "shapes") (EApp (EApp (EMethodRef "filterMap") (EVar "shapeOf")) (EVar "run"))) (DoExpr (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "shapes")) (EApp (EMethodRef "length") (EVar "run"))) (EApp (EVar "Some") (EVar "shapes")) (EVar "None")))))
(DTypeSig false "clauseArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "clauseArity" ((PList)) (EVar "None"))
(DFunDef false "clauseArity" ((PCons (PCon "CClause" (PVar "pats") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "arity") (EApp (EMethodRef "length") (EVar "pats"))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (ELam ((PCon "CClause" (PVar "ps") PWild)) (EBinOp "==" (EApp (EMethodRef "length") (EVar "ps")) (EVar "arity")))) (EVar "rest")) (EApp (EVar "Some") (EVar "arity")) (EVar "None")))))
(DTypeSig false "freeNames" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "OrdMap") (TyCon "Bool"))))
(DFunDef false "freeNames" ((PVar "clauses")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "foldScoped") (EVar "noteFree")) (ERecordUpdate (EVar "rootCtx") ((fa "bound" (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty")))))) (EVar "acc")) (EVar "body")))) (EVar "omEmpty")) (EVar "clauses")))
(DTypeSig false "noteFree" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Bool"))))))
(DFunDef false "noteFree" ((PVar "c") (PVar "acc") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "noteName") (EVar "c")) (EVar "False")) (EVar "acc")) (EVar "x")))
(DFunDef false "noteFree" ((PVar "c") (PVar "acc") (PCon "CMethod" PWild (PVar "ev"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "noteName") (EVar "c")) (EVar "False"))) (EVar "acc")) (EApp (EVar "givenNames") (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext"))))))
(DFunDef false "noteFree" ((PVar "c") (PVar "acc") (PCon "CDict" (PVar "x") (PVar "routes"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "noteName") (EVar "c")) (EVar "False"))) (EApp (EApp (EApp (EApp (EVar "noteName") (EVar "c")) (EVar "True")) (EVar "acc")) (EVar "x"))) (EApp (EVar "givenNames") (EVar "routes"))))
(DFunDef false "noteFree" (PWild (PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "noteName" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Bool")))))))
(DFunDef false "noteName" ((PVar "c") (PVar "dictHead") (PVar "acc") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "c") "bound")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "||" (EVar "dictHead") (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "acc")) (EApp (EVar "Some") (EVar "True"))))) (EVar "acc"))))
(DData Private "Uses" () ((variant "Uses" (ConNamed (field "calls" (TyCon "Int")) (field "vars" (TyCon "Int")) (field "closed" (TyCon "Int")) (field "refused" (TyCon "Bool"))))) ())
(DTypeSig false "liftsRun" (TyFun (TyCon "Int") (TyFun (TyCon "Uses") (TyCon "Bool"))))
(DFunDef false "liftsRun" ((PVar "captures") (PVar "uses")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "uses") "refused")) (EBinOp "==" (EFieldAccess (EVar "uses") "vars") (EFieldAccess (EVar "uses") "calls"))) (EApp (EApp (EVar "closuresPay") (EVar "captures")) (EFieldAccess (EVar "uses") "closed"))))
(DTypeSig false "closuresPay" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "closuresPay" ((PVar "captures") (PVar "closed")) (EBinOp "<=" (EBinOp "*" (EVar "closed") (EBinOp "-" (EVar "captures") (ELit (LInt 1)))) (EBinOp "+" (EVar "captures") (ELit (LInt 3)))))
(DTypeSig false "noteCalls" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CallShape")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "noteCalls" ((PVar "calls") (PVar "binds") (PVar "body")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "CBind" (PVar "member") (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "each") (ELam ((PCon "CClause" (PVar "pats") (PVar "clauseBody"))) (EApp (EApp (EApp (EApp (EVar "foldScoped") (ELam ((PVar "c") PWild (PVar "e")) (EApp (EApp (EApp (EApp (EVar "noteUse") (EVar "calls")) (EApp (EVar "Some") (EVar "member"))) (EVar "c")) (EVar "e")))) (ERecordUpdate (EVar "rootCtx") ((fa "bound" (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty")))))) (ELit LUnit)) (EVar "clauseBody")))) (EVar "clauses")))) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldScoped") (ELam ((PVar "c") PWild (PVar "e")) (EApp (EApp (EApp (EApp (EVar "noteUse") (EVar "calls")) (EVar "None")) (EVar "c")) (EVar "e")))) (EVar "rootCtx")) (ELit LUnit)) (EVar "body")))))
(DTypeSig false "noteUse" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CallShape")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Ctx") (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "noteUse" ((PVar "calls") PWild (PVar "c") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "noteVar") (EVar "calls")) (EVar "c")) (EVar "x")))
(DFunDef false "noteUse" ((PVar "calls") PWild (PVar "c") (PCon "CDict" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "noteVar") (EVar "calls")) (EVar "c")) (EVar "x")))
(DFunDef false "noteUse" ((PVar "calls") (PVar "member") (PVar "c") (PCon "CApp" (PVar "h") (PVar "args") PWild)) (EMatch (EApp (EVar "headName") (EVar "h")) (arm (PCon "Some" (PVar "head")) () (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "head") "headVar")) (EVar "calls")) (arm (PCon "Some" (PVar "call")) () (EBlock (DoLet false false (PVar "u") (EUnOp "!" (EFieldAccess (EVar "call") "runUses"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "head") "viaDict") (EFieldAccess (EVar "call") "wantsDict")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "args")) (EFieldAccess (EVar "call") "argCount"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "y")) (EApp (EApp (EVar "omHasKey") (EVar "y")) (EFieldAccess (EVar "c") "bound")))) (EFieldAccess (EVar "call") "passed")))) (EBinOp "||" (EBinOp "<=" (EFieldAccess (EVar "call") "runWidth") (ELit (LInt 1))) (EBinOp "<=" (EApp (EApp (EApp (EApp (EVar "closureDepth") (EVar "calls")) (EVar "member")) (EVar "call")) (EVar "c")) (ELit (LInt 1))))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "call") "runUses")) (ERecordUpdate (EVar "u") ((fa "calls" (EBinOp "+" (EFieldAccess (EVar "u") "calls") (ELit (LInt 1)))) (fa "closed" (EBinOp "+" (EFieldAccess (EVar "u") "closed") (EApp (EApp (EApp (EApp (EVar "closureDepth") (EVar "calls")) (EVar "member")) (EVar "call")) (EVar "c"))))))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "call") "runUses")) (ERecordUpdate (EVar "u") ((fa "refused" (EVar "True"))))))))) (arm (PCon "None") () (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit))))
(DFunDef false "noteUse" (PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "closureDepth" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CallShape")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "CallShape") (TyFun (TyCon "Ctx") (TyCon "Int"))))))
(DFunDef false "closureDepth" (PWild (PCon "None") PWild (PVar "c")) (EFieldAccess (EVar "c") "closures"))
(DFunDef false "closureDepth" ((PVar "calls") (PCon "Some" (PVar "member")) (PVar "call") (PVar "c")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "member")) (EVar "calls")) (arm (PCon "Some" (PVar "own")) ((GBool (EBinOp "==" (EFieldAccess (EVar "own") "runId") (EFieldAccess (EVar "call") "runId")))) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "closures") (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "+" (EFieldAccess (EVar "c") "closures") (ELit (LInt 1))))) (arm PWild () (EBinOp "+" (EFieldAccess (EVar "c") "closures") (ELit (LInt 1))))))
(DTypeSig false "noteVar" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CallShape")) (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteVar" ((PVar "calls") (PVar "c") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "calls")) (arm (PCon "Some" (PVar "call")) () (EBlock (DoLet false false (PVar "u") (EUnOp "!" (EFieldAccess (EVar "call") "runUses"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "call") "runUses")) (ERecordUpdate (EVar "u") ((fa "vars" (EBinOp "+" (EFieldAccess (EVar "u") "vars") (ELit (LInt 1)))) (fa "refused" (EBinOp "||" (EFieldAccess (EVar "u") "refused") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "c") "bound")))))))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "headName" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Head"))))
(DFunDef false "headName" ((PCon "CVar" (PVar "x") PWild)) (EApp (EVar "Some") (EApp (EApp (EVar "Head") (EVar "x")) (EVar "False"))))
(DFunDef false "headName" ((PCon "CDict" (PVar "x") PWild)) (EApp (EVar "Some") (EApp (EApp (EVar "Head") (EVar "x")) (EVar "True"))))
(DFunDef false "headName" (PWild) (EVar "None"))
(DTypeSig false "copiedNames" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "copiedNames" ((PVar "binds") (PVar "impls")) (EBlock (DoLet false false (PVar "bodies") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (EVar "clauseBody")) (EApp (EVar "bindClauses") (EVar "b"))))) (EVar "binds")) (EApp (EApp (EMethodRef "map") (EVar "entryBody")) (EVar "impls")))) (DoLet false false (PVar "counts") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "foldExpr") (EVar "countMembers"))) (EVar "omEmpty")) (EVar "bodies"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "counts")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EVar "omKeys") (EVar "counts")))) (EVar "omEmpty")))))
(DTypeSig false "countMembers" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "countMembers" ((PVar "acc") (PCon "CLetGroup" (PVar "binds") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "counts") (PVar "x")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "counts"))))) (EVar "counts")))) (EVar "acc")) (EApp (EVar "bindNames") (EVar "binds"))))
(DFunDef false "countMembers" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "bindClauses" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "CClause"))))
(DFunDef false "bindClauses" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EVar "clauses"))
(DData Private "Ctx" () ((variant "Ctx" (ConNamed (field "bound" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "closures" (TyCon "Int"))))) ())
(DTypeSig false "rootCtx" (TyCon "Ctx"))
(DFunDef false "rootCtx" () (ERecordCreate "Ctx" ((fa "bound" (EVar "omEmpty")) (fa "closures" (ELit (LInt 0))))))
(DTypeSig false "within" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Ctx") (TyCon "Ctx"))))
(DFunDef false "within" ((PVar "pats") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "bound" (EApp (EApp (EVar "bindPats") (EVar "pats")) (EFieldAccess (EVar "c") "bound"))))))
(DTypeSig false "foldScoped" (TyFun (TyFun (TyCon "Ctx") (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a")))) (TyFun (TyCon "Ctx") (TyFun (TyVar "a") (TyFun (TyCon "CExpr") (TyVar "a"))))))
(DFunDef false "foldScoped" ((PVar "f") (PVar "c") (PVar "acc") (PVar "e")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PTuple (PVar "c2") (PVar "child"))) (EApp (EApp (EApp (EApp (EVar "foldScoped") (EVar "f")) (EVar "c2")) (EVar "acc2")) (EVar "child")))) (EApp (EApp (EApp (EVar "f") (EVar "c")) (EVar "acc")) (EVar "e"))) (EApp (EApp (EVar "scopedChildren") (EVar "c")) (EVar "e"))))
(DTypeSig false "scopedChildren" (TyFun (TyCon "Ctx") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))))))
(DFunDef false "scopedChildren" (PWild (PCon "CLit" PWild)) (EListLit))
(DFunDef false "scopedChildren" (PWild (PCon "CVar" PWild PWild)) (EListLit))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CApp" (PVar "h") (PVar "args") PWild)) (EApp (EApp (EVar "at") (EVar "c")) (EBinOp "::" (EVar "h") (EVar "args"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CLam" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "within") (EVar "pats")) (EVar "c"))) (DoExpr (EListLit (ETuple (ERecordUpdate (EVar "inner") ((fa "closures" (EBinOp "+" (EFieldAccess (EVar "inner") "closures") (ELit (LInt 1)))))) (EVar "body"))))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "within") (EListLit (EVar "pat"))) (EVar "c"))) (DoExpr (EListLit (ETuple (EIf (EVar "isRec") (EVar "inner") (EVar "c")) (EVar "rhs")) (ETuple (EVar "inner") (EVar "body"))))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (ERecordUpdate (EVar "c") ((fa "bound" (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EFieldAccess (EVar "c") "bound")))))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "memberChildren") (ERecordUpdate (EVar "inner") ((fa "closures" (EBinOp "+" (EFieldAccess (EVar "inner") "closures") (ELit (LInt 1)))))))) (EVar "binds")) (EListLit (ETuple (EVar "inner") (EVar "body")))))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "::" (ETuple (EVar "c") (EVar "scrut")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "armChildren") (EVar "c"))) (EVar "arms"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "::" (ETuple (EVar "c") (EVar "scrut")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "armChildren") (EVar "c"))) (EVar "arms"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CIf" (PVar "cond") (PVar "t") (PVar "e"))) (EApp (EApp (EVar "at") (EVar "c")) (EListLit (EVar "cond") (EVar "t") (EVar "e"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EApp (EApp (EVar "at") (EVar "c")) (EListLit (EVar "l") (EVar "r"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EListLit (ETuple (EVar "c") (EVar "x"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EVar "at") (EVar "c")) (EVar "es")))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "at") (EVar "c")) (EVar "es")))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "at") (EVar "c")) (EApp (EApp (EMethodRef "map") (EVar "fieldExpr")) (EVar "fields"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CFieldAccess" (PVar "x") PWild PWild PWild)) (EListLit (ETuple (EVar "c") (EVar "x"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EVar "at") (EVar "c")) (EBinOp "::" (EVar "base") (EApp (EApp (EMethodRef "map") (EVar "fieldExpr")) (EVar "fields")))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EVar "at") (EVar "c")) (EBinOp "::" (EVar "base") (EApp (EApp (EMethodRef "map") (EVar "fieldExpr")) (EVar "fields")))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CArray" (PVar "es"))) (EApp (EApp (EVar "at") (EVar "c")) (EVar "es")))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "at") (EVar "c")) (EListLit (EVar "lo") (EVar "hi"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "at") (EVar "c")) (EListLit (EVar "lo") (EVar "hi"))))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "stmtChildren") (EVar "c")) (EVar "stmts")))
(DFunDef false "scopedChildren" (PWild (PCon "CMethod" PWild PWild)) (EListLit))
(DFunDef false "scopedChildren" (PWild (PCon "CDict" PWild PWild)) (EListLit))
(DFunDef false "scopedChildren" ((PVar "c") (PCon "CStatic" (PVar "e"))) (EListLit (ETuple (EVar "c") (EVar "e"))))
(DTypeSig false "at" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))))))
(DFunDef false "at" ((PVar "c") (PVar "es")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EVar "c") (EVar "e")))) (EVar "es")))
(DTypeSig false "memberChildren" (TyFun (TyCon "Ctx") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))))))
(DFunDef false "memberChildren" ((PVar "c") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (ETuple (EApp (EApp (EVar "within") (EVar "pats")) (EVar "c")) (EVar "body")))) (EVar "clauses")))
(DTypeSig false "armChildren" (TyFun (TyCon "Ctx") (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))))))
(DFunDef false "armChildren" ((PVar "c") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "guarded") (PVar "inner")) (EApp (EApp (EVar "guardChildren") (EApp (EApp (EVar "within") (EListLit (EVar "pat"))) (EVar "c"))) (EVar "guards"))) (DoExpr (EBinOp "++" (EVar "guarded") (EListLit (ETuple (EVar "inner") (EVar "body")))))))
(DFunDef false "armChildren" ((PVar "c") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EVar "fst") (EApp (EApp (EVar "guardChildren") (EApp (EApp (EVar "within") (EListLit (EVar "pat"))) (EVar "c"))) (EVar "guards"))))
(DTypeSig false "guardChildren" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))) (TyCon "Ctx")))))
(DFunDef false "guardChildren" ((PVar "c") (PList)) (ETuple (EListLit) (EVar "c")))
(DFunDef false "guardChildren" ((PVar "c") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EVar "guardChildren") (EVar "c")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "c") (EVar "e")) (EVar "more")) (EVar "out")))))
(DFunDef false "guardChildren" ((PVar "c") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EVar "guardChildren") (EApp (EApp (EVar "within") (EListLit (EVar "p"))) (EVar "c"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "c") (EVar "e")) (EVar "more")) (EVar "out")))))
(DTypeSig false "stmtChildren" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyTuple (TyCon "Ctx") (TyCon "CExpr"))))))
(DFunDef false "stmtChildren" (PWild (PList)) (EListLit))
(DFunDef false "stmtChildren" ((PVar "c") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "c") (EVar "e")) (EApp (EApp (EVar "stmtChildren") (EVar "c")) (EVar "rest"))))
(DFunDef false "stmtChildren" ((PVar "c") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "c") (EVar "e")) (EApp (EApp (EVar "stmtChildren") (ERecordUpdate (EVar "c") ((fa "bound" (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EFieldAccess (EVar "c") "bound")))))) (EVar "rest"))))
(DFunDef false "stmtChildren" ((PVar "c") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "within") (EListLit (EVar "pat"))) (EVar "c"))) (DoExpr (EBinOp "::" (ETuple (EIf (EVar "isRec") (EVar "inner") (EVar "c")) (EVar "e")) (EApp (EApp (EVar "stmtChildren") (EVar "inner")) (EVar "rest"))))))
(DTypeSig false "liftOwned" (TyFun (TyCon "Lifter") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "liftOwned" ((PVar "lf") (PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lf") "owner")) (EApp (EVar "bindName") (EVar "b")))) (DoExpr (EApp (EApp (EApp (EVar "liftMember") (EVar "lf")) (EVar "omEmpty")) (EVar "b")))))
(DTypeSig false "liftEntryOwned" (TyFun (TyCon "Lifter") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))))
(DFunDef false "liftEntryOwned" ((PVar "lf") (PVar "facts") (PVar "ent")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lf") "owner")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EApp (EVar "entryKey") (EVar "ent"))) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "moduleOwner") (EVar "mid"))) (arm (PCon "None") () (ELit (LString "")))))) (DoExpr (EApp (EApp (EVar "liftImpl") (EVar "lf")) (EVar "ent")))))
(DTypeSig false "liftMember" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "liftMember" ((PVar "lf") (PVar "s") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftClause") (EVar "lf")) (EVar "s"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "liftClause" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "liftClause" ((PVar "lf") (PVar "s") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DTypeSig false "liftImpl" (TyFun (TyCon "Lifter") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "liftImpl" ((PVar "lf") (PCon "CImplEntry" (PVar "n") (PVar "score") (PVar "arity") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "score")) (EVar "arity")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "ps")) (EVar "pats")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DFunDef false "liftImpl" ((PVar "lf") (PCon "CImplEntry" (PVar "n") (PVar "score") (PVar "arity") (PCon "CImplDefault" (PVar "iface") (PVar "tag") (PVar "key") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "score")) (EVar "arity")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "iface")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "ps")) (EVar "pats")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DTypeSig false "liftGroup" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "liftGroup" ((PVar "lf") (PVar "s") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "memberParam")) (EVar "binds"))) (EVar "s"))) (DoLet false false (PVar "admitted") (EApp (EApp (EApp (EApp (EVar "admit") (EVar "inner")) (EFieldAccess (EVar "lf") "copied")) (EVar "binds")) (EVar "body"))) (DoLet false false (PVar "lifts") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "captures")) (ERecordCreate "Lifted" ((fa "source" (EVar "b")) (fa "captures" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "x") (PVar "p"))) (EApp (EApp (EVar "Capture") (EVar "x")) (EVar "p")))) (EApp (EApp (EVar "restrictedPairs") (EVar "captures")) (EVar "inner")))))))) (EApp (EApp (EVar "omLookup") (EApp (EVar "bindName") (EVar "b"))) (EVar "admitted"))))) (EVar "binds"))) (DoExpr (EMatch (EVar "lifts") (arm (PList) () (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftMember") (EVar "lf")) (EVar "inner"))) (EVar "binds"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "inner")) (EVar "body")))) (arm PWild () (EBlock (DoLet false false (PVar "pass") (EApp (EVar "rewriteExpr") (EApp (EVar "passCaptures") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "captureArgs")) (EVar "lifts"))) (EVar "omEmpty"))))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "emitLifted") (EVar "lf")) (EVar "pass"))) (EVar "lifts"))) (DoLet false false (PVar "gone") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EApp (EVar "bindName") (EFieldAccess (EVar "l") "source")))) (EVar "lifts"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "b"))) (EVar "gone"))))) (EVar "binds")) (arm (PList) () (EApp (EVar "pass") (EVar "body"))) (arm (PVar "kept") () (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "passMember") (EVar "pass"))) (EVar "kept"))) (EApp (EVar "pass") (EVar "body")))))))))))))
(DTypeSig false "passMember" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "passMember" ((PVar "pass") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EVar "pass") (EVar "body"))))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "emitLifted" (TyFun (TyCon "Lifter") (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "Lifted") (TyCon "Unit")))))
(DFunDef false "emitLifted" ((PVar "lf") (PVar "pass") (PCon "Lifted" (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid")) (PVar "captures"))) (EBlock (DoLet false false (PVar "top") (EApp (EApp (EApp (EVar "liftMember") (EVar "lf")) (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "pats") (EApp (EApp (EMethodRef "map") (EApp (EVar "captureParam") (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty")))) (EVar "captures")))) (EApp (EVar "pass") (EVar "body"))))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lf") "lifted")) (EBinOp "::" (ETuple (EVar "top") (EUnOp "!" (EFieldAccess (EVar "lf") "owner"))) (EUnOp "!" (EFieldAccess (EVar "lf") "lifted")))))))
(DTypeSig false "captureParam" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Capture") (TyCon "Pat"))))
(DFunDef false "captureParam" ((PVar "own") (PVar "c")) (EMatch (EFieldAccess (EVar "c") "capParam") (arm (PCon "PVar" (PVar "x") (PVar "site") (PVar "bid")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "own")))) (EApp (EApp (EApp (EVar "PVar") (EBinOp "++" (EBinOp "++" (ELit (LString "$unread$")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "")))) (EVar "site")) (EVar "bid"))) (arm (PVar "p") () (EVar "p"))))
(DTypeSig false "captureArgs" (TyFun (TyCon "Lifted") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "captureArgs" ((PVar "l")) (ETuple (EApp (EVar "bindName") (EFieldAccess (EVar "l") "source")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "CVar") (EFieldAccess (EVar "c") "capName")) (EVar "AGlobal")))) (EFieldAccess (EVar "l") "captures"))))
(DTypeSig false "passCaptures" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CExpr"))) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "passCaptures" ((PVar "extra") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") (PVar "addr")) (PVar "args") (PVar "site")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "extra")) (arm (PCon "Some" (PVar "more")) () (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "f")) (EVar "addr"))) (EBinOp "++" (EVar "args") (EVar "more"))) (EVar "site"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "passCaptures" ((PVar "extra") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "f") (PVar "routes")) (PVar "args") (PVar "site")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "extra")) (arm (PCon "Some" (PVar "more")) () (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "f")) (EVar "routes"))) (EBinOp "++" (EVar "args") (EVar "more"))) (EVar "site"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "passCaptures" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "memberParam" (TyFun (TyCon "CBind") (TyTuple (TyCon "String") (TyCon "Pat"))))
(DFunDef false "memberParam" ((PCon "CBind" (PVar "name") PWild (PVar "site") (PVar "bid"))) (ETuple (EVar "name") (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "site")) (EVar "bid"))))
(DTypeSig false "withBinders" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyApp (TyCon "OrdMap") (TyCon "Pat")))))
(DFunDef false "withBinders" ((PVar "pats") (PVar "s")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EDictApp "flatMap") (EVar "binderParams")) (EVar "pats"))) (EVar "s")))
(DTypeSig false "binderParams" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Pat")))))
(DFunDef false "binderParams" ((PAs "p" (PCon "PVar" (PVar "x") PWild PWild))) (EListLit (ETuple (EVar "x") (EVar "p"))))
(DFunDef false "binderParams" ((PCon "PAs" (PVar "x") (PVar "site") (PVar "bid") (PVar "p"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "site")) (EVar "bid"))) (EApp (EVar "binderParams") (EVar "p"))))
(DFunDef false "binderParams" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "binderParams")) (EVar "ps")))
(DFunDef false "binderParams" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "binderParams") (EVar "a")) (EApp (EVar "binderParams") (EVar "b"))))
(DFunDef false "binderParams" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "binderParams")) (EVar "ps")))
(DFunDef false "binderParams" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "binderParams")) (EVar "ps")))
(DFunDef false "binderParams" ((PCon "POr" (PCons (PVar "p") PWild))) (EApp (EVar "binderParams") (EVar "p")))
(DFunDef false "binderParams" ((PCon "POr" (PList))) (EListLit))
(DFunDef false "binderParams" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "fieldParams")) (EVar "fields")))
(DFunDef false "binderParams" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "binderParams") (EVar "p")))
(DFunDef false "binderParams" ((PCon "PWild")) (EListLit))
(DFunDef false "binderParams" ((PCon "PLit" PWild)) (EListLit))
(DFunDef false "binderParams" ((PCon "PRng" PWild PWild PWild)) (EListLit))
(DTypeSig false "fieldParams" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Pat")))))
(DFunDef false "fieldParams" ((PCon "RecPatField" (PVar "label") (PVar "site") (PVar "bid") (PCon "None"))) (EListLit (ETuple (EVar "label") (EApp (EApp (EApp (EVar "PVar") (EVar "label")) (EVar "site")) (EVar "bid")))))
(DFunDef false "fieldParams" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "binderParams") (EVar "p")))
(DTypeSig false "liftIn" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "liftIn" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "liftIn" (PWild PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "h"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s"))) (EVar "args"))) (EVar "site")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EVar "pats")) (EVar "s"))) (EVar "body"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "withBinders") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "isRec")) (EVar "pat")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "rhs"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "liftGroup") (EVar "lf")) (EVar "s")) (EVar "binds")) (EVar "body")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftArm") (EVar "lf")) (EVar "s"))) (EVar "arms"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftArm") (EVar "lf")) (EVar "s"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "c"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "t"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "l"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s"))) (EVar "es"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s"))) (EVar "es"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftField") (EVar "lf")) (EVar "s"))) (EVar "fields"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftField") (EVar "lf")) (EVar "s"))) (EVar "fields"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftField") (EVar "lf")) (EVar "s"))) (EVar "fields"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s"))) (EVar "es"))))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "lo"))) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "liftStmts") (EVar "lf")) (EVar "s")) (EVar "stmts"))))
(DFunDef false "liftIn" (PWild PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "liftIn" (PWild PWild (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes")))
(DFunDef false "liftIn" ((PVar "lf") (PVar "s") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))))
(DTypeSig false "liftField" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyCon "CField") (TyCon "CField")))))
(DFunDef false "liftField" ((PVar "lf") (PVar "s") (PCon "CField" (PVar "label") (PVar "ord") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "label")) (EVar "ord")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))))
(DTypeSig false "liftArm" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyCon "CArm") (TyCon "CArm")))))
(DFunDef false "liftArm" ((PVar "lf") (PVar "s") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "guards2") (PVar "inner")) (EApp (EApp (EApp (EVar "liftGuards") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards2")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "liftArm" ((PVar "lf") (PVar "s") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "liftGuards") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "guards")))) (EVar "owner")))
(DTypeSig false "liftGuards" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "CGuard")) (TyApp (TyCon "OrdMap") (TyCon "Pat")))))))
(DFunDef false "liftGuards" (PWild (PVar "s") (PList)) (ETuple (EListLit) (EVar "s")))
(DFunDef false "liftGuards" ((PVar "lf") (PVar "s") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "liftGuards") (EVar "lf")) (EVar "s")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "CGBool") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DFunDef false "liftGuards" ((PVar "lf") (PVar "s") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "out")) (EApp (EApp (EApp (EVar "liftGuards") (EVar "lf")) (EApp (EApp (EVar "withBinders") (EListLit (EVar "p"))) (EVar "s"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "CGBind") (EVar "p")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))) (EVar "more")) (EVar "out")))))
(DTypeSig false "liftStmts" (TyFun (TyCon "Lifter") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "liftStmts" (PWild PWild (PList)) (EListLit))
(DFunDef false "liftStmts" ((PVar "lf") (PVar "s") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "liftStmts") (EVar "lf")) (EVar "s")) (EVar "rest"))))
(DFunDef false "liftStmts" ((PVar "lf") (PVar "s") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EVar "s")) (EVar "e"))) (EApp (EApp (EApp (EVar "liftStmts") (EVar "lf")) (EVar "s")) (EVar "rest"))))
(DFunDef false "liftStmts" ((PVar "lf") (PVar "s") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "withBinders") (EListLit (EVar "pat"))) (EVar "s"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "isRec")) (EVar "pat")) (EApp (EApp (EApp (EVar "liftIn") (EVar "lf")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "e"))) (EApp (EApp (EApp (EVar "liftStmts") (EVar "lf")) (EVar "inner")) (EVar "rest"))))))
