# META
source_lines=483
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_walk.mdk — the uses in expressions, patterns and types, recorded
-- under the scope each is in.

import frontend.ast.{
  patAnnotTys, Loc(..), Ty(..), Pat(..), RecPatField(..), Guard(..), Arm(..),
  DoStmt(..), GuardArm(..), FunClause(..), LetBind(..), Expr(..),
  FieldAssign(..), EffAtomTy(..), EffParamTy(..), KindAnn(..), OpPlace(..),
  Section(..), effParamNames
}
import frontend.ast_walk.{childExprs}
import tools.refindex_context.{takesFields}
import tools.refindex_keys.{
  nsVal, nsTy, nsCtor, nsField, nsMethod, nsEffect, mkKey, extKey
}
import tools.refindex_record.{
  Walk, lookupScope, recordRef, recordLoose, pushLoose, recordInert, recordUse,
  pushRef, pushOcc, resolveIn, lookupIn, qualifiedKeys, recordIfaceMention,
  mkNamedFrame, locWithUriOf
}
import tools.refindex_sites.{
  headIsUpper, patBinders, letBindSite, endToken, headToken, lastSegment,
  exprEnd, startLineOf, isTupleHead
}

-- The uses in an expression, under the scope frames it is in.  [curLoc] is the place of the
-- nearest `ELoc`; the parser wraps every atom in one, so a name sees its own.
--
-- An arm is written out only for a node that names a binder, a constructor, a
-- field or a type, or whose children see different scopes; every other node
-- passes its scope unchanged to each of its `childExprs`.
export
walkExpr : Walk -> List (List (String, String)) -> Loc -> Expr -> Unit
walkExpr w scope _ (ELoc l e) = walkExpr w scope (locWithUriOf w l) e
walkExpr w scope _ (EDoOrigin l e) = walkExpr w scope (locWithUriOf w l) e
walkExpr _ _ _ (EVar "_") = ()
walkExpr w scope curLoc (EVar n)
  | headIsUpper n =
    recordUse w (upperNamespace w n) n (endToken (lastSegment n) curLoc)
  | otherwise = match lookupScope w.ctx n scope
    Some key => recordRef w.ctx key w.uri curLoc
    None => recordUse w nsVal n curLoc
walkExpr w scope curLoc (ELam pats body) =
  each (walkPat w curLoc) pats
  let frame = mkNamedFrame w (flatMap (patBinders curLoc) pats)
  walkExpr w (frame :: scope) curLoc body
walkExpr w scope curLoc (ELet _ isRec pat e1 e2) =
  walkPat w curLoc pat
  let frame = mkNamedFrame w (patBinders curLoc pat)
  let scope1 = if isRec then frame :: scope else scope
  walkExpr w scope1 curLoc e1
  walkExpr w (frame :: scope) curLoc e2
walkExpr w scope curLoc (ELetGroup binds body) =
  let frame = mkNamedFrame w (map (letBindSite curLoc) binds)
  let scope1 = frame :: scope
  walkBinds w scope1 curLoc binds
  walkExpr w scope1 curLoc body
walkExpr w scope curLoc (EMatch e0 arms) =
  walkExpr w scope curLoc e0
  walkArms w scope curLoc arms
walkExpr w scope curLoc (EFieldAccess e0 f _) =
  walkFieldAccess w scope curLoc e0 f
walkExpr w scope curLoc (EAnnot e0 t) =
  walkTy w curLoc t
  walkExpr w scope curLoc e0
walkExpr w scope curLoc (EHeadAnnot e0 t) =
  walkTy w curLoc t
  walkExpr w scope curLoc e0
walkExpr w scope curLoc (EBlock stmts) = walkStmts w scope curLoc stmts
walkExpr w scope curLoc (EDo _ stmts) = walkStmts w scope curLoc stmts
walkExpr w scope curLoc (EGuards arms) = walkGuardArms w scope curLoc arms
walkExpr w scope curLoc (ERecordCreate name _ fs) =
  recordUse w nsCtor name (headToken name curLoc)
  walkFields w scope curLoc fs
walkExpr w scope curLoc (ERecordUpdate e0 fs _) =
  walkExpr w scope curLoc e0
  walkFields w scope curLoc fs
walkExpr w scope curLoc (EVariantUpdate con _ e0 fs) =
  recordUse w nsCtor con (headToken con curLoc)
  walkExpr w scope curLoc e0
  walkFields w scope curLoc fs
walkExpr w scope curLoc (e@(EMapLit name _)) =
  recordUse w nsTy name (headToken name curLoc)
  walkEach w scope curLoc (childExprs e)
walkExpr w scope curLoc (ESetLit name es) =
  if isRecordBrace w name es then
    recordUse w nsCtor name (headToken name curLoc)
    each (recordPunLabel w) es
  else
    recordUse w nsTy name (headToken name curLoc)
  walkEach w scope curLoc es
walkExpr w scope curLoc (EAsPat x e0) =
  recordInert w x
  walkExpr w scope curLoc e0
walkExpr w scope curLoc (e@(EBinOp op _ _ (OpPlace at _))) =
  recordOperator w (binaryKey op) at
  walkEach w scope curLoc (childExprs e)
walkExpr w scope curLoc (e@(EUnOp op _ (OpPlace at _))) =
  recordOperator w (unaryKey op) at
  walkEach w scope curLoc (childExprs e)
walkExpr w scope curLoc (e@(ESection s)) =
  recordSection w s
  walkEach w scope curLoc (childExprs e)
walkExpr w scope curLoc e = walkEach w scope curLoc (childExprs e)

recordSection : Walk -> Section -> Unit
recordSection w (SecBare op at | SecRight op _ at | SecLeft _ op at) =
  recordOperator w (binaryKey op) at

-- The key an operator's uses have.  They are filed apart from the uses of the method it
-- calls, which write a name a rename may replace, and are no occurrence of a binder.
export
binaryKey : String -> String
binaryKey op = mkKey "?op" "binary" op

export
unaryKey : String -> String
unaryKey op = mkKey "?op" "unary" op

recordOperator : Walk -> String -> Loc -> Unit
recordOperator w key at = pushRef w.ctx key w.uri at

-- A capitalized value is a constructor, or an `extern` so spelled (`Ref`).
upperNamespace : Walk -> String -> String
upperNamespace w n =
  if isNone (lookupIn w nsCtor n) && isSome (lookupIn w nsVal n) then
    nsVal
  else
    nsCtor

-- `C { a, b }` parses as a set literal; it builds a record when `C` is a constructor
-- with named fields, as `desugar.mdk`'s `rewriteRecordPun` decides.
isRecordBrace : Walk -> String -> List Expr -> Bool
isRecordBrace w name es =
  not (isEmpty es)
    && all isNameExpr es
    && option' False (takesFields w.ctx) (lookupIn w nsCtor name)

option' : b -> (a -> b) -> Option a -> b
option' fallback f x = optionOr fallback (map f x)

isNameExpr : Expr -> Bool
isNameExpr e = isSome (nameExpr e)

-- the name [e] is, with its token.
nameExpr : Expr -> Option (String, Loc)
nameExpr (ELoc loc (EVar x)) = Some (x, loc)
nameExpr (ELoc _ e) = nameExpr e
nameExpr (EDoOrigin _ e) = nameExpr e
-- Bound: every other expression is no bare name.
-- lint-disable-next-line rule-walker-wildcard
nameExpr _ = None

recordPunLabel : Walk -> Expr -> Unit
recordPunLabel w e = match nameExpr e
  Some (f, loc) =>
    pushLoose w (resolveIn w nsField f) f (Some (locWithUriOf w loc)) False
  None => ()

-- alias-qualified `A.f` vs a genuine record field access `record.field`.  The parse
-- wraps the base in a span and the access itself in none, so the name's own token is
-- measured from the end of the base.
walkFieldAccess : Walk ->
  List (List (String, String)) ->
  Loc ->
  Expr ->
  String ->
  Unit
walkFieldAccess w scope curLoc e0 f = match qualifierOf w (peelLoc e0)
  Some q => match qualifiedKeys w [nsVal, nsMethod] q f
    [] => recordMember w (extKey nsVal f) f (exprEnd e0)
    key :: others =>
      recordMember w key f (exprEnd e0)
      match memberToken w f (exprEnd e0)
        Some loc => each (pushOcc w.ctx w.uri loc) others
        None => ()
  None =>
    recordMember w (resolveIn w nsField f) f (exprEnd e0)
    walkExpr w scope curLoc e0

recordMember : Walk -> String -> String -> Option (Int, Int) -> Unit
recordMember w key f end = match memberToken w f end
  None => recordLoose w key f
  Some loc => recordRef w.ctx key w.uri loc

memberToken : Walk -> String -> Option (Int, Int) -> Option Loc
memberToken w f end =
  map
    ((line, col) => Loc w.uri line (col + 1) line (col + 1 + stringLength f))
    end

qualifierOf : Walk -> Expr -> Option String
qualifierOf _ (EVar a) = if headIsUpper a then Some a else None
qualifierOf _ _ = None

peelLoc : Expr -> Expr
peelLoc (ELoc _ e) = peelLoc e
peelLoc (EDoOrigin _ e) = peelLoc e
peelLoc e = e

walkEach : Walk -> List (List (String, String)) -> Loc -> List Expr -> Unit
walkEach w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go (e :: rest) =
      walkExpr w scope curLoc e
      go rest

walkFields : Walk ->
  List (List (String, String)) ->
  Loc ->
  List FieldAssign ->
  Unit
walkFields w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go ((FieldAssign f e) :: rest) =
      match (nameExpr e, e)
        (Some (x, _), _) if x == f =>
          recordPunLabel w e
          walkExpr w scope curLoc e
        -- `a.b = v` parses as `a = { base.a | b = v }`, which writes no access: one
        -- that is written has its place
        (_, ERecordUpdate (EFieldAccess _ _ _) inner _) =>
          recordLoose w (resolveIn w nsField f) f
          go inner
        _ =>
          recordLoose w (resolveIn w nsField f) f
          walkExpr w scope curLoc e
      go rest

walkStmts : Walk -> List (List (String, String)) -> Loc -> List DoStmt -> Unit
walkStmts w scope0 curLoc xs0 = go scope0 xs0
  where
    go _ [] = ()
    go scope ((DoExpr e) :: rest) =
      walkExpr w scope curLoc e
      go scope rest
    -- `x : t <- e` parses as a bind of `x` and a `let` of it at type `t`.
    go scope ((DoBind (PVar x _ _) e) :: (DoLet False False (pat@(PVar y _ _)) (EAnnot (EVar z) ty) _) :: rest)
      | x == y && x == z =
        walkExpr w scope curLoc e
        walkTy w curLoc ty
        go (mkNamedFrame w (patBinders curLoc pat) :: scope) rest
    go scope ((DoBind p e) :: rest) =
      walkPat w curLoc p
      walkExpr w scope curLoc e
      let frame = mkNamedFrame w (patBinders curLoc p)
      go (frame :: scope) rest
    go scope ((DoLet _ isRec p e _) :: rest) =
      walkPat w curLoc p
      let frame = mkNamedFrame w (patBinders curLoc p)
      let rhsScope = if isRec then frame :: scope else scope
      walkExpr w rhsScope curLoc e
      go (frame :: scope) rest
    go scope ((DoAssign x e) :: rest) =
      recordLoose w (localOrValue w scope x) x
      walkExpr w scope curLoc e
      go scope rest

localOrValue : Walk -> List (List (String, String)) -> String -> String
localOrValue w scope n =
  optionOrElse (_ => resolveIn w nsVal n) (lookupScope w.ctx n scope)

walkArms : Walk -> List (List (String, String)) -> Loc -> List Arm -> Unit
walkArms w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go ((Arm pat gs body) :: rest) =
      walkPat w curLoc pat
      let frame = mkNamedFrame w (patBinders curLoc pat)
      let scope1 = frame :: scope
      let scope2 = walkGuards w scope1 curLoc gs
      walkExpr w scope2 curLoc body
      go rest

walkGuardArms : Walk ->
  List (List (String, String)) ->
  Loc ->
  List GuardArm ->
  Unit
walkGuardArms w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go ((GuardArm gs body) :: rest) =
      let scope2 = walkGuards w scope curLoc gs
      walkExpr w scope2 curLoc body
      go rest

-- a guard list threads scope (a `Pat <- e` bind adds binders for later guards).
walkGuards : Walk ->
  List (List (String, String)) ->
  Loc ->
  List Guard ->
  List (List (String, String))
walkGuards w scope0 curLoc xs0 = go scope0 xs0
  where
    go scope [] = scope
    go scope ((GBool e) :: rest) =
      walkExpr w scope curLoc e
      go scope rest
    go scope ((GBind p e) :: rest) =
      walkPat w curLoc p
      walkExpr w scope curLoc e
      let frame = mkNamedFrame w (patBinders curLoc p)
      go (frame :: scope) rest

export
walkBinds : Walk -> List (List (String, String)) -> Loc -> List LetBind -> Unit
walkBinds w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go ((LetBind n clauses _ _) :: rest) =
      recordLaterHeads w scope n clauses
      walkClauses w scope curLoc clauses
      go rest

-- the name token of each clause after the first, which `LetBind` does not locate.
recordLaterHeads : Walk ->
  List (List (String, String)) ->
  String ->
  List FunClause ->
  Unit
recordLaterHeads _ _ _ [] = ()
recordLaterHeads w scope n (_ :: later) =
  let key = localOrValue w scope n
  each (_ => recordLoose w key n) later

export
walkClauses : Walk ->
  List (List (String, String)) ->
  Loc ->
  List FunClause ->
  Unit
walkClauses w scope curLoc xs0 = go xs0
  where
    go [] = ()
    go ((FunClause pats body) :: rest) =
      each (walkPat w curLoc) pats
      let frame = mkNamedFrame w (flatMap (patBinders curLoc) pats)
      walkExpr w (frame :: scope) curLoc body
      go rest

-- A pattern's written types, constructors and field labels.
export
walkPat : Walk -> Loc -> Pat -> Unit
walkPat w curLoc p =
  each (walkTy w curLoc) (patAnnotTys p)
  walkPatNames w p

walkPatNames : Walk -> Pat -> Unit
walkPatNames _ (PVar _ _ _) = ()
walkPatNames _ PWild = ()
walkPatNames _ (PLit _) = ()
walkPatNames _ (PRng _ _ _) = ()
walkPatNames w (PCon c _ ps) =
  recordLoose w (resolveIn w nsCtor c) c
  each (walkPatNames w) ps
walkPatNames w (PCons a b) =
  walkPatNames w a
  walkPatNames w b
walkPatNames w (PTuple ps) = each (walkPatNames w) ps
walkPatNames w (PList ps) = each (walkPatNames w) ps
walkPatNames w (POr ps) = each (walkPatNames w) ps
walkPatNames w (PAs _ _ _ p) = walkPatNames w p
walkPatNames w (PAnn p _) = walkPatNames w p
walkPatNames w (PLoc l (PCon c _ ps)) =
  recordPatHead w l c
  each (walkPatNames w) ps
walkPatNames w (PLoc l (PRec c _ fields _)) =
  recordPatHead w l c
  each (walkFieldPat w) fields
walkPatNames w (PLoc _ p) = walkPatNames w p
walkPatNames w (PRec c _ fields _) =
  recordLoose w (resolveIn w nsCtor c) c
  each (walkFieldPat w) fields

-- A constructor at the head of a pattern, whose place is that of its name.
recordPatHead : Walk -> Loc -> String -> Unit
recordPatHead w loc c =
  recordUse w nsCtor c (endToken (lastSegment c) (locWithUriOf w loc))

-- A punned field `{ x }` is one token for the field and the local it binds.  The
-- position answers for the local, so the field's use is a loose one that says where.
walkFieldPat : Walk -> RecPatField -> Unit
walkFieldPat w (RecPatField f loc _ pat) =
  let key = resolveIn w nsField f
  let token = locWithUriOf w (headToken f loc)
  let known = startLineOf loc > 0
  match pat
    None => pushLoose w key f (if known then Some token else None) False
    Some p =>
      if known then recordRef w.ctx key w.uri token else recordLoose w key f
      walkPatNames w p

export
walkTy : Walk -> Loc -> Ty -> Unit
walkTy w curLoc x0 = go x0
  where
    -- `(,)` is written with no name
    go (TyCon { tyConName = name, tyConLoc = mloc }) = match mloc
      _ if isTupleHead name => ()
      Some l =>
        recordUse w nsTy name (endToken (lastSegment name) (locWithUriOf w l))
      None => recordLoose w (resolveIn w nsTy name) name
    go (TyVar a) = recordInert w a
    go (TyApp a b) =
      go a
      go b
    go (TyFun a b) =
      go a
      go b
    go (TyTuple ts) = walkTys w curLoc ts
    go (TyEffect atoms tails t) =
      each (walkEffect w) atoms
      each (recordInert w) tails
      go t
    go (TyConstrained cs t) =
      each
        (c =>
          recordIfaceMention w c.constraintHead
          walkTys w curLoc c.constraintArgs)
        cs
      go t
    go (TyNamed label t domain) =
      recordInert w label
      each (walkEffect w) (toList domain)
      go t
    go (TyQual t terms _) =
      each (walkTerm w) terms
      go t
    go (TyRow atoms tails _) =
      each (walkEffect w) atoms
      each (recordInert w) tails
    go (TyAuth terms _) = each (walkTerm w) terms

walkEffect : Walk -> EffAtomTy -> Unit
walkEffect w (EffAtomTy { eatLabel, eatLoc, eatParam, ... }) =
  match eatLoc
    None => recordLoose w (resolveIn w nsEffect eatLabel) eatLabel
    Some l =>
      recordUse w nsEffect eatLabel (headToken eatLabel (locWithUriOf w l))
  walkTerm w eatParam

-- The names an effect's parameter is written with: an argument's label, or an axis.
walkTerm : Walk -> EffParamTy -> Unit
walkTerm _ (EPTop | EPLit _ | EPSet _) = ()
walkTerm w (EPIn l _ _) = recordLoose w (resolveIn w nsEffect l) l
walkTerm w (EPName n) = recordInert w n
walkTerm w (p@(EPArg _ _ _ _)) = each (recordInert w) (effParamNames p)
walkTerm w (EPProduct axes) =
  each
    ((axis, value) =>
      recordInert w axis
      walkTerm w value)
    axes

-- A declaration's type parameters, with the kinds written on them.
export
walkTyParams : Walk -> List String -> List (Option KindAnn) -> Unit
walkTyParams w names kinds =
  each (recordInert w) names
  each (walkKind w) (flatMap toList kinds)

walkKind : Walk -> KindAnn -> Unit
walkKind w KindType = recordInert w "Type"
walkKind w KindEffect = recordInert w "Effect"
walkKind w (KindAuthority label _ _ loc) =
  recordInert w "Authority"
  match loc
    Some l => recordUse w nsEffect label (endToken label (locWithUriOf w l))
    None => recordLoose w (resolveIn w nsEffect label) label
walkKind w (KindArrow a b) =
  walkKind w a
  walkKind w b

export
walkTys : Walk -> Loc -> List Ty -> Unit
walkTys w curLoc xs0 = go xs0
  where
    go [] = ()
    go (t :: rest) =
      walkTy w curLoc t
      go rest
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "patAnnotTys" false) (mem "Loc" true) (mem "Ty" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "GuardArm" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "KindAnn" true) (mem "OpPlace" true) (mem "Section" true) (mem "effParamNames" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "takesFields" false))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsVal" false) (mem "nsTy" false) (mem "nsCtor" false) (mem "nsField" false) (mem "nsMethod" false) (mem "nsEffect" false) (mem "mkKey" false) (mem "extKey" false))))
(DUse false (UseGroup ("tools" "refindex_record") ((mem "Walk" false) (mem "lookupScope" false) (mem "recordRef" false) (mem "recordLoose" false) (mem "pushLoose" false) (mem "recordInert" false) (mem "recordUse" false) (mem "pushRef" false) (mem "pushOcc" false) (mem "resolveIn" false) (mem "lookupIn" false) (mem "qualifiedKeys" false) (mem "recordIfaceMention" false) (mem "mkNamedFrame" false) (mem "locWithUriOf" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "headIsUpper" false) (mem "patBinders" false) (mem "letBindSite" false) (mem "endToken" false) (mem "headToken" false) (mem "lastSegment" false) (mem "exprEnd" false) (mem "startLineOf" false) (mem "isTupleHead" false))))
(DTypeSig true "walkExpr" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))) (EVar "e")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))) (EVar "e")))
(DFunDef false "walkExpr" (PWild PWild PWild (PCon "EVar" (PLit (LString "_")))) (ELit LUnit))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EVar" (PVar "n"))) (EIf (EApp (EVar "headIsUpper") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EApp (EApp (EVar "upperNamespace") (EVar "w")) (EVar "n"))) (EVar "n")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "n"))) (EVar "curLoc"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "lookupScope") (EFieldAccess (EVar "w") "ctx")) (EVar "n")) (EVar "scope")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EVar "curLoc"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsVal")) (EVar "n")) (EVar "curLoc")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELam" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "curLoc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELet" PWild (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "pat"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat")))) (DoLet false false (PVar "scope1") (EIf (EVar "isRec") (EBinOp "::" (EVar "frame") (EVar "scope")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "e1"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "e2")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "map") (EApp (EVar "letBindSite") (EVar "curLoc"))) (EVar "binds")))) (DoLet false false (PVar "scope1") (EBinOp "::" (EVar "frame") (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkBinds") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkArms") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "arms")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EFieldAccess" (PVar "e0") (PVar "f") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "walkFieldAccess") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")) (EVar "f")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "walkGuardArms") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "arms")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ERecordCreate" (PVar "name") PWild (PVar "fs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EVariantUpdate" (PVar "con") PWild (PVar "e0") (PVar "fs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "con")) (EApp (EApp (EVar "headToken") (EVar "con")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EMapLit" (PVar "name") PWild))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ESetLit" (PVar "name") (PVar "es"))) (EBlock (DoExpr (EIf (EApp (EApp (EApp (EVar "isRecordBrace") (EVar "w")) (EVar "name")) (EVar "es")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordPunLabel") (EVar "w"))) (EVar "es")))) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "es")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EAsPat" (PVar "x") (PVar "e0"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EBinOp" (PVar "op") PWild PWild (PCon "OpPlace" (PVar "at") PWild)))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "binaryKey") (EVar "op"))) (EVar "at"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EUnOp" (PVar "op") PWild (PCon "OpPlace" (PVar "at") PWild)))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "unaryKey") (EVar "op"))) (EVar "at"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "ESection" (PVar "s")))) (EBlock (DoExpr (EApp (EApp (EVar "recordSection") (EVar "w")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "recordSection" (TyFun (TyCon "Walk") (TyFun (TyCon "Section") (TyCon "Unit"))))
(DFunDef false "recordSection" ((PVar "w") (POr (PCon "SecBare" (PVar "op") (PVar "at")) (PCon "SecRight" (PVar "op") PWild (PVar "at")) (PCon "SecLeft" PWild (PVar "op") (PVar "at")))) (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "binaryKey") (EVar "op"))) (EVar "at")))
(DTypeSig true "binaryKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binaryKey" ((PVar "op")) (EApp (EApp (EApp (EVar "mkKey") (ELit (LString "?op"))) (ELit (LString "binary"))) (EVar "op")))
(DTypeSig true "unaryKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unaryKey" ((PVar "op")) (EApp (EApp (EApp (EVar "mkKey") (ELit (LString "?op"))) (ELit (LString "unary"))) (EVar "op")))
(DTypeSig false "recordOperator" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "recordOperator" ((PVar "w") (PVar "key") (PVar "at")) (EApp (EApp (EApp (EApp (EVar "pushRef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EVar "at")))
(DTypeSig false "upperNamespace" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "upperNamespace" ((PVar "w") (PVar "n")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsCtor")) (EVar "n"))) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsVal")) (EVar "n")))) (EVar "nsVal") (EVar "nsCtor")))
(DTypeSig false "isRecordBrace" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))))
(DFunDef false "isRecordBrace" ((PVar "w") (PVar "name") (PVar "es")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "es"))) (EApp (EApp (EVar "all") (EVar "isNameExpr")) (EVar "es"))) (EApp (EApp (EApp (EVar "option'") (EVar "False")) (EApp (EVar "takesFields") (EFieldAccess (EVar "w") "ctx"))) (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsCtor")) (EVar "name")))))
(DTypeSig false "option'" (TyFun (TyVar "b") (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyVar "b")))))
(DFunDef false "option'" ((PVar "fallback") (PVar "f") (PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "x"))))
(DTypeSig false "isNameExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNameExpr" ((PVar "e")) (EApp (EVar "isSome") (EApp (EVar "nameExpr") (EVar "e"))))
(DTypeSig false "nameExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "nameExpr" ((PCon "ELoc" (PVar "loc") (PCon "EVar" (PVar "x")))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "loc"))))
(DFunDef false "nameExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "nameExpr") (EVar "e")))
(DFunDef false "nameExpr" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "nameExpr") (EVar "e")))
(DFunDef false "nameExpr" (PWild) (EVar "None"))
(DTypeSig false "recordPunLabel" (TyFun (TyCon "Walk") (TyFun (TyCon "Expr") (TyCon "Unit"))))
(DFunDef false "recordPunLabel" ((PVar "w") (PVar "e")) (EMatch (EApp (EVar "nameExpr") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "loc"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f")) (EApp (EVar "Some") (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc")))) (EVar "False"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "walkFieldAccess" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "walkFieldAccess" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "e0") (PVar "f")) (EMatch (EApp (EApp (EVar "qualifierOf") (EVar "w")) (EApp (EVar "peelLoc") (EVar "e0"))) (arm (PCon "Some" (PVar "q")) () (EMatch (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EListLit (EVar "nsVal") (EVar "nsMethod"))) (EVar "q")) (EVar "f")) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EApp (EApp (EVar "extKey") (EVar "nsVal")) (EVar "f"))) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (arm (PCons (PVar "key") (PVar "others")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EVar "key")) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "memberToken") (EVar "w")) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0"))) (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "pushOcc") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "uri")) (EVar "loc"))) (EVar "others"))) (arm (PCon "None") () (ELit LUnit)))))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))))
(DTypeSig false "recordMember" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Unit"))))))
(DFunDef false "recordMember" ((PVar "w") (PVar "key") (PVar "f") (PVar "end")) (EMatch (EApp (EApp (EApp (EVar "memberToken") (EVar "w")) (EVar "f")) (EVar "end")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "f"))) (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EVar "loc")))))
(DTypeSig false "memberToken" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "memberToken" ((PVar "w") (PVar "f") (PVar "end")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EFieldAccess (EVar "w") "uri")) (EVar "line")) (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "line")) (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "f")))))) (EVar "end")))
(DTypeSig false "qualifierOf" (TyFun (TyCon "Walk") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "qualifierOf" (PWild (PCon "EVar" (PVar "a"))) (EIf (EApp (EVar "headIsUpper") (EVar "a")) (EApp (EVar "Some") (EVar "a")) (EVar "None")))
(DFunDef false "qualifierOf" (PWild PWild) (EVar "None"))
(DTypeSig false "peelLoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "peelLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "peelLoc") (EVar "e")))
(DFunDef false "peelLoc" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "peelLoc") (EVar "e")))
(DFunDef false "peelLoc" ((PVar "e")) (EVar "e"))
(DTypeSig false "walkEach" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Unit"))))))
(DFunDef false "walkEach" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "e") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkFields" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit"))))))
(DFunDef false "walkFields" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FieldAssign" (PVar "f") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EMatch (ETuple (EApp (EVar "nameExpr") (EVar "e")) (EVar "e")) (arm (PTuple (PCon "Some" (PTuple (PVar "x") PWild)) PWild) ((GBool (EBinOp "==" (EVar "x") (EVar "f")))) (EBlock (DoExpr (EApp (EApp (EVar "recordPunLabel") (EVar "w")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))))) (arm (PTuple PWild (PCon "ERecordUpdate" (PCon "EFieldAccess" PWild PWild PWild) (PVar "inner") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f"))) (DoExpr (EApp (EVar "go") (EVar "inner"))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkStmts" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Unit"))))))
(DFunDef false "walkStmts" ((PVar "w") (PVar "scope0") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "scope") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoBind" (PCon "PVar" (PVar "x") PWild PWild) (PVar "e")) (PCons (PCon "DoLet" (PCon "False") (PCon "False") (PAs "pat" (PCon "PVar" (PVar "y") PWild PWild)) (PCon "EAnnot" (PCon "EVar" (PVar "z")) (PVar "ty")) PWild) (PVar "rest")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EVar "x") (EVar "z"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat"))) (EVar "scope"))) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "scope") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoLet false false (PVar "rhsScope") (EIf (EVar "isRec") (EBinOp "::" (EVar "frame") (EVar "scope")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "rhsScope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "localOrValue") (EVar "w")) (EVar "scope")) (EVar "x"))) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "localOrValue" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "localOrValue" ((PVar "w") (PVar "scope") (PVar "n")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsVal")) (EVar "n")))) (EApp (EApp (EApp (EVar "lookupScope") (EFieldAccess (EVar "w") "ctx")) (EVar "n")) (EVar "scope"))))
(DTypeSig false "walkArms" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit"))))))
(DFunDef false "walkArms" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "pat"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat")))) (DoLet false false (PVar "scope1") (EBinOp "::" (EVar "frame") (EVar "scope"))) (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuardArms" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Unit"))))))
(DFunDef false "walkGuardArms" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuards" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "walkGuards" ((PVar "w") (PVar "scope0") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PList)) (EVar "scope")) (clause ((PVar "scope") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig true "walkBinds" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit"))))))
(DFunDef false "walkBinds" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLaterHeads") (EVar "w")) (EVar "scope")) (EVar "n")) (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkClauses") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "clauses"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "recordLaterHeads" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit"))))))
(DFunDef false "recordLaterHeads" (PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "recordLaterHeads" ((PVar "w") (PVar "scope") (PVar "n") (PCons PWild (PVar "later"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "localOrValue") (EVar "w")) (EVar "scope")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "each") (ELam (PWild) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "n")))) (EVar "later")))))
(DTypeSig true "walkClauses" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit"))))))
(DFunDef false "walkClauses" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FunClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "curLoc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "walkPat" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyCon "Unit")))))
(DFunDef false "walkPat" ((PVar "w") (PVar "curLoc") (PVar "p")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc"))) (EApp (EVar "patAnnotTys") (EVar "p")))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))))
(DTypeSig false "walkPatNames" (TyFun (TyCon "Walk") (TyFun (TyCon "Pat") (TyCon "Unit"))))
(DFunDef false "walkPatNames" (PWild (PCon "PVar" PWild PWild PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PWild")) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PLit" PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PRng" PWild PWild PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsCtor")) (EVar "c"))) (EVar "c"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PCons" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "b")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PAnn" (PVar "p") PWild)) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" (PVar "l") (PCon "PCon" (PVar "c") PWild (PVar "ps")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordPatHead") (EVar "w")) (EVar "l")) (EVar "c"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" (PVar "l") (PCon "PRec" (PVar "c") PWild (PVar "fields") PWild))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordPatHead") (EVar "w")) (EVar "l")) (EVar "c"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkFieldPat") (EVar "w"))) (EVar "fields")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PRec" (PVar "c") PWild (PVar "fields") PWild)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsCtor")) (EVar "c"))) (EVar "c"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkFieldPat") (EVar "w"))) (EVar "fields")))))
(DTypeSig false "recordPatHead" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "recordPatHead" ((PVar "w") (PVar "loc") (PVar "c")) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "c")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "c"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc")))))
(DTypeSig false "walkFieldPat" (TyFun (TyCon "Walk") (TyFun (TyCon "RecPatField") (TyCon "Unit"))))
(DFunDef false "walkFieldPat" ((PVar "w") (PCon "RecPatField" (PVar "f") (PVar "loc") PWild (PVar "pat"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (DoLet false false (PVar "token") (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EApp (EApp (EVar "headToken") (EVar "f")) (EVar "loc")))) (DoLet false false (PVar "known") (EBinOp ">" (EApp (EVar "startLineOf") (EVar "loc")) (ELit (LInt 0)))) (DoExpr (EMatch (EVar "pat") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "f")) (EIf (EVar "known") (EApp (EVar "Some") (EVar "token")) (EVar "None"))) (EVar "False"))) (arm (PCon "Some" (PVar "p")) () (EBlock (DoExpr (EIf (EVar "known") (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EVar "token")) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "f")))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))))))))
(DTypeSig true "walkTy" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "Ty") (TyCon "Unit")))))
(DFunDef false "walkTy" ((PVar "w") (PVar "curLoc") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PRec "TyCon" ((rf "tyConName" (PVar "name")) (rf "tyConLoc" (PVar "mloc"))) false)) (EMatch (EVar "mloc") (arm PWild ((GBool (EApp (EVar "isTupleHead") (EVar "name")))) (ELit LUnit)) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "name"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "name"))) (EVar "name"))))) (clause ((PCon "TyVar" (PVar "a"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "a"))) (clause ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "curLoc")) (EVar "ts"))) (clause ((PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkEffect") (EVar "w"))) (EVar "atoms"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "tails"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "c")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "c") "constraintHead"))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "curLoc")) (EFieldAccess (EVar "c") "constraintArgs")))))) (EVar "cs"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyNamed" (PVar "label") (PVar "t") (PVar "domain"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkEffect") (EVar "w"))) (EApp (EVar "toList") (EVar "domain")))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyQual" (PVar "t") (PVar "terms") PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkTerm") (EVar "w"))) (EVar "terms"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyRow" (PVar "atoms") (PVar "tails") PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkEffect") (EVar "w"))) (EVar "atoms"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "tails"))))) (clause ((PCon "TyAuth" (PVar "terms") PWild)) (EApp (EApp (EVar "each") (EApp (EVar "walkTerm") (EVar "w"))) (EVar "terms"))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "walkEffect" (TyFun (TyCon "Walk") (TyFun (TyCon "EffAtomTy") (TyCon "Unit"))))
(DFunDef false "walkEffect" ((PVar "w") (PRec "EffAtomTy" ((rf "eatLabel" None) (rf "eatLoc" None) (rf "eatParam" None)) true)) (EBlock (DoExpr (EMatch (EVar "eatLoc") (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "eatLabel"))) (EVar "eatLabel"))) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsEffect")) (EVar "eatLabel")) (EApp (EApp (EVar "headToken") (EVar "eatLabel")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))))) (DoExpr (EApp (EApp (EVar "walkTerm") (EVar "w")) (EVar "eatParam")))))
(DTypeSig false "walkTerm" (TyFun (TyCon "Walk") (TyFun (TyCon "EffParamTy") (TyCon "Unit"))))
(DFunDef false "walkTerm" (PWild (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild))) (ELit LUnit))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPIn" (PVar "l") PWild PWild)) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "l"))) (EVar "l")))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "n")))
(DFunDef false "walkTerm" ((PVar "w") (PAs "p" (PCon "EPArg" PWild PWild PWild PWild))) (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EApp (EVar "effParamNames") (EVar "p"))))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "axis") (PVar "value"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "axis"))) (DoExpr (EApp (EApp (EVar "walkTerm") (EVar "w")) (EVar "value")))))) (EVar "axes")))
(DTypeSig true "walkTyParams" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Unit")))))
(DFunDef false "walkTyParams" ((PVar "w") (PVar "names") (PVar "kinds")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "names"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkKind") (EVar "w"))) (EApp (EApp (EVar "flatMap") (EVar "toList")) (EVar "kinds"))))))
(DTypeSig false "walkKind" (TyFun (TyCon "Walk") (TyFun (TyCon "KindAnn") (TyCon "Unit"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindType")) (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Type"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindEffect")) (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Effect"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindAuthority" (PVar "label") PWild PWild (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Authority")))) (DoExpr (EMatch (EVar "loc") (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsEffect")) (EVar "label")) (EApp (EApp (EVar "endToken") (EVar "label")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "label"))) (EVar "label")))))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "walkKind") (EVar "w")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "walkKind") (EVar "w")) (EVar "b")))))
(DTypeSig true "walkTys" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit")))))
(DFunDef false "walkTys" ((PVar "w") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "t") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "patAnnotTys" false) (mem "Loc" true) (mem "Ty" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "GuardArm" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "KindAnn" true) (mem "OpPlace" true) (mem "Section" true) (mem "effParamNames" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "takesFields" false))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsVal" false) (mem "nsTy" false) (mem "nsCtor" false) (mem "nsField" false) (mem "nsMethod" false) (mem "nsEffect" false) (mem "mkKey" false) (mem "extKey" false))))
(DUse false (UseGroup ("tools" "refindex_record") ((mem "Walk" false) (mem "lookupScope" false) (mem "recordRef" false) (mem "recordLoose" false) (mem "pushLoose" false) (mem "recordInert" false) (mem "recordUse" false) (mem "pushRef" false) (mem "pushOcc" false) (mem "resolveIn" false) (mem "lookupIn" false) (mem "qualifiedKeys" false) (mem "recordIfaceMention" false) (mem "mkNamedFrame" false) (mem "locWithUriOf" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "headIsUpper" false) (mem "patBinders" false) (mem "letBindSite" false) (mem "endToken" false) (mem "headToken" false) (mem "lastSegment" false) (mem "exprEnd" false) (mem "startLineOf" false) (mem "isTupleHead" false))))
(DTypeSig true "walkExpr" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))) (EVar "e")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") PWild (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))) (EVar "e")))
(DFunDef false "walkExpr" (PWild PWild PWild (PCon "EVar" (PLit (LString "_")))) (ELit LUnit))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EVar" (PVar "n"))) (EIf (EApp (EVar "headIsUpper") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EApp (EApp (EVar "upperNamespace") (EVar "w")) (EVar "n"))) (EVar "n")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "n"))) (EVar "curLoc"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "lookupScope") (EFieldAccess (EVar "w") "ctx")) (EVar "n")) (EVar "scope")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EVar "curLoc"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsVal")) (EVar "n")) (EVar "curLoc")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELam" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "curLoc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELet" PWild (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "pat"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat")))) (DoLet false false (PVar "scope1") (EIf (EVar "isRec") (EBinOp "::" (EVar "frame") (EVar "scope")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "e1"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "e2")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EMethodRef "map") (EApp (EVar "letBindSite") (EVar "curLoc"))) (EVar "binds")))) (DoLet false false (PVar "scope1") (EBinOp "::" (EVar "frame") (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkBinds") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "body")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkArms") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "arms")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EFieldAccess" (PVar "e0") (PVar "f") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "walkFieldAccess") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")) (EVar "f")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "walkStmts") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "stmts")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "walkGuardArms") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "arms")))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ERecordCreate" (PVar "name") PWild (PVar "fs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") PWild)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EVariantUpdate" (PVar "con") PWild (PVar "e0") (PVar "fs"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "con")) (EApp (EApp (EVar "headToken") (EVar "con")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkFields") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "fs")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EMapLit" (PVar "name") PWild))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "ESetLit" (PVar "name") (PVar "es"))) (EBlock (DoExpr (EIf (EApp (EApp (EApp (EVar "isRecordBrace") (EVar "w")) (EVar "name")) (EVar "es")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordPunLabel") (EVar "w"))) (EVar "es")))) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "headToken") (EVar "name")) (EVar "curLoc"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "es")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PCon "EAsPat" (PVar "x") (PVar "e0"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EBinOp" (PVar "op") PWild PWild (PCon "OpPlace" (PVar "at") PWild)))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "binaryKey") (EVar "op"))) (EVar "at"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "EUnOp" (PVar "op") PWild (PCon "OpPlace" (PVar "at") PWild)))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "unaryKey") (EVar "op"))) (EVar "at"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PAs "e" (PCon "ESection" (PVar "s")))) (EBlock (DoExpr (EApp (EApp (EVar "recordSection") (EVar "w")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))))
(DFunDef false "walkExpr" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "walkEach") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "recordSection" (TyFun (TyCon "Walk") (TyFun (TyCon "Section") (TyCon "Unit"))))
(DFunDef false "recordSection" ((PVar "w") (POr (PCon "SecBare" (PVar "op") (PVar "at")) (PCon "SecRight" (PVar "op") PWild (PVar "at")) (PCon "SecLeft" PWild (PVar "op") (PVar "at")))) (EApp (EApp (EApp (EVar "recordOperator") (EVar "w")) (EApp (EVar "binaryKey") (EVar "op"))) (EVar "at")))
(DTypeSig true "binaryKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binaryKey" ((PVar "op")) (EApp (EApp (EApp (EVar "mkKey") (ELit (LString "?op"))) (ELit (LString "binary"))) (EVar "op")))
(DTypeSig true "unaryKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unaryKey" ((PVar "op")) (EApp (EApp (EApp (EVar "mkKey") (ELit (LString "?op"))) (ELit (LString "unary"))) (EVar "op")))
(DTypeSig false "recordOperator" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "recordOperator" ((PVar "w") (PVar "key") (PVar "at")) (EApp (EApp (EApp (EApp (EVar "pushRef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EVar "at")))
(DTypeSig false "upperNamespace" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "upperNamespace" ((PVar "w") (PVar "n")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsCtor")) (EVar "n"))) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsVal")) (EVar "n")))) (EVar "nsVal") (EVar "nsCtor")))
(DTypeSig false "isRecordBrace" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))))
(DFunDef false "isRecordBrace" ((PVar "w") (PVar "name") (PVar "es")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "es"))) (EApp (EApp (EDictApp "all") (EVar "isNameExpr")) (EVar "es"))) (EApp (EApp (EApp (EVar "option'") (EVar "False")) (EApp (EVar "takesFields") (EFieldAccess (EVar "w") "ctx"))) (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "nsCtor")) (EVar "name")))))
(DTypeSig false "option'" (TyFun (TyVar "b") (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyVar "b")))))
(DFunDef false "option'" ((PVar "fallback") (PVar "f") (PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "x"))))
(DTypeSig false "isNameExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNameExpr" ((PVar "e")) (EApp (EVar "isSome") (EApp (EVar "nameExpr") (EVar "e"))))
(DTypeSig false "nameExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "nameExpr" ((PCon "ELoc" (PVar "loc") (PCon "EVar" (PVar "x")))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "loc"))))
(DFunDef false "nameExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "nameExpr") (EVar "e")))
(DFunDef false "nameExpr" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "nameExpr") (EVar "e")))
(DFunDef false "nameExpr" (PWild) (EVar "None"))
(DTypeSig false "recordPunLabel" (TyFun (TyCon "Walk") (TyFun (TyCon "Expr") (TyCon "Unit"))))
(DFunDef false "recordPunLabel" ((PVar "w") (PVar "e")) (EMatch (EApp (EVar "nameExpr") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "loc"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f")) (EApp (EVar "Some") (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc")))) (EVar "False"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "walkFieldAccess" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "walkFieldAccess" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "e0") (PVar "f")) (EMatch (EApp (EApp (EVar "qualifierOf") (EVar "w")) (EApp (EVar "peelLoc") (EVar "e0"))) (arm (PCon "Some" (PVar "q")) () (EMatch (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EListLit (EVar "nsVal") (EVar "nsMethod"))) (EVar "q")) (EVar "f")) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EApp (EApp (EVar "extKey") (EVar "nsVal")) (EVar "f"))) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (arm (PCons (PVar "key") (PVar "others")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EVar "key")) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "memberToken") (EVar "w")) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0"))) (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "pushOcc") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "uri")) (EVar "loc"))) (EVar "others"))) (arm (PCon "None") () (ELit LUnit)))))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordMember") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f")) (EApp (EVar "exprEnd") (EVar "e0")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e0")))))))
(DTypeSig false "recordMember" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Unit"))))))
(DFunDef false "recordMember" ((PVar "w") (PVar "key") (PVar "f") (PVar "end")) (EMatch (EApp (EApp (EApp (EVar "memberToken") (EVar "w")) (EVar "f")) (EVar "end")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "f"))) (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EVar "loc")))))
(DTypeSig false "memberToken" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "memberToken" ((PVar "w") (PVar "f") (PVar "end")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EFieldAccess (EVar "w") "uri")) (EVar "line")) (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "line")) (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "f")))))) (EVar "end")))
(DTypeSig false "qualifierOf" (TyFun (TyCon "Walk") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "qualifierOf" (PWild (PCon "EVar" (PVar "a"))) (EIf (EApp (EVar "headIsUpper") (EVar "a")) (EApp (EVar "Some") (EVar "a")) (EVar "None")))
(DFunDef false "qualifierOf" (PWild PWild) (EVar "None"))
(DTypeSig false "peelLoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "peelLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "peelLoc") (EVar "e")))
(DFunDef false "peelLoc" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "peelLoc") (EVar "e")))
(DFunDef false "peelLoc" ((PVar "e")) (EVar "e"))
(DTypeSig false "walkEach" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Unit"))))))
(DFunDef false "walkEach" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "e") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkFields" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit"))))))
(DFunDef false "walkFields" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FieldAssign" (PVar "f") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EMatch (ETuple (EApp (EVar "nameExpr") (EVar "e")) (EVar "e")) (arm (PTuple (PCon "Some" (PTuple (PVar "x") PWild)) PWild) ((GBool (EBinOp "==" (EVar "x") (EVar "f")))) (EBlock (DoExpr (EApp (EApp (EVar "recordPunLabel") (EVar "w")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))))) (arm (PTuple PWild (PCon "ERecordUpdate" (PCon "EFieldAccess" PWild PWild PWild) (PVar "inner") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f"))) (DoExpr (EApp (EVar "go") (EVar "inner"))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkStmts" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Unit"))))))
(DFunDef false "walkStmts" ((PVar "w") (PVar "scope0") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "scope") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoBind" (PCon "PVar" (PVar "x") PWild PWild) (PVar "e")) (PCons (PCon "DoLet" (PCon "False") (PCon "False") (PAs "pat" (PCon "PVar" (PVar "y") PWild PWild)) (PCon "EAnnot" (PCon "EVar" (PVar "z")) (PVar "ty")) PWild) (PVar "rest")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EVar "x") (EVar "z"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat"))) (EVar "scope"))) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "scope") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoLet false false (PVar "rhsScope") (EIf (EVar "isRec") (EBinOp "::" (EVar "frame") (EVar "scope")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "rhsScope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "localOrValue") (EVar "w")) (EVar "scope")) (EVar "x"))) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "localOrValue" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "localOrValue" ((PVar "w") (PVar "scope") (PVar "n")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsVal")) (EVar "n")))) (EApp (EApp (EApp (EVar "lookupScope") (EFieldAccess (EVar "w") "ctx")) (EVar "n")) (EVar "scope"))))
(DTypeSig false "walkArms" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit"))))))
(DFunDef false "walkArms" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "pat"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "pat")))) (DoLet false false (PVar "scope1") (EBinOp "::" (EVar "frame") (EVar "scope"))) (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope1")) (EVar "curLoc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuardArms" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Unit"))))))
(DFunDef false "walkGuardArms" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "scope2") (EApp (EApp (EApp (EApp (EVar "walkGuards") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope2")) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "walkGuards" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "walkGuards" ((PVar "w") (PVar "scope0") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PList)) (EVar "scope")) (clause ((PVar "scope") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "go") (EVar "scope")) (EVar "rest"))))) (clause ((PVar "scope") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "e"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EVar "patBinders") (EVar "curLoc")) (EVar "p")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig true "walkBinds" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit"))))))
(DFunDef false "walkBinds" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLaterHeads") (EVar "w")) (EVar "scope")) (EVar "n")) (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkClauses") (EVar "w")) (EVar "scope")) (EVar "curLoc")) (EVar "clauses"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "recordLaterHeads" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit"))))))
(DFunDef false "recordLaterHeads" (PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "recordLaterHeads" ((PVar "w") (PVar "scope") (PVar "n") (PCons PWild (PVar "later"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "localOrValue") (EVar "w")) (EVar "scope")) (EVar "n"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam (PWild) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "n")))) (EVar "later")))))
(DTypeSig true "walkClauses" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit"))))))
(DFunDef false "walkClauses" ((PVar "w") (PVar "scope") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FunClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkPat") (EVar "w")) (EVar "curLoc"))) (EVar "pats"))) (DoLet false false (PVar "frame") (EApp (EApp (EVar "mkNamedFrame") (EVar "w")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "curLoc"))) (EVar "pats")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walkExpr") (EVar "w")) (EBinOp "::" (EVar "frame") (EVar "scope"))) (EVar "curLoc")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "walkPat" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyCon "Unit")))))
(DFunDef false "walkPat" ((PVar "w") (PVar "curLoc") (PVar "p")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc"))) (EApp (EVar "patAnnotTys") (EVar "p")))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))))
(DTypeSig false "walkPatNames" (TyFun (TyCon "Walk") (TyFun (TyCon "Pat") (TyCon "Unit"))))
(DFunDef false "walkPatNames" (PWild (PCon "PVar" PWild PWild PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PWild")) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PLit" PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" (PWild (PCon "PRng" PWild PWild PWild)) (ELit LUnit))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsCtor")) (EVar "c"))) (EVar "c"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PCons" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "b")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PAnn" (PVar "p") PWild)) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" (PVar "l") (PCon "PCon" (PVar "c") PWild (PVar "ps")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordPatHead") (EVar "w")) (EVar "l")) (EVar "c"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkPatNames") (EVar "w"))) (EVar "ps")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" (PVar "l") (PCon "PRec" (PVar "c") PWild (PVar "fields") PWild))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordPatHead") (EVar "w")) (EVar "l")) (EVar "c"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkFieldPat") (EVar "w"))) (EVar "fields")))))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))
(DFunDef false "walkPatNames" ((PVar "w") (PCon "PRec" (PVar "c") PWild (PVar "fields") PWild)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsCtor")) (EVar "c"))) (EVar "c"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkFieldPat") (EVar "w"))) (EVar "fields")))))
(DTypeSig false "recordPatHead" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "recordPatHead" ((PVar "w") (PVar "loc") (PVar "c")) (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsCtor")) (EVar "c")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "c"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc")))))
(DTypeSig false "walkFieldPat" (TyFun (TyCon "Walk") (TyFun (TyCon "RecPatField") (TyCon "Unit"))))
(DFunDef false "walkFieldPat" ((PVar "w") (PCon "RecPatField" (PVar "f") (PVar "loc") PWild (PVar "pat"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsField")) (EVar "f"))) (DoLet false false (PVar "token") (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EApp (EApp (EVar "headToken") (EVar "f")) (EVar "loc")))) (DoLet false false (PVar "known") (EBinOp ">" (EApp (EVar "startLineOf") (EVar "loc")) (ELit (LInt 0)))) (DoExpr (EMatch (EVar "pat") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "f")) (EIf (EVar "known") (EApp (EVar "Some") (EVar "token")) (EVar "None"))) (EVar "False"))) (arm (PCon "Some" (PVar "p")) () (EBlock (DoExpr (EIf (EVar "known") (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EVar "token")) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EVar "key")) (EVar "f")))) (DoExpr (EApp (EApp (EVar "walkPatNames") (EVar "w")) (EVar "p")))))))))
(DTypeSig true "walkTy" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyCon "Ty") (TyCon "Unit")))))
(DFunDef false "walkTy" ((PVar "w") (PVar "curLoc") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PRec "TyCon" ((rf "tyConName" (PVar "name")) (rf "tyConLoc" (PVar "mloc"))) false)) (EMatch (EVar "mloc") (arm PWild ((GBool (EApp (EVar "isTupleHead") (EVar "name")))) (ELit LUnit)) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsTy")) (EVar "name")) (EApp (EApp (EVar "endToken") (EApp (EVar "lastSegment") (EVar "name"))) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsTy")) (EVar "name"))) (EVar "name"))))) (clause ((PCon "TyVar" (PVar "a"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "a"))) (clause ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "curLoc")) (EVar "ts"))) (clause ((PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkEffect") (EVar "w"))) (EVar "atoms"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "tails"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "c")) (EBlock (DoExpr (EApp (EApp (EVar "recordIfaceMention") (EVar "w")) (EFieldAccess (EVar "c") "constraintHead"))) (DoExpr (EApp (EApp (EApp (EVar "walkTys") (EVar "w")) (EVar "curLoc")) (EFieldAccess (EVar "c") "constraintArgs")))))) (EVar "cs"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyNamed" (PVar "label") (PVar "t") (PVar "domain"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkEffect") (EVar "w"))) (EApp (EMethodRef "toList") (EVar "domain")))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyQual" (PVar "t") (PVar "terms") PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkTerm") (EVar "w"))) (EVar "terms"))) (DoExpr (EApp (EVar "go") (EVar "t"))))) (clause ((PCon "TyRow" (PVar "atoms") (PVar "tails") PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkEffect") (EVar "w"))) (EVar "atoms"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "tails"))))) (clause ((PCon "TyAuth" (PVar "terms") PWild)) (EApp (EApp (EDictApp "each") (EApp (EVar "walkTerm") (EVar "w"))) (EVar "terms"))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "walkEffect" (TyFun (TyCon "Walk") (TyFun (TyCon "EffAtomTy") (TyCon "Unit"))))
(DFunDef false "walkEffect" ((PVar "w") (PRec "EffAtomTy" ((rf "eatLabel" None) (rf "eatLoc" None) (rf "eatParam" None)) true)) (EBlock (DoExpr (EMatch (EVar "eatLoc") (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "eatLabel"))) (EVar "eatLabel"))) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsEffect")) (EVar "eatLabel")) (EApp (EApp (EVar "headToken") (EVar "eatLabel")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))))) (DoExpr (EApp (EApp (EVar "walkTerm") (EVar "w")) (EVar "eatParam")))))
(DTypeSig false "walkTerm" (TyFun (TyCon "Walk") (TyFun (TyCon "EffParamTy") (TyCon "Unit"))))
(DFunDef false "walkTerm" (PWild (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild))) (ELit LUnit))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPIn" (PVar "l") PWild PWild)) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "l"))) (EVar "l")))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "n")))
(DFunDef false "walkTerm" ((PVar "w") (PAs "p" (PCon "EPArg" PWild PWild PWild PWild))) (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EApp (EVar "effParamNames") (EVar "p"))))
(DFunDef false "walkTerm" ((PVar "w") (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "axis") (PVar "value"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (EVar "axis"))) (DoExpr (EApp (EApp (EVar "walkTerm") (EVar "w")) (EVar "value")))))) (EVar "axes")))
(DTypeSig true "walkTyParams" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Unit")))))
(DFunDef false "walkTyParams" ((PVar "w") (PVar "names") (PVar "kinds")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordInert") (EVar "w"))) (EVar "names"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkKind") (EVar "w"))) (EApp (EApp (EDictApp "flatMap") (EMethodRef "toList")) (EVar "kinds"))))))
(DTypeSig false "walkKind" (TyFun (TyCon "Walk") (TyFun (TyCon "KindAnn") (TyCon "Unit"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindType")) (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Type"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindEffect")) (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Effect"))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindAuthority" (PVar "label") PWild PWild (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "recordInert") (EVar "w")) (ELit (LString "Authority")))) (DoExpr (EMatch (EVar "loc") (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "recordUse") (EVar "w")) (EVar "nsEffect")) (EVar "label")) (EApp (EApp (EVar "endToken") (EVar "label")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "l"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsEffect")) (EVar "label"))) (EVar "label")))))))
(DFunDef false "walkKind" ((PVar "w") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "walkKind") (EVar "w")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "walkKind") (EVar "w")) (EVar "b")))))
(DTypeSig true "walkTys" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit")))))
(DFunDef false "walkTys" ((PVar "w") (PVar "curLoc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "t") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkTy") (EVar "w")) (EVar "curLoc")) (EVar "t"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
