# META
source_lines=385
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolved_check.mdk — the scope invariants of a stamped tree.
--
-- Resolve's stamp walk (`stampExpr`, compiler/frontend/resolve.mdk) turns an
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
--     the namespace `i` says (`globalFaults`).  The graph's declarations are
--     the caller's predicate, so this module reads no scope;
--   * an `EVar` no local binder holds (clause 1).  In a module resolve accepted
--     every variable occurrence names a declaration, so the stamp leaves none:
--     a top-level binder of the module, a constructor, and an imported,
--     prelude, runtime-catalog, generated, qualified or own-method value is
--     `Global`, in core's own tree too.  A module resolve rejected keeps the
--     `EVar` its error names, so the caller drops this fault there
--     (`clauseOneIn`).

import frontend.ast.{
  Arm(..),
  BinderId(..),
  Decl,
  DoStmt(..),
  Expr(..),
  FunClause(..),
  Guard(..),
  GuardArm(..),
  Ident(..),
  LetBind(..),
  Loc,
  NameRef(..),
  Ns(..),
  Pat(..),
  PropParam(..),
  identModule,
  patBinders,
}
import frontend.ast_walk.{BodyOwner(..), DeclBody(..), childExprs, declBodies}
import support.util.{reverseL}

-- A violated scope invariant, with the span of the nearest enclosing `ELoc`
-- where the tree has one.
public export data RefFault =
  | DanglingLocal String BinderId (Option Loc)
  | UnstampedLocal String (Option Loc)
  | ShadowedGlobal String (Option Loc)
  | SharedBinder String BinderId (Option Loc)
  | UndeclaredGlobal String Ident (Option Loc)
  | UnresolvedName String (Option String) (Option Loc)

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

refFaultMessage (UnresolvedName n m _) =
  "internal error: the variable `\{n}` was left unresolved in module `\{moduleLabel m}`, which resolve accepted"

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
refFaultLoc (UnresolvedName _ _ l) = l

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
clauseOneFault _ _ f = [f]

-- The faults of every expression body a declaration holds.
export
localRefFaults : Decl -> List RefFault
localRefFaults d = reverseL (bodiesFaults (declBodies d) [])

-- The faults of one clause: its parameters bind over its body.
export
clauseRefFaults : List Pat -> Expr -> List RefFault
clauseRefFaults ps body = reverseL (paramsFaults ps [] None body [])

-- The clause-3 faults of every expression body a declaration holds: each
-- `Global i` for which [declared] answers `False`.
export
localGlobalFaults : (Ident -> Bool) -> Decl -> List RefFault
localGlobalFaults declared d =
  reverseL (bodiesGlobalFaults declared (declBodies d) [])

-- The clause-3 faults of one clause body.
export
clauseGlobalFaults : (Ident -> Bool) -> Expr -> List RefFault
clauseGlobalFaults declared body = reverseL (globalFaults declared None body [])

bodiesGlobalFaults : (Ident -> Bool) ->
  List DeclBody ->
  List RefFault ->
  List RefFault
bodiesGlobalFaults _ [] acc = acc
bodiesGlobalFaults declared ((DeclBody _ body) :: rest) acc =
  bodiesGlobalFaults declared rest (globalFaults declared None body acc)

-- Faults are consed onto [acc], so a caller reverses once at the end.  The
-- walk reads no scope: a `Global` is checked wherever it stands.
globalFaults : (Ident -> Bool) ->
  Option Loc ->
  Expr ->
  List RefFault ->
  List RefFault
globalFaults declared loc0 e0 acc0 = go loc0 e0 acc0
  where
    go loc (ERef n (Global i)) acc = checkDeclared loc n i acc
    go loc (EMethodAt n (Global i) _) acc = checkDeclared loc n i acc
    go loc (EDictAt n (Global i) _) acc = checkDeclared loc n i acc
    go _ (ELoc l e) acc = go (Some l) e acc
    go loc e acc = goAll loc (childExprs e) acc
    checkDeclared loc n i acc =
      if declared i then acc else UndeclaredGlobal n i loc :: acc
    goAll _ [] acc = acc
    goAll loc (x :: rest) acc = goAll loc rest (go loc x acc)

-- Every binder in scope, innermost first.  A body's scope holds a handful of
-- binders, so a cons per binder and a scan per reference allocate less than a
-- persistent map keyed by name.
type Scope = List (String, BinderId)

holdsName : String -> Scope -> Bool
holdsName _ [] = False
holdsName n ((m, _) :: rest) = n == m || holdsName n rest

-- Whether [b] is the innermost binder of [n]: the scope is innermost first, so
-- the first entry spelling [n] is the one a read must name.
holdsBinder : String -> BinderId -> Scope -> Bool
holdsBinder n b sc = go sc
  where
    go [] = False
    go ((m, c) :: rest) = if n == m then b == c else go rest

bodiesFaults : List DeclBody -> List RefFault -> List RefFault
bodiesFaults [] acc = acc
bodiesFaults ((DeclBody owner body) :: rest) acc =
  bodiesFaults rest (ownerFaults owner body acc)

ownerFaults : BodyOwner -> Expr -> List RefFault -> List RefFault
ownerFaults (OwnerClause _ ps) body acc = paramsFaults ps [] None body acc
ownerFaults (OwnerImplMethod _ _ ps) body acc = paramsFaults ps [] None body acc
ownerFaults (OwnerIfaceDefault _ _ ps) body acc =
  paramsFaults ps [] None body acc
ownerFaults (OwnerLetGroup _ ps) body acc = paramsFaults ps [] None body acc
ownerFaults (OwnerTest _) body acc = walk [] None body acc
ownerFaults (OwnerProp _ params) body acc =
  scopedFaults (map ((PropParam x _ b _) => (x, b)) params) [] None body acc

paramsFaults : List Pat ->
  Scope ->
  Option Loc ->
  Expr ->
  List RefFault ->
  List RefFault
paramsFaults ps sc loc body acc =
  scopedFaults (flatMap patBinders ps) sc loc body acc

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
insertBinders (nb :: rest) sc = insertBinders rest (nb :: sc)

-- One fault per binder that repeats an earlier binder's id.
sharedFaults : List (String, BinderId) ->
  Option Loc ->
  List RefFault ->
  List RefFault
sharedFaults [] _ acc = acc
sharedFaults [_] _ acc = acc
sharedFaults binders loc acc = sharedGo binders [] loc acc

sharedGo : List (String, BinderId) ->
  List BinderId ->
  Option Loc ->
  List RefFault ->
  List RefFault
sharedGo [] _ _ acc = acc
sharedGo ((n, b) :: rest) seen loc acc =
  if any (== b) seen then
    sharedGo rest seen loc (SharedBinder n b loc :: acc)
  else
    sharedGo rest (b :: seen) loc acc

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
  let acc1 = sharedFaults binders loc acc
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
walk sc loc e acc = walkAll sc loc (childExprs e) acc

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
      (sharedFaults binders loc acc)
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
    (sharedFaults binders loc (walk sc loc e acc))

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
stmtsFaults sc loc ((DoFieldAssign _ _ e) :: rest) acc =
  stmtsFaults sc loc rest (walk sc loc e acc)
stmtsFaults sc loc ((DoBind p e) :: rest) acc =
  let binders = patBinders p
  stmtsFaults
    (insertBinders binders sc)
    loc
    rest
    (sharedFaults binders loc (walk sc loc e acc))
stmtsFaults sc loc ((DoLet _ isRec p e _) :: rest) acc =
  let binders = patBinders p
  let inner = insertBinders binders sc
  stmtsFaults
    inner
    loc
    rest
    (walk (if isRec then inner else sc) loc e (sharedFaults binders loc acc))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "BinderId" true) (mem "Decl" false) (mem "DoStmt" true) (mem "Expr" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Ident" true) (mem "LetBind" true) (mem "Loc" false) (mem "NameRef" true) (mem "Ns" true) (mem "Pat" true) (mem "PropParam" true) (mem "identModule" false) (mem "patBinders" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DData Public "RefFault" () ((variant "DanglingLocal" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnstampedLocal" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ShadowedGlobal" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "SharedBinder" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UndeclaredGlobal" (ConPos (TyCon "String") (TyCon "Ident") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnresolvedName" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig true "refFaultMessage" (TyFun (TyCon "RefFault") (TyCon "String")))
(DFunDef false "refFaultMessage" ((PCon "DanglingLocal" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the stamped reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ", which is not the innermost binder of that name in scope"))))
(DFunDef false "refFaultMessage" ((PCon "UnstampedLocal" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is held by a local binder in scope but was left unstamped"))))
(DFunDef false "refFaultMessage" ((PCon "ShadowedGlobal" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` was stamped as a top-level name but a local binder in scope holds it"))))
(DFunDef false "refFaultMessage" ((PCon "SharedBinder" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: two binders of one scope (`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` among them) share binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DFunDef false "refFaultMessage" ((PCon "UndeclaredGlobal" (PVar "n") (PAs "i" (PCon "Ident" (PVar "ns") PWild (PVar "m"))) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the stamped reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names the "))) (EApp (EVar "$core.display") (EApp (EVar "nsLabel") (EVar "ns")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` of module `"))) (EApp (EVar "$core.display") (EApp (EVar "identModule") (EVar "i")))) (ELit (LString "`, which no declaration of the module graph provides"))))
(DFunDef false "refFaultMessage" ((PCon "UnresolvedName" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` was left unresolved in module `"))) (EApp (EVar "$core.display") (EApp (EVar "moduleLabel") (EVar "m")))) (ELit (LString "`, which resolve accepted"))))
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
(DFunDef false "refFaultLoc" ((PCon "UnresolvedName" PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "clauseOneIn" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "clauseOneIn" (PWild PWild (PList)) (EListLit))
(DFunDef false "clauseOneIn" ((PVar "m") (PVar "accepted") (PVar "faults")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "clauseOneFault") (EVar "m")) (EVar "accepted"))) (EVar "faults")))
(DTypeSig false "clauseOneFault" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "RefFault") (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "clauseOneFault" ((PVar "m") (PVar "accepted") (PCon "UnresolvedName" (PVar "n") PWild (PVar "l"))) (EIf (EVar "accepted") (EListLit (EApp (EApp (EApp (EVar "UnresolvedName") (EVar "n")) (EApp (EVar "Some") (EVar "m"))) (EVar "l"))) (EListLit)))
(DFunDef false "clauseOneFault" (PWild PWild (PVar "f")) (EListLit (EVar "f")))
(DTypeSig true "localRefFaults" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault"))))
(DFunDef false "localRefFaults" ((PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EVar "bodiesFaults") (EApp (EVar "declBodies") (EVar "d"))) (EListLit))))
(DTypeSig true "clauseRefFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "clauseRefFaults" ((PVar "ps") (PVar "body")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EListLit)) (EVar "None")) (EVar "body")) (EListLit))))
(DTypeSig true "localGlobalFaults" (TyFun (TyFun (TyCon "Ident") (TyCon "Bool")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "localGlobalFaults" ((PVar "declared") (PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "bodiesGlobalFaults") (EVar "declared")) (EApp (EVar "declBodies") (EVar "d"))) (EListLit))))
(DTypeSig true "clauseGlobalFaults" (TyFun (TyFun (TyCon "Ident") (TyCon "Bool")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "clauseGlobalFaults" ((PVar "declared") (PVar "body")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "globalFaults") (EVar "declared")) (EVar "None")) (EVar "body")) (EListLit))))
(DTypeSig false "bodiesGlobalFaults" (TyFun (TyFun (TyCon "Ident") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "bodiesGlobalFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bodiesGlobalFaults" ((PVar "declared") (PCons (PCon "DeclBody" PWild (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "bodiesGlobalFaults") (EVar "declared")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "globalFaults") (EVar "declared")) (EVar "None")) (EVar "body")) (EVar "acc"))))
(DTypeSig false "globalFaults" (TyFun (TyFun (TyCon "Ident") (TyCon "Bool")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "globalFaults" ((PVar "declared") (PVar "loc0") (PVar "e0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "loc") (PCon "ERef" (PVar "n") (PCon "Global" (PVar "i"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkDeclared") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause ((PVar "loc") (PCon "EMethodAt" (PVar "n") (PCon "Global" (PVar "i")) PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkDeclared") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause ((PVar "loc") (PCon "EDictAt" (PVar "n") (PCon "Global" (PVar "i")) PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkDeclared") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause (PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "acc"))) (clause ((PVar "loc") (PVar "e") (PVar "acc")) (EApp (EApp (EApp (EVar "goAll") (EVar "loc")) (EApp (EVar "childExprs") (EVar "e"))) (EVar "acc")))) (lgb "checkDeclared" (clause ((PVar "loc") (PVar "n") (PVar "i") (PVar "acc")) (EIf (EApp (EVar "declared") (EVar "i")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "UndeclaredGlobal") (EVar "n")) (EVar "i")) (EVar "loc")) (EVar "acc"))))) (lgb "goAll" (clause (PWild (PList) (PVar "acc")) (EVar "acc")) (clause ((PVar "loc") (PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "goAll") (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "go") (EVar "loc")) (EVar "x")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "loc0")) (EVar "e0")) (EVar "acc0"))))
(DTypeAlias false "Scope" () (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))))
(DTypeSig false "holdsName" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyCon "Bool"))))
(DFunDef false "holdsName" (PWild (PList)) (EVar "False"))
(DFunDef false "holdsName" ((PVar "n") (PCons (PTuple (PVar "m") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "n") (EVar "m")) (EApp (EApp (EVar "holdsName") (EVar "n")) (EVar "rest"))))
(DTypeSig false "holdsBinder" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Scope") (TyCon "Bool")))))
(DFunDef false "holdsBinder" ((PVar "n") (PVar "b") (PVar "sc")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PTuple (PVar "m") (PVar "c")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EBinOp "==" (EVar "b") (EVar "c")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "sc"))))
(DTypeSig false "bodiesFaults" (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "bodiesFaults" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bodiesFaults" ((PCons (PCon "DeclBody" (PVar "owner") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bodiesFaults") (EVar "rest")) (EApp (EApp (EApp (EVar "ownerFaults") (EVar "owner")) (EVar "body")) (EVar "acc"))))
(DTypeSig false "ownerFaults" (TyFun (TyCon "BodyOwner") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "ownerFaults" ((PCon "OwnerClause" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerImplMethod" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerIfaceDefault" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerLetGroup" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerTest" PWild) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerProp" PWild (PVar "params")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EVar "map") (ELam ((PCon "PropParam" (PVar "x") PWild (PVar "b") PWild)) (ETuple (EVar "x") (EVar "b")))) (EVar "params"))) (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DTypeSig false "paramsFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "paramsFaults" ((PVar "ps") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "ps"))) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))
(DTypeSig false "scopedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "scopedFaults" ((PVar "binders") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))))
(DTypeSig false "insertBinders" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "insertBinders" ((PList) (PVar "sc")) (EVar "sc"))
(DFunDef false "insertBinders" ((PCons (PVar "nb") (PVar "rest")) (PVar "sc")) (EApp (EApp (EVar "insertBinders") (EVar "rest")) (EBinOp "::" (EVar "nb") (EVar "sc"))))
(DTypeSig false "sharedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "sharedFaults" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedFaults" ((PList PWild) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedFaults" ((PVar "binders") (PVar "loc") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "binders")) (EListLit)) (EVar "loc")) (EVar "acc")))
(DTypeSig false "sharedGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "List") (TyCon "BinderId")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "sharedGo" ((PList) PWild PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedGo" ((PCons (PTuple (PVar "n") (PVar "b")) (PVar "rest")) (PVar "seen") (PVar "loc") (PVar "acc")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "b")))) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EVar "seen")) (EVar "loc")) (EBinOp "::" (EApp (EApp (EApp (EVar "SharedBinder") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc"))) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EBinOp "::" (EVar "b") (EVar "seen"))) (EVar "loc")) (EVar "acc"))))
(DTypeSig false "walk" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EVar" (PVar "n")) (PVar "acc")) (EIf (EApp (EApp (EVar "holdsName") (EVar "n")) (EVar "sc")) (EBinOp "::" (EApp (EApp (EVar "UnstampedLocal") (EVar "n")) (EVar "loc")) (EVar "acc")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "UnresolvedName") (EVar "n")) (EVar "None")) (EVar "loc")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ERef" (PVar "n") (PCon "Local" (PVar "b"))) (PVar "acc")) (EIf (EApp (EApp (EApp (EVar "holdsBinder") (EVar "n")) (EVar "b")) (EVar "sc")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "DanglingLocal") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ERef" (PVar "n") (PCon "Global" PWild)) (PVar "acc")) (EIf (EApp (EApp (EVar "holdsName") (EVar "n")) (EVar "sc")) (EBinOp "::" (EApp (EApp (EVar "ShadowedGlobal") (EVar "n")) (EVar "loc")) (EVar "acc")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "f")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELam" (PVar "ps") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELet" PWild (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "pat"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "rhsScope") (EIf (EBinOp "&&" (EVar "isRec") (EApp (EVar "isPVar") (EVar "pat"))) (EVar "inner") (EVar "sc"))) (DoLet false false (PVar "acc1") (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "inner")) (EVar "loc")) (EVar "e2")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "rhsScope")) (EVar "loc")) (EVar "e1")) (EVar "acc1"))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELetGroup" (PVar "binds") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EApp (EVar "map") (EVar "letBinder")) (EVar "binds"))) (DoLet false false (PVar "groupScope") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "acc1") (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "groupScope")) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EApp (EVar "letBindsFaults") (EVar "groupScope")) (EVar "loc")) (EVar "binds")) (EVar "acc1"))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EMatch" (PVar "scrut") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "armsFaults") (EVar "sc")) (EVar "loc")) (EVar "arms")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "scrut")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "guardArmsFaults") (EVar "sc")) (EVar "loc")) (EVar "arms")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PVar "e") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "sc")) (EVar "loc")) (EApp (EVar "childExprs") (EVar "e"))) (EVar "acc")))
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
(DFunDef false "armFaults" ((PVar "sc") (PVar "loc") (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "pat"))) (DoLet false false (PTuple (PVar "scope2") (PVar "acc1")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "gs")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "scope2")) (EVar "loc")) (EVar "body")) (EVar "acc1")))))
(DTypeSig false "guardArmFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "GuardArm") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "guardArmFaults" ((PVar "sc") (PVar "loc") (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "scope2") (PVar "acc1")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EVar "sc")) (EVar "loc")) (EVar "gs")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "scope2")) (EVar "loc")) (EVar "body")) (EVar "acc1")))))
(DTypeSig false "guardsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyTuple (TyCon "Scope") (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "guardsFaults" ((PVar "sc") PWild (PList) (PVar "acc")) (ETuple (EVar "sc") (EVar "acc")))
(DFunDef false "guardsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "GBool" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "guardsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc")))))))
(DTypeSig false "stmtsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "stmtsFaults" (PWild PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoAssign" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoFieldAssign" PWild PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc")))))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "inner")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EIf (EVar "isRec") (EVar "inner") (EVar "sc"))) (EVar "loc")) (EVar "e")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "BinderId" true) (mem "Decl" false) (mem "DoStmt" true) (mem "Expr" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Ident" true) (mem "LetBind" true) (mem "Loc" false) (mem "NameRef" true) (mem "Ns" true) (mem "Pat" true) (mem "PropParam" true) (mem "identModule" false) (mem "patBinders" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DData Public "RefFault" () ((variant "DanglingLocal" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnstampedLocal" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ShadowedGlobal" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "SharedBinder" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UndeclaredGlobal" (ConPos (TyCon "String") (TyCon "Ident") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnresolvedName" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig true "refFaultMessage" (TyFun (TyCon "RefFault") (TyCon "String")))
(DFunDef false "refFaultMessage" ((PCon "DanglingLocal" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the stamped reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ", which is not the innermost binder of that name in scope"))))
(DFunDef false "refFaultMessage" ((PCon "UnstampedLocal" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is held by a local binder in scope but was left unstamped"))))
(DFunDef false "refFaultMessage" ((PCon "ShadowedGlobal" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` was stamped as a top-level name but a local binder in scope holds it"))))
(DFunDef false "refFaultMessage" ((PCon "SharedBinder" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: two binders of one scope (`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` among them) share binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DFunDef false "refFaultMessage" ((PCon "UndeclaredGlobal" (PVar "n") (PAs "i" (PCon "Ident" (PVar "ns") PWild (PVar "m"))) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the stamped reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names the "))) (EApp (EVar "$core.display") (EApp (EVar "nsLabel") (EVar "ns")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` of module `"))) (EApp (EVar "$core.display") (EApp (EVar "identModule") (EVar "i")))) (ELit (LString "`, which no declaration of the module graph provides"))))
(DFunDef false "refFaultMessage" ((PCon "UnresolvedName" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` was left unresolved in module `"))) (EApp (EVar "$core.display") (EApp (EVar "moduleLabel") (EVar "m")))) (ELit (LString "`, which resolve accepted"))))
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
(DFunDef false "refFaultLoc" ((PCon "UnresolvedName" PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "clauseOneIn" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "clauseOneIn" (PWild PWild (PList)) (EListLit))
(DFunDef false "clauseOneIn" ((PVar "m") (PVar "accepted") (PVar "faults")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "clauseOneFault") (EVar "m")) (EVar "accepted"))) (EVar "faults")))
(DTypeSig false "clauseOneFault" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "RefFault") (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "clauseOneFault" ((PVar "m") (PVar "accepted") (PCon "UnresolvedName" (PVar "n") PWild (PVar "l"))) (EIf (EVar "accepted") (EListLit (EApp (EApp (EApp (EVar "UnresolvedName") (EVar "n")) (EApp (EVar "Some") (EVar "m"))) (EVar "l"))) (EListLit)))
(DFunDef false "clauseOneFault" (PWild PWild (PVar "f")) (EListLit (EVar "f")))
(DTypeSig true "localRefFaults" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault"))))
(DFunDef false "localRefFaults" ((PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EVar "bodiesFaults") (EApp (EVar "declBodies") (EVar "d"))) (EListLit))))
(DTypeSig true "clauseRefFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "clauseRefFaults" ((PVar "ps") (PVar "body")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EListLit)) (EVar "None")) (EVar "body")) (EListLit))))
(DTypeSig true "localGlobalFaults" (TyFun (TyFun (TyCon "Ident") (TyCon "Bool")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "localGlobalFaults" ((PVar "declared") (PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "bodiesGlobalFaults") (EVar "declared")) (EApp (EVar "declBodies") (EVar "d"))) (EListLit))))
(DTypeSig true "clauseGlobalFaults" (TyFun (TyFun (TyCon "Ident") (TyCon "Bool")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "clauseGlobalFaults" ((PVar "declared") (PVar "body")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "globalFaults") (EVar "declared")) (EVar "None")) (EVar "body")) (EListLit))))
(DTypeSig false "bodiesGlobalFaults" (TyFun (TyFun (TyCon "Ident") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "bodiesGlobalFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bodiesGlobalFaults" ((PVar "declared") (PCons (PCon "DeclBody" PWild (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "bodiesGlobalFaults") (EVar "declared")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "globalFaults") (EVar "declared")) (EVar "None")) (EVar "body")) (EVar "acc"))))
(DTypeSig false "globalFaults" (TyFun (TyFun (TyCon "Ident") (TyCon "Bool")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "globalFaults" ((PVar "declared") (PVar "loc0") (PVar "e0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "loc") (PCon "ERef" (PVar "n") (PCon "Global" (PVar "i"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkDeclared") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause ((PVar "loc") (PCon "EMethodAt" (PVar "n") (PCon "Global" (PVar "i")) PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkDeclared") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause ((PVar "loc") (PCon "EDictAt" (PVar "n") (PCon "Global" (PVar "i")) PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "checkDeclared") (EVar "loc")) (EVar "n")) (EVar "i")) (EVar "acc"))) (clause (PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "acc"))) (clause ((PVar "loc") (PVar "e") (PVar "acc")) (EApp (EApp (EApp (EVar "goAll") (EVar "loc")) (EApp (EVar "childExprs") (EVar "e"))) (EVar "acc")))) (lgb "checkDeclared" (clause ((PVar "loc") (PVar "n") (PVar "i") (PVar "acc")) (EIf (EApp (EVar "declared") (EVar "i")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "UndeclaredGlobal") (EVar "n")) (EVar "i")) (EVar "loc")) (EVar "acc"))))) (lgb "goAll" (clause (PWild (PList) (PVar "acc")) (EVar "acc")) (clause ((PVar "loc") (PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "goAll") (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "go") (EVar "loc")) (EVar "x")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "go") (EVar "loc0")) (EVar "e0")) (EVar "acc0"))))
(DTypeAlias false "Scope" () (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))))
(DTypeSig false "holdsName" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyCon "Bool"))))
(DFunDef false "holdsName" (PWild (PList)) (EVar "False"))
(DFunDef false "holdsName" ((PVar "n") (PCons (PTuple (PVar "m") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "n") (EVar "m")) (EApp (EApp (EVar "holdsName") (EVar "n")) (EVar "rest"))))
(DTypeSig false "holdsBinder" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Scope") (TyCon "Bool")))))
(DFunDef false "holdsBinder" ((PVar "n") (PVar "b") (PVar "sc")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PTuple (PVar "m") (PVar "c")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EBinOp "==" (EVar "b") (EVar "c")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "sc"))))
(DTypeSig false "bodiesFaults" (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "bodiesFaults" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bodiesFaults" ((PCons (PCon "DeclBody" (PVar "owner") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bodiesFaults") (EVar "rest")) (EApp (EApp (EApp (EVar "ownerFaults") (EVar "owner")) (EVar "body")) (EVar "acc"))))
(DTypeSig false "ownerFaults" (TyFun (TyCon "BodyOwner") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "ownerFaults" ((PCon "OwnerClause" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerImplMethod" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerIfaceDefault" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerLetGroup" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerTest" PWild) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerProp" PWild (PVar "params")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EMethodRef "map") (ELam ((PCon "PropParam" (PVar "x") PWild (PVar "b") PWild)) (ETuple (EVar "x") (EVar "b")))) (EVar "params"))) (EListLit)) (EVar "None")) (EVar "body")) (EVar "acc")))
(DTypeSig false "paramsFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "paramsFaults" ((PVar "ps") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "ps"))) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))
(DTypeSig false "scopedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "scopedFaults" ((PVar "binders") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))))
(DTypeSig false "insertBinders" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "insertBinders" ((PList) (PVar "sc")) (EVar "sc"))
(DFunDef false "insertBinders" ((PCons (PVar "nb") (PVar "rest")) (PVar "sc")) (EApp (EApp (EVar "insertBinders") (EVar "rest")) (EBinOp "::" (EVar "nb") (EVar "sc"))))
(DTypeSig false "sharedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "sharedFaults" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedFaults" ((PList PWild) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedFaults" ((PVar "binders") (PVar "loc") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "binders")) (EListLit)) (EVar "loc")) (EVar "acc")))
(DTypeSig false "sharedGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "List") (TyCon "BinderId")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "sharedGo" ((PList) PWild PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedGo" ((PCons (PTuple (PVar "n") (PVar "b")) (PVar "rest")) (PVar "seen") (PVar "loc") (PVar "acc")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "b")))) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EVar "seen")) (EVar "loc")) (EBinOp "::" (EApp (EApp (EApp (EVar "SharedBinder") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc"))) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EBinOp "::" (EVar "b") (EVar "seen"))) (EVar "loc")) (EVar "acc"))))
(DTypeSig false "walk" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EVar" (PVar "n")) (PVar "acc")) (EIf (EApp (EApp (EVar "holdsName") (EVar "n")) (EVar "sc")) (EBinOp "::" (EApp (EApp (EVar "UnstampedLocal") (EVar "n")) (EVar "loc")) (EVar "acc")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "UnresolvedName") (EVar "n")) (EVar "None")) (EVar "loc")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ERef" (PVar "n") (PCon "Local" (PVar "b"))) (PVar "acc")) (EIf (EApp (EApp (EApp (EVar "holdsBinder") (EVar "n")) (EVar "b")) (EVar "sc")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "DanglingLocal") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ERef" (PVar "n") (PCon "Global" PWild)) (PVar "acc")) (EIf (EApp (EApp (EVar "holdsName") (EVar "n")) (EVar "sc")) (EBinOp "::" (EApp (EApp (EVar "ShadowedGlobal") (EVar "n")) (EVar "loc")) (EVar "acc")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "f")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELam" (PVar "ps") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELet" PWild (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "pat"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "rhsScope") (EIf (EBinOp "&&" (EVar "isRec") (EApp (EVar "isPVar") (EVar "pat"))) (EVar "inner") (EVar "sc"))) (DoLet false false (PVar "acc1") (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "inner")) (EVar "loc")) (EVar "e2")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "rhsScope")) (EVar "loc")) (EVar "e1")) (EVar "acc1"))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELetGroup" (PVar "binds") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EApp (EMethodRef "map") (EVar "letBinder")) (EVar "binds"))) (DoLet false false (PVar "groupScope") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "acc1") (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "groupScope")) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EApp (EVar "letBindsFaults") (EVar "groupScope")) (EVar "loc")) (EVar "binds")) (EVar "acc1"))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EMatch" (PVar "scrut") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "armsFaults") (EVar "sc")) (EVar "loc")) (EVar "arms")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "scrut")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "guardArmsFaults") (EVar "sc")) (EVar "loc")) (EVar "arms")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PVar "e") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walkAll") (EVar "sc")) (EVar "loc")) (EApp (EVar "childExprs") (EVar "e"))) (EVar "acc")))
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
(DFunDef false "armFaults" ((PVar "sc") (PVar "loc") (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "pat"))) (DoLet false false (PTuple (PVar "scope2") (PVar "acc1")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "gs")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "scope2")) (EVar "loc")) (EVar "body")) (EVar "acc1")))))
(DTypeSig false "guardArmFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "GuardArm") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "guardArmFaults" ((PVar "sc") (PVar "loc") (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "scope2") (PVar "acc1")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EVar "sc")) (EVar "loc")) (EVar "gs")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "scope2")) (EVar "loc")) (EVar "body")) (EVar "acc1")))))
(DTypeSig false "guardsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyTuple (TyCon "Scope") (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "guardsFaults" ((PVar "sc") PWild (PList) (PVar "acc")) (ETuple (EVar "sc") (EVar "acc")))
(DFunDef false "guardsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "GBool" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "guardsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "guardsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc")))))))
(DTypeSig false "stmtsFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "stmtsFaults" (PWild PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoAssign" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoFieldAssign" PWild PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc"))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "e")) (EVar "acc")))))))
(DFunDef false "stmtsFaults" ((PVar "sc") (PVar "loc") (PCons (PCon "DoLet" PWild (PVar "isRec") (PVar "p") (PVar "e") PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "p"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "inner")) (EVar "loc")) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "walk") (EIf (EVar "isRec") (EVar "inner") (EVar "sc"))) (EVar "loc")) (EVar "e")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc")))))))
