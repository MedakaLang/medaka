# META
source_lines=283
stages=DESUGAR,MARK
# SOURCE
-- Evidence coverage: does a published evidence table answer every site its
-- program's trees carry, once each, with the shape that site's reader accepts?
-- A pure walk over `Decl`s and an `EvTable`, so `types/publish.mdk` can judge a
-- `CheckedProgram` without importing `types.typecheck`.
--
-- The shape each node's reader accepts (`types/route_key.mdk`):
--   `EMethodAt`                          -> `EvMethod` (`evMethodRoutesIn`)
--   `EDictAt`                            -> `EvMany`   (`evDictRoutesIn`)
--   `EBinOp`, `EUnOp`, `EWideLit`        -> `EvOne`    (`evSiteRouteIn`)
--   `ENumLit`                            -> `EvLit`    (`evSiteLitIn`)
--   `EFieldAccess`, `ERecordUpdate`      -> `EvHead`   (`evSiteHeadIn`)
-- A node carrying `unminted` is answered by its reader without a lookup, so it
-- needs no entry.  `dictPass` rewrites every literal away, so a dict-passed tree
-- holds no `ENumLit` or `EWideLit`.
import frontend.ast.{
  OpPlace(..),
  Decl(..),
  Expr(..),
  Arm(..),
  Guard(..),
  GuardArm(..),
  DoStmt(..),
  InterpPart(..),
  FieldAssign(..),
  Section(..),
  FunClause(..),
  LetBind(..),
  IfaceMethod(..),
  MethodDefault(..),
  ImplMethod(..),
  EvId(..),
  isUnminted,
  EvVal(..),
  EvEntry(..),
  EvTable,
}
import support.util.{reverseL}
import types.route_key.{
  EvIndex, evidenceLookup, entriesAboveSegment, emptyIndexFor, claimSlot
}

-- The five answer kinds a published entry can have.
public export data EvShape =
  | ShapeOne
  | ShapeMany
  | ShapeMethod
  | ShapeLit
  | ShapeHead
  deriving (Eq, Debug)

-- One way a table fails its program.  An id is spelled as its module and its
-- ordinal.  `MissingEntry` is a site no entry answers under its id (none at the
-- ordinal, or one published by another module); `WrongShape` is a site whose
-- entry is of a kind its reader refuses, with the expected kind first;
-- `DuplicateOrdinal` is an ordinal two entries are published under.
public export data EvidenceFault =
  | MissingEntry String Int EvShape
  | WrongShape String Int EvShape EvShape
  | DuplicateOrdinal Int
  deriving (Eq, Debug)

export
evShapeOf : EvVal -> EvShape
evShapeOf (EvOne _) = ShapeOne
evShapeOf (EvMany _) = ShapeMany
evShapeOf (EvMethod _ _ _ _ _) = ShapeMethod
evShapeOf (EvLit _ _) = ShapeLit
evShapeOf (EvHead _) = ShapeHead

-- Every fault of [table] against [trees]: duplicated ordinals first, then each
-- uncovered site in tree order.  With no trees (a drive that returns none) only
-- the ordinals are judged.
export
evidenceFaults : Option (List Decl, List (String, List Decl)) ->
  EvTable ->
  List EvidenceFault
evidenceFaults trees table =
  let own = entriesAboveSegment table
  let index = emptyIndexFor own
  let dups = fillIndex index own []
  let sites = match trees
    None => []
    Some (core, mods) =>
      let visit = site index
      fold
        (acc m => foldEvidenceSites visit (snd m) acc)
        (foldEvidenceSites visit core [])
        mods
  reverseL dups ++ reverseL sites

fillIndex : EvIndex -> EvTable -> List EvidenceFault -> List EvidenceFault
fillIndex _ [] acc = acc
fillIndex idx ((e@(EvEntry (EvId _ i) _)) :: rest) acc =
  if claimSlot idx e then
    fillIndex idx rest acc
  else
    fillIndex idx rest (DuplicateOrdinal i :: acc)

-- The fault of one site, consed onto [acc]; none for a covered or unminted site.
site : EvIndex -> EvId -> EvShape -> List EvidenceFault -> List EvidenceFault
site idx (ev@(EvId m i)) want acc
  | isUnminted ev = acc
  | otherwise = match evidenceLookup (Some idx) "site" ev
    Err _ => MissingEntry m i want :: acc
    Ok v =>
      let got = evShapeOf v
      if got == want then acc else WrongShape m i want got :: acc

type VisitSite a = EvId -> EvShape -> String -> a -> a

-- Every evidence-bearing expression in tree order, including unminted sites.
export
foldEvidenceSites : (EvId -> EvShape -> a -> a) -> List Decl -> a -> a
foldEvidenceSites visit =
  foldNamedEvidenceSites (ev shape _ acc => visit ev shape acc)

-- Before elaboration a marked dictionary use can still become a plain
-- variable. Its spelling distinguishes a local with no abstraction.
export
foldNamedEvidenceSites : (EvId -> EvShape -> String -> a -> a) ->
  List Decl ->
  a ->
  a
foldNamedEvidenceSites _ [] acc = acc
foldNamedEvidenceSites visit (d :: rest) acc =
  foldNamedEvidenceSites visit rest (foldDeclSites visit d acc)

-- Every `Decl` that holds an expression.
foldDeclSites : VisitSite a -> Decl -> a -> a
foldDeclSites visit x0 acc = go x0
  where
    go (DFunDef _ _ _ e _ _) = foldExprSites visit e acc
    go (DInterface { methods = ms }) = foldIfaceMethodsSites visit ms acc
    go (DImpl { methods = ms }) = foldImplMethodsSites visit ms acc
    go (DProp _ _ _ _ e) = foldExprSites visit e acc
    go (DTest _ _ _ e) = foldExprSites visit e acc
    go (DLetGroup _ bs) = foldLetBindsSites visit bs acc
    go (DAttrib _ d) = go d
    go _ = acc

foldIfaceMethodsSites : VisitSite a -> List IfaceMethod -> a -> a
foldIfaceMethodsSites _ [] acc = acc
foldIfaceMethodsSites visit ((IfaceMethod _ _ (Some (MethodDefault clauses)) _) :: rest) acc =
  foldIfaceMethodsSites visit rest (foldClausesSites visit clauses acc)
foldIfaceMethodsSites visit ((IfaceMethod _ _ None _) :: rest) acc =
  foldIfaceMethodsSites visit rest acc

foldImplMethodsSites : VisitSite a -> List ImplMethod -> a -> a
foldImplMethodsSites _ [] acc = acc
foldImplMethodsSites visit ((ImplMethod _ _ e) :: rest) acc =
  foldImplMethodsSites visit rest (foldExprSites visit e acc)

foldLetBindsSites : VisitSite a -> List LetBind -> a -> a
foldLetBindsSites _ [] acc = acc
foldLetBindsSites visit ((LetBind _ clauses _ _) :: rest) acc =
  foldLetBindsSites visit rest (foldClausesSites visit clauses acc)

foldClausesSites : VisitSite a -> List FunClause -> a -> a
foldClausesSites _ [] acc = acc
foldClausesSites visit ((FunClause _ e) :: rest) acc =
  foldClausesSites visit rest (foldExprSites visit e acc)

foldExprsSites : VisitSite a -> List Expr -> a -> a
foldExprsSites _ [] acc = acc
foldExprsSites visit (e :: rest) acc =
  foldExprsSites visit rest (foldExprSites visit e acc)

-- Every constructor is listed, leaves included, so a new `Expr` node makes this
-- match non-exhaustive rather than silently unwalked.
foldExprSites : VisitSite a -> Expr -> a -> a
foldExprSites _ (ELit _) acc = acc
foldExprSites _ (EVar _) acc = acc
foldExprSites visit (EApp a b) acc =
  foldExprSites visit b (foldExprSites visit a acc)
foldExprSites visit (ELam _ b) acc = foldExprSites visit b acc
foldExprSites visit (ELet _ _ _ e1 e2) acc =
  foldExprSites visit e2 (foldExprSites visit e1 acc)
foldExprSites visit (EMatch e0 arms) acc =
  foldArmsSites visit arms (foldExprSites visit e0 acc)
foldExprSites visit (EIf c t el) acc =
  foldExprSites visit el (foldExprSites visit t (foldExprSites visit c acc))
foldExprSites visit (EBinOp _ a b (OpPlace _ ev)) acc =
  visit ev ShapeOne "" (foldExprSites visit b (foldExprSites visit a acc))
foldExprSites visit (EUnOp _ a (OpPlace _ ev)) acc =
  visit ev ShapeOne "" (foldExprSites visit a acc)
foldExprSites visit (EInfix _ a b) acc =
  foldExprSites visit b (foldExprSites visit a acc)
foldExprSites visit (EFieldAccess e0 _ ev) acc =
  visit ev ShapeHead "" (foldExprSites visit e0 acc)
foldExprSites visit (ETuple es) acc = foldExprsSites visit es acc
foldExprSites visit (EListLit es) acc = foldExprsSites visit es acc
foldExprSites visit (EArrayLit es) acc = foldExprsSites visit es acc
foldExprSites visit (ERangeList lo hi _) acc =
  foldExprSites visit hi (foldExprSites visit lo acc)
foldExprSites visit (ERangeArray lo hi _) acc =
  foldExprSites visit hi (foldExprSites visit lo acc)
foldExprSites visit (ESlice e0 lo hi _) acc =
  foldExprSites visit hi (foldExprSites visit lo (foldExprSites visit e0 acc))
foldExprSites visit (ELetGroup bs e2) acc =
  foldExprSites visit e2 (foldLetBindsSites visit bs acc)
foldExprSites _ (ESection (SecBare _ _)) acc = acc
foldExprSites visit (ESection (SecRight _ e0 _)) acc =
  foldExprSites visit e0 acc
foldExprSites visit (ESection (SecLeft e0 _ _)) acc = foldExprSites visit e0 acc
foldExprSites visit (EIndex e0 i) acc =
  foldExprSites visit i (foldExprSites visit e0 acc)
foldExprSites visit (EAnnot e0 _) acc = foldExprSites visit e0 acc
foldExprSites visit (EHeadAnnot e0 _) acc = foldExprSites visit e0 acc
foldExprSites visit (EBlock stmts) acc = foldStmtsSites visit stmts acc
foldExprSites visit (EDo _ stmts) acc = foldStmtsSites visit stmts acc
foldExprSites visit (EStringInterp parts) acc = foldInterpSites visit parts acc
foldExprSites visit (EGuards arms) acc = foldGuardArmsSites visit arms acc
foldExprSites visit (ERecordCreate _ _ fs) acc = foldFieldsSites visit fs acc
foldExprSites visit (ERecordUpdate e0 fs ev) acc =
  visit ev ShapeHead "" (foldFieldsSites visit fs (foldExprSites visit e0 acc))
foldExprSites visit (EVariantUpdate _ _ e0 fs) acc =
  foldFieldsSites visit fs (foldExprSites visit e0 acc)
foldExprSites visit (EMapLit _ kvs) acc = foldKvsSites visit kvs acc
foldExprSites visit (ESetLit _ es) acc = foldExprsSites visit es acc
foldExprSites visit (EAsPat _ e0) acc = foldExprSites visit e0 acc
foldExprSites visit (EOrPat es) acc = foldExprsSites visit es acc
foldExprSites _ (EMethodRef _) acc = acc
foldExprSites _ (EDictApp _) acc = acc
foldExprSites _ (EVarAt _ _) acc = acc
foldExprSites _ (ERef _ _) acc = acc
foldExprSites visit (EMethodAt _ _ ev) acc = visit ev ShapeMethod "" acc
foldExprSites visit (EDictAt name _ ev) acc = visit ev ShapeMany name acc
foldExprSites visit (ELoc _ e0) acc = foldExprSites visit e0 acc
foldExprSites visit (EDoOrigin _ e0) acc = foldExprSites visit e0 acc
foldExprSites visit (ENumLit _ ev _) acc = visit ev ShapeLit "" acc
foldExprSites visit (EWideLit _ _ ev _) acc = visit ev ShapeOne "" acc

foldArmsSites : VisitSite a -> List Arm -> a -> a
foldArmsSites _ [] acc = acc
foldArmsSites visit ((Arm _ gs body) :: rest) acc =
  foldArmsSites
    visit
    rest
    (foldExprSites visit body (foldGuardsSites visit gs acc))

foldGuardsSites : VisitSite a -> List Guard -> a -> a
foldGuardsSites _ [] acc = acc
foldGuardsSites visit ((GBool e) :: rest) acc =
  foldGuardsSites visit rest (foldExprSites visit e acc)
foldGuardsSites visit ((GBind _ e) :: rest) acc =
  foldGuardsSites visit rest (foldExprSites visit e acc)

foldGuardArmsSites : VisitSite a -> List GuardArm -> a -> a
foldGuardArmsSites _ [] acc = acc
foldGuardArmsSites visit ((GuardArm gs body) :: rest) acc =
  foldGuardArmsSites
    visit
    rest
    (foldExprSites visit body (foldGuardsSites visit gs acc))

foldStmtsSites : VisitSite a -> List DoStmt -> a -> a
foldStmtsSites _ [] acc = acc
foldStmtsSites visit (s :: rest) acc =
  foldStmtsSites visit rest (foldStmtSites visit s acc)

foldStmtSites : VisitSite a -> DoStmt -> a -> a
foldStmtSites visit (DoExpr e) acc = foldExprSites visit e acc
foldStmtSites visit (DoBind _ e) acc = foldExprSites visit e acc
foldStmtSites visit (DoLet _ _ _ e _) acc = foldExprSites visit e acc
foldStmtSites visit (DoAssign _ e) acc = foldExprSites visit e acc
foldStmtSites visit (DoFieldAssign _ _ e) acc = foldExprSites visit e acc

foldInterpSites : VisitSite a -> List InterpPart -> a -> a
foldInterpSites _ [] acc = acc
foldInterpSites visit ((InterpStr _) :: rest) acc =
  foldInterpSites visit rest acc
foldInterpSites visit ((InterpExpr e) :: rest) acc =
  foldInterpSites visit rest (foldExprSites visit e acc)

foldFieldsSites : VisitSite a -> List FieldAssign -> a -> a
foldFieldsSites _ [] acc = acc
foldFieldsSites visit ((FieldAssign _ e) :: rest) acc =
  foldFieldsSites visit rest (foldExprSites visit e acc)

foldKvsSites : VisitSite a -> List (Expr, Expr) -> a -> a
foldKvsSites _ [] acc = acc
foldKvsSites visit ((k, v) :: rest) acc =
  foldKvsSites visit rest (foldExprSites visit v (foldExprSites visit k acc))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "OpPlace" true) (mem "Decl" true) (mem "Expr" true) (mem "Arm" true) (mem "Guard" true) (mem "GuardArm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "EvId" true) (mem "isUnminted" false) (mem "EvVal" true) (mem "EvEntry" true) (mem "EvTable" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "EvIndex" false) (mem "evidenceLookup" false) (mem "entriesAboveSegment" false) (mem "emptyIndexFor" false) (mem "claimSlot" false))))
(DData Public "EvShape" () ((variant "ShapeOne" (ConPos)) (variant "ShapeMany" (ConPos)) (variant "ShapeMethod" (ConPos)) (variant "ShapeLit" (ConPos)) (variant "ShapeHead" (ConPos))) ())
(DImpl true "Eq" ((TyCon "EvShape")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ShapeOne") (PCon "ShapeOne")) () (EVar "True")) (arm (PTuple (PCon "ShapeMany") (PCon "ShapeMany")) () (EVar "True")) (arm (PTuple (PCon "ShapeMethod") (PCon "ShapeMethod")) () (EVar "True")) (arm (PTuple (PCon "ShapeLit") (PCon "ShapeLit")) () (EVar "True")) (arm (PTuple (PCon "ShapeHead") (PCon "ShapeHead")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "EvShape")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ShapeOne") () (ELit (LString "ShapeOne"))) (arm (PCon "ShapeMany") () (ELit (LString "ShapeMany"))) (arm (PCon "ShapeMethod") () (ELit (LString "ShapeMethod"))) (arm (PCon "ShapeLit") () (ELit (LString "ShapeLit"))) (arm (PCon "ShapeHead") () (ELit (LString "ShapeHead")))))))
(DData Public "EvidenceFault" () ((variant "MissingEntry" (ConPos (TyCon "String") (TyCon "Int") (TyCon "EvShape"))) (variant "WrongShape" (ConPos (TyCon "String") (TyCon "Int") (TyCon "EvShape") (TyCon "EvShape"))) (variant "DuplicateOrdinal" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "EvidenceFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "MissingEntry" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "MissingEntry" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "WrongShape" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "WrongShape" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple (PCon "DuplicateOrdinal" (PVar "$der$a0")) (PCon "DuplicateOrdinal" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "EvidenceFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "MissingEntry" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MissingEntry ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "WrongShape" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrongShape ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3"))))) (arm (PCon "DuplicateOrdinal" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateOrdinal ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "evShapeOf" (TyFun (TyCon "EvVal") (TyCon "EvShape")))
(DFunDef false "evShapeOf" ((PCon "EvOne" PWild)) (EVar "ShapeOne"))
(DFunDef false "evShapeOf" ((PCon "EvMany" PWild)) (EVar "ShapeMany"))
(DFunDef false "evShapeOf" ((PCon "EvMethod" PWild PWild PWild PWild PWild)) (EVar "ShapeMethod"))
(DFunDef false "evShapeOf" ((PCon "EvLit" PWild PWild)) (EVar "ShapeLit"))
(DFunDef false "evShapeOf" ((PCon "EvHead" PWild)) (EVar "ShapeHead"))
(DTypeSig true "evidenceFaults" (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyFun (TyCon "EvTable") (TyApp (TyCon "List") (TyCon "EvidenceFault")))))
(DFunDef false "evidenceFaults" ((PVar "trees") (PVar "table")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "entriesAboveSegment") (EVar "table"))) (DoLet false false (PVar "index") (EApp (EVar "emptyIndexFor") (EVar "own"))) (DoLet false false (PVar "dups") (EApp (EApp (EApp (EVar "fillIndex") (EVar "index")) (EVar "own")) (EListLit))) (DoLet false false (PVar "sites") (EMatch (EVar "trees") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "core") (PVar "mods"))) () (EBlock (DoLet false false (PVar "visit") (EApp (EVar "site") (EVar "index"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EVar "foldEvidenceSites") (EVar "visit")) (EApp (EVar "snd") (EVar "m"))) (EVar "acc")))) (EApp (EApp (EApp (EVar "foldEvidenceSites") (EVar "visit")) (EVar "core")) (EListLit))) (EVar "mods"))))))) (DoExpr (EBinOp "++" (EApp (EVar "reverseL") (EVar "dups")) (EApp (EVar "reverseL") (EVar "sites"))))))
(DTypeSig false "fillIndex" (TyFun (TyCon "EvIndex") (TyFun (TyCon "EvTable") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "fillIndex" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "fillIndex" ((PVar "idx") (PCons (PAs "e" (PCon "EvEntry" (PCon "EvId" PWild (PVar "i")) PWild)) (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "claimSlot") (EVar "idx")) (EVar "e")) (EApp (EApp (EApp (EVar "fillIndex") (EVar "idx")) (EVar "rest")) (EVar "acc")) (EApp (EApp (EApp (EVar "fillIndex") (EVar "idx")) (EVar "rest")) (EBinOp "::" (EApp (EVar "DuplicateOrdinal") (EVar "i")) (EVar "acc")))))
(DTypeSig false "site" (TyFun (TyCon "EvIndex") (TyFun (TyCon "EvId") (TyFun (TyCon "EvShape") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault")))))))
(DFunDef false "site" ((PVar "idx") (PAs "ev" (PCon "EvId" (PVar "m") (PVar "i"))) (PVar "want") (PVar "acc")) (EIf (EApp (EVar "isUnminted") (EVar "ev")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "evidenceLookup") (EApp (EVar "Some") (EVar "idx"))) (ELit (LString "site"))) (EVar "ev")) (arm (PCon "Err" PWild) () (EBinOp "::" (EApp (EApp (EApp (EVar "MissingEntry") (EVar "m")) (EVar "i")) (EVar "want")) (EVar "acc"))) (arm (PCon "Ok" (PVar "v")) () (EBlock (DoLet false false (PVar "got") (EApp (EVar "evShapeOf") (EVar "v"))) (DoExpr (EIf (EBinOp "==" (EVar "got") (EVar "want")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "WrongShape") (EVar "m")) (EVar "i")) (EVar "want")) (EVar "got")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeAlias false "VisitSite" ("a") (TyFun (TyCon "EvId") (TyFun (TyCon "EvShape") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyVar "a"))))))
(DTypeSig true "foldEvidenceSites" (TyFun (TyFun (TyCon "EvId") (TyFun (TyCon "EvShape") (TyFun (TyVar "a") (TyVar "a")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldEvidenceSites" ((PVar "visit")) (EApp (EVar "foldNamedEvidenceSites") (ELam ((PVar "ev") (PVar "shape") PWild (PVar "acc")) (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "shape")) (EVar "acc")))))
(DTypeSig true "foldNamedEvidenceSites" (TyFun (TyFun (TyCon "EvId") (TyFun (TyCon "EvShape") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyVar "a"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldNamedEvidenceSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldNamedEvidenceSites" ((PVar "visit") (PCons (PVar "d") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldNamedEvidenceSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldDeclSites") (EVar "visit")) (EVar "d")) (EVar "acc"))))
(DTypeSig false "foldDeclSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyCon "Decl") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldDeclSites" ((PVar "visit") (PVar "x0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild PWild PWild (PVar "e") PWild PWild)) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))) (clause ((PRec "DInterface" ((rf "methods" (PVar "ms"))) false)) (EApp (EApp (EApp (EVar "foldIfaceMethodsSites") (EVar "visit")) (EVar "ms")) (EVar "acc"))) (clause ((PRec "DImpl" ((rf "methods" (PVar "ms"))) false)) (EApp (EApp (EApp (EVar "foldImplMethodsSites") (EVar "visit")) (EVar "ms")) (EVar "acc"))) (clause ((PCon "DProp" PWild PWild PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))) (clause ((PCon "DTest" PWild PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))) (clause ((PCon "DLetGroup" PWild (PVar "bs"))) (EApp (EApp (EApp (EVar "foldLetBindsSites") (EVar "visit")) (EVar "bs")) (EVar "acc"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "foldIfaceMethodsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldIfaceMethodsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldIfaceMethodsSites" ((PVar "visit") (PCons (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldIfaceMethodsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldClausesSites") (EVar "visit")) (EVar "clauses")) (EVar "acc"))))
(DFunDef false "foldIfaceMethodsSites" ((PVar "visit") (PCons (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldIfaceMethodsSites") (EVar "visit")) (EVar "rest")) (EVar "acc")))
(DTypeSig false "foldImplMethodsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldImplMethodsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldImplMethodsSites" ((PVar "visit") (PCons (PCon "ImplMethod" PWild PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldImplMethodsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldLetBindsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldLetBindsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldLetBindsSites" ((PVar "visit") (PCons (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldLetBindsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldClausesSites") (EVar "visit")) (EVar "clauses")) (EVar "acc"))))
(DTypeSig false "foldClausesSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldClausesSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldClausesSites" ((PVar "visit") (PCons (PCon "FunClause" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldClausesSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldExprsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldExprsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprsSites" ((PVar "visit") (PCons (PVar "e") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldExprSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyCon "Expr") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldExprSites" (PWild (PCon "ELit" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" (PWild (PCon "EVar" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EApp" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "b")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "a")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ELam" PWild (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "b")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e2")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e1")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EMatch" (PVar "e0") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldArmsSites") (EVar "visit")) (EVar "arms")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "el")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "t")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "c")) (EVar "acc")))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EBinOp" PWild (PVar "a") (PVar "b") (PCon "OpPlace" PWild (PVar "ev"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeOne")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "b")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "a")) (EVar "acc")))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EUnOp" PWild (PVar "a") (PCon "OpPlace" PWild (PVar "ev"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeOne")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "a")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EInfix" PWild (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "b")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "a")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EFieldAccess" (PVar "e0") PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeHead")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ETuple" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "es")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EListLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "es")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EArrayLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "es")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ERangeList" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "hi")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "lo")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "hi")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "lo")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "hi")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "lo")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ELetGroup" (PVar "bs") (PVar "e2")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e2")) (EApp (EApp (EApp (EVar "foldLetBindsSites") (EVar "visit")) (EVar "bs")) (EVar "acc"))))
(DFunDef false "foldExprSites" (PWild (PCon "ESection" (PCon "SecBare" PWild PWild)) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ESection" (PCon "SecRight" PWild (PVar "e0") PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EIndex" (PVar "e0") (PVar "i")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "i")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EHeadAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldStmtsSites") (EVar "visit")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldStmtsSites") (EVar "visit")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EStringInterp" (PVar "parts")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldInterpSites") (EVar "visit")) (EVar "parts")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldGuardArmsSites") (EVar "visit")) (EVar "arms")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ERecordCreate" PWild PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldFieldsSites") (EVar "visit")) (EVar "fs")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeHead")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "foldFieldsSites") (EVar "visit")) (EVar "fs")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldFieldsSites") (EVar "visit")) (EVar "fs")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldKvsSites") (EVar "visit")) (EVar "kvs")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "es")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EAsPat" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "es")) (EVar "acc")))
(DFunDef false "foldExprSites" (PWild (PCon "EMethodRef" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" (PWild (PCon "EDictApp" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" (PWild (PCon "EVarAt" PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" (PWild (PCon "ERef" PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EMethodAt" PWild PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeMethod")) (ELit (LString ""))) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EDictAt" (PVar "name") PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeMany")) (EVar "name")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ELoc" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EDoOrigin" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ENumLit" PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeLit")) (ELit (LString ""))) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EWideLit" PWild PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeOne")) (ELit (LString ""))) (EVar "acc")))
(DTypeSig false "foldArmsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldArmsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldArmsSites" ((PVar "visit") (PCons (PCon "Arm" PWild (PVar "gs") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldArmsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "body")) (EApp (EApp (EApp (EVar "foldGuardsSites") (EVar "visit")) (EVar "gs")) (EVar "acc")))))
(DTypeSig false "foldGuardsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldGuardsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldGuardsSites" ((PVar "visit") (PCons (PCon "GBool" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldGuardsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DFunDef false "foldGuardsSites" ((PVar "visit") (PCons (PCon "GBind" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldGuardsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldGuardArmsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldGuardArmsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldGuardArmsSites" ((PVar "visit") (PCons (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldGuardArmsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "body")) (EApp (EApp (EApp (EVar "foldGuardsSites") (EVar "visit")) (EVar "gs")) (EVar "acc")))))
(DTypeSig false "foldStmtsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldStmtsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldStmtsSites" ((PVar "visit") (PCons (PVar "s") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldStmtsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldStmtSites") (EVar "visit")) (EVar "s")) (EVar "acc"))))
(DTypeSig false "foldStmtSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyCon "DoStmt") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldStmtSites" ((PVar "visit") (PCon "DoExpr" (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc")))
(DFunDef false "foldStmtSites" ((PVar "visit") (PCon "DoBind" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc")))
(DFunDef false "foldStmtSites" ((PVar "visit") (PCon "DoLet" PWild PWild PWild (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc")))
(DFunDef false "foldStmtSites" ((PVar "visit") (PCon "DoAssign" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc")))
(DFunDef false "foldStmtSites" ((PVar "visit") (PCon "DoFieldAssign" PWild PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc")))
(DTypeSig false "foldInterpSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "InterpPart")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldInterpSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldInterpSites" ((PVar "visit") (PCons (PCon "InterpStr" PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldInterpSites") (EVar "visit")) (EVar "rest")) (EVar "acc")))
(DFunDef false "foldInterpSites" ((PVar "visit") (PCons (PCon "InterpExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldInterpSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldFieldsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldFieldsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldFieldsSites" ((PVar "visit") (PCons (PCon "FieldAssign" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldFieldsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldKvsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldKvsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldKvsSites" ((PVar "visit") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldKvsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "v")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "k")) (EVar "acc")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "OpPlace" true) (mem "Decl" true) (mem "Expr" true) (mem "Arm" true) (mem "Guard" true) (mem "GuardArm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "EvId" true) (mem "isUnminted" false) (mem "EvVal" true) (mem "EvEntry" true) (mem "EvTable" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "EvIndex" false) (mem "evidenceLookup" false) (mem "entriesAboveSegment" false) (mem "emptyIndexFor" false) (mem "claimSlot" false))))
(DData Public "EvShape" () ((variant "ShapeOne" (ConPos)) (variant "ShapeMany" (ConPos)) (variant "ShapeMethod" (ConPos)) (variant "ShapeLit" (ConPos)) (variant "ShapeHead" (ConPos))) ())
(DImpl true "Eq" ((TyCon "EvShape")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ShapeOne") (PCon "ShapeOne")) () (EVar "True")) (arm (PTuple (PCon "ShapeMany") (PCon "ShapeMany")) () (EVar "True")) (arm (PTuple (PCon "ShapeMethod") (PCon "ShapeMethod")) () (EVar "True")) (arm (PTuple (PCon "ShapeLit") (PCon "ShapeLit")) () (EVar "True")) (arm (PTuple (PCon "ShapeHead") (PCon "ShapeHead")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "EvShape")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ShapeOne") () (ELit (LString "ShapeOne"))) (arm (PCon "ShapeMany") () (ELit (LString "ShapeMany"))) (arm (PCon "ShapeMethod") () (ELit (LString "ShapeMethod"))) (arm (PCon "ShapeLit") () (ELit (LString "ShapeLit"))) (arm (PCon "ShapeHead") () (ELit (LString "ShapeHead")))))))
(DData Public "EvidenceFault" () ((variant "MissingEntry" (ConPos (TyCon "String") (TyCon "Int") (TyCon "EvShape"))) (variant "WrongShape" (ConPos (TyCon "String") (TyCon "Int") (TyCon "EvShape") (TyCon "EvShape"))) (variant "DuplicateOrdinal" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "EvidenceFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "MissingEntry" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "MissingEntry" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "WrongShape" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "WrongShape" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple (PCon "DuplicateOrdinal" (PVar "$der$a0")) (PCon "DuplicateOrdinal" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "EvidenceFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "MissingEntry" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MissingEntry ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "WrongShape" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrongShape ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3"))))) (arm (PCon "DuplicateOrdinal" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateOrdinal ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "evShapeOf" (TyFun (TyCon "EvVal") (TyCon "EvShape")))
(DFunDef false "evShapeOf" ((PCon "EvOne" PWild)) (EVar "ShapeOne"))
(DFunDef false "evShapeOf" ((PCon "EvMany" PWild)) (EVar "ShapeMany"))
(DFunDef false "evShapeOf" ((PCon "EvMethod" PWild PWild PWild PWild PWild)) (EVar "ShapeMethod"))
(DFunDef false "evShapeOf" ((PCon "EvLit" PWild PWild)) (EVar "ShapeLit"))
(DFunDef false "evShapeOf" ((PCon "EvHead" PWild)) (EVar "ShapeHead"))
(DTypeSig true "evidenceFaults" (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyFun (TyCon "EvTable") (TyApp (TyCon "List") (TyCon "EvidenceFault")))))
(DFunDef false "evidenceFaults" ((PVar "trees") (PVar "table")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "entriesAboveSegment") (EVar "table"))) (DoLet false false (PVar "index") (EApp (EVar "emptyIndexFor") (EVar "own"))) (DoLet false false (PVar "dups") (EApp (EApp (EApp (EVar "fillIndex") (EMethodRef "index")) (EVar "own")) (EListLit))) (DoLet false false (PVar "sites") (EMatch (EVar "trees") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "core") (PVar "mods"))) () (EBlock (DoLet false false (PVar "visit") (EApp (EVar "site") (EMethodRef "index"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EVar "foldEvidenceSites") (EVar "visit")) (EApp (EVar "snd") (EVar "m"))) (EVar "acc")))) (EApp (EApp (EApp (EVar "foldEvidenceSites") (EVar "visit")) (EVar "core")) (EListLit))) (EVar "mods"))))))) (DoExpr (EBinOp "++" (EApp (EVar "reverseL") (EVar "dups")) (EApp (EVar "reverseL") (EVar "sites"))))))
(DTypeSig false "fillIndex" (TyFun (TyCon "EvIndex") (TyFun (TyCon "EvTable") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "fillIndex" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "fillIndex" ((PVar "idx") (PCons (PAs "e" (PCon "EvEntry" (PCon "EvId" PWild (PVar "i")) PWild)) (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "claimSlot") (EVar "idx")) (EVar "e")) (EApp (EApp (EApp (EVar "fillIndex") (EVar "idx")) (EVar "rest")) (EVar "acc")) (EApp (EApp (EApp (EVar "fillIndex") (EVar "idx")) (EVar "rest")) (EBinOp "::" (EApp (EVar "DuplicateOrdinal") (EVar "i")) (EVar "acc")))))
(DTypeSig false "site" (TyFun (TyCon "EvIndex") (TyFun (TyCon "EvId") (TyFun (TyCon "EvShape") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault")))))))
(DFunDef false "site" ((PVar "idx") (PAs "ev" (PCon "EvId" (PVar "m") (PVar "i"))) (PVar "want") (PVar "acc")) (EIf (EApp (EVar "isUnminted") (EVar "ev")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "evidenceLookup") (EApp (EVar "Some") (EVar "idx"))) (ELit (LString "site"))) (EVar "ev")) (arm (PCon "Err" PWild) () (EBinOp "::" (EApp (EApp (EApp (EVar "MissingEntry") (EVar "m")) (EVar "i")) (EVar "want")) (EVar "acc"))) (arm (PCon "Ok" (PVar "v")) () (EBlock (DoLet false false (PVar "got") (EApp (EVar "evShapeOf") (EVar "v"))) (DoExpr (EIf (EBinOp "==" (EVar "got") (EVar "want")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "WrongShape") (EVar "m")) (EVar "i")) (EVar "want")) (EVar "got")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeAlias false "VisitSite" ("a") (TyFun (TyCon "EvId") (TyFun (TyCon "EvShape") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyVar "a"))))))
(DTypeSig true "foldEvidenceSites" (TyFun (TyFun (TyCon "EvId") (TyFun (TyCon "EvShape") (TyFun (TyVar "a") (TyVar "a")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldEvidenceSites" ((PVar "visit")) (EApp (EVar "foldNamedEvidenceSites") (ELam ((PVar "ev") (PVar "shape") PWild (PVar "acc")) (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "shape")) (EVar "acc")))))
(DTypeSig true "foldNamedEvidenceSites" (TyFun (TyFun (TyCon "EvId") (TyFun (TyCon "EvShape") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyVar "a"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldNamedEvidenceSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldNamedEvidenceSites" ((PVar "visit") (PCons (PVar "d") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldNamedEvidenceSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldDeclSites") (EVar "visit")) (EVar "d")) (EVar "acc"))))
(DTypeSig false "foldDeclSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyCon "Decl") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldDeclSites" ((PVar "visit") (PVar "x0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild PWild PWild (PVar "e") PWild PWild)) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))) (clause ((PRec "DInterface" ((rf "methods" (PVar "ms"))) false)) (EApp (EApp (EApp (EVar "foldIfaceMethodsSites") (EVar "visit")) (EVar "ms")) (EVar "acc"))) (clause ((PRec "DImpl" ((rf "methods" (PVar "ms"))) false)) (EApp (EApp (EApp (EVar "foldImplMethodsSites") (EVar "visit")) (EVar "ms")) (EVar "acc"))) (clause ((PCon "DProp" PWild PWild PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))) (clause ((PCon "DTest" PWild PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))) (clause ((PCon "DLetGroup" PWild (PVar "bs"))) (EApp (EApp (EApp (EVar "foldLetBindsSites") (EVar "visit")) (EVar "bs")) (EVar "acc"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "foldIfaceMethodsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldIfaceMethodsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldIfaceMethodsSites" ((PVar "visit") (PCons (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldIfaceMethodsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldClausesSites") (EVar "visit")) (EVar "clauses")) (EVar "acc"))))
(DFunDef false "foldIfaceMethodsSites" ((PVar "visit") (PCons (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldIfaceMethodsSites") (EVar "visit")) (EVar "rest")) (EVar "acc")))
(DTypeSig false "foldImplMethodsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldImplMethodsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldImplMethodsSites" ((PVar "visit") (PCons (PCon "ImplMethod" PWild PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldImplMethodsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldLetBindsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldLetBindsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldLetBindsSites" ((PVar "visit") (PCons (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldLetBindsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldClausesSites") (EVar "visit")) (EVar "clauses")) (EVar "acc"))))
(DTypeSig false "foldClausesSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldClausesSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldClausesSites" ((PVar "visit") (PCons (PCon "FunClause" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldClausesSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldExprsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldExprsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprsSites" ((PVar "visit") (PCons (PVar "e") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldExprSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyCon "Expr") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldExprSites" (PWild (PCon "ELit" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" (PWild (PCon "EVar" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EApp" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "b")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "a")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ELam" PWild (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "b")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e2")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e1")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EMatch" (PVar "e0") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldArmsSites") (EVar "visit")) (EVar "arms")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "el")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "t")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "c")) (EVar "acc")))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EBinOp" PWild (PVar "a") (PVar "b") (PCon "OpPlace" PWild (PVar "ev"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeOne")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "b")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "a")) (EVar "acc")))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EUnOp" PWild (PVar "a") (PCon "OpPlace" PWild (PVar "ev"))) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeOne")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "a")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EInfix" PWild (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "b")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "a")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EFieldAccess" (PVar "e0") PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeHead")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ETuple" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "es")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EListLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "es")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EArrayLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "es")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ERangeList" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "hi")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "lo")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "hi")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "lo")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "hi")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "lo")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ELetGroup" (PVar "bs") (PVar "e2")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e2")) (EApp (EApp (EApp (EVar "foldLetBindsSites") (EVar "visit")) (EVar "bs")) (EVar "acc"))))
(DFunDef false "foldExprSites" (PWild (PCon "ESection" (PCon "SecBare" PWild PWild)) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ESection" (PCon "SecRight" PWild (PVar "e0") PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EIndex" (PVar "e0") (PVar "i")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "i")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EHeadAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldStmtsSites") (EVar "visit")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldStmtsSites") (EVar "visit")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EStringInterp" (PVar "parts")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldInterpSites") (EVar "visit")) (EVar "parts")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldGuardArmsSites") (EVar "visit")) (EVar "arms")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ERecordCreate" PWild PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldFieldsSites") (EVar "visit")) (EVar "fs")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeHead")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "foldFieldsSites") (EVar "visit")) (EVar "fs")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EVariantUpdate" PWild PWild (PVar "e0") (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldFieldsSites") (EVar "visit")) (EVar "fs")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldKvsSites") (EVar "visit")) (EVar "kvs")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "es")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EAsPat" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprsSites") (EVar "visit")) (EVar "es")) (EVar "acc")))
(DFunDef false "foldExprSites" (PWild (PCon "EMethodRef" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" (PWild (PCon "EDictApp" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" (PWild (PCon "EVarAt" PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" (PWild (PCon "ERef" PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EMethodAt" PWild PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeMethod")) (ELit (LString ""))) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EDictAt" (PVar "name") PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeMany")) (EVar "name")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ELoc" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EDoOrigin" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e0")) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "ENumLit" PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeLit")) (ELit (LString ""))) (EVar "acc")))
(DFunDef false "foldExprSites" ((PVar "visit") (PCon "EWideLit" PWild PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "ev")) (EVar "ShapeOne")) (ELit (LString ""))) (EVar "acc")))
(DTypeSig false "foldArmsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldArmsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldArmsSites" ((PVar "visit") (PCons (PCon "Arm" PWild (PVar "gs") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldArmsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "body")) (EApp (EApp (EApp (EVar "foldGuardsSites") (EVar "visit")) (EVar "gs")) (EVar "acc")))))
(DTypeSig false "foldGuardsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldGuardsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldGuardsSites" ((PVar "visit") (PCons (PCon "GBool" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldGuardsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DFunDef false "foldGuardsSites" ((PVar "visit") (PCons (PCon "GBind" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldGuardsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldGuardArmsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldGuardArmsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldGuardArmsSites" ((PVar "visit") (PCons (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldGuardArmsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "body")) (EApp (EApp (EApp (EVar "foldGuardsSites") (EVar "visit")) (EVar "gs")) (EVar "acc")))))
(DTypeSig false "foldStmtsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldStmtsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldStmtsSites" ((PVar "visit") (PCons (PVar "s") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldStmtsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldStmtSites") (EVar "visit")) (EVar "s")) (EVar "acc"))))
(DTypeSig false "foldStmtSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyCon "DoStmt") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldStmtSites" ((PVar "visit") (PCon "DoExpr" (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc")))
(DFunDef false "foldStmtSites" ((PVar "visit") (PCon "DoBind" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc")))
(DFunDef false "foldStmtSites" ((PVar "visit") (PCon "DoLet" PWild PWild PWild (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc")))
(DFunDef false "foldStmtSites" ((PVar "visit") (PCon "DoAssign" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc")))
(DFunDef false "foldStmtSites" ((PVar "visit") (PCon "DoFieldAssign" PWild PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc")))
(DTypeSig false "foldInterpSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "InterpPart")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldInterpSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldInterpSites" ((PVar "visit") (PCons (PCon "InterpStr" PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldInterpSites") (EVar "visit")) (EVar "rest")) (EVar "acc")))
(DFunDef false "foldInterpSites" ((PVar "visit") (PCons (PCon "InterpExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldInterpSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldFieldsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldFieldsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldFieldsSites" ((PVar "visit") (PCons (PCon "FieldAssign" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldFieldsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "foldKvsSites" (TyFun (TyApp (TyCon "VisitSite") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))) (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "foldKvsSites" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "foldKvsSites" ((PVar "visit") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldKvsSites") (EVar "visit")) (EVar "rest")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "v")) (EApp (EApp (EApp (EVar "foldExprSites") (EVar "visit")) (EVar "k")) (EVar "acc")))))
