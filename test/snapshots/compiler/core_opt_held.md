# META
source_lines=703
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Addr(..), Pat, noDeclLoc}
import ir.constructor_facts.{ConstructorFacts, declaredCtorArity}
import ir.core_ir.{CArm(..), CExpr(..), CStmt(..)}
import ir.core_walk.{
  bindersAt,
  foldExpr,
  foldExprScoped,
  mapChildren,
  nodeCount,
  patBinders,
  readName,
  rewriteExpr,
  rewriteExprScoped,
  stmtBinders,
}
import list.{unsnoc}
import string.{indexOf}
import map.{Map, empty, entries, foldWithKey, get, insert, size}
import support.ordmap.{
  OrdMap,
  omDelete,
  omEmpty,
  omFromNames,
  omFromPairs,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
  omMapValues,
  omSize,
}
-- Held terms: large subterms a rewriting pass sets aside, each with a summary of
-- what the rules ask about it, so that a rule at an enclosing node costs what
-- lies between that node and the held terms below it, not the whole subterm.
--
-- A held term stands in its parent as a variable no source can spell (its frame
-- is negative), and the store has its body, which may hold terms in turn.  It
-- stands only where few rules look at the root of an expression: the body of a
-- lambda or an arm, a branch of an `if`, the last statement of a block.  A rule
-- that looks there, or moves the expression elsewhere, opens it first
-- (`opened`).  A rewrite of a name's reads enters just the held terms that read
-- the name (`rewriteInto`).  A term with an assignment in it is never held.
--
-- A held term is the term it stands for: a pass expands every one before its
-- result leaves it (`withHeld`), and that result is the one the pass has with
-- none held.
--
-- An argument an inlined call binds is set aside (`setAside`) as the held term
-- under `asideOp`, an operator no source can spell.  It is not a variable, which
-- a rule would copy to every read, nor a value, which a rule would move or drop:
-- each rule takes it for a computation it knows nothing about, so it is run once,
-- where it stands.  A pass sets aside only a term whose root no rule reads, and
-- the statements before that root rejoin the block around it when the term is
-- expanded (`flatStmts`).

-- A held term.  [heReads] counts the occurrences that read each name, bound in
-- the term or not, and [heFree] holds the names it reads and does not bind.
-- [heDecides] holds the variables a decision in it is on, bound in it or not.
-- [heAside] says it was set aside, and stays so whatever its size becomes.
-- [heBinds] holds the names a binder in it binds.
--
-- [heText] is the term but for [heLate], atoms that are still to replace names
-- it reads and does not bind, which [heTextFree] holds: a term renamed at every
-- level that encloses it is rewritten once, when a rule opens it (`bodyOf`).
-- The other fields are of the term with the atoms in it.
public export data Held = Held {
  heText : Ref CExpr,
  heTextFree : Ref (OrdMap Unit),
  heLate : Ref (OrdMap CExpr),
  heReads : OrdMap Int,
  heFree : OrdMap Unit,
  heBinds : OrdMap Unit,
  heSize : Int,
  heAllocs : Int,
  heHasIf : Bool,
  heDecides : OrdMap Unit,
  heAside : Bool,
  heStepped : Ref (Option CExpr),
  heTidied : Ref (Option CExpr),
}

-- The terms held, and the fewest nodes a term is held at; at 0 none is.
export data Store = Store {
  terms : Ref (Map Int Held),
  least : Ref Int,
  ctors : Option ConstructorFacts,
  -- a rule asks what the name stands for, besides a constructor
  fixed : String -> Bool,
}

-- The nodes a term is held at, and those of a body worth holding terms of.  In
-- a smaller body the walks the summaries save cost less than the summaries.
heldNodes : Int
heldNodes = 32

heldFrom : Int
heldFrom = 600

export
newStore : ConstructorFacts -> (String -> Bool) -> Store
newStore ctors fixed = Store (Ref empty) (Ref 0) (Some ctors) fixed

-- The store of a rewrite that holds nothing.
export
noStore : Unit -> Store
noStore _ = Store (Ref empty) (Ref 0) None (_ => True)

-- [run ()] for a pass over [body], with terms held when it is large.
export
withHeld : Store -> CExpr -> (Unit -> CExpr) -> CExpr
withHeld st body run =
  st.least := if nodeCount body < heldFrom then 0 else heldNodes
  let out = run ()
  st.least := 0
  if size !st.terms == 0 then
    out
  else
    let whole = expanded st out
    st.terms := empty
    whole

-- Whether the pass holds terms of the body it is at.
export
holds : Store -> Bool
holds st = !st.least > 0

expanded : Store -> CExpr -> CExpr
expanded st (CBlock stmts) = CBlock (flatList (flatStmts st stmts))
expanded st (CUnOp op term _ _)
  | op == asideOp = expanded st term
expanded st e = match heldAt st e
  Some h => expanded st (bodyOf st h)
  None => mapChildren (expanded st) e

-- The term set aside that [e] stands for.
export
asideAt : Store -> CExpr -> Option Held
asideAt st (CUnOp op term _ _)
  | op == asideOp = heldAt st term
asideAt _ _ = None

asideOp : String
asideOp = "$aside"

-- The held term [e] stands for.
export
heldAt : Store -> CExpr -> Option Held
heldAt st (CVar _ (ALocal frame k))
  | frame < 0 = get k !st.terms
heldAt _ _ = None

-- [e], or the body of the held term it stands for.
export
opened : Store -> CExpr -> CExpr
opened st e = match heldAt st e
  Some h => bodyOf st h
  None => e

-- ── holding ───────────────────────────────────────────────────────────────

-- [e] held, when it is large enough and assigns nothing.
export
hold : Store -> CExpr -> CExpr
hold _ (e@(CVar _ _)) = e
hold _ (e@(CLit _)) = e
hold st e =
  if not (holds st) || nodeCount e < !st.least || assignsHere e then
    e
  else
    kept st False e

kept : Store -> Bool -> CExpr -> CExpr
kept st aside e = stored st { summary st e | heAside = aside }

stored : Store -> Held -> CExpr
stored st h =
  let k = size !st.terms
  st.terms := insert k h !st.terms
  heldVar k

heldVar : Int -> CExpr
heldVar k = CVar "$held" (ALocal (-1) k)

-- What the held term [h] becomes once it is rewritten to [e].
reheld : Store -> Held -> CExpr -> CExpr
reheld st h e = if h.heAside then kept st True e else hold st e

-- [e] set aside, unless it assigns something.
export
setAside : Store -> CExpr -> CExpr
setAside st e = match heldAt st e
  Some h =>
    asideOf
      (stored st { h |
        heAside = True,
        heStepped = Ref None,
        heTidied = Ref None,
      })
  None => if assignsHere e then e else asideOf (kept st True e)

asideOf : CExpr -> CExpr
asideOf term = CUnOp asideOp term "" noDeclLoc

-- [e] stands for a term of at least [least] nodes.
export
standsForLarge : Store -> Int -> CExpr -> Bool
standsForLarge st least e = match heldAt st e
  Some h => h.heSize >= least
  None => nodeCount e >= least

assignsHere : CExpr -> Bool
assignsHere e = foldExpr (acc n => acc || isAssigning n) False e

isAssigning : CExpr -> Bool
isAssigning (CBlock stmts) = any assigns stmts
isAssigning _ = False

export
assigns : CStmt -> Bool
assigns (CSAssign _ _) = True
assigns _ = False

-- [e] with the expressions directly in it held, where a held term may stand.
export
holdParts : Store -> CExpr -> CExpr
holdParts st e
  | not (holds st) = e
  | otherwise = match e
    CLam pats body => CLam pats (hold st body)
    CIf cond yes no => CIf cond (hold st yes) (hold st no)
    CDecision scrut arms tree => CDecision scrut (map (holdArm st) arms) tree
    CBlock stmts => match unsnoc stmts
      Some (lead, CSExpr last) if not (isEmpty lead) =>
        let kept = hold st last
        if isSome (heldAt st kept) then CBlock (lead ++ [CSExpr kept]) else e
      _ => e
    _ => e

holdArm : Store -> CArm -> CArm
holdArm st (CArm pat guards body) = CArm pat guards (hold st body)
holdArm _ alt = alt

-- `holdParts` at every node of [e], the innermost first.
export
holdAll : Store -> CExpr -> CExpr
holdAll st e = if holds st then rewriteExpr (holdParts st) e else e

summary : Store -> CExpr -> Held
summary st e =
  let reads = Ref omEmpty
  let free = Ref omEmpty
  let binds = Ref omEmpty
  let nodes = Ref 0
  let allocs = Ref 0
  let hasIf = Ref False
  let decides = Ref omEmpty
  let note scope _ node = match heldAt st node
    Some h =>
      reads := addCounts !reads h.heReads
      free := joined !free (without scope h.heFree)
      binds := joined !binds h.heBinds
      nodes := !nodes + h.heSize
      allocs := !allocs + h.heAllocs
      hasIf := !hasIf || h.heHasIf
      decides := joined !decides h.heDecides
    None =>
      binds := omFromNames (bindersAt node) !binds
      nodes := !nodes + sizeAt st node
      allocs := !allocs + allocates st.ctors node
      match node
        CIf _ _ _ => hasIf := True
        CDecision (CVar x _) _ _ => decides := omInsert x () !decides
        _ => ()
      match readName node
        Some x =>
          reads := omInsert x (1 + optionOr 0 (omLookup x !reads)) !reads
          if not (omHasKey x scope) then free := omInsert x () !free
        None => ()
  foldExprScoped note omEmpty () e
  Held {
    heText = Ref e,
    heTextFree = Ref !free,
    heLate = Ref omEmpty,
    heBinds = !binds,
    heReads = !reads,
    heFree = !free,
    heSize = !nodes,
    heAllocs = !allocs,
    heHasIf = !hasIf,
    heDecides = !decides,
    heAside = False,
    heStepped = Ref None,
    heTidied = Ref None,
  }

-- The smaller map is folded into the larger, so a chain of held terms costs
-- what each link adds.
addCounts : OrdMap Int -> OrdMap Int -> OrdMap Int
addCounts one two
  | omSize one < omSize two = foldWithKey addCount two one
  | otherwise = foldWithKey addCount one two

addCount : OrdMap Int -> String -> Int -> OrdMap Int
addCount m x n = omInsert x (n + optionOr 0 (omLookup x m)) m

joined : OrdMap Unit -> OrdMap Unit -> OrdMap Unit
joined one two
  | omSize one < omSize two = foldWithKey (m x _ => omInsert x () m) two one
  | otherwise = foldWithKey (m x _ => omInsert x () m) one two

-- [names] without the names [scope] binds.
without : OrdMap b -> OrdMap a -> OrdMap a
without scope names =
  foldWithKey (m x _ => if omHasKey x m then omDelete x m else m) names scope

-- ── the statements of a term set aside ────────────────────────────────────

-- What the name of every binder an inlining brings has in it.
export
inlineMarker : String
inlineMarker = "$inl"

-- [stmt] binds nothing but names an inlining renamed, and assigns nothing.
export
renamedStmt : CStmt -> Bool
renamedStmt (CSLet _ pat _) =
  all (x => isSome (indexOf inlineMarker x)) (patBinders pat)
renamedStmt (CSExpr _) = True
renamedStmt (CSAssign _ _) = False

-- [rest], which follows a `let` of [pat], reads one of the names [bound], other
-- than one [pat] binds.
export
readsBound : Store -> OrdMap Unit -> Pat -> List CStmt -> Bool
readsBound st bound pat rest =
  let own = patBinders pat
  any (x => omHasKey x bound && not (elem x own)) (freeIn st (CBlock rest))

-- Statements in order, joined without a copy of either side.
data Rope = NoStmts | OneStmt CStmt | Joined Rope Rope

-- Expanded statements, the names they bind, and whether each of them is
-- `renamedStmt`.
data Flat = Flat { flRope : Rope, flBound : OrdMap Unit, flRenamed : Bool }

noFlat : Flat
noFlat = Flat NoStmts omEmpty True

flatList : Flat -> List CStmt
flatList flat = go flat.flRope []
  where
    go NoStmts rest = rest
    go (OneStmt s) rest = s :: go NoStmts rest
    go (Joined one two) rest = go one (go two rest)

oneFlat : CStmt -> Flat
oneFlat stmt =
  Flat
    (OneStmt stmt)
    (omFromNames (stmtBinders stmt) omEmpty)
    (renamedStmt stmt)

joinFlat : Flat -> Flat -> Flat
joinFlat one two =
  Flat
    (Joined one.flRope two.flRope)
    (joined one.flBound two.flBound)
    (one.flRenamed && two.flRenamed)

-- [stmts] with every held term in them expanded.  A `let` of a term set aside
-- that is a block becomes the block's statements and a `let` of its last
-- expression, where `core_opt_inline.floated` would move those of a block that
-- stands there.
flatStmts : Store -> List CStmt -> Flat
flatStmts st stmts = go noFlat stmts
  where
    go acc [] = acc
    go acc ((stmt@(CSLet False pat rhs)) :: rest) =
      go (joinFlat acc (flatLet st stmt pat rhs rest)) rest
    go acc (stmt :: rest) =
      go (joinFlat acc (oneFlat (expandedStmt st stmt))) rest

flatLet : Store -> CStmt -> Pat -> CExpr -> List CStmt -> Flat
flatLet st stmt pat rhs rest = match asideBlock st rhs
  Some (lead, last) =>
    let flat = flatStmts st lead
    let value = expanded st last
    if flat.flRenamed && not (readsBound st flat.flBound pat rest) then
      joinFlat flat (oneFlat (CSLet False pat value))
    else
      oneFlat (CSLet False pat (CBlock (flatList flat ++ [CSExpr value])))
  None => oneFlat (expandedStmt st stmt)

-- The statements before the last expression of a term set aside, and that
-- expression, when there is one before it.
asideBlock : Store -> CExpr -> Option (List CStmt, CExpr)
asideBlock st rhs = match map (bodyOf st) (asideAt st rhs)
  Some (CBlock stmts) => match unsnoc stmts
    Some (lead, CSExpr last) if not (isEmpty lead) => Some (lead, last)
    _ => None
  _ => None

expandedStmt : Store -> CStmt -> CStmt
expandedStmt st (CSLet again pat rhs) = CSLet again pat (expanded st rhs)
expandedStmt st (CSAssign x rhs) = CSAssign x (expanded st rhs)
expandedStmt st (CSExpr e) = CSExpr (expanded st e)

-- ── what the rules ask ────────────────────────────────────────────────────

-- How many nodes of [e] read or assign [x], shadowed or not.
export
readCount : Store -> String -> CExpr -> Int
readCount st x e = foldExpr (n node => n + readsAt st x node) 0 e

readsAt : Store -> String -> CExpr -> Int
readsAt st x node = match heldAt st node
  Some h => optionOr 0 (omLookup x h.heReads)
  None => if touches [x] node then 1 else 0

export
readsName : String -> Held -> Bool
readsName x h = omHasKey x h.heReads

-- The term reads one of the names [keyed] has a row for.
export
readsKeyOf : OrdMap a -> Held -> Bool
readsKeyOf keyed h
  | omSize keyed < omSize h.heReads =
    any (x => omHasKey x h.heReads) (omKeys keyed)
  | otherwise = any (x => omHasKey x keyed) (omKeys h.heReads)

-- [e] reads or assigns one of [names] anywhere, shadowed or not.  A method or
-- constrained-function occurrence reads its name from the scope.
export
mentions : Store -> List String -> CExpr -> Bool
mentions _ [] _ = False
mentions st names e = foldExpr (acc n => acc || mentionsAt st names n) False e

mentionsAt : Store -> List String -> CExpr -> Bool
mentionsAt st names node = match heldAt st node
  Some h => any (x => readsName x h) names
  None => touches names node

export
touches : List String -> CExpr -> Bool
touches names (CVar x _) = elem x names
touches names (CMethod x _) = elem x names
touches names (CDict x _) = elem x names
touches names (CBlock stmts) = any (assignsTo names) stmts
touches _ _ = False

export
assignsTo : List String -> CStmt -> Bool
assignsTo names (CSAssign x _) = elem x names
assignsTo _ _ = False

-- Whether [e] holds a decision on a variable spelled [x], shadowed or not.
export
decidesOn : Store -> String -> CExpr -> Bool
decidesOn st x e = foldExpr (acc node => acc || decidesAt st x node) False e

decidesAt : Store -> String -> CExpr -> Bool
decidesAt _ x (CDecision (CVar y _) _ _) = x == y
decidesAt st x node = match heldAt st node
  Some h => omHasKey x h.heDecides
  None => False

-- The variables `decidesOn` answers `True` for.
export
decidedIn : Store -> CExpr -> OrdMap Unit
decidedIn st e =
  foldExpr
    (acc node => match node
      CDecision (CVar x _) _ _ => omInsert x () acc
      _ => match heldAt st node
        Some h => joined acc h.heDecides
        None => acc)
    omEmpty
    e

-- The names [e] reads that no binder of its own binds.
export
freeIn : Store -> CExpr -> List String
freeIn st e =
  foldExprScoped
    (scope acc node => match heldAt st node
      Some h => omKeys (without scope h.heFree) ++ acc
      None => match readName node
        Some x if not (omHasKey x scope) => x :: acc
        _ => acc)
    omEmpty
    []
    e

-- `nodeCount` of the term [e] stands for.
export
sizeOf : Store -> CExpr -> Int
sizeOf st e = foldExpr (n node => n + sizeAt st node) 0 e

sizeAt : Store -> CExpr -> Int
sizeAt st node = match heldAt st node
  Some h => h.heSize
  None => if isSome (asideAt st node) then 0 else 1

-- The closures and constructor cells [e] builds: a lambda, a saturated
-- constructor application, a tuple and a record.
export
allocations : Store -> CExpr -> Int
allocations st e =
  foldExpr
    (n node => match heldAt st node
      Some h => n + h.heAllocs
      None => n + allocates st.ctors node)
    0
    e

allocates : Option ConstructorFacts -> CExpr -> Int
allocates _ (CLam _ _) = 1
allocates _ (CTuple _) = 1
allocates _ (CRecord _ _) = 1
allocates (Some ctors) (CApp (CVar c _) args _) =
  if declaredCtorArity ctors c == Some (length args) then 1 else 0
allocates _ _ = 0

export
hasIf : Store -> CExpr -> Bool
hasIf st e = foldExpr (acc n => acc || hasIfAt st n) False e

hasIfAt : Store -> CExpr -> Bool
hasIfAt _ (CIf _ _ _) = True
hasIfAt st node = match heldAt st node
  Some h => h.heHasIf
  None => False

-- ── rewriting ─────────────────────────────────────────────────────────────

-- `rewriteExprScoped` over the term [e0] stands for, when [f] leaves a held
-- term that [enters] answers `False` for as it is: such a term is passed over,
-- and every other one is rewritten and held again.  [f] sees no node that
-- stands for one.
export
rewriteInto : Store ->
  (Held -> Bool) ->
  (OrdMap Unit -> CExpr -> CExpr) ->
  OrdMap Unit ->
  CExpr ->
  CExpr
rewriteInto st enters f scope0 e0 = go scope0 e0
  where
    go scope e = rewriteExprScoped at scope e
    at scope e = match heldAt st e
      Some h => if enters h then reheld st h (go scope (bodyOf st h)) else e
      None => f scope e

-- `rewriteInto` by an [f] that puts atoms for names the term reads.  [taken]
-- answers the free reads of a held term that [f] replaces where the term stands,
-- each with its atom.  The term takes them late where nothing in it can tell:
-- no binder of its own binds one of the names or an atom, and no rule asks what
-- an atom stands for.
export
renameInto : Store ->
  (OrdMap Unit -> Held -> OrdMap CExpr) ->
  (OrdMap Unit -> CExpr -> CExpr) ->
  OrdMap Unit ->
  CExpr ->
  CExpr
renameInto st taken f scope0 e0 = go scope0 e0
  where
    go scope e = rewriteExprScoped at scope e
    at scope e = match heldAt st e
      Some h =>
        let atoms = taken scope h
        if omSize atoms == 0 then
          e
        else if all (takenLate st h) (entries atoms) then
          renamedLate st e h atoms
        else
          reheld st h (go scope (bodyOf st h))
      None => f scope e

takenLate : Store -> Held -> (String, CExpr) -> Bool
takenLate st h (y, atom) =
  not (omHasKey y h.heBinds)
    && (match atom
      CVar z (ALocal frame _) if frame < 0 => False
      CVar z _ =>
        not (omHasKey z h.heBinds) && not (st.fixed z) && not (isCtor st z)
      CLit _ => True
      _ => False)

isCtor : Store -> String -> Bool
isCtor st x = match st.ctors
  Some ctors => isSome (declaredCtorArity ctors x)
  None => True

-- The held term [h], which [e] stands for, with [atoms] for the names they are
-- keyed by.  A walk that changes nothing in [h] changes nothing in the result.
renamedLate : Store -> CExpr -> Held -> OrdMap CExpr -> CExpr
renamedLate st e h atoms =
  let k = size !st.terms
  let self = heldVar k
  let same memo = match !memo
    Some out if sameHeld e out => Ref (Some self)
    _ => Ref None
  let late = omMapValues (atomAfter atoms) !h.heLate
  let fresh =
    filter
      ((y, _) => omHasKey y !h.heTextFree && not (omHasKey y late))
      (entries atoms)
  let counts = map ((y, atom) => (atom, readsOf y h)) (entries atoms)
  let decided = filter ((y, _) => omHasKey y h.heDecides) (entries atoms)
  let named = { h |
    heText = Ref !h.heText,
    heTextFree = Ref !h.heTextFree,
    heLate = Ref (omFromPairs fresh late),
    heReads = fold addAtom (without atoms h.heReads) counts,
    heFree = fold bindAtom (without atoms h.heFree) (entries atoms),
    heDecides = fold bindAtom (without atoms h.heDecides) decided,
    heStepped = same h.heStepped,
    heTidied = same h.heTidied,
  }
  st.terms := insert k named !st.terms
  self

atomAfter : OrdMap CExpr -> CExpr -> CExpr
atomAfter atoms (e@(CVar x _)) = optionOr e (omLookup x atoms)
atomAfter _ e = e

readsOf : String -> Held -> Int
readsOf x h = optionOr 0 (omLookup x h.heReads)

addAtom : OrdMap Int -> (CExpr, Int) -> OrdMap Int
addAtom reads (CVar z _, n) = addCount reads z n
addAtom reads _ = reads

bindAtom : OrdMap Unit -> (String, CExpr) -> OrdMap Unit
bindAtom names (_, CVar z _) = omInsert z () names
bindAtom names _ = names

-- The term [h] is of, its late atoms in place.
export
bodyOf : Store -> Held -> CExpr
bodyOf st h
  | omSize !h.heLate == 0 = !h.heText
  | otherwise =
    let out = rewriteExpr (lateAt st !h.heLate) !h.heText
    h.heText := out
    h.heTextFree := h.heFree
    h.heLate := omEmpty
    out

lateAt : Store -> OrdMap CExpr -> CExpr -> CExpr
lateAt st late e = match heldAt st e
  Some h => match freeKeys late h
    [] => e
    atoms => renamedLate st e h (omFromPairs atoms omEmpty)
  None => match e
    CVar x _ => optionOr e (omLookup x late)
    _ => e

-- The rows of [keyed] for the names [h] reads and does not bind.
export
freeKeys : OrdMap a -> Held -> List (String, a)
freeKeys keyed h
  | omSize keyed < omSize h.heFree =
    filter ((x, _) => omHasKey x h.heFree) (entries keyed)
  | otherwise =
    filterMap (x => map (v => (x, v)) (omLookup x keyed)) (omKeys h.heFree)

export
readsFree : String -> Held -> Bool
readsFree x h = omHasKey x h.heFree

-- The held term [e] after one walk of a pass, [walk], which counts what it
-- changes; [e] itself when that is nothing.  [memo] keeps the result, so the
-- term is walked once however many enclosing terms the pass is run on: a walk of
-- an enclosing term takes each term held in it through one walk too, and gives
-- what it would with none held.
export
walkHeld : Store ->
  (Held -> Ref (Option CExpr)) ->
  (Ref Int -> CExpr -> CExpr) ->
  Ref Int ->
  CExpr ->
  CExpr
walkHeld st memo walk changes e = match heldAt st e
  None => e
  Some h =>
    let kept = memo h
    let out = match !kept
      Some known => known
      None =>
        let own = Ref 0
        let walked = walk own (bodyOf st h)
        let result = if !own == 0 then e else reheld st h (holdAll st walked)
        kept := Some result
        result
    if not (sameHeld e out) then changes := !changes + 1
    out

sameHeld : CExpr -> CExpr -> Bool
sameHeld (CVar _ (ALocal f1 k1)) (CVar _ (ALocal f2 k2)) = f1 == f2 && k1 == k2
sameHeld _ _ = False
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Pat" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CExpr" true) (mem "CStmt" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindersAt" false) (mem "foldExpr" false) (mem "foldExprScoped" false) (mem "mapChildren" false) (mem "nodeCount" false) (mem "patBinders" false) (mem "readName" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false) (mem "stmtBinders" false))))
(DUse false (UseGroup ("list") ((mem "unsnoc" false))))
(DUse false (UseGroup ("string") ((mem "indexOf" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "empty" false) (mem "entries" false) (mem "foldWithKey" false) (mem "get" false) (mem "insert" false) (mem "size" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false))))
(DData Public "Held" () ((variant "Held" (ConNamed (field "heText" (TyApp (TyCon "Ref") (TyCon "CExpr"))) (field "heTextFree" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "heLate" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "CExpr")))) (field "heReads" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "heFree" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heBinds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heSize" (TyCon "Int")) (field "heAllocs" (TyCon "Int")) (field "heHasIf" (TyCon "Bool")) (field "heDecides" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heAside" (TyCon "Bool")) (field "heStepped" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr")))) (field "heTidied" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr"))))))) ())
(DData Abstract "Store" () ((variant "Store" (ConNamed (field "terms" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Held")))) (field "least" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "ctors" (TyApp (TyCon "Option") (TyCon "ConstructorFacts"))) (field "fixed" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DTypeSig false "heldNodes" (TyCon "Int"))
(DFunDef false "heldNodes" () (ELit (LInt 32)))
(DTypeSig false "heldFrom" (TyCon "Int"))
(DFunDef false "heldFrom" () (ELit (LInt 600)))
(DTypeSig true "newStore" (TyFun (TyCon "ConstructorFacts") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyCon "Store"))))
(DFunDef false "newStore" ((PVar "ctors") (PVar "fixed")) (EApp (EApp (EApp (EApp (EVar "Store") (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Some") (EVar "ctors"))) (EVar "fixed")))
(DTypeSig true "noStore" (TyFun (TyCon "Unit") (TyCon "Store")))
(DFunDef false "noStore" (PWild) (EApp (EApp (EApp (EApp (EVar "Store") (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "None")) (ELam (PWild) (EVar "True"))))
(DTypeSig true "withHeld" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "Unit") (TyCon "CExpr")) (TyCon "CExpr")))))
(DFunDef false "withHeld" ((PVar "st") (PVar "body") (PVar "run")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "least")) (EIf (EBinOp "<" (EApp (EVar "nodeCount") (EVar "body")) (EVar "heldFrom")) (ELit (LInt 0)) (EVar "heldNodes")))) (DoLet false false (PVar "out") (EApp (EVar "run") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "least")) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "size") (EUnOp "!" (EFieldAccess (EVar "st") "terms"))) (ELit (LInt 0))) (EVar "out") (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "out"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "terms")) (EVar "empty"))) (DoExpr (EVar "whole")))))))
(DTypeSig true "holds" (TyFun (TyCon "Store") (TyCon "Bool")))
(DFunDef false "holds" ((PVar "st")) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "st") "least")) (ELit (LInt 0))))
(DTypeSig false "expanded" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "expanded" ((PVar "st") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EVar "flatList") (EApp (EApp (EVar "flatStmts") (EVar "st")) (EVar "stmts")))))
(DFunDef false "expanded" ((PVar "st") (PCon "CUnOp" (PVar "op") (PVar "term") PWild PWild)) (EIf (EBinOp "==" (EVar "op") (EVar "asideOp")) (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "term")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "expanded" ((PVar "st") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "expanded") (EVar "st")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h")))) (arm (PCon "None") () (EApp (EApp (EVar "mapChildren") (EApp (EVar "expanded") (EVar "st"))) (EVar "e")))))
(DTypeSig true "asideAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Held")))))
(DFunDef false "asideAt" ((PVar "st") (PCon "CUnOp" (PVar "op") (PVar "term") PWild PWild)) (EIf (EBinOp "==" (EVar "op") (EVar "asideOp")) (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "term")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "asideAt" (PWild PWild) (EVar "None"))
(DTypeSig false "asideOp" (TyCon "String"))
(DFunDef false "asideOp" () (ELit (LString "$aside")))
(DTypeSig true "heldAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Held")))))
(DFunDef false "heldAt" ((PVar "st") (PCon "CVar" PWild (PCon "ALocal" (PVar "frame") (PVar "k")))) (EIf (EBinOp "<" (EVar "frame") (ELit (LInt 0))) (EApp (EApp (EVar "get") (EVar "k")) (EUnOp "!" (EFieldAccess (EVar "st") "terms"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "heldAt" (PWild PWild) (EVar "None"))
(DTypeSig true "opened" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "opened" ((PVar "st") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h"))) (arm (PCon "None") () (EVar "e"))))
(DTypeSig true "hold" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "hold" (PWild (PAs "e" (PCon "CVar" PWild PWild))) (EVar "e"))
(DFunDef false "hold" (PWild (PAs "e" (PCon "CLit" PWild))) (EVar "e"))
(DFunDef false "hold" ((PVar "st") (PVar "e")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EVar "holds") (EVar "st"))) (EBinOp "<" (EApp (EVar "nodeCount") (EVar "e")) (EUnOp "!" (EFieldAccess (EVar "st") "least")))) (EApp (EVar "assignsHere") (EVar "e"))) (EVar "e") (EApp (EApp (EApp (EVar "kept") (EVar "st")) (EVar "False")) (EVar "e"))))
(DTypeSig false "kept" (TyFun (TyCon "Store") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "kept" ((PVar "st") (PVar "aside") (PVar "e")) (EApp (EApp (EVar "stored") (EVar "st")) (ERecordUpdate (EApp (EApp (EVar "summary") (EVar "st")) (EVar "e")) ((fa "heAside" (EVar "aside"))))))
(DTypeSig false "stored" (TyFun (TyCon "Store") (TyFun (TyCon "Held") (TyCon "CExpr"))))
(DFunDef false "stored" ((PVar "st") (PVar "h")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "size") (EUnOp "!" (EFieldAccess (EVar "st") "terms")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "terms")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "h")) (EUnOp "!" (EFieldAccess (EVar "st") "terms"))))) (DoExpr (EApp (EVar "heldVar") (EVar "k")))))
(DTypeSig false "heldVar" (TyFun (TyCon "Int") (TyCon "CExpr")))
(DFunDef false "heldVar" ((PVar "k")) (EApp (EApp (EVar "CVar") (ELit (LString "$held"))) (EApp (EApp (EVar "ALocal") (EUnOp "-" (ELit (LInt 1)))) (EVar "k"))))
(DTypeSig false "reheld" (TyFun (TyCon "Store") (TyFun (TyCon "Held") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "reheld" ((PVar "st") (PVar "h") (PVar "e")) (EIf (EFieldAccess (EVar "h") "heAside") (EApp (EApp (EApp (EVar "kept") (EVar "st")) (EVar "True")) (EVar "e")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "e"))))
(DTypeSig true "setAside" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "setAside" ((PVar "st") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EApp (EVar "asideOf") (EApp (EApp (EVar "stored") (EVar "st")) (ERecordUpdate (EVar "h") ((fa "heAside" (EVar "True")) (fa "heStepped" (EApp (EVar "Ref") (EVar "None"))) (fa "heTidied" (EApp (EVar "Ref") (EVar "None")))))))) (arm (PCon "None") () (EIf (EApp (EVar "assignsHere") (EVar "e")) (EVar "e") (EApp (EVar "asideOf") (EApp (EApp (EApp (EVar "kept") (EVar "st")) (EVar "True")) (EVar "e")))))))
(DTypeSig false "asideOf" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "asideOf" ((PVar "term")) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "asideOp")) (EVar "term")) (ELit (LString ""))) (EVar "noDeclLoc")))
(DTypeSig true "standsForLarge" (TyFun (TyCon "Store") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "standsForLarge" ((PVar "st") (PVar "least") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EBinOp ">=" (EFieldAccess (EVar "h") "heSize") (EVar "least"))) (arm (PCon "None") () (EBinOp ">=" (EApp (EVar "nodeCount") (EVar "e")) (EVar "least")))))
(DTypeSig false "assignsHere" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "assignsHere" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isAssigning") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isAssigning" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isAssigning" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EVar "assigns")) (EVar "stmts")))
(DFunDef false "isAssigning" (PWild) (EVar "False"))
(DTypeSig true "assigns" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "assigns" ((PCon "CSAssign" PWild PWild)) (EVar "True"))
(DFunDef false "assigns" (PWild) (EVar "False"))
(DTypeSig true "holdParts" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "holdParts" ((PVar "st") (PVar "e")) (EIf (EApp (EVar "not") (EApp (EVar "holds") (EVar "st"))) (EVar "e") (EIf (EVar "otherwise") (EMatch (EVar "e") (arm (PCon "CLam" (PVar "pats") (PVar "body")) () (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "body")))) (arm (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no")) () (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "yes"))) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "no")))) (arm (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")) () (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EApp (EApp (EVar "map") (EApp (EVar "holdArm") (EVar "st"))) (EVar "arms"))) (EVar "tree"))) (arm (PCon "CBlock" (PVar "stmts")) () (EMatch (EApp (EVar "unsnoc") (EVar "stmts")) (arm (PCon "Some" (PTuple (PVar "lead") (PCon "CSExpr" (PVar "last")))) ((GBool (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "lead"))))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "hold") (EVar "st")) (EVar "last"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "kept"))) (EApp (EVar "CBlock") (EBinOp "++" (EVar "lead") (EListLit (EApp (EVar "CSExpr") (EVar "kept"))))) (EVar "e"))))) (arm PWild () (EVar "e")))) (arm PWild () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "holdArm" (TyFun (TyCon "Store") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "holdArm" ((PVar "st") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "body"))))
(DFunDef false "holdArm" (PWild (PVar "alt")) (EVar "alt"))
(DTypeSig true "holdAll" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "holdAll" ((PVar "st") (PVar "e")) (EIf (EApp (EVar "holds") (EVar "st")) (EApp (EApp (EVar "rewriteExpr") (EApp (EVar "holdParts") (EVar "st"))) (EVar "e")) (EVar "e")))
(DTypeSig false "summary" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Held"))))
(DFunDef false "summary" ((PVar "st") (PVar "e")) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "free") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "binds") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "nodes") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "allocs") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "hasIf") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "decides") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false true (PVar "note") (ELam ((PVar "scope")) (ELam (PWild) (ELam ((PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reads")) (EApp (EApp (EVar "addCounts") (EUnOp "!" (EVar "reads"))) (EFieldAccess (EVar "h") "heReads")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "free")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "free"))) (EApp (EApp (EVar "without") (EVar "scope")) (EFieldAccess (EVar "h") "heFree"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "binds")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "binds"))) (EFieldAccess (EVar "h") "heBinds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "nodes")) (EBinOp "+" (EUnOp "!" (EVar "nodes")) (EFieldAccess (EVar "h") "heSize")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "allocs")) (EBinOp "+" (EUnOp "!" (EVar "allocs")) (EFieldAccess (EVar "h") "heAllocs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "hasIf")) (EBinOp "||" (EUnOp "!" (EVar "hasIf")) (EFieldAccess (EVar "h") "heHasIf")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "decides")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "decides"))) (EFieldAccess (EVar "h") "heDecides")))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "binds")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindersAt") (EVar "node"))) (EUnOp "!" (EVar "binds"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "nodes")) (EBinOp "+" (EUnOp "!" (EVar "nodes")) (EApp (EApp (EVar "sizeAt") (EVar "st")) (EVar "node"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "allocs")) (EBinOp "+" (EUnOp "!" (EVar "allocs")) (EApp (EApp (EVar "allocates") (EFieldAccess (EVar "st") "ctors")) (EVar "node"))))) (DoExpr (EMatch (EVar "node") (arm (PCon "CIf" PWild PWild PWild) () (EApp (EApp (EVar "$setRef") (EVar "hasIf")) (EVar "True"))) (arm (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EApp (EApp (EVar "$setRef") (EVar "decides")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EUnOp "!" (EVar "decides"))))) (arm PWild () (ELit LUnit)))) (DoExpr (EMatch (EApp (EVar "readName") (EVar "node")) (arm (PCon "Some" (PVar "x")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reads")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EVar "reads")))))) (EUnOp "!" (EVar "reads"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$setRef") (EVar "free")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EUnOp "!" (EVar "free")))) (ELit LUnit))))) (arm (PCon "None") () (ELit LUnit))))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "note")) (EVar "omEmpty")) (ELit LUnit)) (EVar "e"))) (DoExpr (ERecordCreate "Held" ((fa "heText" (EApp (EVar "Ref") (EVar "e"))) (fa "heTextFree" (EApp (EVar "Ref") (EUnOp "!" (EVar "free")))) (fa "heLate" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "heBinds" (EUnOp "!" (EVar "binds"))) (fa "heReads" (EUnOp "!" (EVar "reads"))) (fa "heFree" (EUnOp "!" (EVar "free"))) (fa "heSize" (EUnOp "!" (EVar "nodes"))) (fa "heAllocs" (EUnOp "!" (EVar "allocs"))) (fa "heHasIf" (EUnOp "!" (EVar "hasIf"))) (fa "heDecides" (EUnOp "!" (EVar "decides"))) (fa "heAside" (EVar "False")) (fa "heStepped" (EApp (EVar "Ref") (EVar "None"))) (fa "heTidied" (EApp (EVar "Ref") (EVar "None"))))))))
(DTypeSig false "addCounts" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "addCounts" ((PVar "one") (PVar "two")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "one")) (EApp (EVar "omSize") (EVar "two"))) (EApp (EApp (EApp (EVar "foldWithKey") (EVar "addCount")) (EVar "two")) (EVar "one")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "foldWithKey") (EVar "addCount")) (EVar "one")) (EVar "two")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "addCount" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "addCount" ((PVar "m") (PVar "x") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (EVar "n") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "m"))))) (EVar "m")))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "joined" ((PVar "one") (PVar "two")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "one")) (EApp (EVar "omSize") (EVar "two"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "m")))) (EVar "two")) (EVar "one")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "m")))) (EVar "one")) (EVar "two")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "without" (TyFun (TyApp (TyCon "OrdMap") (TyVar "b")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "without" ((PVar "scope") (PVar "names")) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "m")) (EApp (EApp (EVar "omDelete") (EVar "x")) (EVar "m")) (EVar "m")))) (EVar "names")) (EVar "scope")))
(DTypeSig true "inlineMarker" (TyCon "String"))
(DFunDef false "inlineMarker" () (ELit (LString "$inl")))
(DTypeSig true "renamedStmt" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "renamedStmt" ((PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EApp (EVar "all") (ELam ((PVar "x")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (EVar "inlineMarker")) (EVar "x"))))) (EApp (EVar "patBinders") (EVar "pat"))))
(DFunDef false "renamedStmt" ((PCon "CSExpr" PWild)) (EVar "True"))
(DFunDef false "renamedStmt" ((PCon "CSAssign" PWild PWild)) (EVar "False"))
(DTypeSig true "readsBound" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool"))))))
(DFunDef false "readsBound" ((PVar "st") (PVar "bound") (PVar "pat") (PVar "rest")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "patBinders") (EVar "pat"))) (DoExpr (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "x")) (EVar "own")))))) (EApp (EApp (EVar "freeIn") (EVar "st")) (EApp (EVar "CBlock") (EVar "rest")))))))
(DData Private "Rope" () ((variant "NoStmts" (ConPos)) (variant "OneStmt" (ConPos (TyCon "CStmt"))) (variant "Joined" (ConPos (TyCon "Rope") (TyCon "Rope")))) ())
(DData Private "Flat" () ((variant "Flat" (ConNamed (field "flRope" (TyCon "Rope")) (field "flBound" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "flRenamed" (TyCon "Bool"))))) ())
(DTypeSig false "noFlat" (TyCon "Flat"))
(DFunDef false "noFlat" () (EApp (EApp (EApp (EVar "Flat") (EVar "NoStmts")) (EVar "omEmpty")) (EVar "True")))
(DTypeSig false "flatList" (TyFun (TyCon "Flat") (TyApp (TyCon "List") (TyCon "CStmt"))))
(DFunDef false "flatList" ((PVar "flat")) (ELetGroup ((lgb "go" (clause ((PCon "NoStmts") (PVar "rest")) (EVar "rest")) (clause ((PCon "OneStmt" (PVar "s")) (PVar "rest")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EVar "NoStmts")) (EVar "rest")))) (clause ((PCon "Joined" (PVar "one") (PVar "two")) (PVar "rest")) (EApp (EApp (EVar "go") (EVar "one")) (EApp (EApp (EVar "go") (EVar "two")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EFieldAccess (EVar "flat") "flRope")) (EListLit))))
(DTypeSig false "oneFlat" (TyFun (TyCon "CStmt") (TyCon "Flat")))
(DFunDef false "oneFlat" ((PVar "stmt")) (EApp (EApp (EApp (EVar "Flat") (EApp (EVar "OneStmt") (EVar "stmt"))) (EApp (EApp (EVar "omFromNames") (EApp (EVar "stmtBinders") (EVar "stmt"))) (EVar "omEmpty"))) (EApp (EVar "renamedStmt") (EVar "stmt"))))
(DTypeSig false "joinFlat" (TyFun (TyCon "Flat") (TyFun (TyCon "Flat") (TyCon "Flat"))))
(DFunDef false "joinFlat" ((PVar "one") (PVar "two")) (EApp (EApp (EApp (EVar "Flat") (EApp (EApp (EVar "Joined") (EFieldAccess (EVar "one") "flRope")) (EFieldAccess (EVar "two") "flRope"))) (EApp (EApp (EVar "joined") (EFieldAccess (EVar "one") "flBound")) (EFieldAccess (EVar "two") "flBound"))) (EBinOp "&&" (EFieldAccess (EVar "one") "flRenamed") (EFieldAccess (EVar "two") "flRenamed"))))
(DTypeSig false "flatStmts" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Flat"))))
(DFunDef false "flatStmts" ((PVar "st") (PVar "stmts")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PAs "stmt" (PCon "CSLet" (PCon "False") (PVar "pat") (PVar "rhs"))) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "joinFlat") (EVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "flatLet") (EVar "st")) (EVar "stmt")) (EVar "pat")) (EVar "rhs")) (EVar "rest")))) (EVar "rest"))) (clause ((PVar "acc") (PCons (PVar "stmt") (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "joinFlat") (EVar "acc")) (EApp (EVar "oneFlat") (EApp (EApp (EVar "expandedStmt") (EVar "st")) (EVar "stmt"))))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "noFlat")) (EVar "stmts"))))
(DTypeSig false "flatLet" (TyFun (TyCon "Store") (TyFun (TyCon "CStmt") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Flat")))))))
(DFunDef false "flatLet" ((PVar "st") (PVar "stmt") (PVar "pat") (PVar "rhs") (PVar "rest")) (EMatch (EApp (EApp (EVar "asideBlock") (EVar "st")) (EVar "rhs")) (arm (PCon "Some" (PTuple (PVar "lead") (PVar "last"))) () (EBlock (DoLet false false (PVar "flat") (EApp (EApp (EVar "flatStmts") (EVar "st")) (EVar "lead"))) (DoLet false false (PVar "value") (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "last"))) (DoExpr (EIf (EBinOp "&&" (EFieldAccess (EVar "flat") "flRenamed") (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "readsBound") (EVar "st")) (EFieldAccess (EVar "flat") "flBound")) (EVar "pat")) (EVar "rest")))) (EApp (EApp (EVar "joinFlat") (EVar "flat")) (EApp (EVar "oneFlat") (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "value")))) (EApp (EVar "oneFlat") (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EApp (EVar "CBlock") (EBinOp "++" (EApp (EVar "flatList") (EVar "flat")) (EListLit (EApp (EVar "CSExpr") (EVar "value"))))))))))) (arm (PCon "None") () (EApp (EVar "oneFlat") (EApp (EApp (EVar "expandedStmt") (EVar "st")) (EVar "stmt"))))))
(DTypeSig false "asideBlock" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr"))))))
(DFunDef false "asideBlock" ((PVar "st") (PVar "rhs")) (EMatch (EApp (EApp (EVar "map") (EApp (EVar "bodyOf") (EVar "st"))) (EApp (EApp (EVar "asideAt") (EVar "st")) (EVar "rhs"))) (arm (PCon "Some" (PCon "CBlock" (PVar "stmts"))) () (EMatch (EApp (EVar "unsnoc") (EVar "stmts")) (arm (PCon "Some" (PTuple (PVar "lead") (PCon "CSExpr" (PVar "last")))) ((GBool (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "lead"))))) (EApp (EVar "Some") (ETuple (EVar "lead") (EVar "last")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "expandedStmt" (TyFun (TyCon "Store") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "expandedStmt" ((PVar "st") (PCon "CSLet" (PVar "again") (PVar "pat") (PVar "rhs"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "again")) (EVar "pat")) (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "rhs"))))
(DFunDef false "expandedStmt" ((PVar "st") (PCon "CSAssign" (PVar "x") (PVar "rhs"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "rhs"))))
(DFunDef false "expandedStmt" ((PVar "st") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "e"))))
(DTypeSig true "readCount" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "readCount" ((PVar "st") (PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EBinOp "+" (EVar "n") (EApp (EApp (EApp (EVar "readsAt") (EVar "st")) (EVar "x")) (EVar "node"))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "readsAt" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "readsAt" ((PVar "st") (PVar "x") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "touches") (EListLit (EVar "x"))) (EVar "node")) (ELit (LInt 1)) (ELit (LInt 0))))))
(DTypeSig true "readsName" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Bool"))))
(DFunDef false "readsName" ((PVar "x") (PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))
(DTypeSig true "readsKeyOf" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyCon "Held") (TyCon "Bool"))))
(DFunDef false "readsKeyOf" ((PVar "keyed") (PVar "h")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "keyed")) (EApp (EVar "omSize") (EFieldAccess (EVar "h") "heReads"))) (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))) (EApp (EVar "omKeys") (EVar "keyed"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "keyed")))) (EApp (EVar "omKeys") (EFieldAccess (EVar "h") "heReads"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "mentions" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mentions" (PWild (PList) PWild) (EVar "False"))
(DFunDef false "mentions" ((PVar "st") (PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EApp (EVar "mentionsAt") (EVar "st")) (EVar "names")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "mentionsAt" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mentionsAt" ((PVar "st") (PVar "names") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "readsName") (EVar "x")) (EVar "h")))) (EVar "names"))) (arm (PCon "None") () (EApp (EApp (EVar "touches") (EVar "names")) (EVar "node")))))
(DTypeSig true "touches" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "touches" ((PVar "names") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CMethod" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CDict" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "touches" (PWild PWild) (EVar "False"))
(DTypeSig true "assignsTo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "assignsTo" ((PVar "names") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "assignsTo" (PWild PWild) (EVar "False"))
(DTypeSig true "decidesOn" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "decidesOn" ((PVar "st") (PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EBinOp "||" (EVar "acc") (EApp (EApp (EApp (EVar "decidesAt") (EVar "st")) (EVar "x")) (EVar "node"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "decidesAt" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "decidesAt" (PWild (PVar "x") (PCon "CDecision" (PCon "CVar" (PVar "y") PWild) PWild PWild)) (EBinOp "==" (EVar "x") (EVar "y")))
(DFunDef false "decidesAt" ((PVar "st") (PVar "x") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heDecides"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "decidedIn" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "decidedIn" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EMatch (EVar "node") (arm (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "joined") (EVar "acc")) (EFieldAccess (EVar "h") "heDecides"))) (arm (PCon "None") () (EVar "acc"))))))) (EVar "omEmpty")) (EVar "e")))
(DTypeSig true "freeIn" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeIn" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (ELam ((PVar "scope") (PVar "acc") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EApp (EVar "omKeys") (EApp (EApp (EVar "without") (EVar "scope")) (EFieldAccess (EVar "h") "heFree"))) (EVar "acc"))) (arm (PCon "None") () (EMatch (EApp (EVar "readName") (EVar "node")) (arm (PCon "Some" (PVar "x")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EBinOp "::" (EVar "x") (EVar "acc"))) (arm PWild () (EVar "acc"))))))) (EVar "omEmpty")) (EListLit)) (EVar "e")))
(DTypeSig true "sizeOf" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "sizeOf" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EBinOp "+" (EVar "n") (EApp (EApp (EVar "sizeAt") (EVar "st")) (EVar "node"))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "sizeAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "sizeAt" ((PVar "st") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EFieldAccess (EVar "h") "heSize")) (arm (PCon "None") () (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "asideAt") (EVar "st")) (EVar "node"))) (ELit (LInt 0)) (ELit (LInt 1))))))
(DTypeSig true "allocations" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "allocations" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "+" (EVar "n") (EFieldAccess (EVar "h") "heAllocs"))) (arm (PCon "None") () (EBinOp "+" (EVar "n") (EApp (EApp (EVar "allocates") (EFieldAccess (EVar "st") "ctors")) (EVar "node"))))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "allocates" (TyFun (TyApp (TyCon "Option") (TyCon "ConstructorFacts")) (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "allocates" (PWild (PCon "CLam" PWild PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" (PWild (PCon "CTuple" PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" (PWild (PCon "CRecord" PWild PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" ((PCon "Some" (PVar "ctors")) (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (EIf (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EVar "length") (EVar "args")))) (ELit (LInt 1)) (ELit (LInt 0))))
(DFunDef false "allocates" (PWild PWild) (ELit (LInt 0)))
(DTypeSig true "hasIf" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "hasIf" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "hasIfAt") (EVar "st")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "hasIfAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "hasIfAt" (PWild (PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "hasIfAt" ((PVar "st") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EFieldAccess (EVar "h") "heHasIf")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "rewriteInto" (TyFun (TyCon "Store") (TyFun (TyFun (TyCon "Held") (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "rewriteInto" ((PVar "st") (PVar "enters") (PVar "f") (PVar "scope0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PVar "e")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "at")) (EVar "scope")) (EVar "e")))) (lgb "at" (clause ((PVar "scope") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EIf (EApp (EVar "enters") (EVar "h")) (EApp (EApp (EApp (EVar "reheld") (EVar "st")) (EVar "h")) (EApp (EApp (EVar "go") (EVar "scope")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h")))) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "f") (EVar "scope")) (EVar "e"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "e0"))))
(DTypeSig true "renameInto" (TyFun (TyCon "Store") (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Held") (TyApp (TyCon "OrdMap") (TyCon "CExpr")))) (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "renameInto" ((PVar "st") (PVar "taken") (PVar "f") (PVar "scope0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PVar "e")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "at")) (EVar "scope")) (EVar "e")))) (lgb "at" (clause ((PVar "scope") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "taken") (EVar "scope")) (EVar "h"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "atoms")) (ELit (LInt 0))) (EVar "e") (EIf (EApp (EApp (EVar "all") (EApp (EApp (EVar "takenLate") (EVar "st")) (EVar "h"))) (EApp (EVar "entries") (EVar "atoms"))) (EApp (EApp (EApp (EApp (EVar "renamedLate") (EVar "st")) (EVar "e")) (EVar "h")) (EVar "atoms")) (EApp (EApp (EApp (EVar "reheld") (EVar "st")) (EVar "h")) (EApp (EApp (EVar "go") (EVar "scope")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h"))))))))) (arm (PCon "None") () (EApp (EApp (EVar "f") (EVar "scope")) (EVar "e"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "e0"))))
(DTypeSig false "takenLate" (TyFun (TyCon "Store") (TyFun (TyCon "Held") (TyFun (TyTuple (TyCon "String") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "takenLate" ((PVar "st") (PVar "h") (PTuple (PVar "y") (PVar "atom"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "y")) (EFieldAccess (EVar "h") "heBinds"))) (EMatch (EVar "atom") (arm (PCon "CVar" (PVar "z") (PCon "ALocal" (PVar "frame") PWild)) ((GBool (EBinOp "<" (EVar "frame") (ELit (LInt 0))))) (EVar "False")) (arm (PCon "CVar" (PVar "z") PWild) () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "z")) (EFieldAccess (EVar "h") "heBinds"))) (EApp (EVar "not") (EApp (EFieldAccess (EVar "st") "fixed") (EVar "z")))) (EApp (EVar "not") (EApp (EApp (EVar "isCtor") (EVar "st")) (EVar "z"))))) (arm (PCon "CLit" PWild) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "isCtor" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCtor" ((PVar "st") (PVar "x")) (EMatch (EFieldAccess (EVar "st") "ctors") (arm (PCon "Some" (PVar "ctors")) () (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "x")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "renamedLate" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyFun (TyCon "Held") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyCon "CExpr"))))))
(DFunDef false "renamedLate" ((PVar "st") (PVar "e") (PVar "h") (PVar "atoms")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "size") (EUnOp "!" (EFieldAccess (EVar "st") "terms")))) (DoLet false false (PVar "self") (EApp (EVar "heldVar") (EVar "k"))) (DoLet false true (PVar "same") (ELam ((PVar "memo")) (EMatch (EUnOp "!" (EVar "memo")) (arm (PCon "Some" (PVar "out")) ((GBool (EApp (EApp (EVar "sameHeld") (EVar "e")) (EVar "out")))) (EApp (EVar "Ref") (EApp (EVar "Some") (EVar "self")))) (arm PWild () (EApp (EVar "Ref") (EVar "None")))))) (DoLet false false (PVar "late") (EApp (EApp (EVar "omMapValues") (EApp (EVar "atomAfter") (EVar "atoms"))) (EUnOp "!" (EFieldAccess (EVar "h") "heLate")))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "y") PWild)) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "y")) (EUnOp "!" (EFieldAccess (EVar "h") "heTextFree"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "y")) (EVar "late")))))) (EApp (EVar "entries") (EVar "atoms")))) (DoLet false false (PVar "counts") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "y") (PVar "atom"))) (ETuple (EVar "atom") (EApp (EApp (EVar "readsOf") (EVar "y")) (EVar "h"))))) (EApp (EVar "entries") (EVar "atoms")))) (DoLet false false (PVar "decided") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "y") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "y")) (EFieldAccess (EVar "h") "heDecides")))) (EApp (EVar "entries") (EVar "atoms")))) (DoLet false false (PVar "named") (ERecordUpdate (EVar "h") ((fa "heText" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "h") "heText")))) (fa "heTextFree" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "h") "heTextFree")))) (fa "heLate" (EApp (EVar "Ref") (EApp (EApp (EVar "omFromPairs") (EVar "fresh")) (EVar "late")))) (fa "heReads" (EApp (EApp (EApp (EVar "fold") (EVar "addAtom")) (EApp (EApp (EVar "without") (EVar "atoms")) (EFieldAccess (EVar "h") "heReads"))) (EVar "counts"))) (fa "heFree" (EApp (EApp (EApp (EVar "fold") (EVar "bindAtom")) (EApp (EApp (EVar "without") (EVar "atoms")) (EFieldAccess (EVar "h") "heFree"))) (EApp (EVar "entries") (EVar "atoms")))) (fa "heDecides" (EApp (EApp (EApp (EVar "fold") (EVar "bindAtom")) (EApp (EApp (EVar "without") (EVar "atoms")) (EFieldAccess (EVar "h") "heDecides"))) (EVar "decided"))) (fa "heStepped" (EApp (EVar "same") (EFieldAccess (EVar "h") "heStepped"))) (fa "heTidied" (EApp (EVar "same") (EFieldAccess (EVar "h") "heTidied")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "terms")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "named")) (EUnOp "!" (EFieldAccess (EVar "st") "terms"))))) (DoExpr (EVar "self"))))
(DTypeSig false "atomAfter" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "atomAfter" ((PVar "atoms") (PAs "e" (PCon "CVar" (PVar "x") PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "atoms"))))
(DFunDef false "atomAfter" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "readsOf" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Int"))))
(DFunDef false "readsOf" ((PVar "x") (PVar "h")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "h") "heReads"))))
(DTypeSig false "addAtom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyTuple (TyCon "CExpr") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "addAtom" ((PVar "reads") (PTuple (PCon "CVar" (PVar "z") PWild) (PVar "n"))) (EApp (EApp (EApp (EVar "addCount") (EVar "reads")) (EVar "z")) (EVar "n")))
(DFunDef false "addAtom" ((PVar "reads") PWild) (EVar "reads"))
(DTypeSig false "bindAtom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "CExpr")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindAtom" ((PVar "names") (PTuple PWild (PCon "CVar" (PVar "z") PWild))) (EApp (EApp (EApp (EVar "omInsert") (EVar "z")) (ELit LUnit)) (EVar "names")))
(DFunDef false "bindAtom" ((PVar "names") PWild) (EVar "names"))
(DTypeSig true "bodyOf" (TyFun (TyCon "Store") (TyFun (TyCon "Held") (TyCon "CExpr"))))
(DFunDef false "bodyOf" ((PVar "st") (PVar "h")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "h") "heLate"))) (ELit (LInt 0))) (EUnOp "!" (EFieldAccess (EVar "h") "heText")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "lateAt") (EVar "st")) (EUnOp "!" (EFieldAccess (EVar "h") "heLate")))) (EUnOp "!" (EFieldAccess (EVar "h") "heText")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "h") "heText")) (EVar "out"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "h") "heTextFree")) (EFieldAccess (EVar "h") "heFree"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "h") "heLate")) (EVar "omEmpty"))) (DoExpr (EVar "out"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "lateAt" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "lateAt" ((PVar "st") (PVar "late") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EMatch (EApp (EApp (EVar "freeKeys") (EVar "late")) (EVar "h")) (arm (PList) () (EVar "e")) (arm (PVar "atoms") () (EApp (EApp (EApp (EApp (EVar "renamedLate") (EVar "st")) (EVar "e")) (EVar "h")) (EApp (EApp (EVar "omFromPairs") (EVar "atoms")) (EVar "omEmpty")))))) (arm (PCon "None") () (EMatch (EVar "e") (arm (PCon "CVar" (PVar "x") PWild) () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "late")))) (arm PWild () (EVar "e"))))))
(DTypeSig true "freeKeys" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyCon "Held") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "freeKeys" ((PVar "keyed") (PVar "h")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "keyed")) (EApp (EVar "omSize") (EFieldAccess (EVar "h") "heFree"))) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "x") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heFree")))) (EApp (EVar "entries") (EVar "keyed"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterMap") (ELam ((PVar "x")) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (ETuple (EVar "x") (EVar "v")))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "keyed"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "h") "heFree"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "readsFree" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Bool"))))
(DFunDef false "readsFree" ((PVar "x") (PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heFree")))
(DTypeSig true "walkHeld" (TyFun (TyCon "Store") (TyFun (TyFun (TyCon "Held") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr")))) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "walkHeld" ((PVar "st") (PVar "memo") (PVar "walk") (PVar "changes") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EBlock (DoLet false false (PVar "kept") (EApp (EVar "memo") (EVar "h"))) (DoLet false false (PVar "out") (EMatch (EUnOp "!" (EVar "kept")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "own") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "walked") (EApp (EApp (EVar "walk") (EVar "own")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h")))) (DoLet false false (PVar "result") (EIf (EBinOp "==" (EUnOp "!" (EVar "own")) (ELit (LInt 0))) (EVar "e") (EApp (EApp (EApp (EVar "reheld") (EVar "st")) (EVar "h")) (EApp (EApp (EVar "holdAll") (EVar "st")) (EVar "walked"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EApp (EVar "Some") (EVar "result")))) (DoExpr (EVar "result")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "sameHeld") (EVar "e")) (EVar "out"))) (EApp (EApp (EVar "$setRef") (EVar "changes")) (EBinOp "+" (EUnOp "!" (EVar "changes")) (ELit (LInt 1)))) (ELit LUnit))) (DoExpr (EVar "out"))))))
(DTypeSig false "sameHeld" (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "sameHeld" ((PCon "CVar" PWild (PCon "ALocal" (PVar "f1") (PVar "k1"))) (PCon "CVar" PWild (PCon "ALocal" (PVar "f2") (PVar "k2")))) (EBinOp "&&" (EBinOp "==" (EVar "f1") (EVar "f2")) (EBinOp "==" (EVar "k1") (EVar "k2"))))
(DFunDef false "sameHeld" (PWild PWild) (EVar "False"))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Pat" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CExpr" true) (mem "CStmt" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindersAt" false) (mem "foldExpr" false) (mem "foldExprScoped" false) (mem "mapChildren" false) (mem "nodeCount" false) (mem "patBinders" false) (mem "readName" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false) (mem "stmtBinders" false))))
(DUse false (UseGroup ("list") ((mem "unsnoc" false))))
(DUse false (UseGroup ("string") ((mem "indexOf" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "empty" false) (mem "entries" false) (mem "foldWithKey" false) (mem "get" false) (mem "insert" false) (mem "size" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false))))
(DData Public "Held" () ((variant "Held" (ConNamed (field "heText" (TyApp (TyCon "Ref") (TyCon "CExpr"))) (field "heTextFree" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "heLate" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "CExpr")))) (field "heReads" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "heFree" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heBinds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heSize" (TyCon "Int")) (field "heAllocs" (TyCon "Int")) (field "heHasIf" (TyCon "Bool")) (field "heDecides" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heAside" (TyCon "Bool")) (field "heStepped" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr")))) (field "heTidied" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr"))))))) ())
(DData Abstract "Store" () ((variant "Store" (ConNamed (field "terms" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Held")))) (field "least" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "ctors" (TyApp (TyCon "Option") (TyCon "ConstructorFacts"))) (field "fixed" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DTypeSig false "heldNodes" (TyCon "Int"))
(DFunDef false "heldNodes" () (ELit (LInt 32)))
(DTypeSig false "heldFrom" (TyCon "Int"))
(DFunDef false "heldFrom" () (ELit (LInt 600)))
(DTypeSig true "newStore" (TyFun (TyCon "ConstructorFacts") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyCon "Store"))))
(DFunDef false "newStore" ((PVar "ctors") (PVar "fixed")) (EApp (EApp (EApp (EApp (EVar "Store") (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Some") (EVar "ctors"))) (EVar "fixed")))
(DTypeSig true "noStore" (TyFun (TyCon "Unit") (TyCon "Store")))
(DFunDef false "noStore" (PWild) (EApp (EApp (EApp (EApp (EVar "Store") (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "None")) (ELam (PWild) (EVar "True"))))
(DTypeSig true "withHeld" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "Unit") (TyCon "CExpr")) (TyCon "CExpr")))))
(DFunDef false "withHeld" ((PVar "st") (PVar "body") (PVar "run")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "least")) (EIf (EBinOp "<" (EApp (EVar "nodeCount") (EVar "body")) (EVar "heldFrom")) (ELit (LInt 0)) (EVar "heldNodes")))) (DoLet false false (PVar "out") (EApp (EVar "run") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "least")) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "size") (EUnOp "!" (EFieldAccess (EVar "st") "terms"))) (ELit (LInt 0))) (EVar "out") (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "out"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "terms")) (EMethodRef "empty"))) (DoExpr (EVar "whole")))))))
(DTypeSig true "holds" (TyFun (TyCon "Store") (TyCon "Bool")))
(DFunDef false "holds" ((PVar "st")) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "st") "least")) (ELit (LInt 0))))
(DTypeSig false "expanded" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "expanded" ((PVar "st") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EVar "flatList") (EApp (EApp (EVar "flatStmts") (EVar "st")) (EVar "stmts")))))
(DFunDef false "expanded" ((PVar "st") (PCon "CUnOp" (PVar "op") (PVar "term") PWild PWild)) (EIf (EBinOp "==" (EVar "op") (EVar "asideOp")) (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "term")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "expanded" ((PVar "st") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "expanded") (EVar "st")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h")))) (arm (PCon "None") () (EApp (EApp (EVar "mapChildren") (EApp (EVar "expanded") (EVar "st"))) (EVar "e")))))
(DTypeSig true "asideAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Held")))))
(DFunDef false "asideAt" ((PVar "st") (PCon "CUnOp" (PVar "op") (PVar "term") PWild PWild)) (EIf (EBinOp "==" (EVar "op") (EVar "asideOp")) (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "term")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "asideAt" (PWild PWild) (EVar "None"))
(DTypeSig false "asideOp" (TyCon "String"))
(DFunDef false "asideOp" () (ELit (LString "$aside")))
(DTypeSig true "heldAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Held")))))
(DFunDef false "heldAt" ((PVar "st") (PCon "CVar" PWild (PCon "ALocal" (PVar "frame") (PVar "k")))) (EIf (EBinOp "<" (EVar "frame") (ELit (LInt 0))) (EApp (EApp (EVar "get") (EVar "k")) (EUnOp "!" (EFieldAccess (EVar "st") "terms"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "heldAt" (PWild PWild) (EVar "None"))
(DTypeSig true "opened" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "opened" ((PVar "st") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h"))) (arm (PCon "None") () (EVar "e"))))
(DTypeSig true "hold" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "hold" (PWild (PAs "e" (PCon "CVar" PWild PWild))) (EVar "e"))
(DFunDef false "hold" (PWild (PAs "e" (PCon "CLit" PWild))) (EVar "e"))
(DFunDef false "hold" ((PVar "st") (PVar "e")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EVar "holds") (EVar "st"))) (EBinOp "<" (EApp (EVar "nodeCount") (EVar "e")) (EUnOp "!" (EFieldAccess (EVar "st") "least")))) (EApp (EVar "assignsHere") (EVar "e"))) (EVar "e") (EApp (EApp (EApp (EVar "kept") (EVar "st")) (EVar "False")) (EVar "e"))))
(DTypeSig false "kept" (TyFun (TyCon "Store") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "kept" ((PVar "st") (PVar "aside") (PVar "e")) (EApp (EApp (EVar "stored") (EVar "st")) (ERecordUpdate (EApp (EApp (EVar "summary") (EVar "st")) (EVar "e")) ((fa "heAside" (EVar "aside"))))))
(DTypeSig false "stored" (TyFun (TyCon "Store") (TyFun (TyCon "Held") (TyCon "CExpr"))))
(DFunDef false "stored" ((PVar "st") (PVar "h")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "size") (EUnOp "!" (EFieldAccess (EVar "st") "terms")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "terms")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "h")) (EUnOp "!" (EFieldAccess (EVar "st") "terms"))))) (DoExpr (EApp (EVar "heldVar") (EVar "k")))))
(DTypeSig false "heldVar" (TyFun (TyCon "Int") (TyCon "CExpr")))
(DFunDef false "heldVar" ((PVar "k")) (EApp (EApp (EVar "CVar") (ELit (LString "$held"))) (EApp (EApp (EVar "ALocal") (EUnOp "-" (ELit (LInt 1)))) (EVar "k"))))
(DTypeSig false "reheld" (TyFun (TyCon "Store") (TyFun (TyCon "Held") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "reheld" ((PVar "st") (PVar "h") (PVar "e")) (EIf (EFieldAccess (EVar "h") "heAside") (EApp (EApp (EApp (EVar "kept") (EVar "st")) (EVar "True")) (EVar "e")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "e"))))
(DTypeSig true "setAside" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "setAside" ((PVar "st") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EApp (EVar "asideOf") (EApp (EApp (EVar "stored") (EVar "st")) (ERecordUpdate (EVar "h") ((fa "heAside" (EVar "True")) (fa "heStepped" (EApp (EVar "Ref") (EVar "None"))) (fa "heTidied" (EApp (EVar "Ref") (EVar "None")))))))) (arm (PCon "None") () (EIf (EApp (EVar "assignsHere") (EVar "e")) (EVar "e") (EApp (EVar "asideOf") (EApp (EApp (EApp (EVar "kept") (EVar "st")) (EVar "True")) (EVar "e")))))))
(DTypeSig false "asideOf" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "asideOf" ((PVar "term")) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "asideOp")) (EVar "term")) (ELit (LString ""))) (EVar "noDeclLoc")))
(DTypeSig true "standsForLarge" (TyFun (TyCon "Store") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "standsForLarge" ((PVar "st") (PVar "least") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EBinOp ">=" (EFieldAccess (EVar "h") "heSize") (EVar "least"))) (arm (PCon "None") () (EBinOp ">=" (EApp (EVar "nodeCount") (EVar "e")) (EVar "least")))))
(DTypeSig false "assignsHere" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "assignsHere" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isAssigning") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isAssigning" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isAssigning" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EVar "assigns")) (EVar "stmts")))
(DFunDef false "isAssigning" (PWild) (EVar "False"))
(DTypeSig true "assigns" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "assigns" ((PCon "CSAssign" PWild PWild)) (EVar "True"))
(DFunDef false "assigns" (PWild) (EVar "False"))
(DTypeSig true "holdParts" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "holdParts" ((PVar "st") (PVar "e")) (EIf (EApp (EVar "not") (EApp (EVar "holds") (EVar "st"))) (EVar "e") (EIf (EVar "otherwise") (EMatch (EVar "e") (arm (PCon "CLam" (PVar "pats") (PVar "body")) () (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "body")))) (arm (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no")) () (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "yes"))) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "no")))) (arm (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")) () (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EApp (EApp (EMethodRef "map") (EApp (EVar "holdArm") (EVar "st"))) (EVar "arms"))) (EVar "tree"))) (arm (PCon "CBlock" (PVar "stmts")) () (EMatch (EApp (EVar "unsnoc") (EVar "stmts")) (arm (PCon "Some" (PTuple (PVar "lead") (PCon "CSExpr" (PVar "last")))) ((GBool (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "lead"))))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "hold") (EVar "st")) (EVar "last"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "kept"))) (EApp (EVar "CBlock") (EBinOp "++" (EVar "lead") (EListLit (EApp (EVar "CSExpr") (EVar "kept"))))) (EVar "e"))))) (arm PWild () (EVar "e")))) (arm PWild () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "holdArm" (TyFun (TyCon "Store") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "holdArm" ((PVar "st") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "body"))))
(DFunDef false "holdArm" (PWild (PVar "alt")) (EVar "alt"))
(DTypeSig true "holdAll" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "holdAll" ((PVar "st") (PVar "e")) (EIf (EApp (EVar "holds") (EVar "st")) (EApp (EApp (EVar "rewriteExpr") (EApp (EVar "holdParts") (EVar "st"))) (EVar "e")) (EVar "e")))
(DTypeSig false "summary" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Held"))))
(DFunDef false "summary" ((PVar "st") (PVar "e")) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "free") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "binds") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "nodes") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "allocs") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "hasIf") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "decides") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false true (PVar "note") (ELam ((PVar "scope")) (ELam (PWild) (ELam ((PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reads")) (EApp (EApp (EVar "addCounts") (EUnOp "!" (EVar "reads"))) (EFieldAccess (EVar "h") "heReads")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "free")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "free"))) (EApp (EApp (EVar "without") (EVar "scope")) (EFieldAccess (EVar "h") "heFree"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "binds")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "binds"))) (EFieldAccess (EVar "h") "heBinds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "nodes")) (EBinOp "+" (EUnOp "!" (EVar "nodes")) (EFieldAccess (EVar "h") "heSize")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "allocs")) (EBinOp "+" (EUnOp "!" (EVar "allocs")) (EFieldAccess (EVar "h") "heAllocs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "hasIf")) (EBinOp "||" (EUnOp "!" (EVar "hasIf")) (EFieldAccess (EVar "h") "heHasIf")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "decides")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "decides"))) (EFieldAccess (EVar "h") "heDecides")))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "binds")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindersAt") (EVar "node"))) (EUnOp "!" (EVar "binds"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "nodes")) (EBinOp "+" (EUnOp "!" (EVar "nodes")) (EApp (EApp (EVar "sizeAt") (EVar "st")) (EVar "node"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "allocs")) (EBinOp "+" (EUnOp "!" (EVar "allocs")) (EApp (EApp (EVar "allocates") (EFieldAccess (EVar "st") "ctors")) (EVar "node"))))) (DoExpr (EMatch (EVar "node") (arm (PCon "CIf" PWild PWild PWild) () (EApp (EApp (EVar "$setRef") (EVar "hasIf")) (EVar "True"))) (arm (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EApp (EApp (EVar "$setRef") (EVar "decides")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EUnOp "!" (EVar "decides"))))) (arm PWild () (ELit LUnit)))) (DoExpr (EMatch (EApp (EVar "readName") (EVar "node")) (arm (PCon "Some" (PVar "x")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reads")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EVar "reads")))))) (EUnOp "!" (EVar "reads"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$setRef") (EVar "free")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EUnOp "!" (EVar "free")))) (ELit LUnit))))) (arm (PCon "None") () (ELit LUnit))))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "note")) (EVar "omEmpty")) (ELit LUnit)) (EVar "e"))) (DoExpr (ERecordCreate "Held" ((fa "heText" (EApp (EVar "Ref") (EVar "e"))) (fa "heTextFree" (EApp (EVar "Ref") (EUnOp "!" (EVar "free")))) (fa "heLate" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "heBinds" (EUnOp "!" (EVar "binds"))) (fa "heReads" (EUnOp "!" (EVar "reads"))) (fa "heFree" (EUnOp "!" (EVar "free"))) (fa "heSize" (EUnOp "!" (EVar "nodes"))) (fa "heAllocs" (EUnOp "!" (EVar "allocs"))) (fa "heHasIf" (EUnOp "!" (EVar "hasIf"))) (fa "heDecides" (EUnOp "!" (EVar "decides"))) (fa "heAside" (EVar "False")) (fa "heStepped" (EApp (EVar "Ref") (EVar "None"))) (fa "heTidied" (EApp (EVar "Ref") (EVar "None"))))))))
(DTypeSig false "addCounts" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "addCounts" ((PVar "one") (PVar "two")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "one")) (EApp (EVar "omSize") (EVar "two"))) (EApp (EApp (EApp (EVar "foldWithKey") (EVar "addCount")) (EVar "two")) (EVar "one")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "foldWithKey") (EVar "addCount")) (EVar "one")) (EVar "two")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "addCount" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "addCount" ((PVar "m") (PVar "x") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (EVar "n") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "m"))))) (EVar "m")))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "joined" ((PVar "one") (PVar "two")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "one")) (EApp (EVar "omSize") (EVar "two"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "m")))) (EVar "two")) (EVar "one")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "m")))) (EVar "one")) (EVar "two")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "without" (TyFun (TyApp (TyCon "OrdMap") (TyVar "b")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "without" ((PVar "scope") (PVar "names")) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "m")) (EApp (EApp (EVar "omDelete") (EVar "x")) (EVar "m")) (EVar "m")))) (EVar "names")) (EVar "scope")))
(DTypeSig true "inlineMarker" (TyCon "String"))
(DFunDef false "inlineMarker" () (ELit (LString "$inl")))
(DTypeSig true "renamedStmt" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "renamedStmt" ((PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EApp (EDictApp "all") (ELam ((PVar "x")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (EVar "inlineMarker")) (EVar "x"))))) (EApp (EVar "patBinders") (EVar "pat"))))
(DFunDef false "renamedStmt" ((PCon "CSExpr" PWild)) (EVar "True"))
(DFunDef false "renamedStmt" ((PCon "CSAssign" PWild PWild)) (EVar "False"))
(DTypeSig true "readsBound" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool"))))))
(DFunDef false "readsBound" ((PVar "st") (PVar "bound") (PVar "pat") (PVar "rest")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "patBinders") (EVar "pat"))) (DoExpr (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "own")))))) (EApp (EApp (EVar "freeIn") (EVar "st")) (EApp (EVar "CBlock") (EVar "rest")))))))
(DData Private "Rope" () ((variant "NoStmts" (ConPos)) (variant "OneStmt" (ConPos (TyCon "CStmt"))) (variant "Joined" (ConPos (TyCon "Rope") (TyCon "Rope")))) ())
(DData Private "Flat" () ((variant "Flat" (ConNamed (field "flRope" (TyCon "Rope")) (field "flBound" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "flRenamed" (TyCon "Bool"))))) ())
(DTypeSig false "noFlat" (TyCon "Flat"))
(DFunDef false "noFlat" () (EApp (EApp (EApp (EVar "Flat") (EVar "NoStmts")) (EVar "omEmpty")) (EVar "True")))
(DTypeSig false "flatList" (TyFun (TyCon "Flat") (TyApp (TyCon "List") (TyCon "CStmt"))))
(DFunDef false "flatList" ((PVar "flat")) (ELetGroup ((lgb "go" (clause ((PCon "NoStmts") (PVar "rest")) (EVar "rest")) (clause ((PCon "OneStmt" (PVar "s")) (PVar "rest")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "go") (EVar "NoStmts")) (EVar "rest")))) (clause ((PCon "Joined" (PVar "one") (PVar "two")) (PVar "rest")) (EApp (EApp (EVar "go") (EVar "one")) (EApp (EApp (EVar "go") (EVar "two")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EFieldAccess (EDictApp "flat") "flRope")) (EListLit))))
(DTypeSig false "oneFlat" (TyFun (TyCon "CStmt") (TyCon "Flat")))
(DFunDef false "oneFlat" ((PVar "stmt")) (EApp (EApp (EApp (EVar "Flat") (EApp (EVar "OneStmt") (EVar "stmt"))) (EApp (EApp (EVar "omFromNames") (EApp (EVar "stmtBinders") (EVar "stmt"))) (EVar "omEmpty"))) (EApp (EVar "renamedStmt") (EVar "stmt"))))
(DTypeSig false "joinFlat" (TyFun (TyCon "Flat") (TyFun (TyCon "Flat") (TyCon "Flat"))))
(DFunDef false "joinFlat" ((PVar "one") (PVar "two")) (EApp (EApp (EApp (EVar "Flat") (EApp (EApp (EVar "Joined") (EFieldAccess (EVar "one") "flRope")) (EFieldAccess (EVar "two") "flRope"))) (EApp (EApp (EVar "joined") (EFieldAccess (EVar "one") "flBound")) (EFieldAccess (EVar "two") "flBound"))) (EBinOp "&&" (EFieldAccess (EVar "one") "flRenamed") (EFieldAccess (EVar "two") "flRenamed"))))
(DTypeSig false "flatStmts" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Flat"))))
(DFunDef false "flatStmts" ((PVar "st") (PVar "stmts")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PAs "stmt" (PCon "CSLet" (PCon "False") (PVar "pat") (PVar "rhs"))) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "joinFlat") (EVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "flatLet") (EVar "st")) (EVar "stmt")) (EVar "pat")) (EVar "rhs")) (EVar "rest")))) (EVar "rest"))) (clause ((PVar "acc") (PCons (PVar "stmt") (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "joinFlat") (EVar "acc")) (EApp (EVar "oneFlat") (EApp (EApp (EVar "expandedStmt") (EVar "st")) (EVar "stmt"))))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "noFlat")) (EVar "stmts"))))
(DTypeSig false "flatLet" (TyFun (TyCon "Store") (TyFun (TyCon "CStmt") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Flat")))))))
(DFunDef false "flatLet" ((PVar "st") (PVar "stmt") (PVar "pat") (PVar "rhs") (PVar "rest")) (EMatch (EApp (EApp (EVar "asideBlock") (EVar "st")) (EVar "rhs")) (arm (PCon "Some" (PTuple (PVar "lead") (PVar "last"))) () (EBlock (DoLet false false (PVar "flat") (EApp (EApp (EVar "flatStmts") (EVar "st")) (EVar "lead"))) (DoLet false false (PVar "value") (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "last"))) (DoExpr (EIf (EBinOp "&&" (EFieldAccess (EDictApp "flat") "flRenamed") (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "readsBound") (EVar "st")) (EFieldAccess (EDictApp "flat") "flBound")) (EVar "pat")) (EVar "rest")))) (EApp (EApp (EVar "joinFlat") (EDictApp "flat")) (EApp (EVar "oneFlat") (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "value")))) (EApp (EVar "oneFlat") (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EApp (EVar "CBlock") (EBinOp "++" (EApp (EVar "flatList") (EDictApp "flat")) (EListLit (EApp (EVar "CSExpr") (EVar "value"))))))))))) (arm (PCon "None") () (EApp (EVar "oneFlat") (EApp (EApp (EVar "expandedStmt") (EVar "st")) (EVar "stmt"))))))
(DTypeSig false "asideBlock" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr"))))))
(DFunDef false "asideBlock" ((PVar "st") (PVar "rhs")) (EMatch (EApp (EApp (EMethodRef "map") (EApp (EVar "bodyOf") (EVar "st"))) (EApp (EApp (EVar "asideAt") (EVar "st")) (EVar "rhs"))) (arm (PCon "Some" (PCon "CBlock" (PVar "stmts"))) () (EMatch (EApp (EVar "unsnoc") (EVar "stmts")) (arm (PCon "Some" (PTuple (PVar "lead") (PCon "CSExpr" (PVar "last")))) ((GBool (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "lead"))))) (EApp (EVar "Some") (ETuple (EVar "lead") (EVar "last")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "expandedStmt" (TyFun (TyCon "Store") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "expandedStmt" ((PVar "st") (PCon "CSLet" (PVar "again") (PVar "pat") (PVar "rhs"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "again")) (EVar "pat")) (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "rhs"))))
(DFunDef false "expandedStmt" ((PVar "st") (PCon "CSAssign" (PVar "x") (PVar "rhs"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "rhs"))))
(DFunDef false "expandedStmt" ((PVar "st") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "expanded") (EVar "st")) (EVar "e"))))
(DTypeSig true "readCount" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "readCount" ((PVar "st") (PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EBinOp "+" (EVar "n") (EApp (EApp (EApp (EVar "readsAt") (EVar "st")) (EVar "x")) (EVar "node"))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "readsAt" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "readsAt" ((PVar "st") (PVar "x") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "touches") (EListLit (EVar "x"))) (EVar "node")) (ELit (LInt 1)) (ELit (LInt 0))))))
(DTypeSig true "readsName" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Bool"))))
(DFunDef false "readsName" ((PVar "x") (PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))
(DTypeSig true "readsKeyOf" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyCon "Held") (TyCon "Bool"))))
(DFunDef false "readsKeyOf" ((PVar "keyed") (PVar "h")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "keyed")) (EApp (EVar "omSize") (EFieldAccess (EVar "h") "heReads"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))) (EApp (EVar "omKeys") (EVar "keyed"))) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "keyed")))) (EApp (EVar "omKeys") (EFieldAccess (EVar "h") "heReads"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "mentions" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mentions" (PWild (PList) PWild) (EVar "False"))
(DFunDef false "mentions" ((PVar "st") (PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EApp (EVar "mentionsAt") (EVar "st")) (EVar "names")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "mentionsAt" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mentionsAt" ((PVar "st") (PVar "names") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EVar "readsName") (EVar "x")) (EVar "h")))) (EVar "names"))) (arm (PCon "None") () (EApp (EApp (EVar "touches") (EVar "names")) (EVar "node")))))
(DTypeSig true "touches" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "touches" ((PVar "names") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CMethod" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CDict" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "touches" (PWild PWild) (EVar "False"))
(DTypeSig true "assignsTo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "assignsTo" ((PVar "names") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "assignsTo" (PWild PWild) (EVar "False"))
(DTypeSig true "decidesOn" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "decidesOn" ((PVar "st") (PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EBinOp "||" (EVar "acc") (EApp (EApp (EApp (EVar "decidesAt") (EVar "st")) (EVar "x")) (EVar "node"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "decidesAt" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "decidesAt" (PWild (PVar "x") (PCon "CDecision" (PCon "CVar" (PVar "y") PWild) PWild PWild)) (EBinOp "==" (EVar "x") (EVar "y")))
(DFunDef false "decidesAt" ((PVar "st") (PVar "x") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heDecides"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "decidedIn" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "decidedIn" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EMatch (EVar "node") (arm (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "joined") (EVar "acc")) (EFieldAccess (EVar "h") "heDecides"))) (arm (PCon "None") () (EVar "acc"))))))) (EVar "omEmpty")) (EVar "e")))
(DTypeSig true "freeIn" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeIn" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (ELam ((PVar "scope") (PVar "acc") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EApp (EVar "omKeys") (EApp (EApp (EVar "without") (EVar "scope")) (EFieldAccess (EVar "h") "heFree"))) (EVar "acc"))) (arm (PCon "None") () (EMatch (EApp (EVar "readName") (EVar "node")) (arm (PCon "Some" (PVar "x")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EBinOp "::" (EVar "x") (EVar "acc"))) (arm PWild () (EVar "acc"))))))) (EVar "omEmpty")) (EListLit)) (EVar "e")))
(DTypeSig true "sizeOf" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "sizeOf" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EBinOp "+" (EVar "n") (EApp (EApp (EVar "sizeAt") (EVar "st")) (EVar "node"))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "sizeAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "sizeAt" ((PVar "st") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EFieldAccess (EVar "h") "heSize")) (arm (PCon "None") () (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "asideAt") (EVar "st")) (EVar "node"))) (ELit (LInt 0)) (ELit (LInt 1))))))
(DTypeSig true "allocations" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "allocations" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "+" (EVar "n") (EFieldAccess (EVar "h") "heAllocs"))) (arm (PCon "None") () (EBinOp "+" (EVar "n") (EApp (EApp (EVar "allocates") (EFieldAccess (EVar "st") "ctors")) (EVar "node"))))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "allocates" (TyFun (TyApp (TyCon "Option") (TyCon "ConstructorFacts")) (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "allocates" (PWild (PCon "CLam" PWild PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" (PWild (PCon "CTuple" PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" (PWild (PCon "CRecord" PWild PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" ((PCon "Some" (PVar "ctors")) (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (EIf (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "args")))) (ELit (LInt 1)) (ELit (LInt 0))))
(DFunDef false "allocates" (PWild PWild) (ELit (LInt 0)))
(DTypeSig true "hasIf" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "hasIf" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "hasIfAt") (EVar "st")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "hasIfAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "hasIfAt" (PWild (PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "hasIfAt" ((PVar "st") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EFieldAccess (EVar "h") "heHasIf")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "rewriteInto" (TyFun (TyCon "Store") (TyFun (TyFun (TyCon "Held") (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "rewriteInto" ((PVar "st") (PVar "enters") (PVar "f") (PVar "scope0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PVar "e")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "at")) (EVar "scope")) (EVar "e")))) (lgb "at" (clause ((PVar "scope") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EIf (EApp (EVar "enters") (EVar "h")) (EApp (EApp (EApp (EVar "reheld") (EVar "st")) (EVar "h")) (EApp (EApp (EVar "go") (EVar "scope")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h")))) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "f") (EVar "scope")) (EVar "e"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "e0"))))
(DTypeSig true "renameInto" (TyFun (TyCon "Store") (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Held") (TyApp (TyCon "OrdMap") (TyCon "CExpr")))) (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "renameInto" ((PVar "st") (PVar "taken") (PVar "f") (PVar "scope0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PVar "e")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "at")) (EVar "scope")) (EVar "e")))) (lgb "at" (clause ((PVar "scope") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "taken") (EVar "scope")) (EVar "h"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "atoms")) (ELit (LInt 0))) (EVar "e") (EIf (EApp (EApp (EDictApp "all") (EApp (EApp (EVar "takenLate") (EVar "st")) (EVar "h"))) (EApp (EVar "entries") (EVar "atoms"))) (EApp (EApp (EApp (EApp (EVar "renamedLate") (EVar "st")) (EVar "e")) (EVar "h")) (EVar "atoms")) (EApp (EApp (EApp (EVar "reheld") (EVar "st")) (EVar "h")) (EApp (EApp (EVar "go") (EVar "scope")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h"))))))))) (arm (PCon "None") () (EApp (EApp (EVar "f") (EVar "scope")) (EVar "e"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "e0"))))
(DTypeSig false "takenLate" (TyFun (TyCon "Store") (TyFun (TyCon "Held") (TyFun (TyTuple (TyCon "String") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "takenLate" ((PVar "st") (PVar "h") (PTuple (PVar "y") (PVar "atom"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "y")) (EFieldAccess (EVar "h") "heBinds"))) (EMatch (EVar "atom") (arm (PCon "CVar" (PVar "z") (PCon "ALocal" (PVar "frame") PWild)) ((GBool (EBinOp "<" (EVar "frame") (ELit (LInt 0))))) (EVar "False")) (arm (PCon "CVar" (PVar "z") PWild) () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "z")) (EFieldAccess (EVar "h") "heBinds"))) (EApp (EVar "not") (EApp (EFieldAccess (EVar "st") "fixed") (EVar "z")))) (EApp (EVar "not") (EApp (EApp (EVar "isCtor") (EVar "st")) (EVar "z"))))) (arm (PCon "CLit" PWild) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "isCtor" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCtor" ((PVar "st") (PVar "x")) (EMatch (EFieldAccess (EVar "st") "ctors") (arm (PCon "Some" (PVar "ctors")) () (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "x")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "renamedLate" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyFun (TyCon "Held") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyCon "CExpr"))))))
(DFunDef false "renamedLate" ((PVar "st") (PVar "e") (PVar "h") (PVar "atoms")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "size") (EUnOp "!" (EFieldAccess (EVar "st") "terms")))) (DoLet false false (PVar "self") (EApp (EVar "heldVar") (EVar "k"))) (DoLet false true (PVar "same") (ELam ((PVar "memo")) (EMatch (EUnOp "!" (EVar "memo")) (arm (PCon "Some" (PVar "out")) ((GBool (EApp (EApp (EVar "sameHeld") (EVar "e")) (EVar "out")))) (EApp (EVar "Ref") (EApp (EVar "Some") (EVar "self")))) (arm PWild () (EApp (EVar "Ref") (EVar "None")))))) (DoLet false false (PVar "late") (EApp (EApp (EVar "omMapValues") (EApp (EVar "atomAfter") (EVar "atoms"))) (EUnOp "!" (EFieldAccess (EVar "h") "heLate")))) (DoLet false false (PVar "fresh") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "y") PWild)) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "y")) (EUnOp "!" (EFieldAccess (EVar "h") "heTextFree"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "y")) (EVar "late")))))) (EApp (EVar "entries") (EVar "atoms")))) (DoLet false false (PVar "counts") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "y") (PVar "atom"))) (ETuple (EVar "atom") (EApp (EApp (EVar "readsOf") (EVar "y")) (EVar "h"))))) (EApp (EVar "entries") (EVar "atoms")))) (DoLet false false (PVar "decided") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "y") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "y")) (EFieldAccess (EVar "h") "heDecides")))) (EApp (EVar "entries") (EVar "atoms")))) (DoLet false false (PVar "named") (ERecordUpdate (EVar "h") ((fa "heText" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "h") "heText")))) (fa "heTextFree" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "h") "heTextFree")))) (fa "heLate" (EApp (EVar "Ref") (EApp (EApp (EVar "omFromPairs") (EVar "fresh")) (EVar "late")))) (fa "heReads" (EApp (EApp (EApp (EMethodRef "fold") (EVar "addAtom")) (EApp (EApp (EVar "without") (EVar "atoms")) (EFieldAccess (EVar "h") "heReads"))) (EVar "counts"))) (fa "heFree" (EApp (EApp (EApp (EMethodRef "fold") (EVar "bindAtom")) (EApp (EApp (EVar "without") (EVar "atoms")) (EFieldAccess (EVar "h") "heFree"))) (EApp (EVar "entries") (EVar "atoms")))) (fa "heDecides" (EApp (EApp (EApp (EMethodRef "fold") (EVar "bindAtom")) (EApp (EApp (EVar "without") (EVar "atoms")) (EFieldAccess (EVar "h") "heDecides"))) (EVar "decided"))) (fa "heStepped" (EApp (EVar "same") (EFieldAccess (EVar "h") "heStepped"))) (fa "heTidied" (EApp (EVar "same") (EFieldAccess (EVar "h") "heTidied")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "terms")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "named")) (EUnOp "!" (EFieldAccess (EVar "st") "terms"))))) (DoExpr (EVar "self"))))
(DTypeSig false "atomAfter" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "atomAfter" ((PVar "atoms") (PAs "e" (PCon "CVar" (PVar "x") PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "atoms"))))
(DFunDef false "atomAfter" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "readsOf" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Int"))))
(DFunDef false "readsOf" ((PVar "x") (PVar "h")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "h") "heReads"))))
(DTypeSig false "addAtom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyTuple (TyCon "CExpr") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "addAtom" ((PVar "reads") (PTuple (PCon "CVar" (PVar "z") PWild) (PVar "n"))) (EApp (EApp (EApp (EVar "addCount") (EVar "reads")) (EVar "z")) (EVar "n")))
(DFunDef false "addAtom" ((PVar "reads") PWild) (EVar "reads"))
(DTypeSig false "bindAtom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "CExpr")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindAtom" ((PVar "names") (PTuple PWild (PCon "CVar" (PVar "z") PWild))) (EApp (EApp (EApp (EVar "omInsert") (EVar "z")) (ELit LUnit)) (EVar "names")))
(DFunDef false "bindAtom" ((PVar "names") PWild) (EVar "names"))
(DTypeSig true "bodyOf" (TyFun (TyCon "Store") (TyFun (TyCon "Held") (TyCon "CExpr"))))
(DFunDef false "bodyOf" ((PVar "st") (PVar "h")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "h") "heLate"))) (ELit (LInt 0))) (EUnOp "!" (EFieldAccess (EVar "h") "heText")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "lateAt") (EVar "st")) (EUnOp "!" (EFieldAccess (EVar "h") "heLate")))) (EUnOp "!" (EFieldAccess (EVar "h") "heText")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "h") "heText")) (EVar "out"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "h") "heTextFree")) (EFieldAccess (EVar "h") "heFree"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "h") "heLate")) (EVar "omEmpty"))) (DoExpr (EVar "out"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "lateAt" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "lateAt" ((PVar "st") (PVar "late") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EMatch (EApp (EApp (EVar "freeKeys") (EVar "late")) (EVar "h")) (arm (PList) () (EVar "e")) (arm (PVar "atoms") () (EApp (EApp (EApp (EApp (EVar "renamedLate") (EVar "st")) (EVar "e")) (EVar "h")) (EApp (EApp (EVar "omFromPairs") (EVar "atoms")) (EVar "omEmpty")))))) (arm (PCon "None") () (EMatch (EVar "e") (arm (PCon "CVar" (PVar "x") PWild) () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "late")))) (arm PWild () (EVar "e"))))))
(DTypeSig true "freeKeys" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyCon "Held") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "freeKeys" ((PVar "keyed") (PVar "h")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "keyed")) (EApp (EVar "omSize") (EFieldAccess (EVar "h") "heFree"))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "x") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heFree")))) (EApp (EVar "entries") (EVar "keyed"))) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "x")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (ETuple (EVar "x") (EVar "v")))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "keyed"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "h") "heFree"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "readsFree" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Bool"))))
(DFunDef false "readsFree" ((PVar "x") (PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heFree")))
(DTypeSig true "walkHeld" (TyFun (TyCon "Store") (TyFun (TyFun (TyCon "Held") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr")))) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "walkHeld" ((PVar "st") (PVar "memo") (PVar "walk") (PVar "changes") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EBlock (DoLet false false (PVar "kept") (EApp (EVar "memo") (EVar "h"))) (DoLet false false (PVar "out") (EMatch (EUnOp "!" (EVar "kept")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "own") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "walked") (EApp (EApp (EVar "walk") (EVar "own")) (EApp (EApp (EVar "bodyOf") (EVar "st")) (EVar "h")))) (DoLet false false (PVar "result") (EIf (EBinOp "==" (EUnOp "!" (EVar "own")) (ELit (LInt 0))) (EVar "e") (EApp (EApp (EApp (EVar "reheld") (EVar "st")) (EVar "h")) (EApp (EApp (EVar "holdAll") (EVar "st")) (EVar "walked"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EApp (EVar "Some") (EVar "result")))) (DoExpr (EVar "result")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "sameHeld") (EVar "e")) (EVar "out"))) (EApp (EApp (EVar "$setRef") (EVar "changes")) (EBinOp "+" (EUnOp "!" (EVar "changes")) (ELit (LInt 1)))) (ELit LUnit))) (DoExpr (EVar "out"))))))
(DTypeSig false "sameHeld" (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "sameHeld" ((PCon "CVar" PWild (PCon "ALocal" (PVar "f1") (PVar "k1"))) (PCon "CVar" PWild (PCon "ALocal" (PVar "f2") (PVar "k2")))) (EBinOp "&&" (EBinOp "==" (EVar "f1") (EVar "f2")) (EBinOp "==" (EVar "k1") (EVar "k2"))))
(DFunDef false "sameHeld" (PWild PWild) (EVar "False"))
