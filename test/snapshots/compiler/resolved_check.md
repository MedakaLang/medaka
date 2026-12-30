# META
source_lines=623
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolved_check.mdk — the scope invariants of a stamped tree.
--
-- Resolve's stamp walk (`stampExpr`, compiler/frontend/resolve_stamp.mdk) turns an
-- `EVar` that a local binder holds into `ERef n (Local b)`, and one that no local
-- binder holds but a top-level binder or the module's scope does into
-- `ERef n (Global i)`.  This module reads a stamped body back against the same
-- scoping rules and reports where the tree breaks them:
--
--   * a `Local b` whose `b` is not the innermost binder of its spelling in scope;
--   * a `Global` stamp on a name a local binder in scope holds;
--   * an `EVar` that spells a name a local binder in scope holds (the walk
--     should have stamped it);
--   * two binders of one scope that share a `BinderId`.  The alternatives of an
--     or-pattern share ids by construction, so a scope contributes the binders
--     of each pattern's first alternative only (`patBinders`);
--   * a `Global i` whose `i` no declaration of the module graph provides, in
--     the namespace `i` says, or whose spelling the typechecker took the type of
--     from another declaration than `i` (`globalFaults`).  Both are the caller's
--     judgment (`GlobalStanding`), so this module reads no scope;
--   * an `EVar` no local binder holds (clause 1).  In a module resolve accepted
--     every variable occurrence names a declaration, so the stamp leaves none:
--     a top-level binder of the module, a constructor, and an imported,
--     prelude, runtime-catalog, generated, qualified or own-method value is
--     `Global`, in core's own tree too.  A module resolve rejected keeps the
--     `EVar` its error names, so the caller drops this fault there
--     (`clauseOneIn`);
--   * a head left `OriginUnresolved` (clause 1's origin half): a constructor
--     or record head of a pattern, a record construction or a variant update,
--     a type head, an interface occurrence or an effect label.  In a module
--     resolve accepted every one names a declaration its scope binds, and
--     resolve's stamp wrote that declaration's module there.  The body walk
--     below checks the heads of a body as it reaches them; `declOriginFaults`
--     checks the ones a declaration writes outside its bodies.

import frontend.ast.{
  implIfaceLoc,
  Arm(..),
  BinderId(..),
  Constraint,
  Decl(..),
  DoStmt(..),
  EffAtomTy,
  Expr(..),
  FunClause(..),
  Guard(..),
  GuardArm(..),
  Ident(..),
  IfaceMethod(..),
  KindAnn(..),
  LetBind(..),
  Loc,
  NameRef(..),
  Ns(..),
  Pat(..),
  PropParam(..),
  RecPatField(..),
  Require,
  Super,
  Ty(..),
  TyConOrigin(..),
  identModule,
  patBinders,
  variantFieldTys,
}
import frontend.ast_walk.{BodyOwner(..), DeclBody(..), childExprs, declBodies}
import support.ordmap.{
  OrdMap, omEmpty, omFromPairs, omHasKey, omInsert, omLookup
}
import support.util.{reverseL}

-- A violated scope invariant, with the span of the nearest enclosing `ELoc`
-- where the tree has one.
public export data RefFault =
  | DanglingLocal String BinderId (Option Loc)
  | UnstampedLocal String (Option Loc)
  | ShadowedGlobal String (Option Loc)
  | SharedBinder String BinderId (Option Loc)
  | UndeclaredGlobal String Ident (Option Loc)
  | MissuppliedGlobal String Ident (Option Loc)
  | UnresolvedName String (Option String) (Option Loc)
  | UnresolvedOrigin String String (Option String) (Option Loc)

-- The text a diagnostic carries for [f].
export
refFaultMessage : RefFault -> String
refFaultMessage (DanglingLocal n (BinderId _ i) _) =
  "internal error: the stamped reference `\{n}` names binder #\{intToString i}, which is not the innermost binder of that name in scope"
refFaultMessage (UnstampedLocal n _) =
  "internal error: the variable `\{n}` is held by a local binder in scope but was left unstamped"
refFaultMessage (ShadowedGlobal n _) =
  "internal error: the reference `\{n}` was stamped as a top-level name but a local binder in scope holds it"
refFaultMessage (SharedBinder n (BinderId _ i) _) =
  "internal error: two binders of one scope (`\{n}` among them) share binder #\{intToString i}"
refFaultMessage (UndeclaredGlobal n (i@(Ident ns _ m)) _) =
  "internal error: the stamped reference `\{n}` names the \{nsLabel ns} `\{m}` of module `\{identModule i}`, which no declaration of the module graph provides"
refFaultMessage (MissuppliedGlobal n (i@(Ident ns _ m)) _) =
  "internal error: the reference `\{n}` names the \{nsLabel ns} `\{m}` of module `\{identModule i}`, but the imports did not supply its type from that declaration"
refFaultMessage (UnresolvedName n m _) =
  "internal error: the variable `\{n}` was left unresolved in module `\{moduleLabel m}`, which resolve accepted"
refFaultMessage (UnresolvedOrigin what n m _) =
  "internal error: the \{what} `\{n}` was left with no declaring module in module `\{moduleLabel m}`, which resolve accepted"

-- The module a fault reports under: the one `clauseOneIn` named, else core, which
-- the prelude pass and the test drivers never name; the id `""` is core's too.
moduleLabel : Option String -> String
moduleLabel (Some m)
  | m /= "" = m
moduleLabel _ = "core"

nsLabel : Ns -> String
nsLabel NsValue = "value"
nsLabel NsMethod = "interface method"
nsLabel NsCtor = "constructor"
nsLabel _ = "name"

-- The span [f] is reported at, when the tree had one.
export
refFaultLoc : RefFault -> Option Loc
refFaultLoc (DanglingLocal _ _ l) = l
refFaultLoc (UnstampedLocal _ l) = l
refFaultLoc (ShadowedGlobal _ l) = l
refFaultLoc (SharedBinder _ _ l) = l
refFaultLoc (UndeclaredGlobal _ _ l) = l
refFaultLoc (MissuppliedGlobal _ _ l) = l
refFaultLoc (UnresolvedName _ _ l) = l
refFaultLoc (UnresolvedOrigin _ _ _ l) = l

-- [faults] as module [m] reports them.  Clause 1 holds for a module resolve
-- accepted: when [accepted] is `False` its clause-1 faults are dropped, otherwise
-- they name [m].
export
clauseOneIn : String -> Bool -> List RefFault -> List RefFault
clauseOneIn _ _ [] = []
clauseOneIn m accepted faults = flatMap (clauseOneFault m accepted) faults

clauseOneFault : String -> Bool -> RefFault -> List RefFault
clauseOneFault m accepted (UnresolvedName n _ l) =
  if accepted then [UnresolvedName n (Some m) l] else []
clauseOneFault m accepted (UnresolvedOrigin what n _ l) =
  if accepted then [UnresolvedOrigin what n (Some m) l] else []
clauseOneFault _ _ f = [f]

-- The faults of every expression body a declaration holds.
export
localRefFaults : Decl -> List RefFault
localRefFaults d = reverseL (bodiesFaults (declBodies d) [])

-- The faults of one clause: its parameters bind over its body.
export
clauseRefFaults : List Pat -> Expr -> List RefFault
clauseRefFaults ps body = reverseL (paramsFaults ps noScope None body [])

-- How a stamped reference stands in the module graph: its declaration is there and
-- supplied its type, no declaration is there, or another one supplied the type.
public export data GlobalStanding =
  | Stands
  | Undeclared
  | Missupplied
  deriving (Eq, Debug)

-- The clause-3 faults of every expression body a declaration holds: each spelling
-- of a `Global i` that [standing] does not answer `Stands` for.
export
localGlobalFaults : (String -> Ident -> GlobalStanding) -> Decl -> List RefFault
localGlobalFaults standing d =
  reverseL (bodiesGlobalFaults standing (declBodies d) [])

-- The clause-3 faults of one clause body.
export
clauseGlobalFaults : (String -> Ident -> GlobalStanding) ->
  Expr ->
  List RefFault
clauseGlobalFaults standing body = reverseL (globalFaults standing None body [])

bodiesGlobalFaults : (String -> Ident -> GlobalStanding) ->
  List DeclBody ->
  List RefFault ->
  List RefFault
bodiesGlobalFaults _ [] acc = acc
bodiesGlobalFaults standing ((DeclBody _ body) :: rest) acc =
  bodiesGlobalFaults standing rest (globalFaults standing None body acc)

-- Faults are consed onto [acc], so a caller reverses once at the end.  The
-- walk reads no scope: a `Global` is checked wherever it stands.
globalFaults : (String -> Ident -> GlobalStanding) ->
  Option Loc ->
  Expr ->
  List RefFault ->
  List RefFault
globalFaults standing loc0 e0 acc0 = go loc0 e0 acc0
  where
    go loc (ERef n (Global i)) acc = checkGlobal loc n i acc
    go loc (EMethodAt n (Global i) _) acc = checkGlobal loc n i acc
    go loc (EDictAt n (Global i) _) acc = checkGlobal loc n i acc
    go _ (ELoc l e) acc = go (Some l) e acc
    go loc e acc = goAll loc (childExprs e) acc
    checkGlobal loc n i acc = match standing n i
      Stands => acc
      Undeclared => UndeclaredGlobal n i loc :: acc
      Missupplied => MissuppliedGlobal n i loc :: acc
    goAll _ [] acc = acc
    goAll loc (x :: rest) acc = goAll loc rest (go loc x acc)

-- Every binder in scope: the latest ones innermost first, with their count, then
-- the innermost of each name among the older ones.  Most bodies hold a handful of
-- binders, for which a cons per binder and a scan per reference allocate less than a
-- persistent map; `scopeRun` bounds that scan in a body that holds many.
data Scope = Scope Int (List (String, BinderId)) (OrdMap BinderId)

noScope : Scope
noScope = Scope 0 [] omEmpty

scopeRun : Int
scopeRun = 32

bindIn : (String, BinderId) -> Scope -> Scope
bindIn nb (Scope k recent older)
  | k < scopeRun = Scope (k + 1) (nb :: recent) older
  | otherwise = Scope 1 [nb] (omFromPairs (reverseL recent) older)

innermost : String -> Scope -> Option BinderId
innermost n (Scope _ recent older) = go recent
  where
    go [] = omLookup n older
    go ((m, b) :: rest) = if n == m then Some b else go rest

holdsName : String -> Scope -> Bool
holdsName n sc = isSome (innermost n sc)

-- Whether [b] is the innermost binder of [n], the one a read must name.
holdsBinder : String -> BinderId -> Scope -> Bool
holdsBinder n b sc = match innermost n sc
  Some c => b == c
  None => False

bodiesFaults : List DeclBody -> List RefFault -> List RefFault
bodiesFaults [] acc = acc
bodiesFaults ((DeclBody owner body) :: rest) acc =
  bodiesFaults rest (ownerFaults owner body acc)

ownerFaults : BodyOwner -> Expr -> List RefFault -> List RefFault
ownerFaults (OwnerClause _ ps) body acc = paramsFaults ps noScope None body acc
ownerFaults (OwnerImplMethod _ _ ps) body acc =
  paramsFaults ps noScope None body acc
ownerFaults (OwnerIfaceDefault _ _ ps) body acc =
  paramsFaults ps noScope None body acc
ownerFaults (OwnerLetGroup _ ps) body acc =
  paramsFaults ps noScope None body acc
ownerFaults (OwnerTest _) body acc = walk noScope None body acc
ownerFaults (OwnerProp _ params) body acc =
  scopedFaults
    (map ((PropParam x _ b _) => (x, b)) params)
    noScope
    None
    body
    (tysOrigins None (map ((PropParam _ _ _ t) => t) params) acc)

paramsFaults : List Pat ->
  Scope ->
  Option Loc ->
  Expr ->
  List RefFault ->
  List RefFault
paramsFaults ps sc loc body acc =
  scopedFaults (flatMap patBinders ps) sc loc body (patsOrigins loc ps acc)

-- [body] under [binders] as one scope: its shared ids, then its body's faults.
scopedFaults : List (String, BinderId) ->
  Scope ->
  Option Loc ->
  Expr ->
  List RefFault ->
  List RefFault
scopedFaults binders sc loc body acc =
  walk (insertBinders binders sc) loc body (sharedFaults binders loc acc)

insertBinders : List (String, BinderId) -> Scope -> Scope
insertBinders [] sc = sc
insertBinders (nb :: rest) sc = insertBinders rest (bindIn nb sc)

-- One fault per binder that repeats an earlier binder's id.
sharedFaults : List (String, BinderId) ->
  Option Loc ->
  List RefFault ->
  List RefFault
sharedFaults [] _ acc = acc
sharedFaults [_] _ acc = acc
sharedFaults binders loc acc = sharedGo binders omEmpty loc acc

sharedGo : List (String, BinderId) ->
  OrdMap Unit ->
  Option Loc ->
  List RefFault ->
  List RefFault
sharedGo [] _ _ acc = acc
sharedGo ((n, b) :: rest) seen loc acc =
  let key = binderKey b
  if omHasKey key seen then
    sharedGo rest seen loc (SharedBinder n b loc :: acc)
  else
    sharedGo rest (omInsert key () seen) loc acc

binderKey : BinderId -> String
binderKey (BinderId m i) = "\{intToString i}@\{m}"

-- Faults are consed onto [acc], so a caller reverses once at the end.
walk : Scope -> Option Loc -> Expr -> List RefFault -> List RefFault
walk sc loc (EVar n) acc
  | holdsName n sc = UnstampedLocal n loc :: acc
  | otherwise = UnresolvedName n None loc :: acc
walk sc loc (ERef n (Local b)) acc =
  if holdsBinder n b sc then acc else DanglingLocal n b loc :: acc
walk sc loc (ERef n (Global _)) acc =
  if holdsName n sc then ShadowedGlobal n loc :: acc else acc
walk sc _ (ELoc l e) acc = walk sc (Some l) e acc
walk sc loc (EApp f x) acc = walk sc loc x (walk sc loc f acc)
walk sc loc (ELam ps body) acc = paramsFaults ps sc loc body acc
walk sc loc (ELet _ isRec pat e1 e2) acc =
  let binders = patBinders pat
  let inner = insertBinders binders sc
  let rhsScope = if isRec && isPVar pat then inner else sc
  let acc1 = sharedFaults binders loc (patOrigins loc pat acc)
  walk inner loc e2 (walk rhsScope loc e1 acc1)
walk sc loc (ELetGroup binds body) acc =
  let binders = map letBinder binds
  let groupScope = insertBinders binders sc
  let acc1 = sharedFaults binders loc acc
  walk groupScope loc body (letBindsFaults groupScope loc binds acc1)
walk sc loc (EMatch scrut arms) acc =
  armsFaults sc loc arms (walk sc loc scrut acc)
walk sc loc (EGuards arms) acc = guardArmsFaults sc loc arms acc
walk sc loc (EBlock stmts) acc = stmtsFaults sc loc stmts acc
walk sc loc (EDo _ stmts) acc = stmtsFaults sc loc stmts acc
walk sc loc e acc = walkAll sc loc (childExprs e) (nodeOrigins loc e acc)

walkAll : Scope -> Option Loc -> List Expr -> List RefFault -> List RefFault
walkAll sc loc xs0 acc0 = go xs0 acc0
  where
    go [] acc = acc
    go (x :: rest) acc = go rest (walk sc loc x acc)

letBindsFaults : Scope ->
  Option Loc ->
  List LetBind ->
  List RefFault ->
  List RefFault
letBindsFaults sc loc lbs0 acc0 = go lbs0 acc0
  where
    go [] acc = acc
    go (lb :: rest) acc = go rest (letBindFaults sc loc lb acc)

armsFaults : Scope -> Option Loc -> List Arm -> List RefFault -> List RefFault
armsFaults sc loc arms0 acc0 = go arms0 acc0
  where
    go [] acc = acc
    go (arm :: rest) acc = go rest (armFaults sc loc arm acc)

guardArmsFaults : Scope ->
  Option Loc ->
  List GuardArm ->
  List RefFault ->
  List RefFault
guardArmsFaults sc loc arms0 acc0 = go arms0 acc0
  where
    go [] acc = acc
    go (arm :: rest) acc = go rest (guardArmFaults sc loc arm acc)

clausesFaults : Scope ->
  Option Loc ->
  List FunClause ->
  List RefFault ->
  List RefFault
clausesFaults sc loc clauses0 acc0 = go clauses0 acc0
  where
    go [] acc = acc
    go ((FunClause ps body) :: rest) acc =
      go rest (paramsFaults ps sc loc body acc)

isPVar : Pat -> Bool
isPVar (PVar _ _ _) = True
isPVar _ = False

letBinder : LetBind -> (String, BinderId)
letBinder (LetBind n _ _ b) = (n, b)

letBindFaults : Scope -> Option Loc -> LetBind -> List RefFault -> List RefFault
letBindFaults sc loc (LetBind _ clauses _ _) acc =
  clausesFaults sc loc clauses acc

armFaults : Scope -> Option Loc -> Arm -> List RefFault -> List RefFault
armFaults sc loc (Arm pat gs body) acc =
  let binders = patBinders pat
  let (scope2, acc1) =
    guardsFaults
      (insertBinders binders sc)
      loc
      gs
      (sharedFaults binders loc (patOrigins loc pat acc))
  walk scope2 loc body acc1

guardArmFaults : Scope ->
  Option Loc ->
  GuardArm ->
  List RefFault ->
  List RefFault
guardArmFaults sc loc (GuardArm gs body) acc =
  let (scope2, acc1) = guardsFaults sc loc gs acc
  walk scope2 loc body acc1

-- Guards bind left to right: a `GBind` pattern scopes over the guards after it
-- and the body, and the scope that results is returned for the body.
guardsFaults : Scope ->
  Option Loc ->
  List Guard ->
  List RefFault ->
  (Scope, List RefFault)
guardsFaults sc _ [] acc = (sc, acc)
guardsFaults sc loc ((GBool e) :: rest) acc =
  guardsFaults sc loc rest (walk sc loc e acc)
guardsFaults sc loc ((GBind p e) :: rest) acc =
  let binders = patBinders p
  guardsFaults
    (insertBinders binders sc)
    loc
    rest
    (sharedFaults binders loc (patOrigins loc p (walk sc loc e acc)))

stmtsFaults : Scope ->
  Option Loc ->
  List DoStmt ->
  List RefFault ->
  List RefFault
stmtsFaults _ _ [] acc = acc
stmtsFaults sc loc ((DoExpr e) :: rest) acc =
  stmtsFaults sc loc rest (walk sc loc e acc)
stmtsFaults sc loc ((DoAssign _ e) :: rest) acc =
  stmtsFaults sc loc rest (walk sc loc e acc)
stmtsFaults sc loc ((DoBind p e) :: rest) acc =
  let binders = patBinders p
  stmtsFaults
    (insertBinders binders sc)
    loc
    rest
    (sharedFaults binders loc (patOrigins loc p (walk sc loc e acc)))
stmtsFaults sc loc ((DoLet _ isRec p e _) :: rest) acc =
  let binders = patBinders p
  let inner = insertBinders binders sc
  stmtsFaults
    inner
    loc
    rest
    (walk
      (if isRec then inner else sc)
      loc
      e
      (sharedFaults binders loc (patOrigins loc p acc)))

-- ── clause 1, the origin half ───────────────────────────────────────────────
-- Faults are consed onto [acc].

-- The origin faults of a declaration outside its bodies: the types, kinds and
-- interface occurrences it writes.  The heads inside its bodies are the body
-- walk's (`localRefFaults`, `clauseRefFaults`).
export
declOriginFaults : Decl -> List RefFault
declOriginFaults d = reverseL (declTyOrigins d [])

originFault : String ->
  String ->
  TyConOrigin ->
  Option Loc ->
  List RefFault ->
  List RefFault
originFault what n OriginUnresolved loc acc =
  UnresolvedOrigin what n None loc :: acc
originFault _ _ _ _ acc = acc

-- The heads a node writes itself that the body walk reaches through its
-- generic arm: a record construction, a variant update, an annotation's type.
nodeOrigins : Option Loc -> Expr -> List RefFault -> List RefFault
nodeOrigins loc (ERecordCreate n o _) acc =
  originFault "constructor" n o loc acc
nodeOrigins loc (EVariantUpdate n o _ _) acc =
  originFault "constructor" n o loc acc
nodeOrigins loc (EAnnot _ t) acc = tyOrigins loc t acc
nodeOrigins loc (EHeadAnnot _ t) acc = tyOrigins loc t acc
nodeOrigins _ _ acc = acc

patsOrigins : Option Loc -> List Pat -> List RefFault -> List RefFault
patsOrigins loc ps acc = fold (a p => patOrigins loc p a) acc ps

patOrigins : Option Loc -> Pat -> List RefFault -> List RefFault
patOrigins loc (PCon c o ps) acc =
  patsOrigins loc ps (originFault "constructor" c o loc acc)
patOrigins loc (PRec c o fs _) acc =
  recFieldsOrigins loc fs (originFault "constructor" c o loc acc)
patOrigins loc (PCons a b) acc = patOrigins loc b (patOrigins loc a acc)
patOrigins loc (PTuple ps | PList ps | POr ps) acc = patsOrigins loc ps acc
patOrigins loc (PAs _ _ _ p) acc = patOrigins loc p acc
patOrigins _ (PLoc loc p) acc = patOrigins (Some loc) p acc
patOrigins loc (PAnn p t) acc = tyOrigins loc t (patOrigins loc p acc)
patOrigins _ (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) acc = acc

recFieldsOrigins : Option Loc ->
  List RecPatField ->
  List RefFault ->
  List RefFault
recFieldsOrigins loc fs acc =
  fold
    (a (RecPatField _ _ _ mp) => fold (b p => patOrigins loc p b) a mp)
    acc
    fs

-- Every type head, interface occurrence and effect label of [t]; a head's own
-- span is preferred to the enclosing one.
tyOrigins : Option Loc -> Ty -> List RefFault -> List RefFault
tyOrigins loc (TyCon { tyConName = n, tyConLoc = l, tyConOrigin = o }) acc =
  originFault "type" n o (orElse l loc) acc
tyOrigins loc (TyApp a b | TyFun a b) acc =
  tyOrigins loc b (tyOrigins loc a acc)
tyOrigins loc (TyTuple ts) acc = tysOrigins loc ts acc
tyOrigins loc (TyEffect atoms _ t) acc =
  tyOrigins loc t (atomsOrigins loc atoms acc)
tyOrigins loc (TyRow atoms _ _) acc = atomsOrigins loc atoms acc
tyOrigins loc (TyNamed _ t (Some a)) acc =
  tyOrigins loc t (atomsOrigins loc [a] acc)
tyOrigins loc (TyNamed _ t None) acc = tyOrigins loc t acc
tyOrigins loc (TyQual t _ _) acc = tyOrigins loc t acc
tyOrigins loc (TyConstrained cs t) acc =
  tyOrigins loc t (constraintsOrigins loc cs acc)
tyOrigins _ (TyVar _ | TyAuth _ _) acc = acc

tysOrigins : Option Loc -> List Ty -> List RefFault -> List RefFault
tysOrigins loc ts acc = fold (a t => tyOrigins loc t a) acc ts

atomsOrigins : Option Loc -> List EffAtomTy -> List RefFault -> List RefFault
atomsOrigins loc atoms acc =
  fold
    (acc2 a =>
      originFault
        "effect label"
        a.eatLabel
        a.eatOrigin
        (orElse a.eatLoc loc)
        acc2)
    acc
    atoms

constraintsOrigins : Option Loc ->
  List Constraint ->
  List RefFault ->
  List RefFault
constraintsOrigins loc cs acc =
  fold
    (acc2 c =>
      tysOrigins
        loc
        c.constraintArgs
        (originFault "interface" c.constraintHead c.constraintOrigin loc acc2))
    acc
    cs

declTyOrigins : Decl -> List RefFault -> List RefFault
declTyOrigins (DTypeSig _ _ t _) acc = tyOrigins None t acc
declTyOrigins (DExtern d) acc = tyOrigins None d.edTy acc
declTyOrigins (DData { dataParamKinds, dataCtors, dataCtorBinders }) acc =
  optKindsOrigins
    dataParamKinds
    (kindsOrigins
      (flatMap (bs => map snd bs) dataCtorBinders)
      (tysOrigins None (flatMap variantFieldTys dataCtors) acc))
declTyOrigins (DInterface { typaramKinds, supers, methods }) acc =
  optKindsOrigins
    typaramKinds
    (tysOrigins
      None
      (map ((IfaceMethod _ t _ _) => t) methods)
      (supersOrigins supers acc))
declTyOrigins (DImpl { iface, tys, reqs, implOrigin, implSource }) acc =
  requiresOrigins
    reqs
    (tysOrigins
      None
      tys
      (originFault "interface" iface implOrigin (implIfaceLoc implSource) acc))
declTyOrigins (DTypeAlias { tyAliasParamKinds, tyAliasRhs }) acc =
  optKindsOrigins tyAliasParamKinds (tyOrigins None tyAliasRhs acc)
declTyOrigins (DNewtype { newtypeParamKinds, newtypeCtorBinders, newtypeFieldTy }) acc =
  optKindsOrigins
    newtypeParamKinds
    (kindsOrigins
      (map snd newtypeCtorBinders)
      (tyOrigins None newtypeFieldTy acc))
declTyOrigins (DAttrib _ d) acc = declTyOrigins d acc
declTyOrigins _ acc = acc

supersOrigins : List Super -> List RefFault -> List RefFault
supersOrigins supers acc =
  fold
    (acc2 s => originFault "interface" s.superHead s.superOrigin None acc2)
    acc
    supers

requiresOrigins : List Require -> List RefFault -> List RefFault
requiresOrigins reqs acc =
  fold
    (acc2 r =>
      tysOrigins
        None
        r.requireArgs
        (originFault "interface" r.requireHead r.requireOrigin None acc2))
    acc
    reqs

kindsOrigins : List KindAnn -> List RefFault -> List RefFault
kindsOrigins [] acc = acc
kindsOrigins ((KindAuthority l o _ loc) :: rest) acc =
  kindsOrigins rest (originFault "effect label" l o loc acc)
kindsOrigins ((KindArrow a b) :: rest) acc = kindsOrigins (a :: b :: rest) acc
kindsOrigins (_ :: rest) acc = kindsOrigins rest acc

optKindsOrigins : List (Option KindAnn) -> List RefFault -> List RefFault
optKindsOrigins ks acc = kindsOrigins (filterMap (k => k) ks) acc
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "implIfaceLoc" false) (mem "Arm" true) (mem "BinderId" true) (mem "Constraint" false) (mem "Decl" true) (mem "DoStmt" true) (mem "EffAtomTy" false) (mem "Expr" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "KindAnn" true) (mem "LetBind" true) (mem "Loc" false) (mem "NameRef" true) (mem "Ns" true) (mem "Pat" true) (mem "PropParam" true) (mem "RecPatField" true) (mem "Require" false) (mem "Super" false) (mem "Ty" true) (mem "TyConOrigin" true) (mem "identModule" false) (mem "patBinders" false) (mem "variantFieldTys" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DData Public "RefFault" () ((variant "DanglingLocal" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnstampedLocal" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ShadowedGlobal" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "SharedBinder" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UndeclaredGlobal" (ConPos (TyCon "String") (TyCon "Ident") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "MissuppliedGlobal" (ConPos (TyCon "String") (TyCon "Ident") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnresolvedName" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnresolvedOrigin" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig true "refFaultMessage" (TyFun (TyCon "RefFault") (TyCon "String")))
(DFunDef false "refFaultMessage" ((PCon "DanglingLocal" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the stamped reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ", which is not the innermost binder of that name in scope"))))
(DFunDef false "refFaultMessage" ((PCon "UnstampedLocal" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is held by a local binder in scope but was left unstamped"))))
(DFunDef false "refFaultMessage" ((PCon "ShadowedGlobal" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` was stamped as a top-level name but a local binder in scope holds it"))))
(DFunDef false "refFaultMessage" ((PCon "SharedBinder" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: two binders of one scope (`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` among them) share binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DFunDef false "refFaultMessage" ((PCon "UndeclaredGlobal" (PVar "n") (PAs "i" (PCon "Ident" (PVar "ns") PWild (PVar "m"))) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the stamped reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names the "))) (EApp (EVar "$core.display") (EApp (EVar "nsLabel") (EVar "ns")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` of module `"))) (EApp (EVar "$core.display") (EApp (EVar "identModule") (EVar "i")))) (ELit (LString "`, which no declaration of the module graph provides"))))
(DFunDef false "refFaultMessage" ((PCon "MissuppliedGlobal" (PVar "n") (PAs "i" (PCon "Ident" (PVar "ns") PWild (PVar "m"))) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names the "))) (EApp (EVar "$core.display") (EApp (EVar "nsLabel") (EVar "ns")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` of module `"))) (EApp (EVar "$core.display") (EApp (EVar "identModule") (EVar "i")))) (ELit (LString "`, but the imports did not supply its type from that declaration"))))
(DFunDef false "refFaultMessage" ((PCon "UnresolvedName" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` was left unresolved in module `"))) (EApp (EVar "$core.display") (EApp (EVar "moduleLabel") (EVar "m")))) (ELit (LString "`, which resolve accepted"))))
(DFunDef false "refFaultMessage" ((PCon "UnresolvedOrigin" (PVar "what") (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` was left with no declaring module in module `"))) (EApp (EVar "$core.display") (EApp (EVar "moduleLabel") (EVar "m")))) (ELit (LString "`, which resolve accepted"))))
(DTypeSig false "moduleLabel" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "moduleLabel" ((PCon "Some" (PVar "m"))) (EIf (EBinOp "/=" (EVar "m") (ELit (LString ""))) (EVar "m") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "moduleLabel" (PWild) (ELit (LString "core")))
(DTypeSig false "nsLabel" (TyFun (TyCon "Ns") (TyCon "String")))
(DFunDef false "nsLabel" ((PCon "NsValue")) (ELit (LString "value")))
(DFunDef false "nsLabel" ((PCon "NsMethod")) (ELit (LString "interface method")))
(DFunDef false "nsLabel" ((PCon "NsCtor")) (ELit (LString "constructor")))
(DFunDef false "nsLabel" (PWild) (ELit (LString "name")))
(DTypeSig true "refFaultLoc" (TyFun (TyCon "RefFault") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "refFaultLoc" ((PCon "DanglingLocal" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "UnstampedLocal" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "ShadowedGlobal" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "SharedBinder" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "UndeclaredGlobal" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "MissuppliedGlobal" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "UnresolvedName" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "UnresolvedOrigin" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "clauseOneIn" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "clauseOneIn" (PWild PWild (PList)) (EListLit))
(DFunDef false "clauseOneIn" ((PVar "m") (PVar "accepted") (PVar "faults")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "clauseOneFault") (EVar "m")) (EVar "accepted"))) (EVar "faults")))
(DTypeSig false "clauseOneFault" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "RefFault") (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "clauseOneFault" ((PVar "m") (PVar "accepted") (PCon "UnresolvedName" (PVar "n") PWild (PVar "l"))) (EIf (EVar "accepted") (EListLit (EApp (EApp (EApp (EVar "UnresolvedName") (EVar "n")) (EApp (EVar "Some") (EVar "m"))) (EVar "l"))) (EListLit)))
(DFunDef false "clauseOneFault" ((PVar "m") (PVar "accepted") (PCon "UnresolvedOrigin" (PVar "what") (PVar "n") PWild (PVar "l"))) (EIf (EVar "accepted") (EListLit (EApp (EApp (EApp (EApp (EVar "UnresolvedOrigin") (EVar "what")) (EVar "n")) (EApp (EVar "Some") (EVar "m"))) (EVar "l"))) (EListLit)))
(DFunDef false "clauseOneFault" (PWild PWild (PVar "f")) (EListLit (EVar "f")))
(DTypeSig true "localRefFaults" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault"))))
(DFunDef false "localRefFaults" ((PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EVar "bodiesFaults") (EApp (EVar "declBodies") (EVar "d"))) (EListLit))))
(DTypeSig true "clauseRefFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "clauseRefFaults" ((PVar "ps") (PVar "body")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "noScope")) (EVar "None")) (EVar "body")) (EListLit))))
(DData Public "GlobalStanding" () ((variant "Stands" (ConPos)) (variant "Undeclared" (ConPos)) (variant "Missupplied" (ConPos))) ())
(DImpl true "Eq" ((TyCon "GlobalStanding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Stands") (PCon "Stands")) () (EVar "True")) (arm (PTuple (PCon "Undeclared") (PCon "Undeclared")) () (EVar "True")) (arm (PTuple (PCon "Missupplied") (PCon "Missupplied")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "GlobalStanding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Stands") () (ELit (LString "Stands"))) (arm (PCon "Undeclared") () (ELit (LString "Undeclared"))) (arm (PCon "Missupplied") () (ELit (LString "Missupplied")))))))
(DTypeSig true "localGlobalFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "localGlobalFaults" ((PVar "standing") (PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "bodiesGlobalFaults") (EVar "standing")) (EApp (EVar "declBodies") (EVar "d"))) (EListLit))))
(DTypeSig true "clauseGlobalFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "clauseGlobalFaults" ((PVar "standing") (PVar "body")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "globalFaults") (EVar "standing")) (EVar "None")) (EVar "body")) (EListLit))))
(DTypeSig false "bodiesGlobalFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "bodiesGlobalFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bodiesGlobalFaults" ((PVar "standing") (PCons (PCon "DeclBody" PWild (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "bodiesGlobalFaults") (EVar "standing")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "globalFaults") (EVar "standing")) (EVar "None")) (EVar "body")) (EVar "acc"))))
(DTypeSig false "globalFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "globalFaults" ((PVar "standing") (PVar "loc0") (PVar "e0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "loc") (PCon "ERef" (PVar "n") (PCon "Global" (PVar "i"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkGlobal") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause ((PVar "loc") (PCon "EMethodAt" (PVar "n") (PCon "Global" (PVar "i")) PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkGlobal") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause ((PVar "loc") (PCon "EDictAt" (PVar "n") (PCon "Global" (PVar "i")) PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkGlobal") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause (PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "acc"))) (clause ((PVar "loc") (PVar "e") (PVar "acc")) (EApp (EApp (EApp (EVar "goAll") (EVar "loc")) (EApp (EVar "childExprs") (EVar "e"))) (EVar "acc")))) (lgb "checkGlobal" (clause ((PVar "loc") (PVar "n") (PVar "i") (PVar "acc")) (EMatch (EApp (EApp (EVar "standing") (EVar "n")) (EVar "i")) (arm (PCon "Stands") () (EVar "acc")) (arm (PCon "Undeclared") () (EBinOp "::" (EApp (EApp (EApp (EVar "UndeclaredGlobal") (EVar "n")) (EVar "i")) (EVar "loc")) (EVar "acc"))) (arm (PCon "Missupplied") () (EBinOp "::" (EApp (EApp (EApp (EVar "MissuppliedGlobal") (EVar "n")) (EVar "i")) (EVar "loc")) (EVar "acc")))))) (lgb "goAll" (clause (PWild (PList) (PVar "acc")) (EVar "acc")) (clause ((PVar "loc") (PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "goAll") (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "go") (EVar "loc")) (EVar "x")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "loc0")) (EVar "e0")) (EVar "acc0"))))
(DData Private "Scope" () ((variant "Scope" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyApp (TyCon "OrdMap") (TyCon "BinderId"))))) ())
(DTypeSig false "noScope" (TyCon "Scope"))
(DFunDef false "noScope" () (EApp (EApp (EApp (EVar "Scope") (ELit (LInt 0))) (EListLit)) (EVar "omEmpty")))
(DTypeSig false "scopeRun" (TyCon "Int"))
(DFunDef false "scopeRun" () (ELit (LInt 32)))
(DTypeSig false "bindIn" (TyFun (TyTuple (TyCon "String") (TyCon "BinderId")) (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "bindIn" ((PVar "nb") (PCon "Scope" (PVar "k") (PVar "recent") (PVar "older"))) (EIf (EBinOp "<" (EVar "k") (EVar "scopeRun")) (EApp (EApp (EApp (EVar "Scope") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EVar "nb") (EVar "recent"))) (EVar "older")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "Scope") (ELit (LInt 1))) (EListLit (EVar "nb"))) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "recent"))) (EVar "older"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "innermost" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyApp (TyCon "Option") (TyCon "BinderId")))))
(DFunDef false "innermost" ((PVar "n") (PCon "Scope" PWild (PVar "recent") (PVar "older"))) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "older"))) (clause ((PCons (PTuple (PVar "m") (PVar "b")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EApp (EVar "Some") (EVar "b")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "recent"))))
(DTypeSig false "holdsName" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyCon "Bool"))))
(DFunDef false "holdsName" ((PVar "n") (PVar "sc")) (EApp (EVar "isSome") (EApp (EApp (EVar "innermost") (EVar "n")) (EVar "sc"))))
(DTypeSig false "holdsBinder" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Scope") (TyCon "Bool")))))
(DFunDef false "holdsBinder" ((PVar "n") (PVar "b") (PVar "sc")) (EMatch (EApp (EApp (EVar "innermost") (EVar "n")) (EVar "sc")) (arm (PCon "Some" (PVar "c")) () (EBinOp "==" (EVar "b") (EVar "c"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "bodiesFaults" (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "bodiesFaults" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bodiesFaults" ((PCons (PCon "DeclBody" (PVar "owner") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bodiesFaults") (EVar "rest")) (EApp (EApp (EApp (EVar "ownerFaults") (EVar "owner")) (EVar "body")) (EVar "acc"))))
(DTypeSig false "ownerFaults" (TyFun (TyCon "BodyOwner") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "ownerFaults" ((PCon "OwnerClause" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "noScope")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerImplMethod" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "noScope")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerIfaceDefault" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "noScope")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerLetGroup" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "noScope")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerTest" PWild) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "noScope")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerProp" PWild (PVar "params")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EVar "map") (ELam ((PCon "PropParam" (PVar "x") PWild (PVar "b") PWild)) (ETuple (EVar "x") (EVar "b")))) (EVar "params"))) (EVar "noScope")) (EVar "None")) (EVar "body")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "None")) (EApp (EApp (EVar "map") (ELam ((PCon "PropParam" PWild PWild PWild (PVar "t"))) (EVar "t"))) (EVar "params"))) (EVar "acc"))))
(DTypeSig false "paramsFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "paramsFaults" ((PVar "ps") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "ps"))) (EVar "sc")) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EVar "patsOrigins") (EVar "loc")) (EVar "ps")) (EVar "acc"))))
(DTypeSig false "scopedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "scopedFaults" ((PVar "binders") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))))
(DTypeSig false "insertBinders" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "insertBinders" ((PList) (PVar "sc")) (EVar "sc"))
(DFunDef false "insertBinders" ((PCons (PVar "nb") (PVar "rest")) (PVar "sc")) (EApp (EApp (EVar "insertBinders") (EVar "rest")) (EApp (EApp (EVar "bindIn") (EVar "nb")) (EVar "sc"))))
(DTypeSig false "sharedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "sharedFaults" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedFaults" ((PList PWild) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedFaults" ((PVar "binders") (PVar "loc") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "binders")) (EVar "omEmpty")) (EVar "loc")) (EVar "acc")))
(DTypeSig false "sharedGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "sharedGo" ((PList) PWild PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedGo" ((PCons (PTuple (PVar "n") (PVar "b")) (PVar "rest")) (PVar "seen") (PVar "loc") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "binderKey") (EVar "b"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EVar "seen")) (EVar "loc")) (EBinOp "::" (EApp (EApp (EApp (EVar "SharedBinder") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc"))) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (EVar "loc")) (EVar "acc"))))))
(DTypeSig false "binderKey" (TyFun (TyCon "BinderId") (TyCon "String")))
(DFunDef false "binderKey" ((PCon "BinderId" (PVar "m") (PVar "i"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "@"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))
(DTypeSig false "walk" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EVar" (PVar "n")) (PVar "acc")) (EIf (EApp (EApp (EVar "holdsName") (EVar "n")) (EVar "sc")) (EBinOp "::" (EApp (EApp (EVar "UnstampedLocal") (EVar "n")) (EVar "loc")) (EVar "acc")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "UnresolvedName") (EVar "n")) (EVar "None")) (EVar "loc")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ERef" (PVar "n") (PCon "Local" (PVar "b"))) (PVar "acc")) (EIf (EApp (EApp (EApp (EVar "holdsBinder") (EVar "n")) (EVar "b")) (EVar "sc")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "DanglingLocal") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ERef" (PVar "n") (PCon "Global" PWild)) (PVar "acc")) (EIf (EApp (EApp (EVar "holdsName") (EVar "n")) (EVar "sc")) (EBinOp "::" (EApp (EApp (EVar "ShadowedGlobal") (EVar "n")) (EVar "loc")) (EVar "acc")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "f")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELam" (PVar "ps") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELet" PWild (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "pat"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "rhsScope") (EIf (EBinOp "&&" (EVar "isRec") (EApp (EVar "isPVar") (EVar "pat"))) (EVar "inner") (EVar "sc"))) (DoLet false false (PVar "acc1") (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "pat")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "inner")) (EVar "loc")) (EVar "e2")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "rhsScope")) (EVar "loc")) (EVar "e1")) (EVar "acc1"))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELetGroup" (PVar "binds") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EApp (EVar "map") (EVar "letBinder")) (EVar "binds"))) (DoLet false false (PVar "groupScope") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "acc1") (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "groupScope")) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EApp (EVar "letBindsFaults") (EVar "groupScope")) (EVar "loc")) (EVar "binds")) (EVar "acc1"))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EMatch" (PVar "scrut") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "armsFaults") (EVar "sc")) (EVar "loc")) (EVar "arms")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "scrut")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "guardArmsFaults") (EVar "sc")) (EVar "loc")) (EVar "arms")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PVar "e") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "sc")) (EVar "loc")) (EApp (EVar "childExprs") (EVar "e"))) (EApp (EApp (EApp (EVar "nodeOrigins") (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "walkAll" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "walkAll" ((PVar "sc") (PVar "loc") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "x")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "letBindsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "letBindsFaults" ((PVar "sc") (PVar "loc") (PVar "lbs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "lb") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "letBindFaults") (EVar "sc")) (EVar "loc")) (EVar "lb")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "lbs0")) (EVar "acc0"))))
(DTypeSig false "armsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "armsFaults" ((PVar "sc") (PVar "loc") (PVar "arms0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "arm") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "armFaults") (EVar "sc")) (EVar "loc")) (EVar "arm")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "arms0")) (EVar "acc0"))))
(DTypeSig false "guardArmsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "guardArmsFaults" ((PVar "sc") (PVar "loc") (PVar "arms0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "arm") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "guardArmFaults") (EVar "sc")) (EVar "loc")) (EVar "arm")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "arms0")) (EVar "acc0"))))
(DTypeSig false "clausesFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "clausesFaults" ((PVar "sc") (PVar "loc") (PVar "clauses0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "FunClause" (PVar "ps") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "clauses0")) (EVar "acc0"))))
(DTypeSig false "isPVar" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isPVar" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isPVar" (PWild) (EVar "False"))
(DTypeSig false "letBinder" (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BinderId"))))
(DFunDef false "letBinder" ((PCon "LetBind" (PVar "n") PWild PWild (PVar "b"))) (ETuple (EVar "n") (EVar "b")))
(DTypeSig false "letBindFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "LetBind") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "letBindFaults" ((PVar "sc") (PVar "loc") (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "clausesFaults") (EVar "sc")) (EVar "loc")) (EVar "clauses")) (EVar "acc")))
(DTypeSig false "armFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Arm") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "armFaults" ((PVar "sc") (PVar "loc") (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "pat"))) (DoLet false false (PTuple (PVar "scope2") (PVar "acc1")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "gs")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "pat")) (EVar "acc"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "scope2")) (EVar "loc")) (EVar "body")) (EVar "acc1")))))
(DTypeSig false "guardArmFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "GuardArm") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "guardArmFaults" ((PVar "sc") (PVar "loc") (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "scope2") (PVar "acc1")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EVar "sc")) (EVar "loc")) (EVar "gs")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "scope2")) (EVar "loc")) (EVar "body")) (EVar "acc1")))))
(DTypeSig false "guardsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyTuple (TyCon "Scope") (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "guardsFaults" ((PVar "sc") PWild (PList) (PVar "acc")) (ETuple (EVar "sc") (EVar "acc")))
(DFunDef false "guardsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "GBool" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "guardsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))))))
(DTypeSig false "stmtsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "stmtsFaults" (PWild PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoAssign" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "inner")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EIf (EVar "isRec") (EVar "inner") (EVar "sc"))) (EVar "loc")) (EVar "e")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EVar "acc"))))))))
(DTypeSig true "declOriginFaults" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault"))))
(DFunDef false "declOriginFaults" ((PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EVar "declTyOrigins") (EVar "d")) (EListLit))))
(DTypeSig false "originFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "originFault" ((PVar "what") (PVar "n") (PCon "OriginUnresolved") (PVar "loc") (PVar "acc")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "UnresolvedOrigin") (EVar "what")) (EVar "n")) (EVar "None")) (EVar "loc")) (EVar "acc")))
(DFunDef false "originFault" (PWild PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "nodeOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "nodeOrigins" ((PVar "loc") (PCon "ERecordCreate" (PVar "n") (PVar "o") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "constructor"))) (EVar "n")) (EVar "o")) (EVar "loc")) (EVar "acc")))
(DFunDef false "nodeOrigins" ((PVar "loc") (PCon "EVariantUpdate" (PVar "n") (PVar "o") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "constructor"))) (EVar "n")) (EVar "o")) (EVar "loc")) (EVar "acc")))
(DFunDef false "nodeOrigins" ((PVar "loc") (PCon "EAnnot" PWild (PVar "t")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EVar "acc")))
(DFunDef false "nodeOrigins" ((PVar "loc") (PCon "EHeadAnnot" PWild (PVar "t")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EVar "acc")))
(DFunDef false "nodeOrigins" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "patsOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "patsOrigins" ((PVar "loc") (PVar "ps") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "p")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EVar "a")))) (EVar "acc")) (EVar "ps")))
(DTypeSig false "patOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "patOrigins" ((PVar "loc") (PCon "PCon" (PVar "c") (PVar "o") (PVar "ps")) (PVar "acc")) (EApp (EApp (EApp (EVar "patsOrigins") (EVar "loc")) (EVar "ps")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "constructor"))) (EVar "c")) (EVar "o")) (EVar "loc")) (EVar "acc"))))
(DFunDef false "patOrigins" ((PVar "loc") (PCon "PRec" (PVar "c") (PVar "o") (PVar "fs") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "recFieldsOrigins") (EVar "loc")) (EVar "fs")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "constructor"))) (EVar "c")) (EVar "o")) (EVar "loc")) (EVar "acc"))))
(DFunDef false "patOrigins" ((PVar "loc") (PCon "PCons" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "b")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "a")) (EVar "acc"))))
(DFunDef false "patOrigins" ((PVar "loc") (POr (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")) (PCon "POr" (PVar "ps"))) (PVar "acc")) (EApp (EApp (EApp (EVar "patsOrigins") (EVar "loc")) (EVar "ps")) (EVar "acc")))
(DFunDef false "patOrigins" ((PVar "loc") (PCon "PAs" PWild PWild PWild (PVar "p")) (PVar "acc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EVar "acc")))
(DFunDef false "patOrigins" (PWild (PCon "PLoc" (PVar "loc") (PVar "p")) (PVar "acc")) (EApp (EApp (EApp (EVar "patOrigins") (EApp (EVar "Some") (EVar "loc"))) (EVar "p")) (EVar "acc")))
(DFunDef false "patOrigins" ((PVar "loc") (PCon "PAnn" (PVar "p") (PVar "t")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EVar "acc"))))
(DFunDef false "patOrigins" (PWild (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)) (PVar "acc")) (EVar "acc"))
(DTypeSig false "recFieldsOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "recFieldsOrigins" ((PVar "loc") (PVar "fs") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PCon "RecPatField" PWild PWild PWild (PVar "mp"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "b") (PVar "p")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EVar "b")))) (EVar "a")) (EVar "mp")))) (EVar "acc")) (EVar "fs")))
(DTypeSig false "tyOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "tyOrigins" ((PVar "loc") (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "l")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "type"))) (EVar "n")) (EVar "o")) (EApp (EApp (EVar "orElse") (EVar "l")) (EVar "loc"))) (EVar "acc")))
(DFunDef false "tyOrigins" ((PVar "loc") (POr (PCon "TyApp" (PVar "a") (PVar "b")) (PCon "TyFun" (PVar "a") (PVar "b"))) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "b")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "a")) (EVar "acc"))))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyTuple" (PVar "ts")) (PVar "acc")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "loc")) (EVar "ts")) (EVar "acc")))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EApp (EApp (EApp (EVar "atomsOrigins") (EVar "loc")) (EVar "atoms")) (EVar "acc"))))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyRow" (PVar "atoms") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "atomsOrigins") (EVar "loc")) (EVar "atoms")) (EVar "acc")))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyNamed" PWild (PVar "t") (PCon "Some" (PVar "a"))) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EApp (EApp (EApp (EVar "atomsOrigins") (EVar "loc")) (EListLit (EVar "a"))) (EVar "acc"))))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyNamed" PWild (PVar "t") (PCon "None")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EVar "acc")))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyQual" (PVar "t") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EVar "acc")))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyConstrained" (PVar "cs") (PVar "t")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EApp (EApp (EApp (EVar "constraintsOrigins") (EVar "loc")) (EVar "cs")) (EVar "acc"))))
(DFunDef false "tyOrigins" (PWild (POr (PCon "TyVar" PWild) (PCon "TyAuth" PWild PWild)) (PVar "acc")) (EVar "acc"))
(DTypeSig false "tysOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "tysOrigins" ((PVar "loc") (PVar "ts") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "t")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EVar "a")))) (EVar "acc")) (EVar "ts")))
(DTypeSig false "atomsOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "atomsOrigins" ((PVar "loc") (PVar "atoms") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "effect label"))) (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin")) (EApp (EApp (EVar "orElse") (EFieldAccess (EVar "a") "eatLoc")) (EVar "loc"))) (EVar "acc2")))) (EVar "acc")) (EVar "atoms")))
(DTypeSig false "constraintsOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "constraintsOrigins" ((PVar "loc") (PVar "cs") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "c")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "loc")) (EFieldAccess (EVar "c") "constraintArgs")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "interface"))) (EFieldAccess (EVar "c") "constraintHead")) (EFieldAccess (EVar "c") "constraintOrigin")) (EVar "loc")) (EVar "acc2"))))) (EVar "acc")) (EVar "cs")))
(DTypeSig false "declTyOrigins" (TyFun (TyCon "Decl") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "declTyOrigins" ((PCon "DTypeSig" PWild PWild (PVar "t") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "None")) (EVar "t")) (EVar "acc")))
(DFunDef false "declTyOrigins" ((PCon "DExtern" (PVar "d")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "None")) (EFieldAccess (EVar "d") "edTy")) (EVar "acc")))
(DFunDef false "declTyOrigins" ((PRec "DData" ((rf "dataParamKinds" None) (rf "dataCtors" None) (rf "dataCtorBinders" None)) false) (PVar "acc")) (EApp (EApp (EVar "optKindsOrigins") (EVar "dataParamKinds")) (EApp (EApp (EVar "kindsOrigins") (EApp (EApp (EVar "flatMap") (ELam ((PVar "bs")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "bs")))) (EVar "dataCtorBinders"))) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "None")) (EApp (EApp (EVar "flatMap") (EVar "variantFieldTys")) (EVar "dataCtors"))) (EVar "acc")))))
(DFunDef false "declTyOrigins" ((PRec "DInterface" ((rf "typaramKinds" None) (rf "supers" None) (rf "methods" None)) false) (PVar "acc")) (EApp (EApp (EVar "optKindsOrigins") (EVar "typaramKinds")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "None")) (EApp (EApp (EVar "map") (ELam ((PCon "IfaceMethod" PWild (PVar "t") PWild PWild)) (EVar "t"))) (EVar "methods"))) (EApp (EApp (EVar "supersOrigins") (EVar "supers")) (EVar "acc")))))
(DFunDef false "declTyOrigins" ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "implOrigin" None) (rf "implSource" None)) false) (PVar "acc")) (EApp (EApp (EVar "requiresOrigins") (EVar "reqs")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "None")) (EVar "tys")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "interface"))) (EVar "iface")) (EVar "implOrigin")) (EApp (EVar "implIfaceLoc") (EVar "implSource"))) (EVar "acc")))))
(DFunDef false "declTyOrigins" ((PRec "DTypeAlias" ((rf "tyAliasParamKinds" None) (rf "tyAliasRhs" None)) false) (PVar "acc")) (EApp (EApp (EVar "optKindsOrigins") (EVar "tyAliasParamKinds")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "None")) (EVar "tyAliasRhs")) (EVar "acc"))))
(DFunDef false "declTyOrigins" ((PRec "DNewtype" ((rf "newtypeParamKinds" None) (rf "newtypeCtorBinders" None) (rf "newtypeFieldTy" None)) false) (PVar "acc")) (EApp (EApp (EVar "optKindsOrigins") (EVar "newtypeParamKinds")) (EApp (EApp (EVar "kindsOrigins") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "newtypeCtorBinders"))) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "None")) (EVar "newtypeFieldTy")) (EVar "acc")))))
(DFunDef false "declTyOrigins" ((PCon "DAttrib" PWild (PVar "d")) (PVar "acc")) (EApp (EApp (EVar "declTyOrigins") (EVar "d")) (EVar "acc")))
(DFunDef false "declTyOrigins" (PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "supersOrigins" (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "supersOrigins" ((PVar "supers") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "interface"))) (EFieldAccess (EVar "s") "superHead")) (EFieldAccess (EVar "s") "superOrigin")) (EVar "None")) (EVar "acc2")))) (EVar "acc")) (EVar "supers")))
(DTypeSig false "requiresOrigins" (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "requiresOrigins" ((PVar "reqs") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "r")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "None")) (EFieldAccess (EVar "r") "requireArgs")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "interface"))) (EFieldAccess (EVar "r") "requireHead")) (EFieldAccess (EVar "r") "requireOrigin")) (EVar "None")) (EVar "acc2"))))) (EVar "acc")) (EVar "reqs")))
(DTypeSig false "kindsOrigins" (TyFun (TyApp (TyCon "List") (TyCon "KindAnn")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "kindsOrigins" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "kindsOrigins" ((PCons (PCon "KindAuthority" (PVar "l") (PVar "o") PWild (PVar "loc")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "kindsOrigins") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "effect label"))) (EVar "l")) (EVar "o")) (EVar "loc")) (EVar "acc"))))
(DFunDef false "kindsOrigins" ((PCons (PCon "KindArrow" (PVar "a") (PVar "b")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "kindsOrigins") (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))) (EVar "acc")))
(DFunDef false "kindsOrigins" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "kindsOrigins") (EVar "rest")) (EVar "acc")))
(DTypeSig false "optKindsOrigins" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "optKindsOrigins" ((PVar "ks") (PVar "acc")) (EApp (EApp (EVar "kindsOrigins") (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EVar "k"))) (EVar "ks"))) (EVar "acc")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "implIfaceLoc" false) (mem "Arm" true) (mem "BinderId" true) (mem "Constraint" false) (mem "Decl" true) (mem "DoStmt" true) (mem "EffAtomTy" false) (mem "Expr" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "KindAnn" true) (mem "LetBind" true) (mem "Loc" false) (mem "NameRef" true) (mem "Ns" true) (mem "Pat" true) (mem "PropParam" true) (mem "RecPatField" true) (mem "Require" false) (mem "Super" false) (mem "Ty" true) (mem "TyConOrigin" true) (mem "identModule" false) (mem "patBinders" false) (mem "variantFieldTys" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DData Public "RefFault" () ((variant "DanglingLocal" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnstampedLocal" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ShadowedGlobal" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "SharedBinder" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UndeclaredGlobal" (ConPos (TyCon "String") (TyCon "Ident") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "MissuppliedGlobal" (ConPos (TyCon "String") (TyCon "Ident") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnresolvedName" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnresolvedOrigin" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig true "refFaultMessage" (TyFun (TyCon "RefFault") (TyCon "String")))
(DFunDef false "refFaultMessage" ((PCon "DanglingLocal" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the stamped reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ", which is not the innermost binder of that name in scope"))))
(DFunDef false "refFaultMessage" ((PCon "UnstampedLocal" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is held by a local binder in scope but was left unstamped"))))
(DFunDef false "refFaultMessage" ((PCon "ShadowedGlobal" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` was stamped as a top-level name but a local binder in scope holds it"))))
(DFunDef false "refFaultMessage" ((PCon "SharedBinder" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: two binders of one scope (`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` among them) share binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DFunDef false "refFaultMessage" ((PCon "UndeclaredGlobal" (PVar "n") (PAs "i" (PCon "Ident" (PVar "ns") PWild (PVar "m"))) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the stamped reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names the "))) (EApp (EVar "$core.display") (EApp (EVar "nsLabel") (EVar "ns")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` of module `"))) (EApp (EVar "$core.display") (EApp (EVar "identModule") (EVar "i")))) (ELit (LString "`, which no declaration of the module graph provides"))))
(DFunDef false "refFaultMessage" ((PCon "MissuppliedGlobal" (PVar "n") (PAs "i" (PCon "Ident" (PVar "ns") PWild (PVar "m"))) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names the "))) (EApp (EVar "$core.display") (EApp (EVar "nsLabel") (EVar "ns")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` of module `"))) (EApp (EVar "$core.display") (EApp (EVar "identModule") (EVar "i")))) (ELit (LString "`, but the imports did not supply its type from that declaration"))))
(DFunDef false "refFaultMessage" ((PCon "UnresolvedName" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` was left unresolved in module `"))) (EApp (EVar "$core.display") (EApp (EVar "moduleLabel") (EVar "m")))) (ELit (LString "`, which resolve accepted"))))
(DFunDef false "refFaultMessage" ((PCon "UnresolvedOrigin" (PVar "what") (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` was left with no declaring module in module `"))) (EApp (EVar "$core.display") (EApp (EVar "moduleLabel") (EVar "m")))) (ELit (LString "`, which resolve accepted"))))
(DTypeSig false "moduleLabel" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "moduleLabel" ((PCon "Some" (PVar "m"))) (EIf (EBinOp "/=" (EVar "m") (ELit (LString ""))) (EVar "m") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "moduleLabel" (PWild) (ELit (LString "core")))
(DTypeSig false "nsLabel" (TyFun (TyCon "Ns") (TyCon "String")))
(DFunDef false "nsLabel" ((PCon "NsValue")) (ELit (LString "value")))
(DFunDef false "nsLabel" ((PCon "NsMethod")) (ELit (LString "interface method")))
(DFunDef false "nsLabel" ((PCon "NsCtor")) (ELit (LString "constructor")))
(DFunDef false "nsLabel" (PWild) (ELit (LString "name")))
(DTypeSig true "refFaultLoc" (TyFun (TyCon "RefFault") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "refFaultLoc" ((PCon "DanglingLocal" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "UnstampedLocal" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "ShadowedGlobal" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "SharedBinder" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "UndeclaredGlobal" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "MissuppliedGlobal" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "UnresolvedName" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "UnresolvedOrigin" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "clauseOneIn" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "clauseOneIn" (PWild PWild (PList)) (EListLit))
(DFunDef false "clauseOneIn" ((PVar "m") (PVar "accepted") (PVar "faults")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "clauseOneFault") (EVar "m")) (EVar "accepted"))) (EVar "faults")))
(DTypeSig false "clauseOneFault" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "RefFault") (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "clauseOneFault" ((PVar "m") (PVar "accepted") (PCon "UnresolvedName" (PVar "n") PWild (PVar "l"))) (EIf (EVar "accepted") (EListLit (EApp (EApp (EApp (EVar "UnresolvedName") (EVar "n")) (EApp (EVar "Some") (EVar "m"))) (EVar "l"))) (EListLit)))
(DFunDef false "clauseOneFault" ((PVar "m") (PVar "accepted") (PCon "UnresolvedOrigin" (PVar "what") (PVar "n") PWild (PVar "l"))) (EIf (EVar "accepted") (EListLit (EApp (EApp (EApp (EApp (EVar "UnresolvedOrigin") (EVar "what")) (EVar "n")) (EApp (EVar "Some") (EVar "m"))) (EVar "l"))) (EListLit)))
(DFunDef false "clauseOneFault" (PWild PWild (PVar "f")) (EListLit (EVar "f")))
(DTypeSig true "localRefFaults" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault"))))
(DFunDef false "localRefFaults" ((PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EVar "bodiesFaults") (EApp (EVar "declBodies") (EVar "d"))) (EListLit))))
(DTypeSig true "clauseRefFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "clauseRefFaults" ((PVar "ps") (PVar "body")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "noScope")) (EVar "None")) (EVar "body")) (EListLit))))
(DData Public "GlobalStanding" () ((variant "Stands" (ConPos)) (variant "Undeclared" (ConPos)) (variant "Missupplied" (ConPos))) ())
(DImpl true "Eq" ((TyCon "GlobalStanding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Stands") (PCon "Stands")) () (EVar "True")) (arm (PTuple (PCon "Undeclared") (PCon "Undeclared")) () (EVar "True")) (arm (PTuple (PCon "Missupplied") (PCon "Missupplied")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "GlobalStanding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Stands") () (ELit (LString "Stands"))) (arm (PCon "Undeclared") () (ELit (LString "Undeclared"))) (arm (PCon "Missupplied") () (ELit (LString "Missupplied")))))))
(DTypeSig true "localGlobalFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "localGlobalFaults" ((PVar "standing") (PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "bodiesGlobalFaults") (EVar "standing")) (EApp (EVar "declBodies") (EVar "d"))) (EListLit))))
(DTypeSig true "clauseGlobalFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "clauseGlobalFaults" ((PVar "standing") (PVar "body")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "globalFaults") (EVar "standing")) (EVar "None")) (EVar "body")) (EListLit))))
(DTypeSig false "bodiesGlobalFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "bodiesGlobalFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bodiesGlobalFaults" ((PVar "standing") (PCons (PCon "DeclBody" PWild (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "bodiesGlobalFaults") (EVar "standing")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "globalFaults") (EVar "standing")) (EVar "None")) (EVar "body")) (EVar "acc"))))
(DTypeSig false "globalFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "globalFaults" ((PVar "standing") (PVar "loc0") (PVar "e0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "loc") (PCon "ERef" (PVar "n") (PCon "Global" (PVar "i"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkGlobal") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause ((PVar "loc") (PCon "EMethodAt" (PVar "n") (PCon "Global" (PVar "i")) PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkGlobal") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause ((PVar "loc") (PCon "EDictAt" (PVar "n") (PCon "Global" (PVar "i")) PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkGlobal") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause (PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "acc"))) (clause ((PVar "loc") (PVar "e") (PVar "acc")) (EApp (EApp (EApp (EVar "goAll") (EVar "loc")) (EApp (EVar "childExprs") (EVar "e"))) (EVar "acc")))) (lgb "checkGlobal" (clause ((PVar "loc") (PVar "n") (PVar "i") (PVar "acc")) (EMatch (EApp (EApp (EVar "standing") (EVar "n")) (EVar "i")) (arm (PCon "Stands") () (EVar "acc")) (arm (PCon "Undeclared") () (EBinOp "::" (EApp (EApp (EApp (EVar "UndeclaredGlobal") (EVar "n")) (EVar "i")) (EVar "loc")) (EVar "acc"))) (arm (PCon "Missupplied") () (EBinOp "::" (EApp (EApp (EApp (EVar "MissuppliedGlobal") (EVar "n")) (EVar "i")) (EVar "loc")) (EVar "acc")))))) (lgb "goAll" (clause (PWild (PList) (PVar "acc")) (EVar "acc")) (clause ((PVar "loc") (PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "goAll") (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "go") (EVar "loc")) (EVar "x")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "loc0")) (EVar "e0")) (EVar "acc0"))))
(DData Private "Scope" () ((variant "Scope" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyApp (TyCon "OrdMap") (TyCon "BinderId"))))) ())
(DTypeSig false "noScope" (TyCon "Scope"))
(DFunDef false "noScope" () (EApp (EApp (EApp (EVar "Scope") (ELit (LInt 0))) (EListLit)) (EVar "omEmpty")))
(DTypeSig false "scopeRun" (TyCon "Int"))
(DFunDef false "scopeRun" () (ELit (LInt 32)))
(DTypeSig false "bindIn" (TyFun (TyTuple (TyCon "String") (TyCon "BinderId")) (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "bindIn" ((PVar "nb") (PCon "Scope" (PVar "k") (PVar "recent") (PVar "older"))) (EIf (EBinOp "<" (EVar "k") (EVar "scopeRun")) (EApp (EApp (EApp (EVar "Scope") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EVar "nb") (EVar "recent"))) (EVar "older")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "Scope") (ELit (LInt 1))) (EListLit (EVar "nb"))) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "recent"))) (EVar "older"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "innermost" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyApp (TyCon "Option") (TyCon "BinderId")))))
(DFunDef false "innermost" ((PVar "n") (PCon "Scope" PWild (PVar "recent") (PVar "older"))) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "older"))) (clause ((PCons (PTuple (PVar "m") (PVar "b")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EApp (EVar "Some") (EVar "b")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "recent"))))
(DTypeSig false "holdsName" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyCon "Bool"))))
(DFunDef false "holdsName" ((PVar "n") (PVar "sc")) (EApp (EVar "isSome") (EApp (EApp (EVar "innermost") (EVar "n")) (EVar "sc"))))
(DTypeSig false "holdsBinder" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Scope") (TyCon "Bool")))))
(DFunDef false "holdsBinder" ((PVar "n") (PVar "b") (PVar "sc")) (EMatch (EApp (EApp (EVar "innermost") (EVar "n")) (EVar "sc")) (arm (PCon "Some" (PVar "c")) () (EBinOp "==" (EVar "b") (EVar "c"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "bodiesFaults" (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "bodiesFaults" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bodiesFaults" ((PCons (PCon "DeclBody" (PVar "owner") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bodiesFaults") (EVar "rest")) (EApp (EApp (EApp (EVar "ownerFaults") (EVar "owner")) (EVar "body")) (EVar "acc"))))
(DTypeSig false "ownerFaults" (TyFun (TyCon "BodyOwner") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "ownerFaults" ((PCon "OwnerClause" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "noScope")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerImplMethod" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "noScope")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerIfaceDefault" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "noScope")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerLetGroup" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "noScope")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerTest" PWild) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "noScope")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerProp" PWild (PVar "params")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EMethodRef "map") (ELam ((PCon "PropParam" (PVar "x") PWild (PVar "b") PWild)) (ETuple (EVar "x") (EVar "b")))) (EVar "params"))) (EVar "noScope")) (EVar "None")) (EVar "body")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "None")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "PropParam" PWild PWild PWild (PVar "t"))) (EVar "t"))) (EVar "params"))) (EVar "acc"))))
(DTypeSig false "paramsFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "paramsFaults" ((PVar "ps") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "ps"))) (EVar "sc")) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EVar "patsOrigins") (EVar "loc")) (EVar "ps")) (EVar "acc"))))
(DTypeSig false "scopedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "scopedFaults" ((PVar "binders") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))))
(DTypeSig false "insertBinders" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "insertBinders" ((PList) (PVar "sc")) (EVar "sc"))
(DFunDef false "insertBinders" ((PCons (PVar "nb") (PVar "rest")) (PVar "sc")) (EApp (EApp (EVar "insertBinders") (EVar "rest")) (EApp (EApp (EVar "bindIn") (EVar "nb")) (EVar "sc"))))
(DTypeSig false "sharedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "sharedFaults" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedFaults" ((PList PWild) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedFaults" ((PVar "binders") (PVar "loc") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "binders")) (EVar "omEmpty")) (EVar "loc")) (EVar "acc")))
(DTypeSig false "sharedGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "sharedGo" ((PList) PWild PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedGo" ((PCons (PTuple (PVar "n") (PVar "b")) (PVar "rest")) (PVar "seen") (PVar "loc") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "binderKey") (EVar "b"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EVar "seen")) (EVar "loc")) (EBinOp "::" (EApp (EApp (EApp (EVar "SharedBinder") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc"))) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (EVar "loc")) (EVar "acc"))))))
(DTypeSig false "binderKey" (TyFun (TyCon "BinderId") (TyCon "String")))
(DFunDef false "binderKey" ((PCon "BinderId" (PVar "m") (PVar "i"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "@"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))
(DTypeSig false "walk" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EVar" (PVar "n")) (PVar "acc")) (EIf (EApp (EApp (EVar "holdsName") (EVar "n")) (EVar "sc")) (EBinOp "::" (EApp (EApp (EVar "UnstampedLocal") (EVar "n")) (EVar "loc")) (EVar "acc")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "UnresolvedName") (EVar "n")) (EVar "None")) (EVar "loc")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ERef" (PVar "n") (PCon "Local" (PVar "b"))) (PVar "acc")) (EIf (EApp (EApp (EApp (EVar "holdsBinder") (EVar "n")) (EVar "b")) (EVar "sc")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "DanglingLocal") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ERef" (PVar "n") (PCon "Global" PWild)) (PVar "acc")) (EIf (EApp (EApp (EVar "holdsName") (EVar "n")) (EVar "sc")) (EBinOp "::" (EApp (EApp (EVar "ShadowedGlobal") (EVar "n")) (EVar "loc")) (EVar "acc")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "f")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELam" (PVar "ps") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELet" PWild (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "pat"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "rhsScope") (EIf (EBinOp "&&" (EVar "isRec") (EApp (EVar "isPVar") (EVar "pat"))) (EVar "inner") (EVar "sc"))) (DoLet false false (PVar "acc1") (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "pat")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "inner")) (EVar "loc")) (EVar "e2")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "rhsScope")) (EVar "loc")) (EVar "e1")) (EVar "acc1"))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELetGroup" (PVar "binds") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EApp (EMethodRef "map") (EVar "letBinder")) (EVar "binds"))) (DoLet false false (PVar "groupScope") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "acc1") (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "groupScope")) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EApp (EVar "letBindsFaults") (EVar "groupScope")) (EVar "loc")) (EVar "binds")) (EVar "acc1"))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EMatch" (PVar "scrut") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "armsFaults") (EVar "sc")) (EVar "loc")) (EVar "arms")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "scrut")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "guardArmsFaults") (EVar "sc")) (EVar "loc")) (EVar "arms")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PVar "e") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "sc")) (EVar "loc")) (EApp (EVar "childExprs") (EVar "e"))) (EApp (EApp (EApp (EVar "nodeOrigins") (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "walkAll" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "walkAll" ((PVar "sc") (PVar "loc") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "x")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "letBindsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "letBindsFaults" ((PVar "sc") (PVar "loc") (PVar "lbs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "lb") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "letBindFaults") (EVar "sc")) (EVar "loc")) (EVar "lb")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "lbs0")) (EVar "acc0"))))
(DTypeSig false "armsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "armsFaults" ((PVar "sc") (PVar "loc") (PVar "arms0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "arm") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "armFaults") (EVar "sc")) (EVar "loc")) (EVar "arm")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "arms0")) (EVar "acc0"))))
(DTypeSig false "guardArmsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "guardArmsFaults" ((PVar "sc") (PVar "loc") (PVar "arms0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "arm") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "guardArmFaults") (EVar "sc")) (EVar "loc")) (EVar "arm")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "arms0")) (EVar "acc0"))))
(DTypeSig false "clausesFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "clausesFaults" ((PVar "sc") (PVar "loc") (PVar "clauses0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "FunClause" (PVar "ps") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "clauses0")) (EVar "acc0"))))
(DTypeSig false "isPVar" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isPVar" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isPVar" (PWild) (EVar "False"))
(DTypeSig false "letBinder" (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BinderId"))))
(DFunDef false "letBinder" ((PCon "LetBind" (PVar "n") PWild PWild (PVar "b"))) (ETuple (EVar "n") (EVar "b")))
(DTypeSig false "letBindFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "LetBind") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "letBindFaults" ((PVar "sc") (PVar "loc") (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "clausesFaults") (EVar "sc")) (EVar "loc")) (EVar "clauses")) (EVar "acc")))
(DTypeSig false "armFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Arm") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "armFaults" ((PVar "sc") (PVar "loc") (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "pat"))) (DoLet false false (PTuple (PVar "scope2") (PVar "acc1")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "gs")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "pat")) (EVar "acc"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "scope2")) (EVar "loc")) (EVar "body")) (EVar "acc1")))))
(DTypeSig false "guardArmFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "GuardArm") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "guardArmFaults" ((PVar "sc") (PVar "loc") (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "scope2") (PVar "acc1")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EVar "sc")) (EVar "loc")) (EVar "gs")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "scope2")) (EVar "loc")) (EVar "body")) (EVar "acc1")))))
(DTypeSig false "guardsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyTuple (TyCon "Scope") (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "guardsFaults" ((PVar "sc") PWild (PList) (PVar "acc")) (ETuple (EVar "sc") (EVar "acc")))
(DFunDef false "guardsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "GBool" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "guardsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))))))
(DTypeSig false "stmtsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "stmtsFaults" (PWild PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoAssign" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "inner")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EIf (EVar "isRec") (EVar "inner") (EVar "sc"))) (EVar "loc")) (EVar "e")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EVar "acc"))))))))
(DTypeSig true "declOriginFaults" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault"))))
(DFunDef false "declOriginFaults" ((PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EVar "declTyOrigins") (EVar "d")) (EListLit))))
(DTypeSig false "originFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "originFault" ((PVar "what") (PVar "n") (PCon "OriginUnresolved") (PVar "loc") (PVar "acc")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "UnresolvedOrigin") (EVar "what")) (EVar "n")) (EVar "None")) (EVar "loc")) (EVar "acc")))
(DFunDef false "originFault" (PWild PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "nodeOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "nodeOrigins" ((PVar "loc") (PCon "ERecordCreate" (PVar "n") (PVar "o") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "constructor"))) (EVar "n")) (EVar "o")) (EVar "loc")) (EVar "acc")))
(DFunDef false "nodeOrigins" ((PVar "loc") (PCon "EVariantUpdate" (PVar "n") (PVar "o") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "constructor"))) (EVar "n")) (EVar "o")) (EVar "loc")) (EVar "acc")))
(DFunDef false "nodeOrigins" ((PVar "loc") (PCon "EAnnot" PWild (PVar "t")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EVar "acc")))
(DFunDef false "nodeOrigins" ((PVar "loc") (PCon "EHeadAnnot" PWild (PVar "t")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EVar "acc")))
(DFunDef false "nodeOrigins" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "patsOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "patsOrigins" ((PVar "loc") (PVar "ps") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "p")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EVar "a")))) (EVar "acc")) (EVar "ps")))
(DTypeSig false "patOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "patOrigins" ((PVar "loc") (PCon "PCon" (PVar "c") (PVar "o") (PVar "ps")) (PVar "acc")) (EApp (EApp (EApp (EVar "patsOrigins") (EVar "loc")) (EVar "ps")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "constructor"))) (EVar "c")) (EVar "o")) (EVar "loc")) (EVar "acc"))))
(DFunDef false "patOrigins" ((PVar "loc") (PCon "PRec" (PVar "c") (PVar "o") (PVar "fs") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "recFieldsOrigins") (EVar "loc")) (EVar "fs")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "constructor"))) (EVar "c")) (EVar "o")) (EVar "loc")) (EVar "acc"))))
(DFunDef false "patOrigins" ((PVar "loc") (PCon "PCons" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "b")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "a")) (EVar "acc"))))
(DFunDef false "patOrigins" ((PVar "loc") (POr (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")) (PCon "POr" (PVar "ps"))) (PVar "acc")) (EApp (EApp (EApp (EVar "patsOrigins") (EVar "loc")) (EVar "ps")) (EVar "acc")))
(DFunDef false "patOrigins" ((PVar "loc") (PCon "PAs" PWild PWild PWild (PVar "p")) (PVar "acc")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EVar "acc")))
(DFunDef false "patOrigins" (PWild (PCon "PLoc" (PVar "loc") (PVar "p")) (PVar "acc")) (EApp (EApp (EApp (EVar "patOrigins") (EApp (EVar "Some") (EVar "loc"))) (EVar "p")) (EVar "acc")))
(DFunDef false "patOrigins" ((PVar "loc") (PCon "PAnn" (PVar "p") (PVar "t")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EVar "acc"))))
(DFunDef false "patOrigins" (PWild (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)) (PVar "acc")) (EVar "acc"))
(DTypeSig false "recFieldsOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "recFieldsOrigins" ((PVar "loc") (PVar "fs") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PCon "RecPatField" PWild PWild PWild (PVar "mp"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "b") (PVar "p")) (EApp (EApp (EApp (EVar "patOrigins") (EVar "loc")) (EVar "p")) (EVar "b")))) (EVar "a")) (EVar "mp")))) (EVar "acc")) (EVar "fs")))
(DTypeSig false "tyOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "tyOrigins" ((PVar "loc") (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "l")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "type"))) (EVar "n")) (EVar "o")) (EApp (EApp (EMethodRef "orElse") (EVar "l")) (EVar "loc"))) (EVar "acc")))
(DFunDef false "tyOrigins" ((PVar "loc") (POr (PCon "TyApp" (PVar "a") (PVar "b")) (PCon "TyFun" (PVar "a") (PVar "b"))) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "b")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "a")) (EVar "acc"))))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyTuple" (PVar "ts")) (PVar "acc")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "loc")) (EVar "ts")) (EVar "acc")))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EApp (EApp (EApp (EVar "atomsOrigins") (EVar "loc")) (EVar "atoms")) (EVar "acc"))))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyRow" (PVar "atoms") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "atomsOrigins") (EVar "loc")) (EVar "atoms")) (EVar "acc")))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyNamed" PWild (PVar "t") (PCon "Some" (PVar "a"))) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EApp (EApp (EApp (EVar "atomsOrigins") (EVar "loc")) (EListLit (EVar "a"))) (EVar "acc"))))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyNamed" PWild (PVar "t") (PCon "None")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EVar "acc")))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyQual" (PVar "t") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EVar "acc")))
(DFunDef false "tyOrigins" ((PVar "loc") (PCon "TyConstrained" (PVar "cs") (PVar "t")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EApp (EApp (EApp (EVar "constraintsOrigins") (EVar "loc")) (EVar "cs")) (EVar "acc"))))
(DFunDef false "tyOrigins" (PWild (POr (PCon "TyVar" PWild) (PCon "TyAuth" PWild PWild)) (PVar "acc")) (EVar "acc"))
(DTypeSig false "tysOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "tysOrigins" ((PVar "loc") (PVar "ts") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "t")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "loc")) (EVar "t")) (EVar "a")))) (EVar "acc")) (EVar "ts")))
(DTypeSig false "atomsOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "atomsOrigins" ((PVar "loc") (PVar "atoms") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "effect label"))) (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin")) (EApp (EApp (EMethodRef "orElse") (EFieldAccess (EVar "a") "eatLoc")) (EVar "loc"))) (EVar "acc2")))) (EVar "acc")) (EVar "atoms")))
(DTypeSig false "constraintsOrigins" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "constraintsOrigins" ((PVar "loc") (PVar "cs") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "c")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "loc")) (EFieldAccess (EVar "c") "constraintArgs")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "interface"))) (EFieldAccess (EVar "c") "constraintHead")) (EFieldAccess (EVar "c") "constraintOrigin")) (EVar "loc")) (EVar "acc2"))))) (EVar "acc")) (EVar "cs")))
(DTypeSig false "declTyOrigins" (TyFun (TyCon "Decl") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "declTyOrigins" ((PCon "DTypeSig" PWild PWild (PVar "t") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "None")) (EVar "t")) (EVar "acc")))
(DFunDef false "declTyOrigins" ((PCon "DExtern" (PVar "d")) (PVar "acc")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "None")) (EFieldAccess (EVar "d") "edTy")) (EVar "acc")))
(DFunDef false "declTyOrigins" ((PRec "DData" ((rf "dataParamKinds" None) (rf "dataCtors" None) (rf "dataCtorBinders" None)) false) (PVar "acc")) (EApp (EApp (EVar "optKindsOrigins") (EVar "dataParamKinds")) (EApp (EApp (EVar "kindsOrigins") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "bs")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "bs")))) (EVar "dataCtorBinders"))) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "None")) (EApp (EApp (EDictApp "flatMap") (EVar "variantFieldTys")) (EVar "dataCtors"))) (EVar "acc")))))
(DFunDef false "declTyOrigins" ((PRec "DInterface" ((rf "typaramKinds" None) (rf "supers" None) (rf "methods" None)) false) (PVar "acc")) (EApp (EApp (EVar "optKindsOrigins") (EVar "typaramKinds")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "None")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "IfaceMethod" PWild (PVar "t") PWild PWild)) (EVar "t"))) (EVar "methods"))) (EApp (EApp (EVar "supersOrigins") (EVar "supers")) (EVar "acc")))))
(DFunDef false "declTyOrigins" ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "implOrigin" None) (rf "implSource" None)) false) (PVar "acc")) (EApp (EApp (EVar "requiresOrigins") (EVar "reqs")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "None")) (EVar "tys")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "interface"))) (EVar "iface")) (EVar "implOrigin")) (EApp (EVar "implIfaceLoc") (EVar "implSource"))) (EVar "acc")))))
(DFunDef false "declTyOrigins" ((PRec "DTypeAlias" ((rf "tyAliasParamKinds" None) (rf "tyAliasRhs" None)) false) (PVar "acc")) (EApp (EApp (EVar "optKindsOrigins") (EVar "tyAliasParamKinds")) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "None")) (EVar "tyAliasRhs")) (EVar "acc"))))
(DFunDef false "declTyOrigins" ((PRec "DNewtype" ((rf "newtypeParamKinds" None) (rf "newtypeCtorBinders" None) (rf "newtypeFieldTy" None)) false) (PVar "acc")) (EApp (EApp (EVar "optKindsOrigins") (EVar "newtypeParamKinds")) (EApp (EApp (EVar "kindsOrigins") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "newtypeCtorBinders"))) (EApp (EApp (EApp (EVar "tyOrigins") (EVar "None")) (EVar "newtypeFieldTy")) (EVar "acc")))))
(DFunDef false "declTyOrigins" ((PCon "DAttrib" PWild (PVar "d")) (PVar "acc")) (EApp (EApp (EVar "declTyOrigins") (EVar "d")) (EVar "acc")))
(DFunDef false "declTyOrigins" (PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "supersOrigins" (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "supersOrigins" ((PVar "supers") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "interface"))) (EFieldAccess (EVar "s") "superHead")) (EFieldAccess (EVar "s") "superOrigin")) (EVar "None")) (EVar "acc2")))) (EVar "acc")) (EVar "supers")))
(DTypeSig false "requiresOrigins" (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "requiresOrigins" ((PVar "reqs") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "r")) (EApp (EApp (EApp (EVar "tysOrigins") (EVar "None")) (EFieldAccess (EVar "r") "requireArgs")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "interface"))) (EFieldAccess (EVar "r") "requireHead")) (EFieldAccess (EVar "r") "requireOrigin")) (EVar "None")) (EVar "acc2"))))) (EVar "acc")) (EVar "reqs")))
(DTypeSig false "kindsOrigins" (TyFun (TyApp (TyCon "List") (TyCon "KindAnn")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "kindsOrigins" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "kindsOrigins" ((PCons (PCon "KindAuthority" (PVar "l") (PVar "o") PWild (PVar "loc")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "kindsOrigins") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "originFault") (ELit (LString "effect label"))) (EVar "l")) (EVar "o")) (EVar "loc")) (EVar "acc"))))
(DFunDef false "kindsOrigins" ((PCons (PCon "KindArrow" (PVar "a") (PVar "b")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "kindsOrigins") (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))) (EVar "acc")))
(DFunDef false "kindsOrigins" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "kindsOrigins") (EVar "rest")) (EVar "acc")))
(DTypeSig false "optKindsOrigins" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "optKindsOrigins" ((PVar "ks") (PVar "acc")) (EApp (EApp (EVar "kindsOrigins") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EVar "k"))) (EVar "ks"))) (EVar "acc")))
