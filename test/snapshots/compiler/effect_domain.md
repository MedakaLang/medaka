# META
source_lines=1334
stages=DESUGAR,MARK
# SOURCE
-- Concrete authority domains: the lattice each effect label's parameter is
-- drawn from. Domain operations do not depend on inference state, syntax, or
-- dictionary selection; atoms and rows are built over them in `effect_rows`.

import support.util.{
  listLen, filterList, joinWith, sortUniqS, startsWith, endsWith, contains,
  allList, anyList, reverseL, lenKey, escStr, splitOnChar, splitLast, isEmptyL,
  lookupAssoc
}
import set as S

-- A Product element lists every axis of its label's declared schema, in
-- declaration order, each at its own value or its top. The element carries
-- its domain: its first axis is the one a bare string lifts into, and two
-- Products are elements of one domain only when their schemas agree
-- (`domainKey`).
--
-- `PPath` is a Prefix element of a path label, a built-in label whose runtime
-- resolves a path with the file system (`FileRead`, `FileWrite`): its order
-- compares lexically normalized paths (`pathKey`), where `PPrefix`'s compares
-- text. `PProgram` is one of a label whose runtime starts programs (`Exec`):
-- a name without a `/` is looked up in `PATH`, and one with a `/` is a path
-- (`programKey`). All three are one domain (`domainKey`); where two meet, the
-- covering side's order decides.
public export data Param =
  | PUnit
  | PPrefix (Option String)
  | PPath (Option String)
  | PProgram (Option String)
  | PSet (Option (List String))
  | PProduct (List (String, Param))

-- Canonical form of a parameter. The empty prefix denotes the Prefix domain's
-- top: `""` is a prefix of every path, so its join with any prefix is top and
-- top must cover it. One representation keeps join, coverage, rendering and a
-- solver's covered-atom skip in agreement; a producer that abstracts a value
-- to `""` builds the top parameter through this function. A path element
-- or a program element keeps its spelling, which the runtime resolves; it is
-- compared, joined and rendered in its append form (`pathSpelling`,
-- `programSpelling`).
export
canonParam : Param -> Param
canonParam (PPrefix (Some s)) =
  if s == "" then PPrefix None else PPrefix (Some s)
canonParam (PPath (Some s)) = if s == "" then PPath None else PPath (Some s)
canonParam (PProgram (Some s)) =
  if s == "" then PProgram None else PProgram (Some s)
canonParam (PProduct ax) = productNorm ax
canonParam p = p

-- A Product's top is its schema with every axis at its own top.
export
subTopOf : Param -> Param
subTopOf (PPrefix _) = PPrefix None
subTopOf (PPath _) = PPath None
subTopOf (PProgram _) = PProgram None
subTopOf (PSet _) = PSet None
subTopOf (PProduct ax) = PProduct (map (a => (fst a, subTopOf (snd a))) ax)
subTopOf _ = PUnit

-- The schema's primary axis lifted from a bare literal: a Prefix axis takes
-- the pattern, a Set axis the singleton; a Product with no declared schema
-- has no primary axis and the literal is the top.
export
productPrimaryLift : List (String, Param) -> String -> Param
productPrimaryLift [] _ = PProduct []
productPrimaryLift ((name, top) :: rest) s =
  let others = map (a => (fst a, subTopOf (snd a))) rest
  match top
    PPrefix _ => productNorm ((name, PPrefix (Some s)) :: others)
    PSet _ => productNorm ((name, PSet (Some [s])) :: others)
    _ => subTopOf (PProduct ((name, top) :: rest))

-- A written product as an element of [schema]: every declared axis, in
-- declaration order, at the value written for it or at its top.
export
productOver : List (String, Param) -> List (String, Param) -> Param
productOver schema written = productNorm (map (axisOver written) schema)

axisOver : List (String, Param) -> (String, Param) -> (String, Param)
axisOver written (name, top) = match lookupAssoc name written
  Some PUnit => (name, subTopOf top)
  Some v => (name, v)
  None => (name, subTopOf top)

-- The element a value denotes once an unknown suffix is appended to it. A
-- pattern already admits every extension; an exact element becomes the
-- pattern it begins; a Set member becomes an unknown member, the top. In a
-- Product only the primary axis, its first, the one a string lifts into, is
-- extended.
export
extendParam : Param -> Param
extendParam p = match canonParam p
  PPrefix (Some s) =>
    if isPrefixPattern s then PPrefix (Some s) else PPrefix (Some (s ++ "*"))
  PPath (Some s) =>
    if isPrefixPattern s then
      PPath (Some s)
    else
      canonParam (PPath (Some (s ++ "*")))
  PProgram (Some s) =>
    if isPrefixPattern s then
      PProgram (Some s)
    else
      canonParam (PProgram (Some (s ++ "*")))
  PProduct ((name, v) :: rest) => productNorm ((name, extendParam v) :: rest)
  q => subTopOf q

-- The least pattern above [p], which a pattern-ranging variable stands for
-- once [p] reaches it (the closure π of EFFECTS-SEMANTICS §2.3).  In the text
-- and the program order that is the pattern an exact element begins
-- (`extendParam`).  In the path order the pattern of a directory holds the
-- directory itself, so an exact path closes to the pattern of everything
-- under it: `"src"` to `"src/*"`, which lies within `"src*"` and holds no
-- sibling whose name begins as the directory's does.  The pattern is spelled
-- from the path as written, so the order reads both the same way, a `..`
-- included.
export
patternCloseParam : Param -> Param
patternCloseParam p = match canonParam p
  PPath (Some s) =>
    if isPrefixPattern s then
      PPath (Some s)
    else if endsWith "/" s then
      PPath (Some (s ++ "*"))
    else
      PPath (Some (s ++ "/*"))
  PProduct ((name, v) :: rest) =>
    productNorm ((name, patternCloseParam v) :: rest)
  q => extendParam q

-- `extendParam` for a suffix that may be empty or begin with a `/`.  An exact
-- text that stops on a `..` component is then closed, and climbs out of any
-- pattern it begins, so it is the whole domain.  An exact
-- text that stops on a lone `.` component is then a directory or a path under
-- it (`"cfg/."`, `"cfg/./x"`), neither of them one of the names `"cfg/.*"`
-- holds, so it is extended as its directory, `"cfg/*"`.  The `.` alone is the
-- working directory: `"./*"` as a path, every text as a text (`".x"` does not
-- begin with `./`), and the whole domain as a program, where `"./x"` is a
-- path and `".x"` a name.
export
extendClosedParam : Param -> Param
extendClosedParam p = match canonParam p
  PPrefix (Some s) if stopsOnDots s => PPrefix None
  PPath (Some s) if stopsOnDots s => PPath None
  PProgram (Some s) if stopsOnDots s => PProgram None
  PPrefix (Some s) => match dotDirectory s
    Some "" => PPrefix None
    Some dir => PPrefix (Some (dir ++ "*"))
    None => extendParam p
  PPath (Some s) => match dotDirectory s
    Some "" => canonParam (PPath (Some "./*"))
    Some dir => canonParam (PPath (Some (dir ++ "*")))
    None => extendParam p
  PProgram (Some s) => match dotDirectory s
    Some "" => PProgram None
    Some dir => canonParam (PProgram (Some (dir ++ "*")))
    None => extendParam p
  PProduct ((name, v) :: rest) =>
    productNorm ((name, extendClosedParam v) :: rest)
  PUnit | PSet _ | PPrefix None | PPath None | PProgram None | PProduct [] =>
    extendParam p

-- Whether the exact text [s] stops on a `..` component.
stopsOnDots : String -> Bool
stopsOnDots s = not (isPrefixPattern s) && (s == ".." || endsWith "/.." s)

-- The text before the lone `.` component the exact text [s] stops on.
dotDirectory : String -> Option String
dotDirectory s
  | isPrefixPattern s = None
  | s == "." = Some ""
  | endsWith "/." s = Some (stringSlice 0 (stringLength s - 1) s)
  | otherwise = None

-- The element a value denotes once a known suffix is appended: an exact
-- element grows by the suffix, a pattern already admits it, and a Set member
-- becomes an unknown member.  A pattern admits a suffix it can be extended by
-- and stay a path under it, or a name: one with a `..` component can climb out
-- of any pattern, and one with a `/` makes a path of a program name, so
-- neither is within the pattern and the result is the whole domain.
export
appendParam : String -> Param -> Param
appendParam suffix p = match canonParam p
  PPrefix (Some s) =>
    if not (isPrefixPattern s) then
      canonParam (PPrefix (Some (s ++ suffix)))
    else if climbsBack suffix then
      PPrefix None
    else
      PPrefix (Some s)
  PPath (Some s) =>
    if not (isPrefixPattern s) then
      canonParam (PPath (Some (s ++ suffix)))
    else if climbsBack suffix then
      PPath None
    else
      PPath (Some s)
  PProgram (Some s) =>
    if not (isPrefixPattern s) then
      canonParam (PProgram (Some (s ++ suffix)))
    else if climbsBack suffix || isProgramName s && hasSlash suffix then
      PProgram None
    else
      PProgram (Some s)
  PProduct ((name, v) :: rest) =>
    productNorm ((name, appendParam suffix v) :: rest)
  q => subTopOf q

-- What a value read through the bound [p] begins, whichever spelling of the
-- bound it is.  A path bound holds normal forms, and a spelling decides what
-- an appended text extends: `"a"` is within `"a/*"`, and `"a/x/"` is the
-- exact `"a/x"`.  Every admitted spelling of a named path begins with its
-- normal form as text, so an exact path is the pattern it begins and a
-- directory's pattern `d/*` is `d*`.  A pattern with a stem holds no directory
-- of its own, and a program name has one spelling: both are kept, as is an
-- element of an order that compares text.  A popping element is within
-- nothing narrower than the domain.  A relative program keeps its `./`, which
-- is what tells it from a name looked up in `PATH`.
export
unspelledParam : Param -> Param
unspelledParam p = match canonParam p
  PPath (Some s) => canonParam (PPath (unspelledPath "" (pathKey s) s))
  PProgram (Some s) =>
    if isProgramName s then
      PProgram (Some s)
    else
      canonParam (PProgram (unspelledPath "./" (pathKey s) s))
  PProduct ((name, v) :: rest) => productNorm ((name, unspelledParam v) :: rest)
  q@(PUnit | PPrefix _ | PPath None | PProgram None | PSet _ | PProduct []) => q

-- [here] is written before a path relative to the working directory.
unspelledPath : String -> PathKey -> String -> Option String
unspelledPath _ KAll s = Some s
unspelledPath here (KExact root xs) _ = beginning here root xs
-- The pattern of a root or of the working directory: a text appended to any
-- spelling of either is still under it, unless it closes a `..`, which the
-- reading of the appended text finds.
unspelledPath _ (KPattern _ [] "") s = Some s
unspelledPath here (KPattern root dir "") _ = beginning here root dir
unspelledPath _ (KPattern _ _ _) s = Some s
unspelledPath _ (KPopped _) _ = None

-- The pattern of every path that begins with the name of the directory [xs].
-- A last component `..` is no name: a text appended to it begins another name
-- there or a path under the parent, and no one pattern holds both.
beginning : String -> Root -> List String -> Option String
beginning here root xs = match splitLast xs
  None => Some (rootedText here root [] ++ "*")
  Some (_, "..") => None
  Some _ => Some (rootedText here root xs ++ "*")

rootedText : String -> Root -> List String -> String
rootedText _ Absolute xs = "/" ++ joinWith "/" xs
rootedText _ Working [] = "./"
rootedText here Working xs = here ++ joinWith "/" xs
rootedText _ Search xs = joinWith "/" xs

-- Whether a value within a pattern of [top]'s domain is still within it once
-- [suffix] is appended, whatever the pattern is: the test `appendParam` makes
-- of a written pattern, for one that is not known.  A program pattern may be
-- a name's.
export
patternKeepsSuffix : Param -> String -> Bool
patternKeepsSuffix top suffix =
  not (climbsBack suffix) && not (orderKey top == "program" && hasSlash suffix)

-- Whether a suffix holds a `..` component, at either end included: the text it
-- is appended to may end in a `/`.  A run of literal suffixes is judged as one
-- (`appendSpine`, compiler/types/effect_infer.mdk), so a `..` cannot be closed
-- across two of them.
climbsBack : String -> Bool
climbsBack suffix = contains ".." (splitOnChar '/' suffix)

hasSlash : String -> Bool
hasSlash s = listLen (splitOnChar '/' s) > 1

export
djoin : Param -> Param -> Param
djoin p1 p2 = djoinN (canonParam p1) (canonParam p2)

-- The Prefix join is the longest common prefix of the two concrete parts,
-- spelled as a written pattern: a common prefix that is not one of the
-- operands verbatim takes an explicit trailing wildcard, so the joined
-- pattern is exactly what a signature may write (`"a.com/*" ⊔ "a.com.evil/*"`
-- is `"a.com*"`, never the bare `"a.com"`, which names one exact element and
-- is not a cover of the two). An empty
-- common prefix is top.
export
djoinN : Param -> Param -> Param
djoinN PUnit PUnit = PUnit
djoinN (PPrefix None) _ = PPrefix None
djoinN _ (PPrefix None) = PPrefix None
djoinN (PPrefix (Some a)) (PPrefix (Some b)) =
  if a == b then
    PPrefix (Some a)
  else
    let ca = prefixConcrete a
    let cb = prefixConcrete b
    let k = commonPrefixLen ca cb 0
    let joined = stringSlice 0 k ca ++ "*"
    -- The common text begins both, and covers neither that it does not hold as
    -- a path too (`textSub`).
    if k > 0 && textSub a joined && textSub b joined then
      PPrefix (Some joined)
    else
      PPrefix None
djoinN (PPath None) _ = PPath None
djoinN _ (PPath None) = PPath None
djoinN (PPath (Some a)) (PPath (Some b)) = pathJoin a b
djoinN (PPath (Some a)) (PPrefix (Some b)) = pathJoin a b
djoinN (PPrefix (Some a)) (PPath (Some b)) = pathJoin a b
djoinN (PProgram None) _ = PProgram None
djoinN _ (PProgram None) = PProgram None
djoinN (PProgram (Some a)) (PProgram (Some b)) = programJoin a b
djoinN (p@(PProgram (Some _))) (q@(PPrefix (Some _))) =
  djoinN p (retagParam p q)
djoinN (p@(PPrefix (Some _))) (q@(PProgram (Some _))) =
  djoinN (retagParam q p) q
djoinN (PSet None) _ = PSet None
djoinN _ (PSet None) = PSet None
djoinN (PSet (Some a)) (PSet (Some b)) =
  let u = sortUniqS (a ++ b)
  if listLen u > setCardCap then PSet None else PSet (Some u)
djoinN (p@(PProduct ax)) (q@(PProduct bx)) =
  if domainKey p == domainKey q then
    productNorm (map (joinAxis bx) ax)
  else
    subTopOf p
-- Elements of different domains (a Prefix against a Set, on a label or one
-- of a Product's axes, or Products of two schemas) have no join but the
-- whole domain.
djoinN p _ = subTopOf p

-- The elements a join of constants denotes, in one canonical form that
-- depends only on what they admit, never on the order they were written or
-- joined in:
--   * Set members are one set, their union: the Set join is exact.
--   * Prefix patterns are the maximal ones: a pattern another covers is
--     dropped, and the rest stay separate, so `"a.com/*"` beside
--     `"b.com/*"` admits those two hosts and nothing else.
--   * Products: a tuple another covers is dropped, and the rest are grouped
--     along one Set axis, the last by name among them: tuples written equal
--     on every other axis share one set of that axis's members, less those a
--     covering group already holds. `Host="a.com/*" Method={"GET"}` beside
--     the same host with `{"POST"}` is one tuple with both; beside
--     `Host="b.com/*"` it stays two, since their pointwise join would admit
--     POST to a.com. The form depends on the elements, not their order; two
--     spellings of one set may differ (`X={"1","2"}` against `X={"1"}` and
--     `X={"2"}`), which coverage in both directions still finds equal.
--   * Elements of different domains have no join: an authority that mixes
--     them is the whole domain, never one of its elements with the others
--     dropped.
-- Nothing is folded wider: a set of any size stays exact. Only a written
-- bound is held to `setCardCap` (`writtenSetProblem`), and only a value's
-- abstraction is widened past it (`authWidenValue`).
export
dantichain : List Param -> List Param
dantichain ps =
  let cs = map canonParam ps
  if anyList isSubTop cs || not (sameShape cs) then
    [subTopOf (headParam cs)]
  else match cs
    (PSet _) :: _ => [PSet (Some (sortUniqS (flatMap setMembers cs)))]
    (PPrefix _) :: _ =>
      if anyList isFileParam cs then
        sortParams (maximalPaths cs)
      else
        sortParams (maximalPrefixes cs)
    (PPath _) :: _ => sortParams (maximalPaths cs)
    (PProgram _) :: _ => sortParams (maximalPaths cs)
    (PProduct _) :: _ => sortParams (canonProducts cs)
    [] => []
    _ => sortParams (maximalOf cs)

-- Why a written bound cannot be kept as written: more than `setCardCap`
-- elements of one label as written (less any another covers), or a set of
-- more than `setCardCap` members.
export
writtenSetProblem : List Param -> Option String
writtenSetProblem ps =
  let cs = map canonParam ps
  let written = match cs
    (PSet _) :: _ => dantichain cs
    _ => maximalOf cs
  let n = listLen written
  let bigs =
    filterList (> setCardCap) (map largestSet (written ++ dantichain cs))
  if n > setCardCap then
    Some
      "a bound admits at most \{intToString setCardCap} elements of one label, and this one writes \{intToString n}; write a pattern that covers several of them"
  else match bigs
    big :: _ =>
      Some
        "a set holds at most \{intToString setCardCap} members, and this one has \{intToString big}"
    [] => None

-- `p` lies within the set [qs]: some element covers it, or, for a Product,
-- each of its singletons is covered by some element, so a tuple the elements
-- cover only together is within them.
export
dsubAny : Param -> List Param -> Bool
dsubAny p qs =
  let cp = canonParam p
  let cqs = map canonParam qs
  anyList (dsubN cp) cqs
    || (match cp
      PProduct _ => allList (s => anyList (dsubN s) cqs) (singletonsOf cp)
      _ => False)

-- The part of `p` the elements [qs] leave uncovered, as elements any set that covers
-- `p` beside [qs] must cover: a set's other members, a Product's uncovered
-- singletons, else all of `p`.  Empty exactly when `dsubAny p qs`.
export
dresidue : Param -> List Param -> List Param
dresidue p qs =
  if dsubAny p qs then
    []
  else
    let cp = canonParam p
    match cp
      PSet (Some xs) =>
        let held = S.fromList (flatMap (q => setMembers (canonParam q)) qs)
        [PSet (Some (filterList (x => not (S.has x held)) xs))]
      PProduct _ => filterList (s => not (dsubAny s qs)) (singletonsOf cp)
      _ => [cp]

setMembers : Param -> List String
setMembers (PSet (Some xs)) = xs
setMembers _ = []

largestSet : Param -> Int
largestSet (PSet (Some xs)) = listLen xs
largestSet (PProduct ax) = fold (acc a => max acc (largestSet (snd a))) 0 ax
largestSet (PUnit | PPrefix _ | PPath _ | PProgram _ | PSet _) = 0

headParam : List Param -> Param
headParam (p :: _) = p
headParam [] = PUnit

-- The elements no other element covers; of two that cover each other, one.
maximalOf : List Param -> List Param
maximalOf ps = fold (acc p => keepMaximal p acc) [] ps

keepMaximal : Param -> List Param -> List Param
keepMaximal p acc =
  if anyList (q => dsubN p q) acc then
    acc
  else
    p :: filterList (q => not (dsubN q p)) acc

-- The maximal Prefix patterns, by one sweep in order of concrete part. An
-- element that covers another has a concrete part that is a prefix of the
-- other's, so it comes first in that order (a pattern before an exact
-- element of the same part), and stays on the stack of open patterns until
-- an element outside it is reached.  An open pattern makes redundant the
-- elements it holds as paths too (`absorbs`); one it begins and does not hold
-- so is kept.
maximalPrefixes : List Param -> List Param
maximalPrefixes ps =
  prefixSweep (sortByKey prefixOrder (map prefixEntry ps)) [] None []

data PrefixEntry = PrefixEntry String Bool Param

prefixEntry : Param -> PrefixEntry
prefixEntry (p@(PPrefix (Some s))) =
  if isPrefixPattern s then
    PrefixEntry (prefixConcrete s) True p
  else
    PrefixEntry s False p
prefixEntry p = PrefixEntry "" True p

prefixOrder : PrefixEntry -> PrefixEntry -> Bool
prefixOrder (PrefixEntry a pa _) (PrefixEntry b pb _) = match stringCompare a b
  Lt => True
  Gt => False
  Eq => pa || not pb

prefixSweep : List PrefixEntry ->
  List (String, Param) ->
  Option String ->
  List Param ->
  List Param
prefixSweep [] _ _ kept = kept
prefixSweep ((PrefixEntry c pat p) :: rest) open lastExact kept =
  let still = dropWhileNotPrefix c open
  if anyList (o => absorbs (snd o) p) still
    || not pat && lastExact == Some c then
    prefixSweep rest still lastExact kept
  else if pat then
    prefixSweep rest ((c, p) :: still) lastExact (p :: kept)
  else
    prefixSweep rest still (Some c) (p :: kept)

dropWhileNotPrefix : String -> List (String, Param) -> List (String, Param)
dropWhileNotPrefix _ [] = []
dropWhileNotPrefix c (o :: os) =
  if startsWith (fst o) c then o :: os else dropWhileNotPrefix c os

-- A Product's singletons: one tuple per choice of a member on each Set axis.
singletonsOf : Param -> List Param
singletonsOf (PProduct ax) = map productNorm (axisChoices "" ax)
singletonsOf p = [p]

-- The choices of a member on every Set axis except [keep], whose set stays
-- whole.
axisChoices : String -> List (String, Param) -> List (List (String, Param))
axisChoices _ [] = [[]]
axisChoices keep ((n, PSet (Some xs)) :: rest) =
  let tails = axisChoices keep rest
  if n == keep then
    map ((n, PSet (Some xs)) :: _) tails
  else
    flatMap (x => map ((n, PSet (Some [x])) :: _) tails) xs
axisChoices keep ((n, p) :: rest) = map ((n, p) :: _) (axisChoices keep rest)

-- Products grouped along the last Set axis by name (see `dantichain`).
canonProducts : List Param -> List Param
canonProducts ps =
  let kept = maximalOf ps
  match lastSetAxis kept
    None => kept
    Some axis =>
      let groups = fold (acc p => addGroup axis p acc) [] kept
      flatMap (rebuildGroup axis groups) groups

-- All elements are of one domain.
sameShape : List Param -> Bool
sameShape [] = True
sameShape (p :: ps) = allList (q => domainKey q == domainKey p) ps

-- The domain an element belongs to: its shape, and for a Product its schema,
-- the axes in order with each axis's domain.
export
domainKey : Param -> String
domainKey PUnit = "u"
domainKey (PPrefix _) = "p"
domainKey (PPath _) = "p"
domainKey (PProgram _) = "p"
domainKey (PSet _) = "s"
domainKey (PProduct ax) =
  "x("
    ++ joinWith ";" (map (a => lenKey (fst a) ++ domainKey (snd a)) ax)
    ++ ")"

-- The order a Prefix domain compares its elements in: as text, as paths, or as
-- program names.  It is part of the domain: one pattern admits different
-- strings in each (`"a/*"` admits `.//a/x` as a path and `a/../x` as text), so
-- an authority of one order says nothing at a label of another.
export
orderKey : Param -> String
orderKey (PPath _) = "path"
orderKey (PProgram _) = "program"
orderKey _ = ""

-- The built-in label a literal of [p]'s order is written under where nothing
-- else names its label, a qualifier's `@FileRead "a/*"`; None for text, which
-- an unlabelled literal already is.
export
orderLabel : Param -> Option String
orderLabel (PPath _) = Some "FileRead"
orderLabel (PProgram _) = Some "Exec"
orderLabel _ = None

-- The strings that a label of [p]'s Product reads as [p], where there are such: a
-- string reads as an element of the first axis (`productPrimaryLift`), so no other
-- axis may be narrowed.
export
primaryTexts : Param -> Option (List String)
primaryTexts p = match canonParam p
  PProduct ((_, first) :: rest) if allList
    (axis => isSubTop (snd axis))
    rest => match first
    PPrefix (Some s) => Some [s]
    PSet (Some (xs@(_ :: _))) => Some xs
    _ => None
  _ => None

-- A group: its other axes (as a key that cannot collide, and as axes), its
-- members on the regroup axis, `None` for the whole axis, and the axes of
-- its first tuple, in schema order, that it is rebuilt in.
data PGroup =
  PGroup String (List (String, Param)) (Option (List String)) (List (String, Param))

addGroup : String -> Param -> List PGroup -> List PGroup
addGroup axis p gs0 = go gs0
  where
    go gs =
      let others = otherAxes axis p
      let key = axesKey others
      let members = axisMembers axis p
      match gs
        [] => [PGroup key others members (productAxes p)]
        (PGroup k o ms t) :: rest =>
          if k == key then
            PGroup k o (unionMembers ms members) t :: rest
          else
            PGroup k o ms t :: go rest

productAxes : Param -> List (String, Param)
productAxes (PProduct ax) = ax
productAxes _ = []

-- [axes] with the axis [name] set to [v], in place.
withAxis : String -> Param -> List (String, Param) -> List (String, Param)
withAxis name v axes = map (a => if fst a == name then (name, v) else a) axes

otherAxes : String -> Param -> List (String, Param)
otherAxes axis (PProduct ax) = filterList (a => fst a /= axis) ax
otherAxes _ _ = []

axisMembers : String -> Param -> Option (List String)
axisMembers axis (PProduct ax) = match lookupAssoc axis ax
  Some (PSet (Some xs)) => Some xs
  _ => None
axisMembers _ _ = None

unionMembers : Option (List String) ->
  Option (List String) ->
  Option (List String)
unionMembers (Some a) (Some b) = Some (sortUniqS (a ++ b))
unionMembers _ _ = None

-- An injective key for a group's other axes: every string is written with
-- its length, so no literal can spell another tuple's key.
axesKey : List (String, Param) -> String
axesKey ax = joinWith ";" (map (a => "\{fst a}=\{paramKey (snd a)}") ax)

paramKey : Param -> String
paramKey (PPrefix (Some s)) = "p" ++ lenKey s
paramKey (PPrefix None) = "P"
paramKey (PPath (Some s)) = "f" ++ lenKey s
paramKey (PPath None) = "F"
paramKey (PProgram (Some s)) = "e" ++ lenKey s
paramKey (PProgram None) = "E"
paramKey (PSet (Some xs)) = "s" ++ joinWith "" (map lenKey xs)
paramKey (PSet None) = "S"
paramKey (PProduct ax) = "x(" ++ axesKey ax ++ ")"
paramKey PUnit = "u"

-- A group less the members a covering group holds: another group whose
-- other axes cover this one's covers each member they share, and the whole
-- group if its members are the whole axis.
rebuildGroup : String -> List PGroup -> PGroup -> List Param
rebuildGroup axis gs (PGroup key others members template) =
  let coverers =
    filterList
      (g => match g
        PGroup k o _ _ =>
          k /= key && dsubN (productNorm others) (productNorm o))
      gs
  if anyList (g => groupMembersOf g == None) coverers then
    []
  else match members
    None => [productNorm (withAxis axis (PSet None) template)]
    Some xs =>
      let taken = flatMap (g => optionOr [] (groupMembersOf g)) coverers
      match filterList (x => not (contains x taken)) (sortUniqS xs)
        [] => []
        left => [productNorm (withAxis axis (PSet (Some left)) template)]

groupMembersOf : PGroup -> Option (List String)
groupMembersOf (PGroup _ _ ms _) = ms

lastSetAxis : List Param -> Option String
lastSetAxis ps = match sortUniqS (flatMap setAxisNames ps)
  [] => None
  names => Some (lastOf names)

setAxisNames : Param -> List String
setAxisNames (PProduct ax) =
  map
    fst
    (filterList
      (a => match snd a
        PSet (Some _) => True
        _ => False)
      ax)
setAxisNames _ = []

lastOf : List String -> String
lastOf [x] = x
lastOf (_ :: rest) = lastOf rest
lastOf [] = ""

-- Sorted by rendering, each rendered once.
sortParams : List Param -> List Param
sortParams ps =
  map
    snd
    (sortByKey
      (a b => stringCompare (fst a) (fst b) /= Gt)
      (map (p => (drenderN p, p)) ps))

-- A stable merge sort by [le], a total "not after" relation.
sortByKey : (a -> a -> Bool) -> List a -> List a
sortByKey _ [] = []
sortByKey _ [x] = [x]
sortByKey le xs =
  let (l, r) = splitHalf xs [] []
  mergeBy le (sortByKey le l) (sortByKey le r)

splitHalf : List a -> List a -> List a -> (List a, List a)
splitHalf [] l r = (l, r)
splitHalf [x] l r = (x :: l, r)
splitHalf (x :: y :: rest) l r = splitHalf rest (x :: l) (y :: r)

mergeBy : (a -> a -> Bool) -> List a -> List a -> List a
mergeBy _ [] ys = ys
mergeBy _ xs [] = xs
mergeBy le (x :: xs) (y :: ys) =
  if le x y then x :: mergeBy le xs (y :: ys) else y :: mergeBy le (x :: xs) ys

-- One axis of a join of two elements of one schema.
joinAxis : List (String, Param) -> (String, Param) -> (String, Param)
joinAxis bx (name, pa) = match lookupAssoc name bx
  Some pb => (name, djoinN pa pb)
  None => (name, subTopOf pa)

-- A Product with each axis's value canonical, in place: the axes stay the
-- schema's, tops included.
export
productNorm : List (String, Param) -> Param
productNorm axes = PProduct (map (a => (fst a, canonParam (snd a))) axes)

export
isSubTop : Param -> Bool
isSubTop (PPrefix None) = True
isSubTop (PPath None) = True
isSubTop (PProgram None) = True
isSubTop (PSet None) = True
isSubTop (PProduct ax) = allList (a => isSubTop (snd a)) ax
isSubTop PUnit = True
isSubTop _ = False

-- Whether [p] is the pattern `*`.  It holds every text but the empty one, which is the
-- domain's top (`canonParam`), so it lies below the top in every order.
export
isStarPattern : Param -> Bool
isStarPattern (PPrefix (Some "*") | PPath (Some "*") | PProgram (Some "*")) =
  True
isStarPattern _ = False

export
setCardCap : Int
setCardCap = 16

commonPrefixLen : String -> String -> Int -> Int
commonPrefixLen a b i = commonPrefixChars (stringToChars a) (stringToChars b) i

commonPrefixChars : Array Char -> Array Char -> Int -> Int
commonPrefixChars xs ys i0 = go i0
  where
    go i =
      if i >= arrayLength xs || i >= arrayLength ys then
        i
      else if arrayGetUnsafe i xs == arrayGetUnsafe i ys then
        go (i + 1)
      else
        i

export
drender : Param -> String
drender p = drenderN (canonParam p)

drenderN : Param -> String
drenderN PUnit = ""
drenderN (PPrefix None) = ""
drenderN (PPrefix (Some s)) = " " ++ quoteStr s
drenderN (PPath None) = ""
drenderN (PPath (Some s)) = " " ++ quoteStr (pathSpelling s)
drenderN (PProgram None) = ""
drenderN (PProgram (Some s)) = " " ++ quoteStr (programSpelling s)
drenderN (PSet None) = ""
drenderN (PSet (Some xs)) = " {" ++ joinWith ", " (map quoteStr xs) ++ "}"
drenderN (PProduct ax) = match renderProductLit ax
  "" => ""
  r => " " ++ r

quoteStr : String -> String
quoteStr s = escStr s

-- A Product's axes as written: a top axis is spelled by leaving it out.
renderProductLit : List (String, Param) -> String
renderProductLit ax =
  joinWith " " (map renderAxis (filterList (a => not (isSubTop (snd a))) ax))

renderAxis : (String, Param) -> String
renderAxis (name, p) = "\{name}=\{renderAxisVal p}"

export
renderAxisVal : Param -> String
renderAxisVal (PPrefix (Some s)) = quoteStr s
renderAxisVal (PSet (Some xs)) = "{" ++ joinWith ", " (map quoteStr xs) ++ "}"
renderAxisVal _ = ""

prefixConcrete : String -> String
prefixConcrete s =
  let n = stringLength s
  if n > 0 && stringSlice (n - 1) n s == "*" then stringSlice 0 (n - 1) s else s

export
dsub : Param -> Param -> Bool
dsub p1 p2 = dsubN (canonParam p1) (canonParam p2)

dsubN : Param -> Param -> Bool
dsubN PUnit PUnit = True
dsubN _ (PPrefix None) = True
dsubN (PPrefix (Some a)) (PPrefix (Some b)) =
  if isPrefixPattern b then
    startsWith (prefixConcrete b) (prefixConcrete a)
  else
    a == b
dsubN (PPrefix None) (PPrefix (Some _)) = False
dsubN _ (PPath None) = True
dsubN (PPath (Some a)) (PPath (Some b)) = pathSub (pathKey a) (pathKey b)
dsubN (PPrefix (Some a)) (PPath (Some b)) = pathSub (pathKey a) (pathKey b)
-- A path element admits every spelling of its paths (`.//a/x` under `a/*`)
-- and a text element only the strings it begins, so no path or program
-- element lies within a text one.
dsubN (PPath (Some _)) (PPrefix (Some _)) = False
dsubN _ (PProgram None) = True
dsubN (PProgram (Some a)) (PProgram (Some b)) =
  pathSub (programKey a) (programKey b)
-- A text element at a program label is read as that label reads it
-- (`retagParam`): a pattern with no `/` is the whole label there.
dsubN (p@(PPrefix (Some _))) (q@(PProgram (Some b))) = match retagParam q p
  PProgram (Some a) => pathSub (programKey a) (programKey b)
  _ => False
dsubN (PProgram (Some _)) (PPrefix (Some _)) = False
dsubN _ (PSet None) = True
dsubN (PSet (Some a)) (PSet (Some b)) = allList (x => contains x b) a
dsubN (PSet None) (PSet (Some _)) = False
dsubN _ (PProduct []) = True
-- A Product with every axis at its top is the label whole, as the other tops
-- are: it holds a text element that has not been lifted into an axis yet.
dsubN _ (q@(PProduct (_ :: _)))
  | isSubTop q = True
dsubN (p@(PProduct ax)) (q@(PProduct bx)) =
  domainKey p == domainKey q && allList (axisSub ax) bx
dsubN _ _ = False

-- Whether the text element [b] holds [a] in the text order and as a path
-- too.  A row of a text label compares text alone (`dsubN`), where `..` is two
-- characters; a value in a text bound may be read where a path is taken, and
-- there `..` climbs (EFFECTS-SEMANTICS §4.1).  So a join keeps `"a/../x"`
-- beside `"a/*"`, which begins it and does not hold it as a path: the text
-- order still finds the two within `"a/*"`, and the path order still finds the
-- first outside it.  Only a component that begins with `.` reads differently
-- as a path, so text with none is not parsed as one.
textSub : String -> String -> Bool
textSub a b
  | a == b = True
  | not (isPrefixPattern b) = False
  | not (startsWith (prefixConcrete b) (prefixConcrete a)) = False
  | not (hasDotted a) && not (hasDotted b) = True
  | otherwise = pathSub (pathKey a) (pathKey b)

-- Whether [q] makes [p] redundant in a join: it holds it, and for two text
-- elements holds it as a path too (`textSub`).
absorbs : Param -> Param -> Bool
absorbs (PPrefix (Some b)) (PPrefix (Some a)) = textSub a b
absorbs q p = dsubN p q

hasDotted : String -> Bool
hasDotted s = anyList (startsWith ".") (splitOnChar '/' s)

-- A pattern ends in `*` and admits every element it is a prefix of; any
-- other element is exact and admits only itself: `"/etc/host"` does not
-- admit `/etc/hostname`.
isPrefixPattern : String -> Bool
isPrefixPattern s =
  let n = stringLength s
  n > 0 && stringSlice (n - 1) n s == "*"

axisSub : List (String, Param) -> (String, Param) -> Bool
axisSub ax (name, bp) = dsubN (lookupAxisOrTop name ax bp) bp

lookupAxisOrTop : String -> List (String, Param) -> Param -> Param
lookupAxisOrTop name ax bp = match lookupAssoc name ax
  Some v => v
  None => subTopOf bp

-- ── Path elements ──────────────────────────────────────────────────────────
-- A path label's runtime confines each call's path against that call's own
-- grant, resolving both with the file system (EFFECTS-SEMANTICS §8); it never
-- re-checks the declared bound. The order here is lexical: empty and `.`
-- components are dropped, a `..` at the root of an absolute path stays at the
-- root, and a relative path keeps a `..` that climbs above the working
-- directory as a leading component, which no path inside the working
-- directory has. A pattern's text after its last `/` is read as written, as
-- the runtime reads it, and `*` alone admits every path.
--
-- A `..` that follows a named component is not resolved: a symlink can make
-- `x/..` any directory at all.  So an element that pops a named component is
-- compared with another only by spelling, which resolves nothing: it lies
-- within itself, within a pattern whose directory its own normal form begins
-- with when no `..` follows that directory, and within the whole domain.  It
-- is never within an element that does not pop, nor one of those within it.
--
-- An element keeps the spelling it was written or derived with, which a
-- grant passes to the runtime to resolve, and is rendered and told apart by
-- its append form: every component before the last `/` normalized, the last
-- as written. A suffix appended later extends the last component (`"data/"`
-- and `"data"` are one path, and not one prefix), so two spellings with one
-- append form have the same extensions, and only the order reads the
-- normalized form (`pathKey`). A pattern's append form is its normalized form.
data PathKey =
  | KAll
  | KExact Root (List String)
  | KPattern Root (List String) String
  | KPopped PathKey

-- Where the runtime starts from to resolve an element. Which directory the
-- working one is, and what `PATH` holds, are runtime facts, so elements of two
-- roots are never compared.
data Root = Absolute | Working | Search deriving (Eq)

-- The append form of a path element's spelling.
export
pathSpelling : String -> String
pathSpelling s =
  if isPrefixPattern s then
    let c = prefixConcrete s
    if c == "" then s else appendForm c ++ "*"
  else
    appendForm s

appendForm : String -> String
appendForm c = match splitLast (splitOnChar '/' c)
  Some ([], last) => last
  Some (dir, last) =>
    let abs = startsWith "/" c
    dirSpelling abs (lexicalPath abs dir) last ++ last
  None => c

dirSpelling : Bool -> List String -> String -> String
dirSpelling True [] _ = "/"
dirSpelling True d _ = "/" ++ joinWith "/" d ++ "/"
dirSpelling False [] last = if last == "" then "./" else ""
dirSpelling False d _ = joinWith "/" d ++ "/"

-- The normalized form of a path element's spelling. A popping element holds
-- the exact or pattern key its components make, the `..` among them.
pathKey : String -> PathKey
pathKey s =
  if isPrefixPattern s then
    let c = prefixConcrete s
    let abs = startsWith "/" c
    if c == "" then
      KAll
    else match splitLast (splitOnChar '/' c)
      Some (dir, stem) =>
        let d = lexicalPath abs dir
        if popsNamed False d then
          KPopped (KPattern (rootOf abs) d stem)
        else
          KPattern (rootOf abs) d stem
      None => KAll
  else
    let abs = startsWith "/" s
    let xs = lexicalPath abs (splitOnChar '/' s)
    if popsNamed False xs then
      KPopped (KExact (rootOf abs) xs)
    else
      KExact (rootOf abs) xs

rootOf : Bool -> Root
rootOf abs = if abs then Absolute else Working

lexicalPath : Bool -> List String -> List String
lexicalPath abs parts = reverseL (fold (lexicalStep abs) [] parts)

lexicalStep : Bool -> List String -> String -> List String
lexicalStep abs acc c
  | c == "" || c == "." = acc
  | c == ".." && abs && isEmptyL acc = acc
  | otherwise = c :: acc

-- Whether normalized components hold a `..` after a named component.
popsNamed : Bool -> List String -> Bool
popsNamed _ [] = False
popsNamed named (c :: cs) =
  if c == ".." then named || popsNamed named cs else popsNamed True cs

-- Coverage of normalized forms: an exact path admits itself; a pattern admits
-- its directory when its stem is empty, and every path under the directory
-- whose next component begins with the stem, never a `..` that climbs out of
-- it.  Two popping elements are compared the same way, component for
-- component, a `..` being a component like any other there.
pathSub : PathKey -> PathKey -> Bool
pathSub _ KAll = True
pathSub KAll _ = False
pathSub (KPopped a) (KPopped b) = pathSub a b
pathSub (KPopped _) _ = False
pathSub _ (KPopped _) = False
pathSub (KExact a xs) (KExact b ys) = a == b && xs == ys
pathSub (KExact a xs) (KPattern b dir stem) =
  a == b && (xs == dir && stem == "" || underDir dir stem xs)
pathSub (KPattern _ _ _) (KExact _ _) = False
pathSub (KPattern a d1 s1) (KPattern b d2 s2) =
  a == b && (d1 == d2 && startsWith s2 s1 || underDir d2 s2 d1)

-- Why a path that a reader would take to lie within a bound does not: a `..` after a
-- named directory, which the checker does not resolve, a last component `.` or `..`,
-- which names a directory where the bound's text has it begin a name, or a text
-- appended to the bound's directory with no `/` between them (`unspelledParam`).
-- A reason of its own, read by the diagnostics alone.
-- lint-disable-next-line rule-clone-type
public export data PathRefusal =
  | ClimbsOut
  | FinalDots String
  | NoSeparator
  deriving (Eq, Debug)

-- The reason [lo] is not within [hi], when it is one of those.
export
pathRefusal : Param -> Param -> Option PathRefusal
-- Two text elements compare as text, where `..` is two characters.
pathRefusal (PPrefix _) (PPrefix _) = None
pathRefusal lo hi = match (pathText lo, pathText hi)
  _ if dsub lo hi => None
  -- A last component `..` of a popping path is a `..` after a named
  -- directory.
  (Some (KPopped a, ta), Some (KPopped b, _)) => match endsInDots a b ta
    Some "." => Some (FinalDots ".")
    _ => if differByName a b then None else Some ClimbsOut
  (Some (KPopped _, _), Some _) => Some ClimbsOut
  (Some _, Some (KPopped _, _)) => Some ClimbsOut
  _ if directoryPattern hi
    && not (isSubTop lo)
    && dsub lo (unspelledParam hi)
    && dsub (unspelledParam hi) lo => Some NoSeparator
  (Some (ka, a), Some (kb, _)) => map FinalDots (endsInDots ka kb a)
  _ => None

-- The last component of the exact path written [a], when it is `.` or `..`
-- and the pattern begins as the path does: the path is the pattern's
-- directory, or the one above it, and the pattern's stem begins those dots, so
-- it holds names that begin with them.  The components are compared, since a
-- text is not written in its normal form; a `..` at the root of an absolute
-- path is none of them (`lexicalStep`).
endsInDots : PathKey -> PathKey -> String -> Option String
endsInDots (KExact r1 xs) (KPattern r2 dir stem) a =
  let final = match splitLast (splitOnChar '/' a)
    Some (_, name) => name
    None => a
  let atRoot = r1 == Absolute && isEmptyL dir
  let above = if atRoot then dir else dir ++ [".."]
  let begun = final == "." && xs == dir || final == ".." && xs == above
  if r1 == r2 && begun && startsWith stem final then Some final else None
endsInDots _ _ _ = None

-- Whether two keys of popping elements part at a name with every `..` of
-- both before it.  One is then another name of a directory both are spelled
-- with, or a wider pattern of it, and no `..` is why it is not within the
-- other.
differByName : PathKey -> PathKey -> Bool
differByName a b = match (keyNames a, keyNames b)
  (Some (r1, xs), Some (r2, ys)) => r1 == r2 && partPastDots xs ys
  _ => False

partPastDots : List String -> List String -> Bool
partPastDots (x :: xs) (y :: ys)
  | x == y = partPastDots xs ys
partPastDots xs ys = not (anyList (== "..") (xs ++ ys))

-- A key's components.  A pattern's stem is marked, so that it is no
-- component: the stem `..` begins names and is no step up.
keyNames : PathKey -> Option (Root, List String)
keyNames (KExact root xs) = Some (root, xs)
keyNames (KPattern root dir stem) = Some (root, dir ++ ["\{stem}*"])
keyNames (KAll | KPopped _) = None

-- A pattern of everything under one named directory, `d/*`.
directoryPattern : Param -> Bool
directoryPattern p = match pathText p
  Some (KPattern _ (_ :: _) "", _) => True
  _ => False

-- A path element's normalized form and its text; a program looked up in `PATH`
-- is not a path.  A text element has the form it is read with where a path is
-- taken (`textSub`).
pathText : Param -> Option (PathKey, String)
pathText (PPath (Some s)) = Some (pathKey s, pathSpelling s)
pathText (PPrefix (Some s)) = Some (pathKey s, s)
pathText (PProgram (Some s))
  | isProgramName s = None
  | otherwise = Some (programKey s, programSpelling s)
pathText _ = None

-- No `..` follows the directory: one that did would leave it, or pop a name
-- under it that can be a link.
underDir : List String -> String -> List String -> Bool
underDir dir stem xs = match dropListPrefix dir xs
  Some (next :: rest) =>
    startsWith stem next && not (anyList (== "..") (next :: rest))
  _ => False

dropListPrefix : List String -> List String -> Option (List String)
dropListPrefix [] xs = Some xs
dropListPrefix (d :: ds) (x :: xs) =
  if d == x then dropListPrefix ds xs else None
dropListPrefix _ [] = None

-- The join of two path elements: the pattern their common text begins, when
-- it covers both, else the domain's top. Only a value's abstraction past
-- `setCardCap` folds elements by the join (`authWidenValue`), and a later
-- suffix extends the pattern, so it is formed from the text both begin with.
pathJoin : String -> String -> Param
pathJoin a b = PPath (joinSpellings pathSpelling pathKey a b)

programJoin : String -> String -> Param
programJoin a b = PProgram (joinSpellings programSpelling programKey a b)

joinSpellings : (String -> String) ->
  (String -> PathKey) ->
  String ->
  String ->
  Option String
joinSpellings spelling key a b =
  let ca = prefixConcrete (spelling a)
  let cb = prefixConcrete (spelling b)
  let k = commonPrefixLen ca cb 0
  if spelling a == spelling b then
    Some a
  else if k == 0 then
    None
  else
    let joined = spelling (stringSlice 0 k ca ++ "*")
    let jk = key joined
    if pathSub (key a) jk && pathSub (key b) jk then Some joined else None

-- ── Program elements ───────────────────────────────────────────────────────
-- An element of a label that starts programs. One with a `/` before any
-- trailing `*` is a path and is ordered as one. One without is a name, which
-- the runtime looks up in `PATH`: `"git"` admits that name, and `"git*"` the
-- names that begin with it. `"./git"` is the file in the working directory,
-- another program, so the append form of a relative path keeps a `/`.
export
programSpelling : String -> String
programSpelling s
  | isProgramName s = s
  | otherwise =
    let spelled = pathSpelling s
    if isProgramName spelled then "./" ++ spelled else spelled

programKey : String -> PathKey
programKey s
  | s == "*" || not (isProgramName s) = pathKey s
  | isPrefixPattern s = KPattern Search [] (prefixConcrete s)
  | otherwise = KExact Search [s]

isProgramName : String -> Bool
isProgramName s = listLen (splitOnChar '/' s) == 1

-- An element the runtime resolves with the file system, a path or a program.
isFileParam : Param -> Bool
isFileParam (PPath _) = True
isFileParam (PProgram _) = True
isFileParam _ = False

-- The maximal elements of a join that holds such an element. Two spellings of
-- one exact path are both kept unless they are one append form, since a
-- suffix appended later extends each differently (`pathSpelling`). Path
-- elements alone are swept in order of key text (`pathKeyText`); a join that
-- also holds a text element compares every pair, since there each pair takes
-- its covering side's order.
maximalPaths : List Param -> List Param
maximalPaths ps =
  if allList isFileParam ps then
    pathSweep (sortByKey pathEntryOrder (map pathEntry ps)) [] None []
  else
    fold (acc p => keepMaximalPath p acc) [] ps

keepMaximalPath : Param -> List Param -> List Param
keepMaximalPath p acc =
  if anyList (q => pathCovers q p) acc then
    acc
  else
    p :: filterList (q => not (pathCovers p q)) acc

pathCovers : Param -> Param -> Bool
pathCovers q p =
  absorbs q p && (paramSpelling p == paramSpelling q || not (absorbs p q))

-- Whether the antichain of [ps] is one list of elements however they are
-- grouped before it is taken: one domain, and no two elements that stand for
-- each other yet are written differently. A Product's elements are regrouped
-- along an axis, and a path beside a text element is compared in the covering
-- side's order, so neither is known to be.
export
joinsInAnyGrouping : List Param -> Bool
joinsInAnyGrouping [] = True
joinsInAnyGrouping (p :: ps) = match p
  PUnit =>
    allList
      (q => match q
        PUnit => True
        _ => False)
      ps
  PPrefix _ =>
    allList
      (q => match q
        PPrefix _ => True
        _ => False)
      ps
  PSet _ =>
    allList
      (q => match q
        PSet _ => True
        _ => False)
      ps
  PPath _ =>
    allList
      (q => match q
        PPath (Some s) => paramSpelling q == s
        PPath None => True
        _ => False)
      (p :: ps)
  PProgram _ =>
    allList
      (q => match q
        PProgram (Some s) => paramSpelling q == s
        PProgram None => True
        _ => False)
      (p :: ps)
  PProduct _ => False

paramSpelling : Param -> String
paramSpelling (PPrefix (Some s)) = s
paramSpelling (PPath (Some s)) = pathSpelling s
paramSpelling (PProgram (Some s)) = programSpelling s
paramSpelling _ = ""

-- A path element for the sweep: its key's text, whether it can cover another
-- element, its key, its append form, and the element.
data PathEntry = PathEntry String Bool PathKey String Param

pathEntry : Param -> PathEntry
pathEntry (p@(PPath (Some s))) = keyedEntry (pathKey s) p
pathEntry (p@(PProgram (Some s))) = keyedEntry (programKey s) p
pathEntry p = PathEntry "" True KAll "*" p

keyedEntry : PathKey -> Param -> PathEntry
keyedEntry k p =
  PathEntry (pathKeyText k) (keyCoversOthers k) k (paramSpelling p) p

-- A key's text begins with the text of every key that covers it (`pathSub`),
-- so the elements a key covers follow it consecutively in text order.
-- Components never hold `/`, which separates them.
pathKeyText : PathKey -> String
pathKeyText KAll = ""
pathKeyText (KExact root xs) = "\{rootTag root}\{componentsText xs}/"
pathKeyText (KPattern root dir stem) =
  "\{rootTag root}\{componentsText dir}/\{stem}"
pathKeyText (KPopped k) = "x" ++ pathKeyText k

rootTag : Root -> String
rootTag Absolute = "a"
rootTag Working = "r"
rootTag Search = "n"

componentsText : List String -> String
componentsText xs = joinWith "" (map ("/" ++ _) xs)

keyCoversOthers : PathKey -> Bool
keyCoversOthers KAll = True
keyCoversOthers (KPattern _ _ _) = True
keyCoversOthers (KPopped k) = keyCoversOthers k
keyCoversOthers (KExact _ _) = False

-- By key text; of one text, an element that can cover before one that
-- cannot, then by append form, so repeats are adjacent.
pathEntryOrder : PathEntry -> PathEntry -> Bool
pathEntryOrder (PathEntry a ca _ sa _) (PathEntry b cb _ sb _) =
  match stringCompare a b
    Lt => True
    Gt => False
    Eq => if ca == cb then stringCompare sa sb /= Gt else ca

-- One pass in key-text order. The open covering elements form a chain, each
-- one's text beginning the next's; an element is dropped when one of them
-- covers it, or when it repeats the last kept non-covering element's key text
-- and append form.
pathSweep : List PathEntry ->
  List PathEntry ->
  Option (String, String) ->
  List Param ->
  List Param
pathSweep [] _ _ kept = kept
pathSweep ((e@(PathEntry t covers _ sp p)) :: rest) open last kept =
  let still = dropOpenNotPrefix t open
  if anyList (entryCovers e) still || last == Some (t, sp) then
    pathSweep rest still last kept
  else if covers then
    pathSweep rest (e :: still) last (p :: kept)
  else
    pathSweep rest still (Some (t, sp)) (p :: kept)

dropOpenNotPrefix : String -> List PathEntry -> List PathEntry
dropOpenNotPrefix _ [] = []
dropOpenNotPrefix t ((o@(PathEntry ot _ _ _ _)) :: os) =
  if startsWith ot t then o :: os else dropOpenNotPrefix t os

-- Whether the open element [q] covers [e]: it contains it, and not only as
-- another spelling of one path.
entryCovers : PathEntry -> PathEntry -> Bool
entryCovers (PathEntry _ _ k sp _) (PathEntry _ _ qk qsp _) =
  pathSub k qk && (sp == qsp || not (pathSub qk k))

-- Whether a path element's normalized form lies above the working directory:
-- a relative path that begins by climbing out of it.
export
pathClimbs : Param -> Bool
pathClimbs (PPath (Some s)) = match pathKey s
  KExact Working (".." :: _) => True
  KPattern Working (".." :: _) _ => True
  _ => False
pathClimbs _ = False

-- A Prefix term read at a label of [top]'s domain takes that label's order: a
-- constant written without a label (a qualifier's literal) becomes a path
-- element at a path label and a program element at a program one.  A text
-- pattern with no `/` holds names and paths alike (`"usr*"` holds `"usr-x"`
-- and `"usr/x"`), and no program element does, a name pattern admitting no
-- path: at a program label it is the whole domain.
export
retagParam : Param -> Param -> Param
retagParam (PPath _) (PPrefix (Some s)) = canonParam (PPath (Some s))
retagParam (PProgram _) (PPrefix (Some s))
  | s /= "*" && isProgramName s && isPrefixPattern s = PProgram None
  | otherwise = canonParam (PProgram (Some s))
retagParam _ p = p
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "filterList" false) (mem "joinWith" false) (mem "sortUniqS" false) (mem "startsWith" false) (mem "endsWith" false) (mem "contains" false) (mem "allList" false) (mem "anyList" false) (mem "reverseL" false) (mem "lenKey" false) (mem "escStr" false) (mem "splitOnChar" false) (mem "splitLast" false) (mem "isEmptyL" false) (mem "lookupAssoc" false))))
(DUse false (UseAlias ("set") "S"))
(DData Public "Param" () ((variant "PUnit" (ConPos)) (variant "PPrefix" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "PPath" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "PProgram" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "PSet" (ConPos (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))) (variant "PProduct" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))) ())
(DTypeSig true "canonParam" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "canonParam" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "PPrefix") (EVar "None")) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "canonParam" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "PPath") (EVar "None")) (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "canonParam" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "PProgram") (EVar "None")) (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "canonParam" ((PCon "PProduct" (PVar "ax"))) (EApp (EVar "productNorm") (EVar "ax")))
(DFunDef false "canonParam" ((PVar "p")) (EVar "p"))
(DTypeSig true "subTopOf" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "subTopOf" ((PCon "PPrefix" PWild)) (EApp (EVar "PPrefix") (EVar "None")))
(DFunDef false "subTopOf" ((PCon "PPath" PWild)) (EApp (EVar "PPath") (EVar "None")))
(DFunDef false "subTopOf" ((PCon "PProgram" PWild)) (EApp (EVar "PProgram") (EVar "None")))
(DFunDef false "subTopOf" ((PCon "PSet" PWild)) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "subTopOf" ((PCon "PProduct" (PVar "ax"))) (EApp (EVar "PProduct") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "subTopOf") (EApp (EVar "snd") (EVar "a")))))) (EVar "ax"))))
(DFunDef false "subTopOf" (PWild) (EVar "PUnit"))
(DTypeSig true "productPrimaryLift" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "String") (TyCon "Param"))))
(DFunDef false "productPrimaryLift" ((PList) PWild) (EApp (EVar "PProduct") (EListLit)))
(DFunDef false "productPrimaryLift" ((PCons (PTuple (PVar "name") (PVar "top")) (PVar "rest")) (PVar "s")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "subTopOf") (EApp (EVar "snd") (EVar "a")))))) (EVar "rest"))) (DoExpr (EMatch (EVar "top") (arm (PCon "PPrefix" PWild) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))) (EVar "others")))) (arm (PCon "PSet" PWild) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "PSet") (EApp (EVar "Some") (EListLit (EVar "s"))))) (EVar "others")))) (arm PWild () (EApp (EVar "subTopOf") (EApp (EVar "PProduct") (EBinOp "::" (ETuple (EVar "name") (EVar "top")) (EVar "rest")))))))))
(DTypeSig true "productOver" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "Param"))))
(DFunDef false "productOver" ((PVar "schema") (PVar "written")) (EApp (EVar "productNorm") (EApp (EApp (EVar "map") (EApp (EVar "axisOver") (EVar "written"))) (EVar "schema"))))
(DTypeSig false "axisOver" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyTuple (TyCon "String") (TyCon "Param")))))
(DFunDef false "axisOver" ((PVar "written") (PTuple (PVar "name") (PVar "top"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "written")) (arm (PCon "Some" (PCon "PUnit")) () (ETuple (EVar "name") (EApp (EVar "subTopOf") (EVar "top")))) (arm (PCon "Some" (PVar "v")) () (ETuple (EVar "name") (EVar "v"))) (arm (PCon "None") () (ETuple (EVar "name") (EApp (EVar "subTopOf") (EVar "top"))))))
(DTypeSig true "extendParam" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "extendParam" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s"))) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (ELit (LString "*"))))))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (ELit (LString "*")))))))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (ELit (LString "*")))))))) (arm (PCon "PProduct" (PCons (PTuple (PVar "name") (PVar "v")) (PVar "rest"))) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "extendParam") (EVar "v"))) (EVar "rest")))) (arm (PVar "q") () (EApp (EVar "subTopOf") (EVar "q")))))
(DTypeSig true "patternCloseParam" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "patternCloseParam" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s"))) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "s")) (EApp (EVar "PPath") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (ELit (LString "*"))))) (EApp (EVar "PPath") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (ELit (LString "/*")))))))) (arm (PCon "PProduct" (PCons (PTuple (PVar "name") (PVar "v")) (PVar "rest"))) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "patternCloseParam") (EVar "v"))) (EVar "rest")))) (arm (PVar "q") () (EApp (EVar "extendParam") (EVar "q")))))
(DTypeSig true "extendClosedParam" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "extendClosedParam" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) ((GBool (EApp (EVar "stopsOnDots") (EVar "s")))) (EApp (EVar "PPrefix") (EVar "None"))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) ((GBool (EApp (EVar "stopsOnDots") (EVar "s")))) (EApp (EVar "PPath") (EVar "None"))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) ((GBool (EApp (EVar "stopsOnDots") (EVar "s")))) (EApp (EVar "PProgram") (EVar "None"))) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EMatch (EApp (EVar "dotDirectory") (EVar "s")) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "PPrefix") (EVar "None"))) (arm (PCon "Some" (PVar "dir")) () (EApp (EVar "PPrefix") (EApp (EVar "Some") (EBinOp "++" (EVar "dir") (ELit (LString "*")))))) (arm (PCon "None") () (EApp (EVar "extendParam") (EVar "p"))))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EMatch (EApp (EVar "dotDirectory") (EVar "s")) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (ELit (LString "./*")))))) (arm (PCon "Some" (PVar "dir")) () (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EBinOp "++" (EVar "dir") (ELit (LString "*"))))))) (arm (PCon "None") () (EApp (EVar "extendParam") (EVar "p"))))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EMatch (EApp (EVar "dotDirectory") (EVar "s")) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "PProgram") (EVar "None"))) (arm (PCon "Some" (PVar "dir")) () (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EBinOp "++" (EVar "dir") (ELit (LString "*"))))))) (arm (PCon "None") () (EApp (EVar "extendParam") (EVar "p"))))) (arm (PCon "PProduct" (PCons (PTuple (PVar "name") (PVar "v")) (PVar "rest"))) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "extendClosedParam") (EVar "v"))) (EVar "rest")))) (arm (POr (PCon "PUnit") (PCon "PSet" PWild) (PCon "PPrefix" (PCon "None")) (PCon "PPath" (PCon "None")) (PCon "PProgram" (PCon "None")) (PCon "PProduct" (PList))) () (EApp (EVar "extendParam") (EVar "p")))))
(DTypeSig false "stopsOnDots" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "stopsOnDots" ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isPrefixPattern") (EVar "s"))) (EBinOp "||" (EBinOp "==" (EVar "s") (ELit (LString ".."))) (EApp (EApp (EVar "endsWith") (ELit (LString "/.."))) (EVar "s")))))
(DTypeSig false "dotDirectory" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "dotDirectory" ((PVar "s")) (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EVar "None") (EIf (EBinOp "==" (EVar "s") (ELit (LString "."))) (EApp (EVar "Some") (ELit (LString ""))) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/."))) (EVar "s")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 1)))) (EVar "s"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "appendParam" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyCon "Param"))))
(DFunDef false "appendParam" ((PVar "suffix") (PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "not") (EApp (EVar "isPrefixPattern") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (EVar "suffix"))))) (EIf (EApp (EVar "climbsBack") (EVar "suffix")) (EApp (EVar "PPrefix") (EVar "None")) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "not") (EApp (EVar "isPrefixPattern") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (EVar "suffix"))))) (EIf (EApp (EVar "climbsBack") (EVar "suffix")) (EApp (EVar "PPath") (EVar "None")) (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s")))))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "not") (EApp (EVar "isPrefixPattern") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (EVar "suffix"))))) (EIf (EBinOp "||" (EApp (EVar "climbsBack") (EVar "suffix")) (EBinOp "&&" (EApp (EVar "isProgramName") (EVar "s")) (EApp (EVar "hasSlash") (EVar "suffix")))) (EApp (EVar "PProgram") (EVar "None")) (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s")))))) (arm (PCon "PProduct" (PCons (PTuple (PVar "name") (PVar "v")) (PVar "rest"))) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EApp (EVar "appendParam") (EVar "suffix")) (EVar "v"))) (EVar "rest")))) (arm (PVar "q") () (EApp (EVar "subTopOf") (EVar "q")))))
(DTypeSig true "unspelledParam" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "unspelledParam" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EApp (EApp (EVar "unspelledPath") (ELit (LString ""))) (EApp (EVar "pathKey") (EVar "s"))) (EVar "s"))))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "isProgramName") (EVar "s")) (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EApp (EApp (EVar "unspelledPath") (ELit (LString "./"))) (EApp (EVar "pathKey") (EVar "s"))) (EVar "s")))))) (arm (PCon "PProduct" (PCons (PTuple (PVar "name") (PVar "v")) (PVar "rest"))) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "unspelledParam") (EVar "v"))) (EVar "rest")))) (arm (PAs "q" (POr (PCon "PUnit") (PCon "PPrefix" PWild) (PCon "PPath" (PCon "None")) (PCon "PProgram" (PCon "None")) (PCon "PSet" PWild) (PCon "PProduct" (PList)))) () (EVar "q"))))
(DTypeSig false "unspelledPath" (TyFun (TyCon "String") (TyFun (TyCon "PathKey") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "unspelledPath" (PWild (PCon "KAll") (PVar "s")) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "unspelledPath" ((PVar "here") (PCon "KExact" (PVar "root") (PVar "xs")) PWild) (EApp (EApp (EApp (EVar "beginning") (EVar "here")) (EVar "root")) (EVar "xs")))
(DFunDef false "unspelledPath" (PWild (PCon "KPattern" PWild (PList) (PLit (LString ""))) (PVar "s")) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "unspelledPath" ((PVar "here") (PCon "KPattern" (PVar "root") (PVar "dir") (PLit (LString ""))) PWild) (EApp (EApp (EApp (EVar "beginning") (EVar "here")) (EVar "root")) (EVar "dir")))
(DFunDef false "unspelledPath" (PWild (PCon "KPattern" PWild PWild PWild) (PVar "s")) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "unspelledPath" (PWild (PCon "KPopped" PWild) PWild) (EVar "None"))
(DTypeSig false "beginning" (TyFun (TyCon "String") (TyFun (TyCon "Root") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "beginning" ((PVar "here") (PVar "root") (PVar "xs")) (EMatch (EApp (EVar "splitLast") (EVar "xs")) (arm (PCon "None") () (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EApp (EVar "rootedText") (EVar "here")) (EVar "root")) (EListLit)) (ELit (LString "*"))))) (arm (PCon "Some" (PTuple PWild (PLit (LString "..")))) () (EVar "None")) (arm (PCon "Some" PWild) () (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EApp (EVar "rootedText") (EVar "here")) (EVar "root")) (EVar "xs")) (ELit (LString "*")))))))
(DTypeSig false "rootedText" (TyFun (TyCon "String") (TyFun (TyCon "Root") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "rootedText" (PWild (PCon "Absolute") (PVar "xs")) (EBinOp "++" (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "xs"))))
(DFunDef false "rootedText" (PWild (PCon "Working") (PList)) (ELit (LString "./")))
(DFunDef false "rootedText" ((PVar "here") (PCon "Working") (PVar "xs")) (EBinOp "++" (EVar "here") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "xs"))))
(DFunDef false "rootedText" (PWild (PCon "Search") (PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "xs")))
(DTypeSig true "patternKeepsSuffix" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "patternKeepsSuffix" ((PVar "top") (PVar "suffix")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "climbsBack") (EVar "suffix"))) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EApp (EVar "orderKey") (EVar "top")) (ELit (LString "program"))) (EApp (EVar "hasSlash") (EVar "suffix"))))))
(DTypeSig false "climbsBack" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "climbsBack" ((PVar "suffix")) (EApp (EApp (EVar "contains") (ELit (LString ".."))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "suffix"))))
(DTypeSig false "hasSlash" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasSlash" ((PVar "s")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s"))) (ELit (LInt 1))))
(DTypeSig true "djoin" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Param"))))
(DFunDef false "djoin" ((PVar "p1") (PVar "p2")) (EApp (EApp (EVar "djoinN") (EApp (EVar "canonParam") (EVar "p1"))) (EApp (EVar "canonParam") (EVar "p2"))))
(DTypeSig true "djoinN" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Param"))))
(DFunDef false "djoinN" ((PCon "PUnit") (PCon "PUnit")) (EVar "PUnit"))
(DFunDef false "djoinN" ((PCon "PPrefix" (PCon "None")) PWild) (EApp (EVar "PPrefix") (EVar "None")))
(DFunDef false "djoinN" (PWild (PCon "PPrefix" (PCon "None"))) (EApp (EVar "PPrefix") (EVar "None")))
(DFunDef false "djoinN" ((PCon "PPrefix" (PCon "Some" (PVar "a"))) (PCon "PPrefix" (PCon "Some" (PVar "b")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "a"))) (EBlock (DoLet false false (PVar "ca") (EApp (EVar "prefixConcrete") (EVar "a"))) (DoLet false false (PVar "cb") (EApp (EVar "prefixConcrete") (EVar "b"))) (DoLet false false (PVar "k") (EApp (EApp (EApp (EVar "commonPrefixLen") (EVar "ca")) (EVar "cb")) (ELit (LInt 0)))) (DoLet false false (PVar "joined") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "k")) (EVar "ca")) (ELit (LString "*")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EApp (EApp (EVar "textSub") (EVar "a")) (EVar "joined"))) (EApp (EApp (EVar "textSub") (EVar "b")) (EVar "joined"))) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "joined"))) (EApp (EVar "PPrefix") (EVar "None")))))))
(DFunDef false "djoinN" ((PCon "PPath" (PCon "None")) PWild) (EApp (EVar "PPath") (EVar "None")))
(DFunDef false "djoinN" (PWild (PCon "PPath" (PCon "None"))) (EApp (EVar "PPath") (EVar "None")))
(DFunDef false "djoinN" ((PCon "PPath" (PCon "Some" (PVar "a"))) (PCon "PPath" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathJoin") (EVar "a")) (EVar "b")))
(DFunDef false "djoinN" ((PCon "PPath" (PCon "Some" (PVar "a"))) (PCon "PPrefix" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathJoin") (EVar "a")) (EVar "b")))
(DFunDef false "djoinN" ((PCon "PPrefix" (PCon "Some" (PVar "a"))) (PCon "PPath" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathJoin") (EVar "a")) (EVar "b")))
(DFunDef false "djoinN" ((PCon "PProgram" (PCon "None")) PWild) (EApp (EVar "PProgram") (EVar "None")))
(DFunDef false "djoinN" (PWild (PCon "PProgram" (PCon "None"))) (EApp (EVar "PProgram") (EVar "None")))
(DFunDef false "djoinN" ((PCon "PProgram" (PCon "Some" (PVar "a"))) (PCon "PProgram" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "programJoin") (EVar "a")) (EVar "b")))
(DFunDef false "djoinN" ((PAs "p" (PCon "PProgram" (PCon "Some" PWild))) (PAs "q" (PCon "PPrefix" (PCon "Some" PWild)))) (EApp (EApp (EVar "djoinN") (EVar "p")) (EApp (EApp (EVar "retagParam") (EVar "p")) (EVar "q"))))
(DFunDef false "djoinN" ((PAs "p" (PCon "PPrefix" (PCon "Some" PWild))) (PAs "q" (PCon "PProgram" (PCon "Some" PWild)))) (EApp (EApp (EVar "djoinN") (EApp (EApp (EVar "retagParam") (EVar "q")) (EVar "p"))) (EVar "q")))
(DFunDef false "djoinN" ((PCon "PSet" (PCon "None")) PWild) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "djoinN" (PWild (PCon "PSet" (PCon "None"))) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "djoinN" ((PCon "PSet" (PCon "Some" (PVar "a"))) (PCon "PSet" (PCon "Some" (PVar "b")))) (EBlock (DoLet false false (PVar "u") (EApp (EVar "sortUniqS") (EBinOp "++" (EVar "a") (EVar "b")))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "u")) (EVar "setCardCap")) (EApp (EVar "PSet") (EVar "None")) (EApp (EVar "PSet") (EApp (EVar "Some") (EVar "u")))))))
(DFunDef false "djoinN" ((PAs "p" (PCon "PProduct" (PVar "ax"))) (PAs "q" (PCon "PProduct" (PVar "bx")))) (EIf (EBinOp "==" (EApp (EVar "domainKey") (EVar "p")) (EApp (EVar "domainKey") (EVar "q"))) (EApp (EVar "productNorm") (EApp (EApp (EVar "map") (EApp (EVar "joinAxis") (EVar "bx"))) (EVar "ax"))) (EApp (EVar "subTopOf") (EVar "p"))))
(DFunDef false "djoinN" ((PVar "p") PWild) (EApp (EVar "subTopOf") (EVar "p")))
(DTypeSig true "dantichain" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "dantichain" ((PVar "ps")) (EBlock (DoLet false false (PVar "cs") (EApp (EApp (EVar "map") (EVar "canonParam")) (EVar "ps"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "isSubTop")) (EVar "cs")) (EApp (EVar "not") (EApp (EVar "sameShape") (EVar "cs")))) (EListLit (EApp (EVar "subTopOf") (EApp (EVar "headParam") (EVar "cs")))) (EMatch (EVar "cs") (arm (PCons (PCon "PSet" PWild) PWild) () (EListLit (EApp (EVar "PSet") (EApp (EVar "Some") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EVar "setMembers")) (EVar "cs"))))))) (arm (PCons (PCon "PPrefix" PWild) PWild) () (EIf (EApp (EApp (EVar "anyList") (EVar "isFileParam")) (EVar "cs")) (EApp (EVar "sortParams") (EApp (EVar "maximalPaths") (EVar "cs"))) (EApp (EVar "sortParams") (EApp (EVar "maximalPrefixes") (EVar "cs"))))) (arm (PCons (PCon "PPath" PWild) PWild) () (EApp (EVar "sortParams") (EApp (EVar "maximalPaths") (EVar "cs")))) (arm (PCons (PCon "PProgram" PWild) PWild) () (EApp (EVar "sortParams") (EApp (EVar "maximalPaths") (EVar "cs")))) (arm (PCons (PCon "PProduct" PWild) PWild) () (EApp (EVar "sortParams") (EApp (EVar "canonProducts") (EVar "cs")))) (arm (PList) () (EListLit)) (arm PWild () (EApp (EVar "sortParams") (EApp (EVar "maximalOf") (EVar "cs")))))))))
(DTypeSig true "writtenSetProblem" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "writtenSetProblem" ((PVar "ps")) (EBlock (DoLet false false (PVar "cs") (EApp (EApp (EVar "map") (EVar "canonParam")) (EVar "ps"))) (DoLet false false (PVar "written") (EMatch (EVar "cs") (arm (PCons (PCon "PSet" PWild) PWild) () (EApp (EVar "dantichain") (EVar "cs"))) (arm PWild () (EApp (EVar "maximalOf") (EVar "cs"))))) (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "written"))) (DoLet false false (PVar "bigs") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "setCardCap")))) (EApp (EApp (EVar "map") (EVar "largestSet")) (EBinOp "++" (EVar "written") (EApp (EVar "dantichain") (EVar "cs")))))) (DoExpr (EIf (EBinOp ">" (EVar "n") (EVar "setCardCap")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a bound admits at most ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "setCardCap")))) (ELit (LString " elements of one label, and this one writes "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "; write a pattern that covers several of them")))) (EMatch (EVar "bigs") (arm (PCons (PVar "big") PWild) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a set holds at most ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "setCardCap")))) (ELit (LString " members, and this one has "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "big")))) (ELit (LString ""))))) (arm (PList) () (EVar "None")))))))
(DTypeSig true "dsubAny" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "Bool"))))
(DFunDef false "dsubAny" ((PVar "p") (PVar "qs")) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "canonParam") (EVar "p"))) (DoLet false false (PVar "cqs") (EApp (EApp (EVar "map") (EVar "canonParam")) (EVar "qs"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "dsubN") (EVar "cp"))) (EVar "cqs")) (EMatch (EVar "cp") (arm (PCon "PProduct" PWild) () (EApp (EApp (EVar "allList") (ELam ((PVar "s")) (EApp (EApp (EVar "anyList") (EApp (EVar "dsubN") (EVar "s"))) (EVar "cqs")))) (EApp (EVar "singletonsOf") (EVar "cp")))) (arm PWild () (EVar "False")))))))
(DTypeSig true "dresidue" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "dresidue" ((PVar "p") (PVar "qs")) (EIf (EApp (EApp (EVar "dsubAny") (EVar "p")) (EVar "qs")) (EListLit) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "canonParam") (EVar "p"))) (DoExpr (EMatch (EVar "cp") (arm (PCon "PSet" (PCon "Some" (PVar "xs"))) () (EBlock (DoLet false false (PVar "held") (EApp (EVar "S.fromList") (EApp (EApp (EVar "flatMap") (ELam ((PVar "q")) (EApp (EVar "setMembers") (EApp (EVar "canonParam") (EVar "q"))))) (EVar "qs")))) (DoExpr (EListLit (EApp (EVar "PSet") (EApp (EVar "Some") (EApp (EApp (EVar "filterList") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "x")) (EVar "held"))))) (EVar "xs")))))))) (arm (PCon "PProduct" PWild) () (EApp (EApp (EVar "filterList") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EApp (EVar "dsubAny") (EVar "s")) (EVar "qs"))))) (EApp (EVar "singletonsOf") (EVar "cp")))) (arm PWild () (EListLit (EVar "cp"))))))))
(DTypeSig false "setMembers" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "setMembers" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EVar "xs"))
(DFunDef false "setMembers" (PWild) (EListLit))
(DTypeSig false "largestSet" (TyFun (TyCon "Param") (TyCon "Int")))
(DFunDef false "largestSet" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EApp (EVar "listLen") (EVar "xs")))
(DFunDef false "largestSet" ((PCon "PProduct" (PVar "ax"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "max") (EVar "acc")) (EApp (EVar "largestSet") (EApp (EVar "snd") (EVar "a")))))) (ELit (LInt 0))) (EVar "ax")))
(DFunDef false "largestSet" ((POr (PCon "PUnit") (PCon "PPrefix" PWild) (PCon "PPath" PWild) (PCon "PProgram" PWild) (PCon "PSet" PWild))) (ELit (LInt 0)))
(DTypeSig false "headParam" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "Param")))
(DFunDef false "headParam" ((PCons (PVar "p") PWild)) (EVar "p"))
(DFunDef false "headParam" ((PList)) (EVar "PUnit"))
(DTypeSig false "maximalOf" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "maximalOf" ((PVar "ps")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EVar "keepMaximal") (EVar "p")) (EVar "acc")))) (EListLit)) (EVar "ps")))
(DTypeSig false "keepMaximal" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "keepMaximal" ((PVar "p") (PVar "acc")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "q")) (EApp (EApp (EVar "dsubN") (EVar "p")) (EVar "q")))) (EVar "acc")) (EVar "acc") (EBinOp "::" (EVar "p") (EApp (EApp (EVar "filterList") (ELam ((PVar "q")) (EApp (EVar "not") (EApp (EApp (EVar "dsubN") (EVar "q")) (EVar "p"))))) (EVar "acc")))))
(DTypeSig false "maximalPrefixes" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "maximalPrefixes" ((PVar "ps")) (EApp (EApp (EApp (EApp (EVar "prefixSweep") (EApp (EApp (EVar "sortByKey") (EVar "prefixOrder")) (EApp (EApp (EVar "map") (EVar "prefixEntry")) (EVar "ps")))) (EListLit)) (EVar "None")) (EListLit)))
(DData Private "PrefixEntry" () ((variant "PrefixEntry" (ConPos (TyCon "String") (TyCon "Bool") (TyCon "Param")))) ())
(DTypeSig false "prefixEntry" (TyFun (TyCon "Param") (TyCon "PrefixEntry")))
(DFunDef false "prefixEntry" ((PAs "p" (PCon "PPrefix" (PCon "Some" (PVar "s"))))) (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EApp (EApp (EVar "PrefixEntry") (EApp (EVar "prefixConcrete") (EVar "s"))) (EVar "True")) (EVar "p")) (EApp (EApp (EApp (EVar "PrefixEntry") (EVar "s")) (EVar "False")) (EVar "p"))))
(DFunDef false "prefixEntry" ((PVar "p")) (EApp (EApp (EApp (EVar "PrefixEntry") (ELit (LString ""))) (EVar "True")) (EVar "p")))
(DTypeSig false "prefixOrder" (TyFun (TyCon "PrefixEntry") (TyFun (TyCon "PrefixEntry") (TyCon "Bool"))))
(DFunDef false "prefixOrder" ((PCon "PrefixEntry" (PVar "a") (PVar "pa") PWild) (PCon "PrefixEntry" (PVar "b") (PVar "pb") PWild)) (EMatch (EApp (EApp (EVar "stringCompare") (EVar "a")) (EVar "b")) (arm (PCon "Lt") () (EVar "True")) (arm (PCon "Gt") () (EVar "False")) (arm (PCon "Eq") () (EBinOp "||" (EVar "pa") (EApp (EVar "not") (EVar "pb"))))))
(DTypeSig false "prefixSweep" (TyFun (TyApp (TyCon "List") (TyCon "PrefixEntry")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param")))))))
(DFunDef false "prefixSweep" ((PList) PWild PWild (PVar "kept")) (EVar "kept"))
(DFunDef false "prefixSweep" ((PCons (PCon "PrefixEntry" (PVar "c") (PVar "pat") (PVar "p")) (PVar "rest")) (PVar "open") (PVar "lastExact") (PVar "kept")) (EBlock (DoLet false false (PVar "still") (EApp (EApp (EVar "dropWhileNotPrefix") (EVar "c")) (EVar "open"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "o")) (EApp (EApp (EVar "absorbs") (EApp (EVar "snd") (EVar "o"))) (EVar "p")))) (EVar "still")) (EBinOp "&&" (EApp (EVar "not") (EVar "pat")) (EBinOp "==" (EVar "lastExact") (EApp (EVar "Some") (EVar "c"))))) (EApp (EApp (EApp (EApp (EVar "prefixSweep") (EVar "rest")) (EVar "still")) (EVar "lastExact")) (EVar "kept")) (EIf (EVar "pat") (EApp (EApp (EApp (EApp (EVar "prefixSweep") (EVar "rest")) (EBinOp "::" (ETuple (EVar "c") (EVar "p")) (EVar "still"))) (EVar "lastExact")) (EBinOp "::" (EVar "p") (EVar "kept"))) (EApp (EApp (EApp (EApp (EVar "prefixSweep") (EVar "rest")) (EVar "still")) (EApp (EVar "Some") (EVar "c"))) (EBinOp "::" (EVar "p") (EVar "kept"))))))))
(DTypeSig false "dropWhileNotPrefix" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "dropWhileNotPrefix" (PWild (PList)) (EListLit))
(DFunDef false "dropWhileNotPrefix" ((PVar "c") (PCons (PVar "o") (PVar "os"))) (EIf (EApp (EApp (EVar "startsWith") (EApp (EVar "fst") (EVar "o"))) (EVar "c")) (EBinOp "::" (EVar "o") (EVar "os")) (EApp (EApp (EVar "dropWhileNotPrefix") (EVar "c")) (EVar "os"))))
(DTypeSig false "singletonsOf" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "singletonsOf" ((PCon "PProduct" (PVar "ax"))) (EApp (EApp (EVar "map") (EVar "productNorm")) (EApp (EApp (EVar "axisChoices") (ELit (LString ""))) (EVar "ax"))))
(DFunDef false "singletonsOf" ((PVar "p")) (EListLit (EVar "p")))
(DTypeSig false "axisChoices" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))))
(DFunDef false "axisChoices" (PWild (PList)) (EListLit (EListLit)))
(DFunDef false "axisChoices" ((PVar "keep") (PCons (PTuple (PVar "n") (PCon "PSet" (PCon "Some" (PVar "xs")))) (PVar "rest"))) (EBlock (DoLet false false (PVar "tails") (EApp (EApp (EVar "axisChoices") (EVar "keep")) (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (EVar "keep")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "PSet") (EApp (EVar "Some") (EVar "xs")))) (EVar "$sec$s")))) (EVar "tails")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "x")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "PSet") (EApp (EVar "Some") (EListLit (EVar "x"))))) (EVar "$sec$s")))) (EVar "tails")))) (EVar "xs"))))))
(DFunDef false "axisChoices" ((PVar "keep") (PCons (PTuple (PVar "n") (PVar "p")) (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "n") (EVar "p")) (EVar "$sec$s")))) (EApp (EApp (EVar "axisChoices") (EVar "keep")) (EVar "rest"))))
(DTypeSig false "canonProducts" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "canonProducts" ((PVar "ps")) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "maximalOf") (EVar "ps"))) (DoExpr (EMatch (EApp (EVar "lastSetAxis") (EVar "kept")) (arm (PCon "None") () (EVar "kept")) (arm (PCon "Some" (PVar "axis")) () (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EApp (EVar "addGroup") (EVar "axis")) (EVar "p")) (EVar "acc")))) (EListLit)) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "rebuildGroup") (EVar "axis")) (EVar "groups"))) (EVar "groups")))))))))
(DTypeSig false "sameShape" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "Bool")))
(DFunDef false "sameShape" ((PList)) (EVar "True"))
(DFunDef false "sameShape" ((PCons (PVar "p") (PVar "ps"))) (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EBinOp "==" (EApp (EVar "domainKey") (EVar "q")) (EApp (EVar "domainKey") (EVar "p"))))) (EVar "ps")))
(DTypeSig true "domainKey" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "domainKey" ((PCon "PUnit")) (ELit (LString "u")))
(DFunDef false "domainKey" ((PCon "PPrefix" PWild)) (ELit (LString "p")))
(DFunDef false "domainKey" ((PCon "PPath" PWild)) (ELit (LString "p")))
(DFunDef false "domainKey" ((PCon "PProgram" PWild)) (ELit (LString "p")))
(DFunDef false "domainKey" ((PCon "PSet" PWild)) (ELit (LString "s")))
(DFunDef false "domainKey" ((PCon "PProduct" (PVar "ax"))) (EBinOp "++" (EBinOp "++" (ELit (LString "x(")) (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EApp (EVar "lenKey") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "domainKey") (EApp (EVar "snd") (EVar "a")))))) (EVar "ax")))) (ELit (LString ")"))))
(DTypeSig true "orderKey" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "orderKey" ((PCon "PPath" PWild)) (ELit (LString "path")))
(DFunDef false "orderKey" ((PCon "PProgram" PWild)) (ELit (LString "program")))
(DFunDef false "orderKey" (PWild) (ELit (LString "")))
(DTypeSig true "orderLabel" (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "orderLabel" ((PCon "PPath" PWild)) (EApp (EVar "Some") (ELit (LString "FileRead"))))
(DFunDef false "orderLabel" ((PCon "PProgram" PWild)) (EApp (EVar "Some") (ELit (LString "Exec"))))
(DFunDef false "orderLabel" (PWild) (EVar "None"))
(DTypeSig true "primaryTexts" (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "primaryTexts" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PProduct" (PCons (PTuple PWild (PVar "first")) (PVar "rest"))) ((GBool (EApp (EApp (EVar "allList") (ELam ((PVar "axis")) (EApp (EVar "isSubTop") (EApp (EVar "snd") (EVar "axis"))))) (EVar "rest")))) (EMatch (EVar "first") (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EApp (EVar "Some") (EListLit (EVar "s")))) (arm (PCon "PSet" (PCon "Some" (PAs "xs" (PCons PWild PWild)))) () (EApp (EVar "Some") (EVar "xs"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DData Private "PGroup" () ((variant "PGroup" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))) ())
(DTypeSig false "addGroup" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "PGroup")) (TyApp (TyCon "List") (TyCon "PGroup"))))))
(DFunDef false "addGroup" ((PVar "axis") (PVar "p") (PVar "gs0")) (ELetGroup ((lgb "go" (clause ((PVar "gs")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "otherAxes") (EVar "axis")) (EVar "p"))) (DoLet false false (PVar "key") (EApp (EVar "axesKey") (EVar "others"))) (DoLet false false (PVar "members") (EApp (EApp (EVar "axisMembers") (EVar "axis")) (EVar "p"))) (DoExpr (EMatch (EVar "gs") (arm (PList) () (EListLit (EApp (EApp (EApp (EApp (EVar "PGroup") (EVar "key")) (EVar "others")) (EVar "members")) (EApp (EVar "productAxes") (EVar "p"))))) (arm (PCons (PCon "PGroup" (PVar "k") (PVar "o") (PVar "ms") (PVar "t")) (PVar "rest")) () (EIf (EBinOp "==" (EVar "k") (EVar "key")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PGroup") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "unionMembers") (EVar "ms")) (EVar "members"))) (EVar "t")) (EVar "rest")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PGroup") (EVar "k")) (EVar "o")) (EVar "ms")) (EVar "t")) (EApp (EVar "go") (EVar "rest"))))))))))) (EApp (EVar "go") (EVar "gs0"))))
(DTypeSig false "productAxes" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))
(DFunDef false "productAxes" ((PCon "PProduct" (PVar "ax"))) (EVar "ax"))
(DFunDef false "productAxes" (PWild) (EListLit))
(DTypeSig false "withAxis" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))))
(DFunDef false "withAxis" ((PVar "name") (PVar "v") (PVar "axes")) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "a")) (EVar "name")) (ETuple (EVar "name") (EVar "v")) (EVar "a")))) (EVar "axes")))
(DTypeSig false "otherAxes" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "otherAxes" ((PVar "axis") (PCon "PProduct" (PVar "ax"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EBinOp "/=" (EApp (EVar "fst") (EVar "a")) (EVar "axis")))) (EVar "ax")))
(DFunDef false "otherAxes" (PWild PWild) (EListLit))
(DTypeSig false "axisMembers" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "axisMembers" ((PVar "axis") (PCon "PProduct" (PVar "ax"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "axis")) (EVar "ax")) (arm (PCon "Some" (PCon "PSet" (PCon "Some" (PVar "xs")))) () (EApp (EVar "Some") (EVar "xs"))) (arm PWild () (EVar "None"))))
(DFunDef false "axisMembers" (PWild PWild) (EVar "None"))
(DTypeSig false "unionMembers" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unionMembers" ((PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) (EApp (EVar "Some") (EApp (EVar "sortUniqS") (EBinOp "++" (EVar "a") (EVar "b")))))
(DFunDef false "unionMembers" (PWild PWild) (EVar "None"))
(DTypeSig false "axesKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "String")))
(DFunDef false "axesKey" ((PVar "ax")) (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "paramKey") (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EVar "ax"))))
(DTypeSig false "paramKey" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "paramKey" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString "p")) (EApp (EVar "lenKey") (EVar "s"))))
(DFunDef false "paramKey" ((PCon "PPrefix" (PCon "None"))) (ELit (LString "P")))
(DFunDef false "paramKey" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString "f")) (EApp (EVar "lenKey") (EVar "s"))))
(DFunDef false "paramKey" ((PCon "PPath" (PCon "None"))) (ELit (LString "F")))
(DFunDef false "paramKey" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString "e")) (EApp (EVar "lenKey") (EVar "s"))))
(DFunDef false "paramKey" ((PCon "PProgram" (PCon "None"))) (ELit (LString "E")))
(DFunDef false "paramKey" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EBinOp "++" (ELit (LString "s")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "lenKey")) (EVar "xs")))))
(DFunDef false "paramKey" ((PCon "PSet" (PCon "None"))) (ELit (LString "S")))
(DFunDef false "paramKey" ((PCon "PProduct" (PVar "ax"))) (EBinOp "++" (EBinOp "++" (ELit (LString "x(")) (EApp (EVar "axesKey") (EVar "ax"))) (ELit (LString ")"))))
(DFunDef false "paramKey" ((PCon "PUnit")) (ELit (LString "u")))
(DTypeSig false "rebuildGroup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PGroup")) (TyFun (TyCon "PGroup") (TyApp (TyCon "List") (TyCon "Param"))))))
(DFunDef false "rebuildGroup" ((PVar "axis") (PVar "gs") (PCon "PGroup" (PVar "key") (PVar "others") (PVar "members") (PVar "template"))) (EBlock (DoLet false false (PVar "coverers") (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EMatch (EVar "g") (arm (PCon "PGroup" (PVar "k") (PVar "o") PWild PWild) () (EBinOp "&&" (EBinOp "/=" (EVar "k") (EVar "key")) (EApp (EApp (EVar "dsubN") (EApp (EVar "productNorm") (EVar "others"))) (EApp (EVar "productNorm") (EVar "o")))))))) (EVar "gs"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EBinOp "==" (EApp (EVar "groupMembersOf") (EVar "g")) (EVar "None")))) (EVar "coverers")) (EListLit) (EMatch (EVar "members") (arm (PCon "None") () (EListLit (EApp (EVar "productNorm") (EApp (EApp (EApp (EVar "withAxis") (EVar "axis")) (EApp (EVar "PSet") (EVar "None"))) (EVar "template"))))) (arm (PCon "Some" (PVar "xs")) () (EBlock (DoLet false false (PVar "taken") (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "groupMembersOf") (EVar "g"))))) (EVar "coverers"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "x")) (EVar "taken"))))) (EApp (EVar "sortUniqS") (EVar "xs"))) (arm (PList) () (EListLit)) (arm (PVar "left") () (EListLit (EApp (EVar "productNorm") (EApp (EApp (EApp (EVar "withAxis") (EVar "axis")) (EApp (EVar "PSet") (EApp (EVar "Some") (EVar "left")))) (EVar "template"))))))))))))))
(DTypeSig false "groupMembersOf" (TyFun (TyCon "PGroup") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "groupMembersOf" ((PCon "PGroup" PWild PWild (PVar "ms") PWild)) (EVar "ms"))
(DTypeSig false "lastSetAxis" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastSetAxis" ((PVar "ps")) (EMatch (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EVar "setAxisNames")) (EVar "ps"))) (arm (PList) () (EVar "None")) (arm (PVar "names") () (EApp (EVar "Some") (EApp (EVar "lastOf") (EVar "names"))))))
(DTypeSig false "setAxisNames" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "setAxisNames" ((PCon "PProduct" (PVar "ax"))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EMatch (EApp (EVar "snd") (EVar "a")) (arm (PCon "PSet" (PCon "Some" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "ax"))))
(DFunDef false "setAxisNames" (PWild) (EListLit))
(DTypeSig false "lastOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "lastOf" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "lastOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastOf") (EVar "rest")))
(DFunDef false "lastOf" ((PList)) (ELit (LString "")))
(DTypeSig false "sortParams" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "sortParams" ((PVar "ps")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "sortByKey") (ELam ((PVar "a") (PVar "b")) (EBinOp "/=" (EApp (EApp (EVar "stringCompare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))) (EVar "Gt")))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "drenderN") (EVar "p")) (EVar "p")))) (EVar "ps")))))
(DTypeSig false "sortByKey" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "sortByKey" (PWild (PList)) (EListLit))
(DFunDef false "sortByKey" (PWild (PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "sortByKey" ((PVar "le") (PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "splitHalf") (EVar "xs")) (EListLit)) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "mergeBy") (EVar "le")) (EApp (EApp (EVar "sortByKey") (EVar "le")) (EVar "l"))) (EApp (EApp (EVar "sortByKey") (EVar "le")) (EVar "r"))))))
(DTypeSig false "splitHalf" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "splitHalf" ((PList) (PVar "l") (PVar "r")) (ETuple (EVar "l") (EVar "r")))
(DFunDef false "splitHalf" ((PList (PVar "x")) (PVar "l") (PVar "r")) (ETuple (EBinOp "::" (EVar "x") (EVar "l")) (EVar "r")))
(DFunDef false "splitHalf" ((PCons (PVar "x") (PCons (PVar "y") (PVar "rest"))) (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "splitHalf") (EVar "rest")) (EBinOp "::" (EVar "x") (EVar "l"))) (EBinOp "::" (EVar "y") (EVar "r"))))
(DTypeSig false "mergeBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "mergeBy" (PWild (PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeBy" (PWild (PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeBy" ((PVar "le") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EApp (EApp (EVar "le") (EVar "x")) (EVar "y")) (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "mergeBy") (EVar "le")) (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "mergeBy") (EVar "le")) (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys")))))
(DTypeSig false "joinAxis" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyTuple (TyCon "String") (TyCon "Param")))))
(DFunDef false "joinAxis" ((PVar "bx") (PTuple (PVar "name") (PVar "pa"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "bx")) (arm (PCon "Some" (PVar "pb")) () (ETuple (EVar "name") (EApp (EApp (EVar "djoinN") (EVar "pa")) (EVar "pb")))) (arm (PCon "None") () (ETuple (EVar "name") (EApp (EVar "subTopOf") (EVar "pa"))))))
(DTypeSig true "productNorm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "Param")))
(DFunDef false "productNorm" ((PVar "axes")) (EApp (EVar "PProduct") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "canonParam") (EApp (EVar "snd") (EVar "a")))))) (EVar "axes"))))
(DTypeSig true "isSubTop" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "isSubTop" ((PCon "PPrefix" (PCon "None"))) (EVar "True"))
(DFunDef false "isSubTop" ((PCon "PPath" (PCon "None"))) (EVar "True"))
(DFunDef false "isSubTop" ((PCon "PProgram" (PCon "None"))) (EVar "True"))
(DFunDef false "isSubTop" ((PCon "PSet" (PCon "None"))) (EVar "True"))
(DFunDef false "isSubTop" ((PCon "PProduct" (PVar "ax"))) (EApp (EApp (EVar "allList") (ELam ((PVar "a")) (EApp (EVar "isSubTop") (EApp (EVar "snd") (EVar "a"))))) (EVar "ax")))
(DFunDef false "isSubTop" ((PCon "PUnit")) (EVar "True"))
(DFunDef false "isSubTop" (PWild) (EVar "False"))
(DTypeSig true "isStarPattern" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "isStarPattern" ((POr (PCon "PPrefix" (PCon "Some" (PLit (LString "*")))) (PCon "PPath" (PCon "Some" (PLit (LString "*")))) (PCon "PProgram" (PCon "Some" (PLit (LString "*")))))) (EVar "True"))
(DFunDef false "isStarPattern" (PWild) (EVar "False"))
(DTypeSig true "setCardCap" (TyCon "Int"))
(DFunDef false "setCardCap" () (ELit (LInt 16)))
(DTypeSig false "commonPrefixLen" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "commonPrefixLen" ((PVar "a") (PVar "b") (PVar "i")) (EApp (EApp (EApp (EVar "commonPrefixChars") (EApp (EVar "stringToChars") (EVar "a"))) (EApp (EVar "stringToChars") (EVar "b"))) (EVar "i")))
(DTypeSig false "commonPrefixChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "commonPrefixChars" ((PVar "xs") (PVar "ys") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "xs"))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "ys")))) (EVar "i") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ys"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "drender" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "drender" ((PVar "p")) (EApp (EVar "drenderN") (EApp (EVar "canonParam") (EVar "p"))))
(DTypeSig false "drenderN" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "drenderN" ((PCon "PUnit")) (ELit (LString "")))
(DFunDef false "drenderN" ((PCon "PPrefix" (PCon "None"))) (ELit (LString "")))
(DFunDef false "drenderN" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "quoteStr") (EVar "s"))))
(DFunDef false "drenderN" ((PCon "PPath" (PCon "None"))) (ELit (LString "")))
(DFunDef false "drenderN" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "quoteStr") (EApp (EVar "pathSpelling") (EVar "s")))))
(DFunDef false "drenderN" ((PCon "PProgram" (PCon "None"))) (ELit (LString "")))
(DFunDef false "drenderN" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "quoteStr") (EApp (EVar "programSpelling") (EVar "s")))))
(DFunDef false "drenderN" ((PCon "PSet" (PCon "None"))) (ELit (LString "")))
(DFunDef false "drenderN" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EBinOp "++" (EBinOp "++" (ELit (LString " {")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "quoteStr")) (EVar "xs")))) (ELit (LString "}"))))
(DFunDef false "drenderN" ((PCon "PProduct" (PVar "ax"))) (EMatch (EApp (EVar "renderProductLit") (EVar "ax")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "r") () (EBinOp "++" (ELit (LString " ")) (EVar "r")))))
(DTypeSig false "quoteStr" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quoteStr" ((PVar "s")) (EApp (EVar "escStr") (EVar "s")))
(DTypeSig false "renderProductLit" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "String")))
(DFunDef false "renderProductLit" ((PVar "ax")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "renderAxis")) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "snd") (EVar "a")))))) (EVar "ax")))))
(DTypeSig false "renderAxis" (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyCon "String")))
(DFunDef false "renderAxis" ((PTuple (PVar "name") (PVar "p"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "renderAxisVal") (EVar "p")))) (ELit (LString ""))))
(DTypeSig true "renderAxisVal" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "renderAxisVal" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EApp (EVar "quoteStr") (EVar "s")))
(DFunDef false "renderAxisVal" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EBinOp "++" (EBinOp "++" (ELit (LString "{")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "quoteStr")) (EVar "xs")))) (ELit (LString "}"))))
(DFunDef false "renderAxisVal" (PWild) (ELit (LString "")))
(DTypeSig false "prefixConcrete" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "prefixConcrete" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "*")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "dsub" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "dsub" ((PVar "p1") (PVar "p2")) (EApp (EApp (EVar "dsubN") (EApp (EVar "canonParam") (EVar "p1"))) (EApp (EVar "canonParam") (EVar "p2"))))
(DTypeSig false "dsubN" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "dsubN" ((PCon "PUnit") (PCon "PUnit")) (EVar "True"))
(DFunDef false "dsubN" (PWild (PCon "PPrefix" (PCon "None"))) (EVar "True"))
(DFunDef false "dsubN" ((PCon "PPrefix" (PCon "Some" (PVar "a"))) (PCon "PPrefix" (PCon "Some" (PVar "b")))) (EIf (EApp (EVar "isPrefixPattern") (EVar "b")) (EApp (EApp (EVar "startsWith") (EApp (EVar "prefixConcrete") (EVar "b"))) (EApp (EVar "prefixConcrete") (EVar "a"))) (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "dsubN" ((PCon "PPrefix" (PCon "None")) (PCon "PPrefix" (PCon "Some" PWild))) (EVar "False"))
(DFunDef false "dsubN" (PWild (PCon "PPath" (PCon "None"))) (EVar "True"))
(DFunDef false "dsubN" ((PCon "PPath" (PCon "Some" (PVar "a"))) (PCon "PPath" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathSub") (EApp (EVar "pathKey") (EVar "a"))) (EApp (EVar "pathKey") (EVar "b"))))
(DFunDef false "dsubN" ((PCon "PPrefix" (PCon "Some" (PVar "a"))) (PCon "PPath" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathSub") (EApp (EVar "pathKey") (EVar "a"))) (EApp (EVar "pathKey") (EVar "b"))))
(DFunDef false "dsubN" ((PCon "PPath" (PCon "Some" PWild)) (PCon "PPrefix" (PCon "Some" PWild))) (EVar "False"))
(DFunDef false "dsubN" (PWild (PCon "PProgram" (PCon "None"))) (EVar "True"))
(DFunDef false "dsubN" ((PCon "PProgram" (PCon "Some" (PVar "a"))) (PCon "PProgram" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathSub") (EApp (EVar "programKey") (EVar "a"))) (EApp (EVar "programKey") (EVar "b"))))
(DFunDef false "dsubN" ((PAs "p" (PCon "PPrefix" (PCon "Some" PWild))) (PAs "q" (PCon "PProgram" (PCon "Some" (PVar "b"))))) (EMatch (EApp (EApp (EVar "retagParam") (EVar "q")) (EVar "p")) (arm (PCon "PProgram" (PCon "Some" (PVar "a"))) () (EApp (EApp (EVar "pathSub") (EApp (EVar "programKey") (EVar "a"))) (EApp (EVar "programKey") (EVar "b")))) (arm PWild () (EVar "False"))))
(DFunDef false "dsubN" ((PCon "PProgram" (PCon "Some" PWild)) (PCon "PPrefix" (PCon "Some" PWild))) (EVar "False"))
(DFunDef false "dsubN" (PWild (PCon "PSet" (PCon "None"))) (EVar "True"))
(DFunDef false "dsubN" ((PCon "PSet" (PCon "Some" (PVar "a"))) (PCon "PSet" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "allList") (ELam ((PVar "x")) (EApp (EApp (EVar "contains") (EVar "x")) (EVar "b")))) (EVar "a")))
(DFunDef false "dsubN" ((PCon "PSet" (PCon "None")) (PCon "PSet" (PCon "Some" PWild))) (EVar "False"))
(DFunDef false "dsubN" (PWild (PCon "PProduct" (PList))) (EVar "True"))
(DFunDef false "dsubN" (PWild (PAs "q" (PCon "PProduct" (PCons PWild PWild)))) (EIf (EApp (EVar "isSubTop") (EVar "q")) (EVar "True") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "dsubN" ((PAs "p" (PCon "PProduct" (PVar "ax"))) (PAs "q" (PCon "PProduct" (PVar "bx")))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EVar "p")) (EApp (EVar "domainKey") (EVar "q"))) (EApp (EApp (EVar "allList") (EApp (EVar "axisSub") (EVar "ax"))) (EVar "bx"))))
(DFunDef false "dsubN" (PWild PWild) (EVar "False"))
(DTypeSig false "textSub" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "textSub" ((PVar "a") (PVar "b")) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EVar "True") (EIf (EApp (EVar "not") (EApp (EVar "isPrefixPattern") (EVar "b"))) (EVar "False") (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EApp (EVar "prefixConcrete") (EVar "b"))) (EApp (EVar "prefixConcrete") (EVar "a")))) (EVar "False") (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasDotted") (EVar "a"))) (EApp (EVar "not") (EApp (EVar "hasDotted") (EVar "b")))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "pathSub") (EApp (EVar "pathKey") (EVar "a"))) (EApp (EVar "pathKey") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "absorbs" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "absorbs" ((PCon "PPrefix" (PCon "Some" (PVar "b"))) (PCon "PPrefix" (PCon "Some" (PVar "a")))) (EApp (EApp (EVar "textSub") (EVar "a")) (EVar "b")))
(DFunDef false "absorbs" ((PVar "q") (PVar "p")) (EApp (EApp (EVar "dsubN") (EVar "p")) (EVar "q")))
(DTypeSig false "hasDotted" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasDotted" ((PVar "s")) (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (ELit (LString ".")))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s"))))
(DTypeSig false "isPrefixPattern" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isPrefixPattern" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "*")))))))
(DTypeSig false "axisSub" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyCon "Bool"))))
(DFunDef false "axisSub" ((PVar "ax") (PTuple (PVar "name") (PVar "bp"))) (EApp (EApp (EVar "dsubN") (EApp (EApp (EApp (EVar "lookupAxisOrTop") (EVar "name")) (EVar "ax")) (EVar "bp"))) (EVar "bp")))
(DTypeSig false "lookupAxisOrTop" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "Param") (TyCon "Param")))))
(DFunDef false "lookupAxisOrTop" ((PVar "name") (PVar "ax") (PVar "bp")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "ax")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "subTopOf") (EVar "bp")))))
(DData Private "PathKey" () ((variant "KAll" (ConPos)) (variant "KExact" (ConPos (TyCon "Root") (TyApp (TyCon "List") (TyCon "String")))) (variant "KPattern" (ConPos (TyCon "Root") (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))) (variant "KPopped" (ConPos (TyCon "PathKey")))) ())
(DData Private "Root" () ((variant "Absolute" (ConPos)) (variant "Working" (ConPos)) (variant "Search" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Root")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Absolute") (PCon "Absolute")) () (EVar "True")) (arm (PTuple (PCon "Working") (PCon "Working")) () (EVar "True")) (arm (PTuple (PCon "Search") (PCon "Search")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "pathSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pathSpelling" ((PVar "s")) (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "prefixConcrete") (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LString ""))) (EVar "s") (EBinOp "++" (EApp (EVar "appendForm") (EVar "c")) (ELit (LString "*")))))) (EApp (EVar "appendForm") (EVar "s"))))
(DTypeSig false "appendForm" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "appendForm" ((PVar "c")) (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "c"))) (arm (PCon "Some" (PTuple (PList) (PVar "last"))) () (EVar "last")) (arm (PCon "Some" (PTuple (PVar "dir") (PVar "last"))) () (EBlock (DoLet false false (PVar "abs") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "c"))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "dirSpelling") (EVar "abs")) (EApp (EApp (EVar "lexicalPath") (EVar "abs")) (EVar "dir"))) (EVar "last")) (EVar "last"))))) (arm (PCon "None") () (EVar "c"))))
(DTypeSig false "dirSpelling" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "dirSpelling" ((PCon "True") (PList) PWild) (ELit (LString "/")))
(DFunDef false "dirSpelling" ((PCon "True") (PVar "d") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "d"))) (ELit (LString "/"))))
(DFunDef false "dirSpelling" ((PCon "False") (PList) (PVar "last")) (EIf (EBinOp "==" (EVar "last") (ELit (LString ""))) (ELit (LString "./")) (ELit (LString ""))))
(DFunDef false "dirSpelling" ((PCon "False") (PVar "d") PWild) (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "d")) (ELit (LString "/"))))
(DTypeSig false "pathKey" (TyFun (TyCon "String") (TyCon "PathKey")))
(DFunDef false "pathKey" ((PVar "s")) (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "prefixConcrete") (EVar "s"))) (DoLet false false (PVar "abs") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "c"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LString ""))) (EVar "KAll") (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "c"))) (arm (PCon "Some" (PTuple (PVar "dir") (PVar "stem"))) () (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "lexicalPath") (EVar "abs")) (EVar "dir"))) (DoExpr (EIf (EApp (EApp (EVar "popsNamed") (EVar "False")) (EVar "d")) (EApp (EVar "KPopped") (EApp (EApp (EApp (EVar "KPattern") (EApp (EVar "rootOf") (EVar "abs"))) (EVar "d")) (EVar "stem"))) (EApp (EApp (EApp (EVar "KPattern") (EApp (EVar "rootOf") (EVar "abs"))) (EVar "d")) (EVar "stem")))))) (arm (PCon "None") () (EVar "KAll")))))) (EBlock (DoLet false false (PVar "abs") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "s"))) (DoLet false false (PVar "xs") (EApp (EApp (EVar "lexicalPath") (EVar "abs")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s")))) (DoExpr (EIf (EApp (EApp (EVar "popsNamed") (EVar "False")) (EVar "xs")) (EApp (EVar "KPopped") (EApp (EApp (EVar "KExact") (EApp (EVar "rootOf") (EVar "abs"))) (EVar "xs"))) (EApp (EApp (EVar "KExact") (EApp (EVar "rootOf") (EVar "abs"))) (EVar "xs")))))))
(DTypeSig false "rootOf" (TyFun (TyCon "Bool") (TyCon "Root")))
(DFunDef false "rootOf" ((PVar "abs")) (EIf (EVar "abs") (EVar "Absolute") (EVar "Working")))
(DTypeSig false "lexicalPath" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lexicalPath" ((PVar "abs") (PVar "parts")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "lexicalStep") (EVar "abs"))) (EListLit)) (EVar "parts"))))
(DTypeSig false "lexicalStep" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "lexicalStep" ((PVar "abs") (PVar "acc") (PVar "c")) (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString ""))) (EBinOp "==" (EVar "c") (ELit (LString ".")))) (EVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LString ".."))) (EVar "abs")) (EApp (EVar "isEmptyL") (EVar "acc"))) (EVar "acc") (EIf (EVar "otherwise") (EBinOp "::" (EVar "c") (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "popsNamed" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "popsNamed" (PWild (PList)) (EVar "False"))
(DFunDef false "popsNamed" ((PVar "named") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString ".."))) (EBinOp "||" (EVar "named") (EApp (EApp (EVar "popsNamed") (EVar "named")) (EVar "cs"))) (EApp (EApp (EVar "popsNamed") (EVar "True")) (EVar "cs"))))
(DTypeSig false "pathSub" (TyFun (TyCon "PathKey") (TyFun (TyCon "PathKey") (TyCon "Bool"))))
(DFunDef false "pathSub" (PWild (PCon "KAll")) (EVar "True"))
(DFunDef false "pathSub" ((PCon "KAll") PWild) (EVar "False"))
(DFunDef false "pathSub" ((PCon "KPopped" (PVar "a")) (PCon "KPopped" (PVar "b"))) (EApp (EApp (EVar "pathSub") (EVar "a")) (EVar "b")))
(DFunDef false "pathSub" ((PCon "KPopped" PWild) PWild) (EVar "False"))
(DFunDef false "pathSub" (PWild (PCon "KPopped" PWild)) (EVar "False"))
(DFunDef false "pathSub" ((PCon "KExact" (PVar "a") (PVar "xs")) (PCon "KExact" (PVar "b") (PVar "ys"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EVar "xs") (EVar "ys"))))
(DFunDef false "pathSub" ((PCon "KExact" (PVar "a") (PVar "xs")) (PCon "KPattern" (PVar "b") (PVar "dir") (PVar "stem"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "xs") (EVar "dir")) (EBinOp "==" (EVar "stem") (ELit (LString "")))) (EApp (EApp (EApp (EVar "underDir") (EVar "dir")) (EVar "stem")) (EVar "xs")))))
(DFunDef false "pathSub" ((PCon "KPattern" PWild PWild PWild) (PCon "KExact" PWild PWild)) (EVar "False"))
(DFunDef false "pathSub" ((PCon "KPattern" (PVar "a") (PVar "d1") (PVar "s1")) (PCon "KPattern" (PVar "b") (PVar "d2") (PVar "s2"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "d1") (EVar "d2")) (EApp (EApp (EVar "startsWith") (EVar "s2")) (EVar "s1"))) (EApp (EApp (EApp (EVar "underDir") (EVar "d2")) (EVar "s2")) (EVar "d1")))))
(DData Public "PathRefusal" () ((variant "ClimbsOut" (ConPos)) (variant "FinalDots" (ConPos (TyCon "String"))) (variant "NoSeparator" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PathRefusal")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ClimbsOut") (PCon "ClimbsOut")) () (EVar "True")) (arm (PTuple (PCon "FinalDots" (PVar "$der$a0")) (PCon "FinalDots" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NoSeparator") (PCon "NoSeparator")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PathRefusal")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ClimbsOut") () (ELit (LString "ClimbsOut"))) (arm (PCon "FinalDots" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "FinalDots ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NoSeparator") () (ELit (LString "NoSeparator")))))))
(DTypeSig true "pathRefusal" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "PathRefusal")))))
(DFunDef false "pathRefusal" ((PCon "PPrefix" PWild) (PCon "PPrefix" PWild)) (EVar "None"))
(DFunDef false "pathRefusal" ((PVar "lo") (PVar "hi")) (EMatch (ETuple (EApp (EVar "pathText") (EVar "lo")) (EApp (EVar "pathText") (EVar "hi"))) (arm PWild ((GBool (EApp (EApp (EVar "dsub") (EVar "lo")) (EVar "hi")))) (EVar "None")) (arm (PTuple (PCon "Some" (PTuple (PCon "KPopped" (PVar "a")) (PVar "ta"))) (PCon "Some" (PTuple (PCon "KPopped" (PVar "b")) PWild))) () (EMatch (EApp (EApp (EApp (EVar "endsInDots") (EVar "a")) (EVar "b")) (EVar "ta")) (arm (PCon "Some" (PLit (LString "."))) () (EApp (EVar "Some") (EApp (EVar "FinalDots") (ELit (LString "."))))) (arm PWild () (EIf (EApp (EApp (EVar "differByName") (EVar "a")) (EVar "b")) (EVar "None") (EApp (EVar "Some") (EVar "ClimbsOut")))))) (arm (PTuple (PCon "Some" (PTuple (PCon "KPopped" PWild) PWild)) (PCon "Some" PWild)) () (EApp (EVar "Some") (EVar "ClimbsOut"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PTuple (PCon "KPopped" PWild) PWild))) () (EApp (EVar "Some") (EVar "ClimbsOut"))) (arm PWild ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "directoryPattern") (EVar "hi")) (EApp (EVar "not") (EApp (EVar "isSubTop") (EVar "lo")))) (EApp (EApp (EVar "dsub") (EVar "lo")) (EApp (EVar "unspelledParam") (EVar "hi")))) (EApp (EApp (EVar "dsub") (EApp (EVar "unspelledParam") (EVar "hi"))) (EVar "lo"))))) (EApp (EVar "Some") (EVar "NoSeparator"))) (arm (PTuple (PCon "Some" (PTuple (PVar "ka") (PVar "a"))) (PCon "Some" (PTuple (PVar "kb") PWild))) () (EApp (EApp (EVar "map") (EVar "FinalDots")) (EApp (EApp (EApp (EVar "endsInDots") (EVar "ka")) (EVar "kb")) (EVar "a")))) (arm PWild () (EVar "None"))))
(DTypeSig false "endsInDots" (TyFun (TyCon "PathKey") (TyFun (TyCon "PathKey") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "endsInDots" ((PCon "KExact" (PVar "r1") (PVar "xs")) (PCon "KPattern" (PVar "r2") (PVar "dir") (PVar "stem")) (PVar "a")) (EBlock (DoLet false false (PVar "final") (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "a"))) (arm (PCon "Some" (PTuple PWild (PVar "name"))) () (EVar "name")) (arm (PCon "None") () (EVar "a")))) (DoLet false false (PVar "atRoot") (EBinOp "&&" (EBinOp "==" (EVar "r1") (EVar "Absolute")) (EApp (EVar "isEmptyL") (EVar "dir")))) (DoLet false false (PVar "above") (EIf (EVar "atRoot") (EVar "dir") (EBinOp "++" (EVar "dir") (EListLit (ELit (LString "..")))))) (DoLet false false (PVar "begun") (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "final") (ELit (LString "."))) (EBinOp "==" (EVar "xs") (EVar "dir"))) (EBinOp "&&" (EBinOp "==" (EVar "final") (ELit (LString ".."))) (EBinOp "==" (EVar "xs") (EVar "above"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "r1") (EVar "r2")) (EVar "begun")) (EApp (EApp (EVar "startsWith") (EVar "stem")) (EVar "final"))) (EApp (EVar "Some") (EVar "final")) (EVar "None")))))
(DFunDef false "endsInDots" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "differByName" (TyFun (TyCon "PathKey") (TyFun (TyCon "PathKey") (TyCon "Bool"))))
(DFunDef false "differByName" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "keyNames") (EVar "a")) (EApp (EVar "keyNames") (EVar "b"))) (arm (PTuple (PCon "Some" (PTuple (PVar "r1") (PVar "xs"))) (PCon "Some" (PTuple (PVar "r2") (PVar "ys")))) () (EBinOp "&&" (EBinOp "==" (EVar "r1") (EVar "r2")) (EApp (EApp (EVar "partPastDots") (EVar "xs")) (EVar "ys")))) (arm PWild () (EVar "False"))))
(DTypeSig false "partPastDots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "partPastDots" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "partPastDots") (EVar "xs")) (EVar "ys")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "partPastDots" ((PVar "xs") (PVar "ys")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EBinOp "++" (EVar "xs") (EVar "ys")))))
(DTypeSig false "keyNames" (TyFun (TyCon "PathKey") (TyApp (TyCon "Option") (TyTuple (TyCon "Root") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "keyNames" ((PCon "KExact" (PVar "root") (PVar "xs"))) (EApp (EVar "Some") (ETuple (EVar "root") (EVar "xs"))))
(DFunDef false "keyNames" ((PCon "KPattern" (PVar "root") (PVar "dir") (PVar "stem"))) (EApp (EVar "Some") (ETuple (EVar "root") (EBinOp "++" (EVar "dir") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString "*"))))))))
(DFunDef false "keyNames" ((POr (PCon "KAll") (PCon "KPopped" PWild))) (EVar "None"))
(DTypeSig false "directoryPattern" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "directoryPattern" ((PVar "p")) (EMatch (EApp (EVar "pathText") (EVar "p")) (arm (PCon "Some" (PTuple (PCon "KPattern" PWild (PCons PWild PWild) (PLit (LString ""))) PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "pathText" (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyTuple (TyCon "PathKey") (TyCon "String")))))
(DFunDef false "pathText" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EApp (EVar "Some") (ETuple (EApp (EVar "pathKey") (EVar "s")) (EApp (EVar "pathSpelling") (EVar "s")))))
(DFunDef false "pathText" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EApp (EVar "Some") (ETuple (EApp (EVar "pathKey") (EVar "s")) (EVar "s"))))
(DFunDef false "pathText" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EIf (EApp (EVar "isProgramName") (EVar "s")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "Some") (ETuple (EApp (EVar "programKey") (EVar "s")) (EApp (EVar "programSpelling") (EVar "s")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "pathText" (PWild) (EVar "None"))
(DTypeSig false "underDir" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "underDir" ((PVar "dir") (PVar "stem") (PVar "xs")) (EMatch (EApp (EApp (EVar "dropListPrefix") (EVar "dir")) (EVar "xs")) (arm (PCon "Some" (PCons (PVar "next") (PVar "rest"))) () (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "stem")) (EVar "next")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EBinOp "::" (EVar "next") (EVar "rest")))))) (arm PWild () (EVar "False"))))
(DTypeSig false "dropListPrefix" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dropListPrefix" ((PList) (PVar "xs")) (EApp (EVar "Some") (EVar "xs")))
(DFunDef false "dropListPrefix" ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "==" (EVar "d") (EVar "x")) (EApp (EApp (EVar "dropListPrefix") (EVar "ds")) (EVar "xs")) (EVar "None")))
(DFunDef false "dropListPrefix" (PWild (PList)) (EVar "None"))
(DTypeSig false "pathJoin" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Param"))))
(DFunDef false "pathJoin" ((PVar "a") (PVar "b")) (EApp (EVar "PPath") (EApp (EApp (EApp (EApp (EVar "joinSpellings") (EVar "pathSpelling")) (EVar "pathKey")) (EVar "a")) (EVar "b"))))
(DTypeSig false "programJoin" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Param"))))
(DFunDef false "programJoin" ((PVar "a") (PVar "b")) (EApp (EVar "PProgram") (EApp (EApp (EApp (EApp (EVar "joinSpellings") (EVar "programSpelling")) (EVar "programKey")) (EVar "a")) (EVar "b"))))
(DTypeSig false "joinSpellings" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "PathKey")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "joinSpellings" ((PVar "spelling") (PVar "key") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "ca") (EApp (EVar "prefixConcrete") (EApp (EVar "spelling") (EVar "a")))) (DoLet false false (PVar "cb") (EApp (EVar "prefixConcrete") (EApp (EVar "spelling") (EVar "b")))) (DoLet false false (PVar "k") (EApp (EApp (EApp (EVar "commonPrefixLen") (EVar "ca")) (EVar "cb")) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "spelling") (EVar "a")) (EApp (EVar "spelling") (EVar "b"))) (EApp (EVar "Some") (EVar "a")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EVar "None") (EBlock (DoLet false false (PVar "joined") (EApp (EVar "spelling") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "k")) (EVar "ca")) (ELit (LString "*"))))) (DoLet false false (PVar "jk") (EApp (EVar "key") (EVar "joined"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "pathSub") (EApp (EVar "key") (EVar "a"))) (EVar "jk")) (EApp (EApp (EVar "pathSub") (EApp (EVar "key") (EVar "b"))) (EVar "jk"))) (EApp (EVar "Some") (EVar "joined")) (EVar "None")))))))))
(DTypeSig true "programSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "programSpelling" ((PVar "s")) (EIf (EApp (EVar "isProgramName") (EVar "s")) (EVar "s") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "spelled") (EApp (EVar "pathSpelling") (EVar "s"))) (DoExpr (EIf (EApp (EVar "isProgramName") (EVar "spelled")) (EBinOp "++" (ELit (LString "./")) (EVar "spelled")) (EVar "spelled")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "programKey" (TyFun (TyCon "String") (TyCon "PathKey")))
(DFunDef false "programKey" ((PVar "s")) (EIf (EBinOp "||" (EBinOp "==" (EVar "s") (ELit (LString "*"))) (EApp (EVar "not") (EApp (EVar "isProgramName") (EVar "s")))) (EApp (EVar "pathKey") (EVar "s")) (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EApp (EApp (EVar "KPattern") (EVar "Search")) (EListLit)) (EApp (EVar "prefixConcrete") (EVar "s"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "KExact") (EVar "Search")) (EListLit (EVar "s"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isProgramName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isProgramName" ((PVar "s")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s"))) (ELit (LInt 1))))
(DTypeSig false "isFileParam" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "isFileParam" ((PCon "PPath" PWild)) (EVar "True"))
(DFunDef false "isFileParam" ((PCon "PProgram" PWild)) (EVar "True"))
(DFunDef false "isFileParam" (PWild) (EVar "False"))
(DTypeSig false "maximalPaths" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "maximalPaths" ((PVar "ps")) (EIf (EApp (EApp (EVar "allList") (EVar "isFileParam")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "pathSweep") (EApp (EApp (EVar "sortByKey") (EVar "pathEntryOrder")) (EApp (EApp (EVar "map") (EVar "pathEntry")) (EVar "ps")))) (EListLit)) (EVar "None")) (EListLit)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EVar "keepMaximalPath") (EVar "p")) (EVar "acc")))) (EListLit)) (EVar "ps"))))
(DTypeSig false "keepMaximalPath" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "keepMaximalPath" ((PVar "p") (PVar "acc")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "q")) (EApp (EApp (EVar "pathCovers") (EVar "q")) (EVar "p")))) (EVar "acc")) (EVar "acc") (EBinOp "::" (EVar "p") (EApp (EApp (EVar "filterList") (ELam ((PVar "q")) (EApp (EVar "not") (EApp (EApp (EVar "pathCovers") (EVar "p")) (EVar "q"))))) (EVar "acc")))))
(DTypeSig false "pathCovers" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "pathCovers" ((PVar "q") (PVar "p")) (EBinOp "&&" (EApp (EApp (EVar "absorbs") (EVar "q")) (EVar "p")) (EBinOp "||" (EBinOp "==" (EApp (EVar "paramSpelling") (EVar "p")) (EApp (EVar "paramSpelling") (EVar "q"))) (EApp (EVar "not") (EApp (EApp (EVar "absorbs") (EVar "p")) (EVar "q"))))))
(DTypeSig true "joinsInAnyGrouping" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "Bool")))
(DFunDef false "joinsInAnyGrouping" ((PList)) (EVar "True"))
(DFunDef false "joinsInAnyGrouping" ((PCons (PVar "p") (PVar "ps"))) (EMatch (EVar "p") (arm (PCon "PUnit") () (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EMatch (EVar "q") (arm (PCon "PUnit") () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "ps"))) (arm (PCon "PPrefix" PWild) () (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EMatch (EVar "q") (arm (PCon "PPrefix" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "ps"))) (arm (PCon "PSet" PWild) () (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EMatch (EVar "q") (arm (PCon "PSet" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "ps"))) (arm (PCon "PPath" PWild) () (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EMatch (EVar "q") (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EBinOp "==" (EApp (EVar "paramSpelling") (EVar "q")) (EVar "s"))) (arm (PCon "PPath" (PCon "None")) () (EVar "True")) (arm PWild () (EVar "False"))))) (EBinOp "::" (EVar "p") (EVar "ps")))) (arm (PCon "PProgram" PWild) () (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EMatch (EVar "q") (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EBinOp "==" (EApp (EVar "paramSpelling") (EVar "q")) (EVar "s"))) (arm (PCon "PProgram" (PCon "None")) () (EVar "True")) (arm PWild () (EVar "False"))))) (EBinOp "::" (EVar "p") (EVar "ps")))) (arm (PCon "PProduct" PWild) () (EVar "False"))))
(DTypeSig false "paramSpelling" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "paramSpelling" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EVar "s"))
(DFunDef false "paramSpelling" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EApp (EVar "pathSpelling") (EVar "s")))
(DFunDef false "paramSpelling" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EApp (EVar "programSpelling") (EVar "s")))
(DFunDef false "paramSpelling" (PWild) (ELit (LString "")))
(DData Private "PathEntry" () ((variant "PathEntry" (ConPos (TyCon "String") (TyCon "Bool") (TyCon "PathKey") (TyCon "String") (TyCon "Param")))) ())
(DTypeSig false "pathEntry" (TyFun (TyCon "Param") (TyCon "PathEntry")))
(DFunDef false "pathEntry" ((PAs "p" (PCon "PPath" (PCon "Some" (PVar "s"))))) (EApp (EApp (EVar "keyedEntry") (EApp (EVar "pathKey") (EVar "s"))) (EVar "p")))
(DFunDef false "pathEntry" ((PAs "p" (PCon "PProgram" (PCon "Some" (PVar "s"))))) (EApp (EApp (EVar "keyedEntry") (EApp (EVar "programKey") (EVar "s"))) (EVar "p")))
(DFunDef false "pathEntry" ((PVar "p")) (EApp (EApp (EApp (EApp (EApp (EVar "PathEntry") (ELit (LString ""))) (EVar "True")) (EVar "KAll")) (ELit (LString "*"))) (EVar "p")))
(DTypeSig false "keyedEntry" (TyFun (TyCon "PathKey") (TyFun (TyCon "Param") (TyCon "PathEntry"))))
(DFunDef false "keyedEntry" ((PVar "k") (PVar "p")) (EApp (EApp (EApp (EApp (EApp (EVar "PathEntry") (EApp (EVar "pathKeyText") (EVar "k"))) (EApp (EVar "keyCoversOthers") (EVar "k"))) (EVar "k")) (EApp (EVar "paramSpelling") (EVar "p"))) (EVar "p")))
(DTypeSig false "pathKeyText" (TyFun (TyCon "PathKey") (TyCon "String")))
(DFunDef false "pathKeyText" ((PCon "KAll")) (ELit (LString "")))
(DFunDef false "pathKeyText" ((PCon "KExact" (PVar "root") (PVar "xs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootTag") (EVar "root")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "componentsText") (EVar "xs")))) (ELit (LString "/"))))
(DFunDef false "pathKeyText" ((PCon "KPattern" (PVar "root") (PVar "dir") (PVar "stem"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootTag") (EVar "root")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "componentsText") (EVar "dir")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ""))))
(DFunDef false "pathKeyText" ((PCon "KPopped" (PVar "k"))) (EBinOp "++" (ELit (LString "x")) (EApp (EVar "pathKeyText") (EVar "k"))))
(DTypeSig false "rootTag" (TyFun (TyCon "Root") (TyCon "String")))
(DFunDef false "rootTag" ((PCon "Absolute")) (ELit (LString "a")))
(DFunDef false "rootTag" ((PCon "Working")) (ELit (LString "r")))
(DFunDef false "rootTag" ((PCon "Search")) (ELit (LString "n")))
(DTypeSig false "componentsText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "componentsText" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "/")) (EVar "$sec$s")))) (EVar "xs"))))
(DTypeSig false "keyCoversOthers" (TyFun (TyCon "PathKey") (TyCon "Bool")))
(DFunDef false "keyCoversOthers" ((PCon "KAll")) (EVar "True"))
(DFunDef false "keyCoversOthers" ((PCon "KPattern" PWild PWild PWild)) (EVar "True"))
(DFunDef false "keyCoversOthers" ((PCon "KPopped" (PVar "k"))) (EApp (EVar "keyCoversOthers") (EVar "k")))
(DFunDef false "keyCoversOthers" ((PCon "KExact" PWild PWild)) (EVar "False"))
(DTypeSig false "pathEntryOrder" (TyFun (TyCon "PathEntry") (TyFun (TyCon "PathEntry") (TyCon "Bool"))))
(DFunDef false "pathEntryOrder" ((PCon "PathEntry" (PVar "a") (PVar "ca") PWild (PVar "sa") PWild) (PCon "PathEntry" (PVar "b") (PVar "cb") PWild (PVar "sb") PWild)) (EMatch (EApp (EApp (EVar "stringCompare") (EVar "a")) (EVar "b")) (arm (PCon "Lt") () (EVar "True")) (arm (PCon "Gt") () (EVar "False")) (arm (PCon "Eq") () (EIf (EBinOp "==" (EVar "ca") (EVar "cb")) (EBinOp "/=" (EApp (EApp (EVar "stringCompare") (EVar "sa")) (EVar "sb")) (EVar "Gt")) (EVar "ca")))))
(DTypeSig false "pathSweep" (TyFun (TyApp (TyCon "List") (TyCon "PathEntry")) (TyFun (TyApp (TyCon "List") (TyCon "PathEntry")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param")))))))
(DFunDef false "pathSweep" ((PList) PWild PWild (PVar "kept")) (EVar "kept"))
(DFunDef false "pathSweep" ((PCons (PAs "e" (PCon "PathEntry" (PVar "t") (PVar "covers") PWild (PVar "sp") (PVar "p"))) (PVar "rest")) (PVar "open") (PVar "last") (PVar "kept")) (EBlock (DoLet false false (PVar "still") (EApp (EApp (EVar "dropOpenNotPrefix") (EVar "t")) (EVar "open"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "entryCovers") (EVar "e"))) (EVar "still")) (EBinOp "==" (EVar "last") (EApp (EVar "Some") (ETuple (EVar "t") (EVar "sp"))))) (EApp (EApp (EApp (EApp (EVar "pathSweep") (EVar "rest")) (EVar "still")) (EVar "last")) (EVar "kept")) (EIf (EVar "covers") (EApp (EApp (EApp (EApp (EVar "pathSweep") (EVar "rest")) (EBinOp "::" (EVar "e") (EVar "still"))) (EVar "last")) (EBinOp "::" (EVar "p") (EVar "kept"))) (EApp (EApp (EApp (EApp (EVar "pathSweep") (EVar "rest")) (EVar "still")) (EApp (EVar "Some") (ETuple (EVar "t") (EVar "sp")))) (EBinOp "::" (EVar "p") (EVar "kept"))))))))
(DTypeSig false "dropOpenNotPrefix" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathEntry")) (TyApp (TyCon "List") (TyCon "PathEntry")))))
(DFunDef false "dropOpenNotPrefix" (PWild (PList)) (EListLit))
(DFunDef false "dropOpenNotPrefix" ((PVar "t") (PCons (PAs "o" (PCon "PathEntry" (PVar "ot") PWild PWild PWild PWild)) (PVar "os"))) (EIf (EApp (EApp (EVar "startsWith") (EVar "ot")) (EVar "t")) (EBinOp "::" (EVar "o") (EVar "os")) (EApp (EApp (EVar "dropOpenNotPrefix") (EVar "t")) (EVar "os"))))
(DTypeSig false "entryCovers" (TyFun (TyCon "PathEntry") (TyFun (TyCon "PathEntry") (TyCon "Bool"))))
(DFunDef false "entryCovers" ((PCon "PathEntry" PWild PWild (PVar "k") (PVar "sp") PWild) (PCon "PathEntry" PWild PWild (PVar "qk") (PVar "qsp") PWild)) (EBinOp "&&" (EApp (EApp (EVar "pathSub") (EVar "k")) (EVar "qk")) (EBinOp "||" (EBinOp "==" (EVar "sp") (EVar "qsp")) (EApp (EVar "not") (EApp (EApp (EVar "pathSub") (EVar "qk")) (EVar "k"))))))
(DTypeSig true "pathClimbs" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "pathClimbs" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EMatch (EApp (EVar "pathKey") (EVar "s")) (arm (PCon "KExact" (PCon "Working") (PCons (PLit (LString "..")) PWild)) () (EVar "True")) (arm (PCon "KPattern" (PCon "Working") (PCons (PLit (LString "..")) PWild) PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DFunDef false "pathClimbs" (PWild) (EVar "False"))
(DTypeSig true "retagParam" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Param"))))
(DFunDef false "retagParam" ((PCon "PPath" PWild) (PCon "PPrefix" (PCon "Some" (PVar "s")))) (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "retagParam" ((PCon "PProgram" PWild) (PCon "PPrefix" (PCon "Some" (PVar "s")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "s") (ELit (LString "*"))) (EApp (EVar "isProgramName") (EVar "s"))) (EApp (EVar "isPrefixPattern") (EVar "s"))) (EApp (EVar "PProgram") (EVar "None")) (EIf (EVar "otherwise") (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "retagParam" (PWild (PVar "p")) (EVar "p"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "filterList" false) (mem "joinWith" false) (mem "sortUniqS" false) (mem "startsWith" false) (mem "endsWith" false) (mem "contains" false) (mem "allList" false) (mem "anyList" false) (mem "reverseL" false) (mem "lenKey" false) (mem "escStr" false) (mem "splitOnChar" false) (mem "splitLast" false) (mem "isEmptyL" false) (mem "lookupAssoc" false))))
(DUse false (UseAlias ("set") "S"))
(DData Public "Param" () ((variant "PUnit" (ConPos)) (variant "PPrefix" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "PPath" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "PProgram" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "PSet" (ConPos (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))) (variant "PProduct" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))) ())
(DTypeSig true "canonParam" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "canonParam" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "PPrefix") (EVar "None")) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "canonParam" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "PPath") (EVar "None")) (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "canonParam" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "PProgram") (EVar "None")) (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "canonParam" ((PCon "PProduct" (PVar "ax"))) (EApp (EVar "productNorm") (EVar "ax")))
(DFunDef false "canonParam" ((PVar "p")) (EVar "p"))
(DTypeSig true "subTopOf" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "subTopOf" ((PCon "PPrefix" PWild)) (EApp (EVar "PPrefix") (EVar "None")))
(DFunDef false "subTopOf" ((PCon "PPath" PWild)) (EApp (EVar "PPath") (EVar "None")))
(DFunDef false "subTopOf" ((PCon "PProgram" PWild)) (EApp (EVar "PProgram") (EVar "None")))
(DFunDef false "subTopOf" ((PCon "PSet" PWild)) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "subTopOf" ((PCon "PProduct" (PVar "ax"))) (EApp (EVar "PProduct") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "subTopOf") (EApp (EVar "snd") (EVar "a")))))) (EVar "ax"))))
(DFunDef false "subTopOf" (PWild) (EVar "PUnit"))
(DTypeSig true "productPrimaryLift" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "String") (TyCon "Param"))))
(DFunDef false "productPrimaryLift" ((PList) PWild) (EApp (EVar "PProduct") (EListLit)))
(DFunDef false "productPrimaryLift" ((PCons (PTuple (PVar "name") (PVar "top")) (PVar "rest")) (PVar "s")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "subTopOf") (EApp (EVar "snd") (EVar "a")))))) (EVar "rest"))) (DoExpr (EMatch (EVar "top") (arm (PCon "PPrefix" PWild) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))) (EVar "others")))) (arm (PCon "PSet" PWild) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "PSet") (EApp (EVar "Some") (EListLit (EVar "s"))))) (EVar "others")))) (arm PWild () (EApp (EVar "subTopOf") (EApp (EVar "PProduct") (EBinOp "::" (ETuple (EVar "name") (EVar "top")) (EVar "rest")))))))))
(DTypeSig true "productOver" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "Param"))))
(DFunDef false "productOver" ((PVar "schema") (PVar "written")) (EApp (EVar "productNorm") (EApp (EApp (EMethodRef "map") (EApp (EVar "axisOver") (EVar "written"))) (EVar "schema"))))
(DTypeSig false "axisOver" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyTuple (TyCon "String") (TyCon "Param")))))
(DFunDef false "axisOver" ((PVar "written") (PTuple (PVar "name") (PVar "top"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "written")) (arm (PCon "Some" (PCon "PUnit")) () (ETuple (EVar "name") (EApp (EVar "subTopOf") (EVar "top")))) (arm (PCon "Some" (PVar "v")) () (ETuple (EVar "name") (EVar "v"))) (arm (PCon "None") () (ETuple (EVar "name") (EApp (EVar "subTopOf") (EVar "top"))))))
(DTypeSig true "extendParam" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "extendParam" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s"))) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (ELit (LString "*"))))))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (ELit (LString "*")))))))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (ELit (LString "*")))))))) (arm (PCon "PProduct" (PCons (PTuple (PVar "name") (PVar "v")) (PVar "rest"))) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "extendParam") (EVar "v"))) (EVar "rest")))) (arm (PVar "q") () (EApp (EVar "subTopOf") (EVar "q")))))
(DTypeSig true "patternCloseParam" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "patternCloseParam" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s"))) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "s")) (EApp (EVar "PPath") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (ELit (LString "*"))))) (EApp (EVar "PPath") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (ELit (LString "/*")))))))) (arm (PCon "PProduct" (PCons (PTuple (PVar "name") (PVar "v")) (PVar "rest"))) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "patternCloseParam") (EVar "v"))) (EVar "rest")))) (arm (PVar "q") () (EApp (EVar "extendParam") (EVar "q")))))
(DTypeSig true "extendClosedParam" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "extendClosedParam" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) ((GBool (EApp (EVar "stopsOnDots") (EVar "s")))) (EApp (EVar "PPrefix") (EVar "None"))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) ((GBool (EApp (EVar "stopsOnDots") (EVar "s")))) (EApp (EVar "PPath") (EVar "None"))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) ((GBool (EApp (EVar "stopsOnDots") (EVar "s")))) (EApp (EVar "PProgram") (EVar "None"))) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EMatch (EApp (EVar "dotDirectory") (EVar "s")) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "PPrefix") (EVar "None"))) (arm (PCon "Some" (PVar "dir")) () (EApp (EVar "PPrefix") (EApp (EVar "Some") (EBinOp "++" (EVar "dir") (ELit (LString "*")))))) (arm (PCon "None") () (EApp (EVar "extendParam") (EVar "p"))))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EMatch (EApp (EVar "dotDirectory") (EVar "s")) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (ELit (LString "./*")))))) (arm (PCon "Some" (PVar "dir")) () (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EBinOp "++" (EVar "dir") (ELit (LString "*"))))))) (arm (PCon "None") () (EApp (EVar "extendParam") (EVar "p"))))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EMatch (EApp (EVar "dotDirectory") (EVar "s")) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "PProgram") (EVar "None"))) (arm (PCon "Some" (PVar "dir")) () (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EBinOp "++" (EVar "dir") (ELit (LString "*"))))))) (arm (PCon "None") () (EApp (EVar "extendParam") (EVar "p"))))) (arm (PCon "PProduct" (PCons (PTuple (PVar "name") (PVar "v")) (PVar "rest"))) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "extendClosedParam") (EVar "v"))) (EVar "rest")))) (arm (POr (PCon "PUnit") (PCon "PSet" PWild) (PCon "PPrefix" (PCon "None")) (PCon "PPath" (PCon "None")) (PCon "PProgram" (PCon "None")) (PCon "PProduct" (PList))) () (EApp (EVar "extendParam") (EVar "p")))))
(DTypeSig false "stopsOnDots" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "stopsOnDots" ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isPrefixPattern") (EVar "s"))) (EBinOp "||" (EBinOp "==" (EVar "s") (ELit (LString ".."))) (EApp (EApp (EVar "endsWith") (ELit (LString "/.."))) (EVar "s")))))
(DTypeSig false "dotDirectory" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "dotDirectory" ((PVar "s")) (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EVar "None") (EIf (EBinOp "==" (EVar "s") (ELit (LString "."))) (EApp (EVar "Some") (ELit (LString ""))) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/."))) (EVar "s")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 1)))) (EVar "s"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "appendParam" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyCon "Param"))))
(DFunDef false "appendParam" ((PVar "suffix") (PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "not") (EApp (EVar "isPrefixPattern") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (EVar "suffix"))))) (EIf (EApp (EVar "climbsBack") (EVar "suffix")) (EApp (EVar "PPrefix") (EVar "None")) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "not") (EApp (EVar "isPrefixPattern") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (EVar "suffix"))))) (EIf (EApp (EVar "climbsBack") (EVar "suffix")) (EApp (EVar "PPath") (EVar "None")) (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s")))))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "not") (EApp (EVar "isPrefixPattern") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EBinOp "++" (EVar "s") (EVar "suffix"))))) (EIf (EBinOp "||" (EApp (EVar "climbsBack") (EVar "suffix")) (EBinOp "&&" (EApp (EVar "isProgramName") (EVar "s")) (EApp (EVar "hasSlash") (EVar "suffix")))) (EApp (EVar "PProgram") (EVar "None")) (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s")))))) (arm (PCon "PProduct" (PCons (PTuple (PVar "name") (PVar "v")) (PVar "rest"))) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EApp (EVar "appendParam") (EVar "suffix")) (EVar "v"))) (EVar "rest")))) (arm (PVar "q") () (EApp (EVar "subTopOf") (EVar "q")))))
(DTypeSig true "unspelledParam" (TyFun (TyCon "Param") (TyCon "Param")))
(DFunDef false "unspelledParam" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EApp (EApp (EVar "unspelledPath") (ELit (LString ""))) (EApp (EVar "pathKey") (EVar "s"))) (EVar "s"))))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EIf (EApp (EVar "isProgramName") (EVar "s")) (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EApp (EApp (EVar "unspelledPath") (ELit (LString "./"))) (EApp (EVar "pathKey") (EVar "s"))) (EVar "s")))))) (arm (PCon "PProduct" (PCons (PTuple (PVar "name") (PVar "v")) (PVar "rest"))) () (EApp (EVar "productNorm") (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "unspelledParam") (EVar "v"))) (EVar "rest")))) (arm (PAs "q" (POr (PCon "PUnit") (PCon "PPrefix" PWild) (PCon "PPath" (PCon "None")) (PCon "PProgram" (PCon "None")) (PCon "PSet" PWild) (PCon "PProduct" (PList)))) () (EVar "q"))))
(DTypeSig false "unspelledPath" (TyFun (TyCon "String") (TyFun (TyCon "PathKey") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "unspelledPath" (PWild (PCon "KAll") (PVar "s")) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "unspelledPath" ((PVar "here") (PCon "KExact" (PVar "root") (PVar "xs")) PWild) (EApp (EApp (EApp (EVar "beginning") (EVar "here")) (EVar "root")) (EVar "xs")))
(DFunDef false "unspelledPath" (PWild (PCon "KPattern" PWild (PList) (PLit (LString ""))) (PVar "s")) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "unspelledPath" ((PVar "here") (PCon "KPattern" (PVar "root") (PVar "dir") (PLit (LString ""))) PWild) (EApp (EApp (EApp (EVar "beginning") (EVar "here")) (EVar "root")) (EVar "dir")))
(DFunDef false "unspelledPath" (PWild (PCon "KPattern" PWild PWild PWild) (PVar "s")) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "unspelledPath" (PWild (PCon "KPopped" PWild) PWild) (EVar "None"))
(DTypeSig false "beginning" (TyFun (TyCon "String") (TyFun (TyCon "Root") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "beginning" ((PVar "here") (PVar "root") (PVar "xs")) (EMatch (EApp (EVar "splitLast") (EVar "xs")) (arm (PCon "None") () (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EApp (EVar "rootedText") (EVar "here")) (EVar "root")) (EListLit)) (ELit (LString "*"))))) (arm (PCon "Some" (PTuple PWild (PLit (LString "..")))) () (EVar "None")) (arm (PCon "Some" PWild) () (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EApp (EVar "rootedText") (EVar "here")) (EVar "root")) (EVar "xs")) (ELit (LString "*")))))))
(DTypeSig false "rootedText" (TyFun (TyCon "String") (TyFun (TyCon "Root") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "rootedText" (PWild (PCon "Absolute") (PVar "xs")) (EBinOp "++" (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "xs"))))
(DFunDef false "rootedText" (PWild (PCon "Working") (PList)) (ELit (LString "./")))
(DFunDef false "rootedText" ((PVar "here") (PCon "Working") (PVar "xs")) (EBinOp "++" (EVar "here") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "xs"))))
(DFunDef false "rootedText" (PWild (PCon "Search") (PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "xs")))
(DTypeSig true "patternKeepsSuffix" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "patternKeepsSuffix" ((PVar "top") (PVar "suffix")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "climbsBack") (EVar "suffix"))) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EApp (EVar "orderKey") (EVar "top")) (ELit (LString "program"))) (EApp (EVar "hasSlash") (EVar "suffix"))))))
(DTypeSig false "climbsBack" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "climbsBack" ((PVar "suffix")) (EApp (EApp (EVar "contains") (ELit (LString ".."))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "suffix"))))
(DTypeSig false "hasSlash" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasSlash" ((PVar "s")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s"))) (ELit (LInt 1))))
(DTypeSig true "djoin" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Param"))))
(DFunDef false "djoin" ((PVar "p1") (PVar "p2")) (EApp (EApp (EVar "djoinN") (EApp (EVar "canonParam") (EVar "p1"))) (EApp (EVar "canonParam") (EVar "p2"))))
(DTypeSig true "djoinN" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Param"))))
(DFunDef false "djoinN" ((PCon "PUnit") (PCon "PUnit")) (EVar "PUnit"))
(DFunDef false "djoinN" ((PCon "PPrefix" (PCon "None")) PWild) (EApp (EVar "PPrefix") (EVar "None")))
(DFunDef false "djoinN" (PWild (PCon "PPrefix" (PCon "None"))) (EApp (EVar "PPrefix") (EVar "None")))
(DFunDef false "djoinN" ((PCon "PPrefix" (PCon "Some" (PVar "a"))) (PCon "PPrefix" (PCon "Some" (PVar "b")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "a"))) (EBlock (DoLet false false (PVar "ca") (EApp (EVar "prefixConcrete") (EVar "a"))) (DoLet false false (PVar "cb") (EApp (EVar "prefixConcrete") (EVar "b"))) (DoLet false false (PVar "k") (EApp (EApp (EApp (EVar "commonPrefixLen") (EVar "ca")) (EVar "cb")) (ELit (LInt 0)))) (DoLet false false (PVar "joined") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "k")) (EVar "ca")) (ELit (LString "*")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EApp (EApp (EVar "textSub") (EVar "a")) (EVar "joined"))) (EApp (EApp (EVar "textSub") (EVar "b")) (EVar "joined"))) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "joined"))) (EApp (EVar "PPrefix") (EVar "None")))))))
(DFunDef false "djoinN" ((PCon "PPath" (PCon "None")) PWild) (EApp (EVar "PPath") (EVar "None")))
(DFunDef false "djoinN" (PWild (PCon "PPath" (PCon "None"))) (EApp (EVar "PPath") (EVar "None")))
(DFunDef false "djoinN" ((PCon "PPath" (PCon "Some" (PVar "a"))) (PCon "PPath" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathJoin") (EVar "a")) (EVar "b")))
(DFunDef false "djoinN" ((PCon "PPath" (PCon "Some" (PVar "a"))) (PCon "PPrefix" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathJoin") (EVar "a")) (EVar "b")))
(DFunDef false "djoinN" ((PCon "PPrefix" (PCon "Some" (PVar "a"))) (PCon "PPath" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathJoin") (EVar "a")) (EVar "b")))
(DFunDef false "djoinN" ((PCon "PProgram" (PCon "None")) PWild) (EApp (EVar "PProgram") (EVar "None")))
(DFunDef false "djoinN" (PWild (PCon "PProgram" (PCon "None"))) (EApp (EVar "PProgram") (EVar "None")))
(DFunDef false "djoinN" ((PCon "PProgram" (PCon "Some" (PVar "a"))) (PCon "PProgram" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "programJoin") (EVar "a")) (EVar "b")))
(DFunDef false "djoinN" ((PAs "p" (PCon "PProgram" (PCon "Some" PWild))) (PAs "q" (PCon "PPrefix" (PCon "Some" PWild)))) (EApp (EApp (EVar "djoinN") (EVar "p")) (EApp (EApp (EVar "retagParam") (EVar "p")) (EVar "q"))))
(DFunDef false "djoinN" ((PAs "p" (PCon "PPrefix" (PCon "Some" PWild))) (PAs "q" (PCon "PProgram" (PCon "Some" PWild)))) (EApp (EApp (EVar "djoinN") (EApp (EApp (EVar "retagParam") (EVar "q")) (EVar "p"))) (EVar "q")))
(DFunDef false "djoinN" ((PCon "PSet" (PCon "None")) PWild) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "djoinN" (PWild (PCon "PSet" (PCon "None"))) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "djoinN" ((PCon "PSet" (PCon "Some" (PVar "a"))) (PCon "PSet" (PCon "Some" (PVar "b")))) (EBlock (DoLet false false (PVar "u") (EApp (EVar "sortUniqS") (EBinOp "++" (EVar "a") (EVar "b")))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "u")) (EVar "setCardCap")) (EApp (EVar "PSet") (EVar "None")) (EApp (EVar "PSet") (EApp (EVar "Some") (EVar "u")))))))
(DFunDef false "djoinN" ((PAs "p" (PCon "PProduct" (PVar "ax"))) (PAs "q" (PCon "PProduct" (PVar "bx")))) (EIf (EBinOp "==" (EApp (EVar "domainKey") (EVar "p")) (EApp (EVar "domainKey") (EVar "q"))) (EApp (EVar "productNorm") (EApp (EApp (EMethodRef "map") (EApp (EVar "joinAxis") (EVar "bx"))) (EVar "ax"))) (EApp (EVar "subTopOf") (EVar "p"))))
(DFunDef false "djoinN" ((PVar "p") PWild) (EApp (EVar "subTopOf") (EVar "p")))
(DTypeSig true "dantichain" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "dantichain" ((PVar "ps")) (EBlock (DoLet false false (PVar "cs") (EApp (EApp (EMethodRef "map") (EVar "canonParam")) (EVar "ps"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "isSubTop")) (EVar "cs")) (EApp (EVar "not") (EApp (EVar "sameShape") (EVar "cs")))) (EListLit (EApp (EVar "subTopOf") (EApp (EVar "headParam") (EVar "cs")))) (EMatch (EVar "cs") (arm (PCons (PCon "PSet" PWild) PWild) () (EListLit (EApp (EVar "PSet") (EApp (EVar "Some") (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EVar "setMembers")) (EVar "cs"))))))) (arm (PCons (PCon "PPrefix" PWild) PWild) () (EIf (EApp (EApp (EVar "anyList") (EVar "isFileParam")) (EVar "cs")) (EApp (EVar "sortParams") (EApp (EVar "maximalPaths") (EVar "cs"))) (EApp (EVar "sortParams") (EApp (EVar "maximalPrefixes") (EVar "cs"))))) (arm (PCons (PCon "PPath" PWild) PWild) () (EApp (EVar "sortParams") (EApp (EVar "maximalPaths") (EVar "cs")))) (arm (PCons (PCon "PProgram" PWild) PWild) () (EApp (EVar "sortParams") (EApp (EVar "maximalPaths") (EVar "cs")))) (arm (PCons (PCon "PProduct" PWild) PWild) () (EApp (EVar "sortParams") (EApp (EVar "canonProducts") (EVar "cs")))) (arm (PList) () (EListLit)) (arm PWild () (EApp (EVar "sortParams") (EApp (EVar "maximalOf") (EVar "cs")))))))))
(DTypeSig true "writtenSetProblem" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "writtenSetProblem" ((PVar "ps")) (EBlock (DoLet false false (PVar "cs") (EApp (EApp (EMethodRef "map") (EVar "canonParam")) (EVar "ps"))) (DoLet false false (PVar "written") (EMatch (EVar "cs") (arm (PCons (PCon "PSet" PWild) PWild) () (EApp (EVar "dantichain") (EVar "cs"))) (arm PWild () (EApp (EVar "maximalOf") (EVar "cs"))))) (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "written"))) (DoLet false false (PVar "bigs") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "setCardCap")))) (EApp (EApp (EMethodRef "map") (EVar "largestSet")) (EBinOp "++" (EVar "written") (EApp (EVar "dantichain") (EVar "cs")))))) (DoExpr (EIf (EBinOp ">" (EVar "n") (EVar "setCardCap")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a bound admits at most ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "setCardCap")))) (ELit (LString " elements of one label, and this one writes "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "; write a pattern that covers several of them")))) (EMatch (EVar "bigs") (arm (PCons (PVar "big") PWild) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a set holds at most ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "setCardCap")))) (ELit (LString " members, and this one has "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "big")))) (ELit (LString ""))))) (arm (PList) () (EVar "None")))))))
(DTypeSig true "dsubAny" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "Bool"))))
(DFunDef false "dsubAny" ((PVar "p") (PVar "qs")) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "canonParam") (EVar "p"))) (DoLet false false (PVar "cqs") (EApp (EApp (EMethodRef "map") (EVar "canonParam")) (EVar "qs"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "dsubN") (EVar "cp"))) (EVar "cqs")) (EMatch (EVar "cp") (arm (PCon "PProduct" PWild) () (EApp (EApp (EVar "allList") (ELam ((PVar "s")) (EApp (EApp (EVar "anyList") (EApp (EVar "dsubN") (EVar "s"))) (EVar "cqs")))) (EApp (EVar "singletonsOf") (EVar "cp")))) (arm PWild () (EVar "False")))))))
(DTypeSig true "dresidue" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "dresidue" ((PVar "p") (PVar "qs")) (EIf (EApp (EApp (EVar "dsubAny") (EVar "p")) (EVar "qs")) (EListLit) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "canonParam") (EVar "p"))) (DoExpr (EMatch (EVar "cp") (arm (PCon "PSet" (PCon "Some" (PVar "xs"))) () (EBlock (DoLet false false (PVar "held") (EApp (EVar "S.fromList") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "q")) (EApp (EVar "setMembers") (EApp (EVar "canonParam") (EVar "q"))))) (EVar "qs")))) (DoExpr (EListLit (EApp (EVar "PSet") (EApp (EVar "Some") (EApp (EApp (EVar "filterList") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "x")) (EVar "held"))))) (EVar "xs")))))))) (arm (PCon "PProduct" PWild) () (EApp (EApp (EVar "filterList") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EApp (EVar "dsubAny") (EVar "s")) (EVar "qs"))))) (EApp (EVar "singletonsOf") (EVar "cp")))) (arm PWild () (EListLit (EVar "cp"))))))))
(DTypeSig false "setMembers" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "setMembers" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EVar "xs"))
(DFunDef false "setMembers" (PWild) (EListLit))
(DTypeSig false "largestSet" (TyFun (TyCon "Param") (TyCon "Int")))
(DFunDef false "largestSet" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EApp (EVar "listLen") (EVar "xs")))
(DFunDef false "largestSet" ((PCon "PProduct" (PVar "ax"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EMethodRef "max") (EVar "acc")) (EApp (EVar "largestSet") (EApp (EVar "snd") (EVar "a")))))) (ELit (LInt 0))) (EVar "ax")))
(DFunDef false "largestSet" ((POr (PCon "PUnit") (PCon "PPrefix" PWild) (PCon "PPath" PWild) (PCon "PProgram" PWild) (PCon "PSet" PWild))) (ELit (LInt 0)))
(DTypeSig false "headParam" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "Param")))
(DFunDef false "headParam" ((PCons (PVar "p") PWild)) (EVar "p"))
(DFunDef false "headParam" ((PList)) (EVar "PUnit"))
(DTypeSig false "maximalOf" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "maximalOf" ((PVar "ps")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EVar "keepMaximal") (EVar "p")) (EVar "acc")))) (EListLit)) (EVar "ps")))
(DTypeSig false "keepMaximal" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "keepMaximal" ((PVar "p") (PVar "acc")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "q")) (EApp (EApp (EVar "dsubN") (EVar "p")) (EVar "q")))) (EVar "acc")) (EVar "acc") (EBinOp "::" (EVar "p") (EApp (EApp (EVar "filterList") (ELam ((PVar "q")) (EApp (EVar "not") (EApp (EApp (EVar "dsubN") (EVar "q")) (EVar "p"))))) (EVar "acc")))))
(DTypeSig false "maximalPrefixes" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "maximalPrefixes" ((PVar "ps")) (EApp (EApp (EApp (EApp (EVar "prefixSweep") (EApp (EApp (EVar "sortByKey") (EVar "prefixOrder")) (EApp (EApp (EMethodRef "map") (EVar "prefixEntry")) (EVar "ps")))) (EListLit)) (EVar "None")) (EListLit)))
(DData Private "PrefixEntry" () ((variant "PrefixEntry" (ConPos (TyCon "String") (TyCon "Bool") (TyCon "Param")))) ())
(DTypeSig false "prefixEntry" (TyFun (TyCon "Param") (TyCon "PrefixEntry")))
(DFunDef false "prefixEntry" ((PAs "p" (PCon "PPrefix" (PCon "Some" (PVar "s"))))) (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EApp (EApp (EVar "PrefixEntry") (EApp (EVar "prefixConcrete") (EVar "s"))) (EVar "True")) (EVar "p")) (EApp (EApp (EApp (EVar "PrefixEntry") (EVar "s")) (EVar "False")) (EVar "p"))))
(DFunDef false "prefixEntry" ((PVar "p")) (EApp (EApp (EApp (EVar "PrefixEntry") (ELit (LString ""))) (EVar "True")) (EVar "p")))
(DTypeSig false "prefixOrder" (TyFun (TyCon "PrefixEntry") (TyFun (TyCon "PrefixEntry") (TyCon "Bool"))))
(DFunDef false "prefixOrder" ((PCon "PrefixEntry" (PVar "a") (PVar "pa") PWild) (PCon "PrefixEntry" (PVar "b") (PVar "pb") PWild)) (EMatch (EApp (EApp (EVar "stringCompare") (EVar "a")) (EVar "b")) (arm (PCon "Lt") () (EVar "True")) (arm (PCon "Gt") () (EVar "False")) (arm (PCon "Eq") () (EBinOp "||" (EVar "pa") (EApp (EVar "not") (EVar "pb"))))))
(DTypeSig false "prefixSweep" (TyFun (TyApp (TyCon "List") (TyCon "PrefixEntry")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param")))))))
(DFunDef false "prefixSweep" ((PList) PWild PWild (PVar "kept")) (EVar "kept"))
(DFunDef false "prefixSweep" ((PCons (PCon "PrefixEntry" (PVar "c") (PVar "pat") (PVar "p")) (PVar "rest")) (PVar "open") (PVar "lastExact") (PVar "kept")) (EBlock (DoLet false false (PVar "still") (EApp (EApp (EVar "dropWhileNotPrefix") (EVar "c")) (EVar "open"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "o")) (EApp (EApp (EVar "absorbs") (EApp (EVar "snd") (EVar "o"))) (EVar "p")))) (EVar "still")) (EBinOp "&&" (EApp (EVar "not") (EVar "pat")) (EBinOp "==" (EVar "lastExact") (EApp (EVar "Some") (EVar "c"))))) (EApp (EApp (EApp (EApp (EVar "prefixSweep") (EVar "rest")) (EVar "still")) (EVar "lastExact")) (EVar "kept")) (EIf (EVar "pat") (EApp (EApp (EApp (EApp (EVar "prefixSweep") (EVar "rest")) (EBinOp "::" (ETuple (EVar "c") (EVar "p")) (EVar "still"))) (EVar "lastExact")) (EBinOp "::" (EVar "p") (EVar "kept"))) (EApp (EApp (EApp (EApp (EVar "prefixSweep") (EVar "rest")) (EVar "still")) (EApp (EVar "Some") (EVar "c"))) (EBinOp "::" (EVar "p") (EVar "kept"))))))))
(DTypeSig false "dropWhileNotPrefix" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "dropWhileNotPrefix" (PWild (PList)) (EListLit))
(DFunDef false "dropWhileNotPrefix" ((PVar "c") (PCons (PVar "o") (PVar "os"))) (EIf (EApp (EApp (EVar "startsWith") (EApp (EVar "fst") (EVar "o"))) (EVar "c")) (EBinOp "::" (EVar "o") (EVar "os")) (EApp (EApp (EVar "dropWhileNotPrefix") (EVar "c")) (EVar "os"))))
(DTypeSig false "singletonsOf" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "singletonsOf" ((PCon "PProduct" (PVar "ax"))) (EApp (EApp (EMethodRef "map") (EVar "productNorm")) (EApp (EApp (EVar "axisChoices") (ELit (LString ""))) (EVar "ax"))))
(DFunDef false "singletonsOf" ((PVar "p")) (EListLit (EVar "p")))
(DTypeSig false "axisChoices" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))))
(DFunDef false "axisChoices" (PWild (PList)) (EListLit (EListLit)))
(DFunDef false "axisChoices" ((PVar "keep") (PCons (PTuple (PVar "n") (PCon "PSet" (PCon "Some" (PVar "xs")))) (PVar "rest"))) (EBlock (DoLet false false (PVar "tails") (EApp (EApp (EVar "axisChoices") (EVar "keep")) (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (EVar "keep")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "PSet") (EApp (EVar "Some") (EVar "xs")))) (EVar "$sec$s")))) (EVar "tails")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "x")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "PSet") (EApp (EVar "Some") (EListLit (EVar "x"))))) (EVar "$sec$s")))) (EVar "tails")))) (EVar "xs"))))))
(DFunDef false "axisChoices" ((PVar "keep") (PCons (PTuple (PVar "n") (PVar "p")) (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "n") (EVar "p")) (EVar "$sec$s")))) (EApp (EApp (EVar "axisChoices") (EVar "keep")) (EVar "rest"))))
(DTypeSig false "canonProducts" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "canonProducts" ((PVar "ps")) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "maximalOf") (EVar "ps"))) (DoExpr (EMatch (EApp (EVar "lastSetAxis") (EVar "kept")) (arm (PCon "None") () (EVar "kept")) (arm (PCon "Some" (PVar "axis")) () (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EApp (EVar "addGroup") (EVar "axis")) (EVar "p")) (EVar "acc")))) (EListLit)) (EVar "kept"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "rebuildGroup") (EVar "axis")) (EVar "groups"))) (EVar "groups")))))))))
(DTypeSig false "sameShape" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "Bool")))
(DFunDef false "sameShape" ((PList)) (EVar "True"))
(DFunDef false "sameShape" ((PCons (PVar "p") (PVar "ps"))) (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EBinOp "==" (EApp (EVar "domainKey") (EVar "q")) (EApp (EVar "domainKey") (EVar "p"))))) (EVar "ps")))
(DTypeSig true "domainKey" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "domainKey" ((PCon "PUnit")) (ELit (LString "u")))
(DFunDef false "domainKey" ((PCon "PPrefix" PWild)) (ELit (LString "p")))
(DFunDef false "domainKey" ((PCon "PPath" PWild)) (ELit (LString "p")))
(DFunDef false "domainKey" ((PCon "PProgram" PWild)) (ELit (LString "p")))
(DFunDef false "domainKey" ((PCon "PSet" PWild)) (ELit (LString "s")))
(DFunDef false "domainKey" ((PCon "PProduct" (PVar "ax"))) (EBinOp "++" (EBinOp "++" (ELit (LString "x(")) (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EApp (EVar "lenKey") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "domainKey") (EApp (EVar "snd") (EVar "a")))))) (EVar "ax")))) (ELit (LString ")"))))
(DTypeSig true "orderKey" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "orderKey" ((PCon "PPath" PWild)) (ELit (LString "path")))
(DFunDef false "orderKey" ((PCon "PProgram" PWild)) (ELit (LString "program")))
(DFunDef false "orderKey" (PWild) (ELit (LString "")))
(DTypeSig true "orderLabel" (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "orderLabel" ((PCon "PPath" PWild)) (EApp (EVar "Some") (ELit (LString "FileRead"))))
(DFunDef false "orderLabel" ((PCon "PProgram" PWild)) (EApp (EVar "Some") (ELit (LString "Exec"))))
(DFunDef false "orderLabel" (PWild) (EVar "None"))
(DTypeSig true "primaryTexts" (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "primaryTexts" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PProduct" (PCons (PTuple PWild (PVar "first")) (PVar "rest"))) ((GBool (EApp (EApp (EVar "allList") (ELam ((PVar "axis")) (EApp (EVar "isSubTop") (EApp (EVar "snd") (EVar "axis"))))) (EVar "rest")))) (EMatch (EVar "first") (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EApp (EVar "Some") (EListLit (EVar "s")))) (arm (PCon "PSet" (PCon "Some" (PAs "xs" (PCons PWild PWild)))) () (EApp (EVar "Some") (EVar "xs"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DData Private "PGroup" () ((variant "PGroup" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))) ())
(DTypeSig false "addGroup" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "PGroup")) (TyApp (TyCon "List") (TyCon "PGroup"))))))
(DFunDef false "addGroup" ((PVar "axis") (PVar "p") (PVar "gs0")) (ELetGroup ((lgb "go" (clause ((PVar "gs")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "otherAxes") (EVar "axis")) (EVar "p"))) (DoLet false false (PVar "key") (EApp (EVar "axesKey") (EVar "others"))) (DoLet false false (PVar "members") (EApp (EApp (EVar "axisMembers") (EVar "axis")) (EVar "p"))) (DoExpr (EMatch (EVar "gs") (arm (PList) () (EListLit (EApp (EApp (EApp (EApp (EVar "PGroup") (EVar "key")) (EVar "others")) (EVar "members")) (EApp (EVar "productAxes") (EVar "p"))))) (arm (PCons (PCon "PGroup" (PVar "k") (PVar "o") (PVar "ms") (PVar "t")) (PVar "rest")) () (EIf (EBinOp "==" (EVar "k") (EVar "key")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PGroup") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "unionMembers") (EVar "ms")) (EVar "members"))) (EVar "t")) (EVar "rest")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PGroup") (EVar "k")) (EVar "o")) (EVar "ms")) (EVar "t")) (EApp (EVar "go") (EVar "rest"))))))))))) (EApp (EVar "go") (EVar "gs0"))))
(DTypeSig false "productAxes" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))
(DFunDef false "productAxes" ((PCon "PProduct" (PVar "ax"))) (EVar "ax"))
(DFunDef false "productAxes" (PWild) (EListLit))
(DTypeSig false "withAxis" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))))
(DFunDef false "withAxis" ((PVar "name") (PVar "v") (PVar "axes")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "a")) (EVar "name")) (ETuple (EVar "name") (EVar "v")) (EVar "a")))) (EVar "axes")))
(DTypeSig false "otherAxes" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "otherAxes" ((PVar "axis") (PCon "PProduct" (PVar "ax"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EBinOp "/=" (EApp (EVar "fst") (EVar "a")) (EVar "axis")))) (EVar "ax")))
(DFunDef false "otherAxes" (PWild PWild) (EListLit))
(DTypeSig false "axisMembers" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "axisMembers" ((PVar "axis") (PCon "PProduct" (PVar "ax"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "axis")) (EVar "ax")) (arm (PCon "Some" (PCon "PSet" (PCon "Some" (PVar "xs")))) () (EApp (EVar "Some") (EVar "xs"))) (arm PWild () (EVar "None"))))
(DFunDef false "axisMembers" (PWild PWild) (EVar "None"))
(DTypeSig false "unionMembers" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unionMembers" ((PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) (EApp (EVar "Some") (EApp (EVar "sortUniqS") (EBinOp "++" (EVar "a") (EVar "b")))))
(DFunDef false "unionMembers" (PWild PWild) (EVar "None"))
(DTypeSig false "axesKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "String")))
(DFunDef false "axesKey" ((PVar "ax")) (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "paramKey") (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EVar "ax"))))
(DTypeSig false "paramKey" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "paramKey" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString "p")) (EApp (EVar "lenKey") (EVar "s"))))
(DFunDef false "paramKey" ((PCon "PPrefix" (PCon "None"))) (ELit (LString "P")))
(DFunDef false "paramKey" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString "f")) (EApp (EVar "lenKey") (EVar "s"))))
(DFunDef false "paramKey" ((PCon "PPath" (PCon "None"))) (ELit (LString "F")))
(DFunDef false "paramKey" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString "e")) (EApp (EVar "lenKey") (EVar "s"))))
(DFunDef false "paramKey" ((PCon "PProgram" (PCon "None"))) (ELit (LString "E")))
(DFunDef false "paramKey" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EBinOp "++" (ELit (LString "s")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "lenKey")) (EVar "xs")))))
(DFunDef false "paramKey" ((PCon "PSet" (PCon "None"))) (ELit (LString "S")))
(DFunDef false "paramKey" ((PCon "PProduct" (PVar "ax"))) (EBinOp "++" (EBinOp "++" (ELit (LString "x(")) (EApp (EVar "axesKey") (EVar "ax"))) (ELit (LString ")"))))
(DFunDef false "paramKey" ((PCon "PUnit")) (ELit (LString "u")))
(DTypeSig false "rebuildGroup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PGroup")) (TyFun (TyCon "PGroup") (TyApp (TyCon "List") (TyCon "Param"))))))
(DFunDef false "rebuildGroup" ((PVar "axis") (PVar "gs") (PCon "PGroup" (PVar "key") (PVar "others") (PVar "members") (PVar "template"))) (EBlock (DoLet false false (PVar "coverers") (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EMatch (EVar "g") (arm (PCon "PGroup" (PVar "k") (PVar "o") PWild PWild) () (EBinOp "&&" (EBinOp "/=" (EVar "k") (EVar "key")) (EApp (EApp (EVar "dsubN") (EApp (EVar "productNorm") (EVar "others"))) (EApp (EVar "productNorm") (EVar "o")))))))) (EVar "gs"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EBinOp "==" (EApp (EVar "groupMembersOf") (EVar "g")) (EVar "None")))) (EVar "coverers")) (EListLit) (EMatch (EVar "members") (arm (PCon "None") () (EListLit (EApp (EVar "productNorm") (EApp (EApp (EApp (EVar "withAxis") (EVar "axis")) (EApp (EVar "PSet") (EVar "None"))) (EVar "template"))))) (arm (PCon "Some" (PVar "xs")) () (EBlock (DoLet false false (PVar "taken") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "groupMembersOf") (EVar "g"))))) (EVar "coverers"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "x")) (EVar "taken"))))) (EApp (EVar "sortUniqS") (EVar "xs"))) (arm (PList) () (EListLit)) (arm (PVar "left") () (EListLit (EApp (EVar "productNorm") (EApp (EApp (EApp (EVar "withAxis") (EVar "axis")) (EApp (EVar "PSet") (EApp (EVar "Some") (EVar "left")))) (EVar "template"))))))))))))))
(DTypeSig false "groupMembersOf" (TyFun (TyCon "PGroup") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "groupMembersOf" ((PCon "PGroup" PWild PWild (PVar "ms") PWild)) (EVar "ms"))
(DTypeSig false "lastSetAxis" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastSetAxis" ((PVar "ps")) (EMatch (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EVar "setAxisNames")) (EVar "ps"))) (arm (PList) () (EVar "None")) (arm (PVar "names") () (EApp (EVar "Some") (EApp (EVar "lastOf") (EVar "names"))))))
(DTypeSig false "setAxisNames" (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "setAxisNames" ((PCon "PProduct" (PVar "ax"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EMatch (EApp (EVar "snd") (EVar "a")) (arm (PCon "PSet" (PCon "Some" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "ax"))))
(DFunDef false "setAxisNames" (PWild) (EListLit))
(DTypeSig false "lastOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "lastOf" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "lastOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastOf") (EVar "rest")))
(DFunDef false "lastOf" ((PList)) (ELit (LString "")))
(DTypeSig false "sortParams" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "sortParams" ((PVar "ps")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "sortByKey") (ELam ((PVar "a") (PVar "b")) (EBinOp "/=" (EApp (EApp (EVar "stringCompare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))) (EVar "Gt")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "drenderN") (EVar "p")) (EVar "p")))) (EVar "ps")))))
(DTypeSig false "sortByKey" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "sortByKey" (PWild (PList)) (EListLit))
(DFunDef false "sortByKey" (PWild (PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "sortByKey" ((PVar "le") (PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "splitHalf") (EVar "xs")) (EListLit)) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "mergeBy") (EVar "le")) (EApp (EApp (EVar "sortByKey") (EVar "le")) (EVar "l"))) (EApp (EApp (EVar "sortByKey") (EVar "le")) (EVar "r"))))))
(DTypeSig false "splitHalf" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "splitHalf" ((PList) (PVar "l") (PVar "r")) (ETuple (EVar "l") (EVar "r")))
(DFunDef false "splitHalf" ((PList (PVar "x")) (PVar "l") (PVar "r")) (ETuple (EBinOp "::" (EVar "x") (EVar "l")) (EVar "r")))
(DFunDef false "splitHalf" ((PCons (PVar "x") (PCons (PVar "y") (PVar "rest"))) (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "splitHalf") (EVar "rest")) (EBinOp "::" (EVar "x") (EVar "l"))) (EBinOp "::" (EVar "y") (EVar "r"))))
(DTypeSig false "mergeBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "mergeBy" (PWild (PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeBy" (PWild (PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeBy" ((PVar "le") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EApp (EApp (EVar "le") (EVar "x")) (EVar "y")) (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "mergeBy") (EVar "le")) (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "mergeBy") (EVar "le")) (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys")))))
(DTypeSig false "joinAxis" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyTuple (TyCon "String") (TyCon "Param")))))
(DFunDef false "joinAxis" ((PVar "bx") (PTuple (PVar "name") (PVar "pa"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "bx")) (arm (PCon "Some" (PVar "pb")) () (ETuple (EVar "name") (EApp (EApp (EVar "djoinN") (EVar "pa")) (EVar "pb")))) (arm (PCon "None") () (ETuple (EVar "name") (EApp (EVar "subTopOf") (EVar "pa"))))))
(DTypeSig true "productNorm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "Param")))
(DFunDef false "productNorm" ((PVar "axes")) (EApp (EVar "PProduct") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "canonParam") (EApp (EVar "snd") (EVar "a")))))) (EVar "axes"))))
(DTypeSig true "isSubTop" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "isSubTop" ((PCon "PPrefix" (PCon "None"))) (EVar "True"))
(DFunDef false "isSubTop" ((PCon "PPath" (PCon "None"))) (EVar "True"))
(DFunDef false "isSubTop" ((PCon "PProgram" (PCon "None"))) (EVar "True"))
(DFunDef false "isSubTop" ((PCon "PSet" (PCon "None"))) (EVar "True"))
(DFunDef false "isSubTop" ((PCon "PProduct" (PVar "ax"))) (EApp (EApp (EVar "allList") (ELam ((PVar "a")) (EApp (EVar "isSubTop") (EApp (EVar "snd") (EVar "a"))))) (EVar "ax")))
(DFunDef false "isSubTop" ((PCon "PUnit")) (EVar "True"))
(DFunDef false "isSubTop" (PWild) (EVar "False"))
(DTypeSig true "isStarPattern" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "isStarPattern" ((POr (PCon "PPrefix" (PCon "Some" (PLit (LString "*")))) (PCon "PPath" (PCon "Some" (PLit (LString "*")))) (PCon "PProgram" (PCon "Some" (PLit (LString "*")))))) (EVar "True"))
(DFunDef false "isStarPattern" (PWild) (EVar "False"))
(DTypeSig true "setCardCap" (TyCon "Int"))
(DFunDef false "setCardCap" () (ELit (LInt 16)))
(DTypeSig false "commonPrefixLen" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "commonPrefixLen" ((PVar "a") (PVar "b") (PVar "i")) (EApp (EApp (EApp (EVar "commonPrefixChars") (EApp (EVar "stringToChars") (EVar "a"))) (EApp (EVar "stringToChars") (EVar "b"))) (EVar "i")))
(DTypeSig false "commonPrefixChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "commonPrefixChars" ((PVar "xs") (PVar "ys") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "xs"))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "ys")))) (EVar "i") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ys"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "drender" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "drender" ((PVar "p")) (EApp (EVar "drenderN") (EApp (EVar "canonParam") (EVar "p"))))
(DTypeSig false "drenderN" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "drenderN" ((PCon "PUnit")) (ELit (LString "")))
(DFunDef false "drenderN" ((PCon "PPrefix" (PCon "None"))) (ELit (LString "")))
(DFunDef false "drenderN" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "quoteStr") (EVar "s"))))
(DFunDef false "drenderN" ((PCon "PPath" (PCon "None"))) (ELit (LString "")))
(DFunDef false "drenderN" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "quoteStr") (EApp (EVar "pathSpelling") (EVar "s")))))
(DFunDef false "drenderN" ((PCon "PProgram" (PCon "None"))) (ELit (LString "")))
(DFunDef false "drenderN" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "quoteStr") (EApp (EVar "programSpelling") (EVar "s")))))
(DFunDef false "drenderN" ((PCon "PSet" (PCon "None"))) (ELit (LString "")))
(DFunDef false "drenderN" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EBinOp "++" (EBinOp "++" (ELit (LString " {")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "quoteStr")) (EVar "xs")))) (ELit (LString "}"))))
(DFunDef false "drenderN" ((PCon "PProduct" (PVar "ax"))) (EMatch (EApp (EVar "renderProductLit") (EVar "ax")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "r") () (EBinOp "++" (ELit (LString " ")) (EVar "r")))))
(DTypeSig false "quoteStr" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quoteStr" ((PVar "s")) (EApp (EVar "escStr") (EVar "s")))
(DTypeSig false "renderProductLit" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "String")))
(DFunDef false "renderProductLit" ((PVar "ax")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "renderAxis")) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "snd") (EVar "a")))))) (EVar "ax")))))
(DTypeSig false "renderAxis" (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyCon "String")))
(DFunDef false "renderAxis" ((PTuple (PVar "name") (PVar "p"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "renderAxisVal") (EVar "p")))) (ELit (LString ""))))
(DTypeSig true "renderAxisVal" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "renderAxisVal" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EApp (EVar "quoteStr") (EVar "s")))
(DFunDef false "renderAxisVal" ((PCon "PSet" (PCon "Some" (PVar "xs")))) (EBinOp "++" (EBinOp "++" (ELit (LString "{")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "quoteStr")) (EVar "xs")))) (ELit (LString "}"))))
(DFunDef false "renderAxisVal" (PWild) (ELit (LString "")))
(DTypeSig false "prefixConcrete" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "prefixConcrete" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "*")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "dsub" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "dsub" ((PVar "p1") (PVar "p2")) (EApp (EApp (EVar "dsubN") (EApp (EVar "canonParam") (EVar "p1"))) (EApp (EVar "canonParam") (EVar "p2"))))
(DTypeSig false "dsubN" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "dsubN" ((PCon "PUnit") (PCon "PUnit")) (EVar "True"))
(DFunDef false "dsubN" (PWild (PCon "PPrefix" (PCon "None"))) (EVar "True"))
(DFunDef false "dsubN" ((PCon "PPrefix" (PCon "Some" (PVar "a"))) (PCon "PPrefix" (PCon "Some" (PVar "b")))) (EIf (EApp (EVar "isPrefixPattern") (EVar "b")) (EApp (EApp (EVar "startsWith") (EApp (EVar "prefixConcrete") (EVar "b"))) (EApp (EVar "prefixConcrete") (EVar "a"))) (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "dsubN" ((PCon "PPrefix" (PCon "None")) (PCon "PPrefix" (PCon "Some" PWild))) (EVar "False"))
(DFunDef false "dsubN" (PWild (PCon "PPath" (PCon "None"))) (EVar "True"))
(DFunDef false "dsubN" ((PCon "PPath" (PCon "Some" (PVar "a"))) (PCon "PPath" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathSub") (EApp (EVar "pathKey") (EVar "a"))) (EApp (EVar "pathKey") (EVar "b"))))
(DFunDef false "dsubN" ((PCon "PPrefix" (PCon "Some" (PVar "a"))) (PCon "PPath" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathSub") (EApp (EVar "pathKey") (EVar "a"))) (EApp (EVar "pathKey") (EVar "b"))))
(DFunDef false "dsubN" ((PCon "PPath" (PCon "Some" PWild)) (PCon "PPrefix" (PCon "Some" PWild))) (EVar "False"))
(DFunDef false "dsubN" (PWild (PCon "PProgram" (PCon "None"))) (EVar "True"))
(DFunDef false "dsubN" ((PCon "PProgram" (PCon "Some" (PVar "a"))) (PCon "PProgram" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "pathSub") (EApp (EVar "programKey") (EVar "a"))) (EApp (EVar "programKey") (EVar "b"))))
(DFunDef false "dsubN" ((PAs "p" (PCon "PPrefix" (PCon "Some" PWild))) (PAs "q" (PCon "PProgram" (PCon "Some" (PVar "b"))))) (EMatch (EApp (EApp (EVar "retagParam") (EVar "q")) (EVar "p")) (arm (PCon "PProgram" (PCon "Some" (PVar "a"))) () (EApp (EApp (EVar "pathSub") (EApp (EVar "programKey") (EVar "a"))) (EApp (EVar "programKey") (EVar "b")))) (arm PWild () (EVar "False"))))
(DFunDef false "dsubN" ((PCon "PProgram" (PCon "Some" PWild)) (PCon "PPrefix" (PCon "Some" PWild))) (EVar "False"))
(DFunDef false "dsubN" (PWild (PCon "PSet" (PCon "None"))) (EVar "True"))
(DFunDef false "dsubN" ((PCon "PSet" (PCon "Some" (PVar "a"))) (PCon "PSet" (PCon "Some" (PVar "b")))) (EApp (EApp (EVar "allList") (ELam ((PVar "x")) (EApp (EApp (EVar "contains") (EVar "x")) (EVar "b")))) (EVar "a")))
(DFunDef false "dsubN" ((PCon "PSet" (PCon "None")) (PCon "PSet" (PCon "Some" PWild))) (EVar "False"))
(DFunDef false "dsubN" (PWild (PCon "PProduct" (PList))) (EVar "True"))
(DFunDef false "dsubN" (PWild (PAs "q" (PCon "PProduct" (PCons PWild PWild)))) (EIf (EApp (EVar "isSubTop") (EVar "q")) (EVar "True") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "dsubN" ((PAs "p" (PCon "PProduct" (PVar "ax"))) (PAs "q" (PCon "PProduct" (PVar "bx")))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EVar "p")) (EApp (EVar "domainKey") (EVar "q"))) (EApp (EApp (EVar "allList") (EApp (EVar "axisSub") (EVar "ax"))) (EVar "bx"))))
(DFunDef false "dsubN" (PWild PWild) (EVar "False"))
(DTypeSig false "textSub" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "textSub" ((PVar "a") (PVar "b")) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EVar "True") (EIf (EApp (EVar "not") (EApp (EVar "isPrefixPattern") (EVar "b"))) (EVar "False") (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EApp (EVar "prefixConcrete") (EVar "b"))) (EApp (EVar "prefixConcrete") (EVar "a")))) (EVar "False") (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasDotted") (EVar "a"))) (EApp (EVar "not") (EApp (EVar "hasDotted") (EVar "b")))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "pathSub") (EApp (EVar "pathKey") (EVar "a"))) (EApp (EVar "pathKey") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "absorbs" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "absorbs" ((PCon "PPrefix" (PCon "Some" (PVar "b"))) (PCon "PPrefix" (PCon "Some" (PVar "a")))) (EApp (EApp (EVar "textSub") (EVar "a")) (EVar "b")))
(DFunDef false "absorbs" ((PVar "q") (PVar "p")) (EApp (EApp (EVar "dsubN") (EVar "p")) (EVar "q")))
(DTypeSig false "hasDotted" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasDotted" ((PVar "s")) (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (ELit (LString ".")))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s"))))
(DTypeSig false "isPrefixPattern" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isPrefixPattern" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "*")))))))
(DTypeSig false "axisSub" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyCon "Bool"))))
(DFunDef false "axisSub" ((PVar "ax") (PTuple (PVar "name") (PVar "bp"))) (EApp (EApp (EVar "dsubN") (EApp (EApp (EApp (EVar "lookupAxisOrTop") (EVar "name")) (EVar "ax")) (EVar "bp"))) (EVar "bp")))
(DTypeSig false "lookupAxisOrTop" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "Param") (TyCon "Param")))))
(DFunDef false "lookupAxisOrTop" ((PVar "name") (PVar "ax") (PVar "bp")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "ax")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "subTopOf") (EVar "bp")))))
(DData Private "PathKey" () ((variant "KAll" (ConPos)) (variant "KExact" (ConPos (TyCon "Root") (TyApp (TyCon "List") (TyCon "String")))) (variant "KPattern" (ConPos (TyCon "Root") (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))) (variant "KPopped" (ConPos (TyCon "PathKey")))) ())
(DData Private "Root" () ((variant "Absolute" (ConPos)) (variant "Working" (ConPos)) (variant "Search" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Root")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Absolute") (PCon "Absolute")) () (EVar "True")) (arm (PTuple (PCon "Working") (PCon "Working")) () (EVar "True")) (arm (PTuple (PCon "Search") (PCon "Search")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "pathSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pathSpelling" ((PVar "s")) (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "prefixConcrete") (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LString ""))) (EVar "s") (EBinOp "++" (EApp (EVar "appendForm") (EVar "c")) (ELit (LString "*")))))) (EApp (EVar "appendForm") (EVar "s"))))
(DTypeSig false "appendForm" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "appendForm" ((PVar "c")) (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "c"))) (arm (PCon "Some" (PTuple (PList) (PVar "last"))) () (EVar "last")) (arm (PCon "Some" (PTuple (PVar "dir") (PVar "last"))) () (EBlock (DoLet false false (PVar "abs") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "c"))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "dirSpelling") (EMethodRef "abs")) (EApp (EApp (EVar "lexicalPath") (EMethodRef "abs")) (EVar "dir"))) (EVar "last")) (EVar "last"))))) (arm (PCon "None") () (EVar "c"))))
(DTypeSig false "dirSpelling" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "dirSpelling" ((PCon "True") (PList) PWild) (ELit (LString "/")))
(DFunDef false "dirSpelling" ((PCon "True") (PVar "d") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "d"))) (ELit (LString "/"))))
(DFunDef false "dirSpelling" ((PCon "False") (PList) (PVar "last")) (EIf (EBinOp "==" (EVar "last") (ELit (LString ""))) (ELit (LString "./")) (ELit (LString ""))))
(DFunDef false "dirSpelling" ((PCon "False") (PVar "d") PWild) (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "d")) (ELit (LString "/"))))
(DTypeSig false "pathKey" (TyFun (TyCon "String") (TyCon "PathKey")))
(DFunDef false "pathKey" ((PVar "s")) (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "prefixConcrete") (EVar "s"))) (DoLet false false (PVar "abs") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "c"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LString ""))) (EVar "KAll") (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "c"))) (arm (PCon "Some" (PTuple (PVar "dir") (PVar "stem"))) () (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "lexicalPath") (EMethodRef "abs")) (EVar "dir"))) (DoExpr (EIf (EApp (EApp (EVar "popsNamed") (EVar "False")) (EVar "d")) (EApp (EVar "KPopped") (EApp (EApp (EApp (EVar "KPattern") (EApp (EVar "rootOf") (EMethodRef "abs"))) (EVar "d")) (EVar "stem"))) (EApp (EApp (EApp (EVar "KPattern") (EApp (EVar "rootOf") (EMethodRef "abs"))) (EVar "d")) (EVar "stem")))))) (arm (PCon "None") () (EVar "KAll")))))) (EBlock (DoLet false false (PVar "abs") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "s"))) (DoLet false false (PVar "xs") (EApp (EApp (EVar "lexicalPath") (EMethodRef "abs")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s")))) (DoExpr (EIf (EApp (EApp (EVar "popsNamed") (EVar "False")) (EVar "xs")) (EApp (EVar "KPopped") (EApp (EApp (EVar "KExact") (EApp (EVar "rootOf") (EMethodRef "abs"))) (EVar "xs"))) (EApp (EApp (EVar "KExact") (EApp (EVar "rootOf") (EMethodRef "abs"))) (EVar "xs")))))))
(DTypeSig false "rootOf" (TyFun (TyCon "Bool") (TyCon "Root")))
(DFunDef false "rootOf" ((PVar "abs")) (EIf (EMethodRef "abs") (EVar "Absolute") (EVar "Working")))
(DTypeSig false "lexicalPath" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lexicalPath" ((PVar "abs") (PVar "parts")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "lexicalStep") (EMethodRef "abs"))) (EListLit)) (EVar "parts"))))
(DTypeSig false "lexicalStep" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "lexicalStep" ((PVar "abs") (PVar "acc") (PVar "c")) (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString ""))) (EBinOp "==" (EVar "c") (ELit (LString ".")))) (EVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LString ".."))) (EMethodRef "abs")) (EApp (EVar "isEmptyL") (EVar "acc"))) (EVar "acc") (EIf (EVar "otherwise") (EBinOp "::" (EVar "c") (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "popsNamed" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "popsNamed" (PWild (PList)) (EVar "False"))
(DFunDef false "popsNamed" ((PVar "named") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString ".."))) (EBinOp "||" (EVar "named") (EApp (EApp (EVar "popsNamed") (EVar "named")) (EVar "cs"))) (EApp (EApp (EVar "popsNamed") (EVar "True")) (EVar "cs"))))
(DTypeSig false "pathSub" (TyFun (TyCon "PathKey") (TyFun (TyCon "PathKey") (TyCon "Bool"))))
(DFunDef false "pathSub" (PWild (PCon "KAll")) (EVar "True"))
(DFunDef false "pathSub" ((PCon "KAll") PWild) (EVar "False"))
(DFunDef false "pathSub" ((PCon "KPopped" (PVar "a")) (PCon "KPopped" (PVar "b"))) (EApp (EApp (EVar "pathSub") (EVar "a")) (EVar "b")))
(DFunDef false "pathSub" ((PCon "KPopped" PWild) PWild) (EVar "False"))
(DFunDef false "pathSub" (PWild (PCon "KPopped" PWild)) (EVar "False"))
(DFunDef false "pathSub" ((PCon "KExact" (PVar "a") (PVar "xs")) (PCon "KExact" (PVar "b") (PVar "ys"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EVar "xs") (EVar "ys"))))
(DFunDef false "pathSub" ((PCon "KExact" (PVar "a") (PVar "xs")) (PCon "KPattern" (PVar "b") (PVar "dir") (PVar "stem"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "xs") (EVar "dir")) (EBinOp "==" (EVar "stem") (ELit (LString "")))) (EApp (EApp (EApp (EVar "underDir") (EVar "dir")) (EVar "stem")) (EVar "xs")))))
(DFunDef false "pathSub" ((PCon "KPattern" PWild PWild PWild) (PCon "KExact" PWild PWild)) (EVar "False"))
(DFunDef false "pathSub" ((PCon "KPattern" (PVar "a") (PVar "d1") (PVar "s1")) (PCon "KPattern" (PVar "b") (PVar "d2") (PVar "s2"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "d1") (EVar "d2")) (EApp (EApp (EVar "startsWith") (EVar "s2")) (EVar "s1"))) (EApp (EApp (EApp (EVar "underDir") (EVar "d2")) (EVar "s2")) (EVar "d1")))))
(DData Public "PathRefusal" () ((variant "ClimbsOut" (ConPos)) (variant "FinalDots" (ConPos (TyCon "String"))) (variant "NoSeparator" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PathRefusal")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ClimbsOut") (PCon "ClimbsOut")) () (EVar "True")) (arm (PTuple (PCon "FinalDots" (PVar "$der$a0")) (PCon "FinalDots" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NoSeparator") (PCon "NoSeparator")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PathRefusal")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ClimbsOut") () (ELit (LString "ClimbsOut"))) (arm (PCon "FinalDots" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "FinalDots ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NoSeparator") () (ELit (LString "NoSeparator")))))))
(DTypeSig true "pathRefusal" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "PathRefusal")))))
(DFunDef false "pathRefusal" ((PCon "PPrefix" PWild) (PCon "PPrefix" PWild)) (EVar "None"))
(DFunDef false "pathRefusal" ((PVar "lo") (PVar "hi")) (EMatch (ETuple (EApp (EVar "pathText") (EVar "lo")) (EApp (EVar "pathText") (EVar "hi"))) (arm PWild ((GBool (EApp (EApp (EVar "dsub") (EVar "lo")) (EVar "hi")))) (EVar "None")) (arm (PTuple (PCon "Some" (PTuple (PCon "KPopped" (PVar "a")) (PVar "ta"))) (PCon "Some" (PTuple (PCon "KPopped" (PVar "b")) PWild))) () (EMatch (EApp (EApp (EApp (EVar "endsInDots") (EVar "a")) (EVar "b")) (EVar "ta")) (arm (PCon "Some" (PLit (LString "."))) () (EApp (EVar "Some") (EApp (EVar "FinalDots") (ELit (LString "."))))) (arm PWild () (EIf (EApp (EApp (EVar "differByName") (EVar "a")) (EVar "b")) (EVar "None") (EApp (EVar "Some") (EVar "ClimbsOut")))))) (arm (PTuple (PCon "Some" (PTuple (PCon "KPopped" PWild) PWild)) (PCon "Some" PWild)) () (EApp (EVar "Some") (EVar "ClimbsOut"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PTuple (PCon "KPopped" PWild) PWild))) () (EApp (EVar "Some") (EVar "ClimbsOut"))) (arm PWild ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "directoryPattern") (EVar "hi")) (EApp (EVar "not") (EApp (EVar "isSubTop") (EVar "lo")))) (EApp (EApp (EVar "dsub") (EVar "lo")) (EApp (EVar "unspelledParam") (EVar "hi")))) (EApp (EApp (EVar "dsub") (EApp (EVar "unspelledParam") (EVar "hi"))) (EVar "lo"))))) (EApp (EVar "Some") (EVar "NoSeparator"))) (arm (PTuple (PCon "Some" (PTuple (PVar "ka") (PVar "a"))) (PCon "Some" (PTuple (PVar "kb") PWild))) () (EApp (EApp (EMethodRef "map") (EVar "FinalDots")) (EApp (EApp (EApp (EVar "endsInDots") (EVar "ka")) (EVar "kb")) (EVar "a")))) (arm PWild () (EVar "None"))))
(DTypeSig false "endsInDots" (TyFun (TyCon "PathKey") (TyFun (TyCon "PathKey") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "endsInDots" ((PCon "KExact" (PVar "r1") (PVar "xs")) (PCon "KPattern" (PVar "r2") (PVar "dir") (PVar "stem")) (PVar "a")) (EBlock (DoLet false false (PVar "final") (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "a"))) (arm (PCon "Some" (PTuple PWild (PVar "name"))) () (EVar "name")) (arm (PCon "None") () (EVar "a")))) (DoLet false false (PVar "atRoot") (EBinOp "&&" (EBinOp "==" (EVar "r1") (EVar "Absolute")) (EApp (EVar "isEmptyL") (EVar "dir")))) (DoLet false false (PVar "above") (EIf (EVar "atRoot") (EVar "dir") (EBinOp "++" (EVar "dir") (EListLit (ELit (LString "..")))))) (DoLet false false (PVar "begun") (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "final") (ELit (LString "."))) (EBinOp "==" (EVar "xs") (EVar "dir"))) (EBinOp "&&" (EBinOp "==" (EVar "final") (ELit (LString ".."))) (EBinOp "==" (EVar "xs") (EVar "above"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "r1") (EVar "r2")) (EVar "begun")) (EApp (EApp (EVar "startsWith") (EVar "stem")) (EVar "final"))) (EApp (EVar "Some") (EVar "final")) (EVar "None")))))
(DFunDef false "endsInDots" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "differByName" (TyFun (TyCon "PathKey") (TyFun (TyCon "PathKey") (TyCon "Bool"))))
(DFunDef false "differByName" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "keyNames") (EVar "a")) (EApp (EVar "keyNames") (EVar "b"))) (arm (PTuple (PCon "Some" (PTuple (PVar "r1") (PVar "xs"))) (PCon "Some" (PTuple (PVar "r2") (PVar "ys")))) () (EBinOp "&&" (EBinOp "==" (EVar "r1") (EVar "r2")) (EApp (EApp (EVar "partPastDots") (EVar "xs")) (EVar "ys")))) (arm PWild () (EVar "False"))))
(DTypeSig false "partPastDots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "partPastDots" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "partPastDots") (EVar "xs")) (EVar "ys")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "partPastDots" ((PVar "xs") (PVar "ys")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EBinOp "++" (EVar "xs") (EVar "ys")))))
(DTypeSig false "keyNames" (TyFun (TyCon "PathKey") (TyApp (TyCon "Option") (TyTuple (TyCon "Root") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "keyNames" ((PCon "KExact" (PVar "root") (PVar "xs"))) (EApp (EVar "Some") (ETuple (EVar "root") (EVar "xs"))))
(DFunDef false "keyNames" ((PCon "KPattern" (PVar "root") (PVar "dir") (PVar "stem"))) (EApp (EVar "Some") (ETuple (EVar "root") (EBinOp "++" (EVar "dir") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString "*"))))))))
(DFunDef false "keyNames" ((POr (PCon "KAll") (PCon "KPopped" PWild))) (EVar "None"))
(DTypeSig false "directoryPattern" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "directoryPattern" ((PVar "p")) (EMatch (EApp (EVar "pathText") (EVar "p")) (arm (PCon "Some" (PTuple (PCon "KPattern" PWild (PCons PWild PWild) (PLit (LString ""))) PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "pathText" (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyTuple (TyCon "PathKey") (TyCon "String")))))
(DFunDef false "pathText" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EApp (EVar "Some") (ETuple (EApp (EVar "pathKey") (EVar "s")) (EApp (EVar "pathSpelling") (EVar "s")))))
(DFunDef false "pathText" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EApp (EVar "Some") (ETuple (EApp (EVar "pathKey") (EVar "s")) (EVar "s"))))
(DFunDef false "pathText" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EIf (EApp (EVar "isProgramName") (EVar "s")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "Some") (ETuple (EApp (EVar "programKey") (EVar "s")) (EApp (EVar "programSpelling") (EVar "s")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "pathText" (PWild) (EVar "None"))
(DTypeSig false "underDir" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "underDir" ((PVar "dir") (PVar "stem") (PVar "xs")) (EMatch (EApp (EApp (EVar "dropListPrefix") (EVar "dir")) (EVar "xs")) (arm (PCon "Some" (PCons (PVar "next") (PVar "rest"))) () (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "stem")) (EVar "next")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EBinOp "::" (EVar "next") (EVar "rest")))))) (arm PWild () (EVar "False"))))
(DTypeSig false "dropListPrefix" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dropListPrefix" ((PList) (PVar "xs")) (EApp (EVar "Some") (EVar "xs")))
(DFunDef false "dropListPrefix" ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "==" (EVar "d") (EVar "x")) (EApp (EApp (EVar "dropListPrefix") (EVar "ds")) (EVar "xs")) (EVar "None")))
(DFunDef false "dropListPrefix" (PWild (PList)) (EVar "None"))
(DTypeSig false "pathJoin" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Param"))))
(DFunDef false "pathJoin" ((PVar "a") (PVar "b")) (EApp (EVar "PPath") (EApp (EApp (EApp (EApp (EVar "joinSpellings") (EVar "pathSpelling")) (EVar "pathKey")) (EVar "a")) (EVar "b"))))
(DTypeSig false "programJoin" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Param"))))
(DFunDef false "programJoin" ((PVar "a") (PVar "b")) (EApp (EVar "PProgram") (EApp (EApp (EApp (EApp (EVar "joinSpellings") (EVar "programSpelling")) (EVar "programKey")) (EVar "a")) (EVar "b"))))
(DTypeSig false "joinSpellings" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "PathKey")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "joinSpellings" ((PVar "spelling") (PVar "key") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "ca") (EApp (EVar "prefixConcrete") (EApp (EVar "spelling") (EVar "a")))) (DoLet false false (PVar "cb") (EApp (EVar "prefixConcrete") (EApp (EVar "spelling") (EVar "b")))) (DoLet false false (PVar "k") (EApp (EApp (EApp (EVar "commonPrefixLen") (EVar "ca")) (EVar "cb")) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "spelling") (EVar "a")) (EApp (EVar "spelling") (EVar "b"))) (EApp (EVar "Some") (EVar "a")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EVar "None") (EBlock (DoLet false false (PVar "joined") (EApp (EVar "spelling") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "k")) (EVar "ca")) (ELit (LString "*"))))) (DoLet false false (PVar "jk") (EApp (EVar "key") (EVar "joined"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "pathSub") (EApp (EVar "key") (EVar "a"))) (EVar "jk")) (EApp (EApp (EVar "pathSub") (EApp (EVar "key") (EVar "b"))) (EVar "jk"))) (EApp (EVar "Some") (EVar "joined")) (EVar "None")))))))))
(DTypeSig true "programSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "programSpelling" ((PVar "s")) (EIf (EApp (EVar "isProgramName") (EVar "s")) (EVar "s") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "spelled") (EApp (EVar "pathSpelling") (EVar "s"))) (DoExpr (EIf (EApp (EVar "isProgramName") (EVar "spelled")) (EBinOp "++" (ELit (LString "./")) (EVar "spelled")) (EVar "spelled")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "programKey" (TyFun (TyCon "String") (TyCon "PathKey")))
(DFunDef false "programKey" ((PVar "s")) (EIf (EBinOp "||" (EBinOp "==" (EVar "s") (ELit (LString "*"))) (EApp (EVar "not") (EApp (EVar "isProgramName") (EVar "s")))) (EApp (EVar "pathKey") (EVar "s")) (EIf (EApp (EVar "isPrefixPattern") (EVar "s")) (EApp (EApp (EApp (EVar "KPattern") (EVar "Search")) (EListLit)) (EApp (EVar "prefixConcrete") (EVar "s"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "KExact") (EVar "Search")) (EListLit (EVar "s"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isProgramName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isProgramName" ((PVar "s")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s"))) (ELit (LInt 1))))
(DTypeSig false "isFileParam" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "isFileParam" ((PCon "PPath" PWild)) (EVar "True"))
(DFunDef false "isFileParam" ((PCon "PProgram" PWild)) (EVar "True"))
(DFunDef false "isFileParam" (PWild) (EVar "False"))
(DTypeSig false "maximalPaths" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param"))))
(DFunDef false "maximalPaths" ((PVar "ps")) (EIf (EApp (EApp (EVar "allList") (EVar "isFileParam")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "pathSweep") (EApp (EApp (EVar "sortByKey") (EVar "pathEntryOrder")) (EApp (EApp (EMethodRef "map") (EVar "pathEntry")) (EVar "ps")))) (EListLit)) (EVar "None")) (EListLit)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EVar "keepMaximalPath") (EVar "p")) (EVar "acc")))) (EListLit)) (EVar "ps"))))
(DTypeSig false "keepMaximalPath" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "keepMaximalPath" ((PVar "p") (PVar "acc")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "q")) (EApp (EApp (EVar "pathCovers") (EVar "q")) (EVar "p")))) (EVar "acc")) (EVar "acc") (EBinOp "::" (EVar "p") (EApp (EApp (EVar "filterList") (ELam ((PVar "q")) (EApp (EVar "not") (EApp (EApp (EVar "pathCovers") (EVar "p")) (EVar "q"))))) (EVar "acc")))))
(DTypeSig false "pathCovers" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "pathCovers" ((PVar "q") (PVar "p")) (EBinOp "&&" (EApp (EApp (EVar "absorbs") (EVar "q")) (EVar "p")) (EBinOp "||" (EBinOp "==" (EApp (EVar "paramSpelling") (EVar "p")) (EApp (EVar "paramSpelling") (EVar "q"))) (EApp (EVar "not") (EApp (EApp (EVar "absorbs") (EVar "p")) (EVar "q"))))))
(DTypeSig true "joinsInAnyGrouping" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "Bool")))
(DFunDef false "joinsInAnyGrouping" ((PList)) (EVar "True"))
(DFunDef false "joinsInAnyGrouping" ((PCons (PVar "p") (PVar "ps"))) (EMatch (EVar "p") (arm (PCon "PUnit") () (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EMatch (EVar "q") (arm (PCon "PUnit") () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "ps"))) (arm (PCon "PPrefix" PWild) () (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EMatch (EVar "q") (arm (PCon "PPrefix" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "ps"))) (arm (PCon "PSet" PWild) () (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EMatch (EVar "q") (arm (PCon "PSet" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "ps"))) (arm (PCon "PPath" PWild) () (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EMatch (EVar "q") (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EBinOp "==" (EApp (EVar "paramSpelling") (EVar "q")) (EVar "s"))) (arm (PCon "PPath" (PCon "None")) () (EVar "True")) (arm PWild () (EVar "False"))))) (EBinOp "::" (EVar "p") (EVar "ps")))) (arm (PCon "PProgram" PWild) () (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EMatch (EVar "q") (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EBinOp "==" (EApp (EVar "paramSpelling") (EVar "q")) (EVar "s"))) (arm (PCon "PProgram" (PCon "None")) () (EVar "True")) (arm PWild () (EVar "False"))))) (EBinOp "::" (EVar "p") (EVar "ps")))) (arm (PCon "PProduct" PWild) () (EVar "False"))))
(DTypeSig false "paramSpelling" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "paramSpelling" ((PCon "PPrefix" (PCon "Some" (PVar "s")))) (EVar "s"))
(DFunDef false "paramSpelling" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EApp (EVar "pathSpelling") (EVar "s")))
(DFunDef false "paramSpelling" ((PCon "PProgram" (PCon "Some" (PVar "s")))) (EApp (EVar "programSpelling") (EVar "s")))
(DFunDef false "paramSpelling" (PWild) (ELit (LString "")))
(DData Private "PathEntry" () ((variant "PathEntry" (ConPos (TyCon "String") (TyCon "Bool") (TyCon "PathKey") (TyCon "String") (TyCon "Param")))) ())
(DTypeSig false "pathEntry" (TyFun (TyCon "Param") (TyCon "PathEntry")))
(DFunDef false "pathEntry" ((PAs "p" (PCon "PPath" (PCon "Some" (PVar "s"))))) (EApp (EApp (EVar "keyedEntry") (EApp (EVar "pathKey") (EVar "s"))) (EVar "p")))
(DFunDef false "pathEntry" ((PAs "p" (PCon "PProgram" (PCon "Some" (PVar "s"))))) (EApp (EApp (EVar "keyedEntry") (EApp (EVar "programKey") (EVar "s"))) (EVar "p")))
(DFunDef false "pathEntry" ((PVar "p")) (EApp (EApp (EApp (EApp (EApp (EVar "PathEntry") (ELit (LString ""))) (EVar "True")) (EVar "KAll")) (ELit (LString "*"))) (EVar "p")))
(DTypeSig false "keyedEntry" (TyFun (TyCon "PathKey") (TyFun (TyCon "Param") (TyCon "PathEntry"))))
(DFunDef false "keyedEntry" ((PVar "k") (PVar "p")) (EApp (EApp (EApp (EApp (EApp (EVar "PathEntry") (EApp (EVar "pathKeyText") (EVar "k"))) (EApp (EVar "keyCoversOthers") (EVar "k"))) (EVar "k")) (EApp (EVar "paramSpelling") (EVar "p"))) (EVar "p")))
(DTypeSig false "pathKeyText" (TyFun (TyCon "PathKey") (TyCon "String")))
(DFunDef false "pathKeyText" ((PCon "KAll")) (ELit (LString "")))
(DFunDef false "pathKeyText" ((PCon "KExact" (PVar "root") (PVar "xs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootTag") (EVar "root")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "componentsText") (EVar "xs")))) (ELit (LString "/"))))
(DFunDef false "pathKeyText" ((PCon "KPattern" (PVar "root") (PVar "dir") (PVar "stem"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootTag") (EVar "root")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "componentsText") (EVar "dir")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ""))))
(DFunDef false "pathKeyText" ((PCon "KPopped" (PVar "k"))) (EBinOp "++" (ELit (LString "x")) (EApp (EVar "pathKeyText") (EVar "k"))))
(DTypeSig false "rootTag" (TyFun (TyCon "Root") (TyCon "String")))
(DFunDef false "rootTag" ((PCon "Absolute")) (ELit (LString "a")))
(DFunDef false "rootTag" ((PCon "Working")) (ELit (LString "r")))
(DFunDef false "rootTag" ((PCon "Search")) (ELit (LString "n")))
(DTypeSig false "componentsText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "componentsText" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "/")) (EVar "$sec$s")))) (EVar "xs"))))
(DTypeSig false "keyCoversOthers" (TyFun (TyCon "PathKey") (TyCon "Bool")))
(DFunDef false "keyCoversOthers" ((PCon "KAll")) (EVar "True"))
(DFunDef false "keyCoversOthers" ((PCon "KPattern" PWild PWild PWild)) (EVar "True"))
(DFunDef false "keyCoversOthers" ((PCon "KPopped" (PVar "k"))) (EApp (EVar "keyCoversOthers") (EVar "k")))
(DFunDef false "keyCoversOthers" ((PCon "KExact" PWild PWild)) (EVar "False"))
(DTypeSig false "pathEntryOrder" (TyFun (TyCon "PathEntry") (TyFun (TyCon "PathEntry") (TyCon "Bool"))))
(DFunDef false "pathEntryOrder" ((PCon "PathEntry" (PVar "a") (PVar "ca") PWild (PVar "sa") PWild) (PCon "PathEntry" (PVar "b") (PVar "cb") PWild (PVar "sb") PWild)) (EMatch (EApp (EApp (EVar "stringCompare") (EVar "a")) (EVar "b")) (arm (PCon "Lt") () (EVar "True")) (arm (PCon "Gt") () (EVar "False")) (arm (PCon "Eq") () (EIf (EBinOp "==" (EVar "ca") (EVar "cb")) (EBinOp "/=" (EApp (EApp (EVar "stringCompare") (EVar "sa")) (EVar "sb")) (EVar "Gt")) (EVar "ca")))))
(DTypeSig false "pathSweep" (TyFun (TyApp (TyCon "List") (TyCon "PathEntry")) (TyFun (TyApp (TyCon "List") (TyCon "PathEntry")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyApp (TyCon "List") (TyCon "Param")))))))
(DFunDef false "pathSweep" ((PList) PWild PWild (PVar "kept")) (EVar "kept"))
(DFunDef false "pathSweep" ((PCons (PAs "e" (PCon "PathEntry" (PVar "t") (PVar "covers") PWild (PVar "sp") (PVar "p"))) (PVar "rest")) (PVar "open") (PVar "last") (PVar "kept")) (EBlock (DoLet false false (PVar "still") (EApp (EApp (EVar "dropOpenNotPrefix") (EVar "t")) (EVar "open"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "entryCovers") (EVar "e"))) (EVar "still")) (EBinOp "==" (EVar "last") (EApp (EVar "Some") (ETuple (EVar "t") (EVar "sp"))))) (EApp (EApp (EApp (EApp (EVar "pathSweep") (EVar "rest")) (EVar "still")) (EVar "last")) (EVar "kept")) (EIf (EVar "covers") (EApp (EApp (EApp (EApp (EVar "pathSweep") (EVar "rest")) (EBinOp "::" (EVar "e") (EVar "still"))) (EVar "last")) (EBinOp "::" (EVar "p") (EVar "kept"))) (EApp (EApp (EApp (EApp (EVar "pathSweep") (EVar "rest")) (EVar "still")) (EApp (EVar "Some") (ETuple (EVar "t") (EVar "sp")))) (EBinOp "::" (EVar "p") (EVar "kept"))))))))
(DTypeSig false "dropOpenNotPrefix" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathEntry")) (TyApp (TyCon "List") (TyCon "PathEntry")))))
(DFunDef false "dropOpenNotPrefix" (PWild (PList)) (EListLit))
(DFunDef false "dropOpenNotPrefix" ((PVar "t") (PCons (PAs "o" (PCon "PathEntry" (PVar "ot") PWild PWild PWild PWild)) (PVar "os"))) (EIf (EApp (EApp (EVar "startsWith") (EVar "ot")) (EVar "t")) (EBinOp "::" (EVar "o") (EVar "os")) (EApp (EApp (EVar "dropOpenNotPrefix") (EVar "t")) (EVar "os"))))
(DTypeSig false "entryCovers" (TyFun (TyCon "PathEntry") (TyFun (TyCon "PathEntry") (TyCon "Bool"))))
(DFunDef false "entryCovers" ((PCon "PathEntry" PWild PWild (PVar "k") (PVar "sp") PWild) (PCon "PathEntry" PWild PWild (PVar "qk") (PVar "qsp") PWild)) (EBinOp "&&" (EApp (EApp (EVar "pathSub") (EVar "k")) (EVar "qk")) (EBinOp "||" (EBinOp "==" (EVar "sp") (EVar "qsp")) (EApp (EVar "not") (EApp (EApp (EVar "pathSub") (EVar "qk")) (EVar "k"))))))
(DTypeSig true "pathClimbs" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "pathClimbs" ((PCon "PPath" (PCon "Some" (PVar "s")))) (EMatch (EApp (EVar "pathKey") (EVar "s")) (arm (PCon "KExact" (PCon "Working") (PCons (PLit (LString "..")) PWild)) () (EVar "True")) (arm (PCon "KPattern" (PCon "Working") (PCons (PLit (LString "..")) PWild) PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DFunDef false "pathClimbs" (PWild) (EVar "False"))
(DTypeSig true "retagParam" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Param"))))
(DFunDef false "retagParam" ((PCon "PPath" PWild) (PCon "PPrefix" (PCon "Some" (PVar "s")))) (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "retagParam" ((PCon "PProgram" PWild) (PCon "PPrefix" (PCon "Some" (PVar "s")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "s") (ELit (LString "*"))) (EApp (EVar "isProgramName") (EVar "s"))) (EApp (EVar "isPrefixPattern") (EVar "s"))) (EApp (EVar "PProgram") (EVar "None")) (EIf (EVar "otherwise") (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "retagParam" (PWild (PVar "p")) (EVar "p"))
