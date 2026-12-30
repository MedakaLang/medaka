# META
source_lines=454
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_list_shape.mdk — recursions over a list that are a list
-- function of the library written by hand, read off a function's clauses.

import frontend.ast.{
  Arm(..),
  Decl(..),
  DoStmt(..),
  Expr(..),
  Guard(..),
  GuardArm(..),
  Lit(..),
  Loc,
  Pat(..),
}
import list.{findIndex, indexed, partition, zip}
import support.util.{listLen}
import tools.lint_shared.{
  isFalseLit,
  isTrueLit,
  andThenEtaFn,
  appSpineOf,
  isEVarNamed,
  mentionsVar,
  paramNameOf,
  unwrapLoc,
}

-- A top-level function: its clauses in source order, and where the first one is.
public export data Function = Function {
  name : String,
  loc : Option Loc,
  clauses : List (List Pat, Expr),
}

-- The functions a file defines. The clauses of one function stand side by side.
export
functionsOf : List (Decl, Option Loc) -> List Function
functionsOf decls = foldRight addClause [] decls

addClause : (Decl, Option Loc) -> List Function -> List Function
addClause (DAttrib _ d, loc) later = addClause (d, loc) later
addClause (DFunDef _ name ps body _ _, loc) (f :: rest)
  | f.name == name =
    { f | loc = loc, clauses = (ps, body) :: f.clauses } :: rest
addClause (DFunDef _ name ps body _ _, loc) later =
  Function { name = name, loc = loc, clauses = [(ps, body)] } :: later
addClause _ later = later

-- A function written as TWO list clauses whose cons clause is exactly a
-- per-element transform consed onto the recursive call — a hand-written `map`:
--   f []        = []
--   f (x :: xs) = g x :: f xs        →  map g
-- `rule-match-to-map` cannot see this shape: it recognizes a single-expression
-- `match` body, never clause-form recursion, so the two rules are disjoint.
--
-- The whole rule is its precision.  A lint has no types (raw pre-desugar AST),
-- so every condition below is a LITERAL identity check on the clause's own
-- bound variables; anything that merely looks similar is rejected rather than
-- coerced into a match:
--   (1) EXACTLY two clauses of equal arity, and EXACTLY one parameter position
--       where one clause has the literal `[]` pattern and the other has
--       `(x :: xs)` with BOTH sides plain variables.  A nested cons
--       (`(a :: b :: rest)`), an as-pattern, or a wildcard nil (`f _ = []`)
--       fails here — the last would also change which inputs the clause covers.
--   (2) every OTHER parameter of the cons clause is a plain variable, and the
--       recursive call passes those variables back VERBATIM, in order, with the
--       tail variable in the list position.  This is what excludes an
--       accumulator fold: an accumulator changes per clause, so its argument is
--       not the bare parameter variable.
--   (3) the nil clause's body is literally `[]` (`EListLit []`), so the base
--       case contributes nothing.
--   (4) the cons body is a top-level `::` whose tail is the recursive call and
--       whose head is `g x` — `x` as the SOLE FINAL argument of an application
--       spine, with `x` mentioned nowhere else in it (`andThenEtaFn`, shared
--       with the andthen-pure-map rewrite).  A field read (`x.name :: f xs`), a
--       recomputation (`g x x :: f xs`) and a bare passthrough (`x :: f xs`,
--       which is a copy, not a map) all fail this.  So does a combinator over
--       adjacent elements (`a < b && strictlyAscending (b :: rest)`) — it has no
--       cons in the result at all, and fails (1) besides.
--   (5) neither the function's own name nor the tail variable may appear in the
--       transform: a second recursive use is a tree/zip recursion, not a map.
-- A body carrying guards, a `where`, or a `let` is not an `EBinOp "::"` node at
-- all, so it never reaches (4).
--
-- A definition literally named `map` is skipped: "rewrite as `map g`" is not
-- advice one can act on inside `map`'s own definition.

-- `(x :: xs)` with both sides plain binders.  Anything deeper is rejected.
consPatVars : Pat -> Option (String, String)
consPatVars (PCons (PVar h _ _) (PVar t _ _)) = Some (h, t)
consPatVars _ = None

-- the literal `[]` pattern (NOT a wildcard, NOT a bare variable)
isNilPat : Pat -> Bool
isNilPat (PList []) = True
isNilPat _ = False

-- the literal `[]` expression
isNilBody : Expr -> Bool
isNilBody e = match unwrapLoc e
  EListLit [] => True
  _ => False

-- every pattern is a plain binder; the names, in order
plainVarNames : List Pat -> Option (List String)
plainVarNames [] = Some []
plainVarNames (p :: ps) = do
  n <- paramNameOf p
  map (n :: _) (plainVarNames ps)

-- Line the nil clause's parameters up against the cons clause's and find the ONE
-- list position: nil side literally `[]`, cons side `(x :: xs)`.  Returns the
-- head binder, the tail binder, and the argument names the recursive call must
-- carry (each non-list parameter verbatim, the tail binder in the list slot).
-- Every parameter before the split must already be a plain binder, and
-- `plainVarNames` rejects a SECOND cons position after it, so "exactly one" is
-- enforced without a separate scan.
consSplit : List Pat -> List Pat -> Option (String, String, List String)
consSplit [] [] = None
consSplit (np :: nps) (cp :: cps) = match consPatVars cp
  Some (h, t) =>
    if isNilPat np then
      map (rest => (h, t, t :: rest)) (plainVarNames cps)
    else
      None
  None => do
    v <- paramNameOf cp
    map ((h, t, rest) => (h, t, v :: rest)) (consSplit nps cps)
consSplit _ _ = None

-- the recursive call's arguments are exactly these variable references, in order
argsAreVars : List String -> List Expr -> Bool
argsAreVars [] [] = True
argsAreVars (n :: ns) (a :: rest) = isEVarNamed n a && argsAreVars ns rest
argsAreVars _ _ = False

recursiveCallOn : String -> List String -> Expr -> Bool
recursiveCallOn name expected e =
  let (hd, args) = appSpineOf e
  isEVarNamed name hd && argsAreVars expected args

-- cons clause body `g x :: f xs …` → `Some g` (conditions 4 and 5).
clauseMapTransform : String ->
  String ->
  String ->
  List String ->
  Expr ->
  Option Expr
clauseMapTransform name headV tailV expected body = match unwrapLoc body
  EBinOp op lhs rhs _ if op == "::" && recursiveCallOn name expected rhs => do
    g <- andThenEtaFn headV lhs
    if mentionsVar name g || mentionsVar tailV g then None else Some g
  _ => None

-- one ORDERED attempt: `nil` is the candidate base clause, the cons clause the step.
clauseMapPair : String -> (List Pat, Expr) -> (List Pat, Expr) -> Option Expr
clauseMapPair name (nilPs, nilBody) (consPs, consBody) =
  if not (isNilBody nilBody) || listLen nilPs /= listLen consPs then
    None
  else do
    (headV, tailV, expected) <- consSplit nilPs consPs
    clauseMapTransform name headV tailV expected consBody

-- the transform this definition maps with, if it is a clause-form map.
-- Clause order is either way round.
export
clauseMapFnOf : Function -> Option Expr
clauseMapFnOf (Function { name = "map", ... }) = None
clauseMapFnOf (Function { name, clauses, ... }) = match clauses
  [a, b] => match clauseMapPair name a b
    Some g => Some g
    None => clauseMapPair name b a
  _ => None

-- ── the other library functions ─────────────────────────────────────────────

-- A step clause of a loop over one list: the element, the tail, and the arguments
-- the self-call hands on when nothing but the list changes.
data Loop = Loop {
  self : String,
  element : Pat,
  tail : String,
  handedOn : List String,
}

-- What one step returns, once the branches it takes are told apart.
data Outcome =
  -- the self-call with the arguments handed on
  | PassOn
  -- any other expression, which mentions neither the function nor the tail
  | Give Expr
  -- `e :: self-call`, `e ++ self-call`, …: an operator over both
  | Combine String Expr

-- The library function a recursion over a list is, by the name a caller writes;
-- `None` for any other function and for the ones `clauseMapFnOf` finds.  The function
-- has two clauses: one for the empty list, which is `[]` or a wildcard after the step,
-- and one for `x :: xs`.
export
libraryLoopOf : Function -> Option String
libraryLoopOf f = match f.clauses
  [a, b] => match loopName f.name True a b
    None => match loopName f.name False b a
      None => None
      found => unlessClauseMap found
    found => unlessClauseMap found
  [_, _, _] => zipName f.name f.clauses
  _ => None
  where
    unlessClauseMap found = if isSome (clauseMapFnOf f) then None else found

-- `baseFirst` says that `base` is the first clause, where a wildcard in the list's
-- place would take every list.
loopName : String ->
  Bool ->
  (List Pat, Expr) ->
  (List Pat, Expr) ->
  Option String
loopName name baseFirst (basePs, base) (stepPs, step) =
  if length basePs /= length stepPs then
    None
  else match loopOf name baseFirst basePs stepPs
    None =>
      if baseFirst then None else zipName name [(stepPs, step), (basePs, base)]
    Some loop => match foldName loop basePs base step
      Some found => Some found
      None => shapeName loop base step

loopOf : String -> Bool -> List Pat -> List Pat -> Option Loop
loopOf name baseFirst basePs stepPs =
  match filter isConsPair (zip basePs stepPs)
    [(basePat, PCons x (PVar xs _ _))] if takesEveryElement x
      && endsLoop baseFirst basePat => do
      handedOn <- traverse argumentName stepPs
      Some Loop { self = name, element = x, tail = xs, handedOn = handedOn }
    _ => None

isConsPair : (Pat, Pat) -> Bool
isConsPair (_, PCons _ _) = True
isConsPair _ = False

argumentName : Pat -> Option String
argumentName (PCons _ (PVar xs _ _)) = Some xs
argumentName p = paramNameOf p

endsLoop : Bool -> Pat -> Bool
endsLoop baseFirst p = isNilPat p || not baseFirst && isAnyPat p

isAnyPat : Pat -> Bool
isAnyPat (PWild | PVar _ _ _) = True
isAnyPat _ = False

-- A pattern no element fails to match, as far as the text says.
takesEveryElement : Pat -> Bool
takesEveryElement (PWild | PVar _ _ _) = True
takesEveryElement (PTuple ps) = all takesEveryElement ps
takesEveryElement (PLoc _ p | PAnn p _ | PAs _ _ _ p) = takesEveryElement p
takesEveryElement (PLit _ | PCon _ _ _ | PCons _ _ | PList _ | POr _ | PRng _ _ _ | PRec _ _ _ _) =
  False

-- ── folds ───────────────────────────────────────────────────────────────────

-- `f acc [] = acc` with a step that is one self-call, whose accumulator is new and
-- whose other arguments are handed on.
foldName : Loop -> List Pat -> Expr -> Expr -> Option String
foldName loop basePs base step = do
  acc <- accumulatorAt base basePs
  args <- selfArgs loop step
  let changed =
    filter
      ((_, (name, arg)) => not (isEVarNamed name arg))
      (indexed (zip loop.handedOn args))
  match changed
    [(i, (name, arg))] if i == acc
      && not (mentionsLoop loop arg) =>
      Some (if isConsOnto loop.element name arg then "reverse" else "fold")
    _ => None

-- The place of the parameter the base clause returns.
accumulatorAt : Expr -> List Pat -> Option Int
accumulatorAt base ps = match unwrapLoc base
  EVar v => findIndex (p => paramNameOf p == Some v) ps
  _ => None

selfArgs : Loop -> Expr -> Option (List Expr)
selfArgs loop e =
  let (hd, args) = appSpineOf e
  if isEVarNamed loop.self hd && length args == length loop.handedOn then
    Some args
  else
    None

-- `x :: acc` for the element itself.
isConsOnto : Pat -> String -> Expr -> Bool
isConsOnto element acc e = match unwrapLoc e
  EBinOp "::" x rest _ => isElement element x && isEVarNamed acc rest
  _ => False

-- ── recursions that build their result on the way back ───────────────────────

shapeName : Loop -> Expr -> Expr -> Option String
shapeName loop base step = do
  outcomes <- outcomesOf loop step
  let isFalse = isFalseLit base
  let isTrue = isTrueLit base
  match (unwrapLoc base, outcomes)
    (EListLit [], [Combine "::" _]) => Some "map"
    (EListLit [], [Combine "++" _]) => Some "flatMap"
    (EListLit [], [Combine "::" e, PassOn] | [PassOn, Combine "::" e]) =>
      Some (if isElement loop.element e then "filter" else "filterMap")
    (EVar "None", [Give e, PassOn] | [PassOn, Give e]) => foundName loop step e
    (_, [Combine "||" e]) if isFalse =>
      Some (if comparesWith loop.element e then "elem" else "any")
    (_, [Give t, PassOn] | [PassOn, Give t]) if isFalse
      && isTrueLit t => Some (if testsWith loop step then "elem" else "any")
    (_, [Combine "&&" _]) if isTrue => Some "all"
    (_, [Give f, PassOn] | [PassOn, Give f]) if isTrue && isFalseLit f =>
      Some "all"
    (ELit LUnit, [Combine ";" _]) => Some "each"
    (ELit (LString ""), [Combine "++" _]) => Some "foldMap"
    (ENumLit 0 _ _, [Combine "+" e]) => Some (if isOne e then
      "length"
    else if isOneOrZero e then
      "count"
    else
      "sum")
    (ENumLit 0 _ _, [Combine "+" e, PassOn] | [PassOn, Combine "+" e]) if isOne
      e => Some "count"
    _ => None

-- What a search that returns `e` for its first hit is.
foundName : Loop -> Expr -> Expr -> Option String
foundName loop step e = match (loop.element, unwrapLoc e)
  (element, EApp some found) if isEVarNamed "Some" some =>
    if isElement element found then
      Some "find"
    else match element
      PTuple [key, value] if testsWith Loop { loop | element = key } step
        && isElement value found => Some "lookup"
      _ => Some "findMap"
  _ => None

-- Whether the step branches on the element being equal to some value.
testsWith : Loop -> Expr -> Bool
testsWith loop step = match unwrapLoc step
  EIf c _ _ => comparesWith loop.element c
  EGuards ((GuardArm [GBool c] _) :: _) => comparesWith loop.element c
  _ => False

-- `x == v`, or `v == x`, for the element itself.
comparesWith : Pat -> Expr -> Bool
comparesWith element e = match unwrapLoc e
  EBinOp "==" l r _ => isElement element l || isElement element r
  _ => False

-- The element as its pattern names it, a tuple put together again included.
isElement : Pat -> Expr -> Bool
isElement p e = match (p, unwrapLoc e)
  (PVar x _ _, EVar v) => x == v
  (PTuple ps, ETuple es) =>
    length ps == length es && all (uncurry isElement) (zip ps es)
  _ => False

isOneOrZero : Expr -> Bool
isOneOrZero e = match unwrapLoc e
  EIf _ a b => isOne a && isZero b || isZero a && isOne b
  _ => False

isZero : Expr -> Bool
isZero e = match unwrapLoc e
  ENumLit 0 _ _ => True
  _ => False

isOne : Expr -> Bool
isOne e = match unwrapLoc e
  ENumLit 1 _ _ => True
  _ => False

-- What the step returns in each of its branches, at most two; `None` when some
-- branch is of another form.
outcomesOf : Loop -> Expr -> Option (List Outcome)
outcomesOf loop step = match branchesOf loop step
  Some [a, b] => traverse (outcomeOf loop) [a, b]
  _ => map (o => [o]) (outcomeOf loop step)

branchesOf : Loop -> Expr -> Option (List Expr)
branchesOf loop e = match unwrapLoc e
  EIf c a b if not (mentionsLoop loop c) => Some [a, b]
  EGuards [GuardArm [GBool c] a, GuardArm [GBool other] b] if not
      (mentionsLoop loop c)
    && isOtherwise other => Some [a, b]
  EMatch scrut [Arm _ [] a, Arm _ [] b] if not
    (mentionsLoop loop scrut) => Some [a, b]
  _ => None

isOtherwise : Expr -> Bool
isOtherwise e = isEVarNamed "otherwise" e || isTrueLit e

outcomeOf : Loop -> Expr -> Option Outcome
outcomeOf loop e = match unwrapLoc e
  EBinOp op l r _ if elem op ["::", "++", "||", "&&", "+"] => combined op l r
  EBlock [DoExpr first, DoExpr rest] => combined ";" first rest
  EBlock [DoLet _ _ PWild first _, DoExpr rest] => combined ";" first rest
  ELet _ _ PWild first rest => combined ";" first rest
  _ => match (continues loop e, mentionsLoop loop e)
    (True, _) => Some PassOn
    (_, False) => Some (Give e)
    _ => None
  where
    combined op l r
      | continues loop r && not (mentionsLoop loop l) = Some (Combine op l)
      | op == "+" && continues loop l && not (mentionsLoop loop r) =
        Some (Combine op r)
      | not (mentionsLoop loop l || mentionsLoop loop r) = Some (Give e)
      | otherwise = None

continues : Loop -> Expr -> Bool
continues loop e = recursiveCallOn loop.self loop.handedOn e

mentionsLoop : Loop -> Expr -> Bool
mentionsLoop loop e = mentionsVar loop.self e || mentionsVar loop.tail e

-- ── two lists in step ────────────────────────────────────────────────────────

-- `f (x :: xs) (y :: ys) = e :: f xs ys`, and `[]` in every other clause.
zipName : String -> List (List Pat, Expr) -> Option String
zipName name clauses = match partition (isZipStep << fst) clauses
  ([(ps, step)], bases) if all (isNilBody << snd) bases => do
    handedOn <- traverse argumentName ps
    let tails = filterMap consTailName ps
    match unwrapLoc step
      EBinOp "::" e rest _ if recursiveCallOn name handedOn rest
        && not (any (v => mentionsVar v e) (name :: tails)) =>
        Some (if isPairOf ps e then "zip" else "zipWith")
      _ => None
  _ => None

isZipStep : List Pat -> Bool
isZipStep ps = match filterMap consHead ps
  [x, y] => takesEveryElement x && takesEveryElement y
  _ => False

consHead : Pat -> Option Pat
consHead (PCons x _) = Some x
consHead _ = None

consTailName : Pat -> Option String
consTailName (PCons _ (PVar xs _ _)) = Some xs
consTailName _ = None

isPairOf : List Pat -> Expr -> Bool
isPairOf ps e = match (filterMap consHead ps, unwrapLoc e)
  ([x, y], ETuple [a, b]) => isElement x a && isElement y b
  _ => False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Lit" true) (mem "Loc" false) (mem "Pat" true))))
(DUse false (UseGroup ("list") ((mem "findIndex" false) (mem "indexed" false) (mem "partition" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "isFalseLit" false) (mem "isTrueLit" false) (mem "andThenEtaFn" false) (mem "appSpineOf" false) (mem "isEVarNamed" false) (mem "mentionsVar" false) (mem "paramNameOf" false) (mem "unwrapLoc" false))))
(DData Public "Function" () ((variant "Function" (ConNamed (field "name" (TyCon "String")) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "clauses" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))) ())
(DTypeSig true "functionsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "Function"))))
(DFunDef false "functionsOf" ((PVar "decls")) (EApp (EApp (EApp (EVar "foldRight") (EVar "addClause")) (EListLit)) (EVar "decls")))
(DTypeSig false "addClause" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyApp (TyCon "List") (TyCon "Function")) (TyApp (TyCon "List") (TyCon "Function")))))
(DFunDef false "addClause" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc")) (PVar "later")) (EApp (EApp (EVar "addClause") (ETuple (EVar "d") (EVar "loc"))) (EVar "later")))
(DFunDef false "addClause" ((PTuple (PCon "DFunDef" PWild (PVar "name") (PVar "ps") (PVar "body") PWild PWild) (PVar "loc")) (PCons (PVar "f") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "f") "name") (EVar "name")) (EBinOp "::" (ERecordUpdate (EVar "f") ((fa "loc" (EVar "loc")) (fa "clauses" (EBinOp "::" (ETuple (EVar "ps") (EVar "body")) (EFieldAccess (EVar "f") "clauses"))))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "addClause" ((PTuple (PCon "DFunDef" PWild (PVar "name") (PVar "ps") (PVar "body") PWild PWild) (PVar "loc")) (PVar "later")) (EBinOp "::" (ERecordCreate "Function" ((fa "name" (EVar "name")) (fa "loc" (EVar "loc")) (fa "clauses" (EListLit (ETuple (EVar "ps") (EVar "body")))))) (EVar "later")))
(DFunDef false "addClause" (PWild (PVar "later")) (EVar "later"))
(DTypeSig false "consPatVars" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "consPatVars" ((PCon "PCons" (PCon "PVar" (PVar "h") PWild PWild) (PCon "PVar" (PVar "t") PWild PWild))) (EApp (EVar "Some") (ETuple (EVar "h") (EVar "t"))))
(DFunDef false "consPatVars" (PWild) (EVar "None"))
(DTypeSig false "isNilPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isNilPat" ((PCon "PList" (PList))) (EVar "True"))
(DFunDef false "isNilPat" (PWild) (EVar "False"))
(DTypeSig false "isNilBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNilBody" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EListLit" (PList)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "plainVarNames" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "plainVarNames" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "plainVarNames" ((PCons (PVar "p") (PVar "ps"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "paramNameOf") (EVar "p"))) (ELam ((PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "n") (EVar "$sec$s")))) (EApp (EVar "plainVarNames") (EVar "ps"))))))
(DTypeSig false "consSplit" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "consSplit" ((PList) (PList)) (EVar "None"))
(DFunDef false "consSplit" ((PCons (PVar "np") (PVar "nps")) (PCons (PVar "cp") (PVar "cps"))) (EMatch (EApp (EVar "consPatVars") (EVar "cp")) (arm (PCon "Some" (PTuple (PVar "h") (PVar "t"))) () (EIf (EApp (EVar "isNilPat") (EVar "np")) (EApp (EApp (EVar "map") (ELam ((PVar "rest")) (ETuple (EVar "h") (EVar "t") (EBinOp "::" (EVar "t") (EVar "rest"))))) (EApp (EVar "plainVarNames") (EVar "cps"))) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "paramNameOf") (EVar "cp"))) (ELam ((PVar "v")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "h") (PVar "t") (PVar "rest"))) (ETuple (EVar "h") (EVar "t") (EBinOp "::" (EVar "v") (EVar "rest"))))) (EApp (EApp (EVar "consSplit") (EVar "nps")) (EVar "cps"))))))))
(DFunDef false "consSplit" (PWild PWild) (EVar "None"))
(DTypeSig false "argsAreVars" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "argsAreVars" ((PList) (PList)) (EVar "True"))
(DFunDef false "argsAreVars" ((PCons (PVar "n") (PVar "ns")) (PCons (PVar "a") (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (EVar "n")) (EVar "a")) (EApp (EApp (EVar "argsAreVars") (EVar "ns")) (EVar "rest"))))
(DFunDef false "argsAreVars" (PWild PWild) (EVar "False"))
(DTypeSig false "recursiveCallOn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "recursiveCallOn" ((PVar "name") (PVar "expected") (PVar "e")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EVar "appSpineOf") (EVar "e"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (EVar "name")) (EVar "hd")) (EApp (EApp (EVar "argsAreVars") (EVar "expected")) (EVar "args"))))))
(DTypeSig false "clauseMapTransform" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))))))
(DFunDef false "clauseMapTransform" ((PVar "name") (PVar "headV") (PVar "tailV") (PVar "expected") (PVar "body")) (EMatch (EApp (EVar "unwrapLoc") (EVar "body")) (arm (PCon "EBinOp" (PVar "op") (PVar "lhs") (PVar "rhs") PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EVar "recursiveCallOn") (EVar "name")) (EVar "expected")) (EVar "rhs"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThenEtaFn") (EVar "headV")) (EVar "lhs"))) (ELam ((PVar "g")) (EIf (EBinOp "||" (EApp (EApp (EVar "mentionsVar") (EVar "name")) (EVar "g")) (EApp (EApp (EVar "mentionsVar") (EVar "tailV")) (EVar "g"))) (EVar "None") (EApp (EVar "Some") (EVar "g")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "clauseMapPair" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "clauseMapPair" ((PVar "name") (PTuple (PVar "nilPs") (PVar "nilBody")) (PTuple (PVar "consPs") (PVar "consBody"))) (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isNilBody") (EVar "nilBody"))) (EBinOp "/=" (EApp (EVar "listLen") (EVar "nilPs")) (EApp (EVar "listLen") (EVar "consPs")))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "consSplit") (EVar "nilPs")) (EVar "consPs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "headV") (PVar "tailV") (PVar "expected")) () (EApp (EApp (EApp (EApp (EApp (EVar "clauseMapTransform") (EVar "name")) (EVar "headV")) (EVar "tailV")) (EVar "expected")) (EVar "consBody"))))))))
(DTypeSig true "clauseMapFnOf" (TyFun (TyCon "Function") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "clauseMapFnOf" ((PRec "Function" ((rf "name" (PLit (LString "map")))) true)) (EVar "None"))
(DFunDef false "clauseMapFnOf" ((PRec "Function" ((rf "name" None) (rf "clauses" None)) true)) (EMatch (EVar "clauses") (arm (PList (PVar "a") (PVar "b")) () (EMatch (EApp (EApp (EApp (EVar "clauseMapPair") (EVar "name")) (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Some") (EVar "g"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "clauseMapPair") (EVar "name")) (EVar "b")) (EVar "a"))))) (arm PWild () (EVar "None"))))
(DData Private "Loop" () ((variant "Loop" (ConNamed (field "self" (TyCon "String")) (field "element" (TyCon "Pat")) (field "tail" (TyCon "String")) (field "handedOn" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "Outcome" () ((variant "PassOn" (ConPos)) (variant "Give" (ConPos (TyCon "Expr"))) (variant "Combine" (ConPos (TyCon "String") (TyCon "Expr")))) ())
(DTypeSig true "libraryLoopOf" (TyFun (TyCon "Function") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "libraryLoopOf" ((PVar "f")) (ELetGroup ((lgb "unlessClauseMap" (clause ((PVar "found")) (EIf (EApp (EVar "isSome") (EApp (EVar "clauseMapFnOf") (EVar "f"))) (EVar "None") (EVar "found"))))) (EMatch (EFieldAccess (EVar "f") "clauses") (arm (PList (PVar "a") (PVar "b")) () (EMatch (EApp (EApp (EApp (EApp (EVar "loopName") (EFieldAccess (EVar "f") "name")) (EVar "True")) (EVar "a")) (EVar "b")) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "loopName") (EFieldAccess (EVar "f") "name")) (EVar "False")) (EVar "b")) (EVar "a")) (arm (PCon "None") () (EVar "None")) (arm (PVar "found") () (EApp (EVar "unlessClauseMap") (EVar "found"))))) (arm (PVar "found") () (EApp (EVar "unlessClauseMap") (EVar "found"))))) (arm (PList PWild PWild PWild) () (EApp (EApp (EVar "zipName") (EFieldAccess (EVar "f") "name")) (EFieldAccess (EVar "f") "clauses"))) (arm PWild () (EVar "None")))))
(DTypeSig false "loopName" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "loopName" ((PVar "name") (PVar "baseFirst") (PTuple (PVar "basePs") (PVar "base")) (PTuple (PVar "stepPs") (PVar "step"))) (EIf (EBinOp "/=" (EApp (EVar "length") (EVar "basePs")) (EApp (EVar "length") (EVar "stepPs"))) (EVar "None") (EMatch (EApp (EApp (EApp (EApp (EVar "loopOf") (EVar "name")) (EVar "baseFirst")) (EVar "basePs")) (EVar "stepPs")) (arm (PCon "None") () (EIf (EVar "baseFirst") (EVar "None") (EApp (EApp (EVar "zipName") (EVar "name")) (EListLit (ETuple (EVar "stepPs") (EVar "step")) (ETuple (EVar "basePs") (EVar "base")))))) (arm (PCon "Some" (PVar "loop")) () (EMatch (EApp (EApp (EApp (EApp (EVar "foldName") (EVar "loop")) (EVar "basePs")) (EVar "base")) (EVar "step")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "shapeName") (EVar "loop")) (EVar "base")) (EVar "step"))))))))
(DTypeSig false "loopOf" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "Loop")))))))
(DFunDef false "loopOf" ((PVar "name") (PVar "baseFirst") (PVar "basePs") (PVar "stepPs")) (EMatch (EApp (EApp (EVar "filter") (EVar "isConsPair")) (EApp (EApp (EVar "zip") (EVar "basePs")) (EVar "stepPs"))) (arm (PList (PTuple (PVar "basePat") (PCon "PCons" (PVar "x") (PCon "PVar" (PVar "xs") PWild PWild)))) ((GBool (EBinOp "&&" (EApp (EVar "takesEveryElement") (EVar "x")) (EApp (EApp (EVar "endsLoop") (EVar "baseFirst")) (EVar "basePat"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "argumentName")) (EVar "stepPs"))) (ELam ((PVar "handedOn")) (EApp (EVar "Some") (ERecordCreate "Loop" ((fa "self" (EVar "name")) (fa "element" (EVar "x")) (fa "tail" (EVar "xs")) (fa "handedOn" (EVar "handedOn")))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isConsPair" (TyFun (TyTuple (TyCon "Pat") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "isConsPair" ((PTuple PWild (PCon "PCons" PWild PWild))) (EVar "True"))
(DFunDef false "isConsPair" (PWild) (EVar "False"))
(DTypeSig false "argumentName" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "argumentName" ((PCon "PCons" PWild (PCon "PVar" (PVar "xs") PWild PWild))) (EApp (EVar "Some") (EVar "xs")))
(DFunDef false "argumentName" ((PVar "p")) (EApp (EVar "paramNameOf") (EVar "p")))
(DTypeSig false "endsLoop" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "endsLoop" ((PVar "baseFirst") (PVar "p")) (EBinOp "||" (EApp (EVar "isNilPat") (EVar "p")) (EBinOp "&&" (EApp (EVar "not") (EVar "baseFirst")) (EApp (EVar "isAnyPat") (EVar "p")))))
(DTypeSig false "isAnyPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isAnyPat" ((POr (PCon "PWild") (PCon "PVar" PWild PWild PWild))) (EVar "True"))
(DFunDef false "isAnyPat" (PWild) (EVar "False"))
(DTypeSig false "takesEveryElement" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "takesEveryElement" ((POr (PCon "PWild") (PCon "PVar" PWild PWild PWild))) (EVar "True"))
(DFunDef false "takesEveryElement" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "all") (EVar "takesEveryElement")) (EVar "ps")))
(DFunDef false "takesEveryElement" ((POr (PCon "PLoc" PWild (PVar "p")) (PCon "PAnn" (PVar "p") PWild) (PCon "PAs" PWild PWild PWild (PVar "p")))) (EApp (EVar "takesEveryElement") (EVar "p")))
(DFunDef false "takesEveryElement" ((POr (PCon "PLit" PWild) (PCon "PCon" PWild PWild PWild) (PCon "PCons" PWild PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild))) (EVar "False"))
(DTypeSig false "foldName" (TyFun (TyCon "Loop") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "foldName" ((PVar "loop") (PVar "basePs") (PVar "base") (PVar "step")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "accumulatorAt") (EVar "base")) (EVar "basePs"))) (ELam ((PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selfArgs") (EVar "loop")) (EVar "step"))) (ELam ((PVar "args")) (ELet false (PVar "changed") (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PTuple (PVar "name") (PVar "arg")))) (EApp (EVar "not") (EApp (EApp (EVar "isEVarNamed") (EVar "name")) (EVar "arg"))))) (EApp (EVar "indexed") (EApp (EApp (EVar "zip") (EFieldAccess (EVar "loop") "handedOn")) (EVar "args")))) (EMatch (EVar "changed") (arm (PList (PTuple (PVar "i") (PTuple (PVar "name") (PVar "arg")))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "i") (EVar "acc")) (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "arg")))))) (EApp (EVar "Some") (EIf (EApp (EApp (EApp (EVar "isConsOnto") (EFieldAccess (EVar "loop") "element")) (EVar "name")) (EVar "arg")) (ELit (LString "reverse")) (ELit (LString "fold"))))) (arm PWild () (EVar "None")))))))))
(DTypeSig false "accumulatorAt" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "accumulatorAt" ((PVar "base") (PVar "ps")) (EMatch (EApp (EVar "unwrapLoc") (EVar "base")) (arm (PCon "EVar" (PVar "v")) () (EApp (EApp (EVar "findIndex") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "paramNameOf") (EVar "p")) (EApp (EVar "Some") (EVar "v"))))) (EVar "ps"))) (arm PWild () (EVar "None"))))
(DTypeSig false "selfArgs" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "selfArgs" ((PVar "loop") (PVar "e")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EVar "appSpineOf") (EVar "e"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (EFieldAccess (EVar "loop") "self")) (EVar "hd")) (EBinOp "==" (EApp (EVar "length") (EVar "args")) (EApp (EVar "length") (EFieldAccess (EVar "loop") "handedOn")))) (EApp (EVar "Some") (EVar "args")) (EVar "None")))))
(DTypeSig false "isConsOnto" (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "isConsOnto" ((PVar "element") (PVar "acc") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "::")) (PVar "x") (PVar "rest") PWild) () (EBinOp "&&" (EApp (EApp (EVar "isElement") (EVar "element")) (EVar "x")) (EApp (EApp (EVar "isEVarNamed") (EVar "acc")) (EVar "rest")))) (arm PWild () (EVar "False"))))
(DTypeSig false "shapeName" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "shapeName" ((PVar "loop") (PVar "base") (PVar "step")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "outcomesOf") (EVar "loop")) (EVar "step"))) (ELam ((PVar "outcomes")) (ELet false (PVar "isFalse") (EApp (EVar "isFalseLit") (EVar "base")) (ELet false (PVar "isTrue") (EApp (EVar "isTrueLit") (EVar "base")) (EMatch (ETuple (EApp (EVar "unwrapLoc") (EVar "base")) (EVar "outcomes")) (arm (PTuple (PCon "EListLit" (PList)) (PList (PCon "Combine" (PLit (LString "::")) PWild))) () (EApp (EVar "Some") (ELit (LString "map")))) (arm (PTuple (PCon "EListLit" (PList)) (PList (PCon "Combine" (PLit (LString "++")) PWild))) () (EApp (EVar "Some") (ELit (LString "flatMap")))) (arm (PTuple (PCon "EListLit" (PList)) (POr (PList (PCon "Combine" (PLit (LString "::")) (PVar "e")) (PCon "PassOn")) (PList (PCon "PassOn") (PCon "Combine" (PLit (LString "::")) (PVar "e"))))) () (EApp (EVar "Some") (EIf (EApp (EApp (EVar "isElement") (EFieldAccess (EVar "loop") "element")) (EVar "e")) (ELit (LString "filter")) (ELit (LString "filterMap"))))) (arm (PTuple (PCon "EVar" (PLit (LString "None"))) (POr (PList (PCon "Give" (PVar "e")) (PCon "PassOn")) (PList (PCon "PassOn") (PCon "Give" (PVar "e"))))) () (EApp (EApp (EApp (EVar "foundName") (EVar "loop")) (EVar "step")) (EVar "e"))) (arm (PTuple PWild (PList (PCon "Combine" (PLit (LString "||")) (PVar "e")))) ((GBool (EVar "isFalse"))) (EApp (EVar "Some") (EIf (EApp (EApp (EVar "comparesWith") (EFieldAccess (EVar "loop") "element")) (EVar "e")) (ELit (LString "elem")) (ELit (LString "any"))))) (arm (PTuple PWild (POr (PList (PCon "Give" (PVar "t")) (PCon "PassOn")) (PList (PCon "PassOn") (PCon "Give" (PVar "t"))))) ((GBool (EBinOp "&&" (EVar "isFalse") (EApp (EVar "isTrueLit") (EVar "t"))))) (EApp (EVar "Some") (EIf (EApp (EApp (EVar "testsWith") (EVar "loop")) (EVar "step")) (ELit (LString "elem")) (ELit (LString "any"))))) (arm (PTuple PWild (PList (PCon "Combine" (PLit (LString "&&")) PWild))) ((GBool (EVar "isTrue"))) (EApp (EVar "Some") (ELit (LString "all")))) (arm (PTuple PWild (POr (PList (PCon "Give" (PVar "f")) (PCon "PassOn")) (PList (PCon "PassOn") (PCon "Give" (PVar "f"))))) ((GBool (EBinOp "&&" (EVar "isTrue") (EApp (EVar "isFalseLit") (EVar "f"))))) (EApp (EVar "Some") (ELit (LString "all")))) (arm (PTuple (PCon "ELit" (PCon "LUnit")) (PList (PCon "Combine" (PLit (LString ";")) PWild))) () (EApp (EVar "Some") (ELit (LString "each")))) (arm (PTuple (PCon "ELit" (PCon "LString" (PLit (LString "")))) (PList (PCon "Combine" (PLit (LString "++")) PWild))) () (EApp (EVar "Some") (ELit (LString "foldMap")))) (arm (PTuple (PCon "ENumLit" (PLit (LInt 0)) PWild PWild) (PList (PCon "Combine" (PLit (LString "+")) (PVar "e")))) () (EApp (EVar "Some") (EIf (EApp (EVar "isOne") (EVar "e")) (ELit (LString "length")) (EIf (EApp (EVar "isOneOrZero") (EVar "e")) (ELit (LString "count")) (ELit (LString "sum")))))) (arm (PTuple (PCon "ENumLit" (PLit (LInt 0)) PWild PWild) (POr (PList (PCon "Combine" (PLit (LString "+")) (PVar "e")) (PCon "PassOn")) (PList (PCon "PassOn") (PCon "Combine" (PLit (LString "+")) (PVar "e"))))) ((GBool (EApp (EVar "isOne") (EVar "e")))) (EApp (EVar "Some") (ELit (LString "count")))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "foundName" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "foundName" ((PVar "loop") (PVar "step") (PVar "e")) (EMatch (ETuple (EFieldAccess (EVar "loop") "element") (EApp (EVar "unwrapLoc") (EVar "e"))) (arm (PTuple (PVar "element") (PCon "EApp" (PVar "some") (PVar "found"))) ((GBool (EApp (EApp (EVar "isEVarNamed") (ELit (LString "Some"))) (EVar "some")))) (EIf (EApp (EApp (EVar "isElement") (EVar "element")) (EVar "found")) (EApp (EVar "Some") (ELit (LString "find"))) (EMatch (EVar "element") (arm (PCon "PTuple" (PList (PVar "key") (PVar "value"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "testsWith") (EVariantUpdate "Loop" (EVar "loop") ((fa "element" (EVar "key"))))) (EVar "step")) (EApp (EApp (EVar "isElement") (EVar "value")) (EVar "found"))))) (EApp (EVar "Some") (ELit (LString "lookup")))) (arm PWild () (EApp (EVar "Some") (ELit (LString "findMap"))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "testsWith" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "testsWith" ((PVar "loop") (PVar "step")) (EMatch (EApp (EVar "unwrapLoc") (EVar "step")) (arm (PCon "EIf" (PVar "c") PWild PWild) () (EApp (EApp (EVar "comparesWith") (EFieldAccess (EVar "loop") "element")) (EVar "c"))) (arm (PCon "EGuards" (PCons (PCon "GuardArm" (PList (PCon "GBool" (PVar "c"))) PWild) PWild)) () (EApp (EApp (EVar "comparesWith") (EFieldAccess (EVar "loop") "element")) (EVar "c"))) (arm PWild () (EVar "False"))))
(DTypeSig false "comparesWith" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "comparesWith" ((PVar "element") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "==")) (PVar "l") (PVar "r") PWild) () (EBinOp "||" (EApp (EApp (EVar "isElement") (EVar "element")) (EVar "l")) (EApp (EApp (EVar "isElement") (EVar "element")) (EVar "r")))) (arm PWild () (EVar "False"))))
(DTypeSig false "isElement" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isElement" ((PVar "p") (PVar "e")) (EMatch (ETuple (EVar "p") (EApp (EVar "unwrapLoc") (EVar "e"))) (arm (PTuple (PCon "PVar" (PVar "x") PWild PWild) (PCon "EVar" (PVar "v"))) () (EBinOp "==" (EVar "x") (EVar "v"))) (arm (PTuple (PCon "PTuple" (PVar "ps")) (PCon "ETuple" (PVar "es"))) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "ps")) (EApp (EVar "length") (EVar "es"))) (EApp (EApp (EVar "all") (EApp (EVar "uncurry") (EVar "isElement"))) (EApp (EApp (EVar "zip") (EVar "ps")) (EVar "es"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isOneOrZero" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isOneOrZero" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EIf" PWild (PVar "a") (PVar "b")) () (EBinOp "||" (EBinOp "&&" (EApp (EVar "isOne") (EVar "a")) (EApp (EVar "isZero") (EVar "b"))) (EBinOp "&&" (EApp (EVar "isZero") (EVar "a")) (EApp (EVar "isOne") (EVar "b"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isZero" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isZero" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ENumLit" (PLit (LInt 0)) PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isOne" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isOne" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ENumLit" (PLit (LInt 1)) PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "outcomesOf" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Outcome"))))))
(DFunDef false "outcomesOf" ((PVar "loop") (PVar "step")) (EMatch (EApp (EApp (EVar "branchesOf") (EVar "loop")) (EVar "step")) (arm (PCon "Some" (PList (PVar "a") (PVar "b"))) () (EApp (EApp (EVar "traverse") (EApp (EVar "outcomeOf") (EVar "loop"))) (EListLit (EVar "a") (EVar "b")))) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EListLit (EVar "o")))) (EApp (EApp (EVar "outcomeOf") (EVar "loop")) (EVar "step"))))))
(DTypeSig false "branchesOf" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "branchesOf" ((PVar "loop") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EIf" (PVar "c") (PVar "a") (PVar "b")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "c"))))) (EApp (EVar "Some") (EListLit (EVar "a") (EVar "b")))) (arm (PCon "EGuards" (PList (PCon "GuardArm" (PList (PCon "GBool" (PVar "c"))) (PVar "a")) (PCon "GuardArm" (PList (PCon "GBool" (PVar "other"))) (PVar "b")))) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "c"))) (EApp (EVar "isOtherwise") (EVar "other"))))) (EApp (EVar "Some") (EListLit (EVar "a") (EVar "b")))) (arm (PCon "EMatch" (PVar "scrut") (PList (PCon "Arm" PWild (PList) (PVar "a")) (PCon "Arm" PWild (PList) (PVar "b")))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "scrut"))))) (EApp (EVar "Some") (EListLit (EVar "a") (EVar "b")))) (arm PWild () (EVar "None"))))
(DTypeSig false "isOtherwise" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isOtherwise" ((PVar "e")) (EBinOp "||" (EApp (EApp (EVar "isEVarNamed") (ELit (LString "otherwise"))) (EVar "e")) (EApp (EVar "isTrueLit") (EVar "e"))))
(DTypeSig false "outcomeOf" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Outcome")))))
(DFunDef false "outcomeOf" ((PVar "loop") (PVar "e")) (ELetGroup ((lgb "combined" (clause ((PVar "op") (PVar "l") (PVar "r")) (EIf (EBinOp "&&" (EApp (EApp (EVar "continues") (EVar "loop")) (EVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "l")))) (EApp (EVar "Some") (EApp (EApp (EVar "Combine") (EVar "op")) (EVar "l"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EApp (EApp (EVar "continues") (EVar "loop")) (EVar "l"))) (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "r")))) (EApp (EVar "Some") (EApp (EApp (EVar "Combine") (EVar "op")) (EVar "r"))) (EIf (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "l")) (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "r")))) (EApp (EVar "Some") (EApp (EVar "Give") (EVar "e"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild) ((GBool (EApp (EApp (EVar "elem") (EVar "op")) (EListLit (ELit (LString "::")) (ELit (LString "++")) (ELit (LString "||")) (ELit (LString "&&")) (ELit (LString "+")))))) (EApp (EApp (EApp (EVar "combined") (EVar "op")) (EVar "l")) (EVar "r"))) (arm (PCon "EBlock" (PList (PCon "DoExpr" (PVar "first")) (PCon "DoExpr" (PVar "rest")))) () (EApp (EApp (EApp (EVar "combined") (ELit (LString ";"))) (EVar "first")) (EVar "rest"))) (arm (PCon "EBlock" (PList (PCon "DoLet" PWild PWild (PCon "PWild") (PVar "first") PWild) (PCon "DoExpr" (PVar "rest")))) () (EApp (EApp (EApp (EVar "combined") (ELit (LString ";"))) (EVar "first")) (EVar "rest"))) (arm (PCon "ELet" PWild PWild (PCon "PWild") (PVar "first") (PVar "rest")) () (EApp (EApp (EApp (EVar "combined") (ELit (LString ";"))) (EVar "first")) (EVar "rest"))) (arm PWild () (EMatch (ETuple (EApp (EApp (EVar "continues") (EVar "loop")) (EVar "e")) (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "e"))) (arm (PTuple (PCon "True") PWild) () (EApp (EVar "Some") (EVar "PassOn"))) (arm (PTuple PWild (PCon "False")) () (EApp (EVar "Some") (EApp (EVar "Give") (EVar "e")))) (arm PWild () (EVar "None")))))))
(DTypeSig false "continues" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "continues" ((PVar "loop") (PVar "e")) (EApp (EApp (EApp (EVar "recursiveCallOn") (EFieldAccess (EVar "loop") "self")) (EFieldAccess (EVar "loop") "handedOn")) (EVar "e")))
(DTypeSig false "mentionsLoop" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "mentionsLoop" ((PVar "loop") (PVar "e")) (EBinOp "||" (EApp (EApp (EVar "mentionsVar") (EFieldAccess (EVar "loop") "self")) (EVar "e")) (EApp (EApp (EVar "mentionsVar") (EFieldAccess (EVar "loop") "tail")) (EVar "e"))))
(DTypeSig false "zipName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "zipName" ((PVar "name") (PVar "clauses")) (EMatch (EApp (EApp (EVar "partition") (EBinOp "<<" (EVar "isZipStep") (EVar "fst"))) (EVar "clauses")) (arm (PTuple (PList (PTuple (PVar "ps") (PVar "step"))) (PVar "bases")) ((GBool (EApp (EApp (EVar "all") (EBinOp "<<" (EVar "isNilBody") (EVar "snd"))) (EVar "bases")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "argumentName")) (EVar "ps"))) (ELam ((PVar "handedOn")) (ELet false (PVar "tails") (EApp (EApp (EVar "filterMap") (EVar "consTailName")) (EVar "ps")) (EMatch (EApp (EVar "unwrapLoc") (EVar "step")) (arm (PCon "EBinOp" (PLit (LString "::")) (PVar "e") (PVar "rest") PWild) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EVar "recursiveCallOn") (EVar "name")) (EVar "handedOn")) (EVar "rest")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "v")) (EApp (EApp (EVar "mentionsVar") (EVar "v")) (EVar "e")))) (EBinOp "::" (EVar "name") (EVar "tails"))))))) (EApp (EVar "Some") (EIf (EApp (EApp (EVar "isPairOf") (EVar "ps")) (EVar "e")) (ELit (LString "zip")) (ELit (LString "zipWith"))))) (arm PWild () (EVar "None"))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isZipStep" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "isZipStep" ((PVar "ps")) (EMatch (EApp (EApp (EVar "filterMap") (EVar "consHead")) (EVar "ps")) (arm (PList (PVar "x") (PVar "y")) () (EBinOp "&&" (EApp (EVar "takesEveryElement") (EVar "x")) (EApp (EVar "takesEveryElement") (EVar "y")))) (arm PWild () (EVar "False"))))
(DTypeSig false "consHead" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "Pat"))))
(DFunDef false "consHead" ((PCon "PCons" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "consHead" (PWild) (EVar "None"))
(DTypeSig false "consTailName" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "consTailName" ((PCon "PCons" PWild (PCon "PVar" (PVar "xs") PWild PWild))) (EApp (EVar "Some") (EVar "xs")))
(DFunDef false "consTailName" (PWild) (EVar "None"))
(DTypeSig false "isPairOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isPairOf" ((PVar "ps") (PVar "e")) (EMatch (ETuple (EApp (EApp (EVar "filterMap") (EVar "consHead")) (EVar "ps")) (EApp (EVar "unwrapLoc") (EVar "e"))) (arm (PTuple (PList (PVar "x") (PVar "y")) (PCon "ETuple" (PList (PVar "a") (PVar "b")))) () (EBinOp "&&" (EApp (EApp (EVar "isElement") (EVar "x")) (EVar "a")) (EApp (EApp (EVar "isElement") (EVar "y")) (EVar "b")))) (arm PWild () (EVar "False"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Lit" true) (mem "Loc" false) (mem "Pat" true))))
(DUse false (UseGroup ("list") ((mem "findIndex" false) (mem "indexed" false) (mem "partition" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "isFalseLit" false) (mem "isTrueLit" false) (mem "andThenEtaFn" false) (mem "appSpineOf" false) (mem "isEVarNamed" false) (mem "mentionsVar" false) (mem "paramNameOf" false) (mem "unwrapLoc" false))))
(DData Public "Function" () ((variant "Function" (ConNamed (field "name" (TyCon "String")) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "clauses" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))) ())
(DTypeSig true "functionsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "Function"))))
(DFunDef false "functionsOf" ((PVar "decls")) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "addClause")) (EListLit)) (EVar "decls")))
(DTypeSig false "addClause" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyApp (TyCon "List") (TyCon "Function")) (TyApp (TyCon "List") (TyCon "Function")))))
(DFunDef false "addClause" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc")) (PVar "later")) (EApp (EApp (EVar "addClause") (ETuple (EVar "d") (EVar "loc"))) (EVar "later")))
(DFunDef false "addClause" ((PTuple (PCon "DFunDef" PWild (PVar "name") (PVar "ps") (PVar "body") PWild PWild) (PVar "loc")) (PCons (PVar "f") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "f") "name") (EVar "name")) (EBinOp "::" (ERecordUpdate (EVar "f") ((fa "loc" (EVar "loc")) (fa "clauses" (EBinOp "::" (ETuple (EVar "ps") (EVar "body")) (EFieldAccess (EVar "f") "clauses"))))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "addClause" ((PTuple (PCon "DFunDef" PWild (PVar "name") (PVar "ps") (PVar "body") PWild PWild) (PVar "loc")) (PVar "later")) (EBinOp "::" (ERecordCreate "Function" ((fa "name" (EVar "name")) (fa "loc" (EVar "loc")) (fa "clauses" (EListLit (ETuple (EVar "ps") (EVar "body")))))) (EVar "later")))
(DFunDef false "addClause" (PWild (PVar "later")) (EVar "later"))
(DTypeSig false "consPatVars" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "consPatVars" ((PCon "PCons" (PCon "PVar" (PVar "h") PWild PWild) (PCon "PVar" (PVar "t") PWild PWild))) (EApp (EVar "Some") (ETuple (EVar "h") (EVar "t"))))
(DFunDef false "consPatVars" (PWild) (EVar "None"))
(DTypeSig false "isNilPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isNilPat" ((PCon "PList" (PList))) (EVar "True"))
(DFunDef false "isNilPat" (PWild) (EVar "False"))
(DTypeSig false "isNilBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNilBody" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EListLit" (PList)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "plainVarNames" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "plainVarNames" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "plainVarNames" ((PCons (PVar "p") (PVar "ps"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "paramNameOf") (EVar "p"))) (ELam ((PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "n") (EVar "$sec$s")))) (EApp (EVar "plainVarNames") (EVar "ps"))))))
(DTypeSig false "consSplit" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "consSplit" ((PList) (PList)) (EVar "None"))
(DFunDef false "consSplit" ((PCons (PVar "np") (PVar "nps")) (PCons (PVar "cp") (PVar "cps"))) (EMatch (EApp (EVar "consPatVars") (EVar "cp")) (arm (PCon "Some" (PTuple (PVar "h") (PVar "t"))) () (EIf (EApp (EVar "isNilPat") (EVar "np")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rest")) (ETuple (EVar "h") (EVar "t") (EBinOp "::" (EVar "t") (EVar "rest"))))) (EApp (EVar "plainVarNames") (EVar "cps"))) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "paramNameOf") (EVar "cp"))) (ELam ((PVar "v")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "h") (PVar "t") (PVar "rest"))) (ETuple (EVar "h") (EVar "t") (EBinOp "::" (EVar "v") (EVar "rest"))))) (EApp (EApp (EVar "consSplit") (EVar "nps")) (EVar "cps"))))))))
(DFunDef false "consSplit" (PWild PWild) (EVar "None"))
(DTypeSig false "argsAreVars" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "argsAreVars" ((PList) (PList)) (EVar "True"))
(DFunDef false "argsAreVars" ((PCons (PVar "n") (PVar "ns")) (PCons (PVar "a") (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (EVar "n")) (EVar "a")) (EApp (EApp (EVar "argsAreVars") (EVar "ns")) (EVar "rest"))))
(DFunDef false "argsAreVars" (PWild PWild) (EVar "False"))
(DTypeSig false "recursiveCallOn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "recursiveCallOn" ((PVar "name") (PVar "expected") (PVar "e")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EVar "appSpineOf") (EVar "e"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (EVar "name")) (EVar "hd")) (EApp (EApp (EVar "argsAreVars") (EVar "expected")) (EVar "args"))))))
(DTypeSig false "clauseMapTransform" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))))))
(DFunDef false "clauseMapTransform" ((PVar "name") (PVar "headV") (PVar "tailV") (PVar "expected") (PVar "body")) (EMatch (EApp (EVar "unwrapLoc") (EVar "body")) (arm (PCon "EBinOp" (PVar "op") (PVar "lhs") (PVar "rhs") PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EVar "recursiveCallOn") (EVar "name")) (EVar "expected")) (EVar "rhs"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThenEtaFn") (EVar "headV")) (EVar "lhs"))) (ELam ((PVar "g")) (EIf (EBinOp "||" (EApp (EApp (EVar "mentionsVar") (EVar "name")) (EVar "g")) (EApp (EApp (EVar "mentionsVar") (EVar "tailV")) (EVar "g"))) (EVar "None") (EApp (EVar "Some") (EVar "g")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "clauseMapPair" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "clauseMapPair" ((PVar "name") (PTuple (PVar "nilPs") (PVar "nilBody")) (PTuple (PVar "consPs") (PVar "consBody"))) (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isNilBody") (EVar "nilBody"))) (EBinOp "/=" (EApp (EVar "listLen") (EVar "nilPs")) (EApp (EVar "listLen") (EVar "consPs")))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "consSplit") (EVar "nilPs")) (EVar "consPs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "headV") (PVar "tailV") (PVar "expected")) () (EApp (EApp (EApp (EApp (EApp (EVar "clauseMapTransform") (EVar "name")) (EVar "headV")) (EVar "tailV")) (EVar "expected")) (EVar "consBody"))))))))
(DTypeSig true "clauseMapFnOf" (TyFun (TyCon "Function") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "clauseMapFnOf" ((PRec "Function" ((rf "name" (PLit (LString "map")))) true)) (EVar "None"))
(DFunDef false "clauseMapFnOf" ((PRec "Function" ((rf "name" None) (rf "clauses" None)) true)) (EMatch (EVar "clauses") (arm (PList (PVar "a") (PVar "b")) () (EMatch (EApp (EApp (EApp (EVar "clauseMapPair") (EVar "name")) (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Some") (EVar "g"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "clauseMapPair") (EVar "name")) (EVar "b")) (EVar "a"))))) (arm PWild () (EVar "None"))))
(DData Private "Loop" () ((variant "Loop" (ConNamed (field "self" (TyCon "String")) (field "element" (TyCon "Pat")) (field "tail" (TyCon "String")) (field "handedOn" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "Outcome" () ((variant "PassOn" (ConPos)) (variant "Give" (ConPos (TyCon "Expr"))) (variant "Combine" (ConPos (TyCon "String") (TyCon "Expr")))) ())
(DTypeSig true "libraryLoopOf" (TyFun (TyCon "Function") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "libraryLoopOf" ((PVar "f")) (ELetGroup ((lgb "unlessClauseMap" (clause ((PVar "found")) (EIf (EApp (EVar "isSome") (EApp (EVar "clauseMapFnOf") (EVar "f"))) (EVar "None") (EVar "found"))))) (EMatch (EFieldAccess (EVar "f") "clauses") (arm (PList (PVar "a") (PVar "b")) () (EMatch (EApp (EApp (EApp (EApp (EVar "loopName") (EFieldAccess (EVar "f") "name")) (EVar "True")) (EVar "a")) (EVar "b")) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "loopName") (EFieldAccess (EVar "f") "name")) (EVar "False")) (EVar "b")) (EVar "a")) (arm (PCon "None") () (EVar "None")) (arm (PVar "found") () (EApp (EVar "unlessClauseMap") (EVar "found"))))) (arm (PVar "found") () (EApp (EVar "unlessClauseMap") (EVar "found"))))) (arm (PList PWild PWild PWild) () (EApp (EApp (EVar "zipName") (EFieldAccess (EVar "f") "name")) (EFieldAccess (EVar "f") "clauses"))) (arm PWild () (EVar "None")))))
(DTypeSig false "loopName" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "loopName" ((PVar "name") (PVar "baseFirst") (PTuple (PVar "basePs") (PVar "base")) (PTuple (PVar "stepPs") (PVar "step"))) (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EVar "basePs")) (EApp (EMethodRef "length") (EVar "stepPs"))) (EVar "None") (EMatch (EApp (EApp (EApp (EApp (EVar "loopOf") (EVar "name")) (EVar "baseFirst")) (EVar "basePs")) (EVar "stepPs")) (arm (PCon "None") () (EIf (EVar "baseFirst") (EVar "None") (EApp (EApp (EVar "zipName") (EVar "name")) (EListLit (ETuple (EVar "stepPs") (EVar "step")) (ETuple (EVar "basePs") (EVar "base")))))) (arm (PCon "Some" (PVar "loop")) () (EMatch (EApp (EApp (EApp (EApp (EVar "foldName") (EVar "loop")) (EVar "basePs")) (EVar "base")) (EVar "step")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "shapeName") (EVar "loop")) (EVar "base")) (EVar "step"))))))))
(DTypeSig false "loopOf" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "Loop")))))))
(DFunDef false "loopOf" ((PVar "name") (PVar "baseFirst") (PVar "basePs") (PVar "stepPs")) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "isConsPair")) (EApp (EApp (EVar "zip") (EVar "basePs")) (EVar "stepPs"))) (arm (PList (PTuple (PVar "basePat") (PCon "PCons" (PVar "x") (PCon "PVar" (PVar "xs") PWild PWild)))) ((GBool (EBinOp "&&" (EApp (EVar "takesEveryElement") (EVar "x")) (EApp (EApp (EVar "endsLoop") (EVar "baseFirst")) (EVar "basePat"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "argumentName")) (EVar "stepPs"))) (ELam ((PVar "handedOn")) (EApp (EVar "Some") (ERecordCreate "Loop" ((fa "self" (EVar "name")) (fa "element" (EVar "x")) (fa "tail" (EVar "xs")) (fa "handedOn" (EVar "handedOn")))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isConsPair" (TyFun (TyTuple (TyCon "Pat") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "isConsPair" ((PTuple PWild (PCon "PCons" PWild PWild))) (EVar "True"))
(DFunDef false "isConsPair" (PWild) (EVar "False"))
(DTypeSig false "argumentName" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "argumentName" ((PCon "PCons" PWild (PCon "PVar" (PVar "xs") PWild PWild))) (EApp (EVar "Some") (EVar "xs")))
(DFunDef false "argumentName" ((PVar "p")) (EApp (EVar "paramNameOf") (EVar "p")))
(DTypeSig false "endsLoop" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "endsLoop" ((PVar "baseFirst") (PVar "p")) (EBinOp "||" (EApp (EVar "isNilPat") (EVar "p")) (EBinOp "&&" (EApp (EVar "not") (EVar "baseFirst")) (EApp (EVar "isAnyPat") (EVar "p")))))
(DTypeSig false "isAnyPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isAnyPat" ((POr (PCon "PWild") (PCon "PVar" PWild PWild PWild))) (EVar "True"))
(DFunDef false "isAnyPat" (PWild) (EVar "False"))
(DTypeSig false "takesEveryElement" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "takesEveryElement" ((POr (PCon "PWild") (PCon "PVar" PWild PWild PWild))) (EVar "True"))
(DFunDef false "takesEveryElement" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "all") (EVar "takesEveryElement")) (EVar "ps")))
(DFunDef false "takesEveryElement" ((POr (PCon "PLoc" PWild (PVar "p")) (PCon "PAnn" (PVar "p") PWild) (PCon "PAs" PWild PWild PWild (PVar "p")))) (EApp (EVar "takesEveryElement") (EVar "p")))
(DFunDef false "takesEveryElement" ((POr (PCon "PLit" PWild) (PCon "PCon" PWild PWild PWild) (PCon "PCons" PWild PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild))) (EVar "False"))
(DTypeSig false "foldName" (TyFun (TyCon "Loop") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "foldName" ((PVar "loop") (PVar "basePs") (PVar "base") (PVar "step")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "accumulatorAt") (EVar "base")) (EVar "basePs"))) (ELam ((PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selfArgs") (EVar "loop")) (EVar "step"))) (ELam ((PVar "args")) (ELet false (PVar "changed") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PTuple (PVar "name") (PVar "arg")))) (EApp (EVar "not") (EApp (EApp (EVar "isEVarNamed") (EVar "name")) (EVar "arg"))))) (EApp (EVar "indexed") (EApp (EApp (EVar "zip") (EFieldAccess (EVar "loop") "handedOn")) (EVar "args")))) (EMatch (EVar "changed") (arm (PList (PTuple (PVar "i") (PTuple (PVar "name") (PVar "arg")))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "i") (EVar "acc")) (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "arg")))))) (EApp (EVar "Some") (EIf (EApp (EApp (EApp (EVar "isConsOnto") (EFieldAccess (EVar "loop") "element")) (EVar "name")) (EVar "arg")) (ELit (LString "reverse")) (ELit (LString "fold"))))) (arm PWild () (EVar "None")))))))))
(DTypeSig false "accumulatorAt" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "accumulatorAt" ((PVar "base") (PVar "ps")) (EMatch (EApp (EVar "unwrapLoc") (EVar "base")) (arm (PCon "EVar" (PVar "v")) () (EApp (EApp (EVar "findIndex") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "paramNameOf") (EVar "p")) (EApp (EVar "Some") (EVar "v"))))) (EVar "ps"))) (arm PWild () (EVar "None"))))
(DTypeSig false "selfArgs" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "selfArgs" ((PVar "loop") (PVar "e")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EVar "appSpineOf") (EVar "e"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (EFieldAccess (EVar "loop") "self")) (EVar "hd")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "args")) (EApp (EMethodRef "length") (EFieldAccess (EVar "loop") "handedOn")))) (EApp (EVar "Some") (EVar "args")) (EVar "None")))))
(DTypeSig false "isConsOnto" (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "isConsOnto" ((PVar "element") (PVar "acc") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "::")) (PVar "x") (PVar "rest") PWild) () (EBinOp "&&" (EApp (EApp (EVar "isElement") (EVar "element")) (EVar "x")) (EApp (EApp (EVar "isEVarNamed") (EVar "acc")) (EVar "rest")))) (arm PWild () (EVar "False"))))
(DTypeSig false "shapeName" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "shapeName" ((PVar "loop") (PVar "base") (PVar "step")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "outcomesOf") (EVar "loop")) (EVar "step"))) (ELam ((PVar "outcomes")) (ELet false (PVar "isFalse") (EApp (EVar "isFalseLit") (EVar "base")) (ELet false (PVar "isTrue") (EApp (EVar "isTrueLit") (EVar "base")) (EMatch (ETuple (EApp (EVar "unwrapLoc") (EVar "base")) (EVar "outcomes")) (arm (PTuple (PCon "EListLit" (PList)) (PList (PCon "Combine" (PLit (LString "::")) PWild))) () (EApp (EVar "Some") (ELit (LString "map")))) (arm (PTuple (PCon "EListLit" (PList)) (PList (PCon "Combine" (PLit (LString "++")) PWild))) () (EApp (EVar "Some") (ELit (LString "flatMap")))) (arm (PTuple (PCon "EListLit" (PList)) (POr (PList (PCon "Combine" (PLit (LString "::")) (PVar "e")) (PCon "PassOn")) (PList (PCon "PassOn") (PCon "Combine" (PLit (LString "::")) (PVar "e"))))) () (EApp (EVar "Some") (EIf (EApp (EApp (EVar "isElement") (EFieldAccess (EVar "loop") "element")) (EVar "e")) (ELit (LString "filter")) (ELit (LString "filterMap"))))) (arm (PTuple (PCon "EVar" (PLit (LString "None"))) (POr (PList (PCon "Give" (PVar "e")) (PCon "PassOn")) (PList (PCon "PassOn") (PCon "Give" (PVar "e"))))) () (EApp (EApp (EApp (EVar "foundName") (EVar "loop")) (EVar "step")) (EVar "e"))) (arm (PTuple PWild (PList (PCon "Combine" (PLit (LString "||")) (PVar "e")))) ((GBool (EVar "isFalse"))) (EApp (EVar "Some") (EIf (EApp (EApp (EVar "comparesWith") (EFieldAccess (EVar "loop") "element")) (EVar "e")) (ELit (LString "elem")) (ELit (LString "any"))))) (arm (PTuple PWild (POr (PList (PCon "Give" (PVar "t")) (PCon "PassOn")) (PList (PCon "PassOn") (PCon "Give" (PVar "t"))))) ((GBool (EBinOp "&&" (EVar "isFalse") (EApp (EVar "isTrueLit") (EVar "t"))))) (EApp (EVar "Some") (EIf (EApp (EApp (EVar "testsWith") (EVar "loop")) (EVar "step")) (ELit (LString "elem")) (ELit (LString "any"))))) (arm (PTuple PWild (PList (PCon "Combine" (PLit (LString "&&")) PWild))) ((GBool (EVar "isTrue"))) (EApp (EVar "Some") (ELit (LString "all")))) (arm (PTuple PWild (POr (PList (PCon "Give" (PVar "f")) (PCon "PassOn")) (PList (PCon "PassOn") (PCon "Give" (PVar "f"))))) ((GBool (EBinOp "&&" (EVar "isTrue") (EApp (EVar "isFalseLit") (EVar "f"))))) (EApp (EVar "Some") (ELit (LString "all")))) (arm (PTuple (PCon "ELit" (PCon "LUnit")) (PList (PCon "Combine" (PLit (LString ";")) PWild))) () (EApp (EVar "Some") (ELit (LString "each")))) (arm (PTuple (PCon "ELit" (PCon "LString" (PLit (LString "")))) (PList (PCon "Combine" (PLit (LString "++")) PWild))) () (EApp (EVar "Some") (ELit (LString "foldMap")))) (arm (PTuple (PCon "ENumLit" (PLit (LInt 0)) PWild PWild) (PList (PCon "Combine" (PLit (LString "+")) (PVar "e")))) () (EApp (EVar "Some") (EIf (EApp (EVar "isOne") (EVar "e")) (ELit (LString "length")) (EIf (EApp (EVar "isOneOrZero") (EVar "e")) (ELit (LString "count")) (ELit (LString "sum")))))) (arm (PTuple (PCon "ENumLit" (PLit (LInt 0)) PWild PWild) (POr (PList (PCon "Combine" (PLit (LString "+")) (PVar "e")) (PCon "PassOn")) (PList (PCon "PassOn") (PCon "Combine" (PLit (LString "+")) (PVar "e"))))) ((GBool (EApp (EVar "isOne") (EVar "e")))) (EApp (EVar "Some") (ELit (LString "count")))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "foundName" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "foundName" ((PVar "loop") (PVar "step") (PVar "e")) (EMatch (ETuple (EFieldAccess (EVar "loop") "element") (EApp (EVar "unwrapLoc") (EVar "e"))) (arm (PTuple (PVar "element") (PCon "EApp" (PVar "some") (PVar "found"))) ((GBool (EApp (EApp (EVar "isEVarNamed") (ELit (LString "Some"))) (EVar "some")))) (EIf (EApp (EApp (EVar "isElement") (EVar "element")) (EVar "found")) (EApp (EVar "Some") (ELit (LString "find"))) (EMatch (EVar "element") (arm (PCon "PTuple" (PList (PVar "key") (PVar "value"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "testsWith") (EVariantUpdate "Loop" (EVar "loop") ((fa "element" (EVar "key"))))) (EVar "step")) (EApp (EApp (EVar "isElement") (EVar "value")) (EVar "found"))))) (EApp (EVar "Some") (ELit (LString "lookup")))) (arm PWild () (EApp (EVar "Some") (ELit (LString "findMap"))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "testsWith" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "testsWith" ((PVar "loop") (PVar "step")) (EMatch (EApp (EVar "unwrapLoc") (EVar "step")) (arm (PCon "EIf" (PVar "c") PWild PWild) () (EApp (EApp (EVar "comparesWith") (EFieldAccess (EVar "loop") "element")) (EVar "c"))) (arm (PCon "EGuards" (PCons (PCon "GuardArm" (PList (PCon "GBool" (PVar "c"))) PWild) PWild)) () (EApp (EApp (EVar "comparesWith") (EFieldAccess (EVar "loop") "element")) (EVar "c"))) (arm PWild () (EVar "False"))))
(DTypeSig false "comparesWith" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "comparesWith" ((PVar "element") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "==")) (PVar "l") (PVar "r") PWild) () (EBinOp "||" (EApp (EApp (EVar "isElement") (EVar "element")) (EVar "l")) (EApp (EApp (EVar "isElement") (EVar "element")) (EVar "r")))) (arm PWild () (EVar "False"))))
(DTypeSig false "isElement" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isElement" ((PVar "p") (PVar "e")) (EMatch (ETuple (EVar "p") (EApp (EVar "unwrapLoc") (EVar "e"))) (arm (PTuple (PCon "PVar" (PVar "x") PWild PWild) (PCon "EVar" (PVar "v"))) () (EBinOp "==" (EVar "x") (EVar "v"))) (arm (PTuple (PCon "PTuple" (PVar "ps")) (PCon "ETuple" (PVar "es"))) () (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "ps")) (EApp (EMethodRef "length") (EVar "es"))) (EApp (EApp (EDictApp "all") (EApp (EVar "uncurry") (EVar "isElement"))) (EApp (EApp (EVar "zip") (EVar "ps")) (EVar "es"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isOneOrZero" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isOneOrZero" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EIf" PWild (PVar "a") (PVar "b")) () (EBinOp "||" (EBinOp "&&" (EApp (EVar "isOne") (EVar "a")) (EApp (EVar "isZero") (EVar "b"))) (EBinOp "&&" (EApp (EVar "isZero") (EVar "a")) (EApp (EVar "isOne") (EVar "b"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isZero" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isZero" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ENumLit" (PLit (LInt 0)) PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isOne" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isOne" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ENumLit" (PLit (LInt 1)) PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "outcomesOf" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Outcome"))))))
(DFunDef false "outcomesOf" ((PVar "loop") (PVar "step")) (EMatch (EApp (EApp (EVar "branchesOf") (EVar "loop")) (EVar "step")) (arm (PCon "Some" (PList (PVar "a") (PVar "b"))) () (EApp (EApp (EMethodRef "traverse") (EApp (EVar "outcomeOf") (EVar "loop"))) (EListLit (EVar "a") (EVar "b")))) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EListLit (EVar "o")))) (EApp (EApp (EVar "outcomeOf") (EVar "loop")) (EVar "step"))))))
(DTypeSig false "branchesOf" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "branchesOf" ((PVar "loop") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EIf" (PVar "c") (PVar "a") (PVar "b")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "c"))))) (EApp (EVar "Some") (EListLit (EVar "a") (EVar "b")))) (arm (PCon "EGuards" (PList (PCon "GuardArm" (PList (PCon "GBool" (PVar "c"))) (PVar "a")) (PCon "GuardArm" (PList (PCon "GBool" (PVar "other"))) (PVar "b")))) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "c"))) (EApp (EVar "isOtherwise") (EVar "other"))))) (EApp (EVar "Some") (EListLit (EVar "a") (EVar "b")))) (arm (PCon "EMatch" (PVar "scrut") (PList (PCon "Arm" PWild (PList) (PVar "a")) (PCon "Arm" PWild (PList) (PVar "b")))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "scrut"))))) (EApp (EVar "Some") (EListLit (EVar "a") (EVar "b")))) (arm PWild () (EVar "None"))))
(DTypeSig false "isOtherwise" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isOtherwise" ((PVar "e")) (EBinOp "||" (EApp (EApp (EVar "isEVarNamed") (ELit (LString "otherwise"))) (EVar "e")) (EApp (EVar "isTrueLit") (EVar "e"))))
(DTypeSig false "outcomeOf" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Outcome")))))
(DFunDef false "outcomeOf" ((PVar "loop") (PVar "e")) (ELetGroup ((lgb "combined" (clause ((PVar "op") (PVar "l") (PVar "r")) (EIf (EBinOp "&&" (EApp (EApp (EVar "continues") (EVar "loop")) (EVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "l")))) (EApp (EVar "Some") (EApp (EApp (EVar "Combine") (EVar "op")) (EVar "l"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EApp (EApp (EVar "continues") (EVar "loop")) (EVar "l"))) (EApp (EVar "not") (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "r")))) (EApp (EVar "Some") (EApp (EApp (EVar "Combine") (EVar "op")) (EVar "r"))) (EIf (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "l")) (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "r")))) (EApp (EVar "Some") (EApp (EVar "Give") (EVar "e"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild) ((GBool (EApp (EApp (EDictApp "elem") (EVar "op")) (EListLit (ELit (LString "::")) (ELit (LString "++")) (ELit (LString "||")) (ELit (LString "&&")) (ELit (LString "+")))))) (EApp (EApp (EApp (EVar "combined") (EVar "op")) (EVar "l")) (EVar "r"))) (arm (PCon "EBlock" (PList (PCon "DoExpr" (PVar "first")) (PCon "DoExpr" (PVar "rest")))) () (EApp (EApp (EApp (EVar "combined") (ELit (LString ";"))) (EVar "first")) (EVar "rest"))) (arm (PCon "EBlock" (PList (PCon "DoLet" PWild PWild (PCon "PWild") (PVar "first") PWild) (PCon "DoExpr" (PVar "rest")))) () (EApp (EApp (EApp (EVar "combined") (ELit (LString ";"))) (EVar "first")) (EVar "rest"))) (arm (PCon "ELet" PWild PWild (PCon "PWild") (PVar "first") (PVar "rest")) () (EApp (EApp (EApp (EVar "combined") (ELit (LString ";"))) (EVar "first")) (EVar "rest"))) (arm PWild () (EMatch (ETuple (EApp (EApp (EVar "continues") (EVar "loop")) (EVar "e")) (EApp (EApp (EVar "mentionsLoop") (EVar "loop")) (EVar "e"))) (arm (PTuple (PCon "True") PWild) () (EApp (EVar "Some") (EVar "PassOn"))) (arm (PTuple PWild (PCon "False")) () (EApp (EVar "Some") (EApp (EVar "Give") (EVar "e")))) (arm PWild () (EVar "None")))))))
(DTypeSig false "continues" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "continues" ((PVar "loop") (PVar "e")) (EApp (EApp (EApp (EVar "recursiveCallOn") (EFieldAccess (EVar "loop") "self")) (EFieldAccess (EVar "loop") "handedOn")) (EVar "e")))
(DTypeSig false "mentionsLoop" (TyFun (TyCon "Loop") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "mentionsLoop" ((PVar "loop") (PVar "e")) (EBinOp "||" (EApp (EApp (EVar "mentionsVar") (EFieldAccess (EVar "loop") "self")) (EVar "e")) (EApp (EApp (EVar "mentionsVar") (EFieldAccess (EVar "loop") "tail")) (EVar "e"))))
(DTypeSig false "zipName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "zipName" ((PVar "name") (PVar "clauses")) (EMatch (EApp (EApp (EVar "partition") (EBinOp "<<" (EVar "isZipStep") (EVar "fst"))) (EVar "clauses")) (arm (PTuple (PList (PTuple (PVar "ps") (PVar "step"))) (PVar "bases")) ((GBool (EApp (EApp (EDictApp "all") (EBinOp "<<" (EVar "isNilBody") (EVar "snd"))) (EVar "bases")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "argumentName")) (EVar "ps"))) (ELam ((PVar "handedOn")) (ELet false (PVar "tails") (EApp (EApp (EMethodRef "filterMap") (EVar "consTailName")) (EVar "ps")) (EMatch (EApp (EVar "unwrapLoc") (EVar "step")) (arm (PCon "EBinOp" (PLit (LString "::")) (PVar "e") (PVar "rest") PWild) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EVar "recursiveCallOn") (EVar "name")) (EVar "handedOn")) (EVar "rest")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "v")) (EApp (EApp (EVar "mentionsVar") (EVar "v")) (EVar "e")))) (EBinOp "::" (EVar "name") (EVar "tails"))))))) (EApp (EVar "Some") (EIf (EApp (EApp (EVar "isPairOf") (EVar "ps")) (EVar "e")) (ELit (LString "zip")) (ELit (LString "zipWith"))))) (arm PWild () (EVar "None"))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isZipStep" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "isZipStep" ((PVar "ps")) (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "consHead")) (EVar "ps")) (arm (PList (PVar "x") (PVar "y")) () (EBinOp "&&" (EApp (EVar "takesEveryElement") (EVar "x")) (EApp (EVar "takesEveryElement") (EVar "y")))) (arm PWild () (EVar "False"))))
(DTypeSig false "consHead" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "Pat"))))
(DFunDef false "consHead" ((PCon "PCons" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "consHead" (PWild) (EVar "None"))
(DTypeSig false "consTailName" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "consTailName" ((PCon "PCons" PWild (PCon "PVar" (PVar "xs") PWild PWild))) (EApp (EVar "Some") (EVar "xs")))
(DFunDef false "consTailName" (PWild) (EVar "None"))
(DTypeSig false "isPairOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isPairOf" ((PVar "ps") (PVar "e")) (EMatch (ETuple (EApp (EApp (EMethodRef "filterMap") (EVar "consHead")) (EVar "ps")) (EApp (EVar "unwrapLoc") (EVar "e"))) (arm (PTuple (PList (PVar "x") (PVar "y")) (PCon "ETuple" (PList (PVar "a") (PVar "b")))) () (EBinOp "&&" (EApp (EApp (EVar "isElement") (EVar "x")) (EVar "a")) (EApp (EApp (EVar "isElement") (EVar "y")) (EVar "b")))) (arm PWild () (EVar "False"))))
