# META
source_lines=785
stages=DESUGAR,MARK
# SOURCE
-- Scoped effect collection. A capture observes performed rows without solving
-- them; inference allowances and signature constraints belong to the checker.
import types.effect_rows.{EffRow(..), Effvar, collectRows}
import types.effect_domain.{
  Param(..), canonParam, productPrimaryLift, domainKey, orderKey
}
import types.effect_authority.{
  Authority(..), authJoin, authTop, authExtend, authAppend, authWidenValue,
  authDomainTop, authInOrder, authIsTop, authRetag, authHoldSuffix
}
import types.repr.{Mono(..), normalize}
import frontend.ast.{
  Expr(..), Lit(..), Pat(..), Arm(..), Guard(..), LetBind(..), FunClause(..),
  DoStmt(..), Ty(..), TyConOrigin(..), patBoundNames, sameTyConHead,
  preludeQualified
}
import support.util.{
  listLen, reverseL, mapOption, anyList, filterList, splitOnChar, isNonEmptyL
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
    olRead = Ref IdMap.empty,
    olSeen = Ref IdMap.empty,
  }
  match alphaSyntax top { env | aeOuter = outer } lets e
    Some q => q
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
export data OuterLets = OuterLets {
  olLets : List (String, AlphaBinder),
  olCount : Int,
  olVarType : String -> Option Mono,
  olRead : Ref (Map Int (Option Authority)),
  olSeen : Ref (Map Int (List Reading)),
}

export
noOuterLets : OuterLets
noOuterLets = OuterLets {
  olLets = [],
  olCount = 0,
  olVarType = _ => None,
  olRead = Ref IdMap.empty,
  olSeen = Ref IdMap.empty,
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
  Option Authority
alphaSyntax top env lets (ELoc _ e) = alphaSyntax top env lets e
alphaSyntax top env lets (EDoOrigin _ e) = alphaSyntax top env lets e
alphaSyntax top env lets (EAnnot e ty) =
  underAnnotation top ty (alphaSyntax top env lets e)
alphaSyntax top env lets (EHeadAnnot e ty) =
  underAnnotation top ty (alphaSyntax top env lets e)
alphaSyntax top _ _ (ELit (LString s)) = Some (literalAuthority top s)
alphaSyntax top env lets (e@(EBinOp op a b _))
  | op == "++" = appendAuthority True top env lets e a b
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
  typeQualifier top env (fieldType env lets r f)
alphaSyntax top env lets (ELet _ _ (PVar x _ _) e1 e2) =
  alphaSyntax top (untyped [x] env) ((x, ALet e1) :: lets) e2
alphaSyntax top env lets (ELet _ _ pat _ e2) =
  alphaUnder top env lets (patBoundNames pat) e2
alphaSyntax top env lets (ELetGroup binds body) =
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
  Option Authority
blockAuthority top env lets0 xs0 = go lets0 xs0
  where
    go lets [DoExpr e] = alphaSyntax top (untyped (blockNames xs0) env) lets e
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
  Option Authority
armAuthority top env lets scrut (Arm (PVar x _ _) guards rhs) =
  alphaUnder
    top
    (untyped [x] env)
    ((x, ALet scrut) :: lets)
    (flatMap guardBoundNames guards)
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
  Option Authority
alphaUnder top env lets names body =
  alphaSyntax top env (shadowed names lets) body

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

-- An append `a ++ b`, which is [e].  [judged]: it is not an operand of
-- another append, so what it comes to is held to the text the whole of it
-- shows (`heldToSeen`); the appends among its operands are read without that.
appendAuthority : Bool ->
  Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  Expr ->
  Expr ->
  Expr ->
  Option Authority
appendAuthority judged top env lets e a b = match exactString env lets e
  Some s => Some (literalAuthority top s)
  None =>
    let q =
      if emptyString env lets a then
        operandAuthority top env lets b
      else if emptyString env lets b then
        operandAuthority top env lets a
      else
        concatAuthority top env lets a b
    if judged && prefixShaped top then
      mapOption (heldToSeen (seenText env lets e)) q
    else
      q

-- An operand of an append: one that is itself an append is part of the text
-- its parent was judged on.
operandAuthority : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  Expr ->
  Option Authority
operandAuthority top env lets e0 = go e0
  where
    go (ELoc _ e) = go e
    go (e@(EBinOp op a b _))
      | op == "++" = appendAuthority False top env lets e a b
    -- Every other form is read as a value of its own.
    -- lint-disable-next-line rule-walker-wildcard
    go e = alphaSyntax top env lets e

prefixShaped : Param -> Bool
prefixShaped (PPrefix _ | PPath _ | PProgram _ | PProduct _) = True
prefixShaped (PUnit | PSet _) = False

-- In a prefix-shaped domain a justified constant left prefix bounds the
-- whole: a suffix the abstraction knows exactly is appended (`authAppend`),
-- any other extends the left operand to the pattern it begins (`authExtend`).
-- A right operand that is not one exact text is applied by what it shows
-- (`seenParts`, `applyParts`), so `"a/" ++ ("b/" ++ name)` is within
-- `"a/b/*"`.
-- A left operand that is an authority variable extends to its domain's top.
-- In the Set domain appending changes the member, so the result is top.
concatAuthority : Param ->
  AlphaEnv ->
  List (String, AlphaBinder) ->
  Expr ->
  Expr ->
  Option Authority
concatAuthority top env lets a b
  | prefixShaped top = match exactString env lets b
    Some s =>
      let (base, run) = literalRun env lets a s
      mapOption (authAppend run) (operandAuthority top env lets base)
    None =>
      mapOption
        (applyParts (seenParts env lets b))
        (operandAuthority top env lets a)
  | otherwise = None

-- The text a right operand is seen to begin with is appended, and its first
-- part not seen extends; the texts after that part are the whole value's,
-- which the whole value is held to (`heldToSeen`).
applyParts : List (Option String) -> Authority -> Authority
applyParts [] q = q
applyParts ((Some s) :: rest) q = applyParts rest (authAppend s q)
applyParts (None :: _) q = authExtend q

-- A string as the checker sees it from left to right: the texts it is seen
-- to hold (`Some`), and between them the parts it does not see (`None`).
-- Read through an append, an annotation, an interpolated part and a `let`
-- of the same body; a branch is a part not seen, whose own text
-- `seenTable` reads.  The names it follows are bounded in number, so a
-- definition that mentions another twice costs no more than its text.
seenParts : AlphaEnv ->
  List (String, AlphaBinder) ->
  Expr ->
  List (Option String)
seenParts env lets0 e0 =
  let fuel = Ref 64
  mergeParts (go fuel lets0 e0)
  where
    go _ _ (ELit (LString s)) = [Some s]
    go _ _ (ELit (LChar c)) = [Some c]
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
    -- Any other form is a part the checker does not see.
    go _ _ (ELit _ | ELam _ _ | EUnOp _ _ _ | EInfix _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ESection _ | EIndex _ _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EMethodAt _ _ _ | ENumLit _ _ _ | EWideLit _ _ _ _ | EApp _ _ | EBinOp _ _ _ _ | EBinOp _ _ _ _ | ELet _ _ _ _ _ | ELetGroup _ _ | EBlock _ | EIf _ _ _ | EMatch _ _ | EFieldAccess _ _ _) =
      [None]
    named fuel lets x = match letInScope x lets
      Some (ALet rhs, older) =>
        if fuel.value <= 0 then
          [None]
        else
          fuel := fuel.value - 1
          go fuel older rhs
      _ => [None]

-- Adjacent texts are one text, and adjacent unseen parts one part.
mergeParts : List (Option String) -> List (Option String)
mergeParts ((Some "") :: rest) = mergeParts rest
mergeParts ((Some s) :: (Some t) :: rest) = mergeParts (Some (s ++ t) :: rest)
mergeParts (None :: None :: rest) = mergeParts (None :: rest)
mergeParts (None :: (Some "") :: rest) = mergeParts (None :: rest)
mergeParts (part :: rest) = part :: mergeParts rest
mergeParts [] = []

-- ── the text a value shows ────────────────────────────────
-- An authority held to what the text of its value shows after the first
-- part of it the checker does not see: a `..` component, and a `/`, which a
-- program name's pattern does not keep.  The appends of a value are judged
-- one suffix at a time (`authAppend`), which sees a `..` written whole in one
-- literal run; this reads the whole value at once, so a `..` whose halves
-- stand in two operands is seen whatever is between them: an annotation, a
-- `let`, a branch, a parenthesis.  An exact element is left as it is: its
-- order reads the `..` in it.
heldToSeen : Reading -> Authority -> Authority
heldToSeen seen q =
  let dotted =
    if climbedIn seen || any (== twoDots) (endsOf seen) then
      authHoldSuffix ".." q
    else
      q
  if slashedIn seen then authHoldSuffix "/" dotted else dotted

seenText : AlphaEnv -> List (String, AlphaBinder) -> Expr -> Reading
seenText env lets e = entryAt startState (seenTable env lets e)

-- A text read from one state: the states it may be left in, whether a `..`
-- component was closed on the way, and whether a `/` was read.  A state says
-- what the component being read holds so far: nothing, `.`, `..` or other
-- text; `exactFrom` and above are the same four while the text is exact from
-- the value's start, where nothing is counted, and `startState` is the start
-- itself.  The edge of a seen text counts as a component's edge, as it does
-- for a written suffix (`climbsBack`), and a lone `.` beside a part not seen
-- is not half a `..`.
data Reading = Reading (List Int) Bool Bool

endsOf : Reading -> List Int
endsOf (Reading ends _ _) = ends

climbedIn : Reading -> Bool
climbedIn (Reading _ climbed _) = climbed

slashedIn : Reading -> Bool
slashedIn (Reading _ _ slashed) = slashed

-- A reading from each state, by the state's number.
-- lint-disable-next-line rule-list-as-set
readingOf : (Int -> Reading) -> List Reading
readingOf f = map f [0, 1, 2, 3, 4, 5, 6, 7, 8]

twoDots : Int
twoDots = 2

exactFrom : Int
exactFrom = 4

startState : Int
startState = 8

entryAt : Int -> List Reading -> Reading
entryAt _ [] = Reading [] False False
entryAt 0 (x :: _) = x
entryAt n (_ :: rest) = entryAt (n - 1) rest

-- A component that held [k] so far, after [c] more of it.
stepComponent : Int -> String -> Int
stepComponent k "" = k
stepComponent 0 "." = 1
stepComponent 0 ".." = 2
stepComponent 1 "." = 2
stepComponent _ _ = 3

-- A literal text: each `/` ends a component, and closes a `..` one.
readText : String -> List Reading
readText "" = readingOf (st => Reading [st] False False)
readText s = readingOf (st =>
  let exact = st >= exactFrom
  let k0 = if st == startState then 0 else if exact then st - exactFrom else st
  match splitOnChar '/' s
    first :: rest =>
      let (k, climbed) =
        fold
          (acc c => (stepComponent 0 c, snd acc || fst acc == twoDots))
          (stepComponent k0 first, False)
          rest
      if exact then
        Reading [k + exactFrom] False False
      else
        Reading [k] climbed (isNonEmptyL rest)
    [] => Reading [st] False False)

-- A part the checker does not see: a `..` before it is closed, and what
-- follows starts a component.  The exact text ends here.
readUnseen : List Reading
readUnseen = readingOf (st => Reading [0] (st == twoDots) False)

readThen : List Reading -> List Reading -> List Reading
readThen first second = readingOf (st =>
  let before = entryAt st first
  let after = map (mid => entryAt mid second) (endsOf before)
  mergeReadings (climbedIn before) (slashedIn before) after)

-- One of several texts.  At the value's start each is exact in itself; after
-- an exact text a branch ends it, as it does for `alphaSyntax`.
readOneOf : List (List Reading) -> List Reading
readOneOf [] = readUnseen
readOneOf branches = readingOf (st =>
  let from = if st == startState || st < exactFrom then st else st - exactFrom
  mergeReadings False False (map (entryAt from) branches))

mergeReadings : Bool -> Bool -> List Reading -> Reading
mergeReadings climbed slashed outs =
  Reading
    (filterList
      (st => any (== st) (flatMap endsOf outs))
      [0, 1, 2, 3, 4, 5, 6, 7, 8])
    (climbed || anyList climbedIn outs)
    (slashed || anyList slashedIn outs)

-- The reading of [e0], through the forms `alphaSyntax` reads a value
-- through.  A definition of the enclosing scope is read once (`olSeen`), and
-- the walk is bounded, past which a part is one the checker does not see.
seenTable : AlphaEnv -> List (String, AlphaBinder) -> Expr -> List Reading
seenTable env lets0 e0 =
  let fuel = Ref 4000
  go fuel lets0 e0
  where
    go fuel lets e =
      if fuel.value <= 0 then
        readUnseen
      else
        fuel := fuel.value - 1
        walk fuel lets e
    walk _ _ (ELit (LString s)) = readText s
    walk _ _ (ELit (LChar c)) = readText c
    walk fuel lets (ELoc _ e) = go fuel lets e
    walk fuel lets (EDoOrigin _ e) = go fuel lets e
    walk fuel lets (EAnnot e _) = go fuel lets e
    walk fuel lets (EHeadAnnot e _) = go fuel lets e
    walk fuel lets (EBinOp op a b _)
      | op == "++" = readThen (go fuel lets a) (go fuel lets b)
    walk fuel lets (EApp f x)
      | displayHead env lets f = go fuel lets x
    walk fuel lets (EVar x) = named fuel lets x
    walk fuel lets (ERef x _) = named fuel lets x
    walk fuel lets (EVarAt x _) = named fuel lets x
    walk fuel lets (EDictAt x _ _) = named fuel lets x
    walk fuel lets (EIf _ t f) = readOneOf [go fuel lets t, go fuel lets f]
    walk fuel lets (EMatch scrut arms) =
      readOneOf (map (arm fuel lets scrut) arms)
    walk fuel lets (ELet _ _ (PVar x _ _) e1 e2) =
      go fuel ((x, ALet e1) :: lets) e2
    walk fuel lets (ELet _ _ pat _ e2) =
      go fuel (shadowed (patBoundNames pat) lets) e2
    walk fuel lets (ELetGroup binds body) =
      go
        fuel
        (collectBinds binds (shadowed (flatMap letBindName binds) lets))
        body
    walk fuel lets (EBlock stmts) = block fuel lets stmts
    -- Any other form is a part the checker does not see.
    -- lint-disable-next-line rule-walker-wildcard
    walk _ _ _ = readUnseen
    named fuel lets x = match letInScope x lets
      Some (ALet rhs, older) => bound fuel (listLen older) older rhs
      _ => readUnseen
    bound fuel position older rhs =
      let outer = env.aeOuter
      if position >= outer.olCount then
        go fuel older rhs
      else match IdMap.get position outer.olSeen.value
        Some known => known
        None =>
          let reading = go fuel older rhs
          outer.olSeen := IdMap.insert position reading outer.olSeen.value
          reading
    arm fuel lets scrut (Arm (PVar x _ _) guards rhs) =
      go
        fuel
        (shadowed (flatMap guardBoundNames guards) ((x, ALet scrut) :: lets))
        rhs
    arm fuel lets _ (Arm pat guards rhs) =
      go
        fuel
        (shadowed (flatMap guardBoundNames guards ++ patBoundNames pat) lets)
        rhs
    block fuel lets [DoExpr e] = go fuel lets e
    block fuel lets (s :: rest@(_ :: _)) = block fuel (stmtScope s lets) rest
    block _ _ _ = readUnseen

-- The operand a run of literal suffixes is appended to, and the run joined:
-- `(x ++ "/.") ++ "./b"` is `x` and `"/../b"`.  A suffix is judged as the
-- whole text the program appends, so a `..` closed across two literals is
-- seen, and a `"."` between two parts the checker cannot see is not one.
literalRun : AlphaEnv ->
  List (String, AlphaBinder) ->
  Expr ->
  String ->
  (Expr, String)
literalRun env lets e0 run0 = go e0 run0
  where
    go (ELoc _ e) run = go e run
    go (e@(EBinOp op a b _)) run
      | op == "++" = match exactString env lets b
        Some s => go a (s ++ run)
        None => (e, run)
    go e run = (e, run)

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
underAnnotation : Param -> Ty -> Option Authority -> Option Authority
underAnnotation top (TyQual _ _ _) (Some q)
  | authIsTop (authInOrder top q) = None
underAnnotation _ _ q = q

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
  Option Authority
varAuthority top env lets x = match letInScope x lets
  Some (ALet rhs, older) => match letAuthority top env lets x rhs older
    Some q => Some q
    None => typedAuthority top env x
  Some (AOpaque, _) => None
  Some (AParam, _) => typedAuthority top env x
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
  Option Authority
letAuthority top env lets x rhs older =
  let outer = env.aeOuter
  let position = listLen older
  let key = 2 * position + (if env.aeStringsOnly then 1 else 0)
  if position >= outer.olCount then
    alphaSyntax top (untyped (map fst (boundSince x lets)) env) older rhs
  else match IdMap.get key !outer.olRead
    Some known => known
    None =>
      let since = map fst (take (outer.olCount - position) outer.olLets)
      let q =
        alphaSyntax
          top
          (untyped since { env | aeVarType = outer.olVarType })
          older
          rhs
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
    receiverType (untyped (map fst (boundSince x lets)) env) older rhs
  (ty, _) => ty

-- The entries of [lets] from the innermost through the one that binds [x].
boundSince : String -> List (String, AlphaBinder) -> List (String, AlphaBinder)
boundSince _ [] = []
boundSince x (entry :: rest)
  | fst entry == x = [entry]
  | otherwise = entry :: boundSince x rest

typedAuthority : Param -> AlphaEnv -> String -> Option Authority
typedAuthority top env x = typeQualifier top env (env.aeVarType x)

-- The authority a checked type states, where it states one.
typeQualifier : Param -> AlphaEnv -> Option Mono -> Option Authority
typeQualifier top env known = do
  ty <- known
  match normalize ty
    TQual _ q if qualifierKept env ty => Some (qualifierIn top q)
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
-- join is a value's, so past the cap it is widened (`authWidenValue`).
joinBranches : List (Option Authority) -> Option Authority
joinBranches [] = None
joinBranches [q] = q
joinBranches (q :: rest) = match (q, joinBranches rest)
  (Some a, Some b) => Some (authWidenValue (authJoin a b))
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
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authJoin" false) (mem "authTop" false) (mem "authExtend" false) (mem "authAppend" false) (mem "authWidenValue" false) (mem "authDomainTop" false) (mem "authInOrder" false) (mem "authIsTop" false) (mem "authRetag" false) (mem "authHoldSuffix" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "Lit" true) (mem "Pat" true) (mem "Arm" true) (mem "Guard" true) (mem "LetBind" true) (mem "FunClause" true) (mem "DoStmt" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "patBoundNames" false) (mem "sameTyConHead" false) (mem "preludeQualified" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false) (mem "mapOption" false) (mem "anyList" false) (mem "filterList" false) (mem "splitOnChar" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "recordEffect" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordEffect" (PWild (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "recordEffect" ((PVar "ambient") (PVar "row")) (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EBinOp "::" (EVar "row") (EUnOp "!" (EVar "ambient")))))
(DTypeSig true "captureEffects" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyTuple (TyVar "a") (TyCon "EffRow"))))))
(DFunDef false "captureEffects" ((PVar "ambient") (PVar "makeJoin") (PVar "body")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EListLit))) (DoLet false false (PVar "result") (EApp (EVar "body") (ELit LUnit))) (DoLet false false (PVar "performed") (EApp (EApp (EVar "collectRows") (EVar "makeJoin")) (EApp (EVar "reverseL") (EUnOp "!" (EVar "ambient"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EVar "saved"))) (DoExpr (ETuple (EVar "result") (EVar "performed")))))
(DTypeSig true "alphaOf" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Authority")))))))
(DFunDef false "alphaOf" ((PVar "top") (PVar "env") (PVar "lets") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "outer") (ERecordCreate "OuterLets" ((fa "olLets" (EVar "lets")) (fa "olCount" (EApp (EVar "listLen") (EVar "lets"))) (fa "olVarType" (EFieldAccess (EVar "env") "aeVarType")) (fa "olRead" (EApp (EVar "Ref") (EVar "IdMap.empty"))) (fa "olSeen" (EApp (EVar "Ref") (EVar "IdMap.empty")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (ERecordUpdate (EVar "env") ((fa "aeOuter" (EVar "outer"))))) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "q")) () (EVar "q")) (arm (PCon "None") () (EApp (EApp (EVar "typeAuthority") (EVar "top")) (EVar "ty")))))))
(DData Public "AlphaEnv" () ((variant "AlphaEnv" (ConNamed (field "aeVarType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (field "aeFieldType" (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))) (field "aeDisplayIsPrelude" (TyCon "Bool")) (field "aeStringsOnly" (TyCon "Bool")) (field "aeOuter" (TyCon "OuterLets"))))) ())
(DData Abstract "OuterLets" () ((variant "OuterLets" (ConNamed (field "olLets" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))) (field "olCount" (TyCon "Int")) (field "olVarType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (field "olRead" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Authority"))))) (field "olSeen" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Reading")))))))) ())
(DTypeSig true "noOuterLets" (TyCon "OuterLets"))
(DFunDef false "noOuterLets" () (ERecordCreate "OuterLets" ((fa "olLets" (EListLit)) (fa "olCount" (ELit (LInt 0))) (fa "olVarType" (ELam (PWild) (EVar "None"))) (fa "olRead" (EApp (EVar "Ref") (EVar "IdMap.empty"))) (fa "olSeen" (EApp (EVar "Ref") (EVar "IdMap.empty"))))))
(DData Public "AlphaBinder" () ((variant "ALet" (ConPos (TyCon "Expr"))) (variant "AParam" (ConPos)) (variant "AOpaque" (ConPos))) ())
(DTypeSig true "typeAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "Mono") (TyCon "Authority"))))
(DFunDef false "typeAuthority" ((PVar "top") (PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" PWild (PVar "q")) () (EApp (EApp (EVar "qualifierIn") (EVar "top")) (EVar "q"))) (arm PWild () (EApp (EVar "authTop") (EVar "top")))))
(DTypeSig false "qualifierIn" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "qualifierIn" ((PVar "top") (PVar "q")) (EIf (EApp (EApp (EVar "inDomain") (EVar "top")) (EVar "q")) (EApp (EApp (EVar "authRetag") (EVar "top")) (EVar "q")) (EApp (EVar "authTop") (EVar "top"))))
(DTypeSig false "inDomain" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "inDomain" ((PCon "PUnit") PWild) (EVar "True"))
(DFunDef false "inDomain" ((PVar "top") (PVar "q")) (EMatch (EApp (EVar "authDomainTop") (EVar "q")) (arm (PCon "PUnit") () (EVar "True")) (arm (PVar "d") () (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EVar "d")) (EApp (EVar "domainKey") (EVar "top"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "orderKey") (EVar "d")) (EApp (EVar "orderKey") (EVar "top"))) (EBinOp "==" (EApp (EVar "orderKey") (EVar "d")) (ELit (LString ""))))))))
(DTypeSig false "alphaSyntax" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Authority")))))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "underAnnotation") (EVar "top")) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "underAnnotation") (EVar "top")) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e"))))
(DFunDef false "alphaSyntax" ((PVar "top") PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EApp (EApp (EVar "literalAuthority") (EVar "top")) (EVar "s"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PAs "e" (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appendAuthority") (EVar "True")) (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")) (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "alphaSyntax" (PWild PWild PWild (PCon "EBinOp" PWild PWild PWild PWild)) (EVar "None"))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EFieldAccess" (PVar "r") (PVar "f") PWild)) (EApp (EApp (EApp (EVar "typeQualifier") (EVar "top")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "fieldType") (EVar "env")) (EVar "lets")) (EVar "r")) (EVar "f"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EListLit (EVar "x"))) (EVar "env"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e1"))) (EVar "lets"))) (EVar "e2")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELet" PWild PWild (PVar "pat") PWild (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "alphaUnder") (EVar "top")) (EVar "env")) (EVar "lets")) (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "e2")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EApp (EVar "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "env"))) (EApp (EApp (EVar "collectBinds") (EVar "binds")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EVar "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "lets")))) (EVar "body")))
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
(DTypeSig false "blockAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Option") (TyCon "Authority")))))))
(DFunDef false "blockAuthority" ((PVar "top") (PVar "env") (PVar "lets0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "lets") (PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EVar "blockNames") (EVar "xs0"))) (EVar "env"))) (EVar "lets")) (EVar "e"))) (clause ((PVar "lets") (PCons (PVar "s") (PAs "rest" (PCons PWild PWild)))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "stmtScope") (EVar "s")) (EVar "lets"))) (EVar "rest"))) (clause (PWild PWild) (EVar "None")))) (EApp (EApp (EVar "go") (EVar "lets0")) (EVar "xs0"))))
(DTypeSig false "blockNames" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "blockNames" () (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "stmtScope") (EVar "s")) (EListLit))))))
(DTypeSig false "stmtScope" (TyFun (TyCon "DoStmt") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "stmtScope" ((PCon "DoLet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e") PWild) (PVar "lets")) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoLet" PWild PWild (PVar "pat") PWild PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoBind" (PVar "pat") PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoAssign" (PVar "x") PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EListLit (EVar "x"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoExpr" PWild) (PVar "lets")) (EVar "lets"))
(DTypeSig false "armAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Arm") (TyApp (TyCon "Option") (TyCon "Authority"))))))))
(DFunDef false "armAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "scrut") (PCon "Arm" (PCon "PVar" (PVar "x") PWild PWild) (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "alphaUnder") (EVar "top")) (EApp (EApp (EVar "untyped") (EListLit (EVar "x"))) (EVar "env"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "scrut"))) (EVar "lets"))) (EApp (EApp (EVar "flatMap") (EVar "guardBoundNames")) (EVar "guards"))) (EVar "rhs")))
(DFunDef false "armAuthority" ((PVar "top") (PVar "env") (PVar "lets") PWild (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "alphaUnder") (EVar "top")) (EVar "env")) (EVar "lets")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "guardBoundNames")) (EVar "guards")) (EApp (EVar "patBoundNames") (EVar "pat")))) (EVar "rhs")))
(DTypeSig false "guardBoundNames" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardBoundNames" ((PCon "GBool" PWild)) (EListLit))
(DFunDef false "guardBoundNames" ((PCon "GBind" (PVar "pat") PWild)) (EApp (EVar "patBoundNames") (EVar "pat")))
(DTypeSig false "alphaUnder" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Authority"))))))))
(DFunDef false "alphaUnder" ((PVar "top") (PVar "env") (PVar "lets") (PVar "names") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EApp (EApp (EVar "shadowed") (EVar "names")) (EVar "lets"))) (EVar "body")))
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
(DTypeSig false "appendAuthority" (TyFun (TyCon "Bool") (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Authority"))))))))))
(DFunDef false "appendAuthority" ((PVar "judged") (PVar "top") (PVar "env") (PVar "lets") (PVar "e") (PVar "a") (PVar "b")) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EApp (EApp (EVar "literalAuthority") (EVar "top")) (EVar "s")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "q") (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "operandAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "b")) (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "b")) (EApp (EApp (EApp (EApp (EVar "operandAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "concatAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "a")) (EVar "b"))))) (DoExpr (EIf (EBinOp "&&" (EVar "judged") (EApp (EVar "prefixShaped") (EVar "top"))) (EApp (EApp (EVar "mapOption") (EApp (EVar "heldToSeen") (EApp (EApp (EApp (EVar "seenText") (EVar "env")) (EVar "lets")) (EVar "e")))) (EVar "q")) (EVar "q")))))))
(DTypeSig false "operandAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Authority")))))))
(DFunDef false "operandAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PAs "e" (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appendAuthority") (EVar "False")) (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")) (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "e")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e"))))) (EApp (EVar "go") (EVar "e0"))))
(DTypeSig false "prefixShaped" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "prefixShaped" ((POr (PCon "PPrefix" PWild) (PCon "PPath" PWild) (PCon "PProgram" PWild) (PCon "PProduct" PWild))) (EVar "True"))
(DFunDef false "prefixShaped" ((POr (PCon "PUnit") (PCon "PSet" PWild))) (EVar "False"))
(DTypeSig false "concatAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Authority"))))))))
(DFunDef false "concatAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "a") (PVar "b")) (EIf (EApp (EVar "prefixShaped") (EVar "top")) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "b")) (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PTuple (PVar "base") (PVar "run")) (EApp (EApp (EApp (EApp (EVar "literalRun") (EVar "env")) (EVar "lets")) (EVar "a")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "mapOption") (EApp (EVar "authAppend") (EVar "run"))) (EApp (EApp (EApp (EApp (EVar "operandAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "base")))))) (arm (PCon "None") () (EApp (EApp (EVar "mapOption") (EApp (EVar "applyParts") (EApp (EApp (EApp (EVar "seenParts") (EVar "env")) (EVar "lets")) (EVar "b")))) (EApp (EApp (EApp (EApp (EVar "operandAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "a"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "applyParts" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "applyParts" ((PList) (PVar "q")) (EVar "q"))
(DFunDef false "applyParts" ((PCons (PCon "Some" (PVar "s")) (PVar "rest")) (PVar "q")) (EApp (EApp (EVar "applyParts") (EVar "rest")) (EApp (EApp (EVar "authAppend") (EVar "s")) (EVar "q"))))
(DFunDef false "applyParts" ((PCons (PCon "None") PWild) (PVar "q")) (EApp (EVar "authExtend") (EVar "q")))
(DTypeSig false "seenParts" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "seenParts" ((PVar "env") (PVar "lets0") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EListLit (EApp (EVar "Some") (EVar "s")))) (clause (PWild PWild (PCon "ELit" (PCon "LChar" (PVar "c")))) (EListLit (EApp (EVar "Some") (EVar "c")))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EBinOp "++" (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause (PWild PWild (POr (PCon "ELit" PWild) (PCon "ELam" PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "EBlock" PWild) (PCon "EIf" PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EFieldAccess" PWild PWild PWild))) (EListLit (EVar "None")))) (lgb "named" (clause ((PVar "fuel") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EIf (EBinOp "<=" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 0))) (EListLit (EVar "None")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fuel")) (EBinOp "-" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "older")) (EVar "rhs")))))) (arm PWild () (EListLit (EVar "None"))))))) (EBlock (DoLet false false (PVar "fuel") (EApp (EVar "Ref") (ELit (LInt 64)))) (DoExpr (EApp (EVar "mergeParts") (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets0")) (EVar "e0")))))))
(DTypeSig false "mergeParts" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "mergeParts" ((PCons (PCon "Some" (PLit (LString ""))) (PVar "rest"))) (EApp (EVar "mergeParts") (EVar "rest")))
(DFunDef false "mergeParts" ((PCons (PCon "Some" (PVar "s")) (PCons (PCon "Some" (PVar "t")) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EApp (EVar "Some") (EBinOp "++" (EVar "s") (EVar "t"))) (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "None") (PCons (PCon "None") (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EVar "None") (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "None") (PCons (PCon "Some" (PLit (LString ""))) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EVar "None") (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PVar "part") (PVar "rest"))) (EBinOp "::" (EVar "part") (EApp (EVar "mergeParts") (EVar "rest"))))
(DFunDef false "mergeParts" ((PList)) (EListLit))
(DTypeSig false "heldToSeen" (TyFun (TyCon "Reading") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "heldToSeen" ((PVar "seen") (PVar "q")) (EBlock (DoLet false false (PVar "dotted") (EIf (EBinOp "||" (EApp (EVar "climbedIn") (EVar "seen")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "twoDots")))) (EApp (EVar "endsOf") (EVar "seen")))) (EApp (EApp (EVar "authHoldSuffix") (ELit (LString ".."))) (EVar "q")) (EVar "q"))) (DoExpr (EIf (EApp (EVar "slashedIn") (EVar "seen")) (EApp (EApp (EVar "authHoldSuffix") (ELit (LString "/"))) (EVar "dotted")) (EVar "dotted")))))
(DTypeSig false "seenText" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyCon "Reading")))))
(DFunDef false "seenText" ((PVar "env") (PVar "lets") (PVar "e")) (EApp (EApp (EVar "entryAt") (EVar "startState")) (EApp (EApp (EApp (EVar "seenTable") (EVar "env")) (EVar "lets")) (EVar "e"))))
(DData Private "Reading" () ((variant "Reading" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool") (TyCon "Bool")))) ())
(DTypeSig false "endsOf" (TyFun (TyCon "Reading") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "endsOf" ((PCon "Reading" (PVar "ends") PWild PWild)) (EVar "ends"))
(DTypeSig false "climbedIn" (TyFun (TyCon "Reading") (TyCon "Bool")))
(DFunDef false "climbedIn" ((PCon "Reading" PWild (PVar "climbed") PWild)) (EVar "climbed"))
(DTypeSig false "slashedIn" (TyFun (TyCon "Reading") (TyCon "Bool")))
(DFunDef false "slashedIn" ((PCon "Reading" PWild PWild (PVar "slashed"))) (EVar "slashed"))
(DTypeSig false "readingOf" (TyFun (TyFun (TyCon "Int") (TyCon "Reading")) (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "readingOf" ((PVar "f")) (EApp (EApp (EVar "map") (EVar "f")) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)))))
(DTypeSig false "twoDots" (TyCon "Int"))
(DFunDef false "twoDots" () (ELit (LInt 2)))
(DTypeSig false "exactFrom" (TyCon "Int"))
(DFunDef false "exactFrom" () (ELit (LInt 4)))
(DTypeSig false "startState" (TyCon "Int"))
(DFunDef false "startState" () (ELit (LInt 8)))
(DTypeSig false "entryAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyCon "Reading"))))
(DFunDef false "entryAt" (PWild (PList)) (EApp (EApp (EApp (EVar "Reading") (EListLit)) (EVar "False")) (EVar "False")))
(DFunDef false "entryAt" ((PLit (LInt 0)) (PCons (PVar "x") PWild)) (EVar "x"))
(DFunDef false "entryAt" ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "entryAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig false "stepComponent" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "stepComponent" ((PVar "k") (PLit (LString ""))) (EVar "k"))
(DFunDef false "stepComponent" ((PLit (LInt 0)) (PLit (LString "."))) (ELit (LInt 1)))
(DFunDef false "stepComponent" ((PLit (LInt 0)) (PLit (LString ".."))) (ELit (LInt 2)))
(DFunDef false "stepComponent" ((PLit (LInt 1)) (PLit (LString "."))) (ELit (LInt 2)))
(DFunDef false "stepComponent" (PWild PWild) (ELit (LInt 3)))
(DTypeSig false "readText" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "readText" ((PLit (LString ""))) (EApp (EVar "readingOf") (ELam ((PVar "st")) (EApp (EApp (EApp (EVar "Reading") (EListLit (EVar "st"))) (EVar "False")) (EVar "False")))))
(DFunDef false "readText" ((PVar "s")) (EApp (EVar "readingOf") (ELam ((PVar "st")) (EBlock (DoLet false false (PVar "exact") (EBinOp ">=" (EVar "st") (EVar "exactFrom"))) (DoLet false false (PVar "k0") (EIf (EBinOp "==" (EVar "st") (EVar "startState")) (ELit (LInt 0)) (EIf (EVar "exact") (EBinOp "-" (EVar "st") (EVar "exactFrom")) (EVar "st")))) (DoExpr (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s")) (arm (PCons (PVar "first") (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "k") (PVar "climbed")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (ETuple (EApp (EApp (EVar "stepComponent") (ELit (LInt 0))) (EVar "c")) (EBinOp "||" (EApp (EVar "snd") (EVar "acc")) (EBinOp "==" (EApp (EVar "fst") (EVar "acc")) (EVar "twoDots")))))) (ETuple (EApp (EApp (EVar "stepComponent") (EVar "k0")) (EVar "first")) (EVar "False"))) (EVar "rest"))) (DoExpr (EIf (EVar "exact") (EApp (EApp (EApp (EVar "Reading") (EListLit (EBinOp "+" (EVar "k") (EVar "exactFrom")))) (EVar "False")) (EVar "False")) (EApp (EApp (EApp (EVar "Reading") (EListLit (EVar "k"))) (EVar "climbed")) (EApp (EVar "isNonEmptyL") (EVar "rest"))))))) (arm (PList) () (EApp (EApp (EApp (EVar "Reading") (EListLit (EVar "st"))) (EVar "False")) (EVar "False")))))))))
(DTypeSig false "readUnseen" (TyApp (TyCon "List") (TyCon "Reading")))
(DFunDef false "readUnseen" () (EApp (EVar "readingOf") (ELam ((PVar "st")) (EApp (EApp (EApp (EVar "Reading") (EListLit (ELit (LInt 0)))) (EBinOp "==" (EVar "st") (EVar "twoDots"))) (EVar "False")))))
(DTypeSig false "readThen" (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyApp (TyCon "List") (TyCon "Reading")))))
(DFunDef false "readThen" ((PVar "first") (PVar "second")) (EApp (EVar "readingOf") (ELam ((PVar "st")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "entryAt") (EVar "st")) (EVar "first"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (EApp (EApp (EVar "entryAt") (EVar "mid")) (EVar "second")))) (EApp (EVar "endsOf") (EVar "before")))) (DoExpr (EApp (EApp (EApp (EVar "mergeReadings") (EApp (EVar "climbedIn") (EVar "before"))) (EApp (EVar "slashedIn") (EVar "before"))) (EVar "after")))))))
(DTypeSig false "readOneOf" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Reading"))) (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "readOneOf" ((PList)) (EVar "readUnseen"))
(DFunDef false "readOneOf" ((PVar "branches")) (EApp (EVar "readingOf") (ELam ((PVar "st")) (EBlock (DoLet false false (PVar "from") (EIf (EBinOp "||" (EBinOp "==" (EVar "st") (EVar "startState")) (EBinOp "<" (EVar "st") (EVar "exactFrom"))) (EVar "st") (EBinOp "-" (EVar "st") (EVar "exactFrom")))) (DoExpr (EApp (EApp (EApp (EVar "mergeReadings") (EVar "False")) (EVar "False")) (EApp (EApp (EVar "map") (EApp (EVar "entryAt") (EVar "from"))) (EVar "branches"))))))))
(DTypeSig false "mergeReadings" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyCon "Reading")))))
(DFunDef false "mergeReadings" ((PVar "climbed") (PVar "slashed") (PVar "outs")) (EApp (EApp (EApp (EVar "Reading") (EApp (EApp (EVar "filterList") (ELam ((PVar "st")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "st")))) (EApp (EApp (EVar "flatMap") (EVar "endsOf")) (EVar "outs"))))) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8))))) (EBinOp "||" (EVar "climbed") (EApp (EApp (EVar "anyList") (EVar "climbedIn")) (EVar "outs")))) (EBinOp "||" (EVar "slashed") (EApp (EApp (EVar "anyList") (EVar "slashedIn")) (EVar "outs")))))
(DTypeSig false "seenTable" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Reading"))))))
(DFunDef false "seenTable" ((PVar "env") (PVar "lets0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "lets") (PVar "e")) (EIf (EBinOp "<=" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 0))) (EVar "readUnseen") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fuel")) (EBinOp "-" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "fuel")) (EVar "lets")) (EVar "e"))))))) (lgb "walk" (clause (PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "readText") (EVar "s"))) (clause (PWild PWild (PCon "ELit" (PCon "LChar" (PVar "c")))) (EApp (EVar "readText") (EVar "c"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EApp (EVar "readThen") (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "a"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EIf" PWild (PVar "t") (PVar "f"))) (EApp (EVar "readOneOf") (EListLit (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "t")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "f"))))) (clause ((PVar "fuel") (PVar "lets") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EVar "readOneOf") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "arm") (EVar "fuel")) (EVar "lets")) (EVar "scrut"))) (EVar "arms")))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e1"))) (EVar "lets"))) (EVar "e2"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELet" PWild PWild (PVar "pat") PWild (PVar "e2"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets"))) (EVar "e2"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EApp (EApp (EVar "collectBinds") (EVar "binds")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EVar "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "lets")))) (EVar "body"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "block") (EVar "fuel")) (EVar "lets")) (EVar "stmts"))) (clause (PWild PWild PWild) (EVar "readUnseen"))) (lgb "named" (clause ((PVar "fuel") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EApp (EApp (EApp (EApp (EVar "bound") (EVar "fuel")) (EApp (EVar "listLen") (EVar "older"))) (EVar "older")) (EVar "rhs"))) (arm PWild () (EVar "readUnseen"))))) (lgb "bound" (clause ((PVar "fuel") (PVar "position") (PVar "older") (PVar "rhs")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EVar "env") "aeOuter")) (DoExpr (EIf (EBinOp ">=" (EVar "position") (EFieldAccess (EVar "outer") "olCount")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "older")) (EVar "rhs")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "position")) (EFieldAccess (EFieldAccess (EVar "outer") "olSeen") "value")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "reading") (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "older")) (EVar "rhs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olSeen")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "position")) (EVar "reading")) (EFieldAccess (EFieldAccess (EVar "outer") "olSeen") "value")))) (DoExpr (EVar "reading")))))))))) (lgb "arm" (clause ((PVar "fuel") (PVar "lets") (PVar "scrut") (PCon "Arm" (PCon "PVar" (PVar "x") PWild PWild) (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EVar "flatMap") (EVar "guardBoundNames")) (EVar "guards"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "scrut"))) (EVar "lets")))) (EVar "rhs"))) (clause ((PVar "fuel") (PVar "lets") PWild (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EApp (EApp (EVar "shadowed") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "guardBoundNames")) (EVar "guards")) (EApp (EVar "patBoundNames") (EVar "pat")))) (EVar "lets"))) (EVar "rhs")))) (lgb "block" (clause ((PVar "fuel") (PVar "lets") (PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCons (PVar "s") (PAs "rest" (PCons PWild PWild)))) (EApp (EApp (EApp (EVar "block") (EVar "fuel")) (EApp (EApp (EVar "stmtScope") (EVar "s")) (EVar "lets"))) (EVar "rest"))) (clause (PWild PWild PWild) (EVar "readUnseen")))) (EBlock (DoLet false false (PVar "fuel") (EApp (EVar "Ref") (ELit (LInt 4000)))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets0")) (EVar "e0"))))))
(DTypeSig false "literalRun" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyTuple (TyCon "Expr") (TyCon "String")))))))
(DFunDef false "literalRun" ((PVar "env") (PVar "lets") (PVar "e0") (PVar "run0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e")) (PVar "run")) (EApp (EApp (EVar "go") (EVar "e")) (EVar "run"))) (clause ((PAs "e" (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (PVar "run")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "b")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EVar "go") (EVar "a")) (EBinOp "++" (EVar "s") (EVar "run")))) (arm (PCon "None") () (ETuple (EVar "e") (EVar "run")))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "e") (PVar "run")) (ETuple (EVar "e") (EVar "run"))))) (EApp (EApp (EVar "go") (EVar "e0")) (EVar "run0"))))
(DTypeSig false "exactString" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "exactString" ((PVar "env") (PVar "lets") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EVar "s"))) (clause ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EMatch (ETuple (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PVar "y"))) () (EApp (EVar "Some") (EBinOp "++" (EVar "x") (EVar "y")))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EVar "go") (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild))) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "underAnnotation" (TyFun (TyCon "Param") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyApp (TyCon "Option") (TyCon "Authority"))))))
(DFunDef false "underAnnotation" ((PVar "top") (PCon "TyQual" PWild PWild PWild) (PCon "Some" (PVar "q"))) (EIf (EApp (EVar "authIsTop") (EApp (EApp (EVar "authInOrder") (EVar "top")) (EVar "q"))) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "underAnnotation" (PWild PWild (PVar "q")) (EVar "q"))
(DTypeSig false "emptyString" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "emptyString" ((PVar "env") (PVar "lets") (PVar "e")) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "s")) () (EBinOp "==" (EVar "s") (ELit (LString "")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "varAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Authority")))))))
(DFunDef false "varAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "letAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")) (EVar "rhs")) (EVar "older")) (arm (PCon "Some" (PVar "q")) () (EApp (EVar "Some") (EVar "q"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "typedAuthority") (EVar "top")) (EVar "env")) (EVar "x"))))) (arm (PCon "Some" (PTuple (PCon "AOpaque") PWild)) () (EVar "None")) (arm (PCon "Some" (PTuple (PCon "AParam") PWild)) () (EApp (EApp (EApp (EVar "typedAuthority") (EVar "top")) (EVar "env")) (EVar "x"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "typedAuthority") (EVar "top")) (EVar "env")) (EVar "x")))))
(DTypeSig false "letAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "Option") (TyCon "Authority")))))))))
(DFunDef false "letAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "x") (PVar "rhs") (PVar "older")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EVar "env") "aeOuter")) (DoLet false false (PVar "position") (EApp (EVar "listLen") (EVar "older"))) (DoLet false false (PVar "key") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "position")) (EIf (EFieldAccess (EVar "env") "aeStringsOnly") (ELit (LInt 1)) (ELit (LInt 0))))) (DoExpr (EIf (EBinOp ">=" (EVar "position") (EFieldAccess (EVar "outer") "olCount")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "lets")))) (EVar "env"))) (EVar "older")) (EVar "rhs")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "outer") "olRead"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "since") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "take") (EBinOp "-" (EFieldAccess (EVar "outer") "olCount") (EVar "position"))) (EFieldAccess (EVar "outer") "olLets")))) (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EVar "since")) (ERecordUpdate (EVar "env") ((fa "aeVarType" (EFieldAccess (EVar "outer") "olVarType")))))) (EVar "older")) (EVar "rhs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olRead")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "key")) (EVar "q")) (EUnOp "!" (EFieldAccess (EVar "outer") "olRead"))))) (DoExpr (EVar "q")))))))))
(DTypeSig false "untyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "AlphaEnv") (TyCon "AlphaEnv"))))
(DFunDef false "untyped" ((PVar "names") (PVar "env")) (ERecordUpdate (EVar "env") ((fa "aeVarType" (ELam ((PVar "x")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "names")) (EVar "None") (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x"))))))))
(DTypeSig false "fieldType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "fieldType" ((PVar "env") (PVar "lets") (PVar "receiver") (PVar "f")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "receiverType") (EVar "env")) (EVar "lets")) (EVar "receiver"))) (ELam ((PVar "ty")) (EApp (EApp (EFieldAccess (EVar "env") "aeFieldType") (EVar "ty")) (EVar "f")))))
(DTypeSig false "receiverType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "receiverType" ((PVar "env") (PVar "lets")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild) (PCon "EVarAt" (PVar "x") PWild) (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EApp (EApp (EVar "nameType") (EVar "env")) (EVar "lets")) (EVar "x"))) (clause ((PCon "EFieldAccess" (PVar "r") (PVar "f") PWild)) (EApp (EApp (EApp (EApp (EVar "fieldType") (EVar "env")) (EVar "lets")) (EVar "r")) (EVar "f"))) (clause (PWild) (EVar "None")))) (EVar "go")))
(DTypeSig false "nameType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "nameType" ((PVar "env") (PVar "lets") (PVar "x")) (EMatch (ETuple (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x")) (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets"))) (arm (PTuple PWild (PCon "Some" (PTuple (PCon "AOpaque") PWild))) () (EVar "None")) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older")))) () (EApp (EApp (EApp (EVar "receiverType") (EApp (EApp (EVar "untyped") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "lets")))) (EVar "env"))) (EVar "older")) (EVar "rhs"))) (arm (PTuple (PVar "ty") PWild) () (EVar "ty"))))
(DTypeSig false "boundSince" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "boundSince" (PWild (PList)) (EListLit))
(DFunDef false "boundSince" ((PVar "x") (PCons (PVar "entry") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "entry")) (EVar "x")) (EListLit (EVar "entry")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "typedAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Authority"))))))
(DFunDef false "typedAuthority" ((PVar "top") (PVar "env") (PVar "x")) (EApp (EApp (EApp (EVar "typeQualifier") (EVar "top")) (EVar "env")) (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x"))))
(DTypeSig false "typeQualifier" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Authority"))))))
(DFunDef false "typeQualifier" ((PVar "top") (PVar "env") (PVar "known")) (EApp (EApp (EVar "$core.andThen") (EVar "known")) (ELam ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" PWild (PVar "q")) ((GBool (EApp (EApp (EVar "qualifierKept") (EVar "env")) (EVar "ty")))) (EApp (EVar "Some") (EApp (EApp (EVar "qualifierIn") (EVar "top")) (EVar "q")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "qualifierKept" (TyFun (TyCon "AlphaEnv") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "qualifierKept" ((PVar "env") (PVar "ty")) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "env") "aeStringsOnly")) (EApp (EVar "qualifiedString") (EVar "ty"))))
(DTypeSig false "letInScope" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "Option") (TyTuple (TyCon "AlphaBinder") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))))
(DFunDef false "letInScope" (PWild (PList)) (EVar "None"))
(DFunDef false "letInScope" ((PVar "x") (PCons (PTuple (PVar "n") (PVar "e")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "x")) (EApp (EVar "Some") (ETuple (EVar "e") (EVar "rest"))) (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "rest"))))
(DTypeSig false "joinBranches" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Authority"))) (TyApp (TyCon "Option") (TyCon "Authority"))))
(DFunDef false "joinBranches" ((PList)) (EVar "None"))
(DFunDef false "joinBranches" ((PList (PVar "q"))) (EVar "q"))
(DFunDef false "joinBranches" ((PCons (PVar "q") (PVar "rest"))) (EMatch (ETuple (EVar "q") (EApp (EVar "joinBranches") (EVar "rest"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EApp (EVar "Some") (EApp (EVar "authWidenValue") (EApp (EApp (EVar "authJoin") (EVar "a")) (EVar "b"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "collectBinds" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "collectBinds" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "collectBinds" ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "acc")) (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PList) (PVar "rhs"))) () (EApp (EApp (EVar "collectBinds") (EVar "rest")) (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "ALet") (EVar "rhs"))) (EVar "acc")))) (arm PWild () (EApp (EApp (EVar "collectBinds") (EVar "rest")) (EVar "acc")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" false) (mem "collectRows" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "canonParam" false) (mem "productPrimaryLift" false) (mem "domainKey" false) (mem "orderKey" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authJoin" false) (mem "authTop" false) (mem "authExtend" false) (mem "authAppend" false) (mem "authWidenValue" false) (mem "authDomainTop" false) (mem "authInOrder" false) (mem "authIsTop" false) (mem "authRetag" false) (mem "authHoldSuffix" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "Lit" true) (mem "Pat" true) (mem "Arm" true) (mem "Guard" true) (mem "LetBind" true) (mem "FunClause" true) (mem "DoStmt" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "patBoundNames" false) (mem "sameTyConHead" false) (mem "preludeQualified" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false) (mem "mapOption" false) (mem "anyList" false) (mem "filterList" false) (mem "splitOnChar" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "recordEffect" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordEffect" (PWild (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "recordEffect" ((PVar "ambient") (PVar "row")) (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EBinOp "::" (EVar "row") (EUnOp "!" (EVar "ambient")))))
(DTypeSig true "captureEffects" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyTuple (TyVar "a") (TyCon "EffRow"))))))
(DFunDef false "captureEffects" ((PVar "ambient") (PVar "makeJoin") (PVar "body")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EListLit))) (DoLet false false (PVar "result") (EApp (EVar "body") (ELit LUnit))) (DoLet false false (PVar "performed") (EApp (EApp (EVar "collectRows") (EVar "makeJoin")) (EApp (EVar "reverseL") (EUnOp "!" (EVar "ambient"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EVar "saved"))) (DoExpr (ETuple (EVar "result") (EVar "performed")))))
(DTypeSig true "alphaOf" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Authority")))))))
(DFunDef false "alphaOf" ((PVar "top") (PVar "env") (PVar "lets") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "outer") (ERecordCreate "OuterLets" ((fa "olLets" (EVar "lets")) (fa "olCount" (EApp (EVar "listLen") (EVar "lets"))) (fa "olVarType" (EFieldAccess (EVar "env") "aeVarType")) (fa "olRead" (EApp (EVar "Ref") (EVar "IdMap.empty"))) (fa "olSeen" (EApp (EVar "Ref") (EVar "IdMap.empty")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (ERecordUpdate (EVar "env") ((fa "aeOuter" (EVar "outer"))))) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "q")) () (EVar "q")) (arm (PCon "None") () (EApp (EApp (EVar "typeAuthority") (EVar "top")) (EVar "ty")))))))
(DData Public "AlphaEnv" () ((variant "AlphaEnv" (ConNamed (field "aeVarType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (field "aeFieldType" (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))) (field "aeDisplayIsPrelude" (TyCon "Bool")) (field "aeStringsOnly" (TyCon "Bool")) (field "aeOuter" (TyCon "OuterLets"))))) ())
(DData Abstract "OuterLets" () ((variant "OuterLets" (ConNamed (field "olLets" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))) (field "olCount" (TyCon "Int")) (field "olVarType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (field "olRead" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Authority"))))) (field "olSeen" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Reading")))))))) ())
(DTypeSig true "noOuterLets" (TyCon "OuterLets"))
(DFunDef false "noOuterLets" () (ERecordCreate "OuterLets" ((fa "olLets" (EListLit)) (fa "olCount" (ELit (LInt 0))) (fa "olVarType" (ELam (PWild) (EVar "None"))) (fa "olRead" (EApp (EVar "Ref") (EVar "IdMap.empty"))) (fa "olSeen" (EApp (EVar "Ref") (EVar "IdMap.empty"))))))
(DData Public "AlphaBinder" () ((variant "ALet" (ConPos (TyCon "Expr"))) (variant "AParam" (ConPos)) (variant "AOpaque" (ConPos))) ())
(DTypeSig true "typeAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "Mono") (TyCon "Authority"))))
(DFunDef false "typeAuthority" ((PVar "top") (PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" PWild (PVar "q")) () (EApp (EApp (EVar "qualifierIn") (EVar "top")) (EVar "q"))) (arm PWild () (EApp (EVar "authTop") (EVar "top")))))
(DTypeSig false "qualifierIn" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "qualifierIn" ((PVar "top") (PVar "q")) (EIf (EApp (EApp (EVar "inDomain") (EVar "top")) (EVar "q")) (EApp (EApp (EVar "authRetag") (EVar "top")) (EVar "q")) (EApp (EVar "authTop") (EVar "top"))))
(DTypeSig false "inDomain" (TyFun (TyCon "Param") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "inDomain" ((PCon "PUnit") PWild) (EVar "True"))
(DFunDef false "inDomain" ((PVar "top") (PVar "q")) (EMatch (EApp (EVar "authDomainTop") (EVar "q")) (arm (PCon "PUnit") () (EVar "True")) (arm (PVar "d") () (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EVar "d")) (EApp (EVar "domainKey") (EVar "top"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "orderKey") (EVar "d")) (EApp (EVar "orderKey") (EVar "top"))) (EBinOp "==" (EApp (EVar "orderKey") (EVar "d")) (ELit (LString ""))))))))
(DTypeSig false "alphaSyntax" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Authority")))))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "underAnnotation") (EVar "top")) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "underAnnotation") (EVar "top")) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e"))))
(DFunDef false "alphaSyntax" ((PVar "top") PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EApp (EApp (EVar "literalAuthority") (EVar "top")) (EVar "s"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PAs "e" (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appendAuthority") (EVar "True")) (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")) (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "alphaSyntax" (PWild PWild PWild (PCon "EBinOp" PWild PWild PWild PWild)) (EVar "None"))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "varAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "EFieldAccess" (PVar "r") (PVar "f") PWild)) (EApp (EApp (EApp (EVar "typeQualifier") (EVar "top")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "fieldType") (EVar "env")) (EVar "lets")) (EVar "r")) (EVar "f"))))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EListLit (EVar "x"))) (EVar "env"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e1"))) (EVar "lets"))) (EVar "e2")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELet" PWild PWild (PVar "pat") PWild (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "alphaUnder") (EVar "top")) (EVar "env")) (EVar "lets")) (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "e2")))
(DFunDef false "alphaSyntax" ((PVar "top") (PVar "env") (PVar "lets") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EApp (EDictApp "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "env"))) (EApp (EApp (EVar "collectBinds") (EVar "binds")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EDictApp "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "lets")))) (EVar "body")))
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
(DTypeSig false "blockAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Option") (TyCon "Authority")))))))
(DFunDef false "blockAuthority" ((PVar "top") (PVar "env") (PVar "lets0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "lets") (PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EVar "blockNames") (EVar "xs0"))) (EVar "env"))) (EVar "lets")) (EVar "e"))) (clause ((PVar "lets") (PCons (PVar "s") (PAs "rest" (PCons PWild PWild)))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "stmtScope") (EVar "s")) (EVar "lets"))) (EVar "rest"))) (clause (PWild PWild) (EVar "None")))) (EApp (EApp (EVar "go") (EVar "lets0")) (EVar "xs0"))))
(DTypeSig false "blockNames" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "blockNames" () (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "stmtScope") (EVar "s")) (EListLit))))))
(DTypeSig false "stmtScope" (TyFun (TyCon "DoStmt") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "stmtScope" ((PCon "DoLet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e") PWild) (PVar "lets")) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoLet" PWild PWild (PVar "pat") PWild PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoBind" (PVar "pat") PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoAssign" (PVar "x") PWild) (PVar "lets")) (EApp (EApp (EVar "shadowed") (EListLit (EVar "x"))) (EVar "lets")))
(DFunDef false "stmtScope" ((PCon "DoExpr" PWild) (PVar "lets")) (EVar "lets"))
(DTypeSig false "armAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Arm") (TyApp (TyCon "Option") (TyCon "Authority"))))))))
(DFunDef false "armAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "scrut") (PCon "Arm" (PCon "PVar" (PVar "x") PWild PWild) (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "alphaUnder") (EVar "top")) (EApp (EApp (EVar "untyped") (EListLit (EVar "x"))) (EVar "env"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "scrut"))) (EVar "lets"))) (EApp (EApp (EDictApp "flatMap") (EVar "guardBoundNames")) (EVar "guards"))) (EVar "rhs")))
(DFunDef false "armAuthority" ((PVar "top") (PVar "env") (PVar "lets") PWild (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EApp (EVar "alphaUnder") (EVar "top")) (EVar "env")) (EVar "lets")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "guardBoundNames")) (EVar "guards")) (EApp (EVar "patBoundNames") (EVar "pat")))) (EVar "rhs")))
(DTypeSig false "guardBoundNames" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardBoundNames" ((PCon "GBool" PWild)) (EListLit))
(DFunDef false "guardBoundNames" ((PCon "GBind" (PVar "pat") PWild)) (EApp (EVar "patBoundNames") (EVar "pat")))
(DTypeSig false "alphaUnder" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Authority"))))))))
(DFunDef false "alphaUnder" ((PVar "top") (PVar "env") (PVar "lets") (PVar "names") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EApp (EApp (EVar "shadowed") (EVar "names")) (EVar "lets"))) (EVar "body")))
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
(DTypeSig false "appendAuthority" (TyFun (TyCon "Bool") (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Authority"))))))))))
(DFunDef false "appendAuthority" ((PVar "judged") (PVar "top") (PVar "env") (PVar "lets") (PVar "e") (PVar "a") (PVar "b")) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EApp (EApp (EVar "literalAuthority") (EVar "top")) (EVar "s")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "q") (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "operandAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "b")) (EIf (EApp (EApp (EApp (EVar "emptyString") (EVar "env")) (EVar "lets")) (EVar "b")) (EApp (EApp (EApp (EApp (EVar "operandAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "concatAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "a")) (EVar "b"))))) (DoExpr (EIf (EBinOp "&&" (EVar "judged") (EApp (EVar "prefixShaped") (EVar "top"))) (EApp (EApp (EVar "mapOption") (EApp (EVar "heldToSeen") (EApp (EApp (EApp (EVar "seenText") (EVar "env")) (EVar "lets")) (EVar "e")))) (EVar "q")) (EVar "q")))))))
(DTypeSig false "operandAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Authority")))))))
(DFunDef false "operandAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PAs "e" (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appendAuthority") (EVar "False")) (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e")) (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "e")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "e"))))) (EApp (EVar "go") (EVar "e0"))))
(DTypeSig false "prefixShaped" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "prefixShaped" ((POr (PCon "PPrefix" PWild) (PCon "PPath" PWild) (PCon "PProgram" PWild) (PCon "PProduct" PWild))) (EVar "True"))
(DFunDef false "prefixShaped" ((POr (PCon "PUnit") (PCon "PSet" PWild))) (EVar "False"))
(DTypeSig false "concatAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Authority"))))))))
(DFunDef false "concatAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "a") (PVar "b")) (EIf (EApp (EVar "prefixShaped") (EVar "top")) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "b")) (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PTuple (PVar "base") (PVar "run")) (EApp (EApp (EApp (EApp (EVar "literalRun") (EVar "env")) (EVar "lets")) (EVar "a")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "mapOption") (EApp (EVar "authAppend") (EVar "run"))) (EApp (EApp (EApp (EApp (EVar "operandAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "base")))))) (arm (PCon "None") () (EApp (EApp (EVar "mapOption") (EApp (EVar "applyParts") (EApp (EApp (EApp (EVar "seenParts") (EVar "env")) (EVar "lets")) (EVar "b")))) (EApp (EApp (EApp (EApp (EVar "operandAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "a"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "applyParts" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "applyParts" ((PList) (PVar "q")) (EVar "q"))
(DFunDef false "applyParts" ((PCons (PCon "Some" (PVar "s")) (PVar "rest")) (PVar "q")) (EApp (EApp (EVar "applyParts") (EVar "rest")) (EApp (EApp (EVar "authAppend") (EVar "s")) (EVar "q"))))
(DFunDef false "applyParts" ((PCons (PCon "None") PWild) (PVar "q")) (EApp (EVar "authExtend") (EVar "q")))
(DTypeSig false "seenParts" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "seenParts" ((PVar "env") (PVar "lets0") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EListLit (EApp (EVar "Some") (EVar "s")))) (clause (PWild PWild (PCon "ELit" (PCon "LChar" (PVar "c")))) (EListLit (EApp (EVar "Some") (EVar "c")))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EBinOp "++" (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "a")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause (PWild PWild (POr (PCon "ELit" PWild) (PCon "ELam" PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "EBlock" PWild) (PCon "EIf" PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EFieldAccess" PWild PWild PWild))) (EListLit (EVar "None")))) (lgb "named" (clause ((PVar "fuel") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EIf (EBinOp "<=" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 0))) (EListLit (EVar "None")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fuel")) (EBinOp "-" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "older")) (EVar "rhs")))))) (arm PWild () (EListLit (EVar "None"))))))) (EBlock (DoLet false false (PVar "fuel") (EApp (EVar "Ref") (ELit (LInt 64)))) (DoExpr (EApp (EVar "mergeParts") (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets0")) (EVar "e0")))))))
(DTypeSig false "mergeParts" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "mergeParts" ((PCons (PCon "Some" (PLit (LString ""))) (PVar "rest"))) (EApp (EVar "mergeParts") (EVar "rest")))
(DFunDef false "mergeParts" ((PCons (PCon "Some" (PVar "s")) (PCons (PCon "Some" (PVar "t")) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EApp (EVar "Some") (EBinOp "++" (EVar "s") (EVar "t"))) (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "None") (PCons (PCon "None") (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EVar "None") (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PCon "None") (PCons (PCon "Some" (PLit (LString ""))) (PVar "rest")))) (EApp (EVar "mergeParts") (EBinOp "::" (EVar "None") (EVar "rest"))))
(DFunDef false "mergeParts" ((PCons (PVar "part") (PVar "rest"))) (EBinOp "::" (EVar "part") (EApp (EVar "mergeParts") (EVar "rest"))))
(DFunDef false "mergeParts" ((PList)) (EListLit))
(DTypeSig false "heldToSeen" (TyFun (TyCon "Reading") (TyFun (TyCon "Authority") (TyCon "Authority"))))
(DFunDef false "heldToSeen" ((PVar "seen") (PVar "q")) (EBlock (DoLet false false (PVar "dotted") (EIf (EBinOp "||" (EApp (EVar "climbedIn") (EVar "seen")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "twoDots")))) (EApp (EVar "endsOf") (EVar "seen")))) (EApp (EApp (EVar "authHoldSuffix") (ELit (LString ".."))) (EVar "q")) (EVar "q"))) (DoExpr (EIf (EApp (EVar "slashedIn") (EVar "seen")) (EApp (EApp (EVar "authHoldSuffix") (ELit (LString "/"))) (EVar "dotted")) (EVar "dotted")))))
(DTypeSig false "seenText" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyCon "Reading")))))
(DFunDef false "seenText" ((PVar "env") (PVar "lets") (PVar "e")) (EApp (EApp (EVar "entryAt") (EVar "startState")) (EApp (EApp (EApp (EVar "seenTable") (EVar "env")) (EVar "lets")) (EVar "e"))))
(DData Private "Reading" () ((variant "Reading" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool") (TyCon "Bool")))) ())
(DTypeSig false "endsOf" (TyFun (TyCon "Reading") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "endsOf" ((PCon "Reading" (PVar "ends") PWild PWild)) (EVar "ends"))
(DTypeSig false "climbedIn" (TyFun (TyCon "Reading") (TyCon "Bool")))
(DFunDef false "climbedIn" ((PCon "Reading" PWild (PVar "climbed") PWild)) (EVar "climbed"))
(DTypeSig false "slashedIn" (TyFun (TyCon "Reading") (TyCon "Bool")))
(DFunDef false "slashedIn" ((PCon "Reading" PWild PWild (PVar "slashed"))) (EVar "slashed"))
(DTypeSig false "readingOf" (TyFun (TyFun (TyCon "Int") (TyCon "Reading")) (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "readingOf" ((PVar "f")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)))))
(DTypeSig false "twoDots" (TyCon "Int"))
(DFunDef false "twoDots" () (ELit (LInt 2)))
(DTypeSig false "exactFrom" (TyCon "Int"))
(DFunDef false "exactFrom" () (ELit (LInt 4)))
(DTypeSig false "startState" (TyCon "Int"))
(DFunDef false "startState" () (ELit (LInt 8)))
(DTypeSig false "entryAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyCon "Reading"))))
(DFunDef false "entryAt" (PWild (PList)) (EApp (EApp (EApp (EVar "Reading") (EListLit)) (EVar "False")) (EVar "False")))
(DFunDef false "entryAt" ((PLit (LInt 0)) (PCons (PVar "x") PWild)) (EVar "x"))
(DFunDef false "entryAt" ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "entryAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig false "stepComponent" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "stepComponent" ((PVar "k") (PLit (LString ""))) (EVar "k"))
(DFunDef false "stepComponent" ((PLit (LInt 0)) (PLit (LString "."))) (ELit (LInt 1)))
(DFunDef false "stepComponent" ((PLit (LInt 0)) (PLit (LString ".."))) (ELit (LInt 2)))
(DFunDef false "stepComponent" ((PLit (LInt 1)) (PLit (LString "."))) (ELit (LInt 2)))
(DFunDef false "stepComponent" (PWild PWild) (ELit (LInt 3)))
(DTypeSig false "readText" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "readText" ((PLit (LString ""))) (EApp (EVar "readingOf") (ELam ((PVar "st")) (EApp (EApp (EApp (EVar "Reading") (EListLit (EVar "st"))) (EVar "False")) (EVar "False")))))
(DFunDef false "readText" ((PVar "s")) (EApp (EVar "readingOf") (ELam ((PVar "st")) (EBlock (DoLet false false (PVar "exact") (EBinOp ">=" (EVar "st") (EVar "exactFrom"))) (DoLet false false (PVar "k0") (EIf (EBinOp "==" (EVar "st") (EVar "startState")) (ELit (LInt 0)) (EIf (EVar "exact") (EBinOp "-" (EVar "st") (EVar "exactFrom")) (EVar "st")))) (DoExpr (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "s")) (arm (PCons (PVar "first") (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "k") (PVar "climbed")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (ETuple (EApp (EApp (EVar "stepComponent") (ELit (LInt 0))) (EVar "c")) (EBinOp "||" (EApp (EVar "snd") (EVar "acc")) (EBinOp "==" (EApp (EVar "fst") (EVar "acc")) (EVar "twoDots")))))) (ETuple (EApp (EApp (EVar "stepComponent") (EVar "k0")) (EVar "first")) (EVar "False"))) (EVar "rest"))) (DoExpr (EIf (EVar "exact") (EApp (EApp (EApp (EVar "Reading") (EListLit (EBinOp "+" (EVar "k") (EVar "exactFrom")))) (EVar "False")) (EVar "False")) (EApp (EApp (EApp (EVar "Reading") (EListLit (EVar "k"))) (EVar "climbed")) (EApp (EVar "isNonEmptyL") (EVar "rest"))))))) (arm (PList) () (EApp (EApp (EApp (EVar "Reading") (EListLit (EVar "st"))) (EVar "False")) (EVar "False")))))))))
(DTypeSig false "readUnseen" (TyApp (TyCon "List") (TyCon "Reading")))
(DFunDef false "readUnseen" () (EApp (EVar "readingOf") (ELam ((PVar "st")) (EApp (EApp (EApp (EVar "Reading") (EListLit (ELit (LInt 0)))) (EBinOp "==" (EVar "st") (EVar "twoDots"))) (EVar "False")))))
(DTypeSig false "readThen" (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyApp (TyCon "List") (TyCon "Reading")))))
(DFunDef false "readThen" ((PVar "first") (PVar "second")) (EApp (EVar "readingOf") (ELam ((PVar "st")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "entryAt") (EVar "st")) (EVar "first"))) (DoLet false false (PVar "after") (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (EApp (EApp (EVar "entryAt") (EVar "mid")) (EVar "second")))) (EApp (EVar "endsOf") (EVar "before")))) (DoExpr (EApp (EApp (EApp (EVar "mergeReadings") (EApp (EVar "climbedIn") (EVar "before"))) (EApp (EVar "slashedIn") (EVar "before"))) (EVar "after")))))))
(DTypeSig false "readOneOf" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Reading"))) (TyApp (TyCon "List") (TyCon "Reading"))))
(DFunDef false "readOneOf" ((PList)) (EVar "readUnseen"))
(DFunDef false "readOneOf" ((PVar "branches")) (EApp (EVar "readingOf") (ELam ((PVar "st")) (EBlock (DoLet false false (PVar "from") (EIf (EBinOp "||" (EBinOp "==" (EVar "st") (EVar "startState")) (EBinOp "<" (EVar "st") (EVar "exactFrom"))) (EVar "st") (EBinOp "-" (EVar "st") (EVar "exactFrom")))) (DoExpr (EApp (EApp (EApp (EVar "mergeReadings") (EVar "False")) (EVar "False")) (EApp (EApp (EMethodRef "map") (EApp (EVar "entryAt") (EVar "from"))) (EVar "branches"))))))))
(DTypeSig false "mergeReadings" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Reading")) (TyCon "Reading")))))
(DFunDef false "mergeReadings" ((PVar "climbed") (PVar "slashed") (PVar "outs")) (EApp (EApp (EApp (EVar "Reading") (EApp (EApp (EVar "filterList") (ELam ((PVar "st")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "st")))) (EApp (EApp (EDictApp "flatMap") (EVar "endsOf")) (EVar "outs"))))) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8))))) (EBinOp "||" (EVar "climbed") (EApp (EApp (EVar "anyList") (EVar "climbedIn")) (EVar "outs")))) (EBinOp "||" (EVar "slashed") (EApp (EApp (EVar "anyList") (EVar "slashedIn")) (EVar "outs")))))
(DTypeSig false "seenTable" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Reading"))))))
(DFunDef false "seenTable" ((PVar "env") (PVar "lets0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "lets") (PVar "e")) (EIf (EBinOp "<=" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 0))) (EVar "readUnseen") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fuel")) (EBinOp "-" (EFieldAccess (EVar "fuel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "fuel")) (EVar "lets")) (EVar "e"))))))) (lgb "walk" (clause (PWild PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "readText") (EVar "s"))) (clause (PWild PWild (PCon "ELit" (PCon "LChar" (PVar "c")))) (EApp (EVar "readText") (EVar "c"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EApp (EVar "readThen") (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "a"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVar" (PVar "x"))) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EVarAt" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EDictAt" (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "named") (EVar "fuel")) (EVar "lets")) (EVar "x"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EIf" PWild (PVar "t") (PVar "f"))) (EApp (EVar "readOneOf") (EListLit (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "t")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "f"))))) (clause ((PVar "fuel") (PVar "lets") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EVar "readOneOf") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "arm") (EVar "fuel")) (EVar "lets")) (EVar "scrut"))) (EVar "arms")))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELet" PWild PWild (PCon "PVar" (PVar "x") PWild PWild) (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "e1"))) (EVar "lets"))) (EVar "e2"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELet" PWild PWild (PVar "pat") PWild (PVar "e2"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EApp (EApp (EVar "shadowed") (EApp (EVar "patBoundNames") (EVar "pat"))) (EVar "lets"))) (EVar "e2"))) (clause ((PVar "fuel") (PVar "lets") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EApp (EApp (EVar "collectBinds") (EVar "binds")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EDictApp "flatMap") (EVar "letBindName")) (EVar "binds"))) (EVar "lets")))) (EVar "body"))) (clause ((PVar "fuel") (PVar "lets") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "block") (EVar "fuel")) (EVar "lets")) (EVar "stmts"))) (clause (PWild PWild PWild) (EVar "readUnseen"))) (lgb "named" (clause ((PVar "fuel") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EApp (EApp (EApp (EApp (EVar "bound") (EVar "fuel")) (EApp (EVar "listLen") (EVar "older"))) (EVar "older")) (EVar "rhs"))) (arm PWild () (EVar "readUnseen"))))) (lgb "bound" (clause ((PVar "fuel") (PVar "position") (PVar "older") (PVar "rhs")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EVar "env") "aeOuter")) (DoExpr (EIf (EBinOp ">=" (EVar "position") (EFieldAccess (EVar "outer") "olCount")) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "older")) (EVar "rhs")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "position")) (EFieldAccess (EFieldAccess (EVar "outer") "olSeen") "value")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "reading") (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "older")) (EVar "rhs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olSeen")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "position")) (EVar "reading")) (EFieldAccess (EFieldAccess (EVar "outer") "olSeen") "value")))) (DoExpr (EVar "reading")))))))))) (lgb "arm" (clause ((PVar "fuel") (PVar "lets") (PVar "scrut") (PCon "Arm" (PCon "PVar" (PVar "x") PWild PWild) (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EApp (EApp (EVar "shadowed") (EApp (EApp (EDictApp "flatMap") (EVar "guardBoundNames")) (EVar "guards"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "ALet") (EVar "scrut"))) (EVar "lets")))) (EVar "rhs"))) (clause ((PVar "fuel") (PVar "lets") PWild (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "rhs"))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EApp (EApp (EVar "shadowed") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "guardBoundNames")) (EVar "guards")) (EApp (EVar "patBoundNames") (EVar "pat")))) (EVar "lets"))) (EVar "rhs")))) (lgb "block" (clause ((PVar "fuel") (PVar "lets") (PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets")) (EVar "e"))) (clause ((PVar "fuel") (PVar "lets") (PCons (PVar "s") (PAs "rest" (PCons PWild PWild)))) (EApp (EApp (EApp (EVar "block") (EVar "fuel")) (EApp (EApp (EVar "stmtScope") (EVar "s")) (EVar "lets"))) (EVar "rest"))) (clause (PWild PWild PWild) (EVar "readUnseen")))) (EBlock (DoLet false false (PVar "fuel") (EApp (EVar "Ref") (ELit (LInt 4000)))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "fuel")) (EVar "lets0")) (EVar "e0"))))))
(DTypeSig false "literalRun" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyTuple (TyCon "Expr") (TyCon "String")))))))
(DFunDef false "literalRun" ((PVar "env") (PVar "lets") (PVar "e0") (PVar "run0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e")) (PVar "run")) (EApp (EApp (EVar "go") (EVar "e")) (EVar "run"))) (clause ((PAs "e" (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (PVar "run")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "b")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EVar "go") (EVar "a")) (EBinOp "++" (EVar "s") (EVar "run")))) (arm (PCon "None") () (ETuple (EVar "e") (EVar "run")))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "e") (PVar "run")) (ETuple (EVar "e") (EVar "run"))))) (EApp (EApp (EVar "go") (EVar "e0")) (EVar "run0"))))
(DTypeSig false "exactString" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "exactString" ((PVar "env") (PVar "lets") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EVar "s"))) (clause ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EMatch (ETuple (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PVar "y"))) () (EApp (EVar "Some") (EBinOp "++" (EVar "x") (EVar "y")))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EApp (EApp (EVar "displayHead") (EVar "env")) (EVar "lets")) (EVar "f")) (EApp (EVar "go") (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild))) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "underAnnotation" (TyFun (TyCon "Param") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyApp (TyCon "Option") (TyCon "Authority"))))))
(DFunDef false "underAnnotation" ((PVar "top") (PCon "TyQual" PWild PWild PWild) (PCon "Some" (PVar "q"))) (EIf (EApp (EVar "authIsTop") (EApp (EApp (EVar "authInOrder") (EVar "top")) (EVar "q"))) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "underAnnotation" (PWild PWild (PVar "q")) (EVar "q"))
(DTypeSig false "emptyString" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "emptyString" ((PVar "env") (PVar "lets") (PVar "e")) (EMatch (EApp (EApp (EApp (EVar "exactString") (EVar "env")) (EVar "lets")) (EVar "e")) (arm (PCon "Some" (PVar "s")) () (EBinOp "==" (EVar "s") (ELit (LString "")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "varAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Authority")))))))
(DFunDef false "varAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "x")) (EMatch (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets")) (arm (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older"))) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "letAuthority") (EVar "top")) (EVar "env")) (EVar "lets")) (EVar "x")) (EVar "rhs")) (EVar "older")) (arm (PCon "Some" (PVar "q")) () (EApp (EVar "Some") (EVar "q"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "typedAuthority") (EVar "top")) (EVar "env")) (EVar "x"))))) (arm (PCon "Some" (PTuple (PCon "AOpaque") PWild)) () (EVar "None")) (arm (PCon "Some" (PTuple (PCon "AParam") PWild)) () (EApp (EApp (EApp (EVar "typedAuthority") (EVar "top")) (EVar "env")) (EVar "x"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "typedAuthority") (EVar "top")) (EVar "env")) (EVar "x")))))
(DTypeSig false "letAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "Option") (TyCon "Authority")))))))))
(DFunDef false "letAuthority" ((PVar "top") (PVar "env") (PVar "lets") (PVar "x") (PVar "rhs") (PVar "older")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EVar "env") "aeOuter")) (DoLet false false (PVar "position") (EApp (EVar "listLen") (EVar "older"))) (DoLet false false (PVar "key") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "position")) (EIf (EFieldAccess (EVar "env") "aeStringsOnly") (ELit (LInt 1)) (ELit (LInt 0))))) (DoExpr (EIf (EBinOp ">=" (EVar "position") (EFieldAccess (EVar "outer") "olCount")) (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "lets")))) (EVar "env"))) (EVar "older")) (EVar "rhs")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "outer") "olRead"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "since") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "take") (EBinOp "-" (EFieldAccess (EVar "outer") "olCount") (EVar "position"))) (EFieldAccess (EVar "outer") "olLets")))) (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EVar "alphaSyntax") (EVar "top")) (EApp (EApp (EVar "untyped") (EVar "since")) (ERecordUpdate (EVar "env") ((fa "aeVarType" (EFieldAccess (EVar "outer") "olVarType")))))) (EVar "older")) (EVar "rhs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "outer") "olRead")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "key")) (EVar "q")) (EUnOp "!" (EFieldAccess (EVar "outer") "olRead"))))) (DoExpr (EVar "q")))))))))
(DTypeSig false "untyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "AlphaEnv") (TyCon "AlphaEnv"))))
(DFunDef false "untyped" ((PVar "names") (PVar "env")) (ERecordUpdate (EVar "env") ((fa "aeVarType" (ELam ((PVar "x")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "names")) (EVar "None") (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x"))))))))
(DTypeSig false "fieldType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "fieldType" ((PVar "env") (PVar "lets") (PVar "receiver") (PVar "f")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "receiverType") (EVar "env")) (EVar "lets")) (EVar "receiver"))) (ELam ((PVar "ty")) (EApp (EApp (EFieldAccess (EVar "env") "aeFieldType") (EVar "ty")) (EVar "f")))))
(DTypeSig false "receiverType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "receiverType" ((PVar "env") (PVar "lets")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild) (PCon "EVarAt" (PVar "x") PWild) (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EApp (EApp (EVar "nameType") (EVar "env")) (EVar "lets")) (EVar "x"))) (clause ((PCon "EFieldAccess" (PVar "r") (PVar "f") PWild)) (EApp (EApp (EApp (EApp (EVar "fieldType") (EVar "env")) (EVar "lets")) (EVar "r")) (EVar "f"))) (clause (PWild) (EVar "None")))) (EVar "go")))
(DTypeSig false "nameType" (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "nameType" ((PVar "env") (PVar "lets") (PVar "x")) (EMatch (ETuple (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x")) (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "lets"))) (arm (PTuple PWild (PCon "Some" (PTuple (PCon "AOpaque") PWild))) () (EVar "None")) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PCon "ALet" (PVar "rhs")) (PVar "older")))) () (EApp (EApp (EApp (EVar "receiverType") (EApp (EApp (EVar "untyped") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "lets")))) (EVar "env"))) (EVar "older")) (EVar "rhs"))) (arm (PTuple (PVar "ty") PWild) () (EVar "ty"))))
(DTypeSig false "boundSince" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "boundSince" (PWild (PList)) (EListLit))
(DFunDef false "boundSince" ((PVar "x") (PCons (PVar "entry") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "entry")) (EVar "x")) (EListLit (EVar "entry")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "boundSince") (EVar "x")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "typedAuthority" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Authority"))))))
(DFunDef false "typedAuthority" ((PVar "top") (PVar "env") (PVar "x")) (EApp (EApp (EApp (EVar "typeQualifier") (EVar "top")) (EVar "env")) (EApp (EFieldAccess (EVar "env") "aeVarType") (EVar "x"))))
(DTypeSig false "typeQualifier" (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Authority"))))))
(DFunDef false "typeQualifier" ((PVar "top") (PVar "env") (PVar "known")) (EApp (EApp (EVar "$core.andThen") (EVar "known")) (ELam ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" PWild (PVar "q")) ((GBool (EApp (EApp (EVar "qualifierKept") (EVar "env")) (EVar "ty")))) (EApp (EVar "Some") (EApp (EApp (EVar "qualifierIn") (EVar "top")) (EVar "q")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "qualifierKept" (TyFun (TyCon "AlphaEnv") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "qualifierKept" ((PVar "env") (PVar "ty")) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "env") "aeStringsOnly")) (EApp (EVar "qualifiedString") (EVar "ty"))))
(DTypeSig false "letInScope" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "Option") (TyTuple (TyCon "AlphaBinder") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))))
(DFunDef false "letInScope" (PWild (PList)) (EVar "None"))
(DFunDef false "letInScope" ((PVar "x") (PCons (PTuple (PVar "n") (PVar "e")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "x")) (EApp (EVar "Some") (ETuple (EVar "e") (EVar "rest"))) (EApp (EApp (EVar "letInScope") (EVar "x")) (EVar "rest"))))
(DTypeSig false "joinBranches" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Authority"))) (TyApp (TyCon "Option") (TyCon "Authority"))))
(DFunDef false "joinBranches" ((PList)) (EVar "None"))
(DFunDef false "joinBranches" ((PList (PVar "q"))) (EVar "q"))
(DFunDef false "joinBranches" ((PCons (PVar "q") (PVar "rest"))) (EMatch (ETuple (EVar "q") (EApp (EVar "joinBranches") (EVar "rest"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EApp (EVar "Some") (EApp (EVar "authWidenValue") (EApp (EApp (EVar "authJoin") (EVar "a")) (EVar "b"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "collectBinds" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder"))))))
(DFunDef false "collectBinds" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "collectBinds" ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "acc")) (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PList) (PVar "rhs"))) () (EApp (EApp (EVar "collectBinds") (EVar "rest")) (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "ALet") (EVar "rhs"))) (EVar "acc")))) (arm PWild () (EApp (EApp (EVar "collectBinds") (EVar "rest")) (EVar "acc")))))
