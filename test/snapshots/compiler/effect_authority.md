# META
source_lines=1076
stages=DESUGAR,MARK
# SOURCE
-- Authority terms: the parameter of an effect atom as inference sees it. A
-- term is a concrete element of the label's domain, a scoped authority
-- variable, or a join of terms. A join's constants are kept as the domain's
-- antichain (`dantichain`), so a join of two Prefix patterns is the set of
-- both, never their common prefix; its variables stay symbolic.
-- Coverage is decided only where it is provable now: a variable covers itself
-- and is covered by top, a join is covered when every operand is and covers
-- when any operand does, and a Product tuple is compared axis by axis.
-- Anything else is not proven, never assumed.

import types.effect_domain.{
  Param(..), dsub, drender, isSubTop, subTopOf, extendParam, appendParam,
  extendClosedParam, unspelledParam, dantichain, dresidue, dsubAny, djoinN,
  setCardCap, productNorm, renderAxisVal, domainKey, orderKey, primaryTexts,
  retagParam, joinsInAnyGrouping, patternKeepsSuffix, patternCloseParam
}
import support.util.{
  joinWith, reverseL, listLen, anyList, allList, dedupBy, filterList,
  lookupAssoc
}
import string.{trimLeft}
import map as M
import map.{Map}

-- `AProduct` is one element of a Product domain whose axes are terms rather
-- than values: every axis of the label's schema, in declaration order, each a
-- term of that axis's own domain. A signature writes one when an argument
-- names an axis (`<Http Host=host Method=method>`); once no axis holds a
-- variable it is an ordinary Product constant (`authNorm`).
public export data Authority =
  | AConst Param
  | AVar (Ref Authvar)
  | AJoin (List Authority)
  | AProduct (List (String, Authority))

-- id, inference level, the domain's top, whether the variable ranges over
-- the domain's patterns only (a binder written `@L*` or `Authority L*`), and
-- the source binder when the variable came from a written signature.
-- Identity belongs to the cell and survives linking, as an effect variable's
-- does, and so does the domain: a linked variable still has its label's
-- declared schema, never the axes of the constant it was linked to.
-- A link's last field is its target in canonical form when the target holds no
-- variable, so no later solution can change that form (`closedNorm`).
public export data Authvar =
  | AUnbound Int Int Param Bool (Option AuthBinder)
  | ALink Int Param Authority (Option Authority)

-- A binder as its declaration writes it: its name, and the domain written after
-- its type (` @Store*`), empty where none is.  Both are for printing; the
-- variable's own domain and range decide what it admits.
-- [abBound] is the bound the declaration writes on the binder,
-- `(p : String @FileRead "cfg/*")`, in canonical form with no variable.  It
-- is what the declaration's body may assume of the variable (`authSubN`), so
-- only a declaration's own variable has one: a use's copy has none
-- (`withoutBound`), and the scheme's residual holds the use to the bound.
public export data AuthBinder = AuthBinder {
  abName : String,
  abDomain : String,
  abBound : Option Authority,
}

-- A binder that writes no domain of its own.
export
plainBinder : String -> AuthBinder
plainBinder n = AuthBinder { abName = n, abDomain = "", abBound = None }

-- [b] as a use's copy of the variable carries it.
export
withoutBound : AuthBinder -> AuthBinder
withoutBound b = { b | abBound = None }

export
authvarId : Ref Authvar -> Int
authvarId cell = match !cell
  AUnbound id _ _ _ _ => id
  ALink id _ _ _ => id

-- ── closed variables ──────────────────────────────────────────────────────
-- A variable whose scope has ended is CLOSED: a type variable, row or authority a
-- scheme quantifies, once its binding generalized, and an authority a pattern opened,
-- once its arm ended.  Nothing outside the scope can name it, so no older variable is
-- bound to a term that holds one, whichever goal, join or read makes the equation and
-- however late (HM-CORE-SEMANTICS §4).  Its level says so: `closedLevel` of the level its
-- scope had, above every level of an open scope.  A variable at least as deep as that
-- scope was made inside it and may hold it.
closedLevels : Int
closedLevels = 1000000000

export
closedLevel : Int -> Int
closedLevel owner = closedLevels + owner

export
isClosedLevel : Int -> Bool
isClosedLevel level = level >= closedLevels

-- The level the scope of a variable at [level] has, or had if it is closed.
export
scopeLevel : Int -> Int
scopeLevel level = if isClosedLevel level then level - closedLevels else level

export
authvarLevel : Ref Authvar -> Int
authvarLevel cell = match !cell
  AUnbound _ level _ _ _ => level
  ALink _ _ a _ => authLevelOf a

authLevelOf : Authority -> Int
authLevelOf (AVar cell) = authvarLevel cell
authLevelOf (AJoin ms) = fold (acc m => max acc (authLevelOf m)) 0 ms
authLevelOf (AProduct axes) =
  fold (acc a => max acc (authLevelOf (snd a))) 0 axes
authLevelOf (AConst _) = 0

export
authvarDomain : Ref Authvar -> Param
authvarDomain cell = match !cell
  AUnbound _ _ top _ _ => top
  ALink _ top _ _ => top

export
authvarBinder : Ref Authvar -> Option AuthBinder
authvarBinder cell = match !cell
  AUnbound _ _ _ _ binder => binder
  ALink _ _ _ _ => None

export
authvarName : Ref Authvar -> Option String
authvarName cell = map (b => b.abName) (authvarBinder cell)

-- The bound a declaration writes on the binder [cell] is, if it writes one.
export
authvarBound : Ref Authvar -> Option Authority
authvarBound cell = do
  b <- authvarBinder cell
  b.abBound

-- Whether the bound [cell] carries lies within [upper] as a value's does, in
-- the path order too where [upper] holds text: a value qualified by the binder
-- is then within [upper] already.
export
boundWithin : Ref Authvar -> Authority -> Bool
boundWithin cell upper = match authvarBound cell
  Some bound => authHolds bound upper
  None => False

-- [cell], a declaration's own binder, with the bound it writes.
export
boundAuthvar : Ref Authvar -> Authority -> Unit
boundAuthvar cell bound = match !cell
  AUnbound id level top pat (Some b) =>
    let bounded = { b | abBound = Some (authNorm bound) }
    cell := AUnbound id level top pat (Some bounded)
  AUnbound _ _ _ _ None | ALink _ _ _ _ => ()

-- [cell] with no bound, as a variable inference may solve has none.
export
unboundAuthvar : Ref Authvar -> Unit
unboundAuthvar cell = match !cell
  AUnbound id level top pat (Some b) =>
    cell := AUnbound id level top pat (Some (withoutBound b))
  AUnbound _ _ _ _ None | ALink _ _ _ _ => ()

-- Whether an unbound variable ranges over its domain's patterns only. A
-- linked cell is no longer a variable; its target answers for it.
export
authvarIsPattern : Ref Authvar -> Bool
authvarIsPattern cell = match !cell
  AUnbound _ _ _ pat _ => pat
  ALink _ _ target _ => authIsPattern target

-- Narrow a flexible variable to its domain's patterns: it now stands for
-- what a pattern-ranging variable it was equated with stands for. Only a
-- flexible variable may be narrowed, since a rigid one is a caller's choice.
export
markAuthvarPattern : Ref Authvar -> Unit
markAuthvarPattern cell = match !cell
  AUnbound id level top _ name => cell := AUnbound id level top True name
  ALink _ _ _ _ => ()

-- Every solution goes through here, so a pattern-ranging variable never
-- links outside its range: the term is closed to the least pattern above it
-- (`authPatternClose`), which leaves a term already in the range unchanged.
-- A caller that must refuse a term outside the range (an index equality with
-- an exact element) decides that before linking.
-- Nor does a variable link outside its domain or its order (`authInOrder`).
-- A caller that must refuse a term of another order (an index equality)
-- decides that before linking, as it does for the range.  A variable with no
-- domain reads every term as it stands.
export
linkAuthvar : Ref Authvar -> Authority -> Unit
linkAuthvar cell a =
  let top = authvarDomain cell
  let own = match top
    PUnit => a
    _ => authInOrder top a
  let target = if authvarIsPattern cell then patternAbove top own else own
  cell := ALink (authvarId cell) top target (closedNorm target)

-- Links [cell] to a term it was equated with and cannot be: the equation is reported, and
-- the variable stands for what the program wrote, so that no solution of its own range
-- is reported after it.
export
linkRefusedAuthvar : Ref Authvar -> Authority -> Unit
linkRefusedAuthvar cell a =
  cell := ALink (authvarId cell) (authvarDomain cell) a (closedNorm a)

-- The least pattern above [own] in every order a value of it is read in.  A
-- text with a `..` lies within the pattern it begins as text and not as a
-- path (`pathReadingUnmet`), so the least pattern that holds it in both is
-- the domain's top.  A path's own closure is kept whether or not it holds the
-- path, which is the refusal that names the `..` (`pathRefusalText`).
patternAbove : Param -> Authority -> Authority
patternAbove top own =
  let closed = authPatternClose own
  match pathReadingUnmet (authNorm own) (authNorm closed)
    Some _ => authTop top
    None => closed

-- Whether [top] is the top of a Prefix domain, whose elements compare in one
-- of three orders (`orderKey`).
hasOrder : Param -> Bool
hasOrder (PPrefix _ | PPath _ | PProgram _) = True
hasOrder (PUnit | PSet _ | PProduct _) = False

-- [a] as what a variable of the domain [top] stands for (EFFECTS-SEMANTICS
-- §4.1).  One pattern admits different strings in each order, so a path or a
-- program authority says nothing in a domain that compares another way: the
-- least solution above one there is that domain's top.  A text authority is
-- read in a path or a program domain's own order (`retagParam`), since a
-- string enters a text bound only when it lies within it as a path too
-- (`pathReading`, compiler/types/tc_unify_authority.mdk).  A variable of another order
-- is the top, a text variable included: what it comes to stand for is not
-- known here, and a term that held it would change its order when it is
-- solved, so one cell could be read in two orders.  Every link's target is
-- therefore of its cell's order.
-- A term of another domain (a Set's element at a Prefix label, a Product's
-- tuple at another schema) is no element of this one either, and one authority
-- has one domain: it too is read as the top, whether a constant, a tuple or
-- a variable.  Every link's target is therefore of its cell's domain.
export
authInOrder : Param -> Authority -> Authority
authInOrder top a = match authNorm a
  AConst p => AConst (constInOrder top p)
  AVar v => if foreignVar top v then authTop top else AVar v
  AJoin ms => authJoinAll (map (authInOrder top) ms)
  other@(AProduct _) =>
    if domainsApart top (authDomainTop other) then authTop top else other

constInOrder : Param -> Param -> Param
constInOrder top p
  | domainsApart top p = subTopOf top
  | not (hasOrder p) || orderKey p == orderKey top = p
  | isSubTop p || orderKey p /= "" = subTopOf top
  | otherwise = retagParam top p

foreignVar : Param -> Ref Authvar -> Bool
foreignVar top v =
  let own = authvarDomain v
  domainsApart top own || hasOrder own && orderKey own /= orderKey top

-- Whether [p] and [q] are of two domains: a Prefix, a Set, or a Product of
-- one schema.  The empty authority and a variable with no domain have none,
-- on an axis of a tuple as at the top.
export
domainsApart : Param -> Param -> Bool
domainsApart PUnit _ = False
domainsApart _ PUnit = False
domainsApart (PProduct xs) (PProduct ys) = axesApart xs ys
domainsApart p q = domainKey p /= domainKey q

axesApart : List (String, Param) -> List (String, Param) -> Bool
axesApart [] [] = False
axesApart ((a, p) :: xs) ((b, q) :: ys) =
  a /= b || domainsApart p q || axesApart xs ys
axesApart _ _ = True

-- The open text variables of [a], where [top] is a path or a program domain:
-- a variable of that domain reads each as its top (`authInOrder`), and what
-- the text comes to stand for is then not kept.
export
authOpenTextVars : Param -> Authority -> List (Ref Authvar)
authOpenTextVars top a =
  if orderKey top == "" then
    []
  else
    filterList (v => textOrder (authvarDomain v)) (authVars (authNorm a))

textOrder : Param -> Bool
textOrder top = hasOrder top && orderKey top == ""

-- The text variables of [a] that were not known when a path or a program
-- variable of [top]'s domain was solved from it: those still open, and those
-- nothing bounded, which a solve gives the empty authority once every class
-- is solved (`bottomUnbounded`, compiler/types/effect_solver.mdk).  Read
-- through the links, since the canonical form of the second kind is empty.
export
authUnknownTextVars : Param -> Authority -> List (Ref Authvar)
authUnknownTextVars top a = if orderKey top == "" then [] else unknownText a

unknownText : Authority -> List (Ref Authvar)
unknownText (AVar cell) = match !cell
  AUnbound _ _ own _ _ => if textOrder own then [cell] else []
  ALink _ own (AJoin []) _ => if textOrder own then [cell] else []
  ALink _ _ target _ => unknownText target
unknownText (AJoin ms) = flatMap unknownText ms
unknownText (AProduct axes) = flatMap (ax => unknownText (snd ax)) axes
unknownText (AConst _) = []

-- The order [a] is compared in, when its domain has one: a variable's
-- domain's, or its first constant's.
export
authOrder : Authority -> Option String
authOrder a =
  let top = authDomainTop (authNorm a)
  if hasOrder top then Some (orderKey top) else None

-- The least term of the pattern range above [a] (the closure π of
-- EFFECTS-SEMANTICS §4.1): each constant closed to the least pattern that
-- holds it (`patternCloseParam`),
-- a Product on its primary axis, a pattern-ranging variable kept, and any
-- other variable the domain's top, since what it stands for may be an exact
-- element.
export
authPatternClose : Authority -> Authority
authPatternClose a = mapConstants patternCloseParam (_ => True) a

-- Whether [a] lies in the pattern range: every constant a pattern (a fixed
-- point of `extendParam`, on a Product's primary axis) and every variable
-- pattern-ranging.
export
authIsPattern : Authority -> Bool
authIsPattern a = match authNorm a
  AConst p => isPatternParam p
  AVar cell => authvarIsPattern cell
  AJoin ms => allList authIsPattern ms
  AProduct ((_, t) :: _) => authIsPattern t
  AProduct [] => True

export
isPatternParam : Param -> Bool
isPatternParam p = dsub (extendParam p) p

export
authTop : Param -> Authority
authTop top = AConst (subTopOf top)

-- The authority of a value once an unknown suffix is appended: each constant
-- extends through its domain to the pattern it begins.  A variable extends to
-- its domain's top: what it stands for is not known here, and an exact
-- element has no extension inside itself, so no narrower bound is sound. A
-- pattern-ranging variable is the exception: whatever it stands for is a
-- pattern, which admits every extension of a value within it, so it extends
-- to itself.
export
authExtend : Authority -> Authority
authExtend a = mapConstants extendParam (_ => True) a

-- `authExtend` where the suffix may be empty or begin with a `/`
-- (`extendClosedParam`).
export
authExtendClosed : Authority -> Authority
authExtendClosed a = mapConstants extendClosedParam (_ => True) a

-- [a] as what a value read through it begins, whichever spelling of its
-- elements the value is (`unspelledParam`).  A variable stands for an element
-- not known here, a pattern-ranging one for a pattern whose directory the
-- value may be, so each is its domain's top.
export
authUnspelled : Authority -> Authority
authUnspelled a =
  mapTerms unspelledParam (cell => authTop (authvarDomain cell)) a

-- Whether the authority [joined], one of whose terms is [part], covers an exact
-- element of [part] with a pattern that does not hold what that element
-- begins: the directory `"a"` under `"a/*"`.  The join no longer says which
-- spelling the value has, so a text appended to it is read as to a value with
-- none (`authUnspelled`).
export
authCoversSpelling : Authority -> Authority -> Bool
authCoversSpelling part joined = coversSpelling (constantsIn part) joined

-- The same of the exact elements of [a] once [text] is appended to each:
-- `"a"` beside `"a/b/*"` is not under it, and `"a/b"` is.
export
authAppendCovers : String -> Authority -> Bool
authAppendCovers text a =
  coversSpelling
    (map
      (appendParam text)
      (filterList (p => not (isPatternParam p)) (constantsIn a)))
    (authAppendSeen text a)

-- The same of the elements of [a] once each is read in the order of [top]:
-- as text `"a"` is not within `"a/*"`, and as a path it is.
export
authRetagCovers : Param -> Authority -> Bool
authRetagCovers top a =
  coversSpelling (map (retagParam top) (constantsIn a)) (authRetag top a)

coversSpelling : List Param -> Authority -> Bool
coversSpelling elements joined =
  let held = filterList isPatternParam (constantsIn joined)
  anyList
    (c =>
      not (isPatternParam c)
        && anyList (j => dsub c j && not (dsub (extendParam c) j)) held)
    elements

-- The constants written in [a], beside whatever else it holds; a normal form's
-- join holds no join.
constantsIn : Authority -> List Param
constantsIn a = match authNorm a
  AConst p => [p]
  AJoin ms => constantsOf ms
  AVar _ => []
  AProduct _ => []

-- [a] with each pattern of it that does not keep [suffix] widened to its
-- domain's top.  An exact element, and a variable that ranges over values,
-- is left as it is.
export
authHoldSuffix : String -> Authority -> Authority
authHoldSuffix suffix a =
  mapTerms
    (p => if isPatternParam p then appendParam suffix p else p)
    (cell =>
      if authvarIsPattern cell
        && not (patternKeepsSuffix (authvarDomain cell) suffix) then
        authTop (authvarDomain cell)
      else
        AVar cell)
    a

-- [a] with [text], which its value is seen to hold next, appended to each
-- exact element.  A pattern is left as it is: whether it keeps the text is
-- judged on the whole value (`authHoldSuffix`).
export
authAppendSeen : String -> Authority -> Authority
authAppendSeen text a =
  mapConstants
    (p => if isPatternParam p then p else appendParam text p)
    (_ => True)
    a

-- A Product tuple extends on its primary axis only, as a constant does
-- (`extendParam`).  [keeps] is whether a pattern-ranging variable still holds
-- the extended value; a variable that ranges over values does not.
mapConstants : (Param -> Param) ->
  (Ref Authvar -> Bool) ->
  Authority ->
  Authority
mapConstants f keeps a =
  mapTerms
    f
    (cell =>
      if authvarIsPattern cell && keeps cell then
        AVar cell
      else
        authTop (authvarDomain cell))
    a

mapTerms : (Param -> Param) ->
  (Ref Authvar -> Authority) ->
  Authority ->
  Authority
mapTerms f onVar a = go a
  where
    go term = match authNorm term
      AConst p => AConst (f p)
      AJoin ms => authJoinAll (map go ms)
      AProduct ((name, t) :: rest) => authNorm (AProduct ((name, go t) :: rest))
      AVar cell => onVar cell
      v => v

-- The domain's top for a term: from a constant's shape, or a variable's
-- declared domain. An empty join (the empty authority, a variable's least
-- solution when nothing bounds it below) has no domain of its own.
export
authDomainTop : Authority -> Param
authDomainTop (AConst p) = subTopOf p
authDomainTop (AVar cell) = authvarDomain cell
authDomainTop (AProduct axes) =
  PProduct (map (a => (fst a, authDomainTop (snd a))) axes)
-- A join's domain is a variable's when it has one, else its first member's.
authDomainTop (AJoin ms) = match filterVars ms
  v :: _ => authDomainTop v
  [] => match ms
    m :: _ => authDomainTop m
    [] => PUnit

filterVars : List Authority -> List Authority
filterVars [] = []
filterVars ((AVar c) :: ms) = AVar c :: filterVars ms
filterVars (_ :: ms) = filterVars ms

-- Canonical form: links followed, joins flattened, constants kept as the
-- domain's antichain ahead of the Product tuples and then the variables,
-- tuples and variables deduplicated, a top constant absorbing everything, and
-- a one-operand join collapsed.
export
authNorm : Authority -> Authority
authNorm (AVar cell) = match !cell
  ALink _ _ _ (Some normed) => normed
  ALink _ _ target None => authNorm (shortenLink cell target)
  AUnbound _ _ _ _ _ => AVar cell
authNorm a =
  let (consts, tuples, vars) = collect [a] (Parts [] [] M.empty)
  normParts consts tuples vars

-- The next term of a chain of links from [cell], linked to [target], once [cell] skips a
-- variable that is itself linked to a variable.  A long chain is so walked in full once,
-- as `normalizeLink` has it for types.
shortenLink : Ref Authvar -> Authority -> Authority
shortenLink cell (target@(AVar next)) = match !next
  ALink _ _ (beyond@(AVar _)) None =>
    cell := ALink (authvarId cell) (authvarDomain cell) beyond None
    beyond
  _ => target
shortenLink _ target = target

-- The canonical form of a term that holds no variable; none of any other term.
closedNorm : Authority -> Option Authority
closedNorm (AVar cell) = match !cell
  ALink _ _ _ (normed@(Some _)) => normed
  ALink _ _ target None => closedNorm (shortenLink cell target)
  AUnbound _ _ _ _ _ => None
closedNorm a = match collect [a] (Parts [] [] M.empty)
  (consts, [], vars) if M.isEmpty vars => Some (normParts consts [] vars)
  _ => None

-- A term's canonical form with the variables that form mentions.
export
authNormVars : Authority -> (Authority, List (Ref Authvar))
authNormVars a = match closedNorm a
  Some normed => (normed, [])
  None =>
    let normed = authNorm a
    (normed, authVars normed)

normParts : List Param -> List Authority -> Map Int (Ref Authvar) -> Authority
normParts consts tuples vars = match dantichain consts
  [c] => if isSubTop c then AConst c else assemble [c] tuples vars
  cs => assemble cs tuples vars

-- A term's operands, gathered: constants, Product tuples that still hold a
-- variable, and variables by identity.
data Parts = Parts (List Param) (List Authority) (Map Int (Ref Authvar))

collect : List Authority ->
  Parts ->
  (List Param, List Authority, Map Int (Ref Authvar))
collect [] (Parts consts tuples vars) = (consts, reverseL tuples, vars)
collect ((AConst p) :: rest) (Parts consts tuples vars) =
  collect rest (Parts (p :: consts) tuples vars)
collect ((AVar cell) :: rest) (Parts consts tuples vars) = match !cell
  ALink _ _ target None =>
    collect (shortenLink cell target :: rest) (Parts consts tuples vars)
  ALink _ _ target _ => collect (target :: rest) (Parts consts tuples vars)
  AUnbound id _ _ _ _ =>
    collect rest (Parts consts tuples (M.insert id cell vars))
collect ((AJoin ms) :: rest) parts = collect (ms ++ rest) parts
collect ((AProduct axes) :: rest) (Parts consts tuples vars) =
  match productTerm axes
    AProduct normed =>
      collect rest (Parts consts (AProduct normed :: tuples) vars)
    other => collect (other :: rest) (Parts consts tuples vars)

-- A tuple with every axis normalised. An empty axis makes the tuple empty;
-- once no axis holds a variable the tuple is the join of the constant tuples
-- its axes span, which is exact, since a product of sets is the set of its
-- tuples.
productTerm : List (String, Authority) -> Authority
productTerm axes =
  let normed = map (a => (fst a, authNorm (snd a))) axes
  if anyList (a => isEmptyAuth (snd a)) normed then
    AJoin []
  else match axisConstants normed
    Some choices => AJoin (map (ax => AConst (productNorm ax)) choices)
    None => AProduct normed

export
isEmptyAuth : Authority -> Bool
isEmptyAuth (AJoin []) = True
isEmptyAuth _ = False

-- Every tuple of constants the axes span, when no axis holds a variable.
axisConstants : List (String, Authority) -> Option (List (List (String, Param)))
axisConstants [] = Some [[]]
axisConstants ((name, t) :: rest) = match (authConsts t, axisConstants rest)
  (Some ps, Some tails) => Some (flatMap (p => map ((name, p) :: _) tails) ps)
  _ => None

assemble : List Param -> List Authority -> Map Int (Ref Authvar) -> Authority
assemble consts tuples vars =
  match map AConst consts ++ dedupBy termKey tuples ++ map AVar (M.values vars)
    [] => AJoin []
    [m] => m
    ms => AJoin ms

-- A key that identifies a tuple whose axes are normalised: every axis, a top
-- one included, and variables by identity. It reads the axes as they stand,
-- so it never normalises the tuple it keys.
termKey : Authority -> String
termKey (AProduct axes) =
  joinWith
    " "
    (map
      (a =>
        "\{fst a}=\{renderAxisTerm (cell => "#" ++ intToString (authvarId cell)) (snd a)}")
      axes)
termKey _ = ""

-- A term read at a label whose domain's top is [top], its constants in that
-- label's order (`retagParam`).
export
authRetag : Param -> Authority -> Authority
authRetag top a = match authNorm a
  AConst p => AConst (retagParam top p)
  AJoin ms => authJoinAll (map (authRetag top) ms)
  other@(AVar _ | AProduct _) => other

-- A value's abstraction may over-approximate it, so a value whose authority
-- would hold more than `setCardCap` constants is folded by the domain join
-- into one element that covers them all; its variables are kept. Only the
-- abstraction α calls this: a bound is never a value's abstraction, so no
-- bound is ever folded.
export
authWidenValue : Authority -> Authority
authWidenValue a =
  let (consts, tuples, vars) = collect [a] (Parts [] [] M.empty)
  let cs = dantichain consts
  if listLen cs > setCardCap then
    assemble [fold djoinN (headOr cs) cs] tuples vars
  else
    authNorm a

headOr : List Param -> Param
headOr (p :: _) = p
headOr [] = PUnit

export
authJoin : Authority -> Authority -> Authority
authJoin a b = authNorm (AJoin [a, b])

export
authJoinAll : List Authority -> Authority
authJoinAll ms = authNorm (AJoin ms)

-- The join of [ms] taken from the last to the first, each `authJoin`ed onto
-- those after it. It is normalised once where grouping cannot change the
-- result: normalising per operand re-reads every constant for each new one.
export
authJoinOnto : List Authority -> Authority
authJoinOnto ms =
  let (consts, tuples, vars) = collect ms (Parts [] [] M.empty)
  if joinsInAnyGrouping consts then
    normParts consts tuples vars
  else match reverseL ms
    [] => AJoin []
    m :: earlier => fold (acc x => authJoin x acc) m earlier

-- The constants a term denotes, when it has no variable left: one for a
-- single element, the antichain's members for a set, none for the empty
-- authority.
export
authConsts : Authority -> Option (List Param)
authConsts a = match authNorm a
  AConst p => Some [p]
  AJoin ms => allConsts ms []
  _ => None

allConsts : List Authority -> List Param -> Option (List Param)
allConsts [] acc = Some (reverseL acc)
allConsts ((AConst p) :: ms) acc = allConsts ms (p :: acc)
allConsts _ _ = None

export
authIsTop : Authority -> Bool
authIsTop a = match authNorm a
  AConst p => isSubTop p
  _ => False

-- The unbound variables a term mentions, deduplicated by identity, those on
-- a Product tuple's axes included.
export
authVars : Authority -> List (Ref Authvar)
authVars a = M.values (varsInto a M.empty)

varsInto : Authority -> Map Int (Ref Authvar) -> Map Int (Ref Authvar)
varsInto a acc =
  let (_, tuples, vars) = collect [a] (Parts [] [] M.empty)
  fold
    (m t => match t
      AProduct axes => fold (m2 ax => varsInto (snd ax) m2) m axes
      _ => m)
    (M.union vars acc)
    tuples

-- The members of a joined authority; any other is its own one member.
export
authElements : Authority -> List Authority
authElements q = match authNorm q
  AJoin members => members
  other => [other]

export
authHasVars : Authority -> Bool
authHasVars a = match authVars a
  [] => False
  _ => True

-- `lo ⊑ hi`, decided only where provable now. False means "not proven": the
-- caller decides whether that is a failure or a pending obligation.
export
authSub : Authority -> Authority -> Bool
authSub lo hi = authSubN (authNorm lo) (authNorm hi)

-- The bound [hi] as a path label reads it, when [lo] is within it as text and
-- not as a path (both in canonical form): a value in a text bound may be read
-- where a path is taken, so it lies within the bound only when it does in both
-- orders (EFFECTS-SEMANTICS §4.1).  A variable of the bound covers what it
-- covers in the text order, itself, so a bound that also holds one is read
-- the same way.  None for a bound with no text element, and for one that
-- holds [lo] either way.
export
pathReadingUnmet : Authority -> Authority -> Option Authority
pathReadingUnmet lo hi =
  if anyList isTextElement (constantsOf (operandsOf hi)) then
    let asPath = authRetag (PPath None) hi
    if authSubN lo hi && not (authSubN lo asPath) then Some asPath else None
  else
    None

-- The operands of [lo] that [hi] holds as text and not as a path: what a
-- variable of [hi] is left to cover, beyond what `authBeyond` finds in the text
-- order.
export
authPathBeyond : Authority -> Authority -> List Authority
authPathBeyond lo hi =
  let bound = authNorm hi
  filterList (m => isSome (pathReadingUnmet m bound)) (operandsOf (authNorm lo))

-- The exact texts of [a] that no pattern holds in both orders, each with the
-- pattern it begins as a path reads it: as text it lies within that pattern
-- and as a path it does not (`pathReadingUnmet`).  A pattern-ranging variable
-- solved from one takes its domain's top (`patternAbove`).
export
authUnheldTexts : Authority -> List (Authority, Authority)
authUnheldTexts a =
  flatMap
    (m => match pathReadingUnmet m (authNorm (authPatternClose m))
      Some asPath => [(m, asPath)]
      None => [])
    (operandsOf (authNorm a))

-- Equal as far as can be proven now: each within the other, as text and as
-- paths.  Two text sets can cover each other and differ in what they hold as
-- paths (`pathReadingUnmet`).
export
authEqual : Authority -> Authority -> Bool
authEqual p q = authHolds p q && authHolds q p

-- `lo ⊑ hi` for a value, proven now: within the bound in its own order, and
-- as a path where the bound holds text.  A row's atom is compared by
-- `authSub` alone, since a row of a text label is text (§2.3).
export
authHolds : Authority -> Authority -> Bool
authHolds lo hi =
  let a = authNorm lo
  let b = authNorm hi
  authSubN a b && isNone (pathReadingUnmet a b)

operandsOf : Authority -> List Authority
operandsOf (AJoin ms) = ms
operandsOf m = [m]

-- The text of each exact element of [a], as it is spelled; a Product's is
-- its primary axis's.
export
authExactTexts : Authority -> List String
authExactTexts a = flatMap exactText (exactElements a)

exactElements : Authority -> List Param
exactElements a = match authNorm a
  AConst p => match exactText p
    [] => []
    _ => [p]
  AJoin ms => flatMap exactElements ms
  AProduct ((_, v) :: _) => exactElements v
  AVar _ | AProduct [] => []

-- The text of each exact element of [before], each operand of it read through
-- [each], that [after] no longer holds: no exact element of [after] is the same
-- element with a text that ends as its does ([alike]).  Two spellings of one
-- element may be kept as either.
export
authLostTexts : (String -> String -> Bool) ->
  (Authority -> Authority) ->
  Authority ->
  Authority ->
  List String
authLostTexts alike each before after =
  let kept = exactElements after
  flatMap
    (p => if anyList (heldAs alike p) kept then [] else exactText p)
    (flatMap (m => exactElements (each m)) (operandsOf (authNorm before)))

heldAs : (String -> String -> Bool) -> Param -> Param -> Bool
heldAs alike p k =
  dsub p k
    && dsub k p
    && (match (exactText p, exactText k)
      ([s], [t]) => alike s t
      _ => False)

exactText : Param -> List String
exactText (p@(PPrefix (Some s))) = if isPatternParam p then [] else [s]
exactText (p@(PPath (Some s))) = if isPatternParam p then [] else [s]
exactText (p@(PProgram (Some s))) = if isPatternParam p then [] else [s]
exactText (PProduct ((_, v) :: _)) = exactText v
exactText (PUnit | PSet _ | PPrefix None | PPath None | PProgram None | PProduct []) =
  []

isTextElement : Param -> Bool
isTextElement (PPrefix (Some _)) = True
isTextElement _ = False

-- `authSub` of two terms already in canonical form.
export
authSubN : Authority -> Authority -> Bool
authSubN (AJoin []) _ = True
authSubN (AConst c) (AConst d) = dsub c d
authSubN _ (AConst d)
  | isSubTop d = True
authSubN (AJoin ms) hi = allList (m => authSubN m hi) ms
-- A binder with a written bound is within what holds the binder itself, and
-- within what holds its bound.
authSubN (AVar v) hi
  | isSome (authvarBound v) =
    holdsVariable v hi || authSubN (optionOr (AJoin []) (authvarBound v)) hi
-- One tuple lies within another when each axis does, and a tuple is a single
-- element, so a tuple that holds a variable is within a constant only when
-- that one constant covers it pointwise.
authSubN (AProduct xs) (AConst (PProduct dx)) =
  axesWithin xs (map (a => (fst a, AConst (snd a))) dx)
authSubN _ (AConst _) = False
-- A constant is within a set when some element covers it, or when the
-- elements cover it together (a Product tuple, singleton by singleton).
authSubN (AConst c) (AJoin ms) =
  anyList (authSubN (AConst c)) ms || dsubAny c (constantsOf ms)
authSubN (AConst (PProduct cx)) (AProduct ys) =
  axesWithin (map (a => (fst a, AConst (snd a))) cx) ys
authSubN (AProduct xs) (AProduct ys) = axesWithin xs ys
-- A tuple that holds a variable is within a set only when one element covers
-- it: which tuples several elements cover together depends on the variable.
authSubN lo (AJoin ms) = anyList (authSubN lo) ms
authSubN (AVar v) (AVar w) = authvarId v == authvarId w
authSubN _ _ = False

-- The operands of `lo` that `hi` is not proven to cover, a constant less what `hi`'s
-- constants cover of it.  Coverage by a set is decided operand by operand
-- (`authSub`), so `lo` lies within `hi | x` only where `x` covers every one of them.
export
authBeyond : Authority -> Authority -> List Authority
authBeyond lo hi =
  let bound = authNorm hi
  let operands = match authNorm lo
    AJoin ms => ms
    m => [m]
  let consts = match bound
    AJoin ms => constantsOf ms
    m => constantsOf [m]
  let beyond m = match m
    AConst c => map AConst (dresidue c consts)
    _ => [m]
  flatMap beyond (filterList (m => not (authSubN m bound)) operands)

-- Two tuples of one schema, axis by axis.
axesWithin : List (String, Authority) -> List (String, Authority) -> Bool
axesWithin xs ys =
  map fst xs == map fst ys
    && allList
      (y => match lookupAssoc (fst y) xs
        Some x =>
          domainKey (authDomainTop x) == domainKey (authDomainTop (snd y))
            && authSub x (snd y)
        None => False)
      ys

-- `lo ⊑ hi` as the obligations it is equivalent to. Against a tuple that
-- holds variables it is one obligation per axis, `lo`'s projection on that
-- axis within the tuple's term, which is exact because a tuple of terms
-- denotes a product of sets. A lower term with no projection (a variable of
-- the whole Product domain) keeps the obligation whole, where it is not
-- proven.
export
authSplit : Authority -> Authority -> List (Authority, Authority)
authSplit lo hi = match authNorm hi
  AProduct axes =>
    let schema = domainKey (authDomainTop (AProduct axes))
    match projections schema axes lo
      Some parts => parts
      None => [(lo, hi)]
  _ => [(lo, hi)]

projections : String ->
  List (String, Authority) ->
  Authority ->
  Option (List (Authority, Authority))
projections schema xs0 lo = go xs0
  where
    go [] = Some []
    go ((name, t) :: rest) = match (
      projectAxis schema name lo,
      go rest,
    )
      (Some p, Some more) => Some ((p, t) :: more)
      _ => None

-- A term's values on one axis of the Product domain keyed [schema].
projectAxis : String -> String -> Authority -> Option Authority
projectAxis schema name lo0 = go lo0
  where
    go lo = match authNorm lo
      AJoin [] => Some (AJoin [])
      AConst (p@(PProduct ax)) =>
        if domainKey p == schema then map AConst (lookupAssoc name ax) else None
      AProduct axes =>
        if domainKey (authDomainTop (AProduct axes)) == schema then
          lookupAssoc name axes
        else
          None
      AJoin ms =>
        fold
          (acc m => match (acc, go m)
            (Some a, Some b) => Some (authJoin a b)
            _ => None)
          (Some (AJoin []))
          ms
      AVar _ | AConst _ => None

constantsOf : List Authority -> List Param
constantsOf [] = []
constantsOf ((AConst p) :: ms) = p :: constantsOf ms
constantsOf (_ :: ms) = constantsOf ms

-- Whether [hi], in canonical form, is [v] or a set with [v] in it.
holdsVariable : Ref Authvar -> Authority -> Bool
holdsVariable v (AVar w) = authvarId v == authvarId w
holdsVariable v (AJoin ms) = anyList (holdsVariable v) ms
holdsVariable _ (AConst _ | AProduct _) = False

-- Render with a caller-supplied variable namer, so a scheme printer can share
-- its naming context. A join renders its operands separated by ` | `.
export
renderAuthorityWith : (Ref Authvar -> String) -> Authority -> String
renderAuthorityWith name a = match authNorm a
  AJoin [] => " {}"
  AConst p => drender p
  AVar cell => " " ++ name cell
  AJoin ms => " (" ++ joinWith " | " (map (renderOperand name) ms) ++ ")"
  AProduct axes => " " ++ renderTuple name axes

-- A qualifier's term as `@` reads it back.  A qualifier names no label, and an
-- unlabelled literal is text, so a constant of another domain is written under the
-- label [labelOf] gives its domain, `orderLabel` where the labels in scope are not
-- known.  A term with a binder needs none: the binder's domain is the term's.  A set
-- is written in parentheses, and so is a Product's tuple that no label reads from a
-- string, as its axes.
export
renderQualifierWith : (Param -> Option String) ->
  (Ref Authvar -> String) ->
  Authority ->
  String
renderQualifierWith labelOf name a = match authNorm a
  AConst p => match labelledTerms labelOf p
    Some [only] => only
    Some terms => joinedTerms terms
    None => match p
      PSet _ | PProduct _ => "(\{trimLeft (drender p)})"
      _ => trimLeft (drender p)
  AJoin (ms@(_ :: _)) if allList isConst ms =>
    joinedTerms (flatMap (operandTerms labelOf) ms)
  other@(AProduct _) => "(\{trimLeft (renderAuthorityWith name other)})"
  other => trimLeft (renderAuthorityWith name other)

joinedTerms : List String -> String
joinedTerms terms = "(\{joinWith " | " terms})"

operandTerms : (Param -> Option String) -> Authority -> List String
operandTerms labelOf (AConst p) =
  optionOr [trimLeft (drender p)] (labelledTerms labelOf p)
operandTerms _ a = [trimLeft (renderAuthorityWith (_ => "_") a)]

-- The terms that write [p] under its label, a literal each.
labelledTerms : (Param -> Option String) -> Param -> Option (List String)
labelledTerms labelOf p = match (p, primaryTexts p)
  (PProduct _, None) => None
  (PProduct _, Some texts) =>
    map (l => map (s => "\{l}\{drender (PPrefix (Some s))}") texts) (labelOf p)
  _ if isSubTop p => None
  _ => map (l => ["\{l}\{drender p}"]) (labelOf p)

isConst : Authority -> Bool
isConst (AConst _) = True
isConst _ = False

renderOperand : (Ref Authvar -> String) -> Authority -> String
renderOperand _ (AConst p) = trimLeft (drender p)
renderOperand name (AVar cell) = name cell
renderOperand name (AProduct axes) = renderTuple name axes
renderOperand name a = renderAuthorityWith name a

-- A tuple's axes as a signature writes them, a top axis left out.
renderTuple : (Ref Authvar -> String) -> List (String, Authority) -> String
renderTuple name axes =
  joinWith
    " "
    (map
      (a => "\{fst a}=\{renderAxisTerm name (snd a)}")
      (filterList (a => not (authIsTop (snd a))) axes))

renderAxisTerm : (Ref Authvar -> String) -> Authority -> String
renderAxisTerm name t = match authNorm t
  AConst p => renderAxisVal p
  AVar cell => name cell
  AJoin [] => "{}"
  AJoin ms => "(" ++ joinWith " | " (map (renderAxisTerm name) ms) ++ ")"
  AProduct axes => "(" ++ renderTuple name axes ++ ")"

-- The default namer: a binder's own name where the variable came from a
-- signature, else a stable id-based spelling.
export
authvarDefaultName : Ref Authvar -> String
authvarDefaultName cell = match authvarName cell
  Some n => n
  None => "k" ++ intToString (authvarId cell)

-- A solved authority as the runtime receives it (EFFECTS-SEMANTICS §8): the
-- whole domain, the empty authority, or the domain elements it admits (a
-- trailing `*` spells a pattern) joined with the variables it still names. The
-- empty authority is kept apart from the whole domain, because a runtime that
-- read it as the whole domain would admit what no value ever reached. A
-- Product tuple that still holds a variable has no element spelling, so it
-- widens to the whole domain.
public export data GrantShape =
  | GrantTop
  | GrantBottom
  | GrantParts (List String) (List (Ref Authvar))

export
authGrantShape : Authority -> GrantShape
authGrantShape a = match authNorm a
  AJoin [] => GrantBottom
  AJoin ms => grantJoin ms [] []
  other => grantJoin [other] [] []

grantJoin : List Authority -> List String -> List (Ref Authvar) -> GrantShape
grantJoin [] elems vars = GrantParts (reverseL elems) (reverseL vars)
grantJoin ((AConst p) :: rest) elems vars =
  if isSubTop p then
    GrantTop
  else
    grantJoin rest (reverseL (paramElements p) ++ elems) vars
grantJoin ((AVar cell) :: rest) elems vars = grantJoin rest elems (cell :: vars)
grantJoin _ _ _ = GrantTop

-- The domain spelling of one constant: a Prefix element or pattern, each Set
-- member, or a Product element as a signature writes it.
paramElements : Param -> List String
paramElements (PPrefix (Some s)) = [s]
paramElements (PPath (Some s)) = [s]
paramElements (PProgram (Some s)) = [s]
paramElements (PSet (Some xs)) = xs
paramElements p = [trimLeft (drender p)]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "dsub" false) (mem "drender" false) (mem "isSubTop" false) (mem "subTopOf" false) (mem "extendParam" false) (mem "appendParam" false) (mem "extendClosedParam" false) (mem "unspelledParam" false) (mem "dantichain" false) (mem "dresidue" false) (mem "dsubAny" false) (mem "djoinN" false) (mem "setCardCap" false) (mem "productNorm" false) (mem "renderAxisVal" false) (mem "domainKey" false) (mem "orderKey" false) (mem "primaryTexts" false) (mem "retagParam" false) (mem "joinsInAnyGrouping" false) (mem "patternKeepsSuffix" false) (mem "patternCloseParam" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false) (mem "listLen" false) (mem "anyList" false) (mem "allList" false) (mem "dedupBy" false) (mem "filterList" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("string") ((mem "trimLeft" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DData Public "Authority" () ((variant "AConst" (ConPos (TyCon "Param"))) (variant "AVar" (ConPos (TyApp (TyCon "Ref") (TyCon "Authvar")))) (variant "AJoin" (ConPos (TyApp (TyCon "List") (TyCon "Authority")))) (variant "AProduct" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority")))))) ())
(DData Public "Authvar" () ((variant "AUnbound" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Param") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "AuthBinder")))) (variant "ALink" (ConPos (TyCon "Int") (TyCon "Param") (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Authority"))))) ())
(DData Public "AuthBinder" () ((variant "AuthBinder" (ConNamed (field "abName" (TyCon "String")) (field "abDomain" (TyCon "String")) (field "abBound" (TyApp (TyCon "Option") (TyCon "Authority")))))) ())
(DTypeSig true "plainBinder" (TyFun (TyCon "String") (TyCon "AuthBinder")))
(DFunDef false "plainBinder" ((PVar "n")) (ERecordCreate "AuthBinder" ((fa "abName" (EVar "n")) (fa "abDomain" (ELit (LString ""))) (fa "abBound" (EVar "None")))))
(DTypeSig true "withoutBound" (TyFun (TyCon "AuthBinder") (TyCon "AuthBinder")))
(DFunDef false "withoutBound" ((PVar "b")) (ERecordUpdate (EVar "b") ((fa "abBound" (EVar "None")))))
(DTypeSig true "authvarId" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Int")))
(DFunDef false "authvarId" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") PWild PWild PWild PWild) () (EVar "id")) (arm (PCon "ALink" (PVar "id") PWild PWild PWild) () (EVar "id"))))
(DTypeSig false "closedLevels" (TyCon "Int"))
(DFunDef false "closedLevels" () (ELit (LInt 1000000000)))
(DTypeSig true "closedLevel" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "closedLevel" ((PVar "owner")) (EBinOp "+" (EVar "closedLevels") (EVar "owner")))
(DTypeSig true "isClosedLevel" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isClosedLevel" ((PVar "level")) (EBinOp ">=" (EVar "level") (EVar "closedLevels")))
(DTypeSig true "scopeLevel" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "scopeLevel" ((PVar "level")) (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EBinOp "-" (EVar "level") (EVar "closedLevels")) (EVar "level")))
(DTypeSig true "authvarLevel" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Int")))
(DFunDef false "authvarLevel" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild (PVar "level") PWild PWild PWild) () (EVar "level")) (arm (PCon "ALink" PWild PWild (PVar "a") PWild) () (EApp (EVar "authLevelOf") (EVar "a")))))
(DTypeSig false "authLevelOf" (TyFun (TyCon "Authority") (TyCon "Int")))
(DFunDef false "authLevelOf" ((PCon "AVar" (PVar "cell"))) (EApp (EVar "authvarLevel") (EVar "cell")))
(DFunDef false "authLevelOf" ((PCon "AJoin" (PVar "ms"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EVar "max") (EVar "acc")) (EApp (EVar "authLevelOf") (EVar "m"))))) (ELit (LInt 0))) (EVar "ms")))
(DFunDef false "authLevelOf" ((PCon "AProduct" (PVar "axes"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "max") (EVar "acc")) (EApp (EVar "authLevelOf") (EApp (EVar "snd") (EVar "a")))))) (ELit (LInt 0))) (EVar "axes")))
(DFunDef false "authLevelOf" ((PCon "AConst" PWild)) (ELit (LInt 0)))
(DTypeSig true "authvarDomain" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Param")))
(DFunDef false "authvarDomain" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild PWild (PVar "top") PWild PWild) () (EVar "top")) (arm (PCon "ALink" PWild (PVar "top") PWild PWild) () (EVar "top"))))
(DTypeSig true "authvarBinder" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "Option") (TyCon "AuthBinder"))))
(DFunDef false "authvarBinder" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild PWild PWild PWild (PVar "binder")) () (EVar "binder")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "None"))))
(DTypeSig true "authvarName" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "authvarName" ((PVar "cell")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "abName"))) (EApp (EVar "authvarBinder") (EVar "cell"))))
(DTypeSig true "authvarBound" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "Option") (TyCon "Authority"))))
(DFunDef false "authvarBound" ((PVar "cell")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "authvarBinder") (EVar "cell"))) (ELam ((PVar "b")) (EFieldAccess (EVar "b") "abBound"))))
(DTypeSig true "boundWithin" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "boundWithin" ((PVar "cell") (PVar "upper")) (EMatch (EApp (EVar "authvarBound") (EVar "cell")) (arm (PCon "Some" (PVar "bound")) () (EApp (EApp (EVar "authHolds") (EVar "bound")) (EVar "upper"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "boundAuthvar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit"))))
(DFunDef false "boundAuthvar" ((PVar "cell") (PVar "bound")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") (PCon "Some" (PVar "b"))) () (EBlock (DoLet false false (PVar "bounded") (ERecordUpdate (EVar "b") ((fa "abBound" (EApp (EVar "Some") (EApp (EVar "authNorm") (EVar "bound"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (EVar "bounded"))))))) (arm (POr (PCon "AUnbound" PWild PWild PWild PWild (PCon "None")) (PCon "ALink" PWild PWild PWild PWild)) () (ELit LUnit))))
(DTypeSig true "unboundAuthvar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Unit")))
(DFunDef false "unboundAuthvar" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") (PCon "Some" (PVar "b"))) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (EApp (EVar "withoutBound") (EVar "b")))))) (arm (POr (PCon "AUnbound" PWild PWild PWild PWild (PCon "None")) (PCon "ALink" PWild PWild PWild PWild)) () (ELit LUnit))))
(DTypeSig true "authvarIsPattern" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))
(DFunDef false "authvarIsPattern" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild PWild PWild (PVar "pat") PWild) () (EVar "pat")) (arm (PCon "ALink" PWild PWild (PVar "target") PWild) () (EApp (EVar "authIsPattern") (EVar "target")))))
(DTypeSig true "markAuthvarPattern" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Unit")))
(DFunDef false "markAuthvarPattern" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") PWild (PVar "name")) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "True")) (EVar "name")))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit))))
(DTypeSig true "linkAuthvar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit"))))
(DFunDef false "linkAuthvar" ((PVar "cell") (PVar "a")) (EBlock (DoLet false false (PVar "top") (EApp (EVar "authvarDomain") (EVar "cell"))) (DoLet false false (PVar "own") (EMatch (EVar "top") (arm (PCon "PUnit") () (EVar "a")) (arm PWild () (EApp (EApp (EVar "authInOrder") (EVar "top")) (EVar "a"))))) (DoLet false false (PVar "target") (EIf (EApp (EVar "authvarIsPattern") (EVar "cell")) (EApp (EApp (EVar "patternAbove") (EVar "top")) (EVar "own")) (EVar "own"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EVar "ALink") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "top")) (EVar "target")) (EApp (EVar "closedNorm") (EVar "target")))))))
(DTypeSig true "linkRefusedAuthvar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit"))))
(DFunDef false "linkRefusedAuthvar" ((PVar "cell") (PVar "a")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EVar "ALink") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "a")) (EApp (EVar "closedNorm") (EVar "a")))))
(DTypeSig false "patternAbove" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "patternAbove" ((PVar "top") (PVar "own")) (EBlock (DoLet false false (PVar "closed") (EApp (EVar "authPatternClose") (EVar "own"))) (DoExpr (EMatch (EApp (EApp (EVar "pathReadingUnmet") (EApp (EVar "authNorm") (EVar "own"))) (EApp (EVar "authNorm") (EVar "closed"))) (arm (PCon "Some" PWild) () (EApp (EVar "authTop") (EVar "top"))) (arm (PCon "None") () (EVar "closed"))))))
(DTypeSig false "hasOrder" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "hasOrder" ((POr (PCon "PPrefix" PWild) (PCon "PPath" PWild) (PCon "PProgram" PWild))) (EVar "True"))
(DFunDef false "hasOrder" ((POr (PCon "PUnit") (PCon "PSet" PWild) (PCon "PProduct" PWild))) (EVar "False"))
(DTypeSig true "authInOrder" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "authInOrder" ((PVar "top") (PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "AConst") (EApp (EApp (EVar "constInOrder") (EVar "top")) (EVar "p")))) (arm (PCon "AVar" (PVar "v")) () (EIf (EApp (EApp (EVar "foreignVar") (EVar "top")) (EVar "v")) (EApp (EVar "authTop") (EVar "top")) (EApp (EVar "AVar") (EVar "v")))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "authJoinAll") (EApp (EApp (EVar "map") (EApp (EVar "authInOrder") (EVar "top"))) (EVar "ms")))) (arm (PAs "other" (PCon "AProduct" PWild)) () (EIf (EApp (EApp (EVar "domainsApart") (EVar "top")) (EApp (EVar "authDomainTop") (EVar "other"))) (EApp (EVar "authTop") (EVar "top")) (EVar "other")))))
(DTypeSig false "constInOrder" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Param"))))
(DFunDef false "constInOrder" ((PVar "top") (PVar "p")) (EIf (EApp (EApp (EVar "domainsApart") (EVar "top")) (EVar "p")) (EApp (EVar "subTopOf") (EVar "top")) (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "hasOrder") (EVar "p"))) (EBinOp "==" (EApp (EVar "orderKey") (EVar "p")) (EApp (EVar "orderKey") (EVar "top")))) (EVar "p") (EIf (EBinOp "||" (EApp (EVar "isSubTop") (EVar "p")) (EBinOp "/=" (EApp (EVar "orderKey") (EVar "p")) (ELit (LString "")))) (EApp (EVar "subTopOf") (EVar "top")) (EIf (EVar "otherwise") (EApp (EApp (EVar "retagParam") (EVar "top")) (EVar "p")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "foreignVar" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))))
(DFunDef false "foreignVar" ((PVar "top") (PVar "v")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "authvarDomain") (EVar "v"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "domainsApart") (EVar "top")) (EVar "own")) (EBinOp "&&" (EApp (EVar "hasOrder") (EVar "own")) (EBinOp "/=" (EApp (EVar "orderKey") (EVar "own")) (EApp (EVar "orderKey") (EVar "top"))))))))
(DTypeSig true "domainsApart" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "domainsApart" ((PCon "PUnit") PWild) (EVar "False"))
(DFunDef false "domainsApart" (PWild (PCon "PUnit")) (EVar "False"))
(DFunDef false "domainsApart" ((PCon "PProduct" (PVar "xs")) (PCon "PProduct" (PVar "ys"))) (EApp (EApp (EVar "axesApart") (EVar "xs")) (EVar "ys")))
(DFunDef false "domainsApart" ((PVar "p") (PVar "q")) (EBinOp "/=" (EApp (EVar "domainKey") (EVar "p")) (EApp (EVar "domainKey") (EVar "q"))))
(DTypeSig false "axesApart" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "Bool"))))
(DFunDef false "axesApart" ((PList) (PList)) (EVar "False"))
(DFunDef false "axesApart" ((PCons (PTuple (PVar "a") (PVar "p")) (PVar "xs")) (PCons (PTuple (PVar "b") (PVar "q")) (PVar "ys"))) (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EVar "a") (EVar "b")) (EApp (EApp (EVar "domainsApart") (EVar "p")) (EVar "q"))) (EApp (EApp (EVar "axesApart") (EVar "xs")) (EVar "ys"))))
(DFunDef false "axesApart" (PWild PWild) (EVar "True"))
(DTypeSig true "authOpenTextVars" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "authOpenTextVars" ((PVar "top") (PVar "a")) (EIf (EBinOp "==" (EApp (EVar "orderKey") (EVar "top")) (ELit (LString ""))) (EListLit) (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EVar "textOrder") (EApp (EVar "authvarDomain") (EVar "v"))))) (EApp (EVar "authVars") (EApp (EVar "authNorm") (EVar "a"))))))
(DTypeSig false "textOrder" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "textOrder" ((PVar "top")) (EBinOp "&&" (EApp (EVar "hasOrder") (EVar "top")) (EBinOp "==" (EApp (EVar "orderKey") (EVar "top")) (ELit (LString "")))))
(DTypeSig true "authUnknownTextVars" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "authUnknownTextVars" ((PVar "top") (PVar "a")) (EIf (EBinOp "==" (EApp (EVar "orderKey") (EVar "top")) (ELit (LString ""))) (EListLit) (EApp (EVar "unknownText") (EVar "a"))))
(DTypeSig false "unknownText" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))
(DFunDef false "unknownText" ((PCon "AVar" (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild PWild (PVar "own") PWild PWild) () (EIf (EApp (EVar "textOrder") (EVar "own")) (EListLit (EVar "cell")) (EListLit))) (arm (PCon "ALink" PWild (PVar "own") (PCon "AJoin" (PList)) PWild) () (EIf (EApp (EVar "textOrder") (EVar "own")) (EListLit (EVar "cell")) (EListLit))) (arm (PCon "ALink" PWild PWild (PVar "target") PWild) () (EApp (EVar "unknownText") (EVar "target")))))
(DFunDef false "unknownText" ((PCon "AJoin" (PVar "ms"))) (EApp (EApp (EVar "flatMap") (EVar "unknownText")) (EVar "ms")))
(DFunDef false "unknownText" ((PCon "AProduct" (PVar "axes"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "ax")) (EApp (EVar "unknownText") (EApp (EVar "snd") (EVar "ax"))))) (EVar "axes")))
(DFunDef false "unknownText" ((PCon "AConst" PWild)) (EListLit))
(DTypeSig true "authOrder" (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "authOrder" ((PVar "a")) (EBlock (DoLet false false (PVar "top") (EApp (EVar "authDomainTop") (EApp (EVar "authNorm") (EVar "a")))) (DoExpr (EIf (EApp (EVar "hasOrder") (EVar "top")) (EApp (EVar "Some") (EApp (EVar "orderKey") (EVar "top"))) (EVar "None")))))
(DTypeSig true "authPatternClose" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authPatternClose" ((PVar "a")) (EApp (EApp (EApp (EVar "mapConstants") (EVar "patternCloseParam")) (ELam (PWild) (EVar "True"))) (EVar "a")))
(DTypeSig true "authIsPattern" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "authIsPattern" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "isPatternParam") (EVar "p"))) (arm (PCon "AVar" (PVar "cell")) () (EApp (EVar "authvarIsPattern") (EVar "cell"))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EVar "allList") (EVar "authIsPattern")) (EVar "ms"))) (arm (PCon "AProduct" (PCons (PTuple PWild (PVar "t")) PWild)) () (EApp (EVar "authIsPattern") (EVar "t"))) (arm (PCon "AProduct" (PList)) () (EVar "True"))))
(DTypeSig true "isPatternParam" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "isPatternParam" ((PVar "p")) (EApp (EApp (EVar "dsub") (EApp (EVar "extendParam") (EVar "p"))) (EVar "p")))
(DTypeSig true "authTop" (TyFun (TyCon "Param") (TyCon "Authority")))
(DFunDef false "authTop" ((PVar "top")) (EApp (EVar "AConst") (EApp (EVar "subTopOf") (EVar "top"))))
(DTypeSig true "authExtend" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authExtend" ((PVar "a")) (EApp (EApp (EApp (EVar "mapConstants") (EVar "extendParam")) (ELam (PWild) (EVar "True"))) (EVar "a")))
(DTypeSig true "authExtendClosed" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authExtendClosed" ((PVar "a")) (EApp (EApp (EApp (EVar "mapConstants") (EVar "extendClosedParam")) (ELam (PWild) (EVar "True"))) (EVar "a")))
(DTypeSig true "authUnspelled" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authUnspelled" ((PVar "a")) (EApp (EApp (EApp (EVar "mapTerms") (EVar "unspelledParam")) (ELam ((PVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell"))))) (EVar "a")))
(DTypeSig true "authCoversSpelling" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authCoversSpelling" ((PVar "part") (PVar "joined")) (EApp (EApp (EVar "coversSpelling") (EApp (EVar "constantsIn") (EVar "part"))) (EVar "joined")))
(DTypeSig true "authAppendCovers" (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authAppendCovers" ((PVar "text") (PVar "a")) (EApp (EApp (EVar "coversSpelling") (EApp (EApp (EVar "map") (EApp (EVar "appendParam") (EVar "text"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPatternParam") (EVar "p"))))) (EApp (EVar "constantsIn") (EVar "a"))))) (EApp (EApp (EVar "authAppendSeen") (EVar "text")) (EVar "a"))))
(DTypeSig true "authRetagCovers" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authRetagCovers" ((PVar "top") (PVar "a")) (EApp (EApp (EVar "coversSpelling") (EApp (EApp (EVar "map") (EApp (EVar "retagParam") (EVar "top"))) (EApp (EVar "constantsIn") (EVar "a")))) (EApp (EApp (EVar "authRetag") (EVar "top")) (EVar "a"))))
(DTypeSig false "coversSpelling" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "coversSpelling" ((PVar "elements") (PVar "joined")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "filterList") (EVar "isPatternParam")) (EApp (EVar "constantsIn") (EVar "joined")))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isPatternParam") (EVar "c"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "j")) (EBinOp "&&" (EApp (EApp (EVar "dsub") (EVar "c")) (EVar "j")) (EApp (EVar "not") (EApp (EApp (EVar "dsub") (EApp (EVar "extendParam") (EVar "c"))) (EVar "j")))))) (EVar "held"))))) (EVar "elements")))))
(DTypeSig false "constantsIn" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "constantsIn" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EListLit (EVar "p"))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "constantsOf") (EVar "ms"))) (arm (PCon "AVar" PWild) () (EListLit)) (arm (PCon "AProduct" PWild) () (EListLit))))
(DTypeSig true "authHoldSuffix" (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "authHoldSuffix" ((PVar "suffix") (PVar "a")) (EApp (EApp (EApp (EVar "mapTerms") (ELam ((PVar "p")) (EIf (EApp (EVar "isPatternParam") (EVar "p")) (EApp (EApp (EVar "appendParam") (EVar "suffix")) (EVar "p")) (EVar "p")))) (ELam ((PVar "cell")) (EIf (EBinOp "&&" (EApp (EVar "authvarIsPattern") (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "patternKeepsSuffix") (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "suffix")))) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell"))) (EApp (EVar "AVar") (EVar "cell"))))) (EVar "a")))
(DTypeSig true "authAppendSeen" (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "authAppendSeen" ((PVar "text") (PVar "a")) (EApp (EApp (EApp (EVar "mapConstants") (ELam ((PVar "p")) (EIf (EApp (EVar "isPatternParam") (EVar "p")) (EVar "p") (EApp (EApp (EVar "appendParam") (EVar "text")) (EVar "p"))))) (ELam (PWild) (EVar "True"))) (EVar "a")))
(DTypeSig false "mapConstants" (TyFun (TyFun (TyCon "Param") (TyCon "Param")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "mapConstants" ((PVar "f") (PVar "keeps") (PVar "a")) (EApp (EApp (EApp (EVar "mapTerms") (EVar "f")) (ELam ((PVar "cell")) (EIf (EBinOp "&&" (EApp (EVar "authvarIsPattern") (EVar "cell")) (EApp (EVar "keeps") (EVar "cell"))) (EApp (EVar "AVar") (EVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))))) (EVar "a")))
(DTypeSig false "mapTerms" (TyFun (TyFun (TyCon "Param") (TyCon "Param")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Authority")) (TyFun (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "mapTerms" ((PVar "f") (PVar "onVar") (PVar "a")) (ELetGroup ((lgb "go" (clause ((PVar "term")) (EMatch (EApp (EVar "authNorm") (EVar "term")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "AConst") (EApp (EVar "f") (EVar "p")))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "authJoinAll") (EApp (EApp (EVar "map") (EVar "go")) (EVar "ms")))) (arm (PCon "AProduct" (PCons (PTuple (PVar "name") (PVar "t")) (PVar "rest"))) () (EApp (EVar "authNorm") (EApp (EVar "AProduct") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "go") (EVar "t"))) (EVar "rest"))))) (arm (PCon "AVar" (PVar "cell")) () (EApp (EVar "onVar") (EVar "cell"))) (arm (PVar "v") () (EVar "v")))))) (EApp (EVar "go") (EVar "a"))))
(DTypeSig true "authDomainTop" (TyFun (TyCon "Authority") (TyCon "Param")))
(DFunDef false "authDomainTop" ((PCon "AConst" (PVar "p"))) (EApp (EVar "subTopOf") (EVar "p")))
(DFunDef false "authDomainTop" ((PCon "AVar" (PVar "cell"))) (EApp (EVar "authvarDomain") (EVar "cell")))
(DFunDef false "authDomainTop" ((PCon "AProduct" (PVar "axes"))) (EApp (EVar "PProduct") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "authDomainTop") (EApp (EVar "snd") (EVar "a")))))) (EVar "axes"))))
(DFunDef false "authDomainTop" ((PCon "AJoin" (PVar "ms"))) (EMatch (EApp (EVar "filterVars") (EVar "ms")) (arm (PCons (PVar "v") PWild) () (EApp (EVar "authDomainTop") (EVar "v"))) (arm (PList) () (EMatch (EVar "ms") (arm (PCons (PVar "m") PWild) () (EApp (EVar "authDomainTop") (EVar "m"))) (arm (PList) () (EVar "PUnit"))))))
(DTypeSig false "filterVars" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyCon "List") (TyCon "Authority"))))
(DFunDef false "filterVars" ((PList)) (EListLit))
(DFunDef false "filterVars" ((PCons (PCon "AVar" (PVar "c")) (PVar "ms"))) (EBinOp "::" (EApp (EVar "AVar") (EVar "c")) (EApp (EVar "filterVars") (EVar "ms"))))
(DFunDef false "filterVars" ((PCons PWild (PVar "ms"))) (EApp (EVar "filterVars") (EVar "ms")))
(DTypeSig true "authNorm" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authNorm" ((PCon "AVar" (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild (PCon "Some" (PVar "normed"))) () (EVar "normed")) (arm (PCon "ALink" PWild PWild (PVar "target") (PCon "None")) () (EApp (EVar "authNorm") (EApp (EApp (EVar "shortenLink") (EVar "cell")) (EVar "target")))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EApp (EVar "AVar") (EVar "cell")))))
(DFunDef false "authNorm" ((PVar "a")) (EBlock (DoLet false false (PTuple (PVar "consts") (PVar "tuples") (PVar "vars")) (EApp (EApp (EVar "collect") (EListLit (EVar "a"))) (EApp (EApp (EApp (EVar "Parts") (EListLit)) (EListLit)) (EVar "M.empty")))) (DoExpr (EApp (EApp (EApp (EVar "normParts") (EVar "consts")) (EVar "tuples")) (EVar "vars")))))
(DTypeSig false "shortenLink" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "shortenLink" ((PVar "cell") (PAs "target" (PCon "AVar" (PVar "next")))) (EMatch (EUnOp "!" (EVar "next")) (arm (PCon "ALink" PWild PWild (PAs "beyond" (PCon "AVar" PWild)) (PCon "None")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EVar "ALink") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "beyond")) (EVar "None")))) (DoExpr (EVar "beyond")))) (arm PWild () (EVar "target"))))
(DFunDef false "shortenLink" (PWild (PVar "target")) (EVar "target"))
(DTypeSig false "closedNorm" (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Authority"))))
(DFunDef false "closedNorm" ((PCon "AVar" (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild (PAs "normed" (PCon "Some" PWild))) () (EVar "normed")) (arm (PCon "ALink" PWild PWild (PVar "target") (PCon "None")) () (EApp (EVar "closedNorm") (EApp (EApp (EVar "shortenLink") (EVar "cell")) (EVar "target")))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "None"))))
(DFunDef false "closedNorm" ((PVar "a")) (EMatch (EApp (EApp (EVar "collect") (EListLit (EVar "a"))) (EApp (EApp (EApp (EVar "Parts") (EListLit)) (EListLit)) (EVar "M.empty"))) (arm (PTuple (PVar "consts") (PList) (PVar "vars")) ((GBool (EApp (EVar "M.isEmpty") (EVar "vars")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "normParts") (EVar "consts")) (EListLit)) (EVar "vars")))) (arm PWild () (EVar "None"))))
(DTypeSig true "authNormVars" (TyFun (TyCon "Authority") (TyTuple (TyCon "Authority") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "authNormVars" ((PVar "a")) (EMatch (EApp (EVar "closedNorm") (EVar "a")) (arm (PCon "Some" (PVar "normed")) () (ETuple (EVar "normed") (EListLit))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "normed") (EApp (EVar "authNorm") (EVar "a"))) (DoExpr (ETuple (EVar "normed") (EApp (EVar "authVars") (EVar "normed"))))))))
(DTypeSig false "normParts" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Authority")))))
(DFunDef false "normParts" ((PVar "consts") (PVar "tuples") (PVar "vars")) (EMatch (EApp (EVar "dantichain") (EVar "consts")) (arm (PList (PVar "c")) () (EIf (EApp (EVar "isSubTop") (EVar "c")) (EApp (EVar "AConst") (EVar "c")) (EApp (EApp (EApp (EVar "assemble") (EListLit (EVar "c"))) (EVar "tuples")) (EVar "vars")))) (arm (PVar "cs") () (EApp (EApp (EApp (EVar "assemble") (EVar "cs")) (EVar "tuples")) (EVar "vars")))))
(DData Private "Parts" () ((variant "Parts" (ConPos (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar")))))) ())
(DTypeSig false "collect" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyFun (TyCon "Parts") (TyTuple (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "collect" ((PList) (PCon "Parts" (PVar "consts") (PVar "tuples") (PVar "vars"))) (ETuple (EVar "consts") (EApp (EVar "reverseL") (EVar "tuples")) (EVar "vars")))
(DFunDef false "collect" ((PCons (PCon "AConst" (PVar "p")) (PVar "rest")) (PCon "Parts" (PVar "consts") (PVar "tuples") (PVar "vars"))) (EApp (EApp (EVar "collect") (EVar "rest")) (EApp (EApp (EApp (EVar "Parts") (EBinOp "::" (EVar "p") (EVar "consts"))) (EVar "tuples")) (EVar "vars"))))
(DFunDef false "collect" ((PCons (PCon "AVar" (PVar "cell")) (PVar "rest")) (PCon "Parts" (PVar "consts") (PVar "tuples") (PVar "vars"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild (PVar "target") (PCon "None")) () (EApp (EApp (EVar "collect") (EBinOp "::" (EApp (EApp (EVar "shortenLink") (EVar "cell")) (EVar "target")) (EVar "rest"))) (EApp (EApp (EApp (EVar "Parts") (EVar "consts")) (EVar "tuples")) (EVar "vars")))) (arm (PCon "ALink" PWild PWild (PVar "target") PWild) () (EApp (EApp (EVar "collect") (EBinOp "::" (EVar "target") (EVar "rest"))) (EApp (EApp (EApp (EVar "Parts") (EVar "consts")) (EVar "tuples")) (EVar "vars")))) (arm (PCon "AUnbound" (PVar "id") PWild PWild PWild PWild) () (EApp (EApp (EVar "collect") (EVar "rest")) (EApp (EApp (EApp (EVar "Parts") (EVar "consts")) (EVar "tuples")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EVar "vars")))))))
(DFunDef false "collect" ((PCons (PCon "AJoin" (PVar "ms")) (PVar "rest")) (PVar "parts")) (EApp (EApp (EVar "collect") (EBinOp "++" (EVar "ms") (EVar "rest"))) (EVar "parts")))
(DFunDef false "collect" ((PCons (PCon "AProduct" (PVar "axes")) (PVar "rest")) (PCon "Parts" (PVar "consts") (PVar "tuples") (PVar "vars"))) (EMatch (EApp (EVar "productTerm") (EVar "axes")) (arm (PCon "AProduct" (PVar "normed")) () (EApp (EApp (EVar "collect") (EVar "rest")) (EApp (EApp (EApp (EVar "Parts") (EVar "consts")) (EBinOp "::" (EApp (EVar "AProduct") (EVar "normed")) (EVar "tuples"))) (EVar "vars")))) (arm (PVar "other") () (EApp (EApp (EVar "collect") (EBinOp "::" (EVar "other") (EVar "rest"))) (EApp (EApp (EApp (EVar "Parts") (EVar "consts")) (EVar "tuples")) (EVar "vars"))))))
(DTypeSig false "productTerm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyCon "Authority")))
(DFunDef false "productTerm" ((PVar "axes")) (EBlock (DoLet false false (PVar "normed") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "authNorm") (EApp (EVar "snd") (EVar "a")))))) (EVar "axes"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "isEmptyAuth") (EApp (EVar "snd") (EVar "a"))))) (EVar "normed")) (EApp (EVar "AJoin") (EListLit)) (EMatch (EApp (EVar "axisConstants") (EVar "normed")) (arm (PCon "Some" (PVar "choices")) () (EApp (EVar "AJoin") (EApp (EApp (EVar "map") (ELam ((PVar "ax")) (EApp (EVar "AConst") (EApp (EVar "productNorm") (EVar "ax"))))) (EVar "choices")))) (arm (PCon "None") () (EApp (EVar "AProduct") (EVar "normed"))))))))
(DTypeSig true "isEmptyAuth" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "isEmptyAuth" ((PCon "AJoin" (PList))) (EVar "True"))
(DFunDef false "isEmptyAuth" (PWild) (EVar "False"))
(DTypeSig false "axisConstants" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))))
(DFunDef false "axisConstants" ((PList)) (EApp (EVar "Some") (EListLit (EListLit))))
(DFunDef false "axisConstants" ((PCons (PTuple (PVar "name") (PVar "t")) (PVar "rest"))) (EMatch (ETuple (EApp (EVar "authConsts") (EVar "t")) (EApp (EVar "axisConstants") (EVar "rest"))) (arm (PTuple (PCon "Some" (PVar "ps")) (PCon "Some" (PVar "tails"))) () (EApp (EVar "Some") (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "name") (EVar "p")) (EVar "$sec$s")))) (EVar "tails")))) (EVar "ps")))) (arm PWild () (EVar "None"))))
(DTypeSig false "assemble" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Authority")))))
(DFunDef false "assemble" ((PVar "consts") (PVar "tuples") (PVar "vars")) (EMatch (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "AConst")) (EVar "consts")) (EApp (EApp (EVar "dedupBy") (EVar "termKey")) (EVar "tuples"))) (EApp (EApp (EVar "map") (EVar "AVar")) (EApp (EVar "M.values") (EVar "vars")))) (arm (PList) () (EApp (EVar "AJoin") (EListLit))) (arm (PList (PVar "m")) () (EVar "m")) (arm (PVar "ms") () (EApp (EVar "AJoin") (EVar "ms")))))
(DTypeSig false "termKey" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "termKey" ((PCon "AProduct" (PVar "axes"))) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderAxisTerm") (ELam ((PVar "cell")) (EBinOp "++" (ELit (LString "#")) (EApp (EVar "intToString") (EApp (EVar "authvarId") (EVar "cell")))))) (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EVar "axes"))))
(DFunDef false "termKey" (PWild) (ELit (LString "")))
(DTypeSig true "authRetag" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "authRetag" ((PVar "top") (PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "AConst") (EApp (EApp (EVar "retagParam") (EVar "top")) (EVar "p")))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "authJoinAll") (EApp (EApp (EVar "map") (EApp (EVar "authRetag") (EVar "top"))) (EVar "ms")))) (arm (PAs "other" (POr (PCon "AVar" PWild) (PCon "AProduct" PWild))) () (EVar "other"))))
(DTypeSig true "authWidenValue" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authWidenValue" ((PVar "a")) (EBlock (DoLet false false (PTuple (PVar "consts") (PVar "tuples") (PVar "vars")) (EApp (EApp (EVar "collect") (EListLit (EVar "a"))) (EApp (EApp (EApp (EVar "Parts") (EListLit)) (EListLit)) (EVar "M.empty")))) (DoLet false false (PVar "cs") (EApp (EVar "dantichain") (EVar "consts"))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "cs")) (EVar "setCardCap")) (EApp (EApp (EApp (EVar "assemble") (EListLit (EApp (EApp (EApp (EVar "fold") (EVar "djoinN")) (EApp (EVar "headOr") (EVar "cs"))) (EVar "cs")))) (EVar "tuples")) (EVar "vars")) (EApp (EVar "authNorm") (EVar "a"))))))
(DTypeSig false "headOr" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "Param")))
(DFunDef false "headOr" ((PCons (PVar "p") PWild)) (EVar "p"))
(DFunDef false "headOr" ((PList)) (EVar "PUnit"))
(DTypeSig true "authJoin" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "authJoin" ((PVar "a") (PVar "b")) (EApp (EVar "authNorm") (EApp (EVar "AJoin") (EListLit (EVar "a") (EVar "b")))))
(DTypeSig true "authJoinAll" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyCon "Authority")))
(DFunDef false "authJoinAll" ((PVar "ms")) (EApp (EVar "authNorm") (EApp (EVar "AJoin") (EVar "ms"))))
(DTypeSig true "authJoinOnto" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyCon "Authority")))
(DFunDef false "authJoinOnto" ((PVar "ms")) (EBlock (DoLet false false (PTuple (PVar "consts") (PVar "tuples") (PVar "vars")) (EApp (EApp (EVar "collect") (EVar "ms")) (EApp (EApp (EApp (EVar "Parts") (EListLit)) (EListLit)) (EVar "M.empty")))) (DoExpr (EIf (EApp (EVar "joinsInAnyGrouping") (EVar "consts")) (EApp (EApp (EApp (EVar "normParts") (EVar "consts")) (EVar "tuples")) (EVar "vars")) (EMatch (EApp (EVar "reverseL") (EVar "ms")) (arm (PList) () (EApp (EVar "AJoin") (EListLit))) (arm (PCons (PVar "m") (PVar "earlier")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "authJoin") (EVar "x")) (EVar "acc")))) (EVar "m")) (EVar "earlier"))))))))
(DTypeSig true "authConsts" (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "authConsts" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "Some") (EListLit (EVar "p")))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EVar "allConsts") (EVar "ms")) (EListLit))) (arm PWild () (EVar "None"))))
(DTypeSig false "allConsts" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Param"))))))
(DFunDef false "allConsts" ((PList) (PVar "acc")) (EApp (EVar "Some") (EApp (EVar "reverseL") (EVar "acc"))))
(DFunDef false "allConsts" ((PCons (PCon "AConst" (PVar "p")) (PVar "ms")) (PVar "acc")) (EApp (EApp (EVar "allConsts") (EVar "ms")) (EBinOp "::" (EVar "p") (EVar "acc"))))
(DFunDef false "allConsts" (PWild PWild) (EVar "None"))
(DTypeSig true "authIsTop" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "authIsTop" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "isSubTop") (EVar "p"))) (arm PWild () (EVar "False"))))
(DTypeSig true "authVars" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))
(DFunDef false "authVars" ((PVar "a")) (EApp (EVar "M.values") (EApp (EApp (EVar "varsInto") (EVar "a")) (EVar "M.empty"))))
(DTypeSig false "varsInto" (TyFun (TyCon "Authority") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "varsInto" ((PVar "a") (PVar "acc")) (EBlock (DoLet false false (PTuple PWild (PVar "tuples") (PVar "vars")) (EApp (EApp (EVar "collect") (EListLit (EVar "a"))) (EApp (EApp (EApp (EVar "Parts") (EListLit)) (EListLit)) (EVar "M.empty")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "t")) (EMatch (EVar "t") (arm (PCon "AProduct" (PVar "axes")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m2") (PVar "ax")) (EApp (EApp (EVar "varsInto") (EApp (EVar "snd") (EVar "ax"))) (EVar "m2")))) (EVar "m")) (EVar "axes"))) (arm PWild () (EVar "m"))))) (EApp (EApp (EVar "M.union") (EVar "vars")) (EVar "acc"))) (EVar "tuples")))))
(DTypeSig true "authElements" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority"))))
(DFunDef false "authElements" ((PVar "q")) (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AJoin" (PVar "members")) () (EVar "members")) (arm (PVar "other") () (EListLit (EVar "other")))))
(DTypeSig true "authHasVars" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "authHasVars" ((PVar "a")) (EMatch (EApp (EVar "authVars") (EVar "a")) (arm (PList) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig true "authSub" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authSub" ((PVar "lo") (PVar "hi")) (EApp (EApp (EVar "authSubN") (EApp (EVar "authNorm") (EVar "lo"))) (EApp (EVar "authNorm") (EVar "hi"))))
(DTypeSig true "pathReadingUnmet" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Authority")))))
(DFunDef false "pathReadingUnmet" ((PVar "lo") (PVar "hi")) (EIf (EApp (EApp (EVar "anyList") (EVar "isTextElement")) (EApp (EVar "constantsOf") (EApp (EVar "operandsOf") (EVar "hi")))) (EBlock (DoLet false false (PVar "asPath") (EApp (EApp (EVar "authRetag") (EApp (EVar "PPath") (EVar "None"))) (EVar "hi"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "authSubN") (EVar "lo")) (EVar "hi")) (EApp (EVar "not") (EApp (EApp (EVar "authSubN") (EVar "lo")) (EVar "asPath")))) (EApp (EVar "Some") (EVar "asPath")) (EVar "None")))) (EVar "None")))
(DTypeSig true "authPathBeyond" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "authPathBeyond" ((PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "bound") (EApp (EVar "authNorm") (EVar "hi"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "isSome") (EApp (EApp (EVar "pathReadingUnmet") (EVar "m")) (EVar "bound"))))) (EApp (EVar "operandsOf") (EApp (EVar "authNorm") (EVar "lo")))))))
(DTypeSig true "authUnheldTexts" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "authUnheldTexts" ((PVar "a")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EMatch (EApp (EApp (EVar "pathReadingUnmet") (EVar "m")) (EApp (EVar "authNorm") (EApp (EVar "authPatternClose") (EVar "m")))) (arm (PCon "Some" (PVar "asPath")) () (EListLit (ETuple (EVar "m") (EVar "asPath")))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "operandsOf") (EApp (EVar "authNorm") (EVar "a")))))
(DTypeSig true "authEqual" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authEqual" ((PVar "p") (PVar "q")) (EBinOp "&&" (EApp (EApp (EVar "authHolds") (EVar "p")) (EVar "q")) (EApp (EApp (EVar "authHolds") (EVar "q")) (EVar "p"))))
(DTypeSig true "authHolds" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authHolds" ((PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "authNorm") (EVar "lo"))) (DoLet false false (PVar "b") (EApp (EVar "authNorm") (EVar "hi"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "authSubN") (EVar "a")) (EVar "b")) (EApp (EVar "isNone") (EApp (EApp (EVar "pathReadingUnmet") (EVar "a")) (EVar "b")))))))
(DTypeSig false "operandsOf" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority"))))
(DFunDef false "operandsOf" ((PCon "AJoin" (PVar "ms"))) (EVar "ms"))
(DFunDef false "operandsOf" ((PVar "m")) (EListLit (EVar "m")))
(DTypeSig true "authExactTexts" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "authExactTexts" ((PVar "a")) (EApp (EApp (EVar "flatMap") (EVar "exactText")) (EApp (EVar "exactElements") (EVar "a"))))
(DTypeSig false "exactElements" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "exactElements" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EMatch (EApp (EVar "exactText") (EVar "p")) (arm (PList) () (EListLit)) (arm PWild () (EListLit (EVar "p"))))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EVar "flatMap") (EVar "exactElements")) (EVar "ms"))) (arm (PCon "AProduct" (PCons (PTuple PWild (PVar "v")) PWild)) () (EApp (EVar "exactElements") (EVar "v"))) (arm (POr (PCon "AVar" PWild) (PCon "AProduct" (PList))) () (EListLit))))
(DTypeSig true "authLostTexts" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))) (TyFun (TyFun (TyCon "Authority") (TyCon "Authority")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "authLostTexts" ((PVar "alike") (PVar "each") (PVar "before") (PVar "after")) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "exactElements") (EVar "after"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "heldAs") (EVar "alike")) (EVar "p"))) (EVar "kept")) (EListLit) (EApp (EVar "exactText") (EVar "p"))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EVar "exactElements") (EApp (EVar "each") (EVar "m"))))) (EApp (EVar "operandsOf") (EApp (EVar "authNorm") (EVar "before"))))))))
(DTypeSig false "heldAs" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))) (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool")))))
(DFunDef false "heldAs" ((PVar "alike") (PVar "p") (PVar "k")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "dsub") (EVar "p")) (EVar "k")) (EApp (EApp (EVar "dsub") (EVar "k")) (EVar "p"))) (EMatch (ETuple (EApp (EVar "exactText") (EVar "p")) (EApp (EVar "exactText") (EVar "k"))) (arm (PTuple (PList (PVar "s")) (PList (PVar "t"))) () (EApp (EApp (EVar "alike") (EVar "s")) (EVar "t"))) (arm PWild () (EVar "False")))))
(DTypeSig false "exactText" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exactText" ((PAs "p" (PCon "PPrefix" (PCon "Some" (PVar "s"))))) (EIf (EApp (EVar "isPatternParam") (EVar "p")) (EListLit) (EListLit (EVar "s"))))
(DFunDef false "exactText" ((PAs "p" (PCon "PPath" (PCon "Some" (PVar "s"))))) (EIf (EApp (EVar "isPatternParam") (EVar "p")) (EListLit) (EListLit (EVar "s"))))
(DFunDef false "exactText" ((PAs "p" (PCon "PProgram" (PCon "Some" (PVar "s"))))) (EIf (EApp (EVar "isPatternParam") (EVar "p")) (EListLit) (EListLit (EVar "s"))))
(DFunDef false "exactText" ((PCon "PProduct" (PCons (PTuple PWild (PVar "v")) PWild))) (EApp (EVar "exactText") (EVar "v")))
(DFunDef false "exactText" ((POr (PCon "PUnit") (PCon "PSet" PWild) (PCon "PPrefix" (PCon "None")) (PCon "PPath" (PCon "None")) (PCon "PProgram" (PCon "None")) (PCon "PProduct" (PList)))) (EListLit))
(DTypeSig false "isTextElement" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "isTextElement" ((PCon "PPrefix" (PCon "Some" PWild))) (EVar "True"))
(DFunDef false "isTextElement" (PWild) (EVar "False"))
(DTypeSig true "authSubN" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authSubN" ((PCon "AJoin" (PList)) PWild) (EVar "True"))
(DFunDef false "authSubN" ((PCon "AConst" (PVar "c")) (PCon "AConst" (PVar "d"))) (EApp (EApp (EVar "dsub") (EVar "c")) (EVar "d")))
(DFunDef false "authSubN" (PWild (PCon "AConst" (PVar "d"))) (EIf (EApp (EVar "isSubTop") (EVar "d")) (EVar "True") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "authSubN" ((PCon "AJoin" (PVar "ms")) (PVar "hi")) (EApp (EApp (EVar "allList") (ELam ((PVar "m")) (EApp (EApp (EVar "authSubN") (EVar "m")) (EVar "hi")))) (EVar "ms")))
(DFunDef false "authSubN" ((PCon "AVar" (PVar "v")) (PVar "hi")) (EIf (EApp (EVar "isSome") (EApp (EVar "authvarBound") (EVar "v"))) (EBinOp "||" (EApp (EApp (EVar "holdsVariable") (EVar "v")) (EVar "hi")) (EApp (EApp (EVar "authSubN") (EApp (EApp (EVar "optionOr") (EApp (EVar "AJoin") (EListLit))) (EApp (EVar "authvarBound") (EVar "v")))) (EVar "hi"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "authSubN" ((PCon "AProduct" (PVar "xs")) (PCon "AConst" (PCon "PProduct" (PVar "dx")))) (EApp (EApp (EVar "axesWithin") (EVar "xs")) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "AConst") (EApp (EVar "snd") (EVar "a")))))) (EVar "dx"))))
(DFunDef false "authSubN" (PWild (PCon "AConst" PWild)) (EVar "False"))
(DFunDef false "authSubN" ((PCon "AConst" (PVar "c")) (PCon "AJoin" (PVar "ms"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "authSubN") (EApp (EVar "AConst") (EVar "c")))) (EVar "ms")) (EApp (EApp (EVar "dsubAny") (EVar "c")) (EApp (EVar "constantsOf") (EVar "ms")))))
(DFunDef false "authSubN" ((PCon "AConst" (PCon "PProduct" (PVar "cx"))) (PCon "AProduct" (PVar "ys"))) (EApp (EApp (EVar "axesWithin") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "AConst") (EApp (EVar "snd") (EVar "a")))))) (EVar "cx"))) (EVar "ys")))
(DFunDef false "authSubN" ((PCon "AProduct" (PVar "xs")) (PCon "AProduct" (PVar "ys"))) (EApp (EApp (EVar "axesWithin") (EVar "xs")) (EVar "ys")))
(DFunDef false "authSubN" ((PVar "lo") (PCon "AJoin" (PVar "ms"))) (EApp (EApp (EVar "anyList") (EApp (EVar "authSubN") (EVar "lo"))) (EVar "ms")))
(DFunDef false "authSubN" ((PCon "AVar" (PVar "v")) (PCon "AVar" (PVar "w"))) (EBinOp "==" (EApp (EVar "authvarId") (EVar "v")) (EApp (EVar "authvarId") (EVar "w"))))
(DFunDef false "authSubN" (PWild PWild) (EVar "False"))
(DTypeSig true "authBeyond" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "authBeyond" ((PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "bound") (EApp (EVar "authNorm") (EVar "hi"))) (DoLet false false (PVar "operands") (EMatch (EApp (EVar "authNorm") (EVar "lo")) (arm (PCon "AJoin" (PVar "ms")) () (EVar "ms")) (arm (PVar "m") () (EListLit (EVar "m"))))) (DoLet false false (PVar "consts") (EMatch (EVar "bound") (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "constantsOf") (EVar "ms"))) (arm (PVar "m") () (EApp (EVar "constantsOf") (EListLit (EVar "m")))))) (DoLet false true (PVar "beyond") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AConst" (PVar "c")) () (EApp (EApp (EVar "map") (EVar "AConst")) (EApp (EApp (EVar "dresidue") (EVar "c")) (EVar "consts")))) (arm PWild () (EListLit (EVar "m")))))) (DoExpr (EApp (EApp (EVar "flatMap") (EVar "beyond")) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "authSubN") (EVar "m")) (EVar "bound"))))) (EVar "operands"))))))
(DTypeSig false "axesWithin" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyCon "Bool"))))
(DFunDef false "axesWithin" ((PVar "xs") (PVar "ys")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "xs")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ys"))) (EApp (EApp (EVar "allList") (ELam ((PVar "y")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "fst") (EVar "y"))) (EVar "xs")) (arm (PCon "Some" (PVar "x")) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EApp (EVar "authDomainTop") (EVar "x"))) (EApp (EVar "domainKey") (EApp (EVar "authDomainTop") (EApp (EVar "snd") (EVar "y"))))) (EApp (EApp (EVar "authSub") (EVar "x")) (EApp (EVar "snd") (EVar "y"))))) (arm (PCon "None") () (EVar "False"))))) (EVar "ys"))))
(DTypeSig true "authSplit" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority"))))))
(DFunDef false "authSplit" ((PVar "lo") (PVar "hi")) (EMatch (EApp (EVar "authNorm") (EVar "hi")) (arm (PCon "AProduct" (PVar "axes")) () (EBlock (DoLet false false (PVar "schema") (EApp (EVar "domainKey") (EApp (EVar "authDomainTop") (EApp (EVar "AProduct") (EVar "axes"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "projections") (EVar "schema")) (EVar "axes")) (EVar "lo")) (arm (PCon "Some" (PVar "parts")) () (EVar "parts")) (arm (PCon "None") () (EListLit (ETuple (EVar "lo") (EVar "hi")))))))) (arm PWild () (EListLit (ETuple (EVar "lo") (EVar "hi"))))))
(DTypeSig false "projections" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority"))))))))
(DFunDef false "projections" ((PVar "schema") (PVar "xs0") (PVar "lo")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Some") (EListLit))) (clause ((PCons (PTuple (PVar "name") (PVar "t")) (PVar "rest"))) (EMatch (ETuple (EApp (EApp (EApp (EVar "projectAxis") (EVar "schema")) (EVar "name")) (EVar "lo")) (EApp (EVar "go") (EVar "rest"))) (arm (PTuple (PCon "Some" (PVar "p")) (PCon "Some" (PVar "more"))) () (EApp (EVar "Some") (EBinOp "::" (ETuple (EVar "p") (EVar "t")) (EVar "more")))) (arm PWild () (EVar "None")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "projectAxis" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Authority"))))))
(DFunDef false "projectAxis" ((PVar "schema") (PVar "name") (PVar "lo0")) (ELetGroup ((lgb "go" (clause ((PVar "lo")) (EMatch (EApp (EVar "authNorm") (EVar "lo")) (arm (PCon "AJoin" (PList)) () (EApp (EVar "Some") (EApp (EVar "AJoin") (EListLit)))) (arm (PCon "AConst" (PAs "p" (PCon "PProduct" (PVar "ax")))) () (EIf (EBinOp "==" (EApp (EVar "domainKey") (EVar "p")) (EVar "schema")) (EApp (EApp (EVar "map") (EVar "AConst")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "ax"))) (EVar "None"))) (arm (PCon "AProduct" (PVar "axes")) () (EIf (EBinOp "==" (EApp (EVar "domainKey") (EApp (EVar "authDomainTop") (EApp (EVar "AProduct") (EVar "axes")))) (EVar "schema")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "axes")) (EVar "None"))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EMatch (ETuple (EVar "acc") (EApp (EVar "go") (EVar "m"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EApp (EVar "Some") (EApp (EApp (EVar "authJoin") (EVar "a")) (EVar "b")))) (arm PWild () (EVar "None"))))) (EApp (EVar "Some") (EApp (EVar "AJoin") (EListLit)))) (EVar "ms"))) (arm (POr (PCon "AVar" PWild) (PCon "AConst" PWild)) () (EVar "None")))))) (EApp (EVar "go") (EVar "lo0"))))
(DTypeSig false "constantsOf" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "constantsOf" ((PList)) (EListLit))
(DFunDef false "constantsOf" ((PCons (PCon "AConst" (PVar "p")) (PVar "ms"))) (EBinOp "::" (EVar "p") (EApp (EVar "constantsOf") (EVar "ms"))))
(DFunDef false "constantsOf" ((PCons PWild (PVar "ms"))) (EApp (EVar "constantsOf") (EVar "ms")))
(DTypeSig false "holdsVariable" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "holdsVariable" ((PVar "v") (PCon "AVar" (PVar "w"))) (EBinOp "==" (EApp (EVar "authvarId") (EVar "v")) (EApp (EVar "authvarId") (EVar "w"))))
(DFunDef false "holdsVariable" ((PVar "v") (PCon "AJoin" (PVar "ms"))) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsVariable") (EVar "v"))) (EVar "ms")))
(DFunDef false "holdsVariable" (PWild (POr (PCon "AConst" PWild) (PCon "AProduct" PWild))) (EVar "False"))
(DTypeSig true "renderAuthorityWith" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "Authority") (TyCon "String"))))
(DFunDef false "renderAuthorityWith" ((PVar "name") (PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AJoin" (PList)) () (ELit (LString " {}"))) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "drender") (EVar "p"))) (arm (PCon "AVar" (PVar "cell")) () (EBinOp "++" (ELit (LString " ")) (EApp (EVar "name") (EVar "cell")))) (arm (PCon "AJoin" (PVar "ms")) () (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EVar "map") (EApp (EVar "renderOperand") (EVar "name"))) (EVar "ms")))) (ELit (LString ")")))) (arm (PCon "AProduct" (PVar "axes")) () (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "renderTuple") (EVar "name")) (EVar "axes"))))))
(DTypeSig true "renderQualifierWith" (TyFun (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "Authority") (TyCon "String")))))
(DFunDef false "renderQualifierWith" ((PVar "labelOf") (PVar "name") (PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EMatch (EApp (EApp (EVar "labelledTerms") (EVar "labelOf")) (EVar "p")) (arm (PCon "Some" (PList (PVar "only"))) () (EVar "only")) (arm (PCon "Some" (PVar "terms")) () (EApp (EVar "joinedTerms") (EVar "terms"))) (arm (PCon "None") () (EMatch (EVar "p") (arm (POr (PCon "PSet" PWild) (PCon "PProduct" PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p"))))) (ELit (LString ")")))) (arm PWild () (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p")))))))) (arm (PCon "AJoin" (PAs "ms" (PCons PWild PWild))) ((GBool (EApp (EApp (EVar "allList") (EVar "isConst")) (EVar "ms")))) (EApp (EVar "joinedTerms") (EApp (EApp (EVar "flatMap") (EApp (EVar "operandTerms") (EVar "labelOf"))) (EVar "ms")))) (arm (PAs "other" (PCon "AProduct" PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "trimLeft") (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EVar "other"))))) (ELit (LString ")")))) (arm (PVar "other") () (EApp (EVar "trimLeft") (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EVar "other"))))))
(DTypeSig false "joinedTerms" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinedTerms" ((PVar "terms")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "terms")))) (ELit (LString ")"))))
(DTypeSig false "operandTerms" (TyFun (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "operandTerms" ((PVar "labelOf") (PCon "AConst" (PVar "p"))) (EApp (EApp (EVar "optionOr") (EListLit (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p"))))) (EApp (EApp (EVar "labelledTerms") (EVar "labelOf")) (EVar "p"))))
(DFunDef false "operandTerms" (PWild (PVar "a")) (EListLit (EApp (EVar "trimLeft") (EApp (EApp (EVar "renderAuthorityWith") (ELam (PWild) (ELit (LString "_")))) (EVar "a")))))
(DTypeSig false "labelledTerms" (TyFun (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "labelledTerms" ((PVar "labelOf") (PVar "p")) (EMatch (ETuple (EVar "p") (EApp (EVar "primaryTexts") (EVar "p"))) (arm (PTuple (PCon "PProduct" PWild) (PCon "None")) () (EVar "None")) (arm (PTuple (PCon "PProduct" PWild) (PCon "Some" (PVar "texts"))) () (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "drender") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))))) (ELit (LString ""))))) (EVar "texts")))) (EApp (EVar "labelOf") (EVar "p")))) (arm PWild ((GBool (EApp (EVar "isSubTop") (EVar "p")))) (EVar "None")) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "drender") (EVar "p")))) (ELit (LString "")))))) (EApp (EVar "labelOf") (EVar "p"))))))
(DTypeSig false "isConst" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "isConst" ((PCon "AConst" PWild)) (EVar "True"))
(DFunDef false "isConst" (PWild) (EVar "False"))
(DTypeSig false "renderOperand" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "Authority") (TyCon "String"))))
(DFunDef false "renderOperand" (PWild (PCon "AConst" (PVar "p"))) (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p"))))
(DFunDef false "renderOperand" ((PVar "name") (PCon "AVar" (PVar "cell"))) (EApp (EVar "name") (EVar "cell")))
(DFunDef false "renderOperand" ((PVar "name") (PCon "AProduct" (PVar "axes"))) (EApp (EApp (EVar "renderTuple") (EVar "name")) (EVar "axes")))
(DFunDef false "renderOperand" ((PVar "name") (PVar "a")) (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EVar "a")))
(DTypeSig false "renderTuple" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyCon "String"))))
(DFunDef false "renderTuple" ((PVar "name") (PVar "axes")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderAxisTerm") (EVar "name")) (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "authIsTop") (EApp (EVar "snd") (EVar "a")))))) (EVar "axes")))))
(DTypeSig false "renderAxisTerm" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "Authority") (TyCon "String"))))
(DFunDef false "renderAxisTerm" ((PVar "name") (PVar "t")) (EMatch (EApp (EVar "authNorm") (EVar "t")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "renderAxisVal") (EVar "p"))) (arm (PCon "AVar" (PVar "cell")) () (EApp (EVar "name") (EVar "cell"))) (arm (PCon "AJoin" (PList)) () (ELit (LString "{}"))) (arm (PCon "AJoin" (PVar "ms")) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EVar "map") (EApp (EVar "renderAxisTerm") (EVar "name"))) (EVar "ms")))) (ELit (LString ")")))) (arm (PCon "AProduct" (PVar "axes")) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "renderTuple") (EVar "name")) (EVar "axes"))) (ELit (LString ")"))))))
(DTypeSig true "authvarDefaultName" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")))
(DFunDef false "authvarDefaultName" ((PVar "cell")) (EMatch (EApp (EVar "authvarName") (EVar "cell")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBinOp "++" (ELit (LString "k")) (EApp (EVar "intToString") (EApp (EVar "authvarId") (EVar "cell")))))))
(DData Public "GrantShape" () ((variant "GrantTop" (ConPos)) (variant "GrantBottom" (ConPos)) (variant "GrantParts" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))) ())
(DTypeSig true "authGrantShape" (TyFun (TyCon "Authority") (TyCon "GrantShape")))
(DFunDef false "authGrantShape" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AJoin" (PList)) () (EVar "GrantBottom")) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EApp (EVar "grantJoin") (EVar "ms")) (EListLit)) (EListLit))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "grantJoin") (EListLit (EVar "other"))) (EListLit)) (EListLit)))))
(DTypeSig false "grantJoin" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "GrantShape")))))
(DFunDef false "grantJoin" ((PList) (PVar "elems") (PVar "vars")) (EApp (EApp (EVar "GrantParts") (EApp (EVar "reverseL") (EVar "elems"))) (EApp (EVar "reverseL") (EVar "vars"))))
(DFunDef false "grantJoin" ((PCons (PCon "AConst" (PVar "p")) (PVar "rest")) (PVar "elems") (PVar "vars")) (EIf (EApp (EVar "isSubTop") (EVar "p")) (EVar "GrantTop") (EApp (EApp (EApp (EVar "grantJoin") (EVar "rest")) (EBinOp "++" (EApp (EVar "reverseL") (EApp (EVar "paramElements") (EVar "p"))) (EVar "elems"))) (EVar "vars"))))
(DFunDef false "grantJoin" ((PCons (PCon "AVar" (PVar "cell")) (PVar "rest")) (PVar "elems") (PVar "vars")) (EApp (EApp (EApp (EVar "grantJoin") (EVar "rest")) (EVar "elems")) (EBinOp "::" (EVar "cell") (EVar "vars"))))
(DFunDef false "grantJoin" (PWild PWild PWild) (EVar "GrantTop"))
(DTypeSig false "paramElements" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "paramElements" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EListLit (EVar "s")))
(DFunDef false "paramElements" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EListLit (EVar "s")))
(DFunDef false "paramElements" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EListLit (EVar "s")))
(DFunDef false "paramElements" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EVar "xs"))
(DFunDef false "paramElements" ((PVar "p")) (EListLit (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "dsub" false) (mem "drender" false) (mem "isSubTop" false) (mem "subTopOf" false) (mem "extendParam" false) (mem "appendParam" false) (mem "extendClosedParam" false) (mem "unspelledParam" false) (mem "dantichain" false) (mem "dresidue" false) (mem "dsubAny" false) (mem "djoinN" false) (mem "setCardCap" false) (mem "productNorm" false) (mem "renderAxisVal" false) (mem "domainKey" false) (mem "orderKey" false) (mem "primaryTexts" false) (mem "retagParam" false) (mem "joinsInAnyGrouping" false) (mem "patternKeepsSuffix" false) (mem "patternCloseParam" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false) (mem "listLen" false) (mem "anyList" false) (mem "allList" false) (mem "dedupBy" false) (mem "filterList" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("string") ((mem "trimLeft" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DData Public "Authority" () ((variant "AConst" (ConPos (TyCon "Param"))) (variant "AVar" (ConPos (TyApp (TyCon "Ref") (TyCon "Authvar")))) (variant "AJoin" (ConPos (TyApp (TyCon "List") (TyCon "Authority")))) (variant "AProduct" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority")))))) ())
(DData Public "Authvar" () ((variant "AUnbound" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Param") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "AuthBinder")))) (variant "ALink" (ConPos (TyCon "Int") (TyCon "Param") (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Authority"))))) ())
(DData Public "AuthBinder" () ((variant "AuthBinder" (ConNamed (field "abName" (TyCon "String")) (field "abDomain" (TyCon "String")) (field "abBound" (TyApp (TyCon "Option") (TyCon "Authority")))))) ())
(DTypeSig true "plainBinder" (TyFun (TyCon "String") (TyCon "AuthBinder")))
(DFunDef false "plainBinder" ((PVar "n")) (ERecordCreate "AuthBinder" ((fa "abName" (EVar "n")) (fa "abDomain" (ELit (LString ""))) (fa "abBound" (EVar "None")))))
(DTypeSig true "withoutBound" (TyFun (TyCon "AuthBinder") (TyCon "AuthBinder")))
(DFunDef false "withoutBound" ((PVar "b")) (ERecordUpdate (EVar "b") ((fa "abBound" (EVar "None")))))
(DTypeSig true "authvarId" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Int")))
(DFunDef false "authvarId" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") PWild PWild PWild PWild) () (EVar "id")) (arm (PCon "ALink" (PVar "id") PWild PWild PWild) () (EVar "id"))))
(DTypeSig false "closedLevels" (TyCon "Int"))
(DFunDef false "closedLevels" () (ELit (LInt 1000000000)))
(DTypeSig true "closedLevel" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "closedLevel" ((PVar "owner")) (EBinOp "+" (EVar "closedLevels") (EVar "owner")))
(DTypeSig true "isClosedLevel" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isClosedLevel" ((PVar "level")) (EBinOp ">=" (EVar "level") (EVar "closedLevels")))
(DTypeSig true "scopeLevel" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "scopeLevel" ((PVar "level")) (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EBinOp "-" (EVar "level") (EVar "closedLevels")) (EVar "level")))
(DTypeSig true "authvarLevel" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Int")))
(DFunDef false "authvarLevel" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild (PVar "level") PWild PWild PWild) () (EVar "level")) (arm (PCon "ALink" PWild PWild (PVar "a") PWild) () (EApp (EVar "authLevelOf") (EVar "a")))))
(DTypeSig false "authLevelOf" (TyFun (TyCon "Authority") (TyCon "Int")))
(DFunDef false "authLevelOf" ((PCon "AVar" (PVar "cell"))) (EApp (EVar "authvarLevel") (EVar "cell")))
(DFunDef false "authLevelOf" ((PCon "AJoin" (PVar "ms"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EMethodRef "max") (EVar "acc")) (EApp (EVar "authLevelOf") (EVar "m"))))) (ELit (LInt 0))) (EVar "ms")))
(DFunDef false "authLevelOf" ((PCon "AProduct" (PVar "axes"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EMethodRef "max") (EVar "acc")) (EApp (EVar "authLevelOf") (EApp (EVar "snd") (EVar "a")))))) (ELit (LInt 0))) (EVar "axes")))
(DFunDef false "authLevelOf" ((PCon "AConst" PWild)) (ELit (LInt 0)))
(DTypeSig true "authvarDomain" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Param")))
(DFunDef false "authvarDomain" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild PWild (PVar "top") PWild PWild) () (EVar "top")) (arm (PCon "ALink" PWild (PVar "top") PWild PWild) () (EVar "top"))))
(DTypeSig true "authvarBinder" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "Option") (TyCon "AuthBinder"))))
(DFunDef false "authvarBinder" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild PWild PWild PWild (PVar "binder")) () (EVar "binder")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "None"))))
(DTypeSig true "authvarName" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "authvarName" ((PVar "cell")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "abName"))) (EApp (EVar "authvarBinder") (EVar "cell"))))
(DTypeSig true "authvarBound" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "Option") (TyCon "Authority"))))
(DFunDef false "authvarBound" ((PVar "cell")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "authvarBinder") (EVar "cell"))) (ELam ((PVar "b")) (EFieldAccess (EVar "b") "abBound"))))
(DTypeSig true "boundWithin" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "boundWithin" ((PVar "cell") (PVar "upper")) (EMatch (EApp (EVar "authvarBound") (EVar "cell")) (arm (PCon "Some" (PVar "bound")) () (EApp (EApp (EVar "authHolds") (EVar "bound")) (EVar "upper"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "boundAuthvar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit"))))
(DFunDef false "boundAuthvar" ((PVar "cell") (PVar "bound")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") (PCon "Some" (PVar "b"))) () (EBlock (DoLet false false (PVar "bounded") (ERecordUpdate (EVar "b") ((fa "abBound" (EApp (EVar "Some") (EApp (EVar "authNorm") (EVar "bound"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (EVar "bounded"))))))) (arm (POr (PCon "AUnbound" PWild PWild PWild PWild (PCon "None")) (PCon "ALink" PWild PWild PWild PWild)) () (ELit LUnit))))
(DTypeSig true "unboundAuthvar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Unit")))
(DFunDef false "unboundAuthvar" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") (PCon "Some" (PVar "b"))) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (EApp (EVar "withoutBound") (EVar "b")))))) (arm (POr (PCon "AUnbound" PWild PWild PWild PWild (PCon "None")) (PCon "ALink" PWild PWild PWild PWild)) () (ELit LUnit))))
(DTypeSig true "authvarIsPattern" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))
(DFunDef false "authvarIsPattern" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild PWild PWild (PVar "pat") PWild) () (EVar "pat")) (arm (PCon "ALink" PWild PWild (PVar "target") PWild) () (EApp (EVar "authIsPattern") (EVar "target")))))
(DTypeSig true "markAuthvarPattern" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Unit")))
(DFunDef false "markAuthvarPattern" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") PWild (PVar "name")) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "True")) (EVar "name")))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit))))
(DTypeSig true "linkAuthvar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit"))))
(DFunDef false "linkAuthvar" ((PVar "cell") (PVar "a")) (EBlock (DoLet false false (PVar "top") (EApp (EVar "authvarDomain") (EVar "cell"))) (DoLet false false (PVar "own") (EMatch (EVar "top") (arm (PCon "PUnit") () (EVar "a")) (arm PWild () (EApp (EApp (EVar "authInOrder") (EVar "top")) (EVar "a"))))) (DoLet false false (PVar "target") (EIf (EApp (EVar "authvarIsPattern") (EVar "cell")) (EApp (EApp (EVar "patternAbove") (EVar "top")) (EVar "own")) (EVar "own"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EVar "ALink") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "top")) (EVar "target")) (EApp (EVar "closedNorm") (EVar "target")))))))
(DTypeSig true "linkRefusedAuthvar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit"))))
(DFunDef false "linkRefusedAuthvar" ((PVar "cell") (PVar "a")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EVar "ALink") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "a")) (EApp (EVar "closedNorm") (EVar "a")))))
(DTypeSig false "patternAbove" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "patternAbove" ((PVar "top") (PVar "own")) (EBlock (DoLet false false (PVar "closed") (EApp (EVar "authPatternClose") (EVar "own"))) (DoExpr (EMatch (EApp (EApp (EVar "pathReadingUnmet") (EApp (EVar "authNorm") (EVar "own"))) (EApp (EVar "authNorm") (EVar "closed"))) (arm (PCon "Some" PWild) () (EApp (EVar "authTop") (EVar "top"))) (arm (PCon "None") () (EVar "closed"))))))
(DTypeSig false "hasOrder" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "hasOrder" ((POr (PCon "PPrefix" PWild) (PCon "PPath" PWild) (PCon "PProgram" PWild))) (EVar "True"))
(DFunDef false "hasOrder" ((POr (PCon "PUnit") (PCon "PSet" PWild) (PCon "PProduct" PWild))) (EVar "False"))
(DTypeSig true "authInOrder" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "authInOrder" ((PVar "top") (PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "AConst") (EApp (EApp (EVar "constInOrder") (EVar "top")) (EVar "p")))) (arm (PCon "AVar" (PVar "v")) () (EIf (EApp (EApp (EVar "foreignVar") (EVar "top")) (EVar "v")) (EApp (EVar "authTop") (EVar "top")) (EApp (EVar "AVar") (EVar "v")))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "authJoinAll") (EApp (EApp (EMethodRef "map") (EApp (EVar "authInOrder") (EVar "top"))) (EVar "ms")))) (arm (PAs "other" (PCon "AProduct" PWild)) () (EIf (EApp (EApp (EVar "domainsApart") (EVar "top")) (EApp (EVar "authDomainTop") (EVar "other"))) (EApp (EVar "authTop") (EVar "top")) (EVar "other")))))
(DTypeSig false "constInOrder" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Param"))))
(DFunDef false "constInOrder" ((PVar "top") (PVar "p")) (EIf (EApp (EApp (EVar "domainsApart") (EVar "top")) (EVar "p")) (EApp (EVar "subTopOf") (EVar "top")) (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "hasOrder") (EVar "p"))) (EBinOp "==" (EApp (EVar "orderKey") (EVar "p")) (EApp (EVar "orderKey") (EVar "top")))) (EVar "p") (EIf (EBinOp "||" (EApp (EVar "isSubTop") (EVar "p")) (EBinOp "/=" (EApp (EVar "orderKey") (EVar "p")) (ELit (LString "")))) (EApp (EVar "subTopOf") (EVar "top")) (EIf (EVar "otherwise") (EApp (EApp (EVar "retagParam") (EVar "top")) (EVar "p")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "foreignVar" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))))
(DFunDef false "foreignVar" ((PVar "top") (PVar "v")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "authvarDomain") (EVar "v"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "domainsApart") (EVar "top")) (EVar "own")) (EBinOp "&&" (EApp (EVar "hasOrder") (EVar "own")) (EBinOp "/=" (EApp (EVar "orderKey") (EVar "own")) (EApp (EVar "orderKey") (EVar "top"))))))))
(DTypeSig true "domainsApart" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "domainsApart" ((PCon "PUnit") PWild) (EVar "False"))
(DFunDef false "domainsApart" (PWild (PCon "PUnit")) (EVar "False"))
(DFunDef false "domainsApart" ((PCon "PProduct" (PVar "xs")) (PCon "PProduct" (PVar "ys"))) (EApp (EApp (EVar "axesApart") (EVar "xs")) (EVar "ys")))
(DFunDef false "domainsApart" ((PVar "p") (PVar "q")) (EBinOp "/=" (EApp (EVar "domainKey") (EVar "p")) (EApp (EVar "domainKey") (EVar "q"))))
(DTypeSig false "axesApart" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "Bool"))))
(DFunDef false "axesApart" ((PList) (PList)) (EVar "False"))
(DFunDef false "axesApart" ((PCons (PTuple (PVar "a") (PVar "p")) (PVar "xs")) (PCons (PTuple (PVar "b") (PVar "q")) (PVar "ys"))) (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EVar "a") (EVar "b")) (EApp (EApp (EVar "domainsApart") (EVar "p")) (EVar "q"))) (EApp (EApp (EVar "axesApart") (EVar "xs")) (EVar "ys"))))
(DFunDef false "axesApart" (PWild PWild) (EVar "True"))
(DTypeSig true "authOpenTextVars" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "authOpenTextVars" ((PVar "top") (PVar "a")) (EIf (EBinOp "==" (EApp (EVar "orderKey") (EVar "top")) (ELit (LString ""))) (EListLit) (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EVar "textOrder") (EApp (EVar "authvarDomain") (EVar "v"))))) (EApp (EVar "authVars") (EApp (EVar "authNorm") (EVar "a"))))))
(DTypeSig false "textOrder" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "textOrder" ((PVar "top")) (EBinOp "&&" (EApp (EVar "hasOrder") (EVar "top")) (EBinOp "==" (EApp (EVar "orderKey") (EVar "top")) (ELit (LString "")))))
(DTypeSig true "authUnknownTextVars" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "authUnknownTextVars" ((PVar "top") (PVar "a")) (EIf (EBinOp "==" (EApp (EVar "orderKey") (EVar "top")) (ELit (LString ""))) (EListLit) (EApp (EVar "unknownText") (EVar "a"))))
(DTypeSig false "unknownText" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))
(DFunDef false "unknownText" ((PCon "AVar" (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild PWild (PVar "own") PWild PWild) () (EIf (EApp (EVar "textOrder") (EVar "own")) (EListLit (EVar "cell")) (EListLit))) (arm (PCon "ALink" PWild (PVar "own") (PCon "AJoin" (PList)) PWild) () (EIf (EApp (EVar "textOrder") (EVar "own")) (EListLit (EVar "cell")) (EListLit))) (arm (PCon "ALink" PWild PWild (PVar "target") PWild) () (EApp (EVar "unknownText") (EVar "target")))))
(DFunDef false "unknownText" ((PCon "AJoin" (PVar "ms"))) (EApp (EApp (EDictApp "flatMap") (EVar "unknownText")) (EVar "ms")))
(DFunDef false "unknownText" ((PCon "AProduct" (PVar "axes"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "ax")) (EApp (EVar "unknownText") (EApp (EVar "snd") (EVar "ax"))))) (EVar "axes")))
(DFunDef false "unknownText" ((PCon "AConst" PWild)) (EListLit))
(DTypeSig true "authOrder" (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "authOrder" ((PVar "a")) (EBlock (DoLet false false (PVar "top") (EApp (EVar "authDomainTop") (EApp (EVar "authNorm") (EVar "a")))) (DoExpr (EIf (EApp (EVar "hasOrder") (EVar "top")) (EApp (EVar "Some") (EApp (EVar "orderKey") (EVar "top"))) (EVar "None")))))
(DTypeSig true "authPatternClose" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authPatternClose" ((PVar "a")) (EApp (EApp (EApp (EVar "mapConstants") (EVar "patternCloseParam")) (ELam (PWild) (EVar "True"))) (EVar "a")))
(DTypeSig true "authIsPattern" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "authIsPattern" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "isPatternParam") (EVar "p"))) (arm (PCon "AVar" (PVar "cell")) () (EApp (EVar "authvarIsPattern") (EVar "cell"))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EVar "allList") (EVar "authIsPattern")) (EVar "ms"))) (arm (PCon "AProduct" (PCons (PTuple PWild (PVar "t")) PWild)) () (EApp (EVar "authIsPattern") (EVar "t"))) (arm (PCon "AProduct" (PList)) () (EVar "True"))))
(DTypeSig true "isPatternParam" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "isPatternParam" ((PVar "p")) (EApp (EApp (EVar "dsub") (EApp (EVar "extendParam") (EVar "p"))) (EVar "p")))
(DTypeSig true "authTop" (TyFun (TyCon "Param") (TyCon "Authority")))
(DFunDef false "authTop" ((PVar "top")) (EApp (EVar "AConst") (EApp (EVar "subTopOf") (EVar "top"))))
(DTypeSig true "authExtend" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authExtend" ((PVar "a")) (EApp (EApp (EApp (EVar "mapConstants") (EVar "extendParam")) (ELam (PWild) (EVar "True"))) (EVar "a")))
(DTypeSig true "authExtendClosed" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authExtendClosed" ((PVar "a")) (EApp (EApp (EApp (EVar "mapConstants") (EVar "extendClosedParam")) (ELam (PWild) (EVar "True"))) (EVar "a")))
(DTypeSig true "authUnspelled" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authUnspelled" ((PVar "a")) (EApp (EApp (EApp (EVar "mapTerms") (EVar "unspelledParam")) (ELam ((PVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell"))))) (EVar "a")))
(DTypeSig true "authCoversSpelling" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authCoversSpelling" ((PVar "part") (PVar "joined")) (EApp (EApp (EVar "coversSpelling") (EApp (EVar "constantsIn") (EVar "part"))) (EVar "joined")))
(DTypeSig true "authAppendCovers" (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authAppendCovers" ((PVar "text") (PVar "a")) (EApp (EApp (EVar "coversSpelling") (EApp (EApp (EMethodRef "map") (EApp (EVar "appendParam") (EVar "text"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPatternParam") (EVar "p"))))) (EApp (EVar "constantsIn") (EVar "a"))))) (EApp (EApp (EVar "authAppendSeen") (EVar "text")) (EVar "a"))))
(DTypeSig true "authRetagCovers" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authRetagCovers" ((PVar "top") (PVar "a")) (EApp (EApp (EVar "coversSpelling") (EApp (EApp (EMethodRef "map") (EApp (EVar "retagParam") (EVar "top"))) (EApp (EVar "constantsIn") (EVar "a")))) (EApp (EApp (EVar "authRetag") (EVar "top")) (EVar "a"))))
(DTypeSig false "coversSpelling" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "coversSpelling" ((PVar "elements") (PVar "joined")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "filterList") (EVar "isPatternParam")) (EApp (EVar "constantsIn") (EVar "joined")))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isPatternParam") (EVar "c"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "j")) (EBinOp "&&" (EApp (EApp (EVar "dsub") (EVar "c")) (EVar "j")) (EApp (EVar "not") (EApp (EApp (EVar "dsub") (EApp (EVar "extendParam") (EVar "c"))) (EVar "j")))))) (EVar "held"))))) (EVar "elements")))))
(DTypeSig false "constantsIn" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "constantsIn" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EListLit (EVar "p"))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "constantsOf") (EVar "ms"))) (arm (PCon "AVar" PWild) () (EListLit)) (arm (PCon "AProduct" PWild) () (EListLit))))
(DTypeSig true "authHoldSuffix" (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "authHoldSuffix" ((PVar "suffix") (PVar "a")) (EApp (EApp (EApp (EVar "mapTerms") (ELam ((PVar "p")) (EIf (EApp (EVar "isPatternParam") (EVar "p")) (EApp (EApp (EVar "appendParam") (EVar "suffix")) (EVar "p")) (EVar "p")))) (ELam ((PVar "cell")) (EIf (EBinOp "&&" (EApp (EVar "authvarIsPattern") (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "patternKeepsSuffix") (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "suffix")))) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell"))) (EApp (EVar "AVar") (EVar "cell"))))) (EVar "a")))
(DTypeSig true "authAppendSeen" (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "authAppendSeen" ((PVar "text") (PVar "a")) (EApp (EApp (EApp (EVar "mapConstants") (ELam ((PVar "p")) (EIf (EApp (EVar "isPatternParam") (EVar "p")) (EVar "p") (EApp (EApp (EVar "appendParam") (EVar "text")) (EVar "p"))))) (ELam (PWild) (EVar "True"))) (EVar "a")))
(DTypeSig false "mapConstants" (TyFun (TyFun (TyCon "Param") (TyCon "Param")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "mapConstants" ((PVar "f") (PVar "keeps") (PVar "a")) (EApp (EApp (EApp (EVar "mapTerms") (EVar "f")) (ELam ((PVar "cell")) (EIf (EBinOp "&&" (EApp (EVar "authvarIsPattern") (EVar "cell")) (EApp (EVar "keeps") (EVar "cell"))) (EApp (EVar "AVar") (EVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))))) (EVar "a")))
(DTypeSig false "mapTerms" (TyFun (TyFun (TyCon "Param") (TyCon "Param")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Authority")) (TyFun (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "mapTerms" ((PVar "f") (PVar "onVar") (PVar "a")) (ELetGroup ((lgb "go" (clause ((PVar "term")) (EMatch (EApp (EVar "authNorm") (EVar "term")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "AConst") (EApp (EVar "f") (EVar "p")))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "authJoinAll") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "ms")))) (arm (PCon "AProduct" (PCons (PTuple (PVar "name") (PVar "t")) (PVar "rest"))) () (EApp (EVar "authNorm") (EApp (EVar "AProduct") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "go") (EVar "t"))) (EVar "rest"))))) (arm (PCon "AVar" (PVar "cell")) () (EApp (EVar "onVar") (EVar "cell"))) (arm (PVar "v") () (EVar "v")))))) (EApp (EVar "go") (EVar "a"))))
(DTypeSig true "authDomainTop" (TyFun (TyCon "Authority") (TyCon "Param")))
(DFunDef false "authDomainTop" ((PCon "AConst" (PVar "p"))) (EApp (EVar "subTopOf") (EVar "p")))
(DFunDef false "authDomainTop" ((PCon "AVar" (PVar "cell"))) (EApp (EVar "authvarDomain") (EVar "cell")))
(DFunDef false "authDomainTop" ((PCon "AProduct" (PVar "axes"))) (EApp (EVar "PProduct") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "authDomainTop") (EApp (EVar "snd") (EVar "a")))))) (EVar "axes"))))
(DFunDef false "authDomainTop" ((PCon "AJoin" (PVar "ms"))) (EMatch (EApp (EVar "filterVars") (EVar "ms")) (arm (PCons (PVar "v") PWild) () (EApp (EVar "authDomainTop") (EVar "v"))) (arm (PList) () (EMatch (EVar "ms") (arm (PCons (PVar "m") PWild) () (EApp (EVar "authDomainTop") (EVar "m"))) (arm (PList) () (EVar "PUnit"))))))
(DTypeSig false "filterVars" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyCon "List") (TyCon "Authority"))))
(DFunDef false "filterVars" ((PList)) (EListLit))
(DFunDef false "filterVars" ((PCons (PCon "AVar" (PVar "c")) (PVar "ms"))) (EBinOp "::" (EApp (EVar "AVar") (EVar "c")) (EApp (EVar "filterVars") (EVar "ms"))))
(DFunDef false "filterVars" ((PCons PWild (PVar "ms"))) (EApp (EVar "filterVars") (EVar "ms")))
(DTypeSig true "authNorm" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authNorm" ((PCon "AVar" (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild (PCon "Some" (PVar "normed"))) () (EVar "normed")) (arm (PCon "ALink" PWild PWild (PVar "target") (PCon "None")) () (EApp (EVar "authNorm") (EApp (EApp (EVar "shortenLink") (EVar "cell")) (EVar "target")))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EApp (EVar "AVar") (EVar "cell")))))
(DFunDef false "authNorm" ((PVar "a")) (EBlock (DoLet false false (PTuple (PVar "consts") (PVar "tuples") (PVar "vars")) (EApp (EApp (EVar "collect") (EListLit (EVar "a"))) (EApp (EApp (EApp (EVar "Parts") (EListLit)) (EListLit)) (EVar "M.empty")))) (DoExpr (EApp (EApp (EApp (EVar "normParts") (EVar "consts")) (EVar "tuples")) (EVar "vars")))))
(DTypeSig false "shortenLink" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "shortenLink" ((PVar "cell") (PAs "target" (PCon "AVar" (PVar "next")))) (EMatch (EUnOp "!" (EVar "next")) (arm (PCon "ALink" PWild PWild (PAs "beyond" (PCon "AVar" PWild)) (PCon "None")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EVar "ALink") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "beyond")) (EVar "None")))) (DoExpr (EVar "beyond")))) (arm PWild () (EVar "target"))))
(DFunDef false "shortenLink" (PWild (PVar "target")) (EVar "target"))
(DTypeSig false "closedNorm" (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Authority"))))
(DFunDef false "closedNorm" ((PCon "AVar" (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild (PAs "normed" (PCon "Some" PWild))) () (EVar "normed")) (arm (PCon "ALink" PWild PWild (PVar "target") (PCon "None")) () (EApp (EVar "closedNorm") (EApp (EApp (EVar "shortenLink") (EVar "cell")) (EVar "target")))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "None"))))
(DFunDef false "closedNorm" ((PVar "a")) (EMatch (EApp (EApp (EVar "collect") (EListLit (EVar "a"))) (EApp (EApp (EApp (EVar "Parts") (EListLit)) (EListLit)) (EVar "M.empty"))) (arm (PTuple (PVar "consts") (PList) (PVar "vars")) ((GBool (EApp (EVar "M.isEmpty") (EVar "vars")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "normParts") (EVar "consts")) (EListLit)) (EVar "vars")))) (arm PWild () (EVar "None"))))
(DTypeSig true "authNormVars" (TyFun (TyCon "Authority") (TyTuple (TyCon "Authority") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "authNormVars" ((PVar "a")) (EMatch (EApp (EVar "closedNorm") (EVar "a")) (arm (PCon "Some" (PVar "normed")) () (ETuple (EVar "normed") (EListLit))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "normed") (EApp (EVar "authNorm") (EVar "a"))) (DoExpr (ETuple (EVar "normed") (EApp (EVar "authVars") (EVar "normed"))))))))
(DTypeSig false "normParts" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Authority")))))
(DFunDef false "normParts" ((PVar "consts") (PVar "tuples") (PVar "vars")) (EMatch (EApp (EVar "dantichain") (EVar "consts")) (arm (PList (PVar "c")) () (EIf (EApp (EVar "isSubTop") (EVar "c")) (EApp (EVar "AConst") (EVar "c")) (EApp (EApp (EApp (EVar "assemble") (EListLit (EVar "c"))) (EVar "tuples")) (EVar "vars")))) (arm (PVar "cs") () (EApp (EApp (EApp (EVar "assemble") (EVar "cs")) (EVar "tuples")) (EVar "vars")))))
(DData Private "Parts" () ((variant "Parts" (ConPos (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar")))))) ())
(DTypeSig false "collect" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyFun (TyCon "Parts") (TyTuple (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "collect" ((PList) (PCon "Parts" (PVar "consts") (PVar "tuples") (PVar "vars"))) (ETuple (EVar "consts") (EApp (EVar "reverseL") (EVar "tuples")) (EVar "vars")))
(DFunDef false "collect" ((PCons (PCon "AConst" (PVar "p")) (PVar "rest")) (PCon "Parts" (PVar "consts") (PVar "tuples") (PVar "vars"))) (EApp (EApp (EVar "collect") (EVar "rest")) (EApp (EApp (EApp (EVar "Parts") (EBinOp "::" (EVar "p") (EVar "consts"))) (EVar "tuples")) (EVar "vars"))))
(DFunDef false "collect" ((PCons (PCon "AVar" (PVar "cell")) (PVar "rest")) (PCon "Parts" (PVar "consts") (PVar "tuples") (PVar "vars"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild (PVar "target") (PCon "None")) () (EApp (EApp (EVar "collect") (EBinOp "::" (EApp (EApp (EVar "shortenLink") (EVar "cell")) (EVar "target")) (EVar "rest"))) (EApp (EApp (EApp (EVar "Parts") (EVar "consts")) (EVar "tuples")) (EVar "vars")))) (arm (PCon "ALink" PWild PWild (PVar "target") PWild) () (EApp (EApp (EVar "collect") (EBinOp "::" (EVar "target") (EVar "rest"))) (EApp (EApp (EApp (EVar "Parts") (EVar "consts")) (EVar "tuples")) (EVar "vars")))) (arm (PCon "AUnbound" (PVar "id") PWild PWild PWild PWild) () (EApp (EApp (EVar "collect") (EVar "rest")) (EApp (EApp (EApp (EVar "Parts") (EVar "consts")) (EVar "tuples")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EVar "vars")))))))
(DFunDef false "collect" ((PCons (PCon "AJoin" (PVar "ms")) (PVar "rest")) (PVar "parts")) (EApp (EApp (EVar "collect") (EBinOp "++" (EVar "ms") (EVar "rest"))) (EVar "parts")))
(DFunDef false "collect" ((PCons (PCon "AProduct" (PVar "axes")) (PVar "rest")) (PCon "Parts" (PVar "consts") (PVar "tuples") (PVar "vars"))) (EMatch (EApp (EVar "productTerm") (EVar "axes")) (arm (PCon "AProduct" (PVar "normed")) () (EApp (EApp (EVar "collect") (EVar "rest")) (EApp (EApp (EApp (EVar "Parts") (EVar "consts")) (EBinOp "::" (EApp (EVar "AProduct") (EVar "normed")) (EVar "tuples"))) (EVar "vars")))) (arm (PVar "other") () (EApp (EApp (EVar "collect") (EBinOp "::" (EVar "other") (EVar "rest"))) (EApp (EApp (EApp (EVar "Parts") (EVar "consts")) (EVar "tuples")) (EVar "vars"))))))
(DTypeSig false "productTerm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyCon "Authority")))
(DFunDef false "productTerm" ((PVar "axes")) (EBlock (DoLet false false (PVar "normed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "authNorm") (EApp (EVar "snd") (EVar "a")))))) (EVar "axes"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "isEmptyAuth") (EApp (EVar "snd") (EVar "a"))))) (EVar "normed")) (EApp (EVar "AJoin") (EListLit)) (EMatch (EApp (EVar "axisConstants") (EVar "normed")) (arm (PCon "Some" (PVar "choices")) () (EApp (EVar "AJoin") (EApp (EApp (EMethodRef "map") (ELam ((PVar "ax")) (EApp (EVar "AConst") (EApp (EVar "productNorm") (EVar "ax"))))) (EVar "choices")))) (arm (PCon "None") () (EApp (EVar "AProduct") (EVar "normed"))))))))
(DTypeSig true "isEmptyAuth" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "isEmptyAuth" ((PCon "AJoin" (PList))) (EVar "True"))
(DFunDef false "isEmptyAuth" (PWild) (EVar "False"))
(DTypeSig false "axisConstants" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))))
(DFunDef false "axisConstants" ((PList)) (EApp (EVar "Some") (EListLit (EListLit))))
(DFunDef false "axisConstants" ((PCons (PTuple (PVar "name") (PVar "t")) (PVar "rest"))) (EMatch (ETuple (EApp (EVar "authConsts") (EVar "t")) (EApp (EVar "axisConstants") (EVar "rest"))) (arm (PTuple (PCon "Some" (PVar "ps")) (PCon "Some" (PVar "tails"))) () (EApp (EVar "Some") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "name") (EVar "p")) (EVar "$sec$s")))) (EVar "tails")))) (EVar "ps")))) (arm PWild () (EVar "None"))))
(DTypeSig false "assemble" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Authority")))))
(DFunDef false "assemble" ((PVar "consts") (PVar "tuples") (PVar "vars")) (EMatch (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "AConst")) (EVar "consts")) (EApp (EApp (EVar "dedupBy") (EVar "termKey")) (EVar "tuples"))) (EApp (EApp (EMethodRef "map") (EVar "AVar")) (EApp (EVar "M.values") (EVar "vars")))) (arm (PList) () (EApp (EVar "AJoin") (EListLit))) (arm (PList (PVar "m")) () (EVar "m")) (arm (PVar "ms") () (EApp (EVar "AJoin") (EVar "ms")))))
(DTypeSig false "termKey" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "termKey" ((PCon "AProduct" (PVar "axes"))) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderAxisTerm") (ELam ((PVar "cell")) (EBinOp "++" (ELit (LString "#")) (EApp (EVar "intToString") (EApp (EVar "authvarId") (EVar "cell")))))) (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EVar "axes"))))
(DFunDef false "termKey" (PWild) (ELit (LString "")))
(DTypeSig true "authRetag" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "authRetag" ((PVar "top") (PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "AConst") (EApp (EApp (EVar "retagParam") (EVar "top")) (EVar "p")))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "authJoinAll") (EApp (EApp (EMethodRef "map") (EApp (EVar "authRetag") (EVar "top"))) (EVar "ms")))) (arm (PAs "other" (POr (PCon "AVar" PWild) (PCon "AProduct" PWild))) () (EVar "other"))))
(DTypeSig true "authWidenValue" (TyFun (TyCon "Authority") (TyCon "Authority")))
(DFunDef false "authWidenValue" ((PVar "a")) (EBlock (DoLet false false (PTuple (PVar "consts") (PVar "tuples") (PVar "vars")) (EApp (EApp (EVar "collect") (EListLit (EVar "a"))) (EApp (EApp (EApp (EVar "Parts") (EListLit)) (EListLit)) (EVar "M.empty")))) (DoLet false false (PVar "cs") (EApp (EVar "dantichain") (EVar "consts"))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "cs")) (EVar "setCardCap")) (EApp (EApp (EApp (EVar "assemble") (EListLit (EApp (EApp (EApp (EMethodRef "fold") (EVar "djoinN")) (EApp (EVar "headOr") (EVar "cs"))) (EVar "cs")))) (EVar "tuples")) (EVar "vars")) (EApp (EVar "authNorm") (EVar "a"))))))
(DTypeSig false "headOr" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "Param")))
(DFunDef false "headOr" ((PCons (PVar "p") PWild)) (EVar "p"))
(DFunDef false "headOr" ((PList)) (EVar "PUnit"))
(DTypeSig true "authJoin" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "authJoin" ((PVar "a") (PVar "b")) (EApp (EVar "authNorm") (EApp (EVar "AJoin") (EListLit (EVar "a") (EVar "b")))))
(DTypeSig true "authJoinAll" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyCon "Authority")))
(DFunDef false "authJoinAll" ((PVar "ms")) (EApp (EVar "authNorm") (EApp (EVar "AJoin") (EVar "ms"))))
(DTypeSig true "authJoinOnto" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyCon "Authority")))
(DFunDef false "authJoinOnto" ((PVar "ms")) (EBlock (DoLet false false (PTuple (PVar "consts") (PVar "tuples") (PVar "vars")) (EApp (EApp (EVar "collect") (EVar "ms")) (EApp (EApp (EApp (EVar "Parts") (EListLit)) (EListLit)) (EVar "M.empty")))) (DoExpr (EIf (EApp (EVar "joinsInAnyGrouping") (EVar "consts")) (EApp (EApp (EApp (EVar "normParts") (EVar "consts")) (EVar "tuples")) (EVar "vars")) (EMatch (EApp (EVar "reverseL") (EVar "ms")) (arm (PList) () (EApp (EVar "AJoin") (EListLit))) (arm (PCons (PVar "m") (PVar "earlier")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "authJoin") (EVar "x")) (EVar "acc")))) (EVar "m")) (EVar "earlier"))))))))
(DTypeSig true "authConsts" (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "authConsts" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "Some") (EListLit (EVar "p")))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EVar "allConsts") (EVar "ms")) (EListLit))) (arm PWild () (EVar "None"))))
(DTypeSig false "allConsts" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Param"))))))
(DFunDef false "allConsts" ((PList) (PVar "acc")) (EApp (EVar "Some") (EApp (EVar "reverseL") (EVar "acc"))))
(DFunDef false "allConsts" ((PCons (PCon "AConst" (PVar "p")) (PVar "ms")) (PVar "acc")) (EApp (EApp (EVar "allConsts") (EVar "ms")) (EBinOp "::" (EVar "p") (EVar "acc"))))
(DFunDef false "allConsts" (PWild PWild) (EVar "None"))
(DTypeSig true "authIsTop" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "authIsTop" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "isSubTop") (EVar "p"))) (arm PWild () (EVar "False"))))
(DTypeSig true "authVars" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))
(DFunDef false "authVars" ((PVar "a")) (EApp (EVar "M.values") (EApp (EApp (EVar "varsInto") (EVar "a")) (EVar "M.empty"))))
(DTypeSig false "varsInto" (TyFun (TyCon "Authority") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "varsInto" ((PVar "a") (PVar "acc")) (EBlock (DoLet false false (PTuple PWild (PVar "tuples") (PVar "vars")) (EApp (EApp (EVar "collect") (EListLit (EVar "a"))) (EApp (EApp (EApp (EVar "Parts") (EListLit)) (EListLit)) (EVar "M.empty")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "t")) (EMatch (EVar "t") (arm (PCon "AProduct" (PVar "axes")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m2") (PVar "ax")) (EApp (EApp (EVar "varsInto") (EApp (EVar "snd") (EVar "ax"))) (EVar "m2")))) (EVar "m")) (EVar "axes"))) (arm PWild () (EVar "m"))))) (EApp (EApp (EVar "M.union") (EVar "vars")) (EVar "acc"))) (EVar "tuples")))))
(DTypeSig true "authElements" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority"))))
(DFunDef false "authElements" ((PVar "q")) (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AJoin" (PVar "members")) () (EVar "members")) (arm (PVar "other") () (EListLit (EVar "other")))))
(DTypeSig true "authHasVars" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "authHasVars" ((PVar "a")) (EMatch (EApp (EVar "authVars") (EVar "a")) (arm (PList) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig true "authSub" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authSub" ((PVar "lo") (PVar "hi")) (EApp (EApp (EVar "authSubN") (EApp (EVar "authNorm") (EVar "lo"))) (EApp (EVar "authNorm") (EVar "hi"))))
(DTypeSig true "pathReadingUnmet" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Authority")))))
(DFunDef false "pathReadingUnmet" ((PVar "lo") (PVar "hi")) (EIf (EApp (EApp (EVar "anyList") (EVar "isTextElement")) (EApp (EVar "constantsOf") (EApp (EVar "operandsOf") (EVar "hi")))) (EBlock (DoLet false false (PVar "asPath") (EApp (EApp (EVar "authRetag") (EApp (EVar "PPath") (EVar "None"))) (EVar "hi"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "authSubN") (EVar "lo")) (EVar "hi")) (EApp (EVar "not") (EApp (EApp (EVar "authSubN") (EVar "lo")) (EVar "asPath")))) (EApp (EVar "Some") (EVar "asPath")) (EVar "None")))) (EVar "None")))
(DTypeSig true "authPathBeyond" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "authPathBeyond" ((PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "bound") (EApp (EVar "authNorm") (EVar "hi"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "isSome") (EApp (EApp (EVar "pathReadingUnmet") (EVar "m")) (EVar "bound"))))) (EApp (EVar "operandsOf") (EApp (EVar "authNorm") (EVar "lo")))))))
(DTypeSig true "authUnheldTexts" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "authUnheldTexts" ((PVar "a")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EMatch (EApp (EApp (EVar "pathReadingUnmet") (EVar "m")) (EApp (EVar "authNorm") (EApp (EVar "authPatternClose") (EVar "m")))) (arm (PCon "Some" (PVar "asPath")) () (EListLit (ETuple (EVar "m") (EVar "asPath")))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "operandsOf") (EApp (EVar "authNorm") (EVar "a")))))
(DTypeSig true "authEqual" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authEqual" ((PVar "p") (PVar "q")) (EBinOp "&&" (EApp (EApp (EVar "authHolds") (EVar "p")) (EVar "q")) (EApp (EApp (EVar "authHolds") (EVar "q")) (EVar "p"))))
(DTypeSig true "authHolds" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authHolds" ((PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "authNorm") (EVar "lo"))) (DoLet false false (PVar "b") (EApp (EVar "authNorm") (EVar "hi"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "authSubN") (EVar "a")) (EVar "b")) (EApp (EVar "isNone") (EApp (EApp (EVar "pathReadingUnmet") (EVar "a")) (EVar "b")))))))
(DTypeSig false "operandsOf" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority"))))
(DFunDef false "operandsOf" ((PCon "AJoin" (PVar "ms"))) (EVar "ms"))
(DFunDef false "operandsOf" ((PVar "m")) (EListLit (EVar "m")))
(DTypeSig true "authExactTexts" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "authExactTexts" ((PVar "a")) (EApp (EApp (EDictApp "flatMap") (EVar "exactText")) (EApp (EVar "exactElements") (EVar "a"))))
(DTypeSig false "exactElements" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "exactElements" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EMatch (EApp (EVar "exactText") (EVar "p")) (arm (PList) () (EListLit)) (arm PWild () (EListLit (EVar "p"))))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EDictApp "flatMap") (EVar "exactElements")) (EVar "ms"))) (arm (PCon "AProduct" (PCons (PTuple PWild (PVar "v")) PWild)) () (EApp (EVar "exactElements") (EVar "v"))) (arm (POr (PCon "AVar" PWild) (PCon "AProduct" (PList))) () (EListLit))))
(DTypeSig true "authLostTexts" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))) (TyFun (TyFun (TyCon "Authority") (TyCon "Authority")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "authLostTexts" ((PVar "alike") (PVar "each") (PVar "before") (PVar "after")) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "exactElements") (EVar "after"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "heldAs") (EVar "alike")) (EVar "p"))) (EVar "kept")) (EListLit) (EApp (EVar "exactText") (EVar "p"))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EVar "exactElements") (EApp (EDictApp "each") (EVar "m"))))) (EApp (EVar "operandsOf") (EApp (EVar "authNorm") (EVar "before"))))))))
(DTypeSig false "heldAs" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))) (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool")))))
(DFunDef false "heldAs" ((PVar "alike") (PVar "p") (PVar "k")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "dsub") (EVar "p")) (EVar "k")) (EApp (EApp (EVar "dsub") (EVar "k")) (EVar "p"))) (EMatch (ETuple (EApp (EVar "exactText") (EVar "p")) (EApp (EVar "exactText") (EVar "k"))) (arm (PTuple (PList (PVar "s")) (PList (PVar "t"))) () (EApp (EApp (EVar "alike") (EVar "s")) (EVar "t"))) (arm PWild () (EVar "False")))))
(DTypeSig false "exactText" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exactText" ((PAs "p" (PCon "PPrefix" (PCon "Some" (PVar "s"))))) (EIf (EApp (EVar "isPatternParam") (EVar "p")) (EListLit) (EListLit (EVar "s"))))
(DFunDef false "exactText" ((PAs "p" (PCon "PPath" (PCon "Some" (PVar "s"))))) (EIf (EApp (EVar "isPatternParam") (EVar "p")) (EListLit) (EListLit (EVar "s"))))
(DFunDef false "exactText" ((PAs "p" (PCon "PProgram" (PCon "Some" (PVar "s"))))) (EIf (EApp (EVar "isPatternParam") (EVar "p")) (EListLit) (EListLit (EVar "s"))))
(DFunDef false "exactText" ((PCon "PProduct" (PCons (PTuple PWild (PVar "v")) PWild))) (EApp (EVar "exactText") (EVar "v")))
(DFunDef false "exactText" ((POr (PCon "PUnit") (PCon "PSet" PWild) (PCon "PPrefix" (PCon "None")) (PCon "PPath" (PCon "None")) (PCon "PProgram" (PCon "None")) (PCon "PProduct" (PList)))) (EListLit))
(DTypeSig false "isTextElement" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "isTextElement" ((PCon "PPrefix" (PCon "Some" PWild))) (EVar "True"))
(DFunDef false "isTextElement" (PWild) (EVar "False"))
(DTypeSig true "authSubN" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authSubN" ((PCon "AJoin" (PList)) PWild) (EVar "True"))
(DFunDef false "authSubN" ((PCon "AConst" (PVar "c")) (PCon "AConst" (PVar "d"))) (EApp (EApp (EVar "dsub") (EVar "c")) (EVar "d")))
(DFunDef false "authSubN" (PWild (PCon "AConst" (PVar "d"))) (EIf (EApp (EVar "isSubTop") (EVar "d")) (EVar "True") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "authSubN" ((PCon "AJoin" (PVar "ms")) (PVar "hi")) (EApp (EApp (EVar "allList") (ELam ((PVar "m")) (EApp (EApp (EVar "authSubN") (EVar "m")) (EVar "hi")))) (EVar "ms")))
(DFunDef false "authSubN" ((PCon "AVar" (PVar "v")) (PVar "hi")) (EIf (EApp (EVar "isSome") (EApp (EVar "authvarBound") (EVar "v"))) (EBinOp "||" (EApp (EApp (EVar "holdsVariable") (EVar "v")) (EVar "hi")) (EApp (EApp (EVar "authSubN") (EApp (EApp (EVar "optionOr") (EApp (EVar "AJoin") (EListLit))) (EApp (EVar "authvarBound") (EVar "v")))) (EVar "hi"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "authSubN" ((PCon "AProduct" (PVar "xs")) (PCon "AConst" (PCon "PProduct" (PVar "dx")))) (EApp (EApp (EVar "axesWithin") (EVar "xs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "AConst") (EApp (EVar "snd") (EVar "a")))))) (EVar "dx"))))
(DFunDef false "authSubN" (PWild (PCon "AConst" PWild)) (EVar "False"))
(DFunDef false "authSubN" ((PCon "AConst" (PVar "c")) (PCon "AJoin" (PVar "ms"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "authSubN") (EApp (EVar "AConst") (EVar "c")))) (EVar "ms")) (EApp (EApp (EVar "dsubAny") (EVar "c")) (EApp (EVar "constantsOf") (EVar "ms")))))
(DFunDef false "authSubN" ((PCon "AConst" (PCon "PProduct" (PVar "cx"))) (PCon "AProduct" (PVar "ys"))) (EApp (EApp (EVar "axesWithin") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "AConst") (EApp (EVar "snd") (EVar "a")))))) (EVar "cx"))) (EVar "ys")))
(DFunDef false "authSubN" ((PCon "AProduct" (PVar "xs")) (PCon "AProduct" (PVar "ys"))) (EApp (EApp (EVar "axesWithin") (EVar "xs")) (EVar "ys")))
(DFunDef false "authSubN" ((PVar "lo") (PCon "AJoin" (PVar "ms"))) (EApp (EApp (EVar "anyList") (EApp (EVar "authSubN") (EVar "lo"))) (EVar "ms")))
(DFunDef false "authSubN" ((PCon "AVar" (PVar "v")) (PCon "AVar" (PVar "w"))) (EBinOp "==" (EApp (EVar "authvarId") (EVar "v")) (EApp (EVar "authvarId") (EVar "w"))))
(DFunDef false "authSubN" (PWild PWild) (EVar "False"))
(DTypeSig true "authBeyond" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "authBeyond" ((PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "bound") (EApp (EVar "authNorm") (EVar "hi"))) (DoLet false false (PVar "operands") (EMatch (EApp (EVar "authNorm") (EVar "lo")) (arm (PCon "AJoin" (PVar "ms")) () (EVar "ms")) (arm (PVar "m") () (EListLit (EVar "m"))))) (DoLet false false (PVar "consts") (EMatch (EVar "bound") (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "constantsOf") (EVar "ms"))) (arm (PVar "m") () (EApp (EVar "constantsOf") (EListLit (EVar "m")))))) (DoLet false true (PVar "beyond") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AConst" (PVar "c")) () (EApp (EApp (EMethodRef "map") (EVar "AConst")) (EApp (EApp (EVar "dresidue") (EVar "c")) (EVar "consts")))) (arm PWild () (EListLit (EVar "m")))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EVar "beyond")) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "authSubN") (EVar "m")) (EVar "bound"))))) (EVar "operands"))))))
(DTypeSig false "axesWithin" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyCon "Bool"))))
(DFunDef false "axesWithin" ((PVar "xs") (PVar "ys")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "xs")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ys"))) (EApp (EApp (EVar "allList") (ELam ((PVar "y")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "fst") (EVar "y"))) (EVar "xs")) (arm (PCon "Some" (PVar "x")) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EApp (EVar "authDomainTop") (EVar "x"))) (EApp (EVar "domainKey") (EApp (EVar "authDomainTop") (EApp (EVar "snd") (EVar "y"))))) (EApp (EApp (EVar "authSub") (EVar "x")) (EApp (EVar "snd") (EVar "y"))))) (arm (PCon "None") () (EVar "False"))))) (EVar "ys"))))
(DTypeSig true "authSplit" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority"))))))
(DFunDef false "authSplit" ((PVar "lo") (PVar "hi")) (EMatch (EApp (EVar "authNorm") (EVar "hi")) (arm (PCon "AProduct" (PVar "axes")) () (EBlock (DoLet false false (PVar "schema") (EApp (EVar "domainKey") (EApp (EVar "authDomainTop") (EApp (EVar "AProduct") (EVar "axes"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "projections") (EVar "schema")) (EVar "axes")) (EVar "lo")) (arm (PCon "Some" (PVar "parts")) () (EVar "parts")) (arm (PCon "None") () (EListLit (ETuple (EVar "lo") (EVar "hi")))))))) (arm PWild () (EListLit (ETuple (EVar "lo") (EVar "hi"))))))
(DTypeSig false "projections" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority"))))))))
(DFunDef false "projections" ((PVar "schema") (PVar "xs0") (PVar "lo")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Some") (EListLit))) (clause ((PCons (PTuple (PVar "name") (PVar "t")) (PVar "rest"))) (EMatch (ETuple (EApp (EApp (EApp (EVar "projectAxis") (EVar "schema")) (EVar "name")) (EVar "lo")) (EApp (EVar "go") (EVar "rest"))) (arm (PTuple (PCon "Some" (PVar "p")) (PCon "Some" (PVar "more"))) () (EApp (EVar "Some") (EBinOp "::" (ETuple (EVar "p") (EVar "t")) (EVar "more")))) (arm PWild () (EVar "None")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "projectAxis" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Authority"))))))
(DFunDef false "projectAxis" ((PVar "schema") (PVar "name") (PVar "lo0")) (ELetGroup ((lgb "go" (clause ((PVar "lo")) (EMatch (EApp (EVar "authNorm") (EVar "lo")) (arm (PCon "AJoin" (PList)) () (EApp (EVar "Some") (EApp (EVar "AJoin") (EListLit)))) (arm (PCon "AConst" (PAs "p" (PCon "PProduct" (PVar "ax")))) () (EIf (EBinOp "==" (EApp (EVar "domainKey") (EVar "p")) (EVar "schema")) (EApp (EApp (EMethodRef "map") (EVar "AConst")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "ax"))) (EVar "None"))) (arm (PCon "AProduct" (PVar "axes")) () (EIf (EBinOp "==" (EApp (EVar "domainKey") (EApp (EVar "authDomainTop") (EApp (EVar "AProduct") (EVar "axes")))) (EVar "schema")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "axes")) (EVar "None"))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EMatch (ETuple (EVar "acc") (EApp (EVar "go") (EVar "m"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EApp (EVar "Some") (EApp (EApp (EVar "authJoin") (EVar "a")) (EVar "b")))) (arm PWild () (EVar "None"))))) (EApp (EVar "Some") (EApp (EVar "AJoin") (EListLit)))) (EVar "ms"))) (arm (POr (PCon "AVar" PWild) (PCon "AConst" PWild)) () (EVar "None")))))) (EApp (EVar "go") (EVar "lo0"))))
(DTypeSig false "constantsOf" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "constantsOf" ((PList)) (EListLit))
(DFunDef false "constantsOf" ((PCons (PCon "AConst" (PVar "p")) (PVar "ms"))) (EBinOp "::" (EVar "p") (EApp (EVar "constantsOf") (EVar "ms"))))
(DFunDef false "constantsOf" ((PCons PWild (PVar "ms"))) (EApp (EVar "constantsOf") (EVar "ms")))
(DTypeSig false "holdsVariable" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "holdsVariable" ((PVar "v") (PCon "AVar" (PVar "w"))) (EBinOp "==" (EApp (EVar "authvarId") (EVar "v")) (EApp (EVar "authvarId") (EVar "w"))))
(DFunDef false "holdsVariable" ((PVar "v") (PCon "AJoin" (PVar "ms"))) (EApp (EApp (EVar "anyList") (EApp (EVar "holdsVariable") (EVar "v"))) (EVar "ms")))
(DFunDef false "holdsVariable" (PWild (POr (PCon "AConst" PWild) (PCon "AProduct" PWild))) (EVar "False"))
(DTypeSig true "renderAuthorityWith" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "Authority") (TyCon "String"))))
(DFunDef false "renderAuthorityWith" ((PVar "name") (PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AJoin" (PList)) () (ELit (LString " {}"))) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "drender") (EVar "p"))) (arm (PCon "AVar" (PVar "cell")) () (EBinOp "++" (ELit (LString " ")) (EApp (EVar "name") (EVar "cell")))) (arm (PCon "AJoin" (PVar "ms")) () (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renderOperand") (EVar "name"))) (EVar "ms")))) (ELit (LString ")")))) (arm (PCon "AProduct" (PVar "axes")) () (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "renderTuple") (EVar "name")) (EVar "axes"))))))
(DTypeSig true "renderQualifierWith" (TyFun (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "Authority") (TyCon "String")))))
(DFunDef false "renderQualifierWith" ((PVar "labelOf") (PVar "name") (PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AConst" (PVar "p")) () (EMatch (EApp (EApp (EVar "labelledTerms") (EVar "labelOf")) (EVar "p")) (arm (PCon "Some" (PList (PVar "only"))) () (EVar "only")) (arm (PCon "Some" (PVar "terms")) () (EApp (EVar "joinedTerms") (EVar "terms"))) (arm (PCon "None") () (EMatch (EVar "p") (arm (POr (PCon "PSet" PWild) (PCon "PProduct" PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p"))))) (ELit (LString ")")))) (arm PWild () (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p")))))))) (arm (PCon "AJoin" (PAs "ms" (PCons PWild PWild))) ((GBool (EApp (EApp (EVar "allList") (EVar "isConst")) (EVar "ms")))) (EApp (EVar "joinedTerms") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "operandTerms") (EVar "labelOf"))) (EVar "ms")))) (arm (PAs "other" (PCon "AProduct" PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "trimLeft") (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EVar "other"))))) (ELit (LString ")")))) (arm (PVar "other") () (EApp (EVar "trimLeft") (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EVar "other"))))))
(DTypeSig false "joinedTerms" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinedTerms" ((PVar "terms")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "terms")))) (ELit (LString ")"))))
(DTypeSig false "operandTerms" (TyFun (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "operandTerms" ((PVar "labelOf") (PCon "AConst" (PVar "p"))) (EApp (EApp (EVar "optionOr") (EListLit (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p"))))) (EApp (EApp (EVar "labelledTerms") (EVar "labelOf")) (EVar "p"))))
(DFunDef false "operandTerms" (PWild (PVar "a")) (EListLit (EApp (EVar "trimLeft") (EApp (EApp (EVar "renderAuthorityWith") (ELam (PWild) (ELit (LString "_")))) (EVar "a")))))
(DTypeSig false "labelledTerms" (TyFun (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "labelledTerms" ((PVar "labelOf") (PVar "p")) (EMatch (ETuple (EVar "p") (EApp (EVar "primaryTexts") (EVar "p"))) (arm (PTuple (PCon "PProduct" PWild) (PCon "None")) () (EVar "None")) (arm (PTuple (PCon "PProduct" PWild) (PCon "Some" (PVar "texts"))) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "drender") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))))) (ELit (LString ""))))) (EVar "texts")))) (EApp (EVar "labelOf") (EVar "p")))) (arm PWild ((GBool (EApp (EVar "isSubTop") (EVar "p")))) (EVar "None")) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "drender") (EVar "p")))) (ELit (LString "")))))) (EApp (EVar "labelOf") (EVar "p"))))))
(DTypeSig false "isConst" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "isConst" ((PCon "AConst" PWild)) (EVar "True"))
(DFunDef false "isConst" (PWild) (EVar "False"))
(DTypeSig false "renderOperand" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "Authority") (TyCon "String"))))
(DFunDef false "renderOperand" (PWild (PCon "AConst" (PVar "p"))) (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p"))))
(DFunDef false "renderOperand" ((PVar "name") (PCon "AVar" (PVar "cell"))) (EApp (EVar "name") (EVar "cell")))
(DFunDef false "renderOperand" ((PVar "name") (PCon "AProduct" (PVar "axes"))) (EApp (EApp (EVar "renderTuple") (EVar "name")) (EVar "axes")))
(DFunDef false "renderOperand" ((PVar "name") (PVar "a")) (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EVar "a")))
(DTypeSig false "renderTuple" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Authority"))) (TyCon "String"))))
(DFunDef false "renderTuple" ((PVar "name") (PVar "axes")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderAxisTerm") (EVar "name")) (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "authIsTop") (EApp (EVar "snd") (EVar "a")))))) (EVar "axes")))))
(DTypeSig false "renderAxisTerm" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "Authority") (TyCon "String"))))
(DFunDef false "renderAxisTerm" ((PVar "name") (PVar "t")) (EMatch (EApp (EVar "authNorm") (EVar "t")) (arm (PCon "AConst" (PVar "p")) () (EApp (EVar "renderAxisVal") (EVar "p"))) (arm (PCon "AVar" (PVar "cell")) () (EApp (EVar "name") (EVar "cell"))) (arm (PCon "AJoin" (PList)) () (ELit (LString "{}"))) (arm (PCon "AJoin" (PVar "ms")) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renderAxisTerm") (EVar "name"))) (EVar "ms")))) (ELit (LString ")")))) (arm (PCon "AProduct" (PVar "axes")) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "renderTuple") (EVar "name")) (EVar "axes"))) (ELit (LString ")"))))))
(DTypeSig true "authvarDefaultName" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")))
(DFunDef false "authvarDefaultName" ((PVar "cell")) (EMatch (EApp (EVar "authvarName") (EVar "cell")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBinOp "++" (ELit (LString "k")) (EApp (EVar "intToString") (EApp (EVar "authvarId") (EVar "cell")))))))
(DData Public "GrantShape" () ((variant "GrantTop" (ConPos)) (variant "GrantBottom" (ConPos)) (variant "GrantParts" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))) ())
(DTypeSig true "authGrantShape" (TyFun (TyCon "Authority") (TyCon "GrantShape")))
(DFunDef false "authGrantShape" ((PVar "a")) (EMatch (EApp (EVar "authNorm") (EVar "a")) (arm (PCon "AJoin" (PList)) () (EVar "GrantBottom")) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EApp (EVar "grantJoin") (EVar "ms")) (EListLit)) (EListLit))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "grantJoin") (EListLit (EVar "other"))) (EListLit)) (EListLit)))))
(DTypeSig false "grantJoin" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "GrantShape")))))
(DFunDef false "grantJoin" ((PList) (PVar "elems") (PVar "vars")) (EApp (EApp (EVar "GrantParts") (EApp (EVar "reverseL") (EVar "elems"))) (EApp (EVar "reverseL") (EVar "vars"))))
(DFunDef false "grantJoin" ((PCons (PCon "AConst" (PVar "p")) (PVar "rest")) (PVar "elems") (PVar "vars")) (EIf (EApp (EVar "isSubTop") (EVar "p")) (EVar "GrantTop") (EApp (EApp (EApp (EVar "grantJoin") (EVar "rest")) (EBinOp "++" (EApp (EVar "reverseL") (EApp (EVar "paramElements") (EVar "p"))) (EVar "elems"))) (EVar "vars"))))
(DFunDef false "grantJoin" ((PCons (PCon "AVar" (PVar "cell")) (PVar "rest")) (PVar "elems") (PVar "vars")) (EApp (EApp (EApp (EVar "grantJoin") (EVar "rest")) (EVar "elems")) (EBinOp "::" (EVar "cell") (EVar "vars"))))
(DFunDef false "grantJoin" (PWild PWild PWild) (EVar "GrantTop"))
(DTypeSig false "paramElements" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "paramElements" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EListLit (EVar "s")))
(DFunDef false "paramElements" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EListLit (EVar "s")))
(DFunDef false "paramElements" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EListLit (EVar "s")))
(DFunDef false "paramElements" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EVar "xs"))
(DFunDef false "paramElements" ((PVar "p")) (EListLit (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p")))))
