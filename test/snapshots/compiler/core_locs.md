# META
source_lines=310
stages=DESUGAR,MARK
# SOURCE
-- One walk over the Core structures a compilation unit hands on, rewriting the
-- source locations or the binder ids they carry.
--
-- A unit's rows are stored as text that must not change when a module's lines
-- shift, so the walk reaches every location `ir.core_codec` and `ir.unit_rows`
-- write: each `Loc`, and the trap-site literal.  It reaches every `BinderId`
-- they write too, whose ordinals are those of the process that made them.
-- `core_ir.mapProgramBinders` is a walk of binders in the program's sense: it
-- leaves the id of a record field that has a sub-pattern, and has no `PAnn`
-- arm, so it is not used here.
--
-- `ir.unit_rows` records binder ids in the order the walk meets them, so each
-- clause that rewrites more than one thing sequences them with `let`, left to
-- right.
--
-- Every match over a type that can hold a location or a binder id is exhaustive
-- with no wildcard arm.

import list.{drop, take}
import frontend.ast.{
  Lit(..),
  Loc(..),
  BinderId,
  Ty(..),
  Constraint(..),
  EffAtomTy(..),
  Pat(..),
  RecPatField(..),
}
import ir.core_ir.{
  CExpr(..),
  CallSite(..),
  CField(..),
  CArm(..),
  CGuard(..),
  CTree(..),
  FailSite(..),
  CTBranch(..),
  CStmt(..),
  CBind(..),
  CClause(..),
  CImplEntry(..),
  CImplBody(..),
  Unfolding(..),
  LinkedUnfolding(..),
  siteSentinelName,
}

-- What the walk applies to each location and to each binder id.
data Marks = Marks { onLoc : Loc -> Loc, onBinder : BinderId -> BinderId }

locMarks : (Loc -> Loc) -> Marks
locMarks f = Marks { onLoc = f, onBinder = identity }

binderMarks : (BinderId -> BinderId) -> Marks
binderMarks f = Marks { onLoc = identity, onBinder = f }

export
mapBindLocs : (Loc -> Loc) -> CBind -> CBind
mapBindLocs f bind = mapBind (locMarks f) bind

export
mapEntryLocs : (Loc -> Loc) -> CImplEntry -> CImplEntry
mapEntryLocs f entry = mapEntry (locMarks f) entry

export
mapUnfoldingLocs : (Loc -> Loc) -> LinkedUnfolding -> LinkedUnfolding
mapUnfoldingLocs f row = { row | luUnfolding = mapUnfolding f row.luUnfolding }

export
mapBindBinderIds : (BinderId -> BinderId) -> CBind -> CBind
mapBindBinderIds f bind = mapBind (binderMarks f) bind

export
mapEntryBinderIds : (BinderId -> BinderId) -> CImplEntry -> CImplEntry
mapEntryBinderIds f entry = mapEntry (binderMarks f) entry

mapUnfolding : (Loc -> Loc) -> Unfolding -> Unfolding
mapUnfolding _ (Literal lit) = Literal lit
mapUnfolding _ (NullaryCtor name) = NullaryCtor name
mapUnfolding _ Identity = Identity
mapUnfolding f (Forward arity head site) = Forward arity head (f site)
mapUnfolding f (ForwardAtLeast slot bound arity head site) =
  ForwardAtLeast slot bound arity head (f site)
mapUnfolding f (ForwardWithLiteral lit arity head site) =
  ForwardWithLiteral lit arity head (f site)

-- ── patterns ────────────────────────────────────────────────────────────────

mapPat : Marks -> Pat -> Pat
mapPat m (PVar name loc bid) = PVar name (m.onLoc loc) (m.onBinder bid)
mapPat _ PWild = PWild
mapPat _ (PLit lit) = PLit lit
mapPat m (PCon name origin ps) = PCon name origin (map (mapPat m) ps)
mapPat m (PCons h t) =
  let h2 = mapPat m h
  PCons h2 (mapPat m t)
mapPat m (PTuple ps) = PTuple (map (mapPat m) ps)
mapPat m (PList ps) = PList (map (mapPat m) ps)
mapPat m (PAs name loc bid inner) =
  let bid2 = m.onBinder bid
  PAs name (m.onLoc loc) bid2 (mapPat m inner)
mapPat m (POr ps) = POr (map (mapPat m) ps)
mapPat _ (PRng lo hi inclusive) = PRng lo hi inclusive
mapPat m (PRec name origin fields rest) =
  PRec name origin (map (mapRecField m) fields) rest
mapPat m (PLoc _ inner) = mapPat m inner
mapPat m (PAnn inner ty) =
  let inner2 = mapPat m inner
  PAnn inner2 (mapTy m.onLoc ty)

mapRecField : Marks -> RecPatField -> RecPatField
mapRecField m (RecPatField name loc bid sub) =
  let bid2 = m.onBinder bid
  RecPatField name (m.onLoc loc) bid2 (map (mapPat m) sub)

-- ── types ───────────────────────────────────────────────────────────────────

mapTy : (Loc -> Loc) -> Ty -> Ty
mapTy f (TyCon name loc origin) = TyCon {
  tyConName = name,
  tyConLoc = map f loc,
  tyConOrigin = origin,
}
mapTy _ (TyVar name) = TyVar name
mapTy f (TyApp head arg) = TyApp (mapTy f head) (mapTy f arg)
mapTy f (TyFun a b) = TyFun (mapTy f a) (mapTy f b)
mapTy f (TyTuple tys) = TyTuple (map (mapTy f) tys)
mapTy f (TyEffect atoms vars inner) =
  TyEffect (map (mapEffAtom f) atoms) vars (mapTy f inner)
mapTy f (TyConstrained constraints inner) =
  TyConstrained (map (mapConstraint f) constraints) (mapTy f inner)
mapTy f (TyNamed name inner domain) =
  TyNamed name (mapTy f inner) (map (mapEffAtom f) domain)
mapTy f (TyQual inner terms loc) = TyQual (mapTy f inner) terms (map f loc)
mapTy f (TyRow atoms vars loc) =
  TyRow (map (mapEffAtom f) atoms) vars (map f loc)
mapTy f (TyAuth terms loc) = TyAuth terms (map f loc)

mapConstraint : (Loc -> Loc) -> Constraint -> Constraint
mapConstraint f c = Constraint { c |
  constraintArgs = map (mapTy f) c.constraintArgs,
  constraintLoc = map f c.constraintLoc,
}

mapEffAtom : (Loc -> Loc) -> EffAtomTy -> EffAtomTy
mapEffAtom f atom = EffAtomTy { atom | eatLoc = map f atom.eatLoc }

-- ── Core ────────────────────────────────────────────────────────────────────

mapBind : Marks -> CBind -> CBind
mapBind m (CBind name clauses site bid) =
  let clauses2 = map (mapClause m) clauses
  CBind name clauses2 (m.onLoc site) (m.onBinder bid)

mapClause : Marks -> CClause -> CClause
mapClause m (CClause pats body) =
  let pats2 = map (mapPat m) pats
  CClause pats2 (mapExpr m body)

mapEntry : Marks -> CImplEntry -> CImplEntry
mapEntry m (CImplEntry method score arity body) =
  CImplEntry method score arity (mapBody m body)

mapBody : Marks -> CImplBody -> CImplBody
mapBody m (CImplTagged tag key iface sym positions pats body) =
  let pats2 = map (mapPat m) pats
  CImplTagged tag key iface sym positions pats2 (mapExpr m body)
mapBody m (CImplDefault iface tag key sym positions pats body) =
  let pats2 = map (mapPat m) pats
  CImplDefault iface tag key sym positions pats2 (mapExpr m body)

mapExpr : Marks -> CExpr -> CExpr
mapExpr _ (CLit lit) = CLit lit
mapExpr _ (CVar name addr) = CVar name addr
mapExpr m (app@(CApp head args (CallSite mode isTail loc))) =
  let head2 = mapExpr m head
  let args2 = map (mapExpr m) args
  let app2 = CApp head2 args2 (CallSite mode isTail (m.onLoc loc))
  match trapSite app []
    Some site => withSpineArgs (siteLiterals (m.onLoc site)) app2
    None => app2
mapExpr m (CLam pats body) =
  let pats2 = map (mapPat m) pats
  CLam pats2 (mapExpr m body)
mapExpr m (CLet isRec pat rhs body) =
  let pat2 = mapPat m pat
  let rhs2 = mapExpr m rhs
  CLet isRec pat2 rhs2 (mapExpr m body)
mapExpr m (CLetGroup binds body) =
  let binds2 = map (mapBind m) binds
  CLetGroup binds2 (mapExpr m body)
mapExpr m (CMatch scrut arms) =
  let scrut2 = mapExpr m scrut
  CMatch scrut2 (map (mapArm m) arms)
mapExpr m (CDecision scrut arms tree) =
  let scrut2 = mapExpr m scrut
  let arms2 = map (mapArm m) arms
  CDecision scrut2 arms2 (mapTree m.onLoc tree)
mapExpr m (CIf cond yes no) =
  let cond2 = mapExpr m cond
  let yes2 = mapExpr m yes
  CIf cond2 yes2 (mapExpr m no)
mapExpr m (CBinPrim op l r tag site) =
  let l2 = mapExpr m l
  CBinPrim op l2 (mapExpr m r) tag (m.onLoc site)
mapExpr m (CUnOp op x tag site) = CUnOp op (mapExpr m x) tag (m.onLoc site)
mapExpr m (CTuple es) = CTuple (map (mapExpr m) es)
mapExpr m (CList es) = CList (map (mapExpr m) es)
mapExpr m (CRecord name fields) = CRecord name (map (mapField m) fields)
mapExpr m (CFieldAccess x label record ordinal) =
  CFieldAccess (mapExpr m x) label record ordinal
mapExpr m (CRecordUpdate name base fields) =
  let base2 = mapExpr m base
  CRecordUpdate name base2 (map (mapField m) fields)
mapExpr m (CVariantUpdate con base fields) =
  let base2 = mapExpr m base
  CVariantUpdate con base2 (map (mapField m) fields)
mapExpr m (CArray es) = CArray (map (mapExpr m) es)
mapExpr m (CRangeList lo hi inclusive) =
  let lo2 = mapExpr m lo
  CRangeList lo2 (mapExpr m hi) inclusive
mapExpr m (CRangeArray lo hi inclusive) =
  let lo2 = mapExpr m lo
  CRangeArray lo2 (mapExpr m hi) inclusive
mapExpr m (CBlock stmts) = CBlock (map (mapStmt m) stmts)
mapExpr _ (CMethod name ev) = CMethod name ev
mapExpr _ (CDict name routes) = CDict name routes
mapExpr m (CStatic e) = CStatic (mapExpr m e)

mapField : Marks -> CField -> CField
mapField m (CField label ordinal e) = CField label ordinal (mapExpr m e)

mapArm : Marks -> CArm -> CArm
mapArm m (CArm pat guards body) =
  let pat2 = mapPat m pat
  let guards2 = map (mapGuard m) guards
  CArm pat2 guards2 (mapExpr m body)
mapArm m (CArmAlt pat guards owner) =
  let pat2 = mapPat m pat
  CArmAlt pat2 (map (mapGuard m) guards) owner

mapGuard : Marks -> CGuard -> CGuard
mapGuard m (CGBool e) = CGBool (mapExpr m e)
mapGuard m (CGBind pat e) =
  let pat2 = mapPat m pat
  CGBind pat2 (mapExpr m e)

mapTree : (Loc -> Loc) -> CTree -> CTree
mapTree f (CTFail site) = CTFail (mapFailSite f site)
mapTree _ (CTLeaf arm) = CTLeaf arm
mapTree f (CTGuard arm onFail) = CTGuard arm (mapTree f onFail)
mapTree f (CTSwitch branches fallback) =
  CTSwitch (map (mapBranch f) branches) (mapTree f fallback)
mapTree f (CTDrop rest) = CTDrop (mapTree f rest)

mapFailSite : (Loc -> Loc) -> FailSite -> FailSite
mapFailSite f (NoArm loc) = NoArm (f loc)
mapFailSite f (LetRefuted loc) = LetRefuted (f loc)
mapFailSite f (VariantMiss loc con) = VariantMiss (f loc) con

mapBranch : (Loc -> Loc) -> CTBranch -> CTBranch
mapBranch f (CTBranch head tree) = CTBranch head (mapTree f tree)

mapStmt : Marks -> CStmt -> CStmt
mapStmt m (CSExpr e) = CSExpr (mapExpr m e)
mapStmt m (CSLet isRec pat e) =
  let pat2 = mapPat m pat
  CSLet isRec pat2 (mapExpr m e)
mapStmt m (CSAssign name e) = CSAssign name (mapExpr m e)

-- ── the trap-site literal ───────────────────────────────────────────────────
-- A location held as five literals: `siteSentinelName` applied to the file and
-- the four coordinates.  `backend.emit_support.siteLiteralLocOf` is the reader of
-- the same shape, and like it these look through a curried or `CStatic` spine.

-- The location [e], applied to [args], spells, if it is a trap-site literal.
trapSite : CExpr -> List CExpr -> Option Loc
trapSite (CApp head args _) rest = trapSite head (args ++ rest)
trapSite (CStatic e) rest = trapSite e rest
trapSite (CVar name _) args =
  if name == siteSentinelName then siteArgsLoc args else None
trapSite (CLit _ | CLam _ _ | CLet _ _ _ _ | CLetGroup _ _ | CMatch _ _ | CDecision _ _ _ | CIf _ _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CBlock _ | CMethod _ _ | CDict _ _) _ =
  None

-- The location five trap-site arguments spell.  Any other argument list is not
-- one, so this match on a `List` has a wildcard arm.
siteArgsLoc : List CExpr -> Option Loc
siteArgsLoc [CLit (LString file), CLit (LInt line), CLit (LInt col), CLit (LInt endLine), CLit (LInt endCol)] =
  Some (Loc file line col endLine endCol)
siteArgsLoc _ = None

siteLiterals : Loc -> List CExpr
siteLiterals (Loc file line col endLine endCol) = [
  CLit (LString file),
  CLit (LInt line),
  CLit (LInt col),
  CLit (LInt endLine),
  CLit (LInt endCol),
]

-- The application spine [e] with [args] in place of its arguments, of which it
-- has as many.
withSpineArgs : List CExpr -> CExpr -> CExpr
withSpineArgs args (CApp head own site) =
  let before = length args - length own
  CApp (withSpineArgs (take before args) head) (drop before args) site
withSpineArgs args (CStatic e) = CStatic (withSpineArgs args e)
withSpineArgs _ (head@(CLit _ | CVar _ _ | CLam _ _ | CLet _ _ _ _ | CLetGroup _ _ | CMatch _ _ | CDecision _ _ _ | CIf _ _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CBlock _ | CMethod _ _ | CDict _ _)) =
  head
# DESUGAR
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "BinderId" false) (mem "Ty" true) (mem "Constraint" true) (mem "EffAtomTy" true) (mem "Pat" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CallSite" true) (mem "CField" true) (mem "CArm" true) (mem "CGuard" true) (mem "CTree" true) (mem "FailSite" true) (mem "CTBranch" true) (mem "CStmt" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "Unfolding" true) (mem "LinkedUnfolding" true) (mem "siteSentinelName" false))))
(DData Private "Marks" () ((variant "Marks" (ConNamed (field "onLoc" (TyFun (TyCon "Loc") (TyCon "Loc"))) (field "onBinder" (TyFun (TyCon "BinderId") (TyCon "BinderId")))))) ())
(DTypeSig false "locMarks" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyCon "Marks")))
(DFunDef false "locMarks" ((PVar "f")) (ERecordCreate "Marks" ((fa "onLoc" (EVar "f")) (fa "onBinder" (EVar "identity")))))
(DTypeSig false "binderMarks" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyCon "Marks")))
(DFunDef false "binderMarks" ((PVar "f")) (ERecordCreate "Marks" ((fa "onLoc" (EVar "identity")) (fa "onBinder" (EVar "f")))))
(DTypeSig true "mapBindLocs" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBindLocs" ((PVar "f") (PVar "bind")) (EApp (EApp (EVar "mapBind") (EApp (EVar "locMarks") (EVar "f"))) (EVar "bind")))
(DTypeSig true "mapEntryLocs" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapEntryLocs" ((PVar "f") (PVar "entry")) (EApp (EApp (EVar "mapEntry") (EApp (EVar "locMarks") (EVar "f"))) (EVar "entry")))
(DTypeSig true "mapUnfoldingLocs" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "LinkedUnfolding") (TyCon "LinkedUnfolding"))))
(DFunDef false "mapUnfoldingLocs" ((PVar "f") (PVar "row")) (ERecordUpdate (EVar "row") ((fa "luUnfolding" (EApp (EApp (EVar "mapUnfolding") (EVar "f")) (EFieldAccess (EVar "row") "luUnfolding"))))))
(DTypeSig true "mapBindBinderIds" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBindBinderIds" ((PVar "f") (PVar "bind")) (EApp (EApp (EVar "mapBind") (EApp (EVar "binderMarks") (EVar "f"))) (EVar "bind")))
(DTypeSig true "mapEntryBinderIds" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapEntryBinderIds" ((PVar "f") (PVar "entry")) (EApp (EApp (EVar "mapEntry") (EApp (EVar "binderMarks") (EVar "f"))) (EVar "entry")))
(DTypeSig false "mapUnfolding" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "Unfolding") (TyCon "Unfolding"))))
(DFunDef false "mapUnfolding" (PWild (PCon "Literal" (PVar "lit"))) (EApp (EVar "Literal") (EVar "lit")))
(DFunDef false "mapUnfolding" (PWild (PCon "NullaryCtor" (PVar "name"))) (EApp (EVar "NullaryCtor") (EVar "name")))
(DFunDef false "mapUnfolding" (PWild (PCon "Identity")) (EVar "Identity"))
(DFunDef false "mapUnfolding" ((PVar "f") (PCon "Forward" (PVar "arity") (PVar "head") (PVar "site"))) (EApp (EApp (EApp (EVar "Forward") (EVar "arity")) (EVar "head")) (EApp (EVar "f") (EVar "site"))))
(DFunDef false "mapUnfolding" ((PVar "f") (PCon "ForwardAtLeast" (PVar "slot") (PVar "bound") (PVar "arity") (PVar "head") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "bound")) (EVar "arity")) (EVar "head")) (EApp (EVar "f") (EVar "site"))))
(DFunDef false "mapUnfolding" ((PVar "f") (PCon "ForwardWithLiteral" (PVar "lit") (PVar "arity") (PVar "head") (PVar "site"))) (EApp (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EVar "arity")) (EVar "head")) (EApp (EVar "f") (EVar "site"))))
(DTypeSig false "mapPat" (TyFun (TyCon "Marks") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "mapPat" ((PVar "m") (PCon "PVar" (PVar "name") (PVar "loc") (PVar "bid"))) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "loc"))) (EApp (EFieldAccess (EVar "m") "onBinder") (EVar "bid"))))
(DFunDef false "mapPat" (PWild (PCon "PWild")) (EVar "PWild"))
(DFunDef false "mapPat" (PWild (PCon "PLit" (PVar "lit"))) (EApp (EVar "PLit") (EVar "lit")))
(DFunDef false "mapPat" ((PVar "m") (PCon "PCon" (PVar "name") (PVar "origin") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "name")) (EVar "origin")) (EApp (EApp (EVar "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "ps"))))
(DFunDef false "mapPat" ((PVar "m") (PCon "PCons" (PVar "h") (PVar "t"))) (EBlock (DoLet false false (PVar "h2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "h"))) (DoExpr (EApp (EApp (EVar "PCons") (EVar "h2")) (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "t"))))))
(DFunDef false "mapPat" ((PVar "m") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "ps"))))
(DFunDef false "mapPat" ((PVar "m") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "ps"))))
(DFunDef false "mapPat" ((PVar "m") (PCon "PAs" (PVar "name") (PVar "loc") (PVar "bid") (PVar "inner"))) (EBlock (DoLet false false (PVar "bid2") (EApp (EFieldAccess (EVar "m") "onBinder") (EVar "bid"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "name")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "loc"))) (EVar "bid2")) (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "inner"))))))
(DFunDef false "mapPat" ((PVar "m") (PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EVar "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "ps"))))
(DFunDef false "mapPat" (PWild (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "inclusive")))
(DFunDef false "mapPat" ((PVar "m") (PCon "PRec" (PVar "name") (PVar "origin") (PVar "fields") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "name")) (EVar "origin")) (EApp (EApp (EVar "map") (EApp (EVar "mapRecField") (EVar "m"))) (EVar "fields"))) (EVar "rest")))
(DFunDef false "mapPat" ((PVar "m") (PCon "PLoc" PWild (PVar "inner"))) (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "inner")))
(DFunDef false "mapPat" ((PVar "m") (PCon "PAnn" (PVar "inner") (PVar "ty"))) (EBlock (DoLet false false (PVar "inner2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "inner"))) (DoExpr (EApp (EApp (EVar "PAnn") (EVar "inner2")) (EApp (EApp (EVar "mapTy") (EFieldAccess (EVar "m") "onLoc")) (EVar "ty"))))))
(DTypeSig false "mapRecField" (TyFun (TyCon "Marks") (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "mapRecField" ((PVar "m") (PCon "RecPatField" (PVar "name") (PVar "loc") (PVar "bid") (PVar "sub"))) (EBlock (DoLet false false (PVar "bid2") (EApp (EFieldAccess (EVar "m") "onBinder") (EVar "bid"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "name")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "loc"))) (EVar "bid2")) (EApp (EApp (EVar "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "sub"))))))
(DTypeSig false "mapTy" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyCon" (PVar "name") (PVar "loc") (PVar "origin"))) (ERecordCreate "TyCon" ((fa "tyConName" (EVar "name")) (fa "tyConLoc" (EApp (EApp (EVar "map") (EVar "f")) (EVar "loc"))) (fa "tyConOrigin" (EVar "origin")))))
(DFunDef false "mapTy" (PWild (PCon "TyVar" (PVar "name"))) (EApp (EVar "TyVar") (EVar "name")))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyApp" (PVar "head") (PVar "arg"))) (EApp (EApp (EVar "TyApp") (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "head"))) (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "arg"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "a"))) (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "b"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyTuple" (PVar "tys"))) (EApp (EVar "TyTuple") (EApp (EApp (EVar "map") (EApp (EVar "mapTy") (EVar "f"))) (EVar "tys"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyEffect" (PVar "atoms") (PVar "vars") (PVar "inner"))) (EApp (EApp (EApp (EVar "TyEffect") (EApp (EApp (EVar "map") (EApp (EVar "mapEffAtom") (EVar "f"))) (EVar "atoms"))) (EVar "vars")) (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "inner"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyConstrained" (PVar "constraints") (PVar "inner"))) (EApp (EApp (EVar "TyConstrained") (EApp (EApp (EVar "map") (EApp (EVar "mapConstraint") (EVar "f"))) (EVar "constraints"))) (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "inner"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyNamed" (PVar "name") (PVar "inner") (PVar "domain"))) (EApp (EApp (EApp (EVar "TyNamed") (EVar "name")) (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "inner"))) (EApp (EApp (EVar "map") (EApp (EVar "mapEffAtom") (EVar "f"))) (EVar "domain"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyQual" (PVar "inner") (PVar "terms") (PVar "loc"))) (EApp (EApp (EApp (EVar "TyQual") (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "inner"))) (EVar "terms")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "loc"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyRow" (PVar "atoms") (PVar "vars") (PVar "loc"))) (EApp (EApp (EApp (EVar "TyRow") (EApp (EApp (EVar "map") (EApp (EVar "mapEffAtom") (EVar "f"))) (EVar "atoms"))) (EVar "vars")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "loc"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyAuth" (PVar "terms") (PVar "loc"))) (EApp (EApp (EVar "TyAuth") (EVar "terms")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "loc"))))
(DTypeSig false "mapConstraint" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "Constraint") (TyCon "Constraint"))))
(DFunDef false "mapConstraint" ((PVar "f") (PVar "c")) (EVariantUpdate "Constraint" (EVar "c") ((fa "constraintArgs" (EApp (EApp (EVar "map") (EApp (EVar "mapTy") (EVar "f"))) (EFieldAccess (EVar "c") "constraintArgs"))) (fa "constraintLoc" (EApp (EApp (EVar "map") (EVar "f")) (EFieldAccess (EVar "c") "constraintLoc"))))))
(DTypeSig false "mapEffAtom" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "EffAtomTy") (TyCon "EffAtomTy"))))
(DFunDef false "mapEffAtom" ((PVar "f") (PVar "atom")) (EVariantUpdate "EffAtomTy" (EVar "atom") ((fa "eatLoc" (EApp (EApp (EVar "map") (EVar "f")) (EFieldAccess (EVar "atom") "eatLoc"))))))
(DTypeSig false "mapBind" (TyFun (TyCon "Marks") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBind" ((PVar "m") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EBlock (DoLet false false (PVar "clauses2") (EApp (EApp (EVar "map") (EApp (EVar "mapClause") (EVar "m"))) (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "clauses2")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "site"))) (EApp (EFieldAccess (EVar "m") "onBinder") (EVar "bid"))))))
(DTypeSig false "mapClause" (TyFun (TyCon "Marks") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "mapClause" ((PVar "m") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EVar "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "pats2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DTypeSig false "mapEntry" (TyFun (TyCon "Marks") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapEntry" ((PVar "m") (PCon "CImplEntry" (PVar "method") (PVar "score") (PVar "arity") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "method")) (EVar "score")) (EVar "arity")) (EApp (EApp (EVar "mapBody") (EVar "m")) (EVar "body"))))
(DTypeSig false "mapBody" (TyFun (TyCon "Marks") (TyFun (TyCon "CImplBody") (TyCon "CImplBody"))))
(DFunDef false "mapBody" ((PVar "m") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "positions") (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EVar "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "positions")) (EVar "pats2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DFunDef false "mapBody" ((PVar "m") (PCon "CImplDefault" (PVar "iface") (PVar "tag") (PVar "key") (PVar "sym") (PVar "positions") (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EVar "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "iface")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "positions")) (EVar "pats2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DTypeSig false "mapExpr" (TyFun (TyCon "Marks") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "mapExpr" (PWild (PCon "CLit" (PVar "lit"))) (EApp (EVar "CLit") (EVar "lit")))
(DFunDef false "mapExpr" (PWild (PCon "CVar" (PVar "name") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr")))
(DFunDef false "mapExpr" ((PVar "m") (PAs "app" (PCon "CApp" (PVar "head") (PVar "args") (PCon "CallSite" (PVar "mode") (PVar "isTail") (PVar "loc"))))) (EBlock (DoLet false false (PVar "head2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "head"))) (DoLet false false (PVar "args2") (EApp (EApp (EVar "map") (EApp (EVar "mapExpr") (EVar "m"))) (EVar "args"))) (DoLet false false (PVar "app2") (EApp (EApp (EApp (EVar "CApp") (EVar "head2")) (EVar "args2")) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "isTail")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "loc"))))) (DoExpr (EMatch (EApp (EApp (EVar "trapSite") (EVar "app")) (EListLit)) (arm (PCon "Some" (PVar "site")) () (EApp (EApp (EVar "withSpineArgs") (EApp (EVar "siteLiterals") (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "site")))) (EVar "app2"))) (arm (PCon "None") () (EVar "app2"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CLam" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EVar "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CLam") (EVar "pats2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "pat"))) (DoLet false false (PVar "rhs2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "isRec")) (EVar "pat2")) (EVar "rhs2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "binds2") (EApp (EApp (EVar "map") (EApp (EVar "mapBind") (EVar "m"))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EVar "binds2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "scrut"))) (DoExpr (EApp (EApp (EVar "CMatch") (EVar "scrut2")) (EApp (EApp (EVar "map") (EApp (EVar "mapArm") (EVar "m"))) (EVar "arms"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "scrut"))) (DoLet false false (PVar "arms2") (EApp (EApp (EVar "map") (EApp (EVar "mapArm") (EVar "m"))) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut2")) (EVar "arms2")) (EApp (EApp (EVar "mapTree") (EFieldAccess (EVar "m") "onLoc")) (EVar "tree"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EBlock (DoLet false false (PVar "cond2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "cond"))) (DoLet false false (PVar "yes2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "yes"))) (DoExpr (EApp (EApp (EApp (EVar "CIf") (EVar "cond2")) (EVar "yes2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "no"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "l"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "l2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "r"))) (EVar "tag")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "site"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "x"))) (EVar "tag")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "site"))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EApp (EVar "mapExpr") (EVar "m"))) (EVar "es"))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EApp (EVar "mapExpr") (EVar "m"))) (EVar "es"))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EVar "m"))) (EVar "fields"))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "record") (PVar "ordinal"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "x"))) (EVar "label")) (EVar "record")) (EVar "ordinal")))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EBlock (DoLet false false (PVar "base2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base2")) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EVar "m"))) (EVar "fields"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EBlock (DoLet false false (PVar "base2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "base2")) (EApp (EApp (EVar "map") (EApp (EVar "mapField") (EVar "m"))) (EVar "fields"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EApp (EVar "mapExpr") (EVar "m"))) (EVar "es"))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EBlock (DoLet false false (PVar "lo2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "lo"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeList") (EVar "lo2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "hi"))) (EVar "inclusive")))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EBlock (DoLet false false (PVar "lo2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "lo"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeArray") (EVar "lo2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "hi"))) (EVar "inclusive")))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "map") (EApp (EVar "mapStmt") (EVar "m"))) (EVar "stmts"))))
(DFunDef false "mapExpr" (PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "mapExpr" (PWild (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes")))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))
(DTypeSig false "mapField" (TyFun (TyCon "Marks") (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "mapField" ((PVar "m") (PCon "CField" (PVar "label") (PVar "ordinal") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "label")) (EVar "ordinal")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))
(DTypeSig false "mapArm" (TyFun (TyCon "Marks") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "mapArm" ((PVar "m") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "pat"))) (DoLet false false (PVar "guards2") (EApp (EApp (EVar "map") (EApp (EVar "mapGuard") (EVar "m"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat2")) (EVar "guards2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DFunDef false "mapArm" ((PVar "m") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat2")) (EApp (EApp (EVar "map") (EApp (EVar "mapGuard") (EVar "m"))) (EVar "guards"))) (EVar "owner")))))
(DTypeSig false "mapGuard" (TyFun (TyCon "Marks") (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "mapGuard" ((PVar "m") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))
(DFunDef false "mapGuard" ((PVar "m") (PCon "CGBind" (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "pat"))) (DoExpr (EApp (EApp (EVar "CGBind") (EVar "pat2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))))
(DTypeSig false "mapTree" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "CTree") (TyCon "CTree"))))
(DFunDef false "mapTree" ((PVar "f") (PCon "CTFail" (PVar "site"))) (EApp (EVar "CTFail") (EApp (EApp (EVar "mapFailSite") (EVar "f")) (EVar "site"))))
(DFunDef false "mapTree" (PWild (PCon "CTLeaf" (PVar "arm"))) (EApp (EVar "CTLeaf") (EVar "arm")))
(DFunDef false "mapTree" ((PVar "f") (PCon "CTGuard" (PVar "arm") (PVar "onFail"))) (EApp (EApp (EVar "CTGuard") (EVar "arm")) (EApp (EApp (EVar "mapTree") (EVar "f")) (EVar "onFail"))))
(DFunDef false "mapTree" ((PVar "f") (PCon "CTSwitch" (PVar "branches") (PVar "fallback"))) (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EVar "map") (EApp (EVar "mapBranch") (EVar "f"))) (EVar "branches"))) (EApp (EApp (EVar "mapTree") (EVar "f")) (EVar "fallback"))))
(DFunDef false "mapTree" ((PVar "f") (PCon "CTDrop" (PVar "rest"))) (EApp (EVar "CTDrop") (EApp (EApp (EVar "mapTree") (EVar "f")) (EVar "rest"))))
(DTypeSig false "mapFailSite" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "FailSite") (TyCon "FailSite"))))
(DFunDef false "mapFailSite" ((PVar "f") (PCon "NoArm" (PVar "loc"))) (EApp (EVar "NoArm") (EApp (EVar "f") (EVar "loc"))))
(DFunDef false "mapFailSite" ((PVar "f") (PCon "LetRefuted" (PVar "loc"))) (EApp (EVar "LetRefuted") (EApp (EVar "f") (EVar "loc"))))
(DFunDef false "mapFailSite" ((PVar "f") (PCon "VariantMiss" (PVar "loc") (PVar "con"))) (EApp (EApp (EVar "VariantMiss") (EApp (EVar "f") (EVar "loc"))) (EVar "con")))
(DTypeSig false "mapBranch" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "CTBranch") (TyCon "CTBranch"))))
(DFunDef false "mapBranch" ((PVar "f") (PCon "CTBranch" (PVar "head") (PVar "tree"))) (EApp (EApp (EVar "CTBranch") (EVar "head")) (EApp (EApp (EVar "mapTree") (EVar "f")) (EVar "tree"))))
(DTypeSig false "mapStmt" (TyFun (TyCon "Marks") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "mapStmt" ((PVar "m") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))
(DFunDef false "mapStmt" ((PVar "m") (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "CSLet") (EVar "isRec")) (EVar "pat2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))))
(DFunDef false "mapStmt" ((PVar "m") (PCon "CSAssign" (PVar "name") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "name")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))
(DTypeSig false "trapSite" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "trapSite" ((PCon "CApp" (PVar "head") (PVar "args") PWild) (PVar "rest")) (EApp (EApp (EVar "trapSite") (EVar "head")) (EBinOp "++" (EVar "args") (EVar "rest"))))
(DFunDef false "trapSite" ((PCon "CStatic" (PVar "e")) (PVar "rest")) (EApp (EApp (EVar "trapSite") (EVar "e")) (EVar "rest")))
(DFunDef false "trapSite" ((PCon "CVar" (PVar "name") PWild) (PVar "args")) (EIf (EBinOp "==" (EVar "name") (EVar "siteSentinelName")) (EApp (EVar "siteArgsLoc") (EVar "args")) (EVar "None")))
(DFunDef false "trapSite" ((POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild)) PWild) (EVar "None"))
(DTypeSig false "siteArgsLoc" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "siteArgsLoc" ((PList (PCon "CLit" (PCon "LString" (PVar "file"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "col"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endCol"))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol"))))
(DFunDef false "siteArgsLoc" (PWild) (EVar "None"))
(DTypeSig false "siteLiterals" (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "siteLiterals" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EListLit (EApp (EVar "CLit") (EApp (EVar "LString") (EVar "file"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "line"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "col"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "endLine"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "endCol")))))
(DTypeSig false "withSpineArgs" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "withSpineArgs" ((PVar "args") (PCon "CApp" (PVar "head") (PVar "own") (PVar "site"))) (EBlock (DoLet false false (PVar "before") (EBinOp "-" (EApp (EVar "length") (EVar "args")) (EApp (EVar "length") (EVar "own")))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "withSpineArgs") (EApp (EApp (EVar "take") (EVar "before")) (EVar "args"))) (EVar "head"))) (EApp (EApp (EVar "drop") (EVar "before")) (EVar "args"))) (EVar "site")))))
(DFunDef false "withSpineArgs" ((PVar "args") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "withSpineArgs") (EVar "args")) (EVar "e"))))
(DFunDef false "withSpineArgs" (PWild (PAs "head" (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild)))) (EVar "head"))
# MARK
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "BinderId" false) (mem "Ty" true) (mem "Constraint" true) (mem "EffAtomTy" true) (mem "Pat" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CallSite" true) (mem "CField" true) (mem "CArm" true) (mem "CGuard" true) (mem "CTree" true) (mem "FailSite" true) (mem "CTBranch" true) (mem "CStmt" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "Unfolding" true) (mem "LinkedUnfolding" true) (mem "siteSentinelName" false))))
(DData Private "Marks" () ((variant "Marks" (ConNamed (field "onLoc" (TyFun (TyCon "Loc") (TyCon "Loc"))) (field "onBinder" (TyFun (TyCon "BinderId") (TyCon "BinderId")))))) ())
(DTypeSig false "locMarks" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyCon "Marks")))
(DFunDef false "locMarks" ((PVar "f")) (ERecordCreate "Marks" ((fa "onLoc" (EVar "f")) (fa "onBinder" (EVar "identity")))))
(DTypeSig false "binderMarks" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyCon "Marks")))
(DFunDef false "binderMarks" ((PVar "f")) (ERecordCreate "Marks" ((fa "onLoc" (EVar "identity")) (fa "onBinder" (EVar "f")))))
(DTypeSig true "mapBindLocs" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBindLocs" ((PVar "f") (PVar "bind")) (EApp (EApp (EVar "mapBind") (EApp (EVar "locMarks") (EVar "f"))) (EVar "bind")))
(DTypeSig true "mapEntryLocs" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapEntryLocs" ((PVar "f") (PVar "entry")) (EApp (EApp (EVar "mapEntry") (EApp (EVar "locMarks") (EVar "f"))) (EVar "entry")))
(DTypeSig true "mapUnfoldingLocs" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "LinkedUnfolding") (TyCon "LinkedUnfolding"))))
(DFunDef false "mapUnfoldingLocs" ((PVar "f") (PVar "row")) (ERecordUpdate (EVar "row") ((fa "luUnfolding" (EApp (EApp (EVar "mapUnfolding") (EVar "f")) (EFieldAccess (EVar "row") "luUnfolding"))))))
(DTypeSig true "mapBindBinderIds" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBindBinderIds" ((PVar "f") (PVar "bind")) (EApp (EApp (EVar "mapBind") (EApp (EVar "binderMarks") (EVar "f"))) (EVar "bind")))
(DTypeSig true "mapEntryBinderIds" (TyFun (TyFun (TyCon "BinderId") (TyCon "BinderId")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapEntryBinderIds" ((PVar "f") (PVar "entry")) (EApp (EApp (EVar "mapEntry") (EApp (EVar "binderMarks") (EVar "f"))) (EVar "entry")))
(DTypeSig false "mapUnfolding" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "Unfolding") (TyCon "Unfolding"))))
(DFunDef false "mapUnfolding" (PWild (PCon "Literal" (PVar "lit"))) (EApp (EVar "Literal") (EVar "lit")))
(DFunDef false "mapUnfolding" (PWild (PCon "NullaryCtor" (PVar "name"))) (EApp (EVar "NullaryCtor") (EVar "name")))
(DFunDef false "mapUnfolding" (PWild (PCon "Identity")) (EVar "Identity"))
(DFunDef false "mapUnfolding" ((PVar "f") (PCon "Forward" (PVar "arity") (PVar "head") (PVar "site"))) (EApp (EApp (EApp (EVar "Forward") (EVar "arity")) (EVar "head")) (EApp (EVar "f") (EVar "site"))))
(DFunDef false "mapUnfolding" ((PVar "f") (PCon "ForwardAtLeast" (PVar "slot") (PVar "bound") (PVar "arity") (PVar "head") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "bound")) (EVar "arity")) (EVar "head")) (EApp (EVar "f") (EVar "site"))))
(DFunDef false "mapUnfolding" ((PVar "f") (PCon "ForwardWithLiteral" (PVar "lit") (PVar "arity") (PVar "head") (PVar "site"))) (EApp (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EVar "arity")) (EVar "head")) (EApp (EVar "f") (EVar "site"))))
(DTypeSig false "mapPat" (TyFun (TyCon "Marks") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "mapPat" ((PVar "m") (PCon "PVar" (PVar "name") (PVar "loc") (PVar "bid"))) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "loc"))) (EApp (EFieldAccess (EVar "m") "onBinder") (EVar "bid"))))
(DFunDef false "mapPat" (PWild (PCon "PWild")) (EVar "PWild"))
(DFunDef false "mapPat" (PWild (PCon "PLit" (PVar "lit"))) (EApp (EVar "PLit") (EVar "lit")))
(DFunDef false "mapPat" ((PVar "m") (PCon "PCon" (PVar "name") (PVar "origin") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "name")) (EVar "origin")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "ps"))))
(DFunDef false "mapPat" ((PVar "m") (PCon "PCons" (PVar "h") (PVar "t"))) (EBlock (DoLet false false (PVar "h2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "h"))) (DoExpr (EApp (EApp (EVar "PCons") (EVar "h2")) (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "t"))))))
(DFunDef false "mapPat" ((PVar "m") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "ps"))))
(DFunDef false "mapPat" ((PVar "m") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "ps"))))
(DFunDef false "mapPat" ((PVar "m") (PCon "PAs" (PVar "name") (PVar "loc") (PVar "bid") (PVar "inner"))) (EBlock (DoLet false false (PVar "bid2") (EApp (EFieldAccess (EVar "m") "onBinder") (EVar "bid"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "name")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "loc"))) (EVar "bid2")) (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "inner"))))))
(DFunDef false "mapPat" ((PVar "m") (PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "ps"))))
(DFunDef false "mapPat" (PWild (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "inclusive")))
(DFunDef false "mapPat" ((PVar "m") (PCon "PRec" (PVar "name") (PVar "origin") (PVar "fields") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "name")) (EVar "origin")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapRecField") (EVar "m"))) (EVar "fields"))) (EVar "rest")))
(DFunDef false "mapPat" ((PVar "m") (PCon "PLoc" PWild (PVar "inner"))) (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "inner")))
(DFunDef false "mapPat" ((PVar "m") (PCon "PAnn" (PVar "inner") (PVar "ty"))) (EBlock (DoLet false false (PVar "inner2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "inner"))) (DoExpr (EApp (EApp (EVar "PAnn") (EVar "inner2")) (EApp (EApp (EVar "mapTy") (EFieldAccess (EVar "m") "onLoc")) (EVar "ty"))))))
(DTypeSig false "mapRecField" (TyFun (TyCon "Marks") (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "mapRecField" ((PVar "m") (PCon "RecPatField" (PVar "name") (PVar "loc") (PVar "bid") (PVar "sub"))) (EBlock (DoLet false false (PVar "bid2") (EApp (EFieldAccess (EVar "m") "onBinder") (EVar "bid"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "name")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "loc"))) (EVar "bid2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapPat") (EVar "m"))) (EMethodRef "sub"))))))
(DTypeSig false "mapTy" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyCon" (PVar "name") (PVar "loc") (PVar "origin"))) (ERecordCreate "TyCon" ((fa "tyConName" (EVar "name")) (fa "tyConLoc" (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "loc"))) (fa "tyConOrigin" (EVar "origin")))))
(DFunDef false "mapTy" (PWild (PCon "TyVar" (PVar "name"))) (EApp (EVar "TyVar") (EVar "name")))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyApp" (PVar "head") (PVar "arg"))) (EApp (EApp (EVar "TyApp") (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "head"))) (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "arg"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "a"))) (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "b"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyTuple" (PVar "tys"))) (EApp (EVar "TyTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapTy") (EVar "f"))) (EVar "tys"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyEffect" (PVar "atoms") (PVar "vars") (PVar "inner"))) (EApp (EApp (EApp (EVar "TyEffect") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapEffAtom") (EVar "f"))) (EVar "atoms"))) (EVar "vars")) (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "inner"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyConstrained" (PVar "constraints") (PVar "inner"))) (EApp (EApp (EVar "TyConstrained") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapConstraint") (EVar "f"))) (EVar "constraints"))) (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "inner"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyNamed" (PVar "name") (PVar "inner") (PVar "domain"))) (EApp (EApp (EApp (EVar "TyNamed") (EVar "name")) (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "inner"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapEffAtom") (EVar "f"))) (EVar "domain"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyQual" (PVar "inner") (PVar "terms") (PVar "loc"))) (EApp (EApp (EApp (EVar "TyQual") (EApp (EApp (EVar "mapTy") (EVar "f")) (EVar "inner"))) (EVar "terms")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "loc"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyRow" (PVar "atoms") (PVar "vars") (PVar "loc"))) (EApp (EApp (EApp (EVar "TyRow") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapEffAtom") (EVar "f"))) (EVar "atoms"))) (EVar "vars")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "loc"))))
(DFunDef false "mapTy" ((PVar "f") (PCon "TyAuth" (PVar "terms") (PVar "loc"))) (EApp (EApp (EVar "TyAuth") (EVar "terms")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "loc"))))
(DTypeSig false "mapConstraint" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "Constraint") (TyCon "Constraint"))))
(DFunDef false "mapConstraint" ((PVar "f") (PVar "c")) (EVariantUpdate "Constraint" (EVar "c") ((fa "constraintArgs" (EApp (EApp (EMethodRef "map") (EApp (EVar "mapTy") (EVar "f"))) (EFieldAccess (EVar "c") "constraintArgs"))) (fa "constraintLoc" (EApp (EApp (EMethodRef "map") (EVar "f")) (EFieldAccess (EVar "c") "constraintLoc"))))))
(DTypeSig false "mapEffAtom" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "EffAtomTy") (TyCon "EffAtomTy"))))
(DFunDef false "mapEffAtom" ((PVar "f") (PVar "atom")) (EVariantUpdate "EffAtomTy" (EVar "atom") ((fa "eatLoc" (EApp (EApp (EMethodRef "map") (EVar "f")) (EFieldAccess (EVar "atom") "eatLoc"))))))
(DTypeSig false "mapBind" (TyFun (TyCon "Marks") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBind" ((PVar "m") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EBlock (DoLet false false (PVar "clauses2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapClause") (EVar "m"))) (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "clauses2")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "site"))) (EApp (EFieldAccess (EVar "m") "onBinder") (EVar "bid"))))))
(DTypeSig false "mapClause" (TyFun (TyCon "Marks") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "mapClause" ((PVar "m") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "pats2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DTypeSig false "mapEntry" (TyFun (TyCon "Marks") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapEntry" ((PVar "m") (PCon "CImplEntry" (PVar "method") (PVar "score") (PVar "arity") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "method")) (EVar "score")) (EVar "arity")) (EApp (EApp (EVar "mapBody") (EVar "m")) (EVar "body"))))
(DTypeSig false "mapBody" (TyFun (TyCon "Marks") (TyFun (TyCon "CImplBody") (TyCon "CImplBody"))))
(DFunDef false "mapBody" ((PVar "m") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "positions") (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "positions")) (EVar "pats2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DFunDef false "mapBody" ((PVar "m") (PCon "CImplDefault" (PVar "iface") (PVar "tag") (PVar "key") (PVar "sym") (PVar "positions") (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "iface")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "positions")) (EVar "pats2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DTypeSig false "mapExpr" (TyFun (TyCon "Marks") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "mapExpr" (PWild (PCon "CLit" (PVar "lit"))) (EApp (EVar "CLit") (EVar "lit")))
(DFunDef false "mapExpr" (PWild (PCon "CVar" (PVar "name") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr")))
(DFunDef false "mapExpr" ((PVar "m") (PAs "app" (PCon "CApp" (PVar "head") (PVar "args") (PCon "CallSite" (PVar "mode") (PVar "isTail") (PVar "loc"))))) (EBlock (DoLet false false (PVar "head2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "head"))) (DoLet false false (PVar "args2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapExpr") (EVar "m"))) (EVar "args"))) (DoLet false false (PVar "app2") (EApp (EApp (EApp (EVar "CApp") (EVar "head2")) (EVar "args2")) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "isTail")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "loc"))))) (DoExpr (EMatch (EApp (EApp (EVar "trapSite") (EVar "app")) (EListLit)) (arm (PCon "Some" (PVar "site")) () (EApp (EApp (EVar "withSpineArgs") (EApp (EVar "siteLiterals") (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "site")))) (EVar "app2"))) (arm (PCon "None") () (EVar "app2"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CLam" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapPat") (EVar "m"))) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CLam") (EVar "pats2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "pat"))) (DoLet false false (PVar "rhs2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "isRec")) (EVar "pat2")) (EVar "rhs2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "binds2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapBind") (EVar "m"))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EVar "binds2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "scrut"))) (DoExpr (EApp (EApp (EVar "CMatch") (EVar "scrut2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapArm") (EVar "m"))) (EVar "arms"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "scrut"))) (DoLet false false (PVar "arms2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapArm") (EVar "m"))) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut2")) (EVar "arms2")) (EApp (EApp (EVar "mapTree") (EFieldAccess (EVar "m") "onLoc")) (EVar "tree"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EBlock (DoLet false false (PVar "cond2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "cond"))) (DoLet false false (PVar "yes2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "yes"))) (DoExpr (EApp (EApp (EApp (EVar "CIf") (EVar "cond2")) (EVar "yes2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "no"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "l"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "l2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "r"))) (EVar "tag")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "site"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "x"))) (EVar "tag")) (EApp (EFieldAccess (EVar "m") "onLoc") (EVar "site"))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapExpr") (EVar "m"))) (EVar "es"))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapExpr") (EVar "m"))) (EVar "es"))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EVar "m"))) (EVar "fields"))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "record") (PVar "ordinal"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "x"))) (EVar "label")) (EVar "record")) (EVar "ordinal")))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EBlock (DoLet false false (PVar "base2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EVar "m"))) (EVar "fields"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EBlock (DoLet false false (PVar "base2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "base2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapField") (EVar "m"))) (EVar "fields"))))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapExpr") (EVar "m"))) (EVar "es"))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EBlock (DoLet false false (PVar "lo2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "lo"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeList") (EVar "lo2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "hi"))) (EVar "inclusive")))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EBlock (DoLet false false (PVar "lo2") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "lo"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeArray") (EVar "lo2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "hi"))) (EVar "inclusive")))))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapStmt") (EVar "m"))) (EVar "stmts"))))
(DFunDef false "mapExpr" (PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "mapExpr" (PWild (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes")))
(DFunDef false "mapExpr" ((PVar "m") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))
(DTypeSig false "mapField" (TyFun (TyCon "Marks") (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "mapField" ((PVar "m") (PCon "CField" (PVar "label") (PVar "ordinal") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "label")) (EVar "ordinal")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))
(DTypeSig false "mapArm" (TyFun (TyCon "Marks") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "mapArm" ((PVar "m") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "pat"))) (DoLet false false (PVar "guards2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapGuard") (EVar "m"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat2")) (EVar "guards2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "body"))))))
(DFunDef false "mapArm" ((PVar "m") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapGuard") (EVar "m"))) (EVar "guards"))) (EVar "owner")))))
(DTypeSig false "mapGuard" (TyFun (TyCon "Marks") (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "mapGuard" ((PVar "m") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))
(DFunDef false "mapGuard" ((PVar "m") (PCon "CGBind" (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "pat"))) (DoExpr (EApp (EApp (EVar "CGBind") (EVar "pat2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))))
(DTypeSig false "mapTree" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "CTree") (TyCon "CTree"))))
(DFunDef false "mapTree" ((PVar "f") (PCon "CTFail" (PVar "site"))) (EApp (EVar "CTFail") (EApp (EApp (EVar "mapFailSite") (EVar "f")) (EVar "site"))))
(DFunDef false "mapTree" (PWild (PCon "CTLeaf" (PVar "arm"))) (EApp (EVar "CTLeaf") (EVar "arm")))
(DFunDef false "mapTree" ((PVar "f") (PCon "CTGuard" (PVar "arm") (PVar "onFail"))) (EApp (EApp (EVar "CTGuard") (EVar "arm")) (EApp (EApp (EVar "mapTree") (EVar "f")) (EVar "onFail"))))
(DFunDef false "mapTree" ((PVar "f") (PCon "CTSwitch" (PVar "branches") (PVar "fallback"))) (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapBranch") (EVar "f"))) (EVar "branches"))) (EApp (EApp (EVar "mapTree") (EVar "f")) (EVar "fallback"))))
(DFunDef false "mapTree" ((PVar "f") (PCon "CTDrop" (PVar "rest"))) (EApp (EVar "CTDrop") (EApp (EApp (EVar "mapTree") (EVar "f")) (EVar "rest"))))
(DTypeSig false "mapFailSite" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "FailSite") (TyCon "FailSite"))))
(DFunDef false "mapFailSite" ((PVar "f") (PCon "NoArm" (PVar "loc"))) (EApp (EVar "NoArm") (EApp (EVar "f") (EVar "loc"))))
(DFunDef false "mapFailSite" ((PVar "f") (PCon "LetRefuted" (PVar "loc"))) (EApp (EVar "LetRefuted") (EApp (EVar "f") (EVar "loc"))))
(DFunDef false "mapFailSite" ((PVar "f") (PCon "VariantMiss" (PVar "loc") (PVar "con"))) (EApp (EApp (EVar "VariantMiss") (EApp (EVar "f") (EVar "loc"))) (EVar "con")))
(DTypeSig false "mapBranch" (TyFun (TyFun (TyCon "Loc") (TyCon "Loc")) (TyFun (TyCon "CTBranch") (TyCon "CTBranch"))))
(DFunDef false "mapBranch" ((PVar "f") (PCon "CTBranch" (PVar "head") (PVar "tree"))) (EApp (EApp (EVar "CTBranch") (EVar "head")) (EApp (EApp (EVar "mapTree") (EVar "f")) (EVar "tree"))))
(DTypeSig false "mapStmt" (TyFun (TyCon "Marks") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "mapStmt" ((PVar "m") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))
(DFunDef false "mapStmt" ((PVar "m") (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EVar "mapPat") (EVar "m")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "CSLet") (EVar "isRec")) (EVar "pat2")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))))
(DFunDef false "mapStmt" ((PVar "m") (PCon "CSAssign" (PVar "name") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "name")) (EApp (EApp (EVar "mapExpr") (EVar "m")) (EVar "e"))))
(DTypeSig false "trapSite" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "trapSite" ((PCon "CApp" (PVar "head") (PVar "args") PWild) (PVar "rest")) (EApp (EApp (EVar "trapSite") (EVar "head")) (EBinOp "++" (EVar "args") (EVar "rest"))))
(DFunDef false "trapSite" ((PCon "CStatic" (PVar "e")) (PVar "rest")) (EApp (EApp (EVar "trapSite") (EVar "e")) (EVar "rest")))
(DFunDef false "trapSite" ((PCon "CVar" (PVar "name") PWild) (PVar "args")) (EIf (EBinOp "==" (EVar "name") (EVar "siteSentinelName")) (EApp (EVar "siteArgsLoc") (EVar "args")) (EVar "None")))
(DFunDef false "trapSite" ((POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild)) PWild) (EVar "None"))
(DTypeSig false "siteArgsLoc" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "siteArgsLoc" ((PList (PCon "CLit" (PCon "LString" (PVar "file"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "col"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endCol"))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol"))))
(DFunDef false "siteArgsLoc" (PWild) (EVar "None"))
(DTypeSig false "siteLiterals" (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "siteLiterals" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EListLit (EApp (EVar "CLit") (EApp (EVar "LString") (EVar "file"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "line"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "col"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "endLine"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "endCol")))))
(DTypeSig false "withSpineArgs" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "withSpineArgs" ((PVar "args") (PCon "CApp" (PVar "head") (PVar "own") (PVar "site"))) (EBlock (DoLet false false (PVar "before") (EBinOp "-" (EApp (EMethodRef "length") (EVar "args")) (EApp (EMethodRef "length") (EVar "own")))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "withSpineArgs") (EApp (EApp (EVar "take") (EVar "before")) (EVar "args"))) (EVar "head"))) (EApp (EApp (EVar "drop") (EVar "before")) (EVar "args"))) (EVar "site")))))
(DFunDef false "withSpineArgs" ((PVar "args") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "withSpineArgs") (EVar "args")) (EVar "e"))))
(DFunDef false "withSpineArgs" (PWild (PAs "head" (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild)))) (EVar "head"))
