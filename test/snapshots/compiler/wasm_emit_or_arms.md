# META
source_lines=94
stages=DESUGAR,MARK
# SOURCE
-- Arms of a decision that an or-pattern's alternatives share: each such body is
-- emitted once, in a block its alternatives branch to.

import backend.wasm_demand.{Env, envBindPat}
import ir.core_walk.{guardBinders, patBinders}
import ir.match_decision.{sharedArms}
import frontend.ast.{Pat(..)}
import ir.core_ir.{CArm(..), CExpr(..), CGuard(..), CTree(..)}
import support.ordmap.{OrdMap, omHasKey, omSize}
import support.util.{joinWith, reverseL}
import backend.wasm_emit_lines.{gname, indent}

-- [tree] in the blocks of the arms [shared], the first arm's innermost, and each arm's
-- body after the `end` of its block.  [leave] ends the tree and each body, so none
-- falls into the next.  The blocks open side by side: nesting the text of one in the
-- next would copy the tree once for each arm.
export
withOrBodies : List String ->
  (OrArm -> List String) ->
  List String ->
  List OrArm ->
  List String
withOrBodies _ _ tree [] = tree
withOrBodies leave bodyOf tree shared =
  flatMap orBlockOpen (reverseL shared)
    ++ indent (tree ++ leave)
    ++ flatMap (a => orBlockClose a ++ bodyOf a ++ leave) shared

-- An arm whose body several leaves share (`sharedArms`): its index, its block's
-- label, the variables a candidate's leaf carries out of the block, in order,
-- and the arm's pattern, guards and body.  The variables leave the block as its
-- results rather than as locals set inside it, because a non-nullable local
-- set inside a block is unset again after the block's `end`.
public export data OrArm = OrArm {
  oaIndex : Int,
  oaLabel : String,
  oaVars : List String,
  oaPat : Pat,
  oaGuards : List CGuard,
  oaBody : CExpr,
}

-- The arms of [arms] whose body is emitted once behind a block, in arm order, their
-- blocks named under [prefix].
export
orArms : String -> List CArm -> CTree -> List OrArm
orArms prefix arms tree =
  let owners = sharedArms arms tree
  if omSize owners == 0 then [] else orArmsFrom prefix owners 0 arms

orArmsFrom : String -> OrdMap Unit -> Int -> List CArm -> List OrArm
orArmsFrom prefix owners i0 arms = go i0 arms
  where
    go _ [] = []
    go i ((CArm pat guards body) :: rest)
      | omHasKey (intToString i) owners =
        let a = OrArm {
          oaIndex = i,
          oaLabel = "\{prefix}_\{intToString i}",
          oaVars = patBinders pat ++ flatMap guardBinders guards,
          oaPat = pat,
          oaGuards = guards,
          oaBody = body,
        }
        a :: go (i + 1) rest
    go i (_ :: rest) = go (i + 1) rest

orBlockOpen : OrArm -> List String
orBlockOpen a = match a.oaVars
  [] => ["block " ++ a.oaLabel]
  vars =>
    let results = joinWith " " (map (_ => "(ref eq)") vars)
    ["block \{a.oaLabel} (result \{results})"]

-- The block's `end`, then its results back into the arm's variables.
orBlockClose : OrArm -> List String
orBlockClose a =
  "end" :: map (x => "local.set $" ++ gname x) (reverseL a.oaVars)

-- A shared arm's leaf, its variables bound: carry them out of the shared block.
export
orBlockExit : OrArm -> List String
orBlockExit a =
  map (x => "local.get $" ++ gname x) a.oaVars ++ ["br " ++ a.oaLabel]

-- The scope a shared body sees: [env] with the variables the arm's pattern and
-- guards bind.
export
orBodyEnv : Env -> OrArm -> Env
orBodyEnv env a = fold guardBindEnv (envBindPat a.oaPat env) a.oaGuards

guardBindEnv : Env -> CGuard -> Env
guardBindEnv env (CGBind p _) = envBindPat p env
guardBindEnv env (CGBool _) = env
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "envBindPat" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "guardBinders" false) (mem "patBinders" false))))
(DUse false (UseGroup ("ir" "match_decision") ((mem "sharedArms" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CTree" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false) (mem "indent" false))))
(DTypeSig true "withOrBodies" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "OrArm") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "OrArm")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "withOrBodies" (PWild PWild (PVar "tree") (PList)) (EVar "tree"))
(DFunDef false "withOrBodies" ((PVar "leave") (PVar "bodyOf") (PVar "tree") (PVar "shared")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "orBlockOpen")) (EApp (EVar "reverseL") (EVar "shared"))) (EApp (EVar "indent") (EBinOp "++" (EVar "tree") (EVar "leave")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EApp (EVar "orBlockClose") (EVar "a")) (EApp (EVar "bodyOf") (EVar "a"))) (EVar "leave")))) (EVar "shared"))))
(DData Public "OrArm" () ((variant "OrArm" (ConNamed (field "oaIndex" (TyCon "Int")) (field "oaLabel" (TyCon "String")) (field "oaVars" (TyApp (TyCon "List") (TyCon "String"))) (field "oaPat" (TyCon "Pat")) (field "oaGuards" (TyApp (TyCon "List") (TyCon "CGuard"))) (field "oaBody" (TyCon "CExpr"))))) ())
(DTypeSig true "orArms" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "OrArm"))))))
(DFunDef false "orArms" ((PVar "prefix") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "sharedArms") (EVar "arms")) (EVar "tree"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "owners")) (ELit (LInt 0))) (EListLit) (EApp (EApp (EApp (EApp (EVar "orArmsFrom") (EVar "prefix")) (EVar "owners")) (ELit (LInt 0))) (EVar "arms"))))))
(DTypeSig false "orArmsFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "List") (TyCon "OrArm")))))))
(DFunDef false "orArmsFrom" ((PVar "prefix") (PVar "owners") (PVar "i0") (PVar "arms")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "owners")) (EBlock (DoLet false false (PVar "a") (ERecordCreate "OrArm" ((fa "oaIndex" (EVar "i")) (fa "oaLabel" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (fa "oaVars" (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EVar "flatMap") (EVar "guardBinders")) (EVar "guards")))) (fa "oaPat" (EVar "pat")) (fa "oaGuards" (EVar "guards")) (fa "oaBody" (EVar "body"))))) (DoExpr (EBinOp "::" (EVar "a") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "i") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "arms"))))
(DTypeSig false "orBlockOpen" (TyFun (TyCon "OrArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "orBlockOpen" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "oaVars") (arm (PList) () (EListLit (EBinOp "++" (ELit (LString "block ")) (EFieldAccess (EVar "a") "oaLabel")))) (arm (PVar "vars") () (EBlock (DoLet false false (PVar "results") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (ELam (PWild) (ELit (LString "(ref eq)")))) (EVar "vars")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "block ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "oaLabel"))) (ELit (LString " (result "))) (EApp (EVar "$core.display") (EVar "results"))) (ELit (LString ")")))))))))
(DTypeSig false "orBlockClose" (TyFun (TyCon "OrArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "orBlockClose" ((PVar "a")) (EBinOp "::" (ELit (LString "end")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x"))))) (EApp (EVar "reverseL") (EFieldAccess (EVar "a") "oaVars")))))
(DTypeSig true "orBlockExit" (TyFun (TyCon "OrArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "orBlockExit" ((PVar "a")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "x"))))) (EFieldAccess (EVar "a") "oaVars")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EFieldAccess (EVar "a") "oaLabel")))))
(DTypeSig true "orBodyEnv" (TyFun (TyCon "Env") (TyFun (TyCon "OrArm") (TyCon "Env"))))
(DFunDef false "orBodyEnv" ((PVar "env") (PVar "a")) (EApp (EApp (EApp (EVar "fold") (EVar "guardBindEnv")) (EApp (EApp (EVar "envBindPat") (EFieldAccess (EVar "a") "oaPat")) (EVar "env"))) (EFieldAccess (EVar "a") "oaGuards")))
(DTypeSig false "guardBindEnv" (TyFun (TyCon "Env") (TyFun (TyCon "CGuard") (TyCon "Env"))))
(DFunDef false "guardBindEnv" ((PVar "env") (PCon "CGBind" (PVar "p") PWild)) (EApp (EApp (EVar "envBindPat") (EVar "p")) (EVar "env")))
(DFunDef false "guardBindEnv" ((PVar "env") (PCon "CGBool" PWild)) (EVar "env"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "envBindPat" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "guardBinders" false) (mem "patBinders" false))))
(DUse false (UseGroup ("ir" "match_decision") ((mem "sharedArms" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CTree" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false) (mem "indent" false))))
(DTypeSig true "withOrBodies" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "OrArm") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "OrArm")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "withOrBodies" (PWild PWild (PVar "tree") (PList)) (EVar "tree"))
(DFunDef false "withOrBodies" ((PVar "leave") (PVar "bodyOf") (PVar "tree") (PVar "shared")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "orBlockOpen")) (EApp (EVar "reverseL") (EVar "shared"))) (EApp (EVar "indent") (EBinOp "++" (EVar "tree") (EVar "leave")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EApp (EVar "orBlockClose") (EVar "a")) (EApp (EVar "bodyOf") (EVar "a"))) (EVar "leave")))) (EVar "shared"))))
(DData Public "OrArm" () ((variant "OrArm" (ConNamed (field "oaIndex" (TyCon "Int")) (field "oaLabel" (TyCon "String")) (field "oaVars" (TyApp (TyCon "List") (TyCon "String"))) (field "oaPat" (TyCon "Pat")) (field "oaGuards" (TyApp (TyCon "List") (TyCon "CGuard"))) (field "oaBody" (TyCon "CExpr"))))) ())
(DTypeSig true "orArms" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "OrArm"))))))
(DFunDef false "orArms" ((PVar "prefix") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "sharedArms") (EVar "arms")) (EVar "tree"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "owners")) (ELit (LInt 0))) (EListLit) (EApp (EApp (EApp (EApp (EVar "orArmsFrom") (EVar "prefix")) (EVar "owners")) (ELit (LInt 0))) (EVar "arms"))))))
(DTypeSig false "orArmsFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "List") (TyCon "OrArm")))))))
(DFunDef false "orArmsFrom" ((PVar "prefix") (PVar "owners") (PVar "i0") (PVar "arms")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "owners")) (EBlock (DoLet false false (PVar "a") (ERecordCreate "OrArm" ((fa "oaIndex" (EVar "i")) (fa "oaLabel" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (fa "oaVars" (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EDictApp "flatMap") (EVar "guardBinders")) (EVar "guards")))) (fa "oaPat" (EVar "pat")) (fa "oaGuards" (EVar "guards")) (fa "oaBody" (EVar "body"))))) (DoExpr (EBinOp "::" (EVar "a") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "i") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "arms"))))
(DTypeSig false "orBlockOpen" (TyFun (TyCon "OrArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "orBlockOpen" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "oaVars") (arm (PList) () (EListLit (EBinOp "++" (ELit (LString "block ")) (EFieldAccess (EVar "a") "oaLabel")))) (arm (PVar "vars") () (EBlock (DoLet false false (PVar "results") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit (LString "(ref eq)")))) (EVar "vars")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "block ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "oaLabel"))) (ELit (LString " (result "))) (EApp (EVar "$core.display") (EVar "results"))) (ELit (LString ")")))))))))
(DTypeSig false "orBlockClose" (TyFun (TyCon "OrArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "orBlockClose" ((PVar "a")) (EBinOp "::" (ELit (LString "end")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x"))))) (EApp (EVar "reverseL") (EFieldAccess (EVar "a") "oaVars")))))
(DTypeSig true "orBlockExit" (TyFun (TyCon "OrArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "orBlockExit" ((PVar "a")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "x"))))) (EFieldAccess (EVar "a") "oaVars")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EFieldAccess (EVar "a") "oaLabel")))))
(DTypeSig true "orBodyEnv" (TyFun (TyCon "Env") (TyFun (TyCon "OrArm") (TyCon "Env"))))
(DFunDef false "orBodyEnv" ((PVar "env") (PVar "a")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "guardBindEnv")) (EApp (EApp (EVar "envBindPat") (EFieldAccess (EVar "a") "oaPat")) (EVar "env"))) (EFieldAccess (EVar "a") "oaGuards")))
(DTypeSig false "guardBindEnv" (TyFun (TyCon "Env") (TyFun (TyCon "CGuard") (TyCon "Env"))))
(DFunDef false "guardBindEnv" ((PVar "env") (PCon "CGBind" (PVar "p") PWild)) (EApp (EApp (EVar "envBindPat") (EVar "p")) (EVar "env")))
(DFunDef false "guardBindEnv" ((PVar "env") (PCon "CGBool" PWild)) (EVar "env"))
