# META
source_lines=139
stages=DESUGAR,MARK
# SOURCE
-- The join block an arm shared by several leaves of a decision tree is emitted in
-- once: which leaves share it, and the phis that carry their bindings.

import backend.emit_support.{nthArm}
import backend.llvm_emit_state.{gapU, Emit, OrJoin(..)}
import backend.llvm_emit_text.{freshLocal, freshReg, emit}
import backend.llvm_emit_types.{LTy(..)}
import frontend.ast.{Pat}
import ir.core_ir.{CExpr, CArm(..), CGuard}
import ir.core_walk.{guardBinders, patBinders}
import support.ordmap.{OrdMap, omInsert, omLookup, omHasKey}
import support.util.{joinWith}

-- Arm [i]'s pattern, guards and body, and the arm whose join block its leaves
-- branch to when its body is shared.  A `CArmAlt`'s body is its owner's.
export
leafArm : Emit ->
  List CArm ->
  Int ->
  Option (Pat, List CGuard, CExpr, Option Int)
leafArm e arms i = match nthArm arms i
  Some (CArm pat guards body) => Some (pat, guards, body, sharedOwner e i)
  Some (CArmAlt pat guards owner) => match nthArm arms owner
    Some (CArm _ _ body) => Some (pat, guards, body, Some owner)
    _ => None
  None => None

sharedOwner : Emit -> Int -> Option Int
sharedOwner e i = do
  sc <- !e.orScope
  if omHasKey (intToString i) sc.osOwners then Some i else None

-- A shared arm's leaf: [env2] is the tree's [env] with the candidate's
-- variables bound.  Branch to the owner's join block through a fresh edge block.
-- The edge's operands follow the owner's variable order, looked up by name: an
-- alternative may bind the same names in another order (`L x y | R y x`), and
-- the join's phis take operand k as the owner's k-th variable.
export
orJoinEdge : Emit ->
  OrdMap (String, LTy) ->
  OrdMap (String, LTy) ->
  List CArm ->
  Int ->
  CExpr ->
  Unit
orJoinEdge e env env2 arms owner body = match !e.orScope
  Some sc =>
    let names = orOwnerVars arms owner
    let bound = map (orBound e env2) names
    let edge = "oredge" ++ intToString (freshLocal e)
    emit e ("  br label %" ++ edge)
    emit e (edge ++ ":")
    let (joins, label) =
      addOrEdge e sc.osJoins owner names bound env body (edge, map fst bound)
    let sc2 = { sc | osJoins = joins }
    e.orScope := Some sc2
    emit e ("  br label %" ++ label)
  None => gapU e "or-pattern candidate leaf outside its decision tree"

orBound : Emit -> OrdMap (String, LTy) -> String -> (String, LTy)
orBound e env x = match omLookup x env
  Some b => b
  None =>
    gapU e "or-pattern candidate leaves `\{x}` unbound"
    ("0", LTUnknown)

-- The variables arm [owner]'s pattern and guards bind, in binding order.
orOwnerVars : List CArm -> Int -> List String
orOwnerVars arms owner = match nthArm arms owner
  Some (CArm pat guards _) => patBinders pat ++ flatMap guardBinders guards
  _ => []

-- [joins] with the edge added to [owner]'s block, opening the block on its first
-- edge, and the block's label.
addOrEdge : Emit ->
  List OrJoin ->
  Int ->
  List String ->
  List (String, LTy) ->
  OrdMap (String, LTy) ->
  CExpr ->
  (String, List String) ->
  (List OrJoin, String)
addOrEdge e js0 owner names bound env body edge = go js0
  where
    go [] =
      let label = "orjoin" ++ intToString (freshLocal e)
      let j = OrJoin {
        ojOwner = owner,
        ojLabel = label,
        ojNames = names,
        ojTys = map snd bound,
        ojEnv = env,
        ojBody = body,
        ojEdges = [edge],
      }
      ([j], label)
    go (j :: rest)
      | j.ojOwner == owner =
        ({ j | ojEdges = edge :: j.ojEdges } :: rest, j.ojLabel)
      | otherwise =
        let (rest2, label) = go rest
        (j :: rest2, label)

export
orPhis : Emit ->
  List (String, List String) ->
  Int ->
  List (String, LTy) ->
  OrdMap (String, LTy) ->
  OrdMap (String, LTy)
orPhis e edges k0 xs0 env0 = go k0 xs0 env0
  where
    go _ [] env = env
    go k ((name, ty) :: rest) env =
      let r = freshReg e
      let incoming =
        joinWith
          ", "
          (map (ed => "[ \{orOperand e k (snd ed)}, %\{fst ed} ]") edges)
      emit e "  \{r} = phi i64 \{incoming}"
      go (k + 1) rest (omInsert name (r, ty) env)

-- Edge operands are built one per owner variable, so k is always in range; an
-- out-of-range k reports a gap rather than emitting a bogus phi operand.
orOperand : Emit -> Int -> List String -> String
orOperand _ 0 (w :: _) = w
orOperand e k (_ :: ws) = orOperand e (k - 1) ws
orOperand e _ [] =
  gapU e "or-pattern join edge has fewer operands than variables"
  "0"

-- store an arm's already-emitted value into `slot` and join at `endL`.
export
emitArmWord : Emit -> (String, LTy) -> String -> String -> Ref LTy -> Unit
emitArmWord e (bv, bty) slot endL rty =
  rty := bty
  emit e "  store i64 \{bv}, ptr \{slot}"
  emit e ("  br label %" ++ endL)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "nthArm" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapU" false) (mem "Emit" false) (mem "OrJoin" true))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "CArm" true) (mem "CGuard" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "guardBinders" false) (mem "patBinders" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DTypeSig true "leafArm" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "leafArm" ((PVar "e") (PVar "arms") (PVar "i")) (EMatch (EApp (EApp (EVar "nthArm") (EVar "arms")) (EVar "i")) (arm (PCon "Some" (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) () (EApp (EVar "Some") (ETuple (EVar "pat") (EVar "guards") (EVar "body") (EApp (EApp (EVar "sharedOwner") (EVar "e")) (EVar "i"))))) (arm (PCon "Some" (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) () (EMatch (EApp (EApp (EVar "nthArm") (EVar "arms")) (EVar "owner")) (arm (PCon "Some" (PCon "CArm" PWild PWild (PVar "body"))) () (EApp (EVar "Some") (ETuple (EVar "pat") (EVar "guards") (EVar "body") (EApp (EVar "Some") (EVar "owner"))))) (arm PWild () (EVar "None")))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "sharedOwner" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "sharedOwner" ((PVar "e") (PVar "i")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EFieldAccess (EVar "e") "orScope"))) (ELam ((PVar "sc")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "sc") "osOwners")) (EApp (EVar "Some") (EVar "i")) (EVar "None")))))
(DTypeSig true "orJoinEdge" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Unit"))))))))
(DFunDef false "orJoinEdge" ((PVar "e") (PVar "env") (PVar "env2") (PVar "arms") (PVar "owner") (PVar "body")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "orScope")) (arm (PCon "Some" (PVar "sc")) () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "orOwnerVars") (EVar "arms")) (EVar "owner"))) (DoLet false false (PVar "bound") (EApp (EApp (EVar "map") (EApp (EApp (EVar "orBound") (EVar "e")) (EVar "env2"))) (EVar "names"))) (DoLet false false (PVar "edge") (EBinOp "++" (ELit (LString "oredge")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "edge")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "edge") (ELit (LString ":"))))) (DoLet false false (PTuple (PVar "joins") (PVar "label")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addOrEdge") (EVar "e")) (EFieldAccess (EVar "sc") "osJoins")) (EVar "owner")) (EVar "names")) (EVar "bound")) (EVar "env")) (EVar "body")) (ETuple (EVar "edge") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bound"))))) (DoLet false false (PVar "sc2") (ERecordUpdate (EVar "sc") ((fa "osJoins" (EVar "joins"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "orScope")) (EApp (EVar "Some") (EVar "sc2")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "label")))))) (arm (PCon "None") () (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "or-pattern candidate leaf outside its decision tree"))))))
(DTypeSig false "orBound" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "orBound" ((PVar "e") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PVar "b")) () (EVar "b")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "or-pattern candidate leaves `")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` unbound"))))) (DoExpr (ETuple (ELit (LString "0")) (EVar "LTUnknown")))))))
(DTypeSig false "orOwnerVars" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "orOwnerVars" ((PVar "arms") (PVar "owner")) (EMatch (EApp (EApp (EVar "nthArm") (EVar "arms")) (EVar "owner")) (arm (PCon "Some" (PCon "CArm" (PVar "pat") (PVar "guards") PWild)) () (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EVar "flatMap") (EVar "guardBinders")) (EVar "guards")))) (arm PWild () (EListLit))))
(DTypeSig false "addOrEdge" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "OrJoin")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "OrJoin")) (TyCon "String")))))))))))
(DFunDef false "addOrEdge" ((PVar "e") (PVar "js0") (PVar "owner") (PVar "names") (PVar "bound") (PVar "env") (PVar "body") (PVar "edge")) (ELetGroup ((lgb "go" (clause ((PList)) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (ELit (LString "orjoin")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "j") (ERecordCreate "OrJoin" ((fa "ojOwner" (EVar "owner")) (fa "ojLabel" (EVar "label")) (fa "ojNames" (EVar "names")) (fa "ojTys" (EApp (EApp (EVar "map") (EVar "snd")) (EVar "bound"))) (fa "ojEnv" (EVar "env")) (fa "ojBody" (EVar "body")) (fa "ojEdges" (EListLit (EVar "edge")))))) (DoExpr (ETuple (EListLit (EVar "j")) (EVar "label"))))) (clause ((PCons (PVar "j") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "j") "ojOwner") (EVar "owner")) (ETuple (EBinOp "::" (ERecordUpdate (EVar "j") ((fa "ojEdges" (EBinOp "::" (EVar "edge") (EFieldAccess (EVar "j") "ojEdges"))))) (EVar "rest")) (EFieldAccess (EVar "j") "ojLabel")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "label")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "j") (EVar "rest2")) (EVar "label")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "js0"))))
(DTypeSig true "orPhis" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "orPhis" ((PVar "e") (PVar "edges") (PVar "k0") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "env")) (EVar "env")) (clause ((PVar "k") (PCons (PTuple (PVar "name") (PVar "ty")) (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "incoming") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "ed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[ ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "orOperand") (EVar "e")) (EVar "k")) (EApp (EVar "snd") (EVar "ed"))))) (ELit (LString ", %"))) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "ed")))) (ELit (LString " ]"))))) (EVar "edges")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = phi i64 "))) (EApp (EVar "$core.display") (EVar "incoming"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "r") (EVar "ty"))) (EVar "env")))))))) (EApp (EApp (EApp (EVar "go") (EVar "k0")) (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "orOperand" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "orOperand" (PWild (PLit (LInt 0)) (PCons (PVar "w") PWild)) (EVar "w"))
(DFunDef false "orOperand" ((PVar "e") (PVar "k") (PCons PWild (PVar "ws"))) (EApp (EApp (EApp (EVar "orOperand") (EVar "e")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "ws")))
(DFunDef false "orOperand" ((PVar "e") PWild (PList)) (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "or-pattern join edge has fewer operands than variables")))) (DoExpr (ELit (LString "0")))))
(DTypeSig true "emitArmWord" (TyFun (TyCon "Emit") (TyFun (TyTuple (TyCon "String") (TyCon "LTy")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit")))))))
(DFunDef false "emitArmWord" ((PVar "e") (PTuple (PVar "bv") (PVar "bty")) (PVar "slot") (PVar "endL") (PVar "rty")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "rty")) (EVar "bty"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "bv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "nthArm" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapU" false) (mem "Emit" false) (mem "OrJoin" true))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "CArm" true) (mem "CGuard" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "guardBinders" false) (mem "patBinders" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DTypeSig true "leafArm" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "leafArm" ((PVar "e") (PVar "arms") (PVar "i")) (EMatch (EApp (EApp (EVar "nthArm") (EVar "arms")) (EVar "i")) (arm (PCon "Some" (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) () (EApp (EVar "Some") (ETuple (EVar "pat") (EVar "guards") (EVar "body") (EApp (EApp (EVar "sharedOwner") (EVar "e")) (EVar "i"))))) (arm (PCon "Some" (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) () (EMatch (EApp (EApp (EVar "nthArm") (EVar "arms")) (EVar "owner")) (arm (PCon "Some" (PCon "CArm" PWild PWild (PVar "body"))) () (EApp (EVar "Some") (ETuple (EVar "pat") (EVar "guards") (EVar "body") (EApp (EVar "Some") (EVar "owner"))))) (arm PWild () (EVar "None")))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "sharedOwner" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "sharedOwner" ((PVar "e") (PVar "i")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EFieldAccess (EVar "e") "orScope"))) (ELam ((PVar "sc")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "sc") "osOwners")) (EApp (EVar "Some") (EVar "i")) (EVar "None")))))
(DTypeSig true "orJoinEdge" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Unit"))))))))
(DFunDef false "orJoinEdge" ((PVar "e") (PVar "env") (PVar "env2") (PVar "arms") (PVar "owner") (PVar "body")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "orScope")) (arm (PCon "Some" (PVar "sc")) () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "orOwnerVars") (EVar "arms")) (EVar "owner"))) (DoLet false false (PVar "bound") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "orBound") (EVar "e")) (EVar "env2"))) (EVar "names"))) (DoLet false false (PVar "edge") (EBinOp "++" (ELit (LString "oredge")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "edge")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "edge") (ELit (LString ":"))))) (DoLet false false (PTuple (PVar "joins") (PVar "label")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addOrEdge") (EVar "e")) (EFieldAccess (EVar "sc") "osJoins")) (EVar "owner")) (EVar "names")) (EVar "bound")) (EVar "env")) (EVar "body")) (ETuple (EVar "edge") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bound"))))) (DoLet false false (PVar "sc2") (ERecordUpdate (EVar "sc") ((fa "osJoins" (EVar "joins"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "orScope")) (EApp (EVar "Some") (EVar "sc2")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "label")))))) (arm (PCon "None") () (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "or-pattern candidate leaf outside its decision tree"))))))
(DTypeSig false "orBound" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "orBound" ((PVar "e") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PVar "b")) () (EVar "b")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "or-pattern candidate leaves `")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` unbound"))))) (DoExpr (ETuple (ELit (LString "0")) (EVar "LTUnknown")))))))
(DTypeSig false "orOwnerVars" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "orOwnerVars" ((PVar "arms") (PVar "owner")) (EMatch (EApp (EApp (EVar "nthArm") (EVar "arms")) (EVar "owner")) (arm (PCon "Some" (PCon "CArm" (PVar "pat") (PVar "guards") PWild)) () (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EDictApp "flatMap") (EVar "guardBinders")) (EVar "guards")))) (arm PWild () (EListLit))))
(DTypeSig false "addOrEdge" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "OrJoin")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "OrJoin")) (TyCon "String")))))))))))
(DFunDef false "addOrEdge" ((PVar "e") (PVar "js0") (PVar "owner") (PVar "names") (PVar "bound") (PVar "env") (PVar "body") (PVar "edge")) (ELetGroup ((lgb "go" (clause ((PList)) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (ELit (LString "orjoin")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "j") (ERecordCreate "OrJoin" ((fa "ojOwner" (EVar "owner")) (fa "ojLabel" (EVar "label")) (fa "ojNames" (EVar "names")) (fa "ojTys" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "bound"))) (fa "ojEnv" (EVar "env")) (fa "ojBody" (EVar "body")) (fa "ojEdges" (EListLit (EVar "edge")))))) (DoExpr (ETuple (EListLit (EVar "j")) (EVar "label"))))) (clause ((PCons (PVar "j") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "j") "ojOwner") (EVar "owner")) (ETuple (EBinOp "::" (ERecordUpdate (EVar "j") ((fa "ojEdges" (EBinOp "::" (EVar "edge") (EFieldAccess (EVar "j") "ojEdges"))))) (EVar "rest")) (EFieldAccess (EVar "j") "ojLabel")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "label")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "j") (EVar "rest2")) (EVar "label")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "js0"))))
(DTypeSig true "orPhis" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "orPhis" ((PVar "e") (PVar "edges") (PVar "k0") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "env")) (EVar "env")) (clause ((PVar "k") (PCons (PTuple (PVar "name") (PVar "ty")) (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "incoming") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[ ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "orOperand") (EVar "e")) (EVar "k")) (EApp (EVar "snd") (EVar "ed"))))) (ELit (LString ", %"))) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "ed")))) (ELit (LString " ]"))))) (EVar "edges")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = phi i64 "))) (EApp (EVar "$core.display") (EVar "incoming"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "r") (EVar "ty"))) (EVar "env")))))))) (EApp (EApp (EApp (EVar "go") (EVar "k0")) (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "orOperand" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "orOperand" (PWild (PLit (LInt 0)) (PCons (PVar "w") PWild)) (EVar "w"))
(DFunDef false "orOperand" ((PVar "e") (PVar "k") (PCons PWild (PVar "ws"))) (EApp (EApp (EApp (EVar "orOperand") (EVar "e")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "ws")))
(DFunDef false "orOperand" ((PVar "e") PWild (PList)) (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "or-pattern join edge has fewer operands than variables")))) (DoExpr (ELit (LString "0")))))
(DTypeSig true "emitArmWord" (TyFun (TyCon "Emit") (TyFun (TyTuple (TyCon "String") (TyCon "LTy")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit")))))))
(DFunDef false "emitArmWord" ((PVar "e") (PTuple (PVar "bv") (PVar "bty")) (PVar "slot") (PVar "endL") (PVar "rty")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "rty")) (EVar "bty"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "bv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL"))))))
