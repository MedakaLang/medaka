# META
source_lines=280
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
    Some (core, mods) => modsFaults index mods (declsFaults index core [])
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

modsFaults : EvIndex ->
  List (String, List Decl) ->
  List EvidenceFault ->
  List EvidenceFault
modsFaults _ [] acc = acc
modsFaults idx ((_, ds) :: rest) acc =
  modsFaults idx rest (declsFaults idx ds acc)

declsFaults : EvIndex -> List Decl -> List EvidenceFault -> List EvidenceFault
declsFaults _ [] acc = acc
declsFaults idx (d :: rest) acc = declsFaults idx rest (declFaults idx d acc)

-- Every `Decl` that holds an expression.
declFaults : EvIndex -> Decl -> List EvidenceFault -> List EvidenceFault
declFaults idx x0 acc = go x0
  where
    go (DFunDef _ _ _ e _ _) = exprFaults idx e acc
    go (DInterface { methods = ms }) = ifaceMethodsFaults idx ms acc
    go (DImpl { methods = ms }) = implMethodsFaults idx ms acc
    go (DProp _ _ _ e) = exprFaults idx e acc
    go (DTest _ _ e) = exprFaults idx e acc
    go (DLetGroup _ bs) = letBindsFaults idx bs acc
    go (DAttrib _ d) = go d
    go _ = acc

ifaceMethodsFaults : EvIndex ->
  List IfaceMethod ->
  List EvidenceFault ->
  List EvidenceFault
ifaceMethodsFaults _ [] acc = acc
ifaceMethodsFaults idx ((IfaceMethod _ _ (Some (MethodDefault clauses)) _) :: rest) acc =
  ifaceMethodsFaults idx rest (clausesFaults idx clauses acc)
ifaceMethodsFaults idx ((IfaceMethod _ _ None _) :: rest) acc =
  ifaceMethodsFaults idx rest acc

implMethodsFaults : EvIndex ->
  List ImplMethod ->
  List EvidenceFault ->
  List EvidenceFault
implMethodsFaults _ [] acc = acc
implMethodsFaults idx ((ImplMethod _ _ e) :: rest) acc =
  implMethodsFaults idx rest (exprFaults idx e acc)

letBindsFaults : EvIndex ->
  List LetBind ->
  List EvidenceFault ->
  List EvidenceFault
letBindsFaults _ [] acc = acc
letBindsFaults idx ((LetBind _ clauses _ _) :: rest) acc =
  letBindsFaults idx rest (clausesFaults idx clauses acc)

clausesFaults : EvIndex ->
  List FunClause ->
  List EvidenceFault ->
  List EvidenceFault
clausesFaults _ [] acc = acc
clausesFaults idx ((FunClause _ e) :: rest) acc =
  clausesFaults idx rest (exprFaults idx e acc)

exprsFaults : EvIndex -> List Expr -> List EvidenceFault -> List EvidenceFault
exprsFaults _ [] acc = acc
exprsFaults idx (e :: rest) acc = exprsFaults idx rest (exprFaults idx e acc)

-- Every constructor is listed, leaves included, so a new `Expr` node makes this
-- match non-exhaustive rather than silently unwalked.
exprFaults : EvIndex -> Expr -> List EvidenceFault -> List EvidenceFault
exprFaults _ (ELit _) acc = acc
exprFaults _ (EVar _) acc = acc
exprFaults idx (EApp a b) acc = exprFaults idx b (exprFaults idx a acc)
exprFaults idx (ELam _ b) acc = exprFaults idx b acc
exprFaults idx (ELet _ _ _ e1 e2) acc =
  exprFaults idx e2 (exprFaults idx e1 acc)
exprFaults idx (EMatch e0 arms) acc =
  armsFaults idx arms (exprFaults idx e0 acc)
exprFaults idx (EIf c t el) acc =
  exprFaults idx el (exprFaults idx t (exprFaults idx c acc))
exprFaults idx (EBinOp _ a b ev) acc =
  site idx ev ShapeOne (exprFaults idx b (exprFaults idx a acc))
exprFaults idx (EUnOp _ a ev) acc = site idx ev ShapeOne (exprFaults idx a acc)
exprFaults idx (EInfix _ a b) acc = exprFaults idx b (exprFaults idx a acc)
exprFaults idx (EFieldAccess e0 _ ev) acc =
  site idx ev ShapeHead (exprFaults idx e0 acc)
exprFaults idx (ETuple es) acc = exprsFaults idx es acc
exprFaults idx (EListLit es) acc = exprsFaults idx es acc
exprFaults idx (EArrayLit es) acc = exprsFaults idx es acc
exprFaults idx (ERangeList lo hi _) acc =
  exprFaults idx hi (exprFaults idx lo acc)
exprFaults idx (ERangeArray lo hi _) acc =
  exprFaults idx hi (exprFaults idx lo acc)
exprFaults idx (ESlice e0 lo hi _) acc =
  exprFaults idx hi (exprFaults idx lo (exprFaults idx e0 acc))
exprFaults idx (ELetGroup bs e2) acc =
  exprFaults idx e2 (letBindsFaults idx bs acc)
exprFaults _ (ESection (SecBare _)) acc = acc
exprFaults idx (ESection (SecRight _ e0)) acc = exprFaults idx e0 acc
exprFaults idx (ESection (SecLeft e0 _)) acc = exprFaults idx e0 acc
exprFaults idx (EIndex e0 i) acc = exprFaults idx i (exprFaults idx e0 acc)
exprFaults idx (EAnnot e0 _) acc = exprFaults idx e0 acc
exprFaults idx (EHeadAnnot e0 _) acc = exprFaults idx e0 acc
exprFaults idx (EBlock stmts) acc = stmtsFaults idx stmts acc
exprFaults idx (EDo _ stmts) acc = stmtsFaults idx stmts acc
exprFaults idx (EStringInterp parts) acc = interpFaults idx parts acc
exprFaults idx (EGuards arms) acc = guardArmsFaults idx arms acc
exprFaults idx (ERecordCreate _ fs) acc = fieldsFaults idx fs acc
exprFaults idx (ERecordUpdate e0 fs ev) acc =
  site idx ev ShapeHead (fieldsFaults idx fs (exprFaults idx e0 acc))
exprFaults idx (EVariantUpdate _ e0 fs) acc =
  fieldsFaults idx fs (exprFaults idx e0 acc)
exprFaults idx (EMapLit _ kvs) acc = kvsFaults idx kvs acc
exprFaults idx (ESetLit _ es) acc = exprsFaults idx es acc
exprFaults idx (EAsPat _ e0) acc = exprFaults idx e0 acc
exprFaults idx (EOrPat es) acc = exprsFaults idx es acc
exprFaults _ (EMethodRef _) acc = acc
exprFaults _ (EDictApp _) acc = acc
exprFaults _ (EVarAt _ _) acc = acc
exprFaults _ (ERef _ _) acc = acc
exprFaults idx (EMethodAt _ ev) acc = site idx ev ShapeMethod acc
exprFaults idx (EDictAt _ ev) acc = site idx ev ShapeMany acc
exprFaults idx (ELoc _ e0) acc = exprFaults idx e0 acc
exprFaults idx (EDoOrigin _ e0) acc = exprFaults idx e0 acc
exprFaults idx (ENumLit _ ev _) acc = site idx ev ShapeLit acc
exprFaults idx (EWideLit _ _ ev _) acc = site idx ev ShapeOne acc

armsFaults : EvIndex -> List Arm -> List EvidenceFault -> List EvidenceFault
armsFaults _ [] acc = acc
armsFaults idx ((Arm _ gs body) :: rest) acc =
  armsFaults idx rest (exprFaults idx body (guardsFaults idx gs acc))

guardsFaults : EvIndex -> List Guard -> List EvidenceFault -> List EvidenceFault
guardsFaults _ [] acc = acc
guardsFaults idx ((GBool e) :: rest) acc =
  guardsFaults idx rest (exprFaults idx e acc)
guardsFaults idx ((GBind _ e) :: rest) acc =
  guardsFaults idx rest (exprFaults idx e acc)

guardArmsFaults : EvIndex ->
  List GuardArm ->
  List EvidenceFault ->
  List EvidenceFault
guardArmsFaults _ [] acc = acc
guardArmsFaults idx ((GuardArm gs body) :: rest) acc =
  guardArmsFaults idx rest (exprFaults idx body (guardsFaults idx gs acc))

stmtsFaults : EvIndex -> List DoStmt -> List EvidenceFault -> List EvidenceFault
stmtsFaults _ [] acc = acc
stmtsFaults idx (s :: rest) acc = stmtsFaults idx rest (stmtFaults idx s acc)

stmtFaults : EvIndex -> DoStmt -> List EvidenceFault -> List EvidenceFault
stmtFaults idx (DoExpr e) acc = exprFaults idx e acc
stmtFaults idx (DoBind _ e) acc = exprFaults idx e acc
stmtFaults idx (DoLet _ _ _ e _) acc = exprFaults idx e acc
stmtFaults idx (DoAssign _ e) acc = exprFaults idx e acc
stmtFaults idx (DoFieldAssign _ _ e) acc = exprFaults idx e acc

interpFaults : EvIndex ->
  List InterpPart ->
  List EvidenceFault ->
  List EvidenceFault
interpFaults _ [] acc = acc
interpFaults idx ((InterpStr _) :: rest) acc = interpFaults idx rest acc
interpFaults idx ((InterpExpr e) :: rest) acc =
  interpFaults idx rest (exprFaults idx e acc)

fieldsFaults : EvIndex ->
  List FieldAssign ->
  List EvidenceFault ->
  List EvidenceFault
fieldsFaults _ [] acc = acc
fieldsFaults idx ((FieldAssign _ e) :: rest) acc =
  fieldsFaults idx rest (exprFaults idx e acc)

kvsFaults : EvIndex ->
  List (Expr, Expr) ->
  List EvidenceFault ->
  List EvidenceFault
kvsFaults _ [] acc = acc
kvsFaults idx ((k, v) :: rest) acc =
  kvsFaults idx rest (exprFaults idx v (exprFaults idx k acc))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Arm" true) (mem "Guard" true) (mem "GuardArm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "EvId" true) (mem "isUnminted" false) (mem "EvVal" true) (mem "EvEntry" true) (mem "EvTable" false))))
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
(DFunDef false "evidenceFaults" ((PVar "trees") (PVar "table")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "entriesAboveSegment") (EVar "table"))) (DoLet false false (PVar "index") (EApp (EVar "emptyIndexFor") (EVar "own"))) (DoLet false false (PVar "dups") (EApp (EApp (EApp (EVar "fillIndex") (EVar "index")) (EVar "own")) (EListLit))) (DoLet false false (PVar "sites") (EMatch (EVar "trees") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "core") (PVar "mods"))) () (EApp (EApp (EApp (EVar "modsFaults") (EVar "index")) (EVar "mods")) (EApp (EApp (EApp (EVar "declsFaults") (EVar "index")) (EVar "core")) (EListLit)))))) (DoExpr (EBinOp "++" (EApp (EVar "reverseL") (EVar "dups")) (EApp (EVar "reverseL") (EVar "sites"))))))
(DTypeSig false "fillIndex" (TyFun (TyCon "EvIndex") (TyFun (TyCon "EvTable") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "fillIndex" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "fillIndex" ((PVar "idx") (PCons (PAs "e" (PCon "EvEntry" (PCon "EvId" PWild (PVar "i")) PWild)) (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "claimSlot") (EVar "idx")) (EVar "e")) (EApp (EApp (EApp (EVar "fillIndex") (EVar "idx")) (EVar "rest")) (EVar "acc")) (EApp (EApp (EApp (EVar "fillIndex") (EVar "idx")) (EVar "rest")) (EBinOp "::" (EApp (EVar "DuplicateOrdinal") (EVar "i")) (EVar "acc")))))
(DTypeSig false "site" (TyFun (TyCon "EvIndex") (TyFun (TyCon "EvId") (TyFun (TyCon "EvShape") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault")))))))
(DFunDef false "site" ((PVar "idx") (PAs "ev" (PCon "EvId" (PVar "m") (PVar "i"))) (PVar "want") (PVar "acc")) (EIf (EApp (EVar "isUnminted") (EVar "ev")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "evidenceLookup") (EApp (EVar "Some") (EVar "idx"))) (ELit (LString "site"))) (EVar "ev")) (arm (PCon "Err" PWild) () (EBinOp "::" (EApp (EApp (EApp (EVar "MissingEntry") (EVar "m")) (EVar "i")) (EVar "want")) (EVar "acc"))) (arm (PCon "Ok" (PVar "v")) () (EBlock (DoLet false false (PVar "got") (EApp (EVar "evShapeOf") (EVar "v"))) (DoExpr (EIf (EBinOp "==" (EVar "got") (EVar "want")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "WrongShape") (EVar "m")) (EVar "i")) (EVar "want")) (EVar "got")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "modsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "modsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "modsFaults" ((PVar "idx") (PCons (PTuple PWild (PVar "ds")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "modsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "declsFaults") (EVar "idx")) (EVar "ds")) (EVar "acc"))))
(DTypeSig false "declsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "declsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declsFaults" ((PVar "idx") (PCons (PVar "d") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "declFaults") (EVar "idx")) (EVar "d")) (EVar "acc"))))
(DTypeSig false "declFaults" (TyFun (TyCon "EvIndex") (TyFun (TyCon "Decl") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "declFaults" ((PVar "idx") (PVar "x0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild PWild PWild (PVar "e") PWild PWild)) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))) (clause ((PRec "DInterface" ((rf "methods" (PVar "ms"))) false)) (EApp (EApp (EApp (EVar "ifaceMethodsFaults") (EVar "idx")) (EVar "ms")) (EVar "acc"))) (clause ((PRec "DImpl" ((rf "methods" (PVar "ms"))) false)) (EApp (EApp (EApp (EVar "implMethodsFaults") (EVar "idx")) (EVar "ms")) (EVar "acc"))) (clause ((PCon "DProp" PWild PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))) (clause ((PCon "DTest" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))) (clause ((PCon "DLetGroup" PWild (PVar "bs"))) (EApp (EApp (EApp (EVar "letBindsFaults") (EVar "idx")) (EVar "bs")) (EVar "acc"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "ifaceMethodsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "ifaceMethodsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "ifaceMethodsFaults" ((PVar "idx") (PCons (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "ifaceMethodsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "clausesFaults") (EVar "idx")) (EVar "clauses")) (EVar "acc"))))
(DFunDef false "ifaceMethodsFaults" ((PVar "idx") (PCons (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "ifaceMethodsFaults") (EVar "idx")) (EVar "rest")) (EVar "acc")))
(DTypeSig false "implMethodsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "implMethodsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "implMethodsFaults" ((PVar "idx") (PCons (PCon "ImplMethod" PWild PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "implMethodsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "letBindsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "letBindsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "letBindsFaults" ((PVar "idx") (PCons (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "letBindsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "clausesFaults") (EVar "idx")) (EVar "clauses")) (EVar "acc"))))
(DTypeSig false "clausesFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "clausesFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "clausesFaults" ((PVar "idx") (PCons (PCon "FunClause" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "clausesFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "exprsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "exprsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprsFaults" ((PVar "idx") (PCons (PVar "e") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "exprFaults" (TyFun (TyCon "EvIndex") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "exprFaults" (PWild (PCon "ELit" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" (PWild (PCon "EVar" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EApp" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "b")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "a")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ELam" PWild (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "b")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e2")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e1")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EMatch" (PVar "e0") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "armsFaults") (EVar "idx")) (EVar "arms")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "el")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "t")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "c")) (EVar "acc")))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EBinOp" PWild (PVar "a") (PVar "b") (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeOne")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "b")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "a")) (EVar "acc")))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EUnOp" PWild (PVar "a") (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeOne")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "a")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EInfix" PWild (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "b")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "a")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EFieldAccess" (PVar "e0") PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeHead")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ETuple" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "es")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EListLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "es")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EArrayLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "es")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ERangeList" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "hi")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "lo")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "hi")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "lo")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "hi")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "lo")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ELetGroup" (PVar "bs") (PVar "e2")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e2")) (EApp (EApp (EApp (EVar "letBindsFaults") (EVar "idx")) (EVar "bs")) (EVar "acc"))))
(DFunDef false "exprFaults" (PWild (PCon "ESection" (PCon "SecBare" PWild)) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ESection" (PCon "SecRight" PWild (PVar "e0"))) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EIndex" (PVar "e0") (PVar "i")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "i")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EHeadAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "idx")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "idx")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EStringInterp" (PVar "parts")) (PVar "acc")) (EApp (EApp (EApp (EVar "interpFaults") (EVar "idx")) (EVar "parts")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardArmsFaults") (EVar "idx")) (EVar "arms")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ERecordCreate" PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "fieldsFaults") (EVar "idx")) (EVar "fs")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeHead")) (EApp (EApp (EApp (EVar "fieldsFaults") (EVar "idx")) (EVar "fs")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EVariantUpdate" PWild (PVar "e0") (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "fieldsFaults") (EVar "idx")) (EVar "fs")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EVar "kvsFaults") (EVar "idx")) (EVar "kvs")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "es")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EAsPat" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "es")) (EVar "acc")))
(DFunDef false "exprFaults" (PWild (PCon "EMethodRef" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" (PWild (PCon "EDictApp" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" (PWild (PCon "EVarAt" PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" (PWild (PCon "ERef" PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EMethodAt" PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeMethod")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EDictAt" PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeMany")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ELoc" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EDoOrigin" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ENumLit" PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeLit")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EWideLit" PWild PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeOne")) (EVar "acc")))
(DTypeSig false "armsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "armsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "armsFaults" ((PVar "idx") (PCons (PCon "Arm" PWild (PVar "gs") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "armsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "body")) (EApp (EApp (EApp (EVar "guardsFaults") (EVar "idx")) (EVar "gs")) (EVar "acc")))))
(DTypeSig false "guardsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "guardsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "guardsFaults" ((PVar "idx") (PCons (PCon "GBool" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DFunDef false "guardsFaults" ((PVar "idx") (PCons (PCon "GBind" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "guardArmsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "guardArmsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "guardArmsFaults" ((PVar "idx") (PCons (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardArmsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "body")) (EApp (EApp (EApp (EVar "guardsFaults") (EVar "idx")) (EVar "gs")) (EVar "acc")))))
(DTypeSig false "stmtsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "stmtsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "stmtsFaults" ((PVar "idx") (PCons (PVar "s") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "stmtFaults") (EVar "idx")) (EVar "s")) (EVar "acc"))))
(DTypeSig false "stmtFaults" (TyFun (TyCon "EvIndex") (TyFun (TyCon "DoStmt") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "stmtFaults" ((PVar "idx") (PCon "DoExpr" (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc")))
(DFunDef false "stmtFaults" ((PVar "idx") (PCon "DoBind" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc")))
(DFunDef false "stmtFaults" ((PVar "idx") (PCon "DoLet" PWild PWild PWild (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc")))
(DFunDef false "stmtFaults" ((PVar "idx") (PCon "DoAssign" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc")))
(DFunDef false "stmtFaults" ((PVar "idx") (PCon "DoFieldAssign" PWild PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc")))
(DTypeSig false "interpFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "InterpPart")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "interpFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "interpFaults" ((PVar "idx") (PCons (PCon "InterpStr" PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "interpFaults") (EVar "idx")) (EVar "rest")) (EVar "acc")))
(DFunDef false "interpFaults" ((PVar "idx") (PCons (PCon "InterpExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "interpFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "fieldsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "fieldsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "fieldsFaults" ((PVar "idx") (PCons (PCon "FieldAssign" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "fieldsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "kvsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "kvsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "kvsFaults" ((PVar "idx") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "kvsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "v")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "k")) (EVar "acc")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Arm" true) (mem "Guard" true) (mem "GuardArm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "EvId" true) (mem "isUnminted" false) (mem "EvVal" true) (mem "EvEntry" true) (mem "EvTable" false))))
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
(DFunDef false "evidenceFaults" ((PVar "trees") (PVar "table")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "entriesAboveSegment") (EVar "table"))) (DoLet false false (PVar "index") (EApp (EVar "emptyIndexFor") (EVar "own"))) (DoLet false false (PVar "dups") (EApp (EApp (EApp (EVar "fillIndex") (EMethodRef "index")) (EVar "own")) (EListLit))) (DoLet false false (PVar "sites") (EMatch (EVar "trees") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "core") (PVar "mods"))) () (EApp (EApp (EApp (EVar "modsFaults") (EMethodRef "index")) (EVar "mods")) (EApp (EApp (EApp (EVar "declsFaults") (EMethodRef "index")) (EVar "core")) (EListLit)))))) (DoExpr (EBinOp "++" (EApp (EVar "reverseL") (EVar "dups")) (EApp (EVar "reverseL") (EVar "sites"))))))
(DTypeSig false "fillIndex" (TyFun (TyCon "EvIndex") (TyFun (TyCon "EvTable") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "fillIndex" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "fillIndex" ((PVar "idx") (PCons (PAs "e" (PCon "EvEntry" (PCon "EvId" PWild (PVar "i")) PWild)) (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "claimSlot") (EVar "idx")) (EVar "e")) (EApp (EApp (EApp (EVar "fillIndex") (EVar "idx")) (EVar "rest")) (EVar "acc")) (EApp (EApp (EApp (EVar "fillIndex") (EVar "idx")) (EVar "rest")) (EBinOp "::" (EApp (EVar "DuplicateOrdinal") (EVar "i")) (EVar "acc")))))
(DTypeSig false "site" (TyFun (TyCon "EvIndex") (TyFun (TyCon "EvId") (TyFun (TyCon "EvShape") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault")))))))
(DFunDef false "site" ((PVar "idx") (PAs "ev" (PCon "EvId" (PVar "m") (PVar "i"))) (PVar "want") (PVar "acc")) (EIf (EApp (EVar "isUnminted") (EVar "ev")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "evidenceLookup") (EApp (EVar "Some") (EVar "idx"))) (ELit (LString "site"))) (EVar "ev")) (arm (PCon "Err" PWild) () (EBinOp "::" (EApp (EApp (EApp (EVar "MissingEntry") (EVar "m")) (EVar "i")) (EVar "want")) (EVar "acc"))) (arm (PCon "Ok" (PVar "v")) () (EBlock (DoLet false false (PVar "got") (EApp (EVar "evShapeOf") (EVar "v"))) (DoExpr (EIf (EBinOp "==" (EVar "got") (EVar "want")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "WrongShape") (EVar "m")) (EVar "i")) (EVar "want")) (EVar "got")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "modsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "modsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "modsFaults" ((PVar "idx") (PCons (PTuple PWild (PVar "ds")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "modsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "declsFaults") (EVar "idx")) (EVar "ds")) (EVar "acc"))))
(DTypeSig false "declsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "declsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declsFaults" ((PVar "idx") (PCons (PVar "d") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "declFaults") (EVar "idx")) (EVar "d")) (EVar "acc"))))
(DTypeSig false "declFaults" (TyFun (TyCon "EvIndex") (TyFun (TyCon "Decl") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "declFaults" ((PVar "idx") (PVar "x0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild PWild PWild (PVar "e") PWild PWild)) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))) (clause ((PRec "DInterface" ((rf "methods" (PVar "ms"))) false)) (EApp (EApp (EApp (EVar "ifaceMethodsFaults") (EVar "idx")) (EVar "ms")) (EVar "acc"))) (clause ((PRec "DImpl" ((rf "methods" (PVar "ms"))) false)) (EApp (EApp (EApp (EVar "implMethodsFaults") (EVar "idx")) (EVar "ms")) (EVar "acc"))) (clause ((PCon "DProp" PWild PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))) (clause ((PCon "DTest" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))) (clause ((PCon "DLetGroup" PWild (PVar "bs"))) (EApp (EApp (EApp (EVar "letBindsFaults") (EVar "idx")) (EVar "bs")) (EVar "acc"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "ifaceMethodsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "ifaceMethodsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "ifaceMethodsFaults" ((PVar "idx") (PCons (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "ifaceMethodsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "clausesFaults") (EVar "idx")) (EVar "clauses")) (EVar "acc"))))
(DFunDef false "ifaceMethodsFaults" ((PVar "idx") (PCons (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "ifaceMethodsFaults") (EVar "idx")) (EVar "rest")) (EVar "acc")))
(DTypeSig false "implMethodsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "implMethodsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "implMethodsFaults" ((PVar "idx") (PCons (PCon "ImplMethod" PWild PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "implMethodsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "letBindsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "letBindsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "letBindsFaults" ((PVar "idx") (PCons (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "letBindsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "clausesFaults") (EVar "idx")) (EVar "clauses")) (EVar "acc"))))
(DTypeSig false "clausesFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "clausesFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "clausesFaults" ((PVar "idx") (PCons (PCon "FunClause" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "clausesFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "exprsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "exprsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprsFaults" ((PVar "idx") (PCons (PVar "e") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "exprFaults" (TyFun (TyCon "EvIndex") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "exprFaults" (PWild (PCon "ELit" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" (PWild (PCon "EVar" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EApp" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "b")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "a")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ELam" PWild (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "b")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e2")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e1")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EMatch" (PVar "e0") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "armsFaults") (EVar "idx")) (EVar "arms")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "el")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "t")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "c")) (EVar "acc")))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EBinOp" PWild (PVar "a") (PVar "b") (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeOne")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "b")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "a")) (EVar "acc")))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EUnOp" PWild (PVar "a") (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeOne")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "a")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EInfix" PWild (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "b")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "a")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EFieldAccess" (PVar "e0") PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeHead")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ETuple" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "es")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EListLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "es")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EArrayLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "es")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ERangeList" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "hi")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "lo")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "hi")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "lo")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "hi")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "lo")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ELetGroup" (PVar "bs") (PVar "e2")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e2")) (EApp (EApp (EApp (EVar "letBindsFaults") (EVar "idx")) (EVar "bs")) (EVar "acc"))))
(DFunDef false "exprFaults" (PWild (PCon "ESection" (PCon "SecBare" PWild)) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ESection" (PCon "SecRight" PWild (PVar "e0"))) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ESection" (PCon "SecLeft" (PVar "e0") PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EIndex" (PVar "e0") (PVar "i")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "i")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EHeadAnnot" (PVar "e0") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "idx")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "idx")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EStringInterp" (PVar "parts")) (PVar "acc")) (EApp (EApp (EApp (EVar "interpFaults") (EVar "idx")) (EVar "parts")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardArmsFaults") (EVar "idx")) (EVar "arms")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ERecordCreate" PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "fieldsFaults") (EVar "idx")) (EVar "fs")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeHead")) (EApp (EApp (EApp (EVar "fieldsFaults") (EVar "idx")) (EVar "fs")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EVariantUpdate" PWild (PVar "e0") (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "fieldsFaults") (EVar "idx")) (EVar "fs")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc"))))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EVar "kvsFaults") (EVar "idx")) (EVar "kvs")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "es")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EAsPat" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprsFaults") (EVar "idx")) (EVar "es")) (EVar "acc")))
(DFunDef false "exprFaults" (PWild (PCon "EMethodRef" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" (PWild (PCon "EDictApp" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" (PWild (PCon "EVarAt" PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" (PWild (PCon "ERef" PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EMethodAt" PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeMethod")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EDictAt" PWild (PVar "ev")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeMany")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ELoc" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EDoOrigin" PWild (PVar "e0")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e0")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "ENumLit" PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeLit")) (EVar "acc")))
(DFunDef false "exprFaults" ((PVar "idx") (PCon "EWideLit" PWild PWild (PVar "ev") PWild) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "site") (EVar "idx")) (EVar "ev")) (EVar "ShapeOne")) (EVar "acc")))
(DTypeSig false "armsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "armsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "armsFaults" ((PVar "idx") (PCons (PCon "Arm" PWild (PVar "gs") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "armsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "body")) (EApp (EApp (EApp (EVar "guardsFaults") (EVar "idx")) (EVar "gs")) (EVar "acc")))))
(DTypeSig false "guardsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "guardsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "guardsFaults" ((PVar "idx") (PCons (PCon "GBool" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DFunDef false "guardsFaults" ((PVar "idx") (PCons (PCon "GBind" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "guardArmsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "guardArmsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "guardArmsFaults" ((PVar "idx") (PCons (PCon "GuardArm" (PVar "gs") (PVar "body")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardArmsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "body")) (EApp (EApp (EApp (EVar "guardsFaults") (EVar "idx")) (EVar "gs")) (EVar "acc")))))
(DTypeSig false "stmtsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "stmtsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "stmtsFaults" ((PVar "idx") (PCons (PVar "s") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "stmtsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "stmtFaults") (EVar "idx")) (EVar "s")) (EVar "acc"))))
(DTypeSig false "stmtFaults" (TyFun (TyCon "EvIndex") (TyFun (TyCon "DoStmt") (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "stmtFaults" ((PVar "idx") (PCon "DoExpr" (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc")))
(DFunDef false "stmtFaults" ((PVar "idx") (PCon "DoBind" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc")))
(DFunDef false "stmtFaults" ((PVar "idx") (PCon "DoLet" PWild PWild PWild (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc")))
(DFunDef false "stmtFaults" ((PVar "idx") (PCon "DoAssign" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc")))
(DFunDef false "stmtFaults" ((PVar "idx") (PCon "DoFieldAssign" PWild PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc")))
(DTypeSig false "interpFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "InterpPart")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "interpFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "interpFaults" ((PVar "idx") (PCons (PCon "InterpStr" PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "interpFaults") (EVar "idx")) (EVar "rest")) (EVar "acc")))
(DFunDef false "interpFaults" ((PVar "idx") (PCons (PCon "InterpExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "interpFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "fieldsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "fieldsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "fieldsFaults" ((PVar "idx") (PCons (PCon "FieldAssign" PWild (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "fieldsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "e")) (EVar "acc"))))
(DTypeSig false "kvsFaults" (TyFun (TyCon "EvIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "EvidenceFault")) (TyApp (TyCon "List") (TyCon "EvidenceFault"))))))
(DFunDef false "kvsFaults" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "kvsFaults" ((PVar "idx") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "kvsFaults") (EVar "idx")) (EVar "rest")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "v")) (EApp (EApp (EApp (EVar "exprFaults") (EVar "idx")) (EVar "k")) (EVar "acc")))))
