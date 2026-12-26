# META
source_lines=1086
stages=DESUGAR,MARK
# SOURCE
-- Scoped effect collection. A capture observes performed rows without solving
-- them; inference allowances and signature constraints belong to the checker.
import types.effect_rows.{EffRow(..), Effvar, collectRows}
import types.effect_domain.{
  Param(..), canonParam, productPrimaryLift, domainKey, orderKey
}
import types.effect_authority.{
  Authority(..), authJoin, authTop, authExtend, authExtendClosed,
  authWidenValue, authDomainTop, authInOrder, authIsTop, authRetag,
  authHoldSuffix, authAppendSeen, authUnspelled, authCoversSpelling,
  authAppendCovers, authRetagCovers, authExactTexts, authLostTexts
}
import types.repr.{Mono(..), normalize}
import frontend.ast.{
  Expr(..), Lit(..), Pat(..), Arm(..), Guard(..), LetBind(..), FunClause(..),
  DoStmt(..), Ty(..), TyConOrigin(..), patBoundNames, sameTyConHead,
  preludeQualified
}
import support.util.{
  listLen, reverseL, mapOption, filterList, splitOnChar, startsWith
}
import list.{take}
import map.{Map}
import map as IdMap

export
recordEffect : Ref (List EffRow) -> EffRow -> Unit
recordEffect _ (EffRow [] None) = ()
recordEffect ambient row = ambient := row :: !ambient

export
captureEffects : Ref (List EffRow) ->
  (List (Ref Effvar) -> Ref Effvar) ->
  (Unit -> a) ->
  (a, EffRow)
captureEffects ambient makeJoin body =
  let saved = !ambient
  ambient := []
  let result = body ()
  let performed = collectRows makeJoin (reverseL !ambient)
  ambient := saved
  (result, performed)

-- ── the abstraction α ──────────────────────────────────────────────────────
-- The authority a string-producing expression may denote, in the domain of
-- the label it flows to: a literal, or a concatenation of literals, is that
-- literal; any other prefix-domain concatenation is its left operand extended
-- by the suffix (`concatAuthority`); `if`/`match` join their
-- branches; a `let`-bound name reads its definition; a value whose checked
-- type is qualified reads the qualifier; an interpolated part reads as its
-- operand written directly (`displayHead`); anything else is the domain's top.
-- Over-approximation is the only sound direction, so an unknown shape is top.
export
alphaOf : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  Expr ->
  Mono ->
  Authority
alphaOf top env lets e ty =
  let outer = OuterLets {
    olLets = lets,
    olCount = listLen lets,
    olVarType = env.aeVarType,
    olAllLets = lets,
    olAllTypes = env.aeVarType,
    olRead = Ref IdMap.empty,
    olNested = Ref IdMap.empty,
  }
  match alphaSyntax top { env | aeOuter = outer } lets e
    Some shown => wholeAuthority top shown
    None => typeAuthority top ty

-- What the abstraction knows about the names an argument mentions.
public export data AlphaEnv = AlphaEnv {
  aeVarType : String -> Option Mono,  -- the checked type of the name's innermost binder outside the argument
  aeFieldType : Mono -> String -> Option Mono,  -- the type a field has in a value of a type
  aeDisplayIsPrelude : Bool,  -- whether `display`, where nothing inside the argument rebinds it, is the prelude method
  aeStringsOnly : Bool,  -- inside a `display` operand, where only a `String` keeps its qualifier
  aeOuter : OuterLets,  -- the scope the argument stands in, which `alphaOf` fills
}

-- The bindings an argument stands in, each read once however often the ones
-- after it mention it: [olRead] holds what a definition came to, by the count
-- of entries older than it and whether only a `String` counted.
-- [olNested] holds the same for a definition bound inside the argument or
-- inside another definition.  There the count names one definition only
-- along the scope being read, so its entries at and above a scope's length
-- are dropped when that scope grows (`inScope`) and set aside while a
-- definition is read in the scope it was bound in (`letAuthority`).
export data OuterLets = OuterLets {
  olLets : List (String, AlphaBinder),
  olCount : Int,
  olVarType : String -> Option Mono,
  -- The scope and the types the argument stands under, kept as they are while
  -- a definition is read in the part of the scope below it.
  olAllLets : List (String, AlphaBinder),
  olAllTypes : String -> Option Mono,
  olRead : Ref (Map Int (Option Shown)),
  olNested : Ref (Map Int (Option Shown)),
}

export
noOuterLets : OuterLets
noOuterLets = OuterLets {
  olLets = [],
  olCount = 0,
  olVarType = _ => None,
  olAllLets = [],
  olAllTypes = _ => None,
  olRead = Ref IdMap.empty,
  olNested = Ref IdMap.empty,
}

-- A binder in the abstraction's scope, innermost first: a let with its
-- right-hand side, a parameter or pattern the environment types (read
-- through the checked type), or a binder inside the argument itself, whose
-- value nothing can see (the domain's top).  [AArgument] is an [AParam] whose
-- value was passed as an argument or taken out of a container.
public export data AlphaBinder = ALet Expr | AParam | AOpaque

-- The qualifier a checked type carries, else the domain's top. A qualifier
-- of another domain (a Product of another schema, a Prefix read at a Set, a
-- path or a program name read at a label of another order) is no element of
-- this one, so it too is the top. A text qualifier is read at a path or a
-- program label in that label's order (`authRetag`): a literal written with no
-- label was admitted in both orders. The empty authority has no domain and is
-- an element of every one.
export
typeAuthority : Param -> Mono -> Authority
typeAuthority top ty = match normalize ty
  TQual _ q => qualifierIn top q
  _ => authTop top

qualifierIn : Param -> Authority -> Authority
qualifierIn top q = if inDomain top q then authRetag top q else authTop top

inDomain : Param -> Authority -> Bool
inDomain PUnit _ = True
inDomain top q = match authDomainTop q
  PUnit => True
  d =>
    domainKey d == domainKey top
      && (orderKey d == orderKey top || orderKey d == "")

alphaSyntax : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  Expr ->
  Option Shown
alphaSyntax top env lets (ELoc _ e) = alphaSyntax top env lets e
alphaSyntax top env lets (EDoOrigin _ e) = alphaSyntax top env lets e
alphaSyntax top env lets (EAnnot e ty) =
  underAnnotation top ty (alphaSyntax top env lets e)
alphaSyntax top env lets (EHeadAnnot e ty) =
  underAnnotation top ty (alphaSyntax top env lets e)
alphaSyntax top _ _ (ELit (LString s)) = Some (shownText top s)
alphaSyntax top env lets (e@(EBinOp op a b _))
  | op == "++" = match exactString env lets e
    Some s => Some (shownText top s)
    None =>
      if emptyString env lets a then
        alphaSyntax top env lets b
      else if emptyString env lets b then
        alphaSyntax top env lets a
      else
        concatAuthority top env lets a b
alphaSyntax _ _ _ (EBinOp _ _ _ _) = None
-- Bound: `lets` holds the `let` bindings enclosing one expression, one per source `let` on the path to it, so its length is that expression's `let` nesting depth.
-- lint-disable-next-line rule-list-as-set
alphaSyntax top env lets (EVar x) = varAuthority top env lets x
-- Bound: `lets` holds the `let` bindings enclosing one expression, one per source `let` on the path to it, so its length is that expression's `let` nesting depth.
-- lint-disable-next-line rule-list-as-set
alphaSyntax top env lets (ERef x _) = varAuthority top env lets x
-- Bound: `lets` holds the `let` bindings enclosing one expression, one per source `let` on the path to it, so its length is that expression's `let` nesting depth.
-- lint-disable-next-line rule-list-as-set
alphaSyntax top env lets (EVarAt x _) = varAuthority top env lets x
-- Bound: `lets` holds the `let` bindings enclosing one expression, one per source `let` on the path to it, so its length is that expression's `let` nesting depth.
-- lint-disable-next-line rule-list-as-set
alphaSyntax top env lets (EDictAt x _ _) = varAuthority top env lets x
alphaSyntax top env lets (EFieldAccess r f _) =
  typeShown top env (fieldType env lets r f)
alphaSyntax top env lets (ELet _ _ (PVar x _ _) e1 e2) =
  forgetNested env lets
  alphaSyntax top (untyped [x] env) ((x, ALet e1) :: lets) e2
alphaSyntax top env lets (ELet _ _ pat _ e2) =
  alphaUnder top env lets (patBoundNames pat) e2
alphaSyntax top env lets (ELetGroup binds body) =
  forgetNested env lets
  alphaSyntax
    top
    (untyped (flatMap letBindName binds) env)
    (collectBinds binds (shadowed (flatMap letBindName binds) lets))
    body
alphaSyntax top env lets (EBlock stmts) = blockAuthority top env lets stmts
alphaSyntax top env lets (EIf _ t f) =
  joinBranches [alphaSyntax top env lets t, alphaSyntax top env lets f]
alphaSyntax top env lets (EMatch scrut arms) =
  joinBranches (map (armAuthority top env lets scrut) arms)
alphaSyntax top env lets (EApp f x)
  | displayHead env lets f =
    alphaSyntax top { env | aeStringsOnly = True } lets x
alphaSyntax _ _ _ (ELit _ | ELam _ _ | EUnOp _ _ _ | EInfix _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ESection _ | EIndex _ _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EMethodAt _ _ _ | ENumLit _ _ _ | EWideLit _ _ _ _ | EApp _ _ | EBinOp _ _ _ _) =
  None

-- `display e` is `e` itself when `display` is the prelude method and `e` is a
-- `String`: the prelude's `Display String` is the identity. String
-- interpolation lowers each part to the prelude's, spelled through the
-- prelude alias. A written `display` that a local, top-level or imported
-- definition shadows denotes some other function, so under one it is top.
displayHead : AlphaEnv -> List (String, AlphaBinder) -> Expr -> Bool
displayHead env lets x0 = go x0
  where
    go (ELoc _ f) = go f
    go (EVar x) = preludeDisplay env lets x
    go (ERef x _) = preludeDisplay env lets x
    go (EMethodAt x _ _) = preludeDisplay env lets x
    go _ = False

preludeDisplay : AlphaEnv -> List (String, AlphaBinder) -> String -> Bool
preludeDisplay env lets x =
  x == preludeQualified "display"
    || x == "display" && env.aeDisplayIsPrelude && isNone (letInScope x lets)

-- A qualified value of a type other than `String` displays as a different
-- string, so it keeps no qualifier in a `display` operand.
qualifiedString : Mono -> Bool
qualifiedString ty = match normalize ty
  TQual inner _ => match normalize inner
    TCon n o => sameTyConHead n o "String" OriginBuiltin
    _ => False
  _ => False

-- A block is its last statement, read in the scope its statements build: a
-- `let` of a name reads its definition, as the `let` expression does; a
-- patterned let, a bind or an assignment introduces names whose values the
-- abstraction cannot see. A block ending in a statement that is not an
-- expression has no string value to abstract.
blockAuthority : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  List DoStmt ->
  Option Shown
blockAuthority top env lets0 xs0 = go lets0 xs0
  where
    go lets [DoExpr e] = inScope top (untyped (blockNames xs0) env) lets0 lets e
    go lets (s :: rest@(_ :: _)) = go (stmtScope s lets) rest
    go _ _ = None

blockNames : List DoStmt -> List String
blockNames = flatMap (s => map fst (stmtScope s []))

stmtScope : DoStmt -> List (String, AlphaBinder) -> List (String, AlphaBinder)
stmtScope (DoLet _ _ (PVar x _ _) e _) lets = (x, ALet e) :: lets
stmtScope (DoLet _ _ pat _ _) lets = shadowed (patBoundNames pat) lets
stmtScope (DoBind pat _) lets = shadowed (patBoundNames pat) lets
stmtScope (DoAssign x _) lets = shadowed [x] lets
stmtScope (DoExpr _) lets = lets

-- An arm that merely renames the scrutinee reads it; any other pattern, and a
-- binding guard, binds names whose values the abstraction cannot see, so they
-- shadow to the top.
armAuthority : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  Expr ->
  Arm ->
  Option Shown
armAuthority top env lets scrut (Arm (PVar x _ _) guards rhs) =
  inScope
    top
    (untyped [x] env)
    lets
    (shadowed (flatMap guardBoundNames guards) ((x, ALet scrut) :: lets))
    rhs
armAuthority top env lets _ (Arm pat guards rhs) =
  alphaUnder
    top
    env
    lets
    (flatMap guardBoundNames guards ++ patBoundNames pat)
    rhs

guardBoundNames : Guard -> List String
guardBoundNames (GBool _) = []
guardBoundNames (GBind pat _) = patBoundNames pat

-- The body of a binder whose names the abstraction cannot resolve: each name
-- enters the scope with no value, so it shadows every outer let and every
-- outer checked type of that name.
alphaUnder : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  List String ->
  Expr ->
  Option Shown
alphaUnder top env lets names body =
  inScope top env lets (shadowed names lets) body

-- [e] in [grown], the scope [lets] with entries added.
inScope : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  List (String, AlphaBinder) ->
  Expr ->
  Option Shown
inScope top env lets grown e =
  forgetNested env lets
  alphaSyntax top env grown e

-- The scope [lets] is about to grow: what was kept for the nested definitions
-- of another scope of its length is not the new one's.
forgetNested : AlphaEnv -> List (String, AlphaBinder) -> Unit
forgetNested env lets =
  let nested = env.aeOuter.olNested
  if IdMap.isEmpty !nested then
    ()
  else
    nested := keysBelow (2 * listLen lets) !nested

keysBelow : Int -> Map Int (Option Shown) -> Map Int (Option Shown)
keysBelow key memo = match IdMap.split key memo
  (below, _, _) => below

shadowed : List String ->
  List (String, AlphaBinder) ->
  List (String, AlphaBinder)
shadowed names lets = map (n => (n, AOpaque)) names ++ lets

letBindName : LetBind -> List String
letBindName (LetBind n _ _ _) = [n]

-- A domain element from a literal: a Prefix pattern, a singleton Set, or a
-- product's primary axis; an atomic label abstracts every value to its top.
literalAuthority : Param -> String -> Authority
literalAuthority (PPrefix _) s = AConst (canonParam (PPrefix (Some s)))
literalAuthority (PPath _) s = AConst (canonParam (PPath (Some s)))
literalAuthority (PProgram _) s = AConst (canonParam (PProgram (Some s)))
literalAuthority (PSet _) s = AConst (PSet (Some [s]))
literalAuthority (PProduct schema) s = AConst (productPrimaryLift schema s)
literalAuthority top _ = authTop top

prefixShaped : Param -> Bool
prefixShaped (PPrefix _ | PPath _ | PProgram _ | PProduct _) = True
prefixShaped (PUnit | PSet _) = False

-- What a value comes to: its authority, and the states the text it shows may
-- stop in (`Stops`).  The two are found together, so a text appended next is
-- judged on the elements the authority has then: an exact element takes the
-- text into itself, where its order reads it, and a pattern is held to it,
-- whatever made it a pattern (a part not seen, a branch whose pattern holds
-- another branch's element, a literal that is itself a pattern, a widening).
data Shown = Shown Authority Stops

shownText : Param -> String -> Shown
shownText top s = Shown (literalAuthority top s) (readText atEdge s).rdStops

-- A value read through its type: none of its text is seen.  A qualifier that
-- compares text states the value's own text, so a text appended next extends
-- it as written, unless reading it in this label's order puts one of its
-- elements under another's pattern (`authRetagCovers`).  A path's or a program's states a bound of normal forms,
-- which the value may be any spelling of (`boundStops`).
notSeen : Authority -> Authority -> Shown
notSeen written q =
  if orderKey (authDomainTop written) /= "" then
    Shown q boundStops
  else
    let reads = authRetag (authDomainTop q)
    let stops = fold eitherStops atEdge (absorbedStops reads written q)
    Shown q { stops |
      stBound = not (authIsTop q) && authRetagCovers (authDomainTop q) written,
    }

-- The authority of a whole value.  A `..` it stops on is a component, as one
-- at the edge of a written suffix is (`climbsBack`).
wholeAuthority : Param -> Shown -> Authority
wholeAuthority top (Shown q stops) =
  if prefixShaped top && stops.stDots then authHoldSuffix ".." q else q

-- In a prefix-shaped domain a justified constant left prefix bounds the
-- whole: a suffix the abstraction knows exactly is appended, and a part it
-- does not see extends the left operand to the pattern it begins
-- (`appendPart`).  A right operand that is not one exact text is applied by
-- what it shows (`seenParts`), so `"a/" ++ ("b/" ++ name)` is within
-- `"a/b/*"`.
-- A left operand that is an authority variable extends to its domain's top.
-- In the Set domain appending changes the member, so the result is top.
concatAuthority : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  Expr ->
  Expr ->
  Option Shown
concatAuthority top env lets a b
  | prefixShaped top =
    let (base, operands) = appendSpine env lets a [b]
    let parts = mergeParts (flatMap (seenParts env lets) operands)
    mapOption
      (shown => fold appendPart shown parts)
      (alphaSyntax top env lets base)
  | otherwise = None

-- One part of a right operand: a text, a part the checker does not see, or a
-- form it reads without taking apart (a branch, a `let`), by its table.
data Part = PartText String | PartUnseen | PartForm (List Reading)

-- [shown] with one more part.  A pattern does not keep a `..` component that
-- the part closes, nor does a program name's pattern keep a `/`: each goes to
-- its domain's top (`heldTo`).  An exact element takes a text as it is, and
-- becomes a pattern at a part not seen; one that a form takes further is
-- held to all the form shows, since where in the form it stopped being exact
-- is not known.
--
-- An exact element that stops on a lone `.` names a directory until a name is
-- added to it, so at a part that may add nothing or begin with a `/` it
-- extends as that directory (`authExtendClosed`).  A part not seen may do
-- either; a form is read with every text and form after it (`mergeParts`),
-- and may when that reading from the `.` is empty or ends the component.
-- An exact element is judged by its own text throughout: a text is added to
-- it as written, a part not seen closes the `..` it stops on
-- (`authExtendClosed`), and a form is read from where it stops (`exactStops`).
-- One that a pattern takes in (a branch's, the label's reading of a text
-- qualifier, an append's, the pattern a value of no one spelling begins) is
-- that pattern's value from then on, and where it stopped joins the stops
-- (`absorbedStops`).
--
-- A value read through a bound of normal forms has no spelling to extend.  A
-- text that begins with a `/` extends every spelling of it alike; any other
-- part extends what all of them begin (`authUnspelled`).
appendPart : Shown -> Part -> Shown
appendPart (shown@(Shown q from)) part =
  if not from.stBound then
    appendSpelled shown part
  else
    let stops = { from | stBound = False }
    match part
      PartText "" => shown
      PartText s if startsWith "/" s => appendSpelled (Shown q stops) part
      _ =>
        let begun = authUnspelled q
        let lost = absorbedStops (m => m) q begun
        appendSpelled (Shown begun (fold eitherStops stops lost)) part

appendSpelled : Shown -> Part -> Shown
appendSpelled (Shown q from) (PartText s) =
  let read = readText from s
  let held = heldTo read q
  let appended = authAppendSeen s held
  let lost = absorbedStops (authAppendSeen s) held appended
  Shown appended { fold eitherStops read.rdStops lost |
    stBound = authAppendCovers s held,
  }
appendSpelled (Shown q from) PartUnseen =
  Shown (authExtendClosed (heldTo (readUnseen from) q)) atEdge
appendSpelled (Shown q from) (PartForm table) =
  let read = readThrough (fold eitherStops from (exactStops q)) table
  let afterDot = entryAt 1 table
  let extended =
    if afterDot.rdCloses || afterDot.rdEmpty then
      authExtendClosed q
    else
      authExtend q
  Shown (heldTo read extended) read.rdStops

-- Where each exact element of [q] stops, by its own text.  `Stops` says
-- where the rest of a value may stop, and a value read through a text
-- qualifier is one whose exact elements it does not describe (`notSeen`).
exactStops : Authority -> List Stops
exactStops q = map textStops (authExactTexts q)

textStops : String -> Stops
textStops s = (readText atEdge s).rdStops

-- Where each exact element of [before], each operand read through [each],
-- stops when [after] no longer holds it (`authLostTexts`).  A pattern that
-- takes an exact element in holds its value from then on, so where that
-- value stops is the pattern's to say.
absorbedStops : (Authority -> Authority) -> Authority -> Authority -> List Stops
absorbedStops each before after =
  map textStops (authLostTexts endAlike each before after)

endAlike : String -> String -> Bool
endAlike s t = stopStates (textStops s) == stopStates (textStops t)

heldTo : Reading -> Authority -> Authority
heldTo read q =
  let dotted = if read.rdClimbed then authHoldSuffix ".." q else q
  if read.rdSlashed then authHoldSuffix "/" dotted else dotted

-- A right operand from left to right, through an append, an annotation, an
-- interpolated part and a name bound in the same body.  The names followed
-- are bounded in number; past the bound a name is a form.
seenParts : AlphaEnv -> List (String, AlphaBinder) -> Expr -> List Part
seenParts env lets0 e0 =
  let fuel = Ref 64
  mergeParts (go fuel lets0 e0)
  where
    go _ _ (ELit (LString s)) = [PartText s]
    go _ _ (ELit (LChar c)) = [PartText c]
    go fuel lets (ELoc _ e) = go fuel lets e
    go fuel lets (EDoOrigin _ e) = go fuel lets e
    go fuel lets (EAnnot e _) = go fuel lets e
    go fuel lets (EHeadAnnot e _) = go fuel lets e
    go fuel lets (EBinOp op a b _)
      | op == "++" = go fuel lets a ++ go fuel lets b
    go fuel lets (EApp f x)
      | displayHead env lets f = go fuel lets x
    go fuel lets (EVar x) = named fuel lets x
    go fuel lets (ERef x _) = named fuel lets x
    go fuel lets (EVarAt x _) = named fuel lets x
    go fuel lets (EDictAt x _ _) = named fuel lets x
    go _ lets (e@(ELet _ _ _ _ _ | ELetGroup _ _ | EBlock _ | EIf _ _ _ | EMatch _ _)) =
      [PartForm (seenTable env lets e)]
    -- Any other form is a part the checker does not see.
    go _ _ (ELit _ | ELam _ _ | EUnOp _ _ _ | EInfix _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ESection _ | EIndex _ _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EMethodAt _ _ _ | ENumLit _ _ _ | EWideLit _ _ _ _ | EApp _ _ | EBinOp _ _ _ _ | EFieldAccess _ _ _) =
      [PartUnseen]
    named fuel lets x = match letInScope x lets
      Some (ALet rhs, older) =>
        if fuel.value <= 0 then
          [PartForm (seenTable env older rhs)]
        else
          fuel := fuel.value - 1
          go fuel older rhs
      _ => [PartUnseen]

-- Adjacent texts are one text, and adjacent unseen parts one part.  A form
-- and the text or the form after it are one form, so a name the second adds
-- to a component the first may leave open is seen.
mergeParts : List Part -> List Part
mergeParts ((PartForm t) :: (PartText s) :: rest) =
  mergeParts (PartForm (thenTable t (textTable s)) :: rest)
mergeParts ((PartForm t) :: (PartForm u) :: rest) =
  mergeParts (PartForm (thenTable t u) :: rest)
mergeParts ((PartText "") :: rest) = mergeParts rest
mergeParts ((PartText s) :: (PartText t) :: rest) =
  mergeParts (PartText (s ++ t) :: rest)
mergeParts (PartUnseen :: PartUnseen :: rest) = mergeParts (PartUnseen :: rest)
mergeParts (PartUnseen :: (PartText "") :: rest) =
  mergeParts (PartUnseen :: rest)
mergeParts (part :: rest) = part :: mergeParts rest
mergeParts [] = []

-- ── the text a value shows ────────────────────────────────
-- A text is read one component at a time, a `/` ending each.  A state says
-- what the component being read holds so far: nothing (0), `.` (1), `..` (2)
-- or other text (3).  The edge of a seen text beside a part not seen is a
-- component's edge, as it is for a written suffix (`climbsBack`), so a part
-- not seen closes a `..` before it and leaves the next text at an edge; a
-- lone `.` beside one is not half a `..`.
--
-- `stBound` is set for a value no text of which is seen, read through a bound
-- of normal forms: its spelling is any the bound admits.
data Stops = Stops {
  stEdge : Bool,
  stDot : Bool,
  stDots : Bool,
  stName : Bool,
  stBound : Bool,
}

stopsIn : Int -> Stops
stopsIn k = Stops {
  stEdge = k == 0,
  stDot = k == 1,
  stDots = k == twoDots,
  stName = k == 3,
  stBound = False,
}

eitherStops : Stops -> Stops -> Stops
eitherStops a b = Stops {
  stEdge = a.stEdge || b.stEdge,
  stDot = a.stDot || b.stDot,
  stDots = a.stDots || b.stDots,
  stName = a.stName || b.stName,
  stBound = a.stBound || b.stBound,
}

stopStates : Stops -> List Int
stopStates stops =
  map
    fst
    (filterList snd [
      (0, stops.stEdge),
      (1, stops.stDot),
      (twoDots, stops.stDots),
      (3, stops.stName),
    ])

twoDots : Int
twoDots = 2

-- What reading a text from one state gives: the states it may stop in,
-- whether a `..` component was closed on the way, whether a `/` was read,
-- whether the text may be empty, and whether it may end the component it
-- starts in before adding to it, by a `/` or by a part not seen.
data Reading = Reading {
  rdStops : Stops,
  rdClimbed : Bool,
  rdSlashed : Bool,
  rdEmpty : Bool,
  rdCloses : Bool,
}

eitherReading : Reading -> Reading -> Reading
eitherReading a b = Reading {
  rdStops = eitherStops a.rdStops b.rdStops,
  rdClimbed = a.rdClimbed || b.rdClimbed,
  rdSlashed = a.rdSlashed || b.rdSlashed,
  rdEmpty = a.rdEmpty || b.rdEmpty,
  rdCloses = a.rdCloses || b.rdCloses,
}

noReading : Reading
noReading = Reading {
  rdStops = Stops {
    stEdge = False,
    stDot = False,
    stDots = False,
    stName = False,
    stBound = False,
  },
  rdClimbed = False,
  rdSlashed = False,
  rdEmpty = False,
  rdCloses = False,
}

-- A table holds the reading from each state, by the state's number.
tableOf : (Int -> Reading) -> List Reading
tableOf f = map f [0, 1, twoDots, 3]

entryAt : Int -> List Reading -> Reading
entryAt _ [] = noReading
entryAt 0 (x :: _) = x
entryAt n (_ :: rest) = entryAt (n - 1) rest

-- [table] read from each state of [from].
readThrough : Stops -> List Reading -> Reading
readThrough from table =
  fold eitherReading noReading (map (k => entryAt k table) (stopStates from))

atEdge : Stops
atEdge = stopsIn 0

-- Where a value read through a bound of normal forms may stop: at an edge
-- (`"a/"`), on a `.` (`"a/."`) or in a name.  One that stops on a `..` either
-- pops, and is within no bound but its own spelling, or is a parent directory
-- (`".."` within `"../*"`), which a text extends only after a `/`
-- (`unspelledParam`).
boundStops : Stops
boundStops = Stops {
  stEdge = True,
  stDot = True,
  stDots = False,
  stName = True,
  stBound = True,
}

-- A component that may hold what [from] says, after the text [c], which has
-- no `/`, is added to it.
stepStops : Stops -> String -> Stops
stepStops from "" = from
stepStops from c =
  let dot = from.stEdge && c == "."
  let dots = from.stEdge && c == ".." || from.stDot && c == "."
  Stops {
    stEdge = False,
    stDot = dot,
    stDots = dots,
    stName =
      from.stName
        || from.stDots
        || from.stDot && c /= "."
        || from.stEdge && not (c == "." || c == ".."),
    stBound = False,
  }

-- A literal text read from the states [from]: each `/` ends a component, and
-- closes a `..` one.
readText : Stops -> String -> Reading
readText from s = match splitOnChar '/' s
  first :: next :: rest =>
    let (stop, climbed) =
      fold
        (acc c => match acc
          (prev, sofar) => (stepStops atEdge c, sofar || prev.stDots))
        (stepStops atEdge next, (stepStops from first).stDots)
        rest
    Reading {
      rdStops = stop,
      rdClimbed = climbed,
      rdSlashed = True,
      rdEmpty = False,
      rdCloses = first == "",
    }
  [only] => { noReading | rdStops = stepStops from only, rdEmpty = only == "" }
  [] => { noReading | rdStops = from, rdEmpty = True }

textTable : String -> List Reading
textTable s = tableOf (k => readText (stopsIn k) s)

-- A part the checker does not see: it closes a `..` before it, and what
-- follows it starts a component.
readUnseen : Stops -> Reading
readUnseen from = { noReading |
  rdStops = atEdge,
  rdClimbed = from.stDots,
  rdEmpty = True,
  rdCloses = True,
}

unseenTable : List Reading
unseenTable = tableOf (k => readUnseen (stopsIn k))

-- A form past the bound of the reading: it may show anything.
spentTable : List Reading
spentTable = tableOf (_ => Reading {
  rdStops = atEdge,
  rdClimbed = True,
  rdSlashed = True,
  rdEmpty = True,
  rdCloses = True,
})

thenTable : List Reading -> List Reading -> List Reading
thenTable first second = tableOf
  (k =>
    let before = entryAt k first
    let after = readThrough before.rdStops second
    -- An empty first text leaves the second to start in the same state.
    let same = entryAt k second
    { after |
      rdClimbed = before.rdClimbed || after.rdClimbed,
      rdSlashed = before.rdSlashed || after.rdSlashed,
      rdEmpty = before.rdEmpty && same.rdEmpty,
      rdCloses = before.rdCloses || before.rdEmpty && same.rdCloses,
    })

-- One of several texts.
oneOfTable : List (List Reading) -> List Reading
oneOfTable [] = unseenTable
oneOfTable branches =
  tableOf (k => fold eitherReading noReading (map (entryAt k) branches))

-- The table of the form [e0], through the forms `alphaSyntax` reads a value
-- through.  A definition is read once: [memo] holds a table by the count of
-- scope entries older than its definition, which names one entry only along
-- the scope being walked, so the entries at and above a scope's length are
-- dropped when the scope grows, and set aside while a definition is read in
-- the scope it was bound in.  The walk is bounded; past the bound a form may
-- show anything (`spentTable`), and a table the bound cut short is not kept.
seenTable : AlphaEnv -> List (String, AlphaBinder) -> Expr -> List Reading
seenTable env lets0 e0 =
  let fuel = Ref 20000
  let memo = Ref IdMap.empty
  go fuel memo lets0 e0
  where
    go fuel memo lets e =
      if fuel.value <= 0 then
        spentTable
      else
        fuel := fuel.value - 1
        walk fuel memo lets e
    walk _ _ _ (ELit (LString s)) = textTable s
    walk _ _ _ (ELit (LChar c)) = textTable c
    walk fuel memo lets (ELoc _ e) = go fuel memo lets e
    walk fuel memo lets (EDoOrigin _ e) = go fuel memo lets e
    walk fuel memo lets (EAnnot e _) = go fuel memo lets e
    walk fuel memo lets (EHeadAnnot e _) = go fuel memo lets e
    walk fuel memo lets (EBinOp op a b _)
      | op == "++" = thenTable (go fuel memo lets a) (go fuel memo lets b)
    walk fuel memo lets (EApp f x)
      | displayHead env lets f = go fuel memo lets x
    walk fuel memo lets (EVar x) = definition fuel memo lets x
    walk fuel memo lets (ERef x _) = definition fuel memo lets x
    walk fuel memo lets (EVarAt x _) = definition fuel memo lets x
    walk fuel memo lets (EDictAt x _ _) = definition fuel memo lets x
    walk fuel memo lets (EIf _ t f) =
      oneOfTable [go fuel memo lets t, go fuel memo lets f]
    walk fuel memo lets (EMatch scrut arms) =
      oneOfTable (map (arm fuel memo lets scrut) arms)
    walk fuel memo lets (ELet _ _ (PVar x _ _) e1 e2) =
      under fuel memo lets ((x, ALet e1) :: lets) e2
    walk fuel memo lets (ELet _ _ pat _ e2) =
      under fuel memo lets (shadowed (patBoundNames pat) lets) e2
    walk fuel memo lets (ELetGroup binds body) =
      under
        fuel
        memo
        lets
        (collectBinds binds (shadowed (flatMap letBindName binds) lets))
        body
    walk fuel memo lets (EBlock stmts) = block fuel memo lets lets stmts
    -- Any other form is a part the checker does not see.
    -- lint-disable-next-line rule-walker-wildcard
    walk _ _ _ _ = unseenTable
    -- [e] in [grown], the scope [lets] with entries added.
    under fuel memo lets grown e =
      memo := entriesBelow (listLen lets) memo.value
      go fuel memo grown e
    definition fuel memo lets x = match letInScope x lets
      Some (ALet rhs, older) =>
        let position = listLen older
        match IdMap.get position memo.value
          Some known => known
          None =>
            let aside = memo.value
            memo := entriesBelow position aside
            let table = go fuel memo older rhs
            let found = IdMap.union (entriesBelow position memo.value) aside
            memo :=
              if fuel.value > 0 then
                IdMap.insert position table found
              else
                found
            table
      _ => unseenTable
    arm fuel memo lets scrut (Arm (PVar x _ _) guards rhs) =
      under
        fuel
        memo
        lets
        (shadowed (flatMap guardBoundNames guards) ((x, ALet scrut) :: lets))
        rhs
    arm fuel memo lets _ (Arm pat guards rhs) =
      under
        fuel
        memo
        lets
        (shadowed (flatMap guardBoundNames guards ++ patBoundNames pat) lets)
        rhs
    block fuel memo lets grown [DoExpr e] = under fuel memo lets grown e
    block fuel memo lets grown (s :: rest@(_ :: _)) =
      block fuel memo lets (stmtScope s grown) rest
    block _ _ _ _ _ = unseenTable

entriesBelow : Int -> Map Int (List Reading) -> Map Int (List Reading)
entriesBelow position memo = match IdMap.split position memo
  (below, _, _) => below

-- The leftmost operand of a run of appends, and the operands appended to it
-- in order: `(x ++ "/.") ++ "./b"` is `x` with `"/."` and `"./b"`, which are
-- then one text (`mergeParts`).  What is appended is judged as the whole the
-- program appends, so a `..` closed across two literals is seen, and a `"."`
-- between two parts the checker cannot see is not one.  An operand that is
-- the empty string is skipped, as `alphaSyntax` skips it.
appendSpine : AlphaEnv ->
  List (String, AlphaBinder) ->
  Expr ->
  List Expr ->
  (Expr, List Expr)
appendSpine env lets e0 rest0 = go e0 rest0
  where
    go (ELoc _ e) rest = go e rest
    go (EBinOp op a b _) rest
      | op == "++" =
        if emptyString env lets a then
          go b rest
        else if emptyString env lets b then
          go a rest
        else
          go a (b :: rest)
    go e rest = (e, rest)

-- The string an expression denotes exactly: a literal, a concatenation of
-- two such, or an interpolated part whose operand is one.
exactString : AlphaEnv -> List (String, AlphaBinder) -> Expr -> Option String
exactString env lets x0 = go x0
  where
    go (ELoc _ e) = go e
    go (EDoOrigin _ e) = go e
    go (EAnnot e _) = go e
    go (EHeadAnnot e _) = go e
    go (ELit (LString s)) = Some s
    go (EBinOp op a b _)
      | op == "++" = match (go a, go b)
        (Some x, Some y) => Some (x ++ y)
        _ => None
    go (EApp f x)
      | displayHead env lets f = go x
    go (ELit _ | EVar _ | ELam _ _ | ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EUnOp _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ENumLit _ _ _ | EWideLit _ _ _ _ | EApp _ _ | EBinOp _ _ _ _) =
      None

-- An annotated expression has its declared type, and its own reading is
-- within the qualifier that type states, in the qualifier's order.  Read at a
-- label of another order the expression can be the whole domain where the
-- written bound is not (a value of a text-indexed type at a path label: its
-- variable stands for the whole domain there, `authInOrder`), so a reading
-- that is the whole domain is left to the checked type.
underAnnotation : Param -> Ty -> Option Shown -> Option Shown
underAnnotation top (TyQual _ _ _) (Some (Shown q _))
  | authIsTop (authInOrder top q) = None
underAnnotation _ _ shown = shown

-- An operand that is exactly the empty string: appending it on either side
-- leaves the other operand's value, and so its authority, unchanged. String
-- interpolation lowers `"\{e}"` to `"" ++ display e ++ ""`.
emptyString : AlphaEnv -> List (String, AlphaBinder) -> Expr -> Bool
emptyString env lets e = match exactString env lets e
  Some s => s == ""
  None => False

-- A name reads its same-body `let` definition first, then its checked type,
-- which says more than an opaque definition does.
varAuthority : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  String ->
  Option Shown
varAuthority top env lets x = match letInScope x lets
  Some (ALet rhs, older) => match letAuthority top env lets x rhs older
    Some q => Some q
    None => scopedAuthority top env lets x
  Some (AOpaque, _) => None
  Some (AParam, _) => scopedAuthority top env lets x
  None => typedAuthority top env x

-- What the definition [rhs] of [x] comes to, in the scope [older] it was bound in.
-- One outside the argument is the same definition wherever the argument
-- mentions it, so what the argument binds itself does not enter into it.
letAuthority : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  String ->
  Expr ->
  List (String, AlphaBinder) ->
  Option Shown
letAuthority top env lets x rhs older =
  let outer = env.aeOuter
  let position = listLen older
  let key = 2 * position + (if env.aeStringsOnly then 1 else 0)
  if position >= outer.olCount then match IdMap.get key !outer.olNested
    Some known => known
    None =>
      let aside = !outer.olNested
      outer.olNested := keysBelow (2 * position) aside
      let q =
        alphaSyntax top (untyped (map fst (boundSince x lets)) env) older rhs
      let below = keysBelow (2 * position) !outer.olNested
      outer.olNested := IdMap.insert key q (IdMap.union below aside)
      q
  else match IdMap.get key !outer.olRead
    Some known => known
    None =>
      let since = map fst (take (outer.olCount - position) outer.olLets)
      let inner = untyped since { env | aeVarType = outer.olVarType }
      -- What [rhs] binds itself stands above [older], at the counts the
      -- entries after this one have: only entries older than this one are
      -- read from [olRead] while it is read, and what it binds is kept in
      -- [olNested] for that reading alone.
      let aside = !outer.olNested
      outer.olNested := IdMap.empty
      let q =
        alphaSyntax
          top
          { inner |
            aeOuter = { outer |
              olLets = older,
              olCount = position,
              olVarType = inner.aeVarType,
            },
          }
          older
          rhs
      outer.olNested := aside
      outer.olRead := IdMap.insert key q !outer.olRead
      q

-- [env] knows a name by the type of its innermost binder outside the argument.
-- It is not the type of a name the argument binds again, nor, in a definition,
-- of one bound again after that definition.
untyped : List String -> AlphaEnv -> AlphaEnv
untyped names env = { env |
  aeVarType = x => if any (== x) names then None else env.aeVarType x,
}

-- The type of the field [f] of [receiver], a name or a field of one.
fieldType : AlphaEnv ->
  List (String, AlphaBinder) ->
  Expr ->
  String ->
  Option Mono
fieldType env lets receiver f = do
  ty <- receiverType env lets receiver
  env.aeFieldType ty f

receiverType : AlphaEnv -> List (String, AlphaBinder) -> Expr -> Option Mono
receiverType env lets = go
  where
    go (ELoc _ e) = go e
    go (EVar x | ERef x _ | EVarAt x _ | EDictAt x _ _) = nameType env lets x
    go (EFieldAccess r f _) = fieldType env lets r f
    -- Any other receiver has no type here, and the field is then the domain's top.
    go _ = None

nameType : AlphaEnv -> List (String, AlphaBinder) -> String -> Option Mono
nameType env lets x = match (env.aeVarType x, letInScope x lets)
  (_, Some (AOpaque, _)) => None
  (None, Some (ALet rhs, older)) =>
    match receiverType (untyped (map fst (boundSince x lets)) env) older rhs
      Some ty => Some ty
      None => scopeType env lets x
  (None, Some (AParam, _)) => scopeType env lets x
  (ty, _) => ty

-- The checked type of [x] as the scope [lets] binds it.  [env] hides the type
-- of a name the reading has bound again.  Where [lets] resolves [x] to the
-- binder that is its innermost where the argument stands, that binder's type
-- is the name's, whatever the reading bound over it on the way.
scopeType : AlphaEnv -> List (String, AlphaBinder) -> String -> Option Mono
scopeType env lets x = match env.aeVarType x
  Some ty => Some ty
  None =>
    let outer = env.aeOuter
    match (entryDepth x lets, entryDepth x outer.olAllLets)
      (Some here, Some there) if here == there && here < outer.olCount =>
        outer.olAllTypes x
      _ => None

-- How many entries of [lets] are older than the one that binds [x].
entryDepth : String -> List (String, AlphaBinder) -> Option Int
entryDepth x lets = mapOption (found => listLen (snd found)) (letInScope x lets)

-- The entries of [lets] from the innermost through the one that binds [x].
boundSince : String -> List (String, AlphaBinder) -> List (String, AlphaBinder)
boundSince _ [] = []
boundSince x (entry :: rest)
  | fst entry == x = [entry]
  | otherwise = entry :: boundSince x rest

-- The authority the type of [x] states, as the scope [lets] binds it.
scopedAuthority : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  String ->
  Option Shown
scopedAuthority top env lets x = typeShown top env (scopeType env lets x)

typedAuthority : Param -> AlphaEnv -> String -> Option Shown
typedAuthority top env x = typeShown top env (env.aeVarType x)

-- The authority a checked type states, where it states one.
typeShown : Param -> AlphaEnv -> Option Mono -> Option Shown
typeShown top env known = do
  ty <- known
  match normalize ty
    TQual _ q if qualifierKept env ty => Some (notSeen q (qualifierIn top q))
    _ => None

qualifierKept : AlphaEnv -> Mono -> Bool
qualifierKept env ty = not env.aeStringsOnly || qualifiedString ty

-- A let's right-hand side is read in the scope it was bound in: the entries
-- older than it, never a later rebinding of a name it mentions.
letInScope : String ->
  List (String, AlphaBinder) ->
  Option (AlphaBinder, List (String, AlphaBinder))
letInScope _ [] = None
letInScope x ((n, e) :: rest) =
  if n == x then Some (e, rest) else letInScope x rest

-- Every branch must be known for the join to say more than the top. The
-- join is a value's, so past the cap it is widened (`authWidenValue`).  A
-- join that covers a branch's exact element with a pattern has lost that
-- element's spelling, and is read from then on as a value with none.
joinBranches : List (Option Shown) -> Option Shown
joinBranches [] = None
joinBranches [q] = q
joinBranches (q :: rest) = match (q, joinBranches rest)
  (Some (Shown a stopsA), Some (Shown b stopsB)) =>
    let joined = authWidenValue (authJoin a b)
    let lost =
      absorbedStops (m => m) a joined ++ absorbedStops (m => m) b joined
    let stops = fold eitherStops (eitherStops stopsA stopsB) lost
    let covered = authCoversSpelling a joined || authCoversSpelling b joined
    Some (Shown joined { stops | stBound = stops.stBound || covered })
  _ => None

collectBinds : List LetBind ->
  List (String, AlphaBinder) ->
  List (String, AlphaBinder)
collectBinds [] acc = acc
collectBinds ((LetBind n clauses _ _) :: rest) acc = match clauses
  [FunClause [] rhs] => collectBinds rest ((n, ALet rhs) :: acc)
  _ => collectBinds rest acc
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" false) (mem "collectRows" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "canonParam" false) (mem "productPrimaryLift" false) (mem "domainKey" false) (mem "orderKey" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authJoin" false) (mem "authTop" false) (mem "authExtend" false) (mem "authExtendClosed" false) (mem "authWidenValue" false) (mem "authDomainTop" false) (mem "authInOrder" false) (mem "authIsTop" false) (mem "authRetag" false) (mem "authHoldSuffix" false) (mem "authAppendSeen" false) (mem "authUnspelled" false) (mem "authCoversSpelling" false) (mem "authAppendCovers" false) (mem "authRetagCovers" false) (mem "authExactTexts" false) (mem "authLostTexts" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "Lit" true) (mem "Pat" true) (mem "Arm" true) (mem "Guard" true) (mem "LetBind" true) (mem "FunClause" true) (mem "DoStmt" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "patBoundNames" false) (mem "sameTyConHead" false) (mem "preludeQualified" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false) (mem "mapOption" false) (mem "filterList" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "recordEffect" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordEffect" (PWild (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "recordEffect" ((PVar "ambient") (PVar "row")) (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EBinOp "::" (EVar "row") (EUnOp "!" (EVar "ambient")))))
(DTypeSig true "captureEffects" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyTuple (TyVar "a") (TyCon "EffRow"))))))
(DFunDef false "captureEffects" ((PVar "ambient") (PVar "makeJoin") (PVar "body")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EListLit))) (DoLet false false (PVar "result") (EApp (EVar "body") (ELit LUnit))) (DoLet false false (PVar "performed") (EApp (EApp (EVar "collectRows") (EVar "makeJoin")) (EApp (EVar "reverseL") (EUnOp "!" (EVar "ambient"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EVar "saved"))) (DoExpr (ETuple (EVar "result") (EVar "performed")))))
(DTypeSig true "alphaOf" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Authority")))))))
(DFunDef false "alphaOf" ((PVar "top") (PVar "env") (PVar "lets") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "outer") (ERecordCreate "OuterLets" ((fa "olLets" (EVar "lets")) (fa "olCount" (EApp (EVar "listLen") (EVar "lets"))) (fa "olVarType" (EFieldAccess (EVar "env") "aeVarType")) (fa "olAllLets" (EVar "lets")) (fa "olAllTypes" (EFieldAccess (EVar "env") "aeVarType")) (fa "olRead" (EApp (EVar "Ref") (EVar "IdMap.empty"))) (fa "olNested" (EApp (EVar "Ref") (EVar "IdMap.empty")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (ERecordUpdate (EVar "env") ((fa "aeOuter" (EVar "outer"))))) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "shown")) () (EApp (EApp (EVar "wholeAuthority") (EVar "top")) (EVar "shown"))) (arm (PCon "None") () (EApp (EApp (EVar "typeAuthority") (EVar "top")) (EVar "ty")))))))
(DData Public "AlphaEnv" () ((variant "AlphaEnv" (ConNamed (field "aeVarType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (field "aeFieldType" (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))) (field "aeDisplayIsPrelude" (TyCon "Bool")) (field "aeStringsOnly" (TyCon "Bool")) (field "aeOuter" (TyCon "OuterLets"))))) ())
(DData Abstract "OuterLets" () ((variant "OuterLets" (ConNamed (field "olLets" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))) (field "olCount" (TyCon "Int")) (field "olVarType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (field "olAllLets" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))) (field "olAllTypes" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (field "olRead" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Shown"))))) (field "olNested" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Shown")))))))) ())
(DTypeSig true "noOuterLets" (TyCon "OuterLets"))
(DFunDef false "noOuterLets" () (ERecordCreate "OuterLets" ((fa "olLets" (EListLit)) (fa "olCount" (ELit (LInt 0))) (fa "olVarType" (ELam (PWild) (EVar "None"))) (fa "olAllLets" (EListLit)) (fa "olAllTypes" (ELam (PWild) (EVar "None"))) (fa "olRead" (EApp (EVar "Ref") (EVar "IdMap.empty"))) (fa "olNested" (EApp (EVar "Ref") (EVar "IdMap.empty"))))))
(DData Public "AlphaBinder" () ((variant "ALet" (ConPos (TyCon "Expr"))) (variant "AParam" (ConPos)) (variant "AOpaque" (ConPos))) ())
(DTypeSig true "typeAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "Mono") (TyCon "Authority"))))
(DFunDef false "typeAuthority" ((PVar "top") (PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" PWild (PVar "q")) () (EApp (EApp (EVar "qualifierIn") (EVar "top")) (EVar "q"))) (arm PWild () (EApp (EVar "authTop") (EVar "top")))))
(DTypeSig false "qualifierIn" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "qualifierIn" ((PVar "top") (PVar "q")) (EIf (EApp (EApp (EVar "inDomain") (EVar "top")) (EVar "q")) (EApp (EApp (EVar "authRetag") (EVar "top")) (EVar "q")) (EApp (EVar "authTop") (EVar "top"))))
(DTypeSig false "inDomain" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "inDomain" ((PCon "PUnit") PWild) (EVar "True"))
(DFunDef false "inDomain" ((PVar "top") (PVar "q")) (EMatch (EApp (EVar "authDomainTop") (EVar "q")) (arm (PCon "PUnit") () (EVar "True")) (arm (PVar "d") () (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EVar "d")) (EApp (EVar "domainKey") (EVar "top"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "orderKey") (EVar "d")) (EApp (EVar "orderKey") (EVar "top"))) (EBinOp "==" (EApp (EVar "orderKey") (EVar "d")) (ELit (LString ""))))))))
(DTypeSig false "alphaSyntax" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Shown")))))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "underAnnotation") (EVar "top")) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "underAnnotation") (EVar "top")) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e"))))
(DFunDef false "alphaSyntax" ((PVar "top") PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EApp (EApp (EVar "shownText") (EVar "top")) (EVar "s"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PAs "e" (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EApp (EApp (EVar "shownText") (EVar "top")) (EVar "s")))) (arm (PCon "None") () (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "b")) (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "b")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "concatAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "a")) (EVar "b")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "alphaSyntax" (PWild PWild PWild (PCon "EBinOp" PWild PWild PWild PWild)) (EVar "None"))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EFieldAccess" (PVar "r") (PVar "f") PWild)) (EApp (EApp (EApp (EVar "typeShown") (EVar "top")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "fieldType") (EVar "env")) (EVar "lets")) (EVar "r")) (EVar "f"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e1") (PVar "e2"))) (EBlock (DoExpr (EApp (EApp (EVar "forgetNested") (EVar "env")) (EVar "lets"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EListLit (EVar "x"))) (EVar "env"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e1"))) (EVar "lets"))) (EVar "e2")))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELet" PWild PWild (PVar "pat") PWild (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "alphaUnder") (EVar "top")) (EVar "env")) (EVar "lets")) (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "e2")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "forgetNested") (EVar "env")) (EVar "lets"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EApp (EVar "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "env"))) (EApp (EApp (EVar "collectBinds") (EVar "binds")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EVar "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "lets")))) (EVar "body")))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "blockAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "stmts")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EIf" PWild (PVar "t") (PVar "f"))) (EApp (EVar "joinBranches") (EListLit (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "t")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "f")))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EVar "joinBranches") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "armAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "scrut"))) (EVar "arms"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (ERecordUpdate (EVar "env") ((fa "aeStringsOnly" (EVar "True"))))) (EVar "lets")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "alphaSyntax" (PWild PWild PWild (POr (PCon "ELit" PWild) (PCon "ELam" PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild))) (EVar "None"))
(DTypeSig false "displayHead" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "displayHead" ((PVar "env") (PVar "lets") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "f"))) (EApp (EVar "go") (EVar "f"))) (clause ((PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EVar "preludeDisplay") (EVar "env")) (EVar "lets")) (EVar "x"))) (clause ((PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "preludeDisplay") (EVar "env")) (EVar "lets")) (EVar "x"))) (clause ((PCon "EMethodAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "preludeDisplay") (EVar "env")) (EVar "lets")) (EVar "x"))) (clause (PWild) (EVar "False")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "preludeDisplay" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "preludeDisplay" ((PVar "env") (PVar "lets") (PVar "x")) (EBinOp "||" (EBinOp "==" (EVar "x") (EApp (EVar "preludeQualified") (ELit (LString "display")))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "x") (ELit (LString "display"))) (EFieldAccess (EVar "env") "aeDisplayIsPrelude")) (EApp (EVar "isNone") (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets"))))))
(DTypeSig false "qualifiedString" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "qualifiedString" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" (PVar "inner") PWild) () (EMatch (EApp (EVar "normalize") (EVar "inner")) (arm (PCon "TCon" (PVar "n") (PVar "o")) () (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "n")) (EVar "o")) (ELit (LString "String"))) (EVar "OriginBuiltin"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "blockAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Option") (TyCon "Shown")))))))
(DFunDef false "blockAuthority" ((PVar "top") (PVar "env") (PVar "lets0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "lets") (PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EApp (EApp (EApp (EVar "inScope") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EVar "blockNames") (EVar "xs0"))) (EVar "env"))) (EVar "lets0")) (EVar "lets")) (EVar "e"))) (clause ((PVar "lets") (PCons (PVar "s") (PAs "rest" (PCons PWild PWild)))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "stmtScope") (EVar "s")) (EVar "lets"))) (EVar "rest"))) (clause (PWild PWild) (EVar "None")))) (EApp (EApp (EVar "go") (EVar "lets0")) (EVar "xs0"))))
(DTypeSig false "blockNames" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "blockNames" () (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "stmtScope") (EVar "s")) (EListLit))))))
(DTypeSig false "stmtScope" (TyFun (TyCon "DoStmt") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "stmtScope" ((PCon "DoLet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e") PWild) (PVar "lets")) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoLet" PWild PWild (PVar "pat") PWild PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoBind" (PVar "pat") PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoAssign" (PVar "x") PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EListLit (EVar "x"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoExpr" PWild) (PVar "lets")) (EVar "lets"))
(DTypeSig false "armAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Arm") (TyApp (TyCon "Option") (TyCon "Shown"))))))))
(DFunDef false "armAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "scrut") (PCon "Arm" (PCon "PVar" (PVar "x") PWild PWild) (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "inScope") (EVar "top")) (EApp (EApp (EVar "untyped") (EListLit (EVar "x"))) (EVar "env"))) (EVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EVar "flatMap") (EVar "guardBoundNames")) (EVar "guards"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "scrut"))) (EVar "lets")))) (EVar "rhs")))
(DFunDef false "armAuthority" ((PVar "top") (PVar "env") (PVar "lets") PWild (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "alphaUnder") (EVar "top")) (EVar "env")) (EVar "lets")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "guardBoundNames")) (EVar "guards")) (EApp (EVar "patBoundNames") (EVar "pat")))) (EVar "rhs")))
(DTypeSig false "guardBoundNames" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardBoundNames" ((PCon "GBool" PWild)) (EListLit))
(DFunDef false "guardBoundNames" ((PCon "GBind" (PVar "pat") PWild)) (EApp (EVar "patBoundNames") (EVar "pat")))
(DTypeSig false "alphaUnder" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Shown"))))))))
(DFunDef false "alphaUnder" ((PVar "top") (PVar "env") (PVar "lets") (PVar "names") (PVar "body")) (EApp (EApp (EApp (EApp (EApp (EVar "inScope") (EVar "top")) (EVar "env")) (EVar "lets")) (EApp (EApp (EVar "shadowed") (EVar "names")) (EVar "lets"))) (EVar "body")))
(DTypeSig false "inScope" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Shown"))))))))
(DFunDef false "inScope" ((PVar "top") (PVar "env") (PVar "lets") (PVar "grown") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "forgetNested") (EVar "env")) (EVar "lets"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "grown")) (EVar "e")))))
(DTypeSig false "forgetNested" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyCon "Unit"))))
(DFunDef false "forgetNested" ((PVar "env") (PVar "lets")) (EBlock (DoLet false false (PVar "nested") (EFieldAccess (EFieldAccess (EVar "env") "aeOuter") "olNested")) (DoExpr (EIf (EApp (EVar "IdMap.isEmpty") (EUnOp "!" (EVar "nested"))) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EVar "nested")) (EApp (EApp (EVar "keysBelow") (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "listLen") (EVar "lets")))) (EUnOp "!" (EVar "nested"))))))))
(DTypeSig false "keysBelow" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Shown"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Shown"))))))
(DFunDef false "keysBelow" ((PVar "key") (PVar "memo")) (EMatch (EApp (EApp (EVar "IdMap.split") (EVar "key")) (EVar "memo")) (arm (PTuple (PVar "below") PWild PWild) () (EVar "below"))))
(DTypeSig false "shadowed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "shadowed" ((PVar "names") (PVar "lets")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "AOpaque")))) (EVar "names")) (EVar "lets")))
(DTypeSig false "letBindName" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "letBindName" ((PCon "LetBind" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DTypeSig false "literalAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyCon "Authority"))))
(DFunDef false "literalAuthority" ((PCon "PPrefix" PWild) (PVar "s")) (EApp (EVar "AConst") (EApp (EVar "canonParam") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s"))))))
(DFunDef false "literalAuthority" ((PCon "PPath" PWild) (PVar "s")) (EApp (EVar "AConst") (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s"))))))
(DFunDef false "literalAuthority" ((PCon "PProgram" PWild) (PVar "s")) (EApp (EVar "AConst") (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s"))))))
(DFunDef false "literalAuthority" ((PCon "PSet" PWild) (PVar "s")) (EApp (EVar "AConst") (EApp (EVar "PSet") (EApp (EVar "Some") (EListLit (EVar "s"))))))
(DFunDef false "literalAuthority" ((PCon "PProduct" (PVar "schema")) (PVar "s")) (EApp (EVar "AConst") (EApp (EApp (EVar "productPrimaryLift") (EVar "schema")) (EVar "s"))))
(DFunDef false "literalAuthority" ((PVar "top") PWild) (EApp (EVar "authTop") (EVar "top")))
(DTypeSig false "prefixShaped" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "prefixShaped" ((POr (PCon "PPrefix" PWild) (PCon "PPath" PWild) (PCon "PProgram" PWild) (PCon "PProduct" PWild))) (EVar "True"))
(DFunDef false "prefixShaped" ((POr (PCon "PUnit") (PCon "PSet" PWild))) (EVar "False"))
(DData Private "Shown" () ((variant "Shown" (ConPos (TyCon "Authority") (TyCon "Stops")))) ())
(DTypeSig false "shownText" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyCon "Shown"))))
(DFunDef false "shownText" ((PVar "top") (PVar "s")) (EApp (EApp (EVar "Shown") (EApp (EApp (EVar "literalAuthority") (EVar "top")) (EVar "s"))) (EFieldAccess (EApp (EApp (EVar "readText") (EVar "atEdge")) (EVar "s")) "rdStops")))
(DTypeSig false "notSeen" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Shown"))))
(DFunDef false "notSeen" ((PVar "written") (PVar "q")) (EIf (EBinOp "/=" (EApp (EVar "orderKey") (EApp (EVar "authDomainTop") (EVar "written"))) (ELit (LString ""))) (EApp (EApp (EVar "Shown") (EVar "q")) (EVar "boundStops")) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "authRetag") (EApp (EVar "authDomainTop") (EVar "q")))) (DoLet false false (PVar "stops") (EApp (EApp (EApp (EVar "fold") (EVar "eitherStops")) (EVar "atEdge")) (EApp (EApp (EApp (EVar "absorbedStops") (EVar "reads")) (EVar "written")) (EVar "q")))) (DoExpr (EApp (EApp (EVar "Shown") (EVar "q")) (ERecordUpdate (EVar "stops") ((fa "stBound" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authIsTop") (EVar "q"))) (EApp (EApp (EVar "authRetagCovers") (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "written")))))))))))
(DTypeSig false "wholeAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "Shown") (TyCon "Authority"))))
(DFunDef false "wholeAuthority" ((PVar "top") (PCon "Shown" (PVar "q") (PVar "stops"))) (EIf (EBinOp "&&" (EApp (EVar "prefixShaped") (EVar "top")) (EFieldAccess (EVar "stops") "stDots")) (EApp (EApp (EVar "authHoldSuffix") (ELit (LString ".."))) (EVar "q")) (EVar "q")))
(DTypeSig false "concatAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Shown"))))))))
(DFunDef false "concatAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "a") (PVar "b")) (EIf (EApp (EVar "prefixShaped") (EVar "top")) (EBlock (DoLet false false (PTuple (PVar "base") (PVar "operands")) (EApp (EApp (EApp (EApp (EVar "appendSpine") (EVar "env")) (EVar "lets")) (EVar "a")) (EListLit (EVar "b")))) (DoLet false false (PVar "parts") (EApp (EVar "mergeParts") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "seenParts") (EVar "env")) (EVar "lets"))) (EVar "operands")))) (DoExpr (EApp (EApp (EVar "mapOption") (ELam ((PVar "shown")) (EApp (EApp (EApp (EVar "fold") (EVar "appendPart")) (EVar "shown")) (EVar "parts")))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "base"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "Part" () ((variant "PartText" (ConPos (TyCon "String"))) (variant "PartUnseen" (ConPos)) (variant "PartForm" (ConPos (TyApp (TyCon "List") (TyCon "Reading"))))) ())
(DTypeSig false "appendPart" (TyFun (TyCon "Shown") (TyFun (TyCon "Part") (TyCon "Shown"))))
(DFunDef false "appendPart" ((PAs "shown" (PCon "Shown" (PVar "q") (PVar "from"))) (PVar "part")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "from") "stBound")) (EApp (EApp (EVar "appendSpelled") (EVar "shown")) (EVar "part")) (EBlock (DoLet false false (PVar "stops") (ERecordUpdate (EVar "from") ((fa "stBound" (EVar "False"))))) (DoExpr (EMatch (EVar "part") (arm (PCon "PartText" (PLit (LString ""))) () (EVar "shown")) (arm (PCon "PartText" (PVar "s")) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "s")))) (EApp (EApp (EVar "appendSpelled") (EApp (EApp (EVar "Shown") (EVar "q")) (EVar "stops"))) (EVar "part"))) (arm PWild () (EBlock (DoLet false false (PVar "begun") (EApp (EVar "authUnspelled") (EVar "q"))) (DoLet false false (PVar "lost") (EApp (EApp (EApp (EVar "absorbedStops") (ELam ((PVar "m")) (EVar "m"))) (EVar "q")) (EVar "begun"))) (DoExpr (EApp (EApp (EVar "appendSpelled") (EApp (EApp (EVar "Shown") (EVar "begun")) (EApp (EApp (EApp (EVar "fold") (EVar "eitherStops")) (EVar "stops")) (EVar "lost")))) (EVar "part"))))))))))
(DTypeSig false "appendSpelled" (TyFun (TyCon "Shown") (TyFun (TyCon "Part") (TyCon "Shown"))))
(DFunDef false "appendSpelled" ((PCon "Shown" (PVar "q") (PVar "from")) (PCon "PartText" (PVar "s"))) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "readText") (EVar "from")) (EVar "s"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "heldTo") (EVar "read")) (EVar "q"))) (DoLet false false (PVar "appended") (EApp (EApp (EVar "authAppendSeen") (EVar "s")) (EVar "held"))) (DoLet false false (PVar "lost") (EApp (EApp (EApp (EVar "absorbedStops") (EApp (EVar "authAppendSeen") (EVar "s"))) (EVar "held")) (EVar "appended"))) (DoExpr (EApp (EApp (EVar "Shown") (EVar "appended")) (ERecordUpdate (EApp (EApp (EApp (EVar "fold") (EVar "eitherStops")) (EFieldAccess (EVar "read") "rdStops")) (EVar "lost")) ((fa "stBound" (EApp (EApp (EVar "authAppendCovers") (EVar "s")) (EVar "held")))))))))
(DFunDef false "appendSpelled" ((PCon "Shown" (PVar "q") (PVar "from")) (PCon "PartUnseen")) (EApp (EApp (EVar "Shown") (EApp (EVar "authExtendClosed") (EApp (EApp (EVar "heldTo") (EApp (EVar "readUnseen") (EVar "from"))) (EVar "q")))) (EVar "atEdge")))
(DFunDef false "appendSpelled" ((PCon "Shown" (PVar "q") (PVar "from")) (PCon "PartForm" (PVar "table"))) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "readThrough") (EApp (EApp (EApp (EVar "fold") (EVar "eitherStops")) (EVar "from")) (EApp (EVar "exactStops") (EVar "q")))) (EVar "table"))) (DoLet false false (PVar "afterDot") (EApp (EApp (EVar "entryAt") (ELit (LInt 1))) (EVar "table"))) (DoLet false false (PVar "extended") (EIf (EBinOp "||" (EFieldAccess (EVar "afterDot") "rdCloses") (EFieldAccess (EVar "afterDot") "rdEmpty")) (EApp (EVar "authExtendClosed") (EVar "q")) (EApp (EVar "authExtend") (EVar "q")))) (DoExpr (EApp (EApp (EVar "Shown") (EApp (EApp (EVar "heldTo") (EVar "read")) (EVar "extended"))) (EFieldAccess (EVar "read") "rdStops")))))
(DTypeSig false "exactStops" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Stops"))))
(DFunDef false "exactStops" ((PVar "q")) (EApp (EApp (EVar "map") (EVar "textStops")) (EApp (EVar "authExactTexts") (EVar "q"))))
(DTypeSig false "textStops" (TyFun (TyCon "String") (TyCon "Stops")))
(DFunDef false "textStops" ((PVar "s")) (EFieldAccess (EApp (EApp (EVar "readText") (EVar "atEdge")) (EVar "s")) "rdStops"))
(DTypeSig false "absorbedStops" (TyFun (TyFun (TyCon "Authority") (TyCon "Authority")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Stops"))))))
(DFunDef false "absorbedStops" ((PVar "each") (PVar "before") (PVar "after")) (EApp (EApp (EVar "map") (EVar "textStops")) (EApp (EApp (EApp (EApp (EVar "authLostTexts") (EVar "endAlike")) (EVar "each")) (EVar "before")) (EVar "after"))))
(DTypeSig false "endAlike" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endAlike" ((PVar "s") (PVar "t")) (EBinOp "==" (EApp (EVar "stopStates") (EApp (EVar "textStops") (EVar "s"))) (EApp (EVar "stopStates") (EApp (EVar "textStops") (EVar "t")))))
(DTypeSig false "heldTo" (TyFun (TyCon "Reading") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "heldTo" ((PVar "read") (PVar "q")) (EBlock (DoLet false false (PVar "dotted") (EIf (EFieldAccess (EVar "read") "rdClimbed") (EApp (EApp (EVar "authHoldSuffix") (ELit (LString ".."))) (EVar "q")) (EVar "q"))) (DoExpr (EIf (EFieldAccess (EVar "read") "rdSlashed") (EApp (EApp (EVar "authHoldSuffix") (ELit (LString "/"))) (EVar "dotted")) (EVar "dotted")))))
(DTypeSig false "seenParts" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Part"))))))
(DFunDef false "seenParts" ((PVar "env") (PVar "lets0") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EListLit (EApp (EVar "PartText") (EVar "s")))) (clause (PWild PWild (PCon "ELit" (PCon "LChar" (PVar "c")))) (EListLit (EApp (EVar "PartText") (EVar "c")))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EBinOp "++" (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause (PWild (PVar "lets") (PAs "e" (POr (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "EBlock" PWild) (PCon "EIf" PWild PWild PWild) (PCon "EMatch" PWild PWild)))) (EListLit (EApp (EVar "PartForm") (EApp (EApp (EApp (EVar "seenTable") (EVar "env")) (EVar "lets")) (EVar "e"))))) (clause (PWild PWild (POr (PCon "ELit" PWild) (PCon "ELam" PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild))) (EListLit (EVar "PartUnseen")))) (lgb "named" (clause ((PVar "fuel") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EIf (EBinOp "<=" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 0))) (EListLit (EApp (EVar "PartForm") (EApp (EApp (EApp (EVar "seenTable") (EVar "env")) (EVar "older")) (EVar "rhs")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fuel")) (EBinOp "-" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "older")) (EVar "rhs")))))) (arm PWild () (EListLit (EVar "PartUnseen"))))))) (EBlock (DoLet false false (PVar "fuel") (EApp (EVar "Ref") (ELit (LInt 64)))) (DoExpr (EApp (EVar "mergeParts") (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets0")) (EVar "e0")))))))
(DTypeSig false "mergeParts" (TyFun (TyApp (TyCon "List") (TyCon "Part")) (TyApp (TyCon "List") (TyCon "Part"))))
(DFunDef false "mergeParts" ((PCons (PCon "PartForm" (PVar "t")) (PCons (PCon "PartText" (PVar "s")) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EApp (EVar "PartForm") (EApp (EApp (EVar "thenTable") (EVar "t")) (EApp (EVar "textTable") (EVar "s")))) (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "PartForm" (PVar "t")) (PCons (PCon "PartForm" (PVar "u")) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EApp (EVar "PartForm") (EApp (EApp (EVar "thenTable") (EVar "t")) (EVar "u"))) (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "PartText" (PLit (LString ""))) (PVar "rest"))) (EApp (EVar "mergeParts") (EVar "rest")))
(DFunDef false "mergeParts" ((PCons (PCon "PartText" (PVar "s")) (PCons (PCon "PartText" (PVar "t")) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EApp (EVar "PartText") (EBinOp "++" (EVar "s") (EVar "t"))) (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "PartUnseen") (PCons (PCon "PartUnseen") (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EVar "PartUnseen") (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "PartUnseen") (PCons (PCon "PartText" (PLit (LString ""))) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EVar "PartUnseen") (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PVar "part") (PVar "rest"))) (EBinOp "::" (EVar "part") (EApp (EVar "mergeParts") (EVar "rest"))))
(DFunDef false "mergeParts" ((PList)) (EListLit))
(DData Private "Stops" () ((variant "Stops" (ConNamed (field "stEdge" (TyCon "Bool")) (field "stDot" (TyCon "Bool")) (field "stDots" (TyCon "Bool")) (field "stName" (TyCon "Bool")) (field "stBound" (TyCon "Bool"))))) ())
(DTypeSig false "stopsIn" (TyFun (TyCon "Int") (TyCon "Stops")))
(DFunDef false "stopsIn" ((PVar "k")) (ERecordCreate "Stops" ((fa "stEdge" (EBinOp "==" (EVar "k") (ELit (LInt 0)))) (fa "stDot" (EBinOp "==" (EVar "k") (ELit (LInt 1)))) (fa "stDots" (EBinOp "==" (EVar "k") (EVar "twoDots"))) (fa "stName" (EBinOp "==" (EVar "k") (ELit (LInt 3)))) (fa "stBound" (EVar "False")))))
(DTypeSig false "eitherStops" (TyFun (TyCon "Stops") (TyFun (TyCon "Stops") (TyCon "Stops"))))
(DFunDef false "eitherStops" ((PVar "a") (PVar "b")) (ERecordCreate "Stops" ((fa "stEdge" (EBinOp "||" (EFieldAccess (EVar "a") "stEdge") (EFieldAccess (EVar "b") "stEdge"))) (fa "stDot" (EBinOp "||" (EFieldAccess (EVar "a") "stDot") (EFieldAccess (EVar "b") "stDot"))) (fa "stDots" (EBinOp "||" (EFieldAccess (EVar "a") "stDots") (EFieldAccess (EVar "b") "stDots"))) (fa "stName" (EBinOp "||" (EFieldAccess (EVar "a") "stName") (EFieldAccess (EVar "b") "stName"))) (fa "stBound" (EBinOp "||" (EFieldAccess (EVar "a") "stBound") (EFieldAccess (EVar "b") "stBound"))))))
(DTypeSig false "stopStates" (TyFun (TyCon "Stops") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "stopStates" ((PVar "stops")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (EVar "snd")) (EListLit (ETuple (ELit (LInt 0)) (EFieldAccess (EVar "stops") "stEdge")) (ETuple (ELit (LInt 1)) (EFieldAccess (EVar "stops") "stDot")) (ETuple (EVar "twoDots") (EFieldAccess (EVar "stops") "stDots")) (ETuple (ELit (LInt 3)) (EFieldAccess (EVar "stops") "stName"))))))
(DTypeSig false "twoDots" (TyCon "Int"))
(DFunDef false "twoDots" () (ELit (LInt 2)))
(DData Private "Reading" () ((variant "Reading" (ConNamed (field "rdStops" (TyCon "Stops")) (field "rdClimbed" (TyCon "Bool")) (field "rdSlashed" (TyCon "Bool")) (field "rdEmpty" (TyCon "Bool")) (field "rdCloses" (TyCon "Bool"))))) ())
(DTypeSig false "eitherReading" (TyFun (TyCon "Reading") (TyFun (TyCon "Reading") (TyCon "Reading"))))
(DFunDef false "eitherReading" ((PVar "a") (PVar "b")) (ERecordCreate "Reading" ((fa "rdStops" (EApp (EApp (EVar "eitherStops") (EFieldAccess (EVar "a") "rdStops")) (EFieldAccess (EVar "b") "rdStops"))) (fa "rdClimbed" (EBinOp "||" (EFieldAccess (EVar "a") "rdClimbed") (EFieldAccess (EVar "b") "rdClimbed"))) (fa "rdSlashed" (EBinOp "||" (EFieldAccess (EVar "a") "rdSlashed") (EFieldAccess (EVar "b") "rdSlashed"))) (fa "rdEmpty" (EBinOp "||" (EFieldAccess (EVar "a") "rdEmpty") (EFieldAccess (EVar "b") "rdEmpty"))) (fa "rdCloses" (EBinOp "||" (EFieldAccess (EVar "a") "rdCloses") (EFieldAccess (EVar "b") "rdCloses"))))))
(DTypeSig false "noReading" (TyCon "Reading"))
(DFunDef false "noReading" () (ERecordCreate "Reading" ((fa "rdStops" (ERecordCreate "Stops" ((fa "stEdge" (EVar "False")) (fa "stDot" (EVar "False")) (fa "stDots" (EVar "False")) (fa "stName" (EVar "False")) (fa "stBound" (EVar "False"))))) (fa "rdClimbed" (EVar "False")) (fa "rdSlashed" (EVar "False")) (fa "rdEmpty" (EVar "False")) (fa "rdCloses" (EVar "False")))))
(DTypeSig false "tableOf" (TyFun (TyFun (TyCon "Int") (TyCon "Reading")) (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "tableOf" ((PVar "f")) (EApp (EApp (EVar "map") (EVar "f")) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (EVar "twoDots") (ELit (LInt 3)))))
(DTypeSig false "entryAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyCon "Reading"))))
(DFunDef false "entryAt" (PWild (PList)) (EVar "noReading"))
(DFunDef false "entryAt" ((PLit (LInt 0)) (PCons (PVar "x") PWild)) (EVar "x"))
(DFunDef false "entryAt" ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "entryAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig false "readThrough" (TyFun (TyCon "Stops") (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyCon "Reading"))))
(DFunDef false "readThrough" ((PVar "from") (PVar "table")) (EApp (EApp (EApp (EVar "fold") (EVar "eitherReading")) (EVar "noReading")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "entryAt") (EVar "k")) (EVar "table")))) (EApp (EVar "stopStates") (EVar "from")))))
(DTypeSig false "atEdge" (TyCon "Stops"))
(DFunDef false "atEdge" () (EApp (EVar "stopsIn") (ELit (LInt 0))))
(DTypeSig false "boundStops" (TyCon "Stops"))
(DFunDef false "boundStops" () (ERecordCreate "Stops" ((fa "stEdge" (EVar "True")) (fa "stDot" (EVar "True")) (fa "stDots" (EVar "False")) (fa "stName" (EVar "True")) (fa "stBound" (EVar "True")))))
(DTypeSig false "stepStops" (TyFun (TyCon "Stops") (TyFun (TyCon "String") (TyCon "Stops"))))
(DFunDef false "stepStops" ((PVar "from") (PLit (LString ""))) (EVar "from"))
(DFunDef false "stepStops" ((PVar "from") (PVar "c")) (EBlock (DoLet false false (PVar "dot") (EBinOp "&&" (EFieldAccess (EVar "from") "stEdge") (EBinOp "==" (EVar "c") (ELit (LString "."))))) (DoLet false false (PVar "dots") (EBinOp "||" (EBinOp "&&" (EFieldAccess (EVar "from") "stEdge") (EBinOp "==" (EVar "c") (ELit (LString "..")))) (EBinOp "&&" (EFieldAccess (EVar "from") "stDot") (EBinOp "==" (EVar "c") (ELit (LString ".")))))) (DoExpr (ERecordCreate "Stops" ((fa "stEdge" (EVar "False")) (fa "stDot" (EVar "dot")) (fa "stDots" (EVar "dots")) (fa "stName" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "from") "stName") (EFieldAccess (EVar "from") "stDots")) (EBinOp "&&" (EFieldAccess (EVar "from") "stDot") (EBinOp "/=" (EVar "c") (ELit (LString "."))))) (EBinOp "&&" (EFieldAccess (EVar "from") "stEdge") (EApp (EVar "not") (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "."))) (EBinOp "==" (EVar "c") (ELit (LString "..")))))))) (fa "stBound" (EVar "False")))))))
(DTypeSig false "readText" (TyFun (TyCon "Stops") (TyFun (TyCon "String") (TyCon "Reading"))))
(DFunDef false "readText" ((PVar "from") (PVar "s")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s")) (arm (PCons (PVar "first") (PCons (PVar "next") (PVar "rest"))) () (EBlock (DoLet false false (PTuple (PVar "stop") (PVar "climbed")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EMatch (EVar "acc") (arm (PTuple (PVar "prev") (PVar "sofar")) () (ETuple (EApp (EApp (EVar "stepStops") (EVar "atEdge")) (EVar "c")) (EBinOp "||" (EVar "sofar") (EFieldAccess (EVar "prev") "stDots"))))))) (ETuple (EApp (EApp (EVar "stepStops") (EVar "atEdge")) (EVar "next")) (EFieldAccess (EApp (EApp (EVar "stepStops") (EVar "from")) (EVar "first")) "stDots"))) (EVar "rest"))) (DoExpr (ERecordCreate "Reading" ((fa "rdStops" (EVar "stop")) (fa "rdClimbed" (EVar "climbed")) (fa "rdSlashed" (EVar "True")) (fa "rdEmpty" (EVar "False")) (fa "rdCloses" (EBinOp "==" (EVar "first") (ELit (LString ""))))))))) (arm (PList (PVar "only")) () (ERecordUpdate (EVar "noReading") ((fa "rdStops" (EApp (EApp (EVar "stepStops") (EVar "from")) (EVar "only"))) (fa "rdEmpty" (EBinOp "==" (EVar "only") (ELit (LString ""))))))) (arm (PList) () (ERecordUpdate (EVar "noReading") ((fa "rdStops" (EVar "from")) (fa "rdEmpty" (EVar "True")))))))
(DTypeSig false "textTable" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "textTable" ((PVar "s")) (EApp (EVar "tableOf") (ELam ((PVar "k")) (EApp (EApp (EVar "readText") (EApp (EVar "stopsIn") (EVar "k"))) (EVar "s")))))
(DTypeSig false "readUnseen" (TyFun (TyCon "Stops") (TyCon "Reading")))
(DFunDef false "readUnseen" ((PVar "from")) (ERecordUpdate (EVar "noReading") ((fa "rdStops" (EVar "atEdge")) (fa "rdClimbed" (EFieldAccess (EVar "from") "stDots")) (fa "rdEmpty" (EVar "True")) (fa "rdCloses" (EVar "True")))))
(DTypeSig false "unseenTable" (TyApp (TyCon "List") (TyCon "Reading")))
(DFunDef false "unseenTable" () (EApp (EVar "tableOf") (ELam ((PVar "k")) (EApp (EVar "readUnseen") (EApp (EVar "stopsIn") (EVar "k"))))))
(DTypeSig false "spentTable" (TyApp (TyCon "List") (TyCon "Reading")))
(DFunDef false "spentTable" () (EApp (EVar "tableOf") (ELam (PWild) (ERecordCreate "Reading" ((fa "rdStops" (EVar "atEdge")) (fa "rdClimbed" (EVar "True")) (fa "rdSlashed" (EVar "True")) (fa "rdEmpty" (EVar "True")) (fa "rdCloses" (EVar "True")))))))
(DTypeSig false "thenTable" (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyApp (TyCon "List") (TyCon "Reading")))))
(DFunDef false "thenTable" ((PVar "first") (PVar "second")) (EApp (EVar "tableOf") (ELam ((PVar "k")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "entryAt") (EVar "k")) (EVar "first"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "readThrough") (EFieldAccess (EVar "before") "rdStops")) (EVar "second"))) (DoLet false false (PVar "same") (EApp (EApp (EVar "entryAt") (EVar "k")) (EVar "second"))) (DoExpr (ERecordUpdate (EVar "after") ((fa "rdClimbed" (EBinOp "||" (EFieldAccess (EVar "before") "rdClimbed") (EFieldAccess (EVar "after") "rdClimbed"))) (fa "rdSlashed" (EBinOp "||" (EFieldAccess (EVar "before") "rdSlashed") (EFieldAccess (EVar "after") "rdSlashed"))) (fa "rdEmpty" (EBinOp "&&" (EFieldAccess (EVar "before") "rdEmpty") (EFieldAccess (EVar "same") "rdEmpty"))) (fa "rdCloses" (EBinOp "||" (EFieldAccess (EVar "before") "rdCloses") (EBinOp "&&" (EFieldAccess (EVar "before") "rdEmpty") (EFieldAccess (EVar "same") "rdCloses")))))))))))
(DTypeSig false "oneOfTable" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Reading"))) (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "oneOfTable" ((PList)) (EVar "unseenTable"))
(DFunDef false "oneOfTable" ((PVar "branches")) (EApp (EVar "tableOf") (ELam ((PVar "k")) (EApp (EApp (EApp (EVar "fold") (EVar "eitherReading")) (EVar "noReading")) (EApp (EApp (EVar "map") (EApp (EVar "entryAt") (EVar "k"))) (EVar "branches"))))))
(DTypeSig false "seenTable" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Reading"))))))
(DFunDef false "seenTable" ((PVar "env") (PVar "lets0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "e")) (EIf (EBinOp "<=" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 0))) (EVar "spentTable") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fuel")) (EBinOp "-" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "e"))))))) (lgb "walk" (clause (PWild PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "textTable") (EVar "s"))) (clause (PWild PWild PWild (PCon "ELit" (PCon "LChar" (PVar "c")))) (EApp (EVar "textTable") (EVar "c"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EApp (EVar "thenTable") (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "a"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "definition") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "definition") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "definition") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "definition") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EIf" PWild (PVar "t") (PVar "f"))) (EApp (EVar "oneOfTable") (EListLit (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "t")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "f"))))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EVar "oneOfTable") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "arm") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "scrut"))) (EVar "arms")))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "ELet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e1"))) (EVar "lets"))) (EVar "e2"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "ELet" PWild PWild (PVar "pat") PWild (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets"))) (EVar "e2"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EApp (EApp (EVar "collectBinds") (EVar "binds")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EVar "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "lets")))) (EVar "body"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EApp (EVar "block") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "lets")) (EVar "stmts"))) (clause (PWild PWild PWild PWild) (EVar "unseenTable"))) (lgb "under" (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "grown") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "memo")) (EApp (EApp (EVar "entriesBelow") (EApp (EVar "listLen") (EVar "lets"))) (EFieldAccess (EVar "memo") "value")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "grown")) (EVar "e")))))) (lgb "definition" (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EBlock (DoLet false false (PVar "position") (EApp (EVar "listLen") (EVar "older"))) (DoExpr (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "position")) (EFieldAccess (EVar "memo") "value")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "aside") (EFieldAccess (EVar "memo") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "memo")) (EApp (EApp (EVar "entriesBelow") (EVar "position")) (EVar "aside")))) (DoLet false false (PVar "table") (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "older")) (EVar "rhs"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "IdMap.union") (EApp (EApp (EVar "entriesBelow") (EVar "position")) (EFieldAccess (EVar "memo") "value"))) (EVar "aside"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "memo")) (EIf (EBinOp ">" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "position")) (EVar "table")) (EVar "found")) (EVar "found")))) (DoExpr (EVar "table")))))))) (arm PWild () (EVar "unseenTable"))))) (lgb "arm" (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "scrut") (PCon "Arm" (PCon "PVar" (PVar "x") PWild PWild) (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EVar "flatMap") (EVar "guardBoundNames")) (EVar "guards"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "scrut"))) (EVar "lets")))) (EVar "rhs"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") PWild (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EApp (EApp (EVar "shadowed") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "guardBoundNames")) (EVar "guards")) (EApp (EVar "patBoundNames") (EVar "pat")))) (EVar "lets"))) (EVar "rhs")))) (lgb "block" (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "grown") (PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "grown")) (EVar "e"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "grown") (PCons (PVar "s") (PAs "rest" (PCons PWild PWild)))) (EApp (EApp (EApp (EApp (EApp (EVar "block") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EApp (EApp (EVar "stmtScope") (EVar "s")) (EVar "grown"))) (EVar "rest"))) (clause (PWild PWild PWild PWild PWild) (EVar "unseenTable")))) (EBlock (DoLet false false (PVar "fuel") (EApp (EVar "Ref") (ELit (LInt 20000)))) (DoLet false false (PVar "memo") (EApp (EVar "Ref") (EVar "IdMap.empty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets0")) (EVar "e0"))))))
(DTypeSig false "entriesBelow" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Reading"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Reading"))))))
(DFunDef false "entriesBelow" ((PVar "position") (PVar "memo")) (EMatch (EApp (EApp (EVar "IdMap.split") (EVar "position")) (EVar "memo")) (arm (PTuple (PVar "below") PWild PWild) () (EVar "below"))))
(DTypeSig false "appendSpine" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))))
(DFunDef false "appendSpine" ((PVar "env") (PVar "lets") (PVar "e0") (PVar "rest0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e")) (PVar "rest")) (EApp (EApp (EVar "go") (EVar "e")) (EVar "rest"))) (clause ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild) (PVar "rest")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "b")) (EVar "rest")) (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "b")) (EApp (EApp (EVar "go") (EVar "a")) (EVar "rest")) (EApp (EApp (EVar "go") (EVar "a")) (EBinOp "::" (EVar "b") (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "e") (PVar "rest")) (ETuple (EVar "e") (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "e0")) (EVar "rest0"))))
(DTypeSig false "exactString" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "exactString" ((PVar "env") (PVar "lets") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EVar "s"))) (clause ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EMatch (ETuple (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PVar "y"))) () (EApp (EVar "Some") (EBinOp "++" (EVar "x") (EVar "y")))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EVar "go") (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild))) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "underAnnotation" (TyFun (TyCon "Param") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "Shown")) (TyApp (TyCon "Option") (TyCon "Shown"))))))
(DFunDef false "underAnnotation" ((PVar "top") (PCon "TyQual" PWild PWild PWild) (PCon "Some" (PCon "Shown" (PVar "q") PWild))) (EIf (EApp (EVar "authIsTop") (EApp (EApp (EVar "authInOrder") (EVar "top")) (EVar "q"))) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "underAnnotation" (PWild PWild (PVar "shown")) (EVar "shown"))
(DTypeSig false "emptyString" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "emptyString" ((PVar "env") (PVar "lets") (PVar "e")) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "s")) () (EBinOp "==" (EVar "s") (ELit (LString "")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "varAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Shown")))))))
(DFunDef false "varAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "letAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")) (EVar "rhs")) (EVar "older")) (arm (PCon "Some" (PVar "q")) () (EApp (EVar "Some") (EVar "q"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "scopedAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x"))))) (arm (PCon "Some" (PTuple (PCon "AOpaque") PWild)) () (EVar "None")) (arm (PCon "Some" (PTuple (PCon "AParam") PWild)) () (EApp (EApp (EApp (EApp (EVar "scopedAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "typedAuthority") (EVar "top")) (EVar "env")) (EVar "x")))))
(DTypeSig false "letAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "Option") (TyCon "Shown")))))))))
(DFunDef false "letAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "x") (PVar "rhs") (PVar "older")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EVar "env") "aeOuter")) (DoLet false false (PVar "position") (EApp (EVar "listLen") (EVar "older"))) (DoLet false false (PVar "key") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "position")) (EIf (EFieldAccess (EVar "env") "aeStringsOnly") (ELit (LInt 1)) (ELit (LInt 0))))) (DoExpr (EIf (EBinOp ">=" (EVar "position") (EFieldAccess (EVar "outer") "olCount")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "outer") "olNested"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "aside") (EUnOp "!" (EFieldAccess (EVar "outer") "olNested"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olNested")) (EApp (EApp (EVar "keysBelow") (EBinOp "*" (ELit (LInt 2)) (EVar "position"))) (EVar "aside")))) (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "lets")))) (EVar "env"))) (EVar "older")) (EVar "rhs"))) (DoLet false false (PVar "below") (EApp (EApp (EVar "keysBelow") (EBinOp "*" (ELit (LInt 2)) (EVar "position"))) (EUnOp "!" (EFieldAccess (EVar "outer") "olNested")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olNested")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "key")) (EVar "q")) (EApp (EApp (EVar "IdMap.union") (EVar "below")) (EVar "aside"))))) (DoExpr (EVar "q"))))) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "outer") "olRead"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "since") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "take") (EBinOp "-" (EFieldAccess (EVar "outer") "olCount") (EVar "position"))) (EFieldAccess (EVar "outer") "olLets")))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "untyped") (EVar "since")) (ERecordUpdate (EVar "env") ((fa "aeVarType" (EFieldAccess (EVar "outer") "olVarType")))))) (DoLet false false (PVar "aside") (EUnOp "!" (EFieldAccess (EVar "outer") "olNested"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olNested")) (EVar "IdMap.empty"))) (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (ERecordUpdate (EVar "inner") ((fa "aeOuter" (ERecordUpdate (EVar "outer") ((fa "olLets" (EVar "older")) (fa "olCount" (EVar "position")) (fa "olVarType" (EFieldAccess (EVar "inner") "aeVarType")))))))) (EVar "older")) (EVar "rhs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olNested")) (EVar "aside"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olRead")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "key")) (EVar "q")) (EUnOp "!" (EFieldAccess (EVar "outer") "olRead"))))) (DoExpr (EVar "q")))))))))
(DTypeSig false "untyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "AlphaEnv") (TyCon "AlphaEnv"))))
(DFunDef false "untyped" ((PVar "names") (PVar "env")) (ERecordUpdate (EVar "env") ((fa "aeVarType" (ELam ((PVar "x")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "names")) (EVar "None") (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x"))))))))
(DTypeSig false "fieldType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "fieldType" ((PVar "env") (PVar "lets") (PVar "receiver") (PVar "f")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "receiverType") (EVar "env")) (EVar "lets")) (EVar "receiver"))) (ELam ((PVar "ty")) (EApp (EApp (EFieldAccess (EVar "env") "aeFieldType") (EVar "ty")) (EVar "f")))))
(DTypeSig false "receiverType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "receiverType" ((PVar "env") (PVar "lets")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild) (PCon "EVarAt" (PVar "x") PWild) (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EApp (EApp (EVar "nameType") (EVar "env")) (EVar "lets")) (EVar "x"))) (clause ((PCon "EFieldAccess" (PVar "r") (PVar "f") PWild)) (EApp (EApp (EApp (EApp (EVar "fieldType") (EVar "env")) (EVar "lets")) (EVar "r")) (EVar "f"))) (clause (PWild) (EVar "None")))) (EVar "go")))
(DTypeSig false "nameType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "nameType" ((PVar "env") (PVar "lets") (PVar "x")) (EMatch (ETuple (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x")) (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets"))) (arm (PTuple PWild (PCon "Some" (PTuple (PCon "AOpaque") PWild))) () (EVar "None")) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older")))) () (EMatch (EApp (EApp (EApp (EVar "receiverType") (EApp (EApp (EVar "untyped") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "lets")))) (EVar "env"))) (EVar "older")) (EVar "rhs")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "Some") (EVar "ty"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "scopeType") (EVar "env")) (EVar "lets")) (EVar "x"))))) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PCon "AParam") PWild))) () (EApp (EApp (EApp (EVar "scopeType") (EVar "env")) (EVar "lets")) (EVar "x"))) (arm (PTuple (PVar "ty") PWild) () (EVar "ty"))))
(DTypeSig false "scopeType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "scopeType" ((PVar "env") (PVar "lets") (PVar "x")) (EMatch (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "Some") (EVar "ty"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EVar "env") "aeOuter")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "entryDepth") (EVar "x")) (EVar "lets")) (EApp (EApp (EVar "entryDepth") (EVar "x")) (EFieldAccess (EVar "outer") "olAllLets"))) (arm (PTuple (PCon "Some" (PVar "here")) (PCon "Some" (PVar "there"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "here") (EVar "there")) (EBinOp "<" (EVar "here") (EFieldAccess (EVar "outer") "olCount"))))) (EApp (EFieldAccess (EVar "outer") "olAllTypes") (EVar "x"))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "entryDepth" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "entryDepth" ((PVar "x") (PVar "lets")) (EApp (EApp (EVar "mapOption") (ELam ((PVar "found")) (EApp (EVar "listLen") (EApp (EVar "snd") (EVar "found"))))) (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets"))))
(DTypeSig false "boundSince" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "boundSince" (PWild (PList)) (EListLit))
(DFunDef false "boundSince" ((PVar "x") (PCons (PVar "entry") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "entry")) (EVar "x")) (EListLit (EVar "entry")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "scopedAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Shown")))))))
(DFunDef false "scopedAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "x")) (EApp (EApp (EApp (EVar "typeShown") (EVar "top")) (EVar "env")) (EApp (EApp (EApp (EVar "scopeType") (EVar "env")) (EVar "lets")) (EVar "x"))))
(DTypeSig false "typedAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Shown"))))))
(DFunDef false "typedAuthority" ((PVar "top") (PVar "env") (PVar "x")) (EApp (EApp (EApp (EVar "typeShown") (EVar "top")) (EVar "env")) (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x"))))
(DTypeSig false "typeShown" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Shown"))))))
(DFunDef false "typeShown" ((PVar "top") (PVar "env") (PVar "known")) (EApp (EApp (EVar "$core.andThen") (EVar "known")) (ELam ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" PWild (PVar "q")) ((GBool (EApp (EApp (EVar "qualifierKept") (EVar "env")) (EVar "ty")))) (EApp (EVar "Some") (EApp (EApp (EVar "notSeen") (EVar "q")) (EApp (EApp (EVar "qualifierIn") (EVar "top")) (EVar "q"))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "qualifierKept" (TyFun (TyCon "AlphaEnv") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "qualifierKept" ((PVar "env") (PVar "ty")) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "env") "aeStringsOnly")) (EApp (EVar "qualifiedString") (EVar "ty"))))
(DTypeSig false "letInScope" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "Option") (TyTuple (TyCon "AlphaBinder") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))))
(DFunDef false "letInScope" (PWild (PList)) (EVar "None"))
(DFunDef false "letInScope" ((PVar "x") (PCons (PTuple (PVar "n") (PVar "e")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "x")) (EApp (EVar "Some") (ETuple (EVar "e") (EVar "rest"))) (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "rest"))))
(DTypeSig false "joinBranches" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Shown"))) (TyApp (TyCon "Option") (TyCon "Shown"))))
(DFunDef false "joinBranches" ((PList)) (EVar "None"))
(DFunDef false "joinBranches" ((PList (PVar "q"))) (EVar "q"))
(DFunDef false "joinBranches" ((PCons (PVar "q") (PVar "rest"))) (EMatch (ETuple (EVar "q") (EApp (EVar "joinBranches") (EVar "rest"))) (arm (PTuple (PCon "Some" (PCon "Shown" (PVar "a") (PVar "stopsA"))) (PCon "Some" (PCon "Shown" (PVar "b") (PVar "stopsB")))) () (EBlock (DoLet false false (PVar "joined") (EApp (EVar "authWidenValue") (EApp (EApp (EVar "authJoin") (EVar "a")) (EVar "b")))) (DoLet false false (PVar "lost") (EBinOp "++" (EApp (EApp (EApp (EVar "absorbedStops") (ELam ((PVar "m")) (EVar "m"))) (EVar "a")) (EVar "joined")) (EApp (EApp (EApp (EVar "absorbedStops") (ELam ((PVar "m")) (EVar "m"))) (EVar "b")) (EVar "joined")))) (DoLet false false (PVar "stops") (EApp (EApp (EApp (EVar "fold") (EVar "eitherStops")) (EApp (EApp (EVar "eitherStops") (EVar "stopsA")) (EVar "stopsB"))) (EVar "lost"))) (DoLet false false (PVar "covered") (EBinOp "||" (EApp (EApp (EVar "authCoversSpelling") (EVar "a")) (EVar "joined")) (EApp (EApp (EVar "authCoversSpelling") (EVar "b")) (EVar "joined")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "Shown") (EVar "joined")) (ERecordUpdate (EVar "stops") ((fa "stBound" (EBinOp "||" (EFieldAccess (EVar "stops") "stBound") (EVar "covered")))))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "collectBinds" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "collectBinds" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "collectBinds" ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "acc")) (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PList) (PVar "rhs"))) () (EApp (EApp (EVar "collectBinds") (EVar "rest")) (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "ALet") (EVar "rhs"))) (EVar "acc")))) (arm PWild () (EApp (EApp (EVar "collectBinds") (EVar "rest")) (EVar "acc")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" false) (mem "collectRows" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "canonParam" false) (mem "productPrimaryLift" false) (mem "domainKey" false) (mem "orderKey" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authJoin" false) (mem "authTop" false) (mem "authExtend" false) (mem "authExtendClosed" false) (mem "authWidenValue" false) (mem "authDomainTop" false) (mem "authInOrder" false) (mem "authIsTop" false) (mem "authRetag" false) (mem "authHoldSuffix" false) (mem "authAppendSeen" false) (mem "authUnspelled" false) (mem "authCoversSpelling" false) (mem "authAppendCovers" false) (mem "authRetagCovers" false) (mem "authExactTexts" false) (mem "authLostTexts" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "Lit" true) (mem "Pat" true) (mem "Arm" true) (mem "Guard" true) (mem "LetBind" true) (mem "FunClause" true) (mem "DoStmt" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "patBoundNames" false) (mem "sameTyConHead" false) (mem "preludeQualified" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false) (mem "mapOption" false) (mem "filterList" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "recordEffect" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordEffect" (PWild (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "recordEffect" ((PVar "ambient") (PVar "row")) (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EBinOp "::" (EVar "row") (EUnOp "!" (EVar "ambient")))))
(DTypeSig true "captureEffects" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyTuple (TyVar "a") (TyCon "EffRow"))))))
(DFunDef false "captureEffects" ((PVar "ambient") (PVar "makeJoin") (PVar "body")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EListLit))) (DoLet false false (PVar "result") (EApp (EVar "body") (ELit LUnit))) (DoLet false false (PVar "performed") (EApp (EApp (EVar "collectRows") (EVar "makeJoin")) (EApp (EVar "reverseL") (EUnOp "!" (EVar "ambient"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EVar "saved"))) (DoExpr (ETuple (EVar "result") (EVar "performed")))))
(DTypeSig true "alphaOf" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Authority")))))))
(DFunDef false "alphaOf" ((PVar "top") (PVar "env") (PVar "lets") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "outer") (ERecordCreate "OuterLets" ((fa "olLets" (EVar "lets")) (fa "olCount" (EApp (EVar "listLen") (EVar "lets"))) (fa "olVarType" (EFieldAccess (EVar "env") "aeVarType")) (fa "olAllLets" (EVar "lets")) (fa "olAllTypes" (EFieldAccess (EVar "env") "aeVarType")) (fa "olRead" (EApp (EVar "Ref") (EVar "IdMap.empty"))) (fa "olNested" (EApp (EVar "Ref") (EVar "IdMap.empty")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (ERecordUpdate (EVar "env") ((fa "aeOuter" (EVar "outer"))))) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "shown")) () (EApp (EApp (EVar "wholeAuthority") (EVar "top")) (EVar "shown"))) (arm (PCon "None") () (EApp (EApp (EVar "typeAuthority") (EVar "top")) (EVar "ty")))))))
(DData Public "AlphaEnv" () ((variant "AlphaEnv" (ConNamed (field "aeVarType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (field "aeFieldType" (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))) (field "aeDisplayIsPrelude" (TyCon "Bool")) (field "aeStringsOnly" (TyCon "Bool")) (field "aeOuter" (TyCon "OuterLets"))))) ())
(DData Abstract "OuterLets" () ((variant "OuterLets" (ConNamed (field "olLets" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))) (field "olCount" (TyCon "Int")) (field "olVarType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (field "olAllLets" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))) (field "olAllTypes" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (field "olRead" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Shown"))))) (field "olNested" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Shown")))))))) ())
(DTypeSig true "noOuterLets" (TyCon "OuterLets"))
(DFunDef false "noOuterLets" () (ERecordCreate "OuterLets" ((fa "olLets" (EListLit)) (fa "olCount" (ELit (LInt 0))) (fa "olVarType" (ELam (PWild) (EVar "None"))) (fa "olAllLets" (EListLit)) (fa "olAllTypes" (ELam (PWild) (EVar "None"))) (fa "olRead" (EApp (EVar "Ref") (EVar "IdMap.empty"))) (fa "olNested" (EApp (EVar "Ref") (EVar "IdMap.empty"))))))
(DData Public "AlphaBinder" () ((variant "ALet" (ConPos (TyCon "Expr"))) (variant "AParam" (ConPos)) (variant "AOpaque" (ConPos))) ())
(DTypeSig true "typeAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "Mono") (TyCon "Authority"))))
(DFunDef false "typeAuthority" ((PVar "top") (PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" PWild (PVar "q")) () (EApp (EApp (EVar "qualifierIn") (EVar "top")) (EVar "q"))) (arm PWild () (EApp (EVar "authTop") (EVar "top")))))
(DTypeSig false "qualifierIn" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "qualifierIn" ((PVar "top") (PVar "q")) (EIf (EApp (EApp (EVar "inDomain") (EVar "top")) (EVar "q")) (EApp (EApp (EVar "authRetag") (EVar "top")) (EVar "q")) (EApp (EVar "authTop") (EVar "top"))))
(DTypeSig false "inDomain" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "inDomain" ((PCon "PUnit") PWild) (EVar "True"))
(DFunDef false "inDomain" ((PVar "top") (PVar "q")) (EMatch (EApp (EVar "authDomainTop") (EVar "q")) (arm (PCon "PUnit") () (EVar "True")) (arm (PVar "d") () (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EVar "d")) (EApp (EVar "domainKey") (EVar "top"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "orderKey") (EVar "d")) (EApp (EVar "orderKey") (EVar "top"))) (EBinOp "==" (EApp (EVar "orderKey") (EVar "d")) (ELit (LString ""))))))))
(DTypeSig false "alphaSyntax" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Shown")))))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "underAnnotation") (EVar "top")) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "underAnnotation") (EVar "top")) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e"))))
(DFunDef false "alphaSyntax" ((PVar "top") PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EApp (EApp (EVar "shownText") (EVar "top")) (EVar "s"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PAs "e" (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EApp (EApp (EVar "shownText") (EVar "top")) (EVar "s")))) (arm (PCon "None") () (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "b")) (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "b")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "concatAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "a")) (EVar "b")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "alphaSyntax" (PWild PWild PWild (PCon "EBinOp" PWild PWild PWild PWild)) (EVar "None"))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EFieldAccess" (PVar "r") (PVar "f") PWild)) (EApp (EApp (EApp (EVar "typeShown") (EVar "top")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "fieldType") (EVar "env")) (EVar "lets")) (EVar "r")) (EVar "f"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e1") (PVar "e2"))) (EBlock (DoExpr (EApp (EApp (EVar "forgetNested") (EVar "env")) (EVar "lets"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EListLit (EVar "x"))) (EVar "env"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e1"))) (EVar "lets"))) (EVar "e2")))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELet" PWild PWild (PVar "pat") PWild (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "alphaUnder") (EVar "top")) (EVar "env")) (EVar "lets")) (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "e2")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "forgetNested") (EVar "env")) (EVar "lets"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EApp (EDictApp "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "env"))) (EApp (EApp (EVar "collectBinds") (EVar "binds")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EDictApp "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "lets")))) (EVar "body")))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "blockAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "stmts")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EIf" PWild (PVar "t") (PVar "f"))) (EApp (EVar "joinBranches") (EListLit (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "t")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "f")))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EVar "joinBranches") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "armAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "scrut"))) (EVar "arms"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (ERecordUpdate (EVar "env") ((fa "aeStringsOnly" (EVar "True"))))) (EVar "lets")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "alphaSyntax" (PWild PWild PWild (POr (PCon "ELit" PWild) (PCon "ELam" PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild))) (EVar "None"))
(DTypeSig false "displayHead" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "displayHead" ((PVar "env") (PVar "lets") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "f"))) (EApp (EVar "go") (EVar "f"))) (clause ((PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EVar "preludeDisplay") (EVar "env")) (EVar "lets")) (EVar "x"))) (clause ((PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "preludeDisplay") (EVar "env")) (EVar "lets")) (EVar "x"))) (clause ((PCon "EMethodAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "preludeDisplay") (EVar "env")) (EVar "lets")) (EVar "x"))) (clause (PWild) (EVar "False")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "preludeDisplay" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "preludeDisplay" ((PVar "env") (PVar "lets") (PVar "x")) (EBinOp "||" (EBinOp "==" (EVar "x") (EApp (EVar "preludeQualified") (ELit (LString "display")))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "x") (ELit (LString "display"))) (EFieldAccess (EVar "env") "aeDisplayIsPrelude")) (EApp (EVar "isNone") (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets"))))))
(DTypeSig false "qualifiedString" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "qualifiedString" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" (PVar "inner") PWild) () (EMatch (EApp (EVar "normalize") (EVar "inner")) (arm (PCon "TCon" (PVar "n") (PVar "o")) () (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "n")) (EVar "o")) (ELit (LString "String"))) (EVar "OriginBuiltin"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "blockAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Option") (TyCon "Shown")))))))
(DFunDef false "blockAuthority" ((PVar "top") (PVar "env") (PVar "lets0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "lets") (PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EApp (EApp (EApp (EVar "inScope") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EVar "blockNames") (EVar "xs0"))) (EVar "env"))) (EVar "lets0")) (EVar "lets")) (EVar "e"))) (clause ((PVar "lets") (PCons (PVar "s") (PAs "rest" (PCons PWild PWild)))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "stmtScope") (EVar "s")) (EVar "lets"))) (EVar "rest"))) (clause (PWild PWild) (EVar "None")))) (EApp (EApp (EVar "go") (EVar "lets0")) (EVar "xs0"))))
(DTypeSig false "blockNames" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "blockNames" () (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "stmtScope") (EVar "s")) (EListLit))))))
(DTypeSig false "stmtScope" (TyFun (TyCon "DoStmt") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "stmtScope" ((PCon "DoLet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e") PWild) (PVar "lets")) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoLet" PWild PWild (PVar "pat") PWild PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoBind" (PVar "pat") PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoAssign" (PVar "x") PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EListLit (EVar "x"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoExpr" PWild) (PVar "lets")) (EVar "lets"))
(DTypeSig false "armAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Arm") (TyApp (TyCon "Option") (TyCon "Shown"))))))))
(DFunDef false "armAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "scrut") (PCon "Arm" (PCon "PVar" (PVar "x") PWild PWild) (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "inScope") (EVar "top")) (EApp (EApp (EVar "untyped") (EListLit (EVar "x"))) (EVar "env"))) (EVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EDictApp "flatMap") (EVar "guardBoundNames")) (EVar "guards"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "scrut"))) (EVar "lets")))) (EVar "rhs")))
(DFunDef false "armAuthority" ((PVar "top") (PVar "env") (PVar "lets") PWild (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "alphaUnder") (EVar "top")) (EVar "env")) (EVar "lets")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "guardBoundNames")) (EVar "guards")) (EApp (EVar "patBoundNames") (EVar "pat")))) (EVar "rhs")))
(DTypeSig false "guardBoundNames" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardBoundNames" ((PCon "GBool" PWild)) (EListLit))
(DFunDef false "guardBoundNames" ((PCon "GBind" (PVar "pat") PWild)) (EApp (EVar "patBoundNames") (EVar "pat")))
(DTypeSig false "alphaUnder" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Shown"))))))))
(DFunDef false "alphaUnder" ((PVar "top") (PVar "env") (PVar "lets") (PVar "names") (PVar "body")) (EApp (EApp (EApp (EApp (EApp (EVar "inScope") (EVar "top")) (EVar "env")) (EVar "lets")) (EApp (EApp (EVar "shadowed") (EVar "names")) (EVar "lets"))) (EVar "body")))
(DTypeSig false "inScope" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Shown"))))))))
(DFunDef false "inScope" ((PVar "top") (PVar "env") (PVar "lets") (PVar "grown") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "forgetNested") (EVar "env")) (EVar "lets"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "grown")) (EVar "e")))))
(DTypeSig false "forgetNested" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyCon "Unit"))))
(DFunDef false "forgetNested" ((PVar "env") (PVar "lets")) (EBlock (DoLet false false (PVar "nested") (EFieldAccess (EFieldAccess (EVar "env") "aeOuter") "olNested")) (DoExpr (EIf (EApp (EVar "IdMap.isEmpty") (EUnOp "!" (EVar "nested"))) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EVar "nested")) (EApp (EApp (EVar "keysBelow") (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "listLen") (EVar "lets")))) (EUnOp "!" (EVar "nested"))))))))
(DTypeSig false "keysBelow" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Shown"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Shown"))))))
(DFunDef false "keysBelow" ((PVar "key") (PVar "memo")) (EMatch (EApp (EApp (EVar "IdMap.split") (EVar "key")) (EVar "memo")) (arm (PTuple (PVar "below") PWild PWild) () (EVar "below"))))
(DTypeSig false "shadowed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "shadowed" ((PVar "names") (PVar "lets")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "AOpaque")))) (EVar "names")) (EVar "lets")))
(DTypeSig false "letBindName" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "letBindName" ((PCon "LetBind" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DTypeSig false "literalAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyCon "Authority"))))
(DFunDef false "literalAuthority" ((PCon "PPrefix" PWild) (PVar "s")) (EApp (EVar "AConst") (EApp (EVar "canonParam") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s"))))))
(DFunDef false "literalAuthority" ((PCon "PPath" PWild) (PVar "s")) (EApp (EVar "AConst") (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s"))))))
(DFunDef false "literalAuthority" ((PCon "PProgram" PWild) (PVar "s")) (EApp (EVar "AConst") (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s"))))))
(DFunDef false "literalAuthority" ((PCon "PSet" PWild) (PVar "s")) (EApp (EVar "AConst") (EApp (EVar "PSet") (EApp (EVar "Some") (EListLit (EVar "s"))))))
(DFunDef false "literalAuthority" ((PCon "PProduct" (PVar "schema")) (PVar "s")) (EApp (EVar "AConst") (EApp (EApp (EVar "productPrimaryLift") (EVar "schema")) (EVar "s"))))
(DFunDef false "literalAuthority" ((PVar "top") PWild) (EApp (EVar "authTop") (EVar "top")))
(DTypeSig false "prefixShaped" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "prefixShaped" ((POr (PCon "PPrefix" PWild) (PCon "PPath" PWild) (PCon "PProgram" PWild) (PCon "PProduct" PWild))) (EVar "True"))
(DFunDef false "prefixShaped" ((POr (PCon "PUnit") (PCon "PSet" PWild))) (EVar "False"))
(DData Private "Shown" () ((variant "Shown" (ConPos (TyCon "Authority") (TyCon "Stops")))) ())
(DTypeSig false "shownText" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyCon "Shown"))))
(DFunDef false "shownText" ((PVar "top") (PVar "s")) (EApp (EApp (EVar "Shown") (EApp (EApp (EVar "literalAuthority") (EVar "top")) (EVar "s"))) (EFieldAccess (EApp (EApp (EVar "readText") (EVar "atEdge")) (EVar "s")) "rdStops")))
(DTypeSig false "notSeen" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Shown"))))
(DFunDef false "notSeen" ((PVar "written") (PVar "q")) (EIf (EBinOp "/=" (EApp (EVar "orderKey") (EApp (EVar "authDomainTop") (EVar "written"))) (ELit (LString ""))) (EApp (EApp (EVar "Shown") (EVar "q")) (EVar "boundStops")) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "authRetag") (EApp (EVar "authDomainTop") (EVar "q")))) (DoLet false false (PVar "stops") (EApp (EApp (EApp (EMethodRef "fold") (EVar "eitherStops")) (EVar "atEdge")) (EApp (EApp (EApp (EVar "absorbedStops") (EVar "reads")) (EVar "written")) (EVar "q")))) (DoExpr (EApp (EApp (EVar "Shown") (EVar "q")) (ERecordUpdate (EVar "stops") ((fa "stBound" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authIsTop") (EVar "q"))) (EApp (EApp (EVar "authRetagCovers") (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "written")))))))))))
(DTypeSig false "wholeAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "Shown") (TyCon "Authority"))))
(DFunDef false "wholeAuthority" ((PVar "top") (PCon "Shown" (PVar "q") (PVar "stops"))) (EIf (EBinOp "&&" (EApp (EVar "prefixShaped") (EVar "top")) (EFieldAccess (EVar "stops") "stDots")) (EApp (EApp (EVar "authHoldSuffix") (ELit (LString ".."))) (EVar "q")) (EVar "q")))
(DTypeSig false "concatAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Shown"))))))))
(DFunDef false "concatAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "a") (PVar "b")) (EIf (EApp (EVar "prefixShaped") (EVar "top")) (EBlock (DoLet false false (PTuple (PVar "base") (PVar "operands")) (EApp (EApp (EApp (EApp (EVar "appendSpine") (EVar "env")) (EVar "lets")) (EVar "a")) (EListLit (EVar "b")))) (DoLet false false (PVar "parts") (EApp (EVar "mergeParts") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "seenParts") (EVar "env")) (EVar "lets"))) (EVar "operands")))) (DoExpr (EApp (EApp (EVar "mapOption") (ELam ((PVar "shown")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "appendPart")) (EVar "shown")) (EVar "parts")))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "base"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "Part" () ((variant "PartText" (ConPos (TyCon "String"))) (variant "PartUnseen" (ConPos)) (variant "PartForm" (ConPos (TyApp (TyCon "List") (TyCon "Reading"))))) ())
(DTypeSig false "appendPart" (TyFun (TyCon "Shown") (TyFun (TyCon "Part") (TyCon "Shown"))))
(DFunDef false "appendPart" ((PAs "shown" (PCon "Shown" (PVar "q") (PVar "from"))) (PVar "part")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "from") "stBound")) (EApp (EApp (EVar "appendSpelled") (EVar "shown")) (EVar "part")) (EBlock (DoLet false false (PVar "stops") (ERecordUpdate (EVar "from") ((fa "stBound" (EVar "False"))))) (DoExpr (EMatch (EVar "part") (arm (PCon "PartText" (PLit (LString ""))) () (EVar "shown")) (arm (PCon "PartText" (PVar "s")) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "s")))) (EApp (EApp (EVar "appendSpelled") (EApp (EApp (EVar "Shown") (EVar "q")) (EVar "stops"))) (EVar "part"))) (arm PWild () (EBlock (DoLet false false (PVar "begun") (EApp (EVar "authUnspelled") (EVar "q"))) (DoLet false false (PVar "lost") (EApp (EApp (EApp (EVar "absorbedStops") (ELam ((PVar "m")) (EVar "m"))) (EVar "q")) (EVar "begun"))) (DoExpr (EApp (EApp (EVar "appendSpelled") (EApp (EApp (EVar "Shown") (EVar "begun")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "eitherStops")) (EVar "stops")) (EVar "lost")))) (EVar "part"))))))))))
(DTypeSig false "appendSpelled" (TyFun (TyCon "Shown") (TyFun (TyCon "Part") (TyCon "Shown"))))
(DFunDef false "appendSpelled" ((PCon "Shown" (PVar "q") (PVar "from")) (PCon "PartText" (PVar "s"))) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "readText") (EVar "from")) (EVar "s"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "heldTo") (EVar "read")) (EVar "q"))) (DoLet false false (PVar "appended") (EApp (EApp (EVar "authAppendSeen") (EVar "s")) (EVar "held"))) (DoLet false false (PVar "lost") (EApp (EApp (EApp (EVar "absorbedStops") (EApp (EVar "authAppendSeen") (EVar "s"))) (EVar "held")) (EVar "appended"))) (DoExpr (EApp (EApp (EVar "Shown") (EVar "appended")) (ERecordUpdate (EApp (EApp (EApp (EMethodRef "fold") (EVar "eitherStops")) (EFieldAccess (EVar "read") "rdStops")) (EVar "lost")) ((fa "stBound" (EApp (EApp (EVar "authAppendCovers") (EVar "s")) (EVar "held")))))))))
(DFunDef false "appendSpelled" ((PCon "Shown" (PVar "q") (PVar "from")) (PCon "PartUnseen")) (EApp (EApp (EVar "Shown") (EApp (EVar "authExtendClosed") (EApp (EApp (EVar "heldTo") (EApp (EVar "readUnseen") (EVar "from"))) (EVar "q")))) (EVar "atEdge")))
(DFunDef false "appendSpelled" ((PCon "Shown" (PVar "q") (PVar "from")) (PCon "PartForm" (PVar "table"))) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "readThrough") (EApp (EApp (EApp (EMethodRef "fold") (EVar "eitherStops")) (EVar "from")) (EApp (EVar "exactStops") (EVar "q")))) (EVar "table"))) (DoLet false false (PVar "afterDot") (EApp (EApp (EVar "entryAt") (ELit (LInt 1))) (EVar "table"))) (DoLet false false (PVar "extended") (EIf (EBinOp "||" (EFieldAccess (EVar "afterDot") "rdCloses") (EFieldAccess (EVar "afterDot") "rdEmpty")) (EApp (EVar "authExtendClosed") (EVar "q")) (EApp (EVar "authExtend") (EVar "q")))) (DoExpr (EApp (EApp (EVar "Shown") (EApp (EApp (EVar "heldTo") (EVar "read")) (EVar "extended"))) (EFieldAccess (EVar "read") "rdStops")))))
(DTypeSig false "exactStops" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Stops"))))
(DFunDef false "exactStops" ((PVar "q")) (EApp (EApp (EMethodRef "map") (EVar "textStops")) (EApp (EVar "authExactTexts") (EVar "q"))))
(DTypeSig false "textStops" (TyFun (TyCon "String") (TyCon "Stops")))
(DFunDef false "textStops" ((PVar "s")) (EFieldAccess (EApp (EApp (EVar "readText") (EVar "atEdge")) (EVar "s")) "rdStops"))
(DTypeSig false "absorbedStops" (TyFun (TyFun (TyCon "Authority") (TyCon "Authority")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Stops"))))))
(DFunDef false "absorbedStops" ((PVar "each") (PVar "before") (PVar "after")) (EApp (EApp (EMethodRef "map") (EVar "textStops")) (EApp (EApp (EApp (EApp (EVar "authLostTexts") (EVar "endAlike")) (EDictApp "each")) (EVar "before")) (EVar "after"))))
(DTypeSig false "endAlike" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endAlike" ((PVar "s") (PVar "t")) (EBinOp "==" (EApp (EVar "stopStates") (EApp (EVar "textStops") (EVar "s"))) (EApp (EVar "stopStates") (EApp (EVar "textStops") (EVar "t")))))
(DTypeSig false "heldTo" (TyFun (TyCon "Reading") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "heldTo" ((PVar "read") (PVar "q")) (EBlock (DoLet false false (PVar "dotted") (EIf (EFieldAccess (EVar "read") "rdClimbed") (EApp (EApp (EVar "authHoldSuffix") (ELit (LString ".."))) (EVar "q")) (EVar "q"))) (DoExpr (EIf (EFieldAccess (EVar "read") "rdSlashed") (EApp (EApp (EVar "authHoldSuffix") (ELit (LString "/"))) (EVar "dotted")) (EVar "dotted")))))
(DTypeSig false "seenParts" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Part"))))))
(DFunDef false "seenParts" ((PVar "env") (PVar "lets0") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EListLit (EApp (EVar "PartText") (EVar "s")))) (clause (PWild PWild (PCon "ELit" (PCon "LChar" (PVar "c")))) (EListLit (EApp (EVar "PartText") (EVar "c")))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EBinOp "++" (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause (PWild (PVar "lets") (PAs "e" (POr (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "EBlock" PWild) (PCon "EIf" PWild PWild PWild) (PCon "EMatch" PWild PWild)))) (EListLit (EApp (EVar "PartForm") (EApp (EApp (EApp (EVar "seenTable") (EVar "env")) (EVar "lets")) (EVar "e"))))) (clause (PWild PWild (POr (PCon "ELit" PWild) (PCon "ELam" PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild))) (EListLit (EVar "PartUnseen")))) (lgb "named" (clause ((PVar "fuel") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EIf (EBinOp "<=" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 0))) (EListLit (EApp (EVar "PartForm") (EApp (EApp (EApp (EVar "seenTable") (EVar "env")) (EVar "older")) (EVar "rhs")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fuel")) (EBinOp "-" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "older")) (EVar "rhs")))))) (arm PWild () (EListLit (EVar "PartUnseen"))))))) (EBlock (DoLet false false (PVar "fuel") (EApp (EVar "Ref") (ELit (LInt 64)))) (DoExpr (EApp (EVar "mergeParts") (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets0")) (EVar "e0")))))))
(DTypeSig false "mergeParts" (TyFun (TyApp (TyCon "List") (TyCon "Part")) (TyApp (TyCon "List") (TyCon "Part"))))
(DFunDef false "mergeParts" ((PCons (PCon "PartForm" (PVar "t")) (PCons (PCon "PartText" (PVar "s")) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EApp (EVar "PartForm") (EApp (EApp (EVar "thenTable") (EVar "t")) (EApp (EVar "textTable") (EVar "s")))) (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "PartForm" (PVar "t")) (PCons (PCon "PartForm" (PVar "u")) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EApp (EVar "PartForm") (EApp (EApp (EVar "thenTable") (EVar "t")) (EVar "u"))) (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "PartText" (PLit (LString ""))) (PVar "rest"))) (EApp (EVar "mergeParts") (EVar "rest")))
(DFunDef false "mergeParts" ((PCons (PCon "PartText" (PVar "s")) (PCons (PCon "PartText" (PVar "t")) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EApp (EVar "PartText") (EBinOp "++" (EVar "s") (EVar "t"))) (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "PartUnseen") (PCons (PCon "PartUnseen") (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EVar "PartUnseen") (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "PartUnseen") (PCons (PCon "PartText" (PLit (LString ""))) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EVar "PartUnseen") (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PVar "part") (PVar "rest"))) (EBinOp "::" (EVar "part") (EApp (EVar "mergeParts") (EVar "rest"))))
(DFunDef false "mergeParts" ((PList)) (EListLit))
(DData Private "Stops" () ((variant "Stops" (ConNamed (field "stEdge" (TyCon "Bool")) (field "stDot" (TyCon "Bool")) (field "stDots" (TyCon "Bool")) (field "stName" (TyCon "Bool")) (field "stBound" (TyCon "Bool"))))) ())
(DTypeSig false "stopsIn" (TyFun (TyCon "Int") (TyCon "Stops")))
(DFunDef false "stopsIn" ((PVar "k")) (ERecordCreate "Stops" ((fa "stEdge" (EBinOp "==" (EVar "k") (ELit (LInt 0)))) (fa "stDot" (EBinOp "==" (EVar "k") (ELit (LInt 1)))) (fa "stDots" (EBinOp "==" (EVar "k") (EVar "twoDots"))) (fa "stName" (EBinOp "==" (EVar "k") (ELit (LInt 3)))) (fa "stBound" (EVar "False")))))
(DTypeSig false "eitherStops" (TyFun (TyCon "Stops") (TyFun (TyCon "Stops") (TyCon "Stops"))))
(DFunDef false "eitherStops" ((PVar "a") (PVar "b")) (ERecordCreate "Stops" ((fa "stEdge" (EBinOp "||" (EFieldAccess (EVar "a") "stEdge") (EFieldAccess (EVar "b") "stEdge"))) (fa "stDot" (EBinOp "||" (EFieldAccess (EVar "a") "stDot") (EFieldAccess (EVar "b") "stDot"))) (fa "stDots" (EBinOp "||" (EFieldAccess (EVar "a") "stDots") (EFieldAccess (EVar "b") "stDots"))) (fa "stName" (EBinOp "||" (EFieldAccess (EVar "a") "stName") (EFieldAccess (EVar "b") "stName"))) (fa "stBound" (EBinOp "||" (EFieldAccess (EVar "a") "stBound") (EFieldAccess (EVar "b") "stBound"))))))
(DTypeSig false "stopStates" (TyFun (TyCon "Stops") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "stopStates" ((PVar "stops")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (EVar "snd")) (EListLit (ETuple (ELit (LInt 0)) (EFieldAccess (EVar "stops") "stEdge")) (ETuple (ELit (LInt 1)) (EFieldAccess (EVar "stops") "stDot")) (ETuple (EVar "twoDots") (EFieldAccess (EVar "stops") "stDots")) (ETuple (ELit (LInt 3)) (EFieldAccess (EVar "stops") "stName"))))))
(DTypeSig false "twoDots" (TyCon "Int"))
(DFunDef false "twoDots" () (ELit (LInt 2)))
(DData Private "Reading" () ((variant "Reading" (ConNamed (field "rdStops" (TyCon "Stops")) (field "rdClimbed" (TyCon "Bool")) (field "rdSlashed" (TyCon "Bool")) (field "rdEmpty" (TyCon "Bool")) (field "rdCloses" (TyCon "Bool"))))) ())
(DTypeSig false "eitherReading" (TyFun (TyCon "Reading") (TyFun (TyCon "Reading") (TyCon "Reading"))))
(DFunDef false "eitherReading" ((PVar "a") (PVar "b")) (ERecordCreate "Reading" ((fa "rdStops" (EApp (EApp (EVar "eitherStops") (EFieldAccess (EVar "a") "rdStops")) (EFieldAccess (EVar "b") "rdStops"))) (fa "rdClimbed" (EBinOp "||" (EFieldAccess (EVar "a") "rdClimbed") (EFieldAccess (EVar "b") "rdClimbed"))) (fa "rdSlashed" (EBinOp "||" (EFieldAccess (EVar "a") "rdSlashed") (EFieldAccess (EVar "b") "rdSlashed"))) (fa "rdEmpty" (EBinOp "||" (EFieldAccess (EVar "a") "rdEmpty") (EFieldAccess (EVar "b") "rdEmpty"))) (fa "rdCloses" (EBinOp "||" (EFieldAccess (EVar "a") "rdCloses") (EFieldAccess (EVar "b") "rdCloses"))))))
(DTypeSig false "noReading" (TyCon "Reading"))
(DFunDef false "noReading" () (ERecordCreate "Reading" ((fa "rdStops" (ERecordCreate "Stops" ((fa "stEdge" (EVar "False")) (fa "stDot" (EVar "False")) (fa "stDots" (EVar "False")) (fa "stName" (EVar "False")) (fa "stBound" (EVar "False"))))) (fa "rdClimbed" (EVar "False")) (fa "rdSlashed" (EVar "False")) (fa "rdEmpty" (EVar "False")) (fa "rdCloses" (EVar "False")))))
(DTypeSig false "tableOf" (TyFun (TyFun (TyCon "Int") (TyCon "Reading")) (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "tableOf" ((PVar "f")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (EVar "twoDots") (ELit (LInt 3)))))
(DTypeSig false "entryAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyCon "Reading"))))
(DFunDef false "entryAt" (PWild (PList)) (EVar "noReading"))
(DFunDef false "entryAt" ((PLit (LInt 0)) (PCons (PVar "x") PWild)) (EVar "x"))
(DFunDef false "entryAt" ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "entryAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig false "readThrough" (TyFun (TyCon "Stops") (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyCon "Reading"))))
(DFunDef false "readThrough" ((PVar "from") (PVar "table")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "eitherReading")) (EVar "noReading")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "entryAt") (EVar "k")) (EVar "table")))) (EApp (EVar "stopStates") (EVar "from")))))
(DTypeSig false "atEdge" (TyCon "Stops"))
(DFunDef false "atEdge" () (EApp (EVar "stopsIn") (ELit (LInt 0))))
(DTypeSig false "boundStops" (TyCon "Stops"))
(DFunDef false "boundStops" () (ERecordCreate "Stops" ((fa "stEdge" (EVar "True")) (fa "stDot" (EVar "True")) (fa "stDots" (EVar "False")) (fa "stName" (EVar "True")) (fa "stBound" (EVar "True")))))
(DTypeSig false "stepStops" (TyFun (TyCon "Stops") (TyFun (TyCon "String") (TyCon "Stops"))))
(DFunDef false "stepStops" ((PVar "from") (PLit (LString ""))) (EVar "from"))
(DFunDef false "stepStops" ((PVar "from") (PVar "c")) (EBlock (DoLet false false (PVar "dot") (EBinOp "&&" (EFieldAccess (EVar "from") "stEdge") (EBinOp "==" (EVar "c") (ELit (LString "."))))) (DoLet false false (PVar "dots") (EBinOp "||" (EBinOp "&&" (EFieldAccess (EVar "from") "stEdge") (EBinOp "==" (EVar "c") (ELit (LString "..")))) (EBinOp "&&" (EFieldAccess (EVar "from") "stDot") (EBinOp "==" (EVar "c") (ELit (LString ".")))))) (DoExpr (ERecordCreate "Stops" ((fa "stEdge" (EVar "False")) (fa "stDot" (EVar "dot")) (fa "stDots" (EVar "dots")) (fa "stName" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "from") "stName") (EFieldAccess (EVar "from") "stDots")) (EBinOp "&&" (EFieldAccess (EVar "from") "stDot") (EBinOp "/=" (EVar "c") (ELit (LString "."))))) (EBinOp "&&" (EFieldAccess (EVar "from") "stEdge") (EApp (EVar "not") (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "."))) (EBinOp "==" (EVar "c") (ELit (LString "..")))))))) (fa "stBound" (EVar "False")))))))
(DTypeSig false "readText" (TyFun (TyCon "Stops") (TyFun (TyCon "String") (TyCon "Reading"))))
(DFunDef false "readText" ((PVar "from") (PVar "s")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s")) (arm (PCons (PVar "first") (PCons (PVar "next") (PVar "rest"))) () (EBlock (DoLet false false (PTuple (PVar "stop") (PVar "climbed")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EMatch (EVar "acc") (arm (PTuple (PVar "prev") (PVar "sofar")) () (ETuple (EApp (EApp (EVar "stepStops") (EVar "atEdge")) (EVar "c")) (EBinOp "||" (EVar "sofar") (EFieldAccess (EVar "prev") "stDots"))))))) (ETuple (EApp (EApp (EVar "stepStops") (EVar "atEdge")) (EVar "next")) (EFieldAccess (EApp (EApp (EVar "stepStops") (EVar "from")) (EVar "first")) "stDots"))) (EVar "rest"))) (DoExpr (ERecordCreate "Reading" ((fa "rdStops" (EVar "stop")) (fa "rdClimbed" (EVar "climbed")) (fa "rdSlashed" (EVar "True")) (fa "rdEmpty" (EVar "False")) (fa "rdCloses" (EBinOp "==" (EVar "first") (ELit (LString ""))))))))) (arm (PList (PVar "only")) () (ERecordUpdate (EVar "noReading") ((fa "rdStops" (EApp (EApp (EVar "stepStops") (EVar "from")) (EVar "only"))) (fa "rdEmpty" (EBinOp "==" (EVar "only") (ELit (LString ""))))))) (arm (PList) () (ERecordUpdate (EVar "noReading") ((fa "rdStops" (EVar "from")) (fa "rdEmpty" (EVar "True")))))))
(DTypeSig false "textTable" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "textTable" ((PVar "s")) (EApp (EVar "tableOf") (ELam ((PVar "k")) (EApp (EApp (EVar "readText") (EApp (EVar "stopsIn") (EVar "k"))) (EVar "s")))))
(DTypeSig false "readUnseen" (TyFun (TyCon "Stops") (TyCon "Reading")))
(DFunDef false "readUnseen" ((PVar "from")) (ERecordUpdate (EVar "noReading") ((fa "rdStops" (EVar "atEdge")) (fa "rdClimbed" (EFieldAccess (EVar "from") "stDots")) (fa "rdEmpty" (EVar "True")) (fa "rdCloses" (EVar "True")))))
(DTypeSig false "unseenTable" (TyApp (TyCon "List") (TyCon "Reading")))
(DFunDef false "unseenTable" () (EApp (EVar "tableOf") (ELam ((PVar "k")) (EApp (EVar "readUnseen") (EApp (EVar "stopsIn") (EVar "k"))))))
(DTypeSig false "spentTable" (TyApp (TyCon "List") (TyCon "Reading")))
(DFunDef false "spentTable" () (EApp (EVar "tableOf") (ELam (PWild) (ERecordCreate "Reading" ((fa "rdStops" (EVar "atEdge")) (fa "rdClimbed" (EVar "True")) (fa "rdSlashed" (EVar "True")) (fa "rdEmpty" (EVar "True")) (fa "rdCloses" (EVar "True")))))))
(DTypeSig false "thenTable" (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyApp (TyCon "List") (TyCon "Reading")))))
(DFunDef false "thenTable" ((PVar "first") (PVar "second")) (EApp (EVar "tableOf") (ELam ((PVar "k")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "entryAt") (EVar "k")) (EVar "first"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "readThrough") (EFieldAccess (EVar "before") "rdStops")) (EVar "second"))) (DoLet false false (PVar "same") (EApp (EApp (EVar "entryAt") (EVar "k")) (EVar "second"))) (DoExpr (ERecordUpdate (EVar "after") ((fa "rdClimbed" (EBinOp "||" (EFieldAccess (EVar "before") "rdClimbed") (EFieldAccess (EVar "after") "rdClimbed"))) (fa "rdSlashed" (EBinOp "||" (EFieldAccess (EVar "before") "rdSlashed") (EFieldAccess (EVar "after") "rdSlashed"))) (fa "rdEmpty" (EBinOp "&&" (EFieldAccess (EVar "before") "rdEmpty") (EFieldAccess (EVar "same") "rdEmpty"))) (fa "rdCloses" (EBinOp "||" (EFieldAccess (EVar "before") "rdCloses") (EBinOp "&&" (EFieldAccess (EVar "before") "rdEmpty") (EFieldAccess (EVar "same") "rdCloses")))))))))))
(DTypeSig false "oneOfTable" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Reading"))) (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "oneOfTable" ((PList)) (EVar "unseenTable"))
(DFunDef false "oneOfTable" ((PVar "branches")) (EApp (EVar "tableOf") (ELam ((PVar "k")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "eitherReading")) (EVar "noReading")) (EApp (EApp (EMethodRef "map") (EApp (EVar "entryAt") (EVar "k"))) (EVar "branches"))))))
(DTypeSig false "seenTable" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Reading"))))))
(DFunDef false "seenTable" ((PVar "env") (PVar "lets0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "e")) (EIf (EBinOp "<=" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 0))) (EVar "spentTable") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fuel")) (EBinOp "-" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "e"))))))) (lgb "walk" (clause (PWild PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "textTable") (EVar "s"))) (clause (PWild PWild PWild (PCon "ELit" (PCon "LChar" (PVar "c")))) (EApp (EVar "textTable") (EVar "c"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EApp (EVar "thenTable") (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "a"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "definition") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "definition") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "definition") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "definition") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EIf" PWild (PVar "t") (PVar "f"))) (EApp (EVar "oneOfTable") (EListLit (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "t")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "f"))))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EVar "oneOfTable") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "arm") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "scrut"))) (EVar "arms")))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "ELet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e1"))) (EVar "lets"))) (EVar "e2"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "ELet" PWild PWild (PVar "pat") PWild (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets"))) (EVar "e2"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EApp (EApp (EVar "collectBinds") (EVar "binds")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EDictApp "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "lets")))) (EVar "body"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EApp (EVar "block") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "lets")) (EVar "stmts"))) (clause (PWild PWild PWild PWild) (EVar "unseenTable"))) (lgb "under" (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "grown") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "memo")) (EApp (EApp (EVar "entriesBelow") (EApp (EVar "listLen") (EVar "lets"))) (EFieldAccess (EVar "memo") "value")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "grown")) (EVar "e")))))) (lgb "definition" (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EBlock (DoLet false false (PVar "position") (EApp (EVar "listLen") (EVar "older"))) (DoExpr (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "position")) (EFieldAccess (EVar "memo") "value")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "aside") (EFieldAccess (EVar "memo") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "memo")) (EApp (EApp (EVar "entriesBelow") (EVar "position")) (EVar "aside")))) (DoLet false false (PVar "table") (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "older")) (EVar "rhs"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "IdMap.union") (EApp (EApp (EVar "entriesBelow") (EVar "position")) (EFieldAccess (EVar "memo") "value"))) (EVar "aside"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "memo")) (EIf (EBinOp ">" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "position")) (EVar "table")) (EVar "found")) (EVar "found")))) (DoExpr (EVar "table")))))))) (arm PWild () (EVar "unseenTable"))))) (lgb "arm" (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "scrut") (PCon "Arm" (PCon "PVar" (PVar "x") PWild PWild) (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EDictApp "flatMap") (EVar "guardBoundNames")) (EVar "guards"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "scrut"))) (EVar "lets")))) (EVar "rhs"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") PWild (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EApp (EApp (EVar "shadowed") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "guardBoundNames")) (EVar "guards")) (EApp (EVar "patBoundNames") (EVar "pat")))) (EVar "lets"))) (EVar "rhs")))) (lgb "block" (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "grown") (PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EApp (EApp (EApp (EVar "under") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EVar "grown")) (EVar "e"))) (clause ((PVar "fuel") (PVar "memo") (PVar "lets") (PVar "grown") (PCons (PVar "s") (PAs "rest" (PCons PWild PWild)))) (EApp (EApp (EApp (EApp (EApp (EVar "block") (EVar "fuel")) (EVar "memo")) (EVar "lets")) (EApp (EApp (EVar "stmtScope") (EVar "s")) (EVar "grown"))) (EVar "rest"))) (clause (PWild PWild PWild PWild PWild) (EVar "unseenTable")))) (EBlock (DoLet false false (PVar "fuel") (EApp (EVar "Ref") (ELit (LInt 20000)))) (DoLet false false (PVar "memo") (EApp (EVar "Ref") (EVar "IdMap.empty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "memo")) (EVar "lets0")) (EVar "e0"))))))
(DTypeSig false "entriesBelow" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Reading"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Reading"))))))
(DFunDef false "entriesBelow" ((PVar "position") (PVar "memo")) (EMatch (EApp (EApp (EVar "IdMap.split") (EVar "position")) (EVar "memo")) (arm (PTuple (PVar "below") PWild PWild) () (EVar "below"))))
(DTypeSig false "appendSpine" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))))
(DFunDef false "appendSpine" ((PVar "env") (PVar "lets") (PVar "e0") (PVar "rest0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e")) (PVar "rest")) (EApp (EApp (EVar "go") (EVar "e")) (EVar "rest"))) (clause ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild) (PVar "rest")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "b")) (EVar "rest")) (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "b")) (EApp (EApp (EVar "go") (EVar "a")) (EVar "rest")) (EApp (EApp (EVar "go") (EVar "a")) (EBinOp "::" (EVar "b") (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "e") (PVar "rest")) (ETuple (EVar "e") (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "e0")) (EVar "rest0"))))
(DTypeSig false "exactString" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "exactString" ((PVar "env") (PVar "lets") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EVar "s"))) (clause ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EMatch (ETuple (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PVar "y"))) () (EApp (EVar "Some") (EBinOp "++" (EVar "x") (EVar "y")))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EVar "go") (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild))) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "underAnnotation" (TyFun (TyCon "Param") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "Shown")) (TyApp (TyCon "Option") (TyCon "Shown"))))))
(DFunDef false "underAnnotation" ((PVar "top") (PCon "TyQual" PWild PWild PWild) (PCon "Some" (PCon "Shown" (PVar "q") PWild))) (EIf (EApp (EVar "authIsTop") (EApp (EApp (EVar "authInOrder") (EVar "top")) (EVar "q"))) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "underAnnotation" (PWild PWild (PVar "shown")) (EVar "shown"))
(DTypeSig false "emptyString" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "emptyString" ((PVar "env") (PVar "lets") (PVar "e")) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "s")) () (EBinOp "==" (EVar "s") (ELit (LString "")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "varAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Shown")))))))
(DFunDef false "varAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "letAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")) (EVar "rhs")) (EVar "older")) (arm (PCon "Some" (PVar "q")) () (EApp (EVar "Some") (EVar "q"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "scopedAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x"))))) (arm (PCon "Some" (PTuple (PCon "AOpaque") PWild)) () (EVar "None")) (arm (PCon "Some" (PTuple (PCon "AParam") PWild)) () (EApp (EApp (EApp (EApp (EVar "scopedAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "typedAuthority") (EVar "top")) (EVar "env")) (EVar "x")))))
(DTypeSig false "letAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "Option") (TyCon "Shown")))))))))
(DFunDef false "letAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "x") (PVar "rhs") (PVar "older")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EVar "env") "aeOuter")) (DoLet false false (PVar "position") (EApp (EVar "listLen") (EVar "older"))) (DoLet false false (PVar "key") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "position")) (EIf (EFieldAccess (EVar "env") "aeStringsOnly") (ELit (LInt 1)) (ELit (LInt 0))))) (DoExpr (EIf (EBinOp ">=" (EVar "position") (EFieldAccess (EVar "outer") "olCount")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "outer") "olNested"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "aside") (EUnOp "!" (EFieldAccess (EVar "outer") "olNested"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olNested")) (EApp (EApp (EVar "keysBelow") (EBinOp "*" (ELit (LInt 2)) (EVar "position"))) (EVar "aside")))) (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "lets")))) (EVar "env"))) (EVar "older")) (EVar "rhs"))) (DoLet false false (PVar "below") (EApp (EApp (EVar "keysBelow") (EBinOp "*" (ELit (LInt 2)) (EVar "position"))) (EUnOp "!" (EFieldAccess (EVar "outer") "olNested")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olNested")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "key")) (EVar "q")) (EApp (EApp (EVar "IdMap.union") (EVar "below")) (EVar "aside"))))) (DoExpr (EVar "q"))))) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "outer") "olRead"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "since") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "take") (EBinOp "-" (EFieldAccess (EVar "outer") "olCount") (EVar "position"))) (EFieldAccess (EVar "outer") "olLets")))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "untyped") (EVar "since")) (ERecordUpdate (EVar "env") ((fa "aeVarType" (EFieldAccess (EVar "outer") "olVarType")))))) (DoLet false false (PVar "aside") (EUnOp "!" (EFieldAccess (EVar "outer") "olNested"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olNested")) (EVar "IdMap.empty"))) (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (ERecordUpdate (EVar "inner") ((fa "aeOuter" (ERecordUpdate (EVar "outer") ((fa "olLets" (EVar "older")) (fa "olCount" (EVar "position")) (fa "olVarType" (EFieldAccess (EVar "inner") "aeVarType")))))))) (EVar "older")) (EVar "rhs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olNested")) (EVar "aside"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olRead")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "key")) (EVar "q")) (EUnOp "!" (EFieldAccess (EVar "outer") "olRead"))))) (DoExpr (EVar "q")))))))))
(DTypeSig false "untyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "AlphaEnv") (TyCon "AlphaEnv"))))
(DFunDef false "untyped" ((PVar "names") (PVar "env")) (ERecordUpdate (EVar "env") ((fa "aeVarType" (ELam ((PVar "x")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "names")) (EVar "None") (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x"))))))))
(DTypeSig false "fieldType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "fieldType" ((PVar "env") (PVar "lets") (PVar "receiver") (PVar "f")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "receiverType") (EVar "env")) (EVar "lets")) (EVar "receiver"))) (ELam ((PVar "ty")) (EApp (EApp (EFieldAccess (EVar "env") "aeFieldType") (EVar "ty")) (EVar "f")))))
(DTypeSig false "receiverType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "receiverType" ((PVar "env") (PVar "lets")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild) (PCon "EVarAt" (PVar "x") PWild) (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EApp (EApp (EVar "nameType") (EVar "env")) (EVar "lets")) (EVar "x"))) (clause ((PCon "EFieldAccess" (PVar "r") (PVar "f") PWild)) (EApp (EApp (EApp (EApp (EVar "fieldType") (EVar "env")) (EVar "lets")) (EVar "r")) (EVar "f"))) (clause (PWild) (EVar "None")))) (EVar "go")))
(DTypeSig false "nameType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "nameType" ((PVar "env") (PVar "lets") (PVar "x")) (EMatch (ETuple (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x")) (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets"))) (arm (PTuple PWild (PCon "Some" (PTuple (PCon "AOpaque") PWild))) () (EVar "None")) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older")))) () (EMatch (EApp (EApp (EApp (EVar "receiverType") (EApp (EApp (EVar "untyped") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "lets")))) (EVar "env"))) (EVar "older")) (EVar "rhs")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "Some") (EVar "ty"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "scopeType") (EVar "env")) (EVar "lets")) (EVar "x"))))) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PCon "AParam") PWild))) () (EApp (EApp (EApp (EVar "scopeType") (EVar "env")) (EVar "lets")) (EVar "x"))) (arm (PTuple (PVar "ty") PWild) () (EVar "ty"))))
(DTypeSig false "scopeType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "scopeType" ((PVar "env") (PVar "lets") (PVar "x")) (EMatch (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "Some") (EVar "ty"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EVar "env") "aeOuter")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "entryDepth") (EVar "x")) (EVar "lets")) (EApp (EApp (EVar "entryDepth") (EVar "x")) (EFieldAccess (EVar "outer") "olAllLets"))) (arm (PTuple (PCon "Some" (PVar "here")) (PCon "Some" (PVar "there"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "here") (EVar "there")) (EBinOp "<" (EVar "here") (EFieldAccess (EVar "outer") "olCount"))))) (EApp (EFieldAccess (EVar "outer") "olAllTypes") (EVar "x"))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "entryDepth" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "entryDepth" ((PVar "x") (PVar "lets")) (EApp (EApp (EVar "mapOption") (ELam ((PVar "found")) (EApp (EVar "listLen") (EApp (EVar "snd") (EVar "found"))))) (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets"))))
(DTypeSig false "boundSince" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "boundSince" (PWild (PList)) (EListLit))
(DFunDef false "boundSince" ((PVar "x") (PCons (PVar "entry") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "entry")) (EVar "x")) (EListLit (EVar "entry")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "scopedAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Shown")))))))
(DFunDef false "scopedAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "x")) (EApp (EApp (EApp (EVar "typeShown") (EVar "top")) (EVar "env")) (EApp (EApp (EApp (EVar "scopeType") (EVar "env")) (EVar "lets")) (EVar "x"))))
(DTypeSig false "typedAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Shown"))))))
(DFunDef false "typedAuthority" ((PVar "top") (PVar "env") (PVar "x")) (EApp (EApp (EApp (EVar "typeShown") (EVar "top")) (EVar "env")) (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x"))))
(DTypeSig false "typeShown" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Shown"))))))
(DFunDef false "typeShown" ((PVar "top") (PVar "env") (PVar "known")) (EApp (EApp (EVar "$core.andThen") (EVar "known")) (ELam ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" PWild (PVar "q")) ((GBool (EApp (EApp (EVar "qualifierKept") (EVar "env")) (EVar "ty")))) (EApp (EVar "Some") (EApp (EApp (EVar "notSeen") (EVar "q")) (EApp (EApp (EVar "qualifierIn") (EVar "top")) (EVar "q"))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "qualifierKept" (TyFun (TyCon "AlphaEnv") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "qualifierKept" ((PVar "env") (PVar "ty")) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "env") "aeStringsOnly")) (EApp (EVar "qualifiedString") (EVar "ty"))))
(DTypeSig false "letInScope" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "Option") (TyTuple (TyCon "AlphaBinder") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))))
(DFunDef false "letInScope" (PWild (PList)) (EVar "None"))
(DFunDef false "letInScope" ((PVar "x") (PCons (PTuple (PVar "n") (PVar "e")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "x")) (EApp (EVar "Some") (ETuple (EVar "e") (EVar "rest"))) (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "rest"))))
(DTypeSig false "joinBranches" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Shown"))) (TyApp (TyCon "Option") (TyCon "Shown"))))
(DFunDef false "joinBranches" ((PList)) (EVar "None"))
(DFunDef false "joinBranches" ((PList (PVar "q"))) (EVar "q"))
(DFunDef false "joinBranches" ((PCons (PVar "q") (PVar "rest"))) (EMatch (ETuple (EVar "q") (EApp (EVar "joinBranches") (EVar "rest"))) (arm (PTuple (PCon "Some" (PCon "Shown" (PVar "a") (PVar "stopsA"))) (PCon "Some" (PCon "Shown" (PVar "b") (PVar "stopsB")))) () (EBlock (DoLet false false (PVar "joined") (EApp (EVar "authWidenValue") (EApp (EApp (EVar "authJoin") (EVar "a")) (EVar "b")))) (DoLet false false (PVar "lost") (EBinOp "++" (EApp (EApp (EApp (EVar "absorbedStops") (ELam ((PVar "m")) (EVar "m"))) (EVar "a")) (EVar "joined")) (EApp (EApp (EApp (EVar "absorbedStops") (ELam ((PVar "m")) (EVar "m"))) (EVar "b")) (EVar "joined")))) (DoLet false false (PVar "stops") (EApp (EApp (EApp (EMethodRef "fold") (EVar "eitherStops")) (EApp (EApp (EVar "eitherStops") (EVar "stopsA")) (EVar "stopsB"))) (EVar "lost"))) (DoLet false false (PVar "covered") (EBinOp "||" (EApp (EApp (EVar "authCoversSpelling") (EVar "a")) (EVar "joined")) (EApp (EApp (EVar "authCoversSpelling") (EVar "b")) (EVar "joined")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "Shown") (EVar "joined")) (ERecordUpdate (EVar "stops") ((fa "stBound" (EBinOp "||" (EFieldAccess (EVar "stops") "stBound") (EVar "covered")))))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "collectBinds" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "collectBinds" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "collectBinds" ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "acc")) (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PList) (PVar "rhs"))) () (EApp (EApp (EVar "collectBinds") (EVar "rest")) (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "ALet") (EVar "rhs"))) (EVar "acc")))) (arm PWild () (EApp (EApp (EVar "collectBinds") (EVar "rest")) (EVar "acc")))))
