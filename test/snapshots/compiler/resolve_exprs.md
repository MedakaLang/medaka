# META
source_lines=725
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_exprs.mdk - the scope walk over patterns and
-- expressions: every name an expression reads is bound where it is read.

import frontend.ast.{
  patBindings, Ident(..), Ns(..), identModule, letBindName, Loc(..), orElseLoc,
  patLoc, writtenLoc, Lit(..), Pat(..), RecPatField(..), Guard(..), Arm(..),
  noDeclLoc, DoStmt(..), InterpPart(..), GuardArm(..), FieldAssign(..),
  Section(..), FunClause(..), LetBind(..), Expr(..), stripLocE, stripLocP
}
import hash_map as HM
import frontend.ast_walk.{firstExprLoc}
import list.{findMap, sort}
import support.util.{contains, fieldsHelp, lookupAssoc, anyList, isEmptyL}
import frontend.import_qualifier.{moduleQualifier}
import frontend.name_scope.{NameBinding(..), NameRung(..), namespaceBinding}
import frontend.resolve_definitions.{
  patsBindings, patGroupDupErrors, splitFunctionGroupErrors, letBindDupErrors,
  clauseArityErrors, funClauseArity
}
import frontend.resolve_env.{
  Env(..), ownersOf, Scope(..), emptyScope, hasCtor, scopeExtend, scopeAdd,
  lookupValue
}
import frontend.resolve_error.{CtorPlace(..), ErrorContext(..), ResError(..)}
import frontend.resolve_refs.{
  ctorOccurrenceErrs, checkVar, readsTypeAsModule, receiverError
}
import frontend.resolve_suggest.{nearestAmong}
import frontend.resolve_types.{checkType}

-- ── check_pat ─────────────────────────────────────────────────────────────
-- [cur] is the construct around the pattern, which locates what the pattern has no
-- place for.
export
checkPat : Option Loc -> Env -> Pat -> List ResError
checkPat cur env p = checkPatAt AroundPattern cur env p

-- [cur] is the span of what [place] says.
checkPatAt : CtorPlace -> Option Loc -> Env -> Pat -> List ResError
checkPatAt place cur env x0 = go x0
  where
    go (PCon c _ ps) =
      map (withCtorPlace place) (ctorOccurrenceErrs env c cur)
        ++ flatMap (checkPat cur env) ps
    go (PCons a b) =
      optionOrElse
          (_ => checkPat cur env a)
          (colonPathError
            env
            emptyScope
            True
            (orElseLoc (patLoc a) cur)
            (barePat a)
            (patHead b))
        ++ checkPat cur env b
    go (PTuple ps) = flatMap (checkPat cur env) ps
    go (PList ps) = flatMap (checkPat cur env) ps
    go (PAs _ _ _ p) = go p
    go (POr ps) = flatMap (checkPat cur env) ps ++ orBinderErrors cur ps
    go (PRec name _ fields _) = checkRecPat place cur env name fields
    go (PLoc loc p) = checkPatAt AtConstructor (Some loc) env p
    go (PAnn p _) = go p
    go (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = []

-- An unknown-constructor error that says its location is [place].
withCtorPlace : CtorPlace -> ResError -> ResError
withCtorPlace place (UnknownConstructor n loc sug _) =
  UnknownConstructor n loc sug place
withCtorPlace _ e = e

-- Every alternative of an or-pattern binds the same names (order and
-- repetition aside).  One error per or-pattern, at the first alternative that
-- differs from alternative 1.
orBinderErrors : Option Loc -> List Pat -> List ResError
orBinderErrors _ [] = []
orBinderErrors cur (p :: rest) =
  let names = patBindings p
  match filter (q => not (sameBinders names (patBindings q))) rest
    [] => []
    q :: _ => [
      OrPatternBinders
        names
        (patBindings q)
        (any isBareVarPat (p :: rest))
        (orElseLoc (patLoc q) cur),
    ]

sameBinders : List String -> List String -> Bool
sameBinders xs ys = all (x => contains x ys) xs && all (y => contains y xs) ys

isBareVarPat : Pat -> Bool
isBareVarPat (PVar _ _ _) = True
isBareVarPat _ = False

checkRecPat : CtorPlace ->
  Option Loc ->
  Env ->
  String ->
  List RecPatField ->
  List ResError
checkRecPat place cur env name fields =
  match map (withCtorPlace place) (ctorOccurrenceErrs env name cur)
    [] =>
      let owner = headOwner env name
      if isEmptyL fields || ownsAField owner env.fieldOwnersIdx then
        flatMap (checkRecField cur env name owner) fields
      else
        PatternOfPositionalCtor name (map recPatFieldName fields) cur
          :: flatMap (recFieldSub cur env) fields
    -- The fields of a head that names no constructor are not judged against it.
    errs => errs ++ flatMap (recFieldSub cur env) fields

recPatFieldName : RecPatField -> String
recPatFieldName (RecPatField name _ _ _) = name

checkRecField : Option Loc ->
  Env ->
  String ->
  (String, String) ->
  RecPatField ->
  List ResError
checkRecField cur env name owner (f@(RecPatField fname loc _ _)) =
  fieldVerdict (orElseLoc (writtenLoc loc) cur) env name owner fname
    ++ recFieldSub cur env f

-- The constructor a bound record head [n] names, as a field owner.  The head is
-- bound (`ctorOccurrenceErrs` reported nothing), so the scope binds one.
headOwner : Env -> String -> (String, String)
headOwner env n = match namespaceBinding env.bareScope NsCtor n
  Some (Bound RungOwn (Ident _ _ c)) => (c, "")
  Some (Bound _ (i@(Ident _ _ c))) => (c, identModule i)
  _ => (n, "")

-- A field written at a record head is judged against the constructor the head
-- binds [owner], never against another declaration spelled like it: with no
-- owner of another spelling, the field is unknown, as it is to a module that
-- declares the bound constructor alone.
fieldVerdict : Option Loc ->
  Env ->
  String ->
  (String, String) ->
  String ->
  List ResError
fieldVerdict cur env name owner fname =
  let owners = ownersOf fname env.fieldOwnersIdx
  if anyList (== owner) owners then
    []
  else
    let help = match fieldsOwnedBy owner env.fieldOwnersIdx
      [] => None
      fields => Some (fieldsHelp name (nearestAmong fields fname) fields)
    if all (o => fst o == fst owner) owners then
      [UnknownField fname help cur]
    else
      [FieldNotInRecord fname name help cur]

-- The fields registered to [owner], sorted. Read on the error path only.
fieldsOwnedBy : (String, String) ->
  HM.HashMap String (List (String, String)) ->
  List String
fieldsOwnedBy owner idx =
  sort
    (filterMap
      ((field, owners) =>
        if anyList (== owner) owners then Some field else None)
      (HM.entries idx))

recFieldSub : Option Loc -> Env -> RecPatField -> List ResError
recFieldSub _ _ (RecPatField _ _ _ None) = []
recFieldSub cur env (RecPatField _ _ _ (Some p)) = checkPat cur env p

-- ── check_expr (scope = locally-bound names) ──────────────────────────────
-- `cur` (Stage B): the innermost enclosing `ELoc` span, threaded so every error
-- emitted while walking the expr carries that span, set by the `ELoc` arm
-- below.  `None` until the first ELoc.
export
checkExpr : Option Loc -> Env -> Scope -> Expr -> List ResError
checkExpr _ _ _ (ELit _) = []
checkExpr _ _ _ (ENumLit _ _ _) = []  -- PLAN.md #11: a literal, nothing to bind
checkExpr _ _ _ (EWideLit _ _ _ _) = []
checkExpr _ _ _ (EMethodRef _) = []
checkExpr _ _ _ (EDictApp _) = []
-- EVarAt/ERef/EMethodAt/EDictAt are elaborated nodes introduced by annotateProgram /
-- the stamping walk / typecheck AFTER this check; checkExpr's input is the desugared
-- pre-resolve AST, so these arms are unreachable.
checkExpr _ _ _ (EVarAt _ _) =
  panic "unreachable: EVarAt is introduced by annotateProgram after resolve"
checkExpr _ _ _ (ERef _ _) =
  panic "unreachable: ERef is introduced by stampExpr after the check"
checkExpr _ _ _ (EMethodAt _ _ _) =
  panic
    "unreachable: EMethodAt is introduced by typecheck elaboration after resolve"
checkExpr _ _ _ (EDictAt _ _ _) =
  panic
    "unreachable: EDictAt is introduced by typecheck elaboration after resolve"
checkExpr cur env scope (EVar n) = checkVar cur env scope n
checkExpr cur env scope (EApp f x) = match wordOperator f x
  Some err => [err]
  None => match checkExpr cur env scope f
    [] => checkExpr cur env scope x
    errs => map (foreignCallOf f x) errs ++ checkExpr cur env scope x
checkExpr cur env scope (ELam pats body) =
  flatMap (checkPat cur env) pats
    ++ patGroupDupErrors cur "parameter list" pats
    ++ checkExpr cur env (scopeExtend (patsBindings pats) scope) body
checkExpr cur env scope (ELet site isRec pat e1 e2) =
  checkLet site cur env scope isRec pat e1 e2
checkExpr cur env scope (ELetGroup binds body) =
  checkLetGroup cur env scope binds body
-- A function's guards are a `match` no span encloses; its arms are located by
-- what it matches on.
checkExpr cur env scope (EMatch e0 arms) =
  checkExpr cur env scope e0
    ++ flatMap (checkArm (orElseLoc cur (firstExprLoc e0)) env scope) arms
checkExpr cur env scope (EIf c t el) =
  checkExpr cur env scope c
    ++ checkExpr cur env scope t
    ++ checkExpr cur env scope el
checkExpr cur env scope (e@(EBinOp _ _ _ _)) = chainErrors cur env scope e []
checkExpr cur env scope (EUnOp _ a _) = checkExpr cur env scope a
checkExpr cur env scope (EInfix op a b) =
  checkVar cur env scope op
    ++ checkExpr cur env scope a
    ++ checkExpr cur env scope b
checkExpr cur env scope (EFieldAccess e0 member _) = match stripLocE e0
  EVar q if readsTypeAsModule env scope q member =>
    [TypeAsQualifier q member False (orElseLoc (firstExprLoc e0) cur)]
  EVar _ =>
    map
      (receiverError env scope member << underItsAlias env member)
      (checkExpr cur env scope e0)
  _ => map (underItsAlias env member) (checkExpr cur env scope e0)
-- EMapLit/ESetLit are lowered to `fromEntries …` by desugar's
-- lowerContainerLiterals BEFORE resolve runs, so these arms are unreachable.
checkExpr _ _ _ (EMapLit _ _) =
  panic
    "unreachable: EMapLit is lowered to fromEntries by desugar before resolve"
checkExpr _ _ _ (ESetLit _ _) =
  panic
    "unreachable: ESetLit is lowered to fromEntries by desugar before resolve"
checkExpr cur env scope (ETuple es) = flatMap (checkExpr cur env scope) es
checkExpr cur env scope (EListLit es) = flatMap (checkExpr cur env scope) es
checkExpr cur env scope (EArrayLit es) = flatMap (checkExpr cur env scope) es
checkExpr cur env scope (ERangeList lo hi _) =
  checkExpr cur env scope lo ++ checkExpr cur env scope hi
checkExpr cur env scope (ERangeArray lo hi _) =
  checkExpr cur env scope lo ++ checkExpr cur env scope hi
checkExpr cur env scope (ESlice e0 lo hi _) =
  checkExpr cur env scope e0
    ++ checkExpr cur env scope lo
    ++ checkExpr cur env scope hi
checkExpr cur env scope (EIndex e0 i) =
  checkExpr cur env scope e0 ++ checkExpr cur env scope i
checkExpr cur env scope (EAnnot e0 t) =
  checkExpr cur env scope e0 ++ checkType cur env t
-- EHeadAnnot is the synthetic `:~` head-pin desugar emits for Map/Set literals
-- (`fromEntries [...] :~ Map _k _v`).  The container type (Map/Set/…) is a real
-- type, so validate it like EAnnot via checkType — except the multi-module env
-- already carries imported types so an `import map`-bearing program resolves
-- `Map`, while a bare `Map { … }` with no import resolves to UnknownType — both
-- are accepted here without a resolve error (Phase 108).
checkExpr cur env scope (EHeadAnnot e0 t) =
  checkExpr cur env scope e0 ++ checkType cur env t
checkExpr cur env scope (EBlock stmts) = checkStmts cur env scope stmts
checkExpr cur env scope (EDo _ stmts) = checkStmts cur env scope stmts
checkExpr cur env scope (EStringInterp parts) =
  flatMap (checkInterp cur env scope) parts
checkExpr cur env scope (EGuards arms) =
  flatMap (checkGuardArm cur env scope) arms
checkExpr cur env scope (ERecordCreate name _ fs) =
  checkRecordCreate cur env scope name fs
checkExpr cur env scope (ERecordUpdate e0 fs _) =
  checkRecordUpdate cur env scope e0 fs
checkExpr cur env scope (EVariantUpdate con _ e0 fs) =
  checkExpr cur env scope e0 ++ checkVariantUpdate cur env scope con fs
checkExpr cur env scope (EAsPat _ e0) =
  AsPatternMisplaced cur :: checkExpr cur env scope e0
checkExpr cur env scope (EOrPat es) =
  OrPatternMisplaced cur :: flatMap (checkExpr cur env scope) es
checkExpr cur env scope (ESection s) = checkSection cur env scope s
-- ELoc captures its span into `cur` (Stage B), then recurses — so any error in
-- the wrapped subtree is attributed to this span.
checkExpr _ env scope (ELoc l e) = checkExpr (Some l) env scope e
checkExpr cur env scope (EDoOrigin _ e) = checkExpr cur env scope e

-- The errors of [e] before [later].  A chain of operators nests to the left, so each
-- operand's errors are put before the later ones once, not appended to at every operator.
chainErrors : Option Loc ->
  Env ->
  Scope ->
  Expr ->
  List ResError ->
  List ResError
chainErrors cur0 env scope e0 later0 = go cur0 e0 later0
  where
    go _ (ELoc l e) later = go (Some l) e later
    go cur (EBinOp op a b _) later =
      let after = errorsBefore later (checkExpr cur env scope b)
      let path =
        if op == "::" then
          colonPathError
            env
            scope
            False
            (orElseLoc (firstExprLoc a) cur)
            (bareName a)
            (exprHead b)
        else
          None
      match path
        Some errs => errorsBefore after errs
        None => go cur a after
    go cur e later = errorsBefore later (checkExpr cur env scope e)

-- The error of `T::C`, a type and one of its constructors written as another language's
-- path, which reads as a cons: the name alone on its left, at [at], and the first on its
-- right.  None for any other cons.
colonPathError : Env ->
  Scope ->
  Bool ->
  Option Loc ->
  Option String ->
  Option String ->
  Option (List ResError)
colonPathError env scope inPattern at (Some q) (Some c)
  | hasCtor env c && readsTypeAsModule env scope q c =
    Some [Within ColonPath (TypeAsQualifier q c inPattern at)]
colonPathError _ _ _ _ _ _ = None

-- The name that [e] is.
bareName : Expr -> Option String
bareName e = match stripLocE e
  EVar n => Some n
  _ => None

-- The name that [e] begins with, before its arguments and the rest of a cons: no other
-- part of it is asked about.
-- lint-disable-next-line rule-walker-wildcard
exprHead : Expr -> Option String
exprHead e = match stripLocE e
  EApp f _ => exprHead f
  EBinOp "::" a _ _ => exprHead a
  _ => bareName e

barePat : Pat -> Option String
barePat p = match stripLocP p
  PCon c _ [] => Some c
  _ => None

-- The same of a pattern.
-- lint-disable-next-line rule-walker-wildcard
patHead : Pat -> Option String
patHead p = match stripLocP p
  PCon c _ _ => Some c
  PRec c _ _ _ => Some c
  PCons first _ => patHead first
  _ => None

errorsBefore : List ResError -> List ResError -> List ResError
errorsBefore [] errs = errs
errorsBefore later errs = errs ++ later

-- What a `let` binding's own part, its pattern and right side, is located by when
-- it holds no closer span: the `let` keyword at [site], else for a `let` no
-- source wrote the enclosing span [cur].
letSiteLoc : Loc -> Option Loc -> Option Loc
letSiteLoc site cur
  | site == noDeclLoc = cur
  | otherwise = Some site

checkLet : Loc ->
  Option Loc ->
  Env ->
  Scope ->
  Bool ->
  Pat ->
  Expr ->
  Expr ->
  List ResError
checkLet site cur env scope True (PVar f _ _) e1 e2 =
  let after = scopeAdd f scope
  checkExpr (letSiteLoc site cur) env after e1 ++ checkExpr cur env after e2
-- non-recursive (or rec with non-var pat): the bound names are NOT in scope on
-- the RHS.  An UnboundVariable for one of them ⇒ the user likely forgot `rec`,
-- so re-target it as NonRecursiveValueLet.
checkLet site cur env scope _ pat e1 e2 =
  let bound = patBindings pat
  let here = letSiteLoc site cur
  checkPat here env pat
    ++ patGroupDupErrors here "pattern" [pat]
    ++ map (rewriteNonRec bound) (checkExpr here env scope e1)
    ++ checkExpr cur env (scopeExtend bound scope) e2

rewriteNonRec : List String -> ResError -> ResError
rewriteNonRec bound (UnboundVariable n l s) =
  if contains n bound then NonRecursiveValueLet n l else UnboundVariable n l s
rewriteNonRec bound (Within c (UnboundVariable n l s)) =
  if contains n bound then
    NonRecursiveValueLet n l
  else
    Within c (UnboundVariable n l s)
rewriteNonRec _ e = e

-- where-group: all group names are in scope for every clause body + the result
checkLetGroup : Option Loc ->
  Env ->
  Scope ->
  List LetBind ->
  Expr ->
  List ResError
checkLetGroup cur env scope binds body =
  let scope2 = scopeExtend (map letBindName binds) scope
  splitFunctionGroupErrors cur binds
    ++ flatMap (checkLetBind cur env scope2) binds
    ++ checkExpr cur env scope2 body

export
checkLetBind : Option Loc -> Env -> Scope -> LetBind -> List ResError
checkLetBind cur env scope (LetBind _ [clause] _ _) =
  checkFunClause cur env scope clause
checkLetBind cur env scope (LetBind n clauses _ _) =
  letBindDupErrors cur n clauses
    ++ clauseArityErrors n (map (funClauseArity cur) clauses)
    ++ flatMap (checkFunClause cur env scope) clauses

-- Parameter patterns are checked BEFORE the body's expr walk ever sees an
-- ELoc, so a bare `cur` (often None here — e.g. a top-level where-group)
-- would leave a pattern-position error (unknown record field in a
-- destructuring param) permanently unlocated. Fall back to the clause
-- body's own first ELoc span, same approximation `dupClauseTail`/`declLoc`
-- already use for pattern-adjacent errors.
checkFunClause : Option Loc -> Env -> Scope -> FunClause -> List ResError
checkFunClause cur env scope (FunClause pats body) =
  let patLoc = orElseLoc (firstExprLoc body) cur
  flatMap (checkPat patLoc env) pats
    ++ patGroupDupErrors patLoc "parameter list" pats
    ++ checkExpr cur env (scopeExtend (patsBindings pats) scope) body

checkArm : Option Loc -> Env -> Scope -> Arm -> List ResError
checkArm cur env scope (Arm pat gs body) =
  let scope0 = scopeExtend (patBindings pat) scope
  let (gErrs, scope2) = checkArmGuards cur env scope0 gs
  checkPat cur env pat
    ++ patGroupDupErrors cur "pattern" [pat]
    ++ gErrs
    ++ checkExpr cur env scope2 body

-- Resolve an arm's guard qualifiers left-to-right, threading each pattern-bind's
-- binders into the LATER qualifiers AND the arm body.  Returns the accumulated errors and the body's scope.  A `GBind`
-- also resolves its bind expression in the pre-bind scope and checks its pattern.
checkArmGuards : Option Loc ->
  Env ->
  Scope ->
  List Guard ->
  (List ResError, Scope)
checkArmGuards cur env scope0 xs0 = go scope0 xs0
  where
    go scope [] = ([], scope)
    go scope ((GBool e) :: rest) =
      let (rErrs, scope2) = go scope rest
      (checkExpr cur env scope e ++ rErrs, scope2)
    go scope ((GBind p e) :: rest) =
      let patLoc = orElseLoc (firstExprLoc e) cur
      let here =
        checkExpr cur env scope e
          ++ checkPat patLoc env p
          ++ patGroupDupErrors patLoc "pattern" [p]
      let (rErrs, scope2) = go (scopeExtend (patBindings p) scope) rest
      (here ++ rErrs, scope2)

checkGuardArm : Option Loc -> Env -> Scope -> GuardArm -> List ResError
checkGuardArm cur env scope (GuardArm gs body) =
  flatMap (checkGuard cur env scope) gs ++ checkExpr cur env scope body

checkGuard : Option Loc -> Env -> Scope -> Guard -> List ResError
checkGuard cur env scope (GBool e) = checkExpr cur env scope e
checkGuard cur env scope (GBind _ e) = checkExpr cur env scope e

checkStmts : Option Loc -> Env -> Scope -> List DoStmt -> List ResError
checkStmts cur env scope0 xs0 = go scope0 xs0
  where
    go _ [] = []
    go scope (s :: rest) =
      let (errs, scope2) = checkStmt cur env scope s
      errs ++ go scope2 rest

-- `1 and x`, which `n > 1 and x < 3` holds: a number applied to the word
-- another language has for `&&` or `||`.
wordOperator : Expr -> Expr -> Option ResError
wordOperator f x = match stripLocE x
  EVar "and" if isNumber f =>
    Some
      (ForeignCall
        "and"
        False
        "`and` is not an operator; write `a && b`"
        (firstExprLoc x))
  EVar "or" if isNumber f =>
    Some
      (ForeignCall
        "or"
        False
        "`or` is not an operator; write `a || b`"
        (firstExprLoc x))
  _ => None

isNumber : Expr -> Bool
isNumber e = match stripLocE e
  ELit (LInt _) => True
  ELit (LFloat _) => True
  ENumLit _ _ _ => True
  EWideLit _ _ _ _ => True
  _ => False

-- [err], an error of the function [f] applied to [x], or what the call was to
-- be in another language: a prefix on a string, or a type called to convert.
foreignCallOf : Expr -> Expr -> ResError -> ResError
foreignCallOf f x (err@(UnboundVariable n l _ | TypeAsValue n _ l)) =
  match lastInCall f
    EVar called if called == n => match lookupAssoc n conversionNotes
      Some note =>
        ForeignCall
          n
          True
          "unbound variable `\{n}`: `\{n}` is a type, not a function; \{note}"
          l
      None =>
        if contains n stringPrefixes
          && isString x
          && touching l (firstExprLoc x) then
          ForeignCall n True "unbound variable `\{n}`: \{stringPrefixNote n}" l
        else
          err
    _ => err
foreignCallOf _ _ err = err

-- What stands just before the next argument of the call [f]: `f` in
-- `println f "a"`, which is `println` applied to two arguments.
lastInCall : Expr -> Expr
lastInCall f = match stripLocE f
  EApp _ x => stripLocE x
  other => other

stringPrefixes : List String
stringPrefixes = ["f", "s", "r", "b", "u"]

stringPrefixNote : String -> String
stringPrefixNote "r" =
  "a string has no `r` before it; a raw string is written `r#\"...\"#`"
stringPrefixNote n
  | n == "f" || n == "s" =
    "a string has no `\{n}` before it; any string holds the value of a name written as `\\{name}`"
  | otherwise = "a string has no `\{n}` before it; delete the `\{n}`"

isString : Expr -> Bool
isString e = match stripLocE e
  ELit (LString _) => True
  EStringInterp _ => True
  _ => False

-- Whether the second span starts where the first ends.
touching : Option Loc -> Option Loc -> Bool
touching (Some (Loc _ _ _ line col)) (Some (Loc _ line2 col2 _ _)) =
  line == line2 && col == col2
touching _ _ = False

-- How a value of each built-in type is made of another, by the type's name,
-- which other languages call to convert.
conversionNotes : List (String, String)
conversionNotes = [
  (
    "Int",
    "`floatToInt x` drops the fraction of a `Float`, and `Int.parse s` of `import int` reads a `String`",
  ),
  (
    "Float",
    "`intToFloat n` converts an `Int`, and `Float.parse s` of `import float` reads a `String`",
  ),
  ("String", "`display x` is the text of a value"),
  ("Char", "`charFromCode n` is the character of a code"),
  ("Bool", "compare instead, as in `n /= 0`"),
]

-- [err], an unbound qualifier before `.member`, or the alias that the file's
-- import of that module gave it.
underItsAlias : Env -> String -> ResError -> ResError
underItsAlias env member (err@(UnboundVariable q l _ | TypeAsValue q _ l)) =
  match find (row => moduleQualifier (snd row) == q) env.aliasModules
    Some (alias, mid) =>
      ForeignCall
        q
        True
        "unbound variable `\{q}`: `\{mid}` is imported as `\{alias}`; write `\{alias}.\{member}`"
        l
    None => err
underItsAlias _ _ err = err

checkStmt : Option Loc -> Env -> Scope -> DoStmt -> (List ResError, Scope)
checkStmt cur env scope (DoExpr e) = (checkExpr cur env scope e, scope)
checkStmt cur env scope (DoBind p e) = (
  checkPat cur env p
    ++ patGroupDupErrors cur "pattern" [p]
    ++ checkExpr cur env scope e,
  scopeExtend (patBindings p) scope,
)
checkStmt cur env scope (DoLet _ isRec p e site) =
  let here = letSiteLoc site cur
  let after = scopeExtend (patBindings p) scope
  (
    checkPat here env p
      ++ patGroupDupErrors here "pattern" [p]
      ++ (if isRec then
        checkExpr here env after e
      else
        map (rewriteNonRec (patBindings p)) (checkExpr here env scope e)),
    after,
  )

-- beta: a bare reassignment `x = e` (no `let`) of an existing binding is an
-- error — bindings are immutable. Still check the RHS so its errors surface too.
-- The statements after it see `x` bound, as the `let` the message offers would
-- bind it, so a later use of `x` is not reported a second time.
checkStmt cur env scope (DoAssign x e) = (
  (if lookupValue env scope x then ReassignImmutable else AssignUnbound)
      x
      (orElseLoc (firstExprLoc e) cur)
    :: checkExpr cur env scope e,
  scopeExtend [x] scope,
)

checkInterp : Option Loc -> Env -> Scope -> InterpPart -> List ResError
checkInterp _ _ _ (InterpStr _) = []
checkInterp cur env scope (InterpExpr e) = checkExpr cur env scope e

checkFieldAssign : Option Loc -> Env -> Scope -> FieldAssign -> List ResError
checkFieldAssign cur env scope (FieldAssign _ e) = checkExpr cur env scope e

-- record create `C { f = v, … }`: the head is a constructor occurrence; if it is
-- bound, each field must belong to it; then check the value exprs
checkRecordCreate : Option Loc ->
  Env ->
  Scope ->
  String ->
  List FieldAssign ->
  List ResError
checkRecordCreate cur env scope name fs =
  recCreateHead cur env name fs ++ flatMap (checkFieldAssign cur env scope) fs

-- variant update `C { e | f = v, … }`: the fields are `C`'s, as in a create.
-- A constructor with positional arguments has none to update, and what was
-- written is usually `C` applied to an updated record: one report says so, in
-- place of one per field.
checkVariantUpdate : Option Loc ->
  Env ->
  Scope ->
  String ->
  List FieldAssign ->
  List ResError
checkVariantUpdate cur env scope name fs = match recCreateHead cur env name fs
  [] => flatMap (checkFieldAssign cur env scope) fs
  errs =>
    let head =
      if isEmptyL (ctorOccurrenceErrs env name cur)
        && not (ownsAField (headOwner env name) env.fieldOwnersIdx) then
        [UpdateOfPositionalCtor name cur]
      else
        errs
    head ++ flatMap (checkFieldAssign cur env scope) fs

-- Whether any field is registered to [owner]. Read on the error path only:
-- it visits every bucket, and the answer does not depend on their order.
ownsAField : (String, String) ->
  HM.HashMap String (List (String, String)) ->
  Bool
ownsAField owner idx = anyList (anyList (== owner)) (HM.values idx)

recCreateHead : Option Loc -> Env -> String -> List FieldAssign -> List ResError
recCreateHead cur env name fs = match ctorOccurrenceErrs env name cur
  [] =>
    let owner = headOwner env name
    flatMap (fa => fieldVerdict cur env name owner (assignedField fa)) fs
  errs => errs

assignedField : FieldAssign -> String
assignedField (FieldAssign fname _) = fname

-- record update `{ e | f = v, … }`: which record it is of is the type of `e`, so a
-- field that record lacks is the typechecker's to refuse, as it is for a read `e.f`.
-- Only a field hidden by an abstract export is refused here.
checkRecordUpdate : Option Loc ->
  Env ->
  Scope ->
  Expr ->
  List FieldAssign ->
  List ResError
checkRecordUpdate cur env scope e0 fs =
  checkExpr cur env scope e0 ++ flatMap (recUpdateField cur env scope) fs

recUpdateField : Option Loc -> Env -> Scope -> FieldAssign -> List ResError
recUpdateField cur env scope (FieldAssign fname v) =
  checkExpr cur env scope v ++ withheldFieldErr cur env fname

withheldFieldErr : Option Loc -> Env -> String -> List ResError
withheldFieldErr cur env fname = match ownersOf fname env.fieldOwnersIdx
  [] => match withheldFieldOf env fname
    Some (t, m) => [AbstractFieldUse fname t m cur]
    None => []
  _ => []

-- The type and the module of a field [n] that a module the file imports
-- declares under a type it exports abstractly.
withheldFieldOf : Env -> String -> Option (String, String)
withheldFieldOf env n =
  findMap
    (row => do
      exp <- env.exportsOf (fst row)
      c <- lookupAssoc n (exp.abstractFields ())
      t <- lookupAssoc c exp.expAbstractCtors
      pure (t, fst row))
    env.importedModuleValues

checkSection : Option Loc -> Env -> Scope -> Section -> List ResError
checkSection _ _ _ (SecBare _ _) = []
checkSection cur env scope (SecRight _ e _) = checkExpr cur env scope e
checkSection cur env scope (SecLeft e _ _) = checkExpr cur env scope e
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "patBindings" false) (mem "Ident" true) (mem "Ns" true) (mem "identModule" false) (mem "letBindName" false) (mem "Loc" true) (mem "orElseLoc" false) (mem "patLoc" false) (mem "writtenLoc" false) (mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "noDeclLoc" false) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "stripLocE" false) (mem "stripLocP" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "sort" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "fieldsHelp" false) (mem "lookupAssoc" false) (mem "anyList" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "NameBinding" true) (mem "NameRung" true) (mem "namespaceBinding" false))))
(DUse false (UseGroup ("frontend" "resolve_definitions") ((mem "patsBindings" false) (mem "patGroupDupErrors" false) (mem "splitFunctionGroupErrors" false) (mem "letBindDupErrors" false) (mem "clauseArityErrors" false) (mem "funClauseArity" false))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "ownersOf" false) (mem "Scope" true) (mem "emptyScope" false) (mem "hasCtor" false) (mem "scopeExtend" false) (mem "scopeAdd" false) (mem "lookupValue" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "CtorPlace" true) (mem "ErrorContext" true) (mem "ResError" true))))
(DUse false (UseGroup ("frontend" "resolve_refs") ((mem "ctorOccurrenceErrs" false) (mem "checkVar" false) (mem "readsTypeAsModule" false) (mem "receiverError" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "nearestAmong" false))))
(DUse false (UseGroup ("frontend" "resolve_types") ((mem "checkType" false))))
(DTypeSig true "checkPat" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkPat" ((PVar "cur") (PVar "env") (PVar "p")) (EApp (EApp (EApp (EApp (EVar "checkPatAt") (EVar "AroundPattern")) (EVar "cur")) (EVar "env")) (EVar "p")))
(DTypeSig false "checkPatAt" (TyFun (TyCon "CtorPlace") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkPatAt" ((PVar "place") (PVar "cur") (PVar "env") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "withCtorPlace") (EVar "place"))) (EApp (EApp (EApp (EVar "ctorOccurrenceErrs") (EVar "env")) (EVar "c")) (EVar "cur"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env"))) (EVar "ps")))) (clause ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env")) (EVar "a")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "colonPathError") (EVar "env")) (EVar "emptyScope")) (EVar "True")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "patLoc") (EVar "a"))) (EVar "cur"))) (EApp (EVar "barePat") (EVar "a"))) (EApp (EVar "patHead") (EVar "b")))) (EApp (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env")) (EVar "b")))) (clause ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env"))) (EVar "ps"))) (clause ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env"))) (EVar "ps"))) (clause ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "go") (EVar "p"))) (clause ((PCon "POr" (PVar "ps"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env"))) (EVar "ps")) (EApp (EApp (EVar "orBinderErrors") (EVar "cur")) (EVar "ps")))) (clause ((PCon "PRec" (PVar "name") PWild (PVar "fields") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "checkRecPat") (EVar "place")) (EVar "cur")) (EVar "env")) (EVar "name")) (EVar "fields"))) (clause ((PCon "PLoc" (PVar "loc") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "checkPatAt") (EVar "AtConstructor")) (EApp (EVar "Some") (EVar "loc"))) (EVar "env")) (EVar "p"))) (clause ((PCon "PAnn" (PVar "p") PWild)) (EApp (EVar "go") (EVar "p"))) (clause ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "withCtorPlace" (TyFun (TyCon "CtorPlace") (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "withCtorPlace" ((PVar "place") (PCon "UnknownConstructor" (PVar "n") (PVar "loc") (PVar "sug") PWild)) (EApp (EApp (EApp (EApp (EVar "UnknownConstructor") (EVar "n")) (EVar "loc")) (EVar "sug")) (EVar "place")))
(DFunDef false "withCtorPlace" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "orBinderErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "orBinderErrors" (PWild (PList)) (EListLit))
(DFunDef false "orBinderErrors" ((PVar "cur") (PCons (PVar "p") (PVar "rest"))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "patBindings") (EVar "p"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "q")) (EApp (EVar "not") (EApp (EApp (EVar "sameBinders") (EVar "names")) (EApp (EVar "patBindings") (EVar "q")))))) (EVar "rest")) (arm (PList) () (EListLit)) (arm (PCons (PVar "q") PWild) () (EListLit (EApp (EApp (EApp (EApp (EVar "OrPatternBinders") (EVar "names")) (EApp (EVar "patBindings") (EVar "q"))) (EApp (EApp (EVar "any") (EVar "isBareVarPat")) (EBinOp "::" (EVar "p") (EVar "rest")))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "patLoc") (EVar "q"))) (EVar "cur")))))))))
(DTypeSig false "sameBinders" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "sameBinders" ((PVar "xs") (PVar "ys")) (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "x")) (EApp (EApp (EVar "contains") (EVar "x")) (EVar "ys")))) (EVar "xs")) (EApp (EApp (EVar "all") (ELam ((PVar "y")) (EApp (EApp (EVar "contains") (EVar "y")) (EVar "xs")))) (EVar "ys"))))
(DTypeSig false "isBareVarPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isBareVarPat" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBareVarPat" (PWild) (EVar "False"))
(DTypeSig false "checkRecPat" (TyFun (TyCon "CtorPlace") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkRecPat" ((PVar "place") (PVar "cur") (PVar "env") (PVar "name") (PVar "fields")) (EMatch (EApp (EApp (EVar "map") (EApp (EVar "withCtorPlace") (EVar "place"))) (EApp (EApp (EApp (EVar "ctorOccurrenceErrs") (EVar "env")) (EVar "name")) (EVar "cur"))) (arm (PList) () (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "headOwner") (EVar "env")) (EVar "name"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "fields")) (EApp (EApp (EVar "ownsAField") (EVar "owner")) (EFieldAccess (EVar "env") "fieldOwnersIdx"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "checkRecField") (EVar "cur")) (EVar "env")) (EVar "name")) (EVar "owner"))) (EVar "fields")) (EBinOp "::" (EApp (EApp (EApp (EVar "PatternOfPositionalCtor") (EVar "name")) (EApp (EApp (EVar "map") (EVar "recPatFieldName")) (EVar "fields"))) (EVar "cur")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "recFieldSub") (EVar "cur")) (EVar "env"))) (EVar "fields"))))))) (arm (PVar "errs") () (EBinOp "++" (EVar "errs") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "recFieldSub") (EVar "cur")) (EVar "env"))) (EVar "fields"))))))
(DTypeSig false "recPatFieldName" (TyFun (TyCon "RecPatField") (TyCon "String")))
(DFunDef false "recPatFieldName" ((PCon "RecPatField" (PVar "name") PWild PWild PWild)) (EVar "name"))
(DTypeSig false "checkRecField" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkRecField" ((PVar "cur") (PVar "env") (PVar "name") (PVar "owner") (PAs "f" (PCon "RecPatField" (PVar "fname") (PVar "loc") PWild PWild))) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "fieldVerdict") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "writtenLoc") (EVar "loc"))) (EVar "cur"))) (EVar "env")) (EVar "name")) (EVar "owner")) (EVar "fname")) (EApp (EApp (EApp (EVar "recFieldSub") (EVar "cur")) (EVar "env")) (EVar "f"))))
(DTypeSig false "headOwner" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "headOwner" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EApp (EVar "namespaceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsCtor")) (EVar "n")) (arm (PCon "Some" (PCon "Bound" (PCon "RungOwn") (PCon "Ident" PWild PWild (PVar "c")))) () (ETuple (EVar "c") (ELit (LString "")))) (arm (PCon "Some" (PCon "Bound" PWild (PAs "i" (PCon "Ident" PWild PWild (PVar "c"))))) () (ETuple (EVar "c") (EApp (EVar "identModule") (EVar "i")))) (arm PWild () (ETuple (EVar "n") (ELit (LString ""))))))
(DTypeSig false "fieldVerdict" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "fieldVerdict" ((PVar "cur") (PVar "env") (PVar "name") (PVar "owner") (PVar "fname")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "ownersOf") (EVar "fname")) (EFieldAccess (EVar "env") "fieldOwnersIdx"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "owner")))) (EVar "owners")) (EListLit) (EBlock (DoLet false false (PVar "help") (EMatch (EApp (EApp (EVar "fieldsOwnedBy") (EVar "owner")) (EFieldAccess (EVar "env") "fieldOwnersIdx")) (arm (PList) () (EVar "None")) (arm (PVar "fields") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "fieldsHelp") (EVar "name")) (EApp (EApp (EVar "nearestAmong") (EVar "fields")) (EVar "fname"))) (EVar "fields")))))) (DoExpr (EIf (EApp (EApp (EVar "all") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "fst") (EVar "o")) (EApp (EVar "fst") (EVar "owner"))))) (EVar "owners")) (EListLit (EApp (EApp (EApp (EVar "UnknownField") (EVar "fname")) (EVar "help")) (EVar "cur"))) (EListLit (EApp (EApp (EApp (EApp (EVar "FieldNotInRecord") (EVar "fname")) (EVar "name")) (EVar "help")) (EVar "cur"))))))))))
(DTypeSig false "fieldsOwnedBy" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldsOwnedBy" ((PVar "owner") (PVar "idx")) (EApp (EVar "sort") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "field") (PVar "owners"))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "owner")))) (EVar "owners")) (EApp (EVar "Some") (EVar "field")) (EVar "None")))) (EApp (EVar "HM.entries") (EVar "idx")))))
(DTypeSig false "recFieldSub" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "recFieldSub" (PWild PWild (PCon "RecPatField" PWild PWild PWild (PCon "None"))) (EListLit))
(DFunDef false "recFieldSub" ((PVar "cur") (PVar "env") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env")) (EVar "p")))
(DTypeSig true "checkExpr" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "ELit" PWild)) (EListLit))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "ENumLit" PWild PWild PWild)) (EListLit))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EWideLit" PWild PWild PWild PWild)) (EListLit))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EMethodRef" PWild)) (EListLit))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EDictApp" PWild)) (EListLit))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EVarAt" PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: EVarAt is introduced by annotateProgram after resolve"))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "ERef" PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: ERef is introduced by stampExpr after the check"))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EMethodAt" PWild PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: EMethodAt is introduced by typecheck elaboration after resolve"))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EDictAt" PWild PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: EDictAt is introduced by typecheck elaboration after resolve"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EVar" (PVar "n"))) (EApp (EApp (EApp (EApp (EVar "checkVar") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "n")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EApp" (PVar "f") (PVar "x"))) (EMatch (EApp (EApp (EVar "wordOperator") (EVar "f")) (EVar "x")) (arm (PCon "Some" (PVar "err")) () (EListLit (EVar "err"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "f")) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "x"))) (arm (PVar "errs") () (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EApp (EVar "foreignCallOf") (EVar "f")) (EVar "x"))) (EVar "errs")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "x"))))))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ELam" (PVar "pats") (PVar "body"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env"))) (EVar "pats")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "cur")) (ELit (LString "parameter list"))) (EVar "pats"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patsBindings") (EVar "pats"))) (EVar "scope"))) (EVar "body"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ELet" (PVar "site") (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkLet") (EVar "site")) (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "isRec")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "checkLetGroup") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "binds")) (EVar "body")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkArm") (EApp (EApp (EVar "orElseLoc") (EVar "cur")) (EApp (EVar "firstExprLoc") (EVar "e0")))) (EVar "env")) (EVar "scope"))) (EVar "arms"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "c")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "t"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "el"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PAs "e" (PCon "EBinOp" PWild PWild PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "chainErrors") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")) (EListLit)))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "a")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EInfix" (PVar "op") (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkVar") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "op")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "a"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "b"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EFieldAccess" (PVar "e0") (PVar "member") PWild)) (EMatch (EApp (EVar "stripLocE") (EVar "e0")) (arm (PCon "EVar" (PVar "q")) ((GBool (EApp (EApp (EApp (EApp (EVar "readsTypeAsModule") (EVar "env")) (EVar "scope")) (EVar "q")) (EVar "member")))) (EListLit (EApp (EApp (EApp (EApp (EVar "TypeAsQualifier") (EVar "q")) (EVar "member")) (EVar "False")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "e0"))) (EVar "cur"))))) (arm (PCon "EVar" PWild) () (EApp (EApp (EVar "map") (EBinOp "<<" (EApp (EApp (EApp (EVar "receiverError") (EVar "env")) (EVar "scope")) (EVar "member")) (EApp (EApp (EVar "underItsAlias") (EVar "env")) (EVar "member")))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")))) (arm PWild () (EApp (EApp (EVar "map") (EApp (EApp (EVar "underItsAlias") (EVar "env")) (EVar "member"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0"))))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EMapLit" PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: EMapLit is lowered to fromEntries by desugar before resolve"))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "ESetLit" PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: ESetLit is lowered to fromEntries by desugar before resolve"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "es")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "es")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "es")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ERangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "hi"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "hi"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "lo"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "hi"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "i"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EApp (EVar "checkType") (EVar "cur")) (EVar "env")) (EVar "t"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EApp (EVar "checkType") (EVar "cur")) (EVar "env")) (EVar "t"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "checkStmts") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "stmts")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "checkStmts") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "stmts")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkInterp") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "parts")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkGuardArm") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "arms")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ERecordCreate" (PVar "name") PWild (PVar "fs"))) (EApp (EApp (EApp (EApp (EApp (EVar "checkRecordCreate") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "name")) (EVar "fs")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "checkRecordUpdate") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EVar "fs")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EVariantUpdate" (PVar "con") PWild (PVar "e0") (PVar "fs"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EApp (EApp (EApp (EVar "checkVariantUpdate") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "con")) (EVar "fs"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EAsPat" PWild (PVar "e0"))) (EBinOp "::" (EApp (EVar "AsPatternMisplaced") (EVar "cur")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EOrPat" (PVar "es"))) (EBinOp "::" (EApp (EVar "OrPatternMisplaced") (EVar "cur")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "es"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ESection" (PVar "s"))) (EApp (EApp (EApp (EApp (EVar "checkSection") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "s")))
(DFunDef false "checkExpr" (PWild (PVar "env") (PVar "scope") (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EApp (EVar "Some") (EVar "l"))) (EVar "env")) (EVar "scope")) (EVar "e")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DTypeSig false "chainErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "chainErrors" ((PVar "cur0") (PVar "env") (PVar "scope") (PVar "e0") (PVar "later0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "later")) (EApp (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "later"))) (clause ((PVar "cur") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild) (PVar "later")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "errorsBefore") (EVar "later")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "b")))) (DoLet false false (PVar "path") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "colonPathError") (EVar "env")) (EVar "scope")) (EVar "False")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "a"))) (EVar "cur"))) (EApp (EVar "bareName") (EVar "a"))) (EApp (EVar "exprHead") (EVar "b"))) (EVar "None"))) (DoExpr (EMatch (EVar "path") (arm (PCon "Some" (PVar "errs")) () (EApp (EApp (EVar "errorsBefore") (EVar "after")) (EVar "errs"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "cur")) (EVar "a")) (EVar "after"))))))) (clause ((PVar "cur") (PVar "e") (PVar "later")) (EApp (EApp (EVar "errorsBefore") (EVar "later")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))))) (EApp (EApp (EApp (EVar "go") (EVar "cur0")) (EVar "e0")) (EVar "later0"))))
(DTypeSig false "colonPathError" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ResError"))))))))))
(DFunDef false "colonPathError" ((PVar "env") (PVar "scope") (PVar "inPattern") (PVar "at") (PCon "Some" (PVar "q")) (PCon "Some" (PVar "c"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "hasCtor") (EVar "env")) (EVar "c")) (EApp (EApp (EApp (EApp (EVar "readsTypeAsModule") (EVar "env")) (EVar "scope")) (EVar "q")) (EVar "c"))) (EApp (EVar "Some") (EListLit (EApp (EApp (EVar "Within") (EVar "ColonPath")) (EApp (EApp (EApp (EApp (EVar "TypeAsQualifier") (EVar "q")) (EVar "c")) (EVar "inPattern")) (EVar "at"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "colonPathError" (PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "bareName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "bareName" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "exprHead" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "exprHead" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EApp" (PVar "f") PWild) () (EApp (EVar "exprHead") (EVar "f"))) (arm (PCon "EBinOp" (PLit (LString "::")) (PVar "a") PWild PWild) () (EApp (EVar "exprHead") (EVar "a"))) (arm PWild () (EApp (EVar "bareName") (EVar "e")))))
(DTypeSig false "barePat" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "barePat" ((PVar "p")) (EMatch (EApp (EVar "stripLocP") (EVar "p")) (arm (PCon "PCon" (PVar "c") PWild (PList)) () (EApp (EVar "Some") (EVar "c"))) (arm PWild () (EVar "None"))))
(DTypeSig false "patHead" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "patHead" ((PVar "p")) (EMatch (EApp (EVar "stripLocP") (EVar "p")) (arm (PCon "PCon" (PVar "c") PWild PWild) () (EApp (EVar "Some") (EVar "c"))) (arm (PCon "PRec" (PVar "c") PWild PWild PWild) () (EApp (EVar "Some") (EVar "c"))) (arm (PCon "PCons" (PVar "first") PWild) () (EApp (EVar "patHead") (EVar "first"))) (arm PWild () (EVar "None"))))
(DTypeSig false "errorsBefore" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "errorsBefore" ((PList) (PVar "errs")) (EVar "errs"))
(DFunDef false "errorsBefore" ((PVar "later") (PVar "errs")) (EBinOp "++" (EVar "errs") (EVar "later")))
(DTypeSig false "letSiteLoc" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "letSiteLoc" ((PVar "site") (PVar "cur")) (EIf (EBinOp "==" (EVar "site") (EVar "noDeclLoc")) (EVar "cur") (EIf (EVar "otherwise") (EApp (EVar "Some") (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "checkLet" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "ResError")))))))))))
(DFunDef false "checkLet" ((PVar "site") (PVar "cur") (PVar "env") (PVar "scope") (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "scopeAdd") (EVar "f")) (EVar "scope"))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EApp (EApp (EVar "letSiteLoc") (EVar "site")) (EVar "cur"))) (EVar "env")) (EVar "after")) (EVar "e1")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "after")) (EVar "e2"))))))
(DFunDef false "checkLet" ((PVar "site") (PVar "cur") (PVar "env") (PVar "scope") PWild (PVar "pat") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "bound") (EApp (EVar "patBindings") (EVar "pat"))) (DoLet false false (PVar "here") (EApp (EApp (EVar "letSiteLoc") (EVar "site")) (EVar "cur"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "checkPat") (EVar "here")) (EVar "env")) (EVar "pat")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "here")) (ELit (LString "pattern"))) (EListLit (EVar "pat")))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteNonRec") (EVar "bound"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "here")) (EVar "env")) (EVar "scope")) (EVar "e1")))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EApp (EApp (EVar "scopeExtend") (EVar "bound")) (EVar "scope"))) (EVar "e2"))))))
(DTypeSig false "rewriteNonRec" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "rewriteNonRec" ((PVar "bound") (PCon "UnboundVariable" (PVar "n") (PVar "l") (PVar "s"))) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "bound")) (EApp (EApp (EVar "NonRecursiveValueLet") (EVar "n")) (EVar "l")) (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "s"))))
(DFunDef false "rewriteNonRec" ((PVar "bound") (PCon "Within" (PVar "c") (PCon "UnboundVariable" (PVar "n") (PVar "l") (PVar "s")))) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "bound")) (EApp (EApp (EVar "NonRecursiveValueLet") (EVar "n")) (EVar "l")) (EApp (EApp (EVar "Within") (EVar "c")) (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "s")))))
(DFunDef false "rewriteNonRec" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "checkLetGroup" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkLetGroup" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "scope2") (EApp (EApp (EVar "scopeExtend") (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds"))) (EVar "scope"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "splitFunctionGroupErrors") (EVar "cur")) (EVar "binds")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkLetBind") (EVar "cur")) (EVar "env")) (EVar "scope2"))) (EVar "binds"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope2")) (EVar "body"))))))
(DTypeSig true "checkLetBind" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkLetBind" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "LetBind" PWild (PList (PVar "clause")) PWild PWild)) (EApp (EApp (EApp (EApp (EVar "checkFunClause") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "clause")))
(DFunDef false "checkLetBind" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild)) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "letBindDupErrors") (EVar "cur")) (EVar "n")) (EVar "clauses")) (EApp (EApp (EVar "clauseArityErrors") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "funClauseArity") (EVar "cur"))) (EVar "clauses")))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkFunClause") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "clauses"))))
(DTypeSig false "checkFunClause" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkFunClause" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "patLoc") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "cur"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "checkPat") (EVar "patLoc")) (EVar "env"))) (EVar "pats")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "patLoc")) (ELit (LString "parameter list"))) (EVar "pats"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patsBindings") (EVar "pats"))) (EVar "scope"))) (EVar "body"))))))
(DTypeSig false "checkArm" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkArm" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PVar "scope0") (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patBindings") (EVar "pat"))) (EVar "scope"))) (DoLet false false (PTuple (PVar "gErrs") (PVar "scope2")) (EApp (EApp (EApp (EApp (EVar "checkArmGuards") (EVar "cur")) (EVar "env")) (EVar "scope0")) (EVar "gs"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env")) (EVar "pat")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "cur")) (ELit (LString "pattern"))) (EListLit (EVar "pat")))) (EVar "gErrs")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope2")) (EVar "body"))))))
(DTypeSig false "checkArmGuards" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyTuple (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "Scope")))))))
(DFunDef false "checkArmGuards" ((PVar "cur") (PVar "env") (PVar "scope0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PList)) (ETuple (EListLit) (EVar "scope"))) (clause ((PVar "scope") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rErrs") (PVar "scope2")) (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")) (EVar "rErrs")) (EVar "scope2"))))) (clause ((PVar "scope") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "patLoc") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "e"))) (EVar "cur"))) (DoLet false false (PVar "here") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")) (EApp (EApp (EApp (EVar "checkPat") (EVar "patLoc")) (EVar "env")) (EVar "p"))) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "patLoc")) (ELit (LString "pattern"))) (EListLit (EVar "p"))))) (DoLet false false (PTuple (PVar "rErrs") (PVar "scope2")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patBindings") (EVar "p"))) (EVar "scope"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EVar "here") (EVar "rErrs")) (EVar "scope2"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "checkGuardArm" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "GuardArm") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkGuardArm" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkGuard") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "gs")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "body"))))
(DTypeSig false "checkGuard" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkGuard" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "GBool" (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DFunDef false "checkGuard" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "GBind" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DTypeSig false "checkStmts" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkStmts" ((PVar "cur") (PVar "env") (PVar "scope0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "scope") (PCons (PVar "s") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "errs") (PVar "scope2")) (EApp (EApp (EApp (EApp (EVar "checkStmt") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "s"))) (DoExpr (EBinOp "++" (EVar "errs") (EApp (EApp (EVar "go") (EVar "scope2")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "wordOperator" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "ResError")))))
(DFunDef false "wordOperator" ((PVar "f") (PVar "x")) (EMatch (EApp (EVar "stripLocE") (EVar "x")) (arm (PCon "EVar" (PLit (LString "and"))) ((GBool (EApp (EVar "isNumber") (EVar "f")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "ForeignCall") (ELit (LString "and"))) (EVar "False")) (ELit (LString "`and` is not an operator; write `a && b`"))) (EApp (EVar "firstExprLoc") (EVar "x"))))) (arm (PCon "EVar" (PLit (LString "or"))) ((GBool (EApp (EVar "isNumber") (EVar "f")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "ForeignCall") (ELit (LString "or"))) (EVar "False")) (ELit (LString "`or` is not an operator; write `a || b`"))) (EApp (EVar "firstExprLoc") (EVar "x"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isNumber" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNumber" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PCon "LInt" PWild)) () (EVar "True")) (arm (PCon "ELit" (PCon "LFloat" PWild)) () (EVar "True")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "True")) (arm (PCon "EWideLit" PWild PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "foreignCallOf" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "ResError") (TyCon "ResError")))))
(DFunDef false "foreignCallOf" ((PVar "f") (PVar "x") (PAs "err" (POr (PCon "UnboundVariable" (PVar "n") (PVar "l") PWild) (PCon "TypeAsValue" (PVar "n") PWild (PVar "l"))))) (EMatch (EApp (EVar "lastInCall") (EVar "f")) (arm (PCon "EVar" (PVar "called")) ((GBool (EBinOp "==" (EVar "called") (EVar "n")))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "conversionNotes")) (arm (PCon "Some" (PVar "note")) () (EApp (EApp (EApp (EApp (EVar "ForeignCall") (EVar "n")) (EVar "True")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a type, not a function; "))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))) (EVar "l"))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "n")) (EVar "stringPrefixes")) (EApp (EVar "isString") (EVar "x"))) (EApp (EApp (EVar "touching") (EVar "l")) (EApp (EVar "firstExprLoc") (EVar "x")))) (EApp (EApp (EApp (EApp (EVar "ForeignCall") (EVar "n")) (EVar "True")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "stringPrefixNote") (EVar "n")))) (ELit (LString "")))) (EVar "l")) (EVar "err"))))) (arm PWild () (EVar "err"))))
(DFunDef false "foreignCallOf" (PWild PWild (PVar "err")) (EVar "err"))
(DTypeSig false "lastInCall" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "lastInCall" ((PVar "f")) (EMatch (EApp (EVar "stripLocE") (EVar "f")) (arm (PCon "EApp" PWild (PVar "x")) () (EApp (EVar "stripLocE") (EVar "x"))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "stringPrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "stringPrefixes" () (EListLit (ELit (LString "f")) (ELit (LString "s")) (ELit (LString "r")) (ELit (LString "b")) (ELit (LString "u"))))
(DTypeSig false "stringPrefixNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringPrefixNote" ((PLit (LString "r"))) (ELit (LString "a string has no `r` before it; a raw string is written `r#\"...\"#`")))
(DFunDef false "stringPrefixNote" ((PVar "n")) (EIf (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LString "f"))) (EBinOp "==" (EVar "n") (ELit (LString "s")))) (EBinOp "++" (EBinOp "++" (ELit (LString "a string has no `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` before it; any string holds the value of a name written as `\\{name}`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a string has no `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` before it; delete the `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isString" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isString" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PCon "LString" PWild)) () (EVar "True")) (arm (PCon "EStringInterp" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "touching" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "touching" ((PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "line") (PVar "col"))) (PCon "Some" (PCon "Loc" PWild (PVar "line2") (PVar "col2") PWild PWild))) (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "line2")) (EBinOp "==" (EVar "col") (EVar "col2"))))
(DFunDef false "touching" (PWild PWild) (EVar "False"))
(DTypeSig false "conversionNotes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "conversionNotes" () (EListLit (ETuple (ELit (LString "Int")) (ELit (LString "`floatToInt x` drops the fraction of a `Float`, and `Int.parse s` of `import int` reads a `String`"))) (ETuple (ELit (LString "Float")) (ELit (LString "`intToFloat n` converts an `Int`, and `Float.parse s` of `import float` reads a `String`"))) (ETuple (ELit (LString "String")) (ELit (LString "`display x` is the text of a value"))) (ETuple (ELit (LString "Char")) (ELit (LString "`charFromCode n` is the character of a code"))) (ETuple (ELit (LString "Bool")) (ELit (LString "compare instead, as in `n /= 0`")))))
(DTypeSig false "underItsAlias" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "ResError") (TyCon "ResError")))))
(DFunDef false "underItsAlias" ((PVar "env") (PVar "member") (PAs "err" (POr (PCon "UnboundVariable" (PVar "q") (PVar "l") PWild) (PCon "TypeAsValue" (PVar "q") PWild (PVar "l"))))) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "moduleQualifier") (EApp (EVar "snd") (EVar "row"))) (EVar "q")))) (EFieldAccess (EVar "env") "aliasModules")) (arm (PCon "Some" (PTuple (PVar "alias") (PVar "mid"))) () (EApp (EApp (EApp (EApp (EVar "ForeignCall") (EVar "q")) (EVar "True")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "` is imported as `"))) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "`; write `"))) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "`")))) (EVar "l"))) (arm (PCon "None") () (EVar "err"))))
(DFunDef false "underItsAlias" (PWild PWild (PVar "err")) (EVar "err"))
(DTypeSig false "checkStmt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "DoStmt") (TyTuple (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "Scope")))))))
(DFunDef false "checkStmt" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "DoExpr" (PVar "e"))) (ETuple (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")) (EVar "scope")))
(DFunDef false "checkStmt" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "DoBind" (PVar "p") (PVar "e"))) (ETuple (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env")) (EVar "p")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "cur")) (ELit (LString "pattern"))) (EListLit (EVar "p")))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patBindings") (EVar "p"))) (EVar "scope"))))
(DFunDef false "checkStmt" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") (PVar "site"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "letSiteLoc") (EVar "site")) (EVar "cur"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patBindings") (EVar "p"))) (EVar "scope"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "checkPat") (EVar "here")) (EVar "env")) (EVar "p")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "here")) (ELit (LString "pattern"))) (EListLit (EVar "p")))) (EIf (EVar "isRec") (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "here")) (EVar "env")) (EVar "after")) (EVar "e")) (EApp (EApp (EVar "map") (EApp (EVar "rewriteNonRec") (EApp (EVar "patBindings") (EVar "p")))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "here")) (EVar "env")) (EVar "scope")) (EVar "e"))))) (EVar "after")))))
(DFunDef false "checkStmt" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "DoAssign" (PVar "x") (PVar "e"))) (ETuple (EBinOp "::" (EApp (EApp (EIf (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "x")) (EVar "ReassignImmutable") (EVar "AssignUnbound")) (EVar "x")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "e"))) (EVar "cur"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EVar "scopeExtend") (EListLit (EVar "x"))) (EVar "scope"))))
(DTypeSig false "checkInterp" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "InterpPart") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkInterp" (PWild PWild PWild (PCon "InterpStr" PWild)) (EListLit))
(DFunDef false "checkInterp" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "InterpExpr" (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DTypeSig false "checkFieldAssign" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkFieldAssign" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "FieldAssign" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DTypeSig false "checkRecordCreate" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkRecordCreate" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "name") (PVar "fs")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "recCreateHead") (EVar "cur")) (EVar "env")) (EVar "name")) (EVar "fs")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkFieldAssign") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "fs"))))
(DTypeSig false "checkVariantUpdate" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkVariantUpdate" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "name") (PVar "fs")) (EMatch (EApp (EApp (EApp (EApp (EVar "recCreateHead") (EVar "cur")) (EVar "env")) (EVar "name")) (EVar "fs")) (arm (PList) () (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkFieldAssign") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "fs"))) (arm (PVar "errs") () (EBlock (DoLet false false (PVar "head") (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "ctorOccurrenceErrs") (EVar "env")) (EVar "name")) (EVar "cur"))) (EApp (EVar "not") (EApp (EApp (EVar "ownsAField") (EApp (EApp (EVar "headOwner") (EVar "env")) (EVar "name"))) (EFieldAccess (EVar "env") "fieldOwnersIdx")))) (EListLit (EApp (EApp (EVar "UpdateOfPositionalCtor") (EVar "name")) (EVar "cur"))) (EVar "errs"))) (DoExpr (EBinOp "++" (EVar "head") (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "checkFieldAssign") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "fs"))))))))
(DTypeSig false "ownsAField" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyCon "Bool"))))
(DFunDef false "ownsAField" ((PVar "owner") (PVar "idx")) (EApp (EApp (EVar "anyList") (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "owner"))))) (EApp (EVar "HM.values") (EVar "idx"))))
(DTypeSig false "recCreateHead" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "recCreateHead" ((PVar "cur") (PVar "env") (PVar "name") (PVar "fs")) (EMatch (EApp (EApp (EApp (EVar "ctorOccurrenceErrs") (EVar "env")) (EVar "name")) (EVar "cur")) (arm (PList) () (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "headOwner") (EVar "env")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "fa")) (EApp (EApp (EApp (EApp (EApp (EVar "fieldVerdict") (EVar "cur")) (EVar "env")) (EVar "name")) (EVar "owner")) (EApp (EVar "assignedField") (EVar "fa"))))) (EVar "fs"))))) (arm (PVar "errs") () (EVar "errs"))))
(DTypeSig false "assignedField" (TyFun (TyCon "FieldAssign") (TyCon "String")))
(DFunDef false "assignedField" ((PCon "FieldAssign" (PVar "fname") PWild)) (EVar "fname"))
(DTypeSig false "checkRecordUpdate" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkRecordUpdate" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "e0") (PVar "fs")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "recUpdateField") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "fs"))))
(DTypeSig false "recUpdateField" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "recUpdateField" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "FieldAssign" (PVar "fname") (PVar "v"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "v")) (EApp (EApp (EApp (EVar "withheldFieldErr") (EVar "cur")) (EVar "env")) (EVar "fname"))))
(DTypeSig false "withheldFieldErr" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "withheldFieldErr" ((PVar "cur") (PVar "env") (PVar "fname")) (EMatch (EApp (EApp (EVar "ownersOf") (EVar "fname")) (EFieldAccess (EVar "env") "fieldOwnersIdx")) (arm (PList) () (EMatch (EApp (EApp (EVar "withheldFieldOf") (EVar "env")) (EVar "fname")) (arm (PCon "Some" (PTuple (PVar "t") (PVar "m"))) () (EListLit (EApp (EApp (EApp (EApp (EVar "AbstractFieldUse") (EVar "fname")) (EVar "t")) (EVar "m")) (EVar "cur")))) (arm (PCon "None") () (EListLit)))) (arm PWild () (EListLit))))
(DTypeSig false "withheldFieldOf" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "withheldFieldOf" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "findMap") (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "env") "exportsOf") (EApp (EVar "fst") (EVar "row")))) (ELam ((PVar "exp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EApp (EFieldAccess (EVar "exp") "abstractFields") (ELit LUnit)))) (ELam ((PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "c")) (EFieldAccess (EVar "exp") "expAbstractCtors"))) (ELam ((PVar "t")) (EApp (EVar "pure") (ETuple (EVar "t") (EApp (EVar "fst") (EVar "row")))))))))))) (EFieldAccess (EVar "env") "importedModuleValues")))
(DTypeSig false "checkSection" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkSection" (PWild PWild PWild (PCon "SecBare" PWild PWild)) (EListLit))
(DFunDef false "checkSection" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "SecRight" PWild (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DFunDef false "checkSection" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "SecLeft" (PVar "e") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "patBindings" false) (mem "Ident" true) (mem "Ns" true) (mem "identModule" false) (mem "letBindName" false) (mem "Loc" true) (mem "orElseLoc" false) (mem "patLoc" false) (mem "writtenLoc" false) (mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "noDeclLoc" false) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "stripLocE" false) (mem "stripLocP" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "sort" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "fieldsHelp" false) (mem "lookupAssoc" false) (mem "anyList" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "NameBinding" true) (mem "NameRung" true) (mem "namespaceBinding" false))))
(DUse false (UseGroup ("frontend" "resolve_definitions") ((mem "patsBindings" false) (mem "patGroupDupErrors" false) (mem "splitFunctionGroupErrors" false) (mem "letBindDupErrors" false) (mem "clauseArityErrors" false) (mem "funClauseArity" false))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "ownersOf" false) (mem "Scope" true) (mem "emptyScope" false) (mem "hasCtor" false) (mem "scopeExtend" false) (mem "scopeAdd" false) (mem "lookupValue" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "CtorPlace" true) (mem "ErrorContext" true) (mem "ResError" true))))
(DUse false (UseGroup ("frontend" "resolve_refs") ((mem "ctorOccurrenceErrs" false) (mem "checkVar" false) (mem "readsTypeAsModule" false) (mem "receiverError" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "nearestAmong" false))))
(DUse false (UseGroup ("frontend" "resolve_types") ((mem "checkType" false))))
(DTypeSig true "checkPat" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkPat" ((PVar "cur") (PVar "env") (PVar "p")) (EApp (EApp (EApp (EApp (EVar "checkPatAt") (EVar "AroundPattern")) (EVar "cur")) (EVar "env")) (EVar "p")))
(DTypeSig false "checkPatAt" (TyFun (TyCon "CtorPlace") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkPatAt" ((PVar "place") (PVar "cur") (PVar "env") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "withCtorPlace") (EVar "place"))) (EApp (EApp (EApp (EVar "ctorOccurrenceErrs") (EVar "env")) (EVar "c")) (EVar "cur"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env"))) (EVar "ps")))) (clause ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env")) (EVar "a")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "colonPathError") (EVar "env")) (EVar "emptyScope")) (EVar "True")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "patLoc") (EVar "a"))) (EVar "cur"))) (EApp (EVar "barePat") (EVar "a"))) (EApp (EVar "patHead") (EVar "b")))) (EApp (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env")) (EVar "b")))) (clause ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env"))) (EVar "ps"))) (clause ((PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env"))) (EVar "ps"))) (clause ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "go") (EVar "p"))) (clause ((PCon "POr" (PVar "ps"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env"))) (EVar "ps")) (EApp (EApp (EVar "orBinderErrors") (EVar "cur")) (EVar "ps")))) (clause ((PCon "PRec" (PVar "name") PWild (PVar "fields") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "checkRecPat") (EVar "place")) (EVar "cur")) (EVar "env")) (EVar "name")) (EVar "fields"))) (clause ((PCon "PLoc" (PVar "loc") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "checkPatAt") (EVar "AtConstructor")) (EApp (EVar "Some") (EVar "loc"))) (EVar "env")) (EVar "p"))) (clause ((PCon "PAnn" (PVar "p") PWild)) (EApp (EVar "go") (EVar "p"))) (clause ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "withCtorPlace" (TyFun (TyCon "CtorPlace") (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "withCtorPlace" ((PVar "place") (PCon "UnknownConstructor" (PVar "n") (PVar "loc") (PVar "sug") PWild)) (EApp (EApp (EApp (EApp (EVar "UnknownConstructor") (EVar "n")) (EVar "loc")) (EVar "sug")) (EVar "place")))
(DFunDef false "withCtorPlace" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "orBinderErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "orBinderErrors" (PWild (PList)) (EListLit))
(DFunDef false "orBinderErrors" ((PVar "cur") (PCons (PVar "p") (PVar "rest"))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "patBindings") (EVar "p"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "q")) (EApp (EVar "not") (EApp (EApp (EVar "sameBinders") (EVar "names")) (EApp (EVar "patBindings") (EVar "q")))))) (EVar "rest")) (arm (PList) () (EListLit)) (arm (PCons (PVar "q") PWild) () (EListLit (EApp (EApp (EApp (EApp (EVar "OrPatternBinders") (EVar "names")) (EApp (EVar "patBindings") (EVar "q"))) (EApp (EApp (EDictApp "any") (EVar "isBareVarPat")) (EBinOp "::" (EVar "p") (EVar "rest")))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "patLoc") (EVar "q"))) (EVar "cur")))))))))
(DTypeSig false "sameBinders" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "sameBinders" ((PVar "xs") (PVar "ys")) (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "x")) (EApp (EApp (EVar "contains") (EVar "x")) (EVar "ys")))) (EVar "xs")) (EApp (EApp (EDictApp "all") (ELam ((PVar "y")) (EApp (EApp (EVar "contains") (EVar "y")) (EVar "xs")))) (EVar "ys"))))
(DTypeSig false "isBareVarPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isBareVarPat" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBareVarPat" (PWild) (EVar "False"))
(DTypeSig false "checkRecPat" (TyFun (TyCon "CtorPlace") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkRecPat" ((PVar "place") (PVar "cur") (PVar "env") (PVar "name") (PVar "fields")) (EMatch (EApp (EApp (EMethodRef "map") (EApp (EVar "withCtorPlace") (EVar "place"))) (EApp (EApp (EApp (EVar "ctorOccurrenceErrs") (EVar "env")) (EVar "name")) (EVar "cur"))) (arm (PList) () (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "headOwner") (EVar "env")) (EVar "name"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "fields")) (EApp (EApp (EVar "ownsAField") (EVar "owner")) (EFieldAccess (EVar "env") "fieldOwnersIdx"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "checkRecField") (EVar "cur")) (EVar "env")) (EVar "name")) (EVar "owner"))) (EVar "fields")) (EBinOp "::" (EApp (EApp (EApp (EVar "PatternOfPositionalCtor") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "recPatFieldName")) (EVar "fields"))) (EVar "cur")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "recFieldSub") (EVar "cur")) (EVar "env"))) (EVar "fields"))))))) (arm (PVar "errs") () (EBinOp "++" (EVar "errs") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "recFieldSub") (EVar "cur")) (EVar "env"))) (EVar "fields"))))))
(DTypeSig false "recPatFieldName" (TyFun (TyCon "RecPatField") (TyCon "String")))
(DFunDef false "recPatFieldName" ((PCon "RecPatField" (PVar "name") PWild PWild PWild)) (EVar "name"))
(DTypeSig false "checkRecField" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkRecField" ((PVar "cur") (PVar "env") (PVar "name") (PVar "owner") (PAs "f" (PCon "RecPatField" (PVar "fname") (PVar "loc") PWild PWild))) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "fieldVerdict") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "writtenLoc") (EVar "loc"))) (EVar "cur"))) (EVar "env")) (EVar "name")) (EVar "owner")) (EVar "fname")) (EApp (EApp (EApp (EVar "recFieldSub") (EVar "cur")) (EVar "env")) (EVar "f"))))
(DTypeSig false "headOwner" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "headOwner" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EApp (EVar "namespaceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsCtor")) (EVar "n")) (arm (PCon "Some" (PCon "Bound" (PCon "RungOwn") (PCon "Ident" PWild PWild (PVar "c")))) () (ETuple (EVar "c") (ELit (LString "")))) (arm (PCon "Some" (PCon "Bound" PWild (PAs "i" (PCon "Ident" PWild PWild (PVar "c"))))) () (ETuple (EVar "c") (EApp (EVar "identModule") (EVar "i")))) (arm PWild () (ETuple (EVar "n") (ELit (LString ""))))))
(DTypeSig false "fieldVerdict" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "fieldVerdict" ((PVar "cur") (PVar "env") (PVar "name") (PVar "owner") (PVar "fname")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "ownersOf") (EVar "fname")) (EFieldAccess (EVar "env") "fieldOwnersIdx"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "owner")))) (EVar "owners")) (EListLit) (EBlock (DoLet false false (PVar "help") (EMatch (EApp (EApp (EVar "fieldsOwnedBy") (EVar "owner")) (EFieldAccess (EVar "env") "fieldOwnersIdx")) (arm (PList) () (EVar "None")) (arm (PVar "fields") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "fieldsHelp") (EVar "name")) (EApp (EApp (EVar "nearestAmong") (EVar "fields")) (EVar "fname"))) (EVar "fields")))))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "fst") (EVar "o")) (EApp (EVar "fst") (EVar "owner"))))) (EVar "owners")) (EListLit (EApp (EApp (EApp (EVar "UnknownField") (EVar "fname")) (EVar "help")) (EVar "cur"))) (EListLit (EApp (EApp (EApp (EApp (EVar "FieldNotInRecord") (EVar "fname")) (EVar "name")) (EVar "help")) (EVar "cur"))))))))))
(DTypeSig false "fieldsOwnedBy" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldsOwnedBy" ((PVar "owner") (PVar "idx")) (EApp (EVar "sort") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "field") (PVar "owners"))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "owner")))) (EVar "owners")) (EApp (EVar "Some") (EVar "field")) (EVar "None")))) (EApp (EVar "HM.entries") (EVar "idx")))))
(DTypeSig false "recFieldSub" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "recFieldSub" (PWild PWild (PCon "RecPatField" PWild PWild PWild (PCon "None"))) (EListLit))
(DFunDef false "recFieldSub" ((PVar "cur") (PVar "env") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env")) (EVar "p")))
(DTypeSig true "checkExpr" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "ELit" PWild)) (EListLit))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "ENumLit" PWild PWild PWild)) (EListLit))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EWideLit" PWild PWild PWild PWild)) (EListLit))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EMethodRef" PWild)) (EListLit))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EDictApp" PWild)) (EListLit))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EVarAt" PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: EVarAt is introduced by annotateProgram after resolve"))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "ERef" PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: ERef is introduced by stampExpr after the check"))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EMethodAt" PWild PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: EMethodAt is introduced by typecheck elaboration after resolve"))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EDictAt" PWild PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: EDictAt is introduced by typecheck elaboration after resolve"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EVar" (PVar "n"))) (EApp (EApp (EApp (EApp (EVar "checkVar") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "n")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EApp" (PVar "f") (PVar "x"))) (EMatch (EApp (EApp (EVar "wordOperator") (EVar "f")) (EVar "x")) (arm (PCon "Some" (PVar "err")) () (EListLit (EVar "err"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "f")) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "x"))) (arm (PVar "errs") () (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "foreignCallOf") (EVar "f")) (EVar "x"))) (EVar "errs")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "x"))))))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ELam" (PVar "pats") (PVar "body"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env"))) (EVar "pats")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "cur")) (ELit (LString "parameter list"))) (EVar "pats"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patsBindings") (EVar "pats"))) (EVar "scope"))) (EVar "body"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ELet" (PVar "site") (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkLet") (EVar "site")) (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "isRec")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "checkLetGroup") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "binds")) (EVar "body")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkArm") (EApp (EApp (EVar "orElseLoc") (EVar "cur")) (EApp (EVar "firstExprLoc") (EVar "e0")))) (EVar "env")) (EVar "scope"))) (EVar "arms"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "c")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "t"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "el"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PAs "e" (PCon "EBinOp" PWild PWild PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "chainErrors") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")) (EListLit)))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "a")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EInfix" (PVar "op") (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkVar") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "op")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "a"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "b"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EFieldAccess" (PVar "e0") (PVar "member") PWild)) (EMatch (EApp (EVar "stripLocE") (EVar "e0")) (arm (PCon "EVar" (PVar "q")) ((GBool (EApp (EApp (EApp (EApp (EVar "readsTypeAsModule") (EVar "env")) (EVar "scope")) (EVar "q")) (EVar "member")))) (EListLit (EApp (EApp (EApp (EApp (EVar "TypeAsQualifier") (EVar "q")) (EVar "member")) (EVar "False")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "e0"))) (EVar "cur"))))) (arm (PCon "EVar" PWild) () (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EApp (EApp (EApp (EVar "receiverError") (EVar "env")) (EVar "scope")) (EVar "member")) (EApp (EApp (EVar "underItsAlias") (EVar "env")) (EVar "member")))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")))) (arm PWild () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "underItsAlias") (EVar "env")) (EVar "member"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0"))))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "EMapLit" PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: EMapLit is lowered to fromEntries by desugar before resolve"))))
(DFunDef false "checkExpr" (PWild PWild PWild (PCon "ESetLit" PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: ESetLit is lowered to fromEntries by desugar before resolve"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "es")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "es")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "es")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ERangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "hi"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "hi"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "lo"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "hi"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "i"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EApp (EVar "checkType") (EVar "cur")) (EVar "env")) (EVar "t"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EApp (EVar "checkType") (EVar "cur")) (EVar "env")) (EVar "t"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "checkStmts") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "stmts")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "checkStmts") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "stmts")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkInterp") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "parts")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkGuardArm") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "arms")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ERecordCreate" (PVar "name") PWild (PVar "fs"))) (EApp (EApp (EApp (EApp (EApp (EVar "checkRecordCreate") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "name")) (EVar "fs")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "checkRecordUpdate") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EVar "fs")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EVariantUpdate" (PVar "con") PWild (PVar "e0") (PVar "fs"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EApp (EApp (EApp (EVar "checkVariantUpdate") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "con")) (EVar "fs"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EAsPat" PWild (PVar "e0"))) (EBinOp "::" (EApp (EVar "AsPatternMisplaced") (EVar "cur")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EOrPat" (PVar "es"))) (EBinOp "::" (EApp (EVar "OrPatternMisplaced") (EVar "cur")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "es"))))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "ESection" (PVar "s"))) (EApp (EApp (EApp (EApp (EVar "checkSection") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "s")))
(DFunDef false "checkExpr" (PWild (PVar "env") (PVar "scope") (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EApp (EVar "Some") (EVar "l"))) (EVar "env")) (EVar "scope")) (EVar "e")))
(DFunDef false "checkExpr" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DTypeSig false "chainErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "chainErrors" ((PVar "cur0") (PVar "env") (PVar "scope") (PVar "e0") (PVar "later0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "later")) (EApp (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "later"))) (clause ((PVar "cur") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild) (PVar "later")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "errorsBefore") (EVar "later")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "b")))) (DoLet false false (PVar "path") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "colonPathError") (EVar "env")) (EVar "scope")) (EVar "False")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "a"))) (EVar "cur"))) (EApp (EVar "bareName") (EVar "a"))) (EApp (EVar "exprHead") (EVar "b"))) (EVar "None"))) (DoExpr (EMatch (EVar "path") (arm (PCon "Some" (PVar "errs")) () (EApp (EApp (EVar "errorsBefore") (EVar "after")) (EVar "errs"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "cur")) (EVar "a")) (EVar "after"))))))) (clause ((PVar "cur") (PVar "e") (PVar "later")) (EApp (EApp (EVar "errorsBefore") (EVar "later")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))))) (EApp (EApp (EApp (EVar "go") (EVar "cur0")) (EVar "e0")) (EVar "later0"))))
(DTypeSig false "colonPathError" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ResError"))))))))))
(DFunDef false "colonPathError" ((PVar "env") (PVar "scope") (PVar "inPattern") (PVar "at") (PCon "Some" (PVar "q")) (PCon "Some" (PVar "c"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "hasCtor") (EVar "env")) (EVar "c")) (EApp (EApp (EApp (EApp (EVar "readsTypeAsModule") (EVar "env")) (EVar "scope")) (EVar "q")) (EVar "c"))) (EApp (EVar "Some") (EListLit (EApp (EApp (EVar "Within") (EVar "ColonPath")) (EApp (EApp (EApp (EApp (EVar "TypeAsQualifier") (EVar "q")) (EVar "c")) (EVar "inPattern")) (EVar "at"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "colonPathError" (PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "bareName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "bareName" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "exprHead" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "exprHead" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EApp" (PVar "f") PWild) () (EApp (EVar "exprHead") (EVar "f"))) (arm (PCon "EBinOp" (PLit (LString "::")) (PVar "a") PWild PWild) () (EApp (EVar "exprHead") (EVar "a"))) (arm PWild () (EApp (EVar "bareName") (EVar "e")))))
(DTypeSig false "barePat" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "barePat" ((PVar "p")) (EMatch (EApp (EVar "stripLocP") (EVar "p")) (arm (PCon "PCon" (PVar "c") PWild (PList)) () (EApp (EVar "Some") (EVar "c"))) (arm PWild () (EVar "None"))))
(DTypeSig false "patHead" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "patHead" ((PVar "p")) (EMatch (EApp (EVar "stripLocP") (EVar "p")) (arm (PCon "PCon" (PVar "c") PWild PWild) () (EApp (EVar "Some") (EVar "c"))) (arm (PCon "PRec" (PVar "c") PWild PWild PWild) () (EApp (EVar "Some") (EVar "c"))) (arm (PCon "PCons" (PVar "first") PWild) () (EApp (EVar "patHead") (EVar "first"))) (arm PWild () (EVar "None"))))
(DTypeSig false "errorsBefore" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "errorsBefore" ((PList) (PVar "errs")) (EVar "errs"))
(DFunDef false "errorsBefore" ((PVar "later") (PVar "errs")) (EBinOp "++" (EVar "errs") (EVar "later")))
(DTypeSig false "letSiteLoc" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "letSiteLoc" ((PVar "site") (PVar "cur")) (EIf (EBinOp "==" (EVar "site") (EVar "noDeclLoc")) (EVar "cur") (EIf (EVar "otherwise") (EApp (EVar "Some") (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "checkLet" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "ResError")))))))))))
(DFunDef false "checkLet" ((PVar "site") (PVar "cur") (PVar "env") (PVar "scope") (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "scopeAdd") (EVar "f")) (EVar "scope"))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EApp (EApp (EVar "letSiteLoc") (EVar "site")) (EVar "cur"))) (EVar "env")) (EVar "after")) (EVar "e1")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "after")) (EVar "e2"))))))
(DFunDef false "checkLet" ((PVar "site") (PVar "cur") (PVar "env") (PVar "scope") PWild (PVar "pat") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "bound") (EApp (EVar "patBindings") (EVar "pat"))) (DoLet false false (PVar "here") (EApp (EApp (EVar "letSiteLoc") (EVar "site")) (EVar "cur"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "checkPat") (EVar "here")) (EVar "env")) (EVar "pat")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "here")) (ELit (LString "pattern"))) (EListLit (EVar "pat")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteNonRec") (EVar "bound"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "here")) (EVar "env")) (EVar "scope")) (EVar "e1")))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EApp (EApp (EVar "scopeExtend") (EVar "bound")) (EVar "scope"))) (EVar "e2"))))))
(DTypeSig false "rewriteNonRec" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "rewriteNonRec" ((PVar "bound") (PCon "UnboundVariable" (PVar "n") (PVar "l") (PVar "s"))) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "bound")) (EApp (EApp (EVar "NonRecursiveValueLet") (EVar "n")) (EVar "l")) (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "s"))))
(DFunDef false "rewriteNonRec" ((PVar "bound") (PCon "Within" (PVar "c") (PCon "UnboundVariable" (PVar "n") (PVar "l") (PVar "s")))) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "bound")) (EApp (EApp (EVar "NonRecursiveValueLet") (EVar "n")) (EVar "l")) (EApp (EApp (EVar "Within") (EVar "c")) (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "s")))))
(DFunDef false "rewriteNonRec" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "checkLetGroup" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkLetGroup" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "scope2") (EApp (EApp (EVar "scopeExtend") (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds"))) (EVar "scope"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "splitFunctionGroupErrors") (EVar "cur")) (EVar "binds")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkLetBind") (EVar "cur")) (EVar "env")) (EVar "scope2"))) (EVar "binds"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope2")) (EVar "body"))))))
(DTypeSig true "checkLetBind" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkLetBind" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "LetBind" PWild (PList (PVar "clause")) PWild PWild)) (EApp (EApp (EApp (EApp (EVar "checkFunClause") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "clause")))
(DFunDef false "checkLetBind" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild)) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "letBindDupErrors") (EVar "cur")) (EVar "n")) (EVar "clauses")) (EApp (EApp (EVar "clauseArityErrors") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "funClauseArity") (EVar "cur"))) (EVar "clauses")))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkFunClause") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "clauses"))))
(DTypeSig false "checkFunClause" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkFunClause" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "patLoc") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "cur"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "checkPat") (EVar "patLoc")) (EVar "env"))) (EVar "pats")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "patLoc")) (ELit (LString "parameter list"))) (EVar "pats"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patsBindings") (EVar "pats"))) (EVar "scope"))) (EVar "body"))))))
(DTypeSig false "checkArm" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkArm" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PVar "scope0") (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patBindings") (EVar "pat"))) (EVar "scope"))) (DoLet false false (PTuple (PVar "gErrs") (PVar "scope2")) (EApp (EApp (EApp (EApp (EVar "checkArmGuards") (EVar "cur")) (EVar "env")) (EVar "scope0")) (EVar "gs"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env")) (EVar "pat")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "cur")) (ELit (LString "pattern"))) (EListLit (EVar "pat")))) (EVar "gErrs")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope2")) (EVar "body"))))))
(DTypeSig false "checkArmGuards" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyTuple (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "Scope")))))))
(DFunDef false "checkArmGuards" ((PVar "cur") (PVar "env") (PVar "scope0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PList)) (ETuple (EListLit) (EVar "scope"))) (clause ((PVar "scope") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rErrs") (PVar "scope2")) (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")) (EVar "rErrs")) (EVar "scope2"))))) (clause ((PVar "scope") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "patLoc") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "e"))) (EVar "cur"))) (DoLet false false (PVar "here") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")) (EApp (EApp (EApp (EVar "checkPat") (EVar "patLoc")) (EVar "env")) (EVar "p"))) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "patLoc")) (ELit (LString "pattern"))) (EListLit (EVar "p"))))) (DoLet false false (PTuple (PVar "rErrs") (PVar "scope2")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patBindings") (EVar "p"))) (EVar "scope"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EVar "here") (EVar "rErrs")) (EVar "scope2"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "checkGuardArm" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "GuardArm") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkGuardArm" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkGuard") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "gs")) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "body"))))
(DTypeSig false "checkGuard" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkGuard" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "GBool" (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DFunDef false "checkGuard" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "GBind" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DTypeSig false "checkStmts" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkStmts" ((PVar "cur") (PVar "env") (PVar "scope0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "scope") (PCons (PVar "s") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "errs") (PVar "scope2")) (EApp (EApp (EApp (EApp (EVar "checkStmt") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "s"))) (DoExpr (EBinOp "++" (EVar "errs") (EApp (EApp (EVar "go") (EVar "scope2")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "wordOperator" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "ResError")))))
(DFunDef false "wordOperator" ((PVar "f") (PVar "x")) (EMatch (EApp (EVar "stripLocE") (EVar "x")) (arm (PCon "EVar" (PLit (LString "and"))) ((GBool (EApp (EVar "isNumber") (EVar "f")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "ForeignCall") (ELit (LString "and"))) (EVar "False")) (ELit (LString "`and` is not an operator; write `a && b`"))) (EApp (EVar "firstExprLoc") (EVar "x"))))) (arm (PCon "EVar" (PLit (LString "or"))) ((GBool (EApp (EVar "isNumber") (EVar "f")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "ForeignCall") (ELit (LString "or"))) (EVar "False")) (ELit (LString "`or` is not an operator; write `a || b`"))) (EApp (EVar "firstExprLoc") (EVar "x"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isNumber" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNumber" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PCon "LInt" PWild)) () (EVar "True")) (arm (PCon "ELit" (PCon "LFloat" PWild)) () (EVar "True")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "True")) (arm (PCon "EWideLit" PWild PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "foreignCallOf" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "ResError") (TyCon "ResError")))))
(DFunDef false "foreignCallOf" ((PVar "f") (PVar "x") (PAs "err" (POr (PCon "UnboundVariable" (PVar "n") (PVar "l") PWild) (PCon "TypeAsValue" (PVar "n") PWild (PVar "l"))))) (EMatch (EApp (EVar "lastInCall") (EVar "f")) (arm (PCon "EVar" (PVar "called")) ((GBool (EBinOp "==" (EVar "called") (EVar "n")))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "conversionNotes")) (arm (PCon "Some" (PVar "note")) () (EApp (EApp (EApp (EApp (EVar "ForeignCall") (EVar "n")) (EVar "True")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a type, not a function; "))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))) (EVar "l"))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "n")) (EVar "stringPrefixes")) (EApp (EVar "isString") (EVar "x"))) (EApp (EApp (EVar "touching") (EVar "l")) (EApp (EVar "firstExprLoc") (EVar "x")))) (EApp (EApp (EApp (EApp (EVar "ForeignCall") (EVar "n")) (EVar "True")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "stringPrefixNote") (EVar "n")))) (ELit (LString "")))) (EVar "l")) (EVar "err"))))) (arm PWild () (EVar "err"))))
(DFunDef false "foreignCallOf" (PWild PWild (PVar "err")) (EVar "err"))
(DTypeSig false "lastInCall" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "lastInCall" ((PVar "f")) (EMatch (EApp (EVar "stripLocE") (EVar "f")) (arm (PCon "EApp" PWild (PVar "x")) () (EApp (EVar "stripLocE") (EVar "x"))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "stringPrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "stringPrefixes" () (EListLit (ELit (LString "f")) (ELit (LString "s")) (ELit (LString "r")) (ELit (LString "b")) (ELit (LString "u"))))
(DTypeSig false "stringPrefixNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringPrefixNote" ((PLit (LString "r"))) (ELit (LString "a string has no `r` before it; a raw string is written `r#\"...\"#`")))
(DFunDef false "stringPrefixNote" ((PVar "n")) (EIf (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LString "f"))) (EBinOp "==" (EVar "n") (ELit (LString "s")))) (EBinOp "++" (EBinOp "++" (ELit (LString "a string has no `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` before it; any string holds the value of a name written as `\\{name}`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a string has no `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` before it; delete the `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isString" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isString" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PCon "LString" PWild)) () (EVar "True")) (arm (PCon "EStringInterp" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "touching" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "touching" ((PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "line") (PVar "col"))) (PCon "Some" (PCon "Loc" PWild (PVar "line2") (PVar "col2") PWild PWild))) (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "line2")) (EBinOp "==" (EVar "col") (EVar "col2"))))
(DFunDef false "touching" (PWild PWild) (EVar "False"))
(DTypeSig false "conversionNotes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "conversionNotes" () (EListLit (ETuple (ELit (LString "Int")) (ELit (LString "`floatToInt x` drops the fraction of a `Float`, and `Int.parse s` of `import int` reads a `String`"))) (ETuple (ELit (LString "Float")) (ELit (LString "`intToFloat n` converts an `Int`, and `Float.parse s` of `import float` reads a `String`"))) (ETuple (ELit (LString "String")) (ELit (LString "`display x` is the text of a value"))) (ETuple (ELit (LString "Char")) (ELit (LString "`charFromCode n` is the character of a code"))) (ETuple (ELit (LString "Bool")) (ELit (LString "compare instead, as in `n /= 0`")))))
(DTypeSig false "underItsAlias" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "ResError") (TyCon "ResError")))))
(DFunDef false "underItsAlias" ((PVar "env") (PVar "member") (PAs "err" (POr (PCon "UnboundVariable" (PVar "q") (PVar "l") PWild) (PCon "TypeAsValue" (PVar "q") PWild (PVar "l"))))) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "moduleQualifier") (EApp (EVar "snd") (EVar "row"))) (EVar "q")))) (EFieldAccess (EVar "env") "aliasModules")) (arm (PCon "Some" (PTuple (PVar "alias") (PVar "mid"))) () (EApp (EApp (EApp (EApp (EVar "ForeignCall") (EVar "q")) (EVar "True")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "` is imported as `"))) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "`; write `"))) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "`")))) (EVar "l"))) (arm (PCon "None") () (EVar "err"))))
(DFunDef false "underItsAlias" (PWild PWild (PVar "err")) (EVar "err"))
(DTypeSig false "checkStmt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "DoStmt") (TyTuple (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "Scope")))))))
(DFunDef false "checkStmt" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "DoExpr" (PVar "e"))) (ETuple (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")) (EVar "scope")))
(DFunDef false "checkStmt" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "DoBind" (PVar "p") (PVar "e"))) (ETuple (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "checkPat") (EVar "cur")) (EVar "env")) (EVar "p")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "cur")) (ELit (LString "pattern"))) (EListLit (EVar "p")))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patBindings") (EVar "p"))) (EVar "scope"))))
(DFunDef false "checkStmt" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") (PVar "site"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "letSiteLoc") (EVar "site")) (EVar "cur"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "scopeExtend") (EApp (EVar "patBindings") (EVar "p"))) (EVar "scope"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "checkPat") (EVar "here")) (EVar "env")) (EVar "p")) (EApp (EApp (EApp (EVar "patGroupDupErrors") (EVar "here")) (ELit (LString "pattern"))) (EListLit (EVar "p")))) (EIf (EVar "isRec") (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "here")) (EVar "env")) (EVar "after")) (EVar "e")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteNonRec") (EApp (EVar "patBindings") (EVar "p")))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "here")) (EVar "env")) (EVar "scope")) (EVar "e"))))) (EVar "after")))))
(DFunDef false "checkStmt" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "DoAssign" (PVar "x") (PVar "e"))) (ETuple (EBinOp "::" (EApp (EApp (EIf (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "x")) (EVar "ReassignImmutable") (EVar "AssignUnbound")) (EVar "x")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "e"))) (EVar "cur"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EVar "scopeExtend") (EListLit (EVar "x"))) (EVar "scope"))))
(DTypeSig false "checkInterp" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "InterpPart") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkInterp" (PWild PWild PWild (PCon "InterpStr" PWild)) (EListLit))
(DFunDef false "checkInterp" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "InterpExpr" (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DTypeSig false "checkFieldAssign" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkFieldAssign" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "FieldAssign" PWild (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DTypeSig false "checkRecordCreate" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkRecordCreate" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "name") (PVar "fs")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "recCreateHead") (EVar "cur")) (EVar "env")) (EVar "name")) (EVar "fs")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkFieldAssign") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "fs"))))
(DTypeSig false "checkVariantUpdate" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkVariantUpdate" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "name") (PVar "fs")) (EMatch (EApp (EApp (EApp (EApp (EVar "recCreateHead") (EVar "cur")) (EVar "env")) (EVar "name")) (EVar "fs")) (arm (PList) () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkFieldAssign") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "fs"))) (arm (PVar "errs") () (EBlock (DoLet false false (PVar "head") (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "ctorOccurrenceErrs") (EVar "env")) (EVar "name")) (EVar "cur"))) (EApp (EVar "not") (EApp (EApp (EVar "ownsAField") (EApp (EApp (EVar "headOwner") (EVar "env")) (EVar "name"))) (EFieldAccess (EVar "env") "fieldOwnersIdx")))) (EListLit (EApp (EApp (EVar "UpdateOfPositionalCtor") (EVar "name")) (EVar "cur"))) (EVar "errs"))) (DoExpr (EBinOp "++" (EVar "head") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "checkFieldAssign") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "fs"))))))))
(DTypeSig false "ownsAField" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyCon "Bool"))))
(DFunDef false "ownsAField" ((PVar "owner") (PVar "idx")) (EApp (EApp (EVar "anyList") (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "owner"))))) (EApp (EVar "HM.values") (EVar "idx"))))
(DTypeSig false "recCreateHead" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "recCreateHead" ((PVar "cur") (PVar "env") (PVar "name") (PVar "fs")) (EMatch (EApp (EApp (EApp (EVar "ctorOccurrenceErrs") (EVar "env")) (EVar "name")) (EVar "cur")) (arm (PList) () (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "headOwner") (EVar "env")) (EVar "name"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "fa")) (EApp (EApp (EApp (EApp (EApp (EVar "fieldVerdict") (EVar "cur")) (EVar "env")) (EVar "name")) (EVar "owner")) (EApp (EVar "assignedField") (EVar "fa"))))) (EVar "fs"))))) (arm (PVar "errs") () (EVar "errs"))))
(DTypeSig false "assignedField" (TyFun (TyCon "FieldAssign") (TyCon "String")))
(DFunDef false "assignedField" ((PCon "FieldAssign" (PVar "fname") PWild)) (EVar "fname"))
(DTypeSig false "checkRecordUpdate" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "checkRecordUpdate" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "e0") (PVar "fs")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e0")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "recUpdateField") (EVar "cur")) (EVar "env")) (EVar "scope"))) (EVar "fs"))))
(DTypeSig false "recUpdateField" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "recUpdateField" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "FieldAssign" (PVar "fname") (PVar "v"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "v")) (EApp (EApp (EApp (EVar "withheldFieldErr") (EVar "cur")) (EVar "env")) (EVar "fname"))))
(DTypeSig false "withheldFieldErr" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "withheldFieldErr" ((PVar "cur") (PVar "env") (PVar "fname")) (EMatch (EApp (EApp (EVar "ownersOf") (EVar "fname")) (EFieldAccess (EVar "env") "fieldOwnersIdx")) (arm (PList) () (EMatch (EApp (EApp (EVar "withheldFieldOf") (EVar "env")) (EVar "fname")) (arm (PCon "Some" (PTuple (PVar "t") (PVar "m"))) () (EListLit (EApp (EApp (EApp (EApp (EVar "AbstractFieldUse") (EVar "fname")) (EVar "t")) (EVar "m")) (EVar "cur")))) (arm (PCon "None") () (EListLit)))) (arm PWild () (EListLit))))
(DTypeSig false "withheldFieldOf" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "withheldFieldOf" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "findMap") (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "env") "exportsOf") (EApp (EVar "fst") (EVar "row")))) (ELam ((PVar "exp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EApp (EFieldAccess (EVar "exp") "abstractFields") (ELit LUnit)))) (ELam ((PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "c")) (EFieldAccess (EVar "exp") "expAbstractCtors"))) (ELam ((PVar "t")) (EApp (EMethodRef "pure") (ETuple (EVar "t") (EApp (EVar "fst") (EVar "row")))))))))))) (EFieldAccess (EVar "env") "importedModuleValues")))
(DTypeSig false "checkSection" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkSection" (PWild PWild PWild (PCon "SecBare" PWild PWild)) (EListLit))
(DFunDef false "checkSection" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "SecRight" PWild (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
(DFunDef false "checkSection" ((PVar "cur") (PVar "env") (PVar "scope") (PCon "SecLeft" (PVar "e") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "checkExpr") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "e")))
