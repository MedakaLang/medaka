# META
source_lines=256
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolved_check.mdk — the scope invariants of a stamped tree.
--
-- Resolve's stamp walk (`stampExpr`, compiler/frontend/resolve.mdk) turns an
-- `EVar` that a local binder holds into `ERef n (Local b)`.  This module reads a
-- stamped body back against the same scoping rules and reports where the tree
-- breaks them:
--
--   * a `Local b` that names no binder whose scope encloses it;
--   * an `EVar` that spells a name a local binder in scope holds (the walk
--     should have stamped it);
--   * two binders of one scope that share a `BinderId`.  The alternatives of an
--     or-pattern share ids by construction, so a scope contributes the binders
--     of each pattern's first alternative only (`patBinders`).
--
-- An `EVar` no local binder holds is legal: imported, prelude, constructor and
-- hint names stay `EVar`, and a top-level binder of the module is `Global`.

import frontend.ast.{
  Arm(..),
  BinderId,
  Decl,
  DoStmt(..),
  Expr(..),
  FunClause(..),
  Guard(..),
  GuardArm(..),
  LetBind(..),
  Loc,
  NameRef(..),
  Pat(..),
  PropParam(..),
  isHint,
  patBinders,
}
import frontend.ast_walk.{BodyOwner(..), DeclBody(..), childExprs, declBodies}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import support.util.{reverseL}

-- A violated scope invariant, with the span of the nearest enclosing `ELoc`
-- where the tree has one.
public export data RefFault =
  | DanglingLocal String BinderId (Option Loc)
  | UnstampedLocal String (Option Loc)
  | SharedBinder String BinderId (Option Loc)

-- The text a diagnostic carries for [f].
export
refFaultMessage : RefFault -> String
refFaultMessage (DanglingLocal n (BinderId _ i) _) =
  "internal error: the stamped reference `\{n}` names binder #\{intToString i}, which no enclosing scope binds"
refFaultMessage (UnstampedLocal n _) =
  "internal error: the variable `\{n}` is held by a local binder in scope but was left unstamped"
refFaultMessage (SharedBinder n (BinderId _ i) _) =
  "internal error: two binders of one scope (`\{n}` among them) share binder #\{intToString i}"

-- The span [f] is reported at, when the tree had one.
export
refFaultLoc : RefFault -> Option Loc
refFaultLoc (DanglingLocal _ _ l) = l
refFaultLoc (UnstampedLocal _ l) = l
refFaultLoc (SharedBinder _ _ l) = l

-- The faults of every expression body a declaration holds.
export
localRefFaults : Decl -> List RefFault
localRefFaults d = reverseL (bodiesFaults (declBodies d) [])

-- The faults of one clause: its parameters bind over its body.
export
clauseRefFaults : List Pat -> Expr -> List RefFault
clauseRefFaults ps body = reverseL (paramsFaults ps omEmpty None body [])

-- Name -> every binder of that name in scope, innermost first.
type Scope = OrdMap (List BinderId)

bodiesFaults : List DeclBody -> List RefFault -> List RefFault
bodiesFaults [] acc = acc
bodiesFaults ((DeclBody owner body) :: rest) acc =
  bodiesFaults rest (ownerFaults owner body acc)

ownerFaults : BodyOwner -> Expr -> List RefFault -> List RefFault
ownerFaults (OwnerClause _ ps) body acc = paramsFaults ps omEmpty None body acc
ownerFaults (OwnerImplMethod _ _ ps) body acc =
  paramsFaults ps omEmpty None body acc
ownerFaults (OwnerIfaceDefault _ _ ps) body acc =
  paramsFaults ps omEmpty None body acc
ownerFaults (OwnerLetGroup _ ps) body acc =
  paramsFaults ps omEmpty None body acc
ownerFaults (OwnerTest _) body acc = walk omEmpty None body acc
ownerFaults (OwnerProp _ params) body acc =
  scopedFaults
    (map ((PropParam x _ b _) => (x, b)) params)
    omEmpty
    None
    body
    acc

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
insertBinders ((n, b) :: rest) sc = insertBinders rest (insertBinder n b sc)

insertBinder : String -> BinderId -> Scope -> Scope
insertBinder n b sc = match omLookup n sc
  Some bs => omInsert n (b :: bs) sc
  None => omInsert n [b] sc

-- One fault per binder that repeats an earlier binder's id.
sharedFaults : List (String, BinderId) ->
  Option Loc ->
  List RefFault ->
  List RefFault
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
  | isHint n = acc
  | otherwise = match omLookup n sc
    Some (_ :: _) => UnstampedLocal n loc :: acc
    _ => acc
walk sc loc (ERef n (Local b)) acc = match omLookup n sc
  Some bs => if any (== b) bs then acc else DanglingLocal n b loc :: acc
  None => DanglingLocal n b loc :: acc
walk _ _ (ERef _ (Global _)) acc = acc
walk sc _ (ELoc l e) acc = walk sc (Some l) e acc
walk sc loc (EApp f x) acc = walk sc loc x (walk sc loc f acc)
walk sc loc (ELam ps body) acc = paramsFaults ps sc loc body acc
walk sc loc (ELet _ isRec pat e1 e2) acc =
  let binders = patBinders pat
  let inner = insertBinders binders sc
  let rhsScope = if isRec && isPVar pat then inner else sc
  walk inner loc e2 (walk rhsScope loc e1 (sharedFaults binders loc acc))
walk sc loc (ELetGroup binds body) acc =
  let binders = map letBinder binds
  let groupScope = insertBinders binders sc
  let acc1 = sharedFaults binders loc acc
  walk
    groupScope
    loc
    body
    (fold (a lb => letBindFaults groupScope loc lb a) acc1 binds)
walk sc loc (EMatch scrut arms) acc =
  fold (a arm => armFaults sc loc arm a) (walk sc loc scrut acc) arms
walk sc loc (EGuards arms) acc =
  fold (a arm => guardArmFaults sc loc arm a) acc arms
walk sc loc (EBlock stmts) acc = stmtsFaults sc loc stmts acc
walk sc loc (EDo _ stmts) acc = stmtsFaults sc loc stmts acc
walk sc loc e acc = fold (a x => walk sc loc x a) acc (childExprs e)

isPVar : Pat -> Bool
isPVar (PVar _ _ _) = True
isPVar _ = False

letBinder : LetBind -> (String, BinderId)
letBinder (LetBind n _ _ b) = (n, b)

letBindFaults : Scope -> Option Loc -> LetBind -> List RefFault -> List RefFault
letBindFaults sc loc (LetBind _ clauses _ _) acc =
  fold (a (FunClause ps body) => paramsFaults ps sc loc body a) acc clauses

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
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "BinderId" false) (mem "Decl" false) (mem "DoStmt" true) (mem "Expr" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "LetBind" true) (mem "Loc" false) (mem "NameRef" true) (mem "Pat" true) (mem "PropParam" true) (mem "isHint" false) (mem "patBinders" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DData Public "RefFault" () ((variant "DanglingLocal" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnstampedLocal" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "SharedBinder" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig true "refFaultMessage" (TyFun (TyCon "RefFault") (TyCon "String")))
(DFunDef false "refFaultMessage" ((PCon "DanglingLocal" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the stamped reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ", which no enclosing scope binds"))))
(DFunDef false "refFaultMessage" ((PCon "UnstampedLocal" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is held by a local binder in scope but was left unstamped"))))
(DFunDef false "refFaultMessage" ((PCon "SharedBinder" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: two binders of one scope (`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` among them) share binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig true "refFaultLoc" (TyFun (TyCon "RefFault") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "refFaultLoc" ((PCon "DanglingLocal" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "UnstampedLocal" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "SharedBinder" PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "localRefFaults" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault"))))
(DFunDef false "localRefFaults" ((PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EVar "bodiesFaults") (EApp (EVar "declBodies") (EVar "d"))) (EListLit))))
(DTypeSig true "clauseRefFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "clauseRefFaults" ((PVar "ps") (PVar "body")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EListLit))))
(DTypeAlias false "Scope" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "BinderId"))))
(DTypeSig false "bodiesFaults" (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "bodiesFaults" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bodiesFaults" ((PCons (PCon "DeclBody" (PVar "owner") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bodiesFaults") (EVar "rest")) (EApp (EApp (EApp (EVar "ownerFaults") (EVar "owner")) (EVar "body")) (EVar "acc"))))
(DTypeSig false "ownerFaults" (TyFun (TyCon "BodyOwner") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "ownerFaults" ((PCon "OwnerClause" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerImplMethod" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerIfaceDefault" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerLetGroup" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerTest" PWild) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerProp" PWild (PVar "params")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EVar "map") (ELam ((PCon "PropParam" (PVar "x") PWild (PVar "b") PWild)) (ETuple (EVar "x") (EVar "b")))) (EVar "params"))) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DTypeSig false "paramsFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "paramsFaults" ((PVar "ps") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "ps"))) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))
(DTypeSig false "scopedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "scopedFaults" ((PVar "binders") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))))
(DTypeSig false "insertBinders" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "insertBinders" ((PList) (PVar "sc")) (EVar "sc"))
(DFunDef false "insertBinders" ((PCons (PTuple (PVar "n") (PVar "b")) (PVar "rest")) (PVar "sc")) (EApp (EApp (EVar "insertBinders") (EVar "rest")) (EApp (EApp (EApp (EVar "insertBinder") (EVar "n")) (EVar "b")) (EVar "sc"))))
(DTypeSig false "insertBinder" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Scope") (TyCon "Scope")))))
(DFunDef false "insertBinder" ((PVar "n") (PVar "b") (PVar "sc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "sc")) (arm (PCon "Some" (PVar "bs")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "b") (EVar "bs"))) (EVar "sc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EListLit (EVar "b"))) (EVar "sc")))))
(DTypeSig false "sharedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "sharedFaults" ((PVar "binders") (PVar "loc") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "binders")) (EListLit)) (EVar "loc")) (EVar "acc")))
(DTypeSig false "sharedGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "List") (TyCon "BinderId")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "sharedGo" ((PList) PWild PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedGo" ((PCons (PTuple (PVar "n") (PVar "b")) (PVar "rest")) (PVar "seen") (PVar "loc") (PVar "acc")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "b")))) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EVar "seen")) (EVar "loc")) (EBinOp "::" (EApp (EApp (EApp (EVar "SharedBinder") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc"))) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EBinOp "::" (EVar "b") (EVar "seen"))) (EVar "loc")) (EVar "acc"))))
(DTypeSig false "walk" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EVar" (PVar "n")) (PVar "acc")) (EIf (EApp (EVar "isHint") (EVar "n")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "sc")) (arm (PCon "Some" (PCons PWild PWild)) () (EBinOp "::" (EApp (EApp (EVar "UnstampedLocal") (EVar "n")) (EVar "loc")) (EVar "acc"))) (arm PWild () (EVar "acc"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ERef" (PVar "n") (PCon "Local" (PVar "b"))) (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "sc")) (arm (PCon "Some" (PVar "bs")) () (EIf (EApp (EApp (EVar "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "b")))) (EVar "bs")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "DanglingLocal") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc")))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EApp (EVar "DanglingLocal") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc")))))
(DFunDef false "walk" (PWild PWild (PCon "ERef" PWild (PCon "Global" PWild)) (PVar "acc")) (EVar "acc"))
(DFunDef false "walk" ((PVar "sc") PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "f")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELam" (PVar "ps") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELet" PWild (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "pat"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "rhsScope") (EIf (EBinOp "&&" (EVar "isRec") (EApp (EVar "isPVar") (EVar "pat"))) (EVar "inner") (EVar "sc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "inner")) (EVar "loc")) (EVar "e2")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "rhsScope")) (EVar "loc")) (EVar "e1")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc")))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELetGroup" (PVar "binds") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EApp (EVar "map") (EVar "letBinder")) (EVar "binds"))) (DoLet false false (PVar "groupScope") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "acc1") (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "groupScope")) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "lb")) (EApp (EApp (EApp (EApp (EVar "letBindFaults") (EVar "groupScope")) (EVar "loc")) (EVar "lb")) (EVar "a")))) (EVar "acc1")) (EVar "binds"))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EMatch" (PVar "scrut") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "arm")) (EApp (EApp (EApp (EApp (EVar "armFaults") (EVar "sc")) (EVar "loc")) (EVar "arm")) (EVar "a")))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "scrut")) (EVar "acc"))) (EVar "arms")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "arm")) (EApp (EApp (EApp (EApp (EVar "guardArmFaults") (EVar "sc")) (EVar "loc")) (EVar "arm")) (EVar "a")))) (EVar "acc")) (EVar "arms")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PVar "e") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "x")) (EVar "a")))) (EVar "acc")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "isPVar" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isPVar" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isPVar" (PWild) (EVar "False"))
(DTypeSig false "letBinder" (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BinderId"))))
(DFunDef false "letBinder" ((PCon "LetBind" (PVar "n") PWild PWild (PVar "b"))) (ETuple (EVar "n") (EVar "b")))
(DTypeSig false "letBindFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "LetBind") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "letBindFaults" ((PVar "sc") (PVar "loc") (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PCon "FunClause" (PVar "ps") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "a")))) (EVar "acc")) (EVar "clauses")))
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
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "BinderId" false) (mem "Decl" false) (mem "DoStmt" true) (mem "Expr" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "LetBind" true) (mem "Loc" false) (mem "NameRef" true) (mem "Pat" true) (mem "PropParam" true) (mem "isHint" false) (mem "patBinders" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DData Public "RefFault" () ((variant "DanglingLocal" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnstampedLocal" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "SharedBinder" (ConPos (TyCon "String") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig true "refFaultMessage" (TyFun (TyCon "RefFault") (TyCon "String")))
(DFunDef false "refFaultMessage" ((PCon "DanglingLocal" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the stamped reference `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ", which no enclosing scope binds"))))
(DFunDef false "refFaultMessage" ((PCon "UnstampedLocal" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is held by a local binder in scope but was left unstamped"))))
(DFunDef false "refFaultMessage" ((PCon "SharedBinder" (PVar "n") (PCon "BinderId" PWild (PVar "i")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: two binders of one scope (`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` among them) share binder #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig true "refFaultLoc" (TyFun (TyCon "RefFault") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "refFaultLoc" ((PCon "DanglingLocal" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "UnstampedLocal" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "refFaultLoc" ((PCon "SharedBinder" PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "localRefFaults" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault"))))
(DFunDef false "localRefFaults" ((PVar "d")) (EApp (EVar "reverseL") (EApp (EApp (EVar "bodiesFaults") (EApp (EVar "declBodies") (EVar "d"))) (EListLit))))
(DTypeSig true "clauseRefFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "clauseRefFaults" ((PVar "ps") (PVar "body")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EListLit))))
(DTypeAlias false "Scope" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "BinderId"))))
(DTypeSig false "bodiesFaults" (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "bodiesFaults" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bodiesFaults" ((PCons (PCon "DeclBody" (PVar "owner") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bodiesFaults") (EVar "rest")) (EApp (EApp (EApp (EVar "ownerFaults") (EVar "owner")) (EVar "body")) (EVar "acc"))))
(DTypeSig false "ownerFaults" (TyFun (TyCon "BodyOwner") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "ownerFaults" ((PCon "OwnerClause" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerImplMethod" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerIfaceDefault" PWild PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerLetGroup" PWild (PVar "ps")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerTest" PWild) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DFunDef false "ownerFaults" ((PCon "OwnerProp" PWild (PVar "params")) (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EMethodRef "map") (ELam ((PCon "PropParam" (PVar "x") PWild (PVar "b") PWild)) (ETuple (EVar "x") (EVar "b")))) (EVar "params"))) (EVar "omEmpty")) (EVar "None")) (EVar "body")) (EVar "acc")))
(DTypeSig false "paramsFaults" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "paramsFaults" ((PVar "ps") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "scopedFaults") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "ps"))) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))
(DTypeSig false "scopedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))))
(DFunDef false "scopedFaults" ((PVar "binders") (PVar "sc") (PVar "loc") (PVar "body") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))))
(DTypeSig false "insertBinders" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "insertBinders" ((PList) (PVar "sc")) (EVar "sc"))
(DFunDef false "insertBinders" ((PCons (PTuple (PVar "n") (PVar "b")) (PVar "rest")) (PVar "sc")) (EApp (EApp (EVar "insertBinders") (EVar "rest")) (EApp (EApp (EApp (EVar "insertBinder") (EVar "n")) (EVar "b")) (EVar "sc"))))
(DTypeSig false "insertBinder" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Scope") (TyCon "Scope")))))
(DFunDef false "insertBinder" ((PVar "n") (PVar "b") (PVar "sc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "sc")) (arm (PCon "Some" (PVar "bs")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "b") (EVar "bs"))) (EVar "sc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EListLit (EVar "b"))) (EVar "sc")))))
(DTypeSig false "sharedFaults" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "sharedFaults" ((PVar "binders") (PVar "loc") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "binders")) (EListLit)) (EVar "loc")) (EVar "acc")))
(DTypeSig false "sharedGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "List") (TyCon "BinderId")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "sharedGo" ((PList) PWild PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "sharedGo" ((PCons (PTuple (PVar "n") (PVar "b")) (PVar "rest")) (PVar "seen") (PVar "loc") (PVar "acc")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "b")))) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EVar "seen")) (EVar "loc")) (EBinOp "::" (EApp (EApp (EApp (EVar "SharedBinder") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc"))) (EApp (EApp (EApp (EApp (EVar "sharedGo") (EVar "rest")) (EBinOp "::" (EVar "b") (EVar "seen"))) (EVar "loc")) (EVar "acc"))))
(DTypeSig false "walk" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EVar" (PVar "n")) (PVar "acc")) (EIf (EApp (EVar "isHint") (EVar "n")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "sc")) (arm (PCon "Some" (PCons PWild PWild)) () (EBinOp "::" (EApp (EApp (EVar "UnstampedLocal") (EVar "n")) (EVar "loc")) (EVar "acc"))) (arm PWild () (EVar "acc"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ERef" (PVar "n") (PCon "Local" (PVar "b"))) (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "sc")) (arm (PCon "Some" (PVar "bs")) () (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "_s")) (EBinOp "==" (EVar "_s") (EVar "b")))) (EVar "bs")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "DanglingLocal") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc")))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EApp (EVar "DanglingLocal") (EVar "n")) (EVar "b")) (EVar "loc")) (EVar "acc")))))
(DFunDef false "walk" (PWild PWild (PCon "ERef" PWild (PCon "Global" PWild)) (PVar "acc")) (EVar "acc"))
(DFunDef false "walk" ((PVar "sc") PWild (PCon "ELoc" (PVar "l") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EApp (EVar "Some") (EVar "l"))) (EVar "e")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "f")) (EVar "acc"))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELam" (PVar "ps") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELet" PWild (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "patBinders") (EVar "pat"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "rhsScope") (EIf (EBinOp "&&" (EVar "isRec") (EApp (EVar "isPVar") (EVar "pat"))) (EVar "inner") (EVar "sc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "inner")) (EVar "loc")) (EVar "e2")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "rhsScope")) (EVar "loc")) (EVar "e1")) (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc")))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "ELetGroup" (PVar "binds") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "binders") (EApp (EApp (EMethodRef "map") (EVar "letBinder")) (EVar "binds"))) (DoLet false false (PVar "groupScope") (EApp (EApp (EVar "insertBinders") (EVar "binders")) (EVar "sc"))) (DoLet false false (PVar "acc1") (EApp (EApp (EApp (EVar "sharedFaults") (EVar "binders")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "groupScope")) (EVar "loc")) (EVar "body")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "lb")) (EApp (EApp (EApp (EApp (EVar "letBindFaults") (EVar "groupScope")) (EVar "loc")) (EVar "lb")) (EVar "a")))) (EVar "acc1")) (EVar "binds"))))))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EMatch" (PVar "scrut") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "arm")) (EApp (EApp (EApp (EApp (EVar "armFaults") (EVar "sc")) (EVar "loc")) (EVar "arm")) (EVar "a")))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "scrut")) (EVar "acc"))) (EVar "arms")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "arm")) (EApp (EApp (EApp (EApp (EVar "guardArmFaults") (EVar "sc")) (EVar "loc")) (EVar "arm")) (EVar "a")))) (EVar "acc")) (EVar "arms")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "sc")) (EVar "loc")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "walk" ((PVar "sc") (PVar "loc") (PVar "e") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "sc")) (EVar "loc")) (EVar "x")) (EVar "a")))) (EVar "acc")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "isPVar" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isPVar" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isPVar" (PWild) (EVar "False"))
(DTypeSig false "letBinder" (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BinderId"))))
(DFunDef false "letBinder" ((PCon "LetBind" (PVar "n") PWild PWild (PVar "b"))) (ETuple (EVar "n") (EVar "b")))
(DTypeSig false "letBindFaults" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "LetBind") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "letBindFaults" ((PVar "sc") (PVar "loc") (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PCon "FunClause" (PVar "ps") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "paramsFaults") (EVar "ps")) (EVar "sc")) (EVar "loc")) (EVar "body")) (EVar "a")))) (EVar "acc")) (EVar "clauses")))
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
