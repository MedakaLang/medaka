# META
source_lines=154
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Pat(..), noBinderId}
import ir.core_ir.{
  CBind(..),
  CClause(..),
  CExpr(..),
  CProgram,
  CStmt(..),
  leadingDictParams,
}
import ir.core_opt_held.{assigns}
import ir.core_walk.{
  bindPats, foldExpr, freeNames, mapBodies, patBinders, rewriteExpr
}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omLookup}
-- Core IR rewrite of a function a block binds into a local function group.
--
-- `let f x y = e` in a block, `let rec` or not, reaches Core as a recursive `let`
-- of `x => y => e`, one lambda a parameter.  A `where` function is a `CLetGroup`
-- of one clause that takes every parameter, and the passes on local functions
-- (`core_opt_local_functions`, `core_opt_static_args`, `core_opt_lift`) read only
-- that.  Here the first becomes the second, so the two spellings of one function
-- compile alike.
--
-- A lambda directly under another gives its parameters to the function while the
-- function takes fewer than some use passes it, or while a use names it without
-- applying it.  Building a closure runs nothing, so no one can tell the two
-- apart.  A function whose every use stops short of the inner lambda keeps it: a
-- closure is cheaper to call than a partial application.
--
-- A lambda with a parameter that can miss is left alone, since a missed lambda
-- parameter and a missed clause are reported at different places, and so is a
-- `let` that no statement follows.
--
-- A non-recursive `let` of a lambda is taken when the lambda is read more than
-- once and applied: `core_opt_simplify` puts one read once at its read.
--
-- Each group holds the statements after it, and the passes on groups read a
-- group's body once a group, so a block that binds more than `maxNamed` lambdas
-- is left alone, and so is every `let … in` of a definition that binds more than
-- that many with one: each holds the next in its body, directly or as a step of a
-- `do`.

-- The most lambdas a block, or a definition's `let … in`s, may bind for the pass
-- to name them.
maxNamed : Int
maxNamed = 64

-- How a name is used in a body: the reads of it, those that apply it, and the
-- most arguments one of them passes.
data Uses = Uses { reads : Int, applied : Int, most : Int }

-- [prog] with each such function a group.  [canMiss] tells a pattern that a value
-- of its type may fail to match.
export
nameLocalLambdas : (Pat -> Bool) -> CProgram -> CProgram
nameLocalLambdas canMiss = mapBodies (_ body =>
  let inLets = foldExpr (n e => if letsLambda e then n + 1 else n) 0 body
  if inLets > 0
    || foldExpr (found e => found || blockLetsLambda e) False body then
    let uses = foldExpr noteUses omEmpty body
    rewriteExpr (nameLambda canMiss (inLets <= maxNamed) uses) body
  else
    body)

letsLambda : CExpr -> Bool
letsLambda (CLet _ (PVar _ _ _) (CLam _ _) _) = True
letsLambda _ = False

blockLetsLambda : CExpr -> Bool
blockLetsLambda (CBlock stmts) = any isLambdaLet stmts
blockLetsLambda _ = False

isLambdaLet : CStmt -> Bool
isLambdaLet (CSLet _ (PVar _ _ _) (CLam _ _)) = True
isLambdaLet _ = False

noteUses : OrdMap Uses -> CExpr -> OrdMap Uses
noteUses acc e = match e
  CVar x _ => note x (u => { u | reads = u.reads + 1 })
  CDict x _ => note x (u => { u | reads = u.reads + 1 })
  CApp (CVar x _ | CDict x _) args _ => note x (u => { u |
    applied = u.applied + 1,
    most = max u.most (length args),
  })
  _ => acc
  where
    note x change =
      omInsert
        x
        (change
          (optionOr Uses { reads = 0, applied = 0, most = 0 } (omLookup x acc)))
        acc

-- [e] with the functions it binds named, those of a `let … in` only when
-- [namesLets].
nameLambda : (Pat -> Bool) -> Bool -> OrdMap Uses -> CExpr -> CExpr
nameLambda canMiss namesLets uses e = match e
  CLet isRec pat rhs body if namesLets =>
    optionOr e (map (b => CLetGroup [b] body) (functionOf isRec pat rhs))
  CBlock stmts if namesBlock stmts => CBlock (nameStmts stmts)
  _ => e
  where
    nameStmts stmts = match stmts
      (s@(CSLet isRec pat rhs)) :: rest@(_ :: _) =>
        let rest2 = nameStmts rest
        match functionOf isRec pat rhs
          Some b => [CSExpr (CLetGroup [b] (blockOf rest2))]
          None => s :: rest2
      s :: rest => s :: nameStmts rest
      [] => []
    -- The function a `let` binds, when it is one this pass takes.
    functionOf isRec (PVar name site _) (lam@(CLam pats body)) =
      let used =
        optionOr Uses { reads = 0, applied = 0, most = 0 } (omLookup name uses)
      let wanted = if used.reads > used.applied then None else Some used.most
      let (params, inner) = takeParams wanted pats body
      if length pats > leadingDictParams pats
        && not (any canMiss params)
        && (isRec
          || used.reads > 1
            && used.applied > 0
            && not (elem name (freeNames [] lam))) then
        Some (CBind name [CClause params inner] site noBinderId)
      else
        None
    functionOf _ _ _ = None

namesBlock : List CStmt -> Bool
namesBlock stmts =
  let lambdas = count isLambdaLet stmts
  lambdas > 0 && lambdas <= maxNamed && not (any assigns stmts)

blockOf : List CStmt -> CExpr
blockOf [CSExpr e] = e
blockOf stmts = CBlock stmts

-- [pats] with the parameters of the lambdas directly under them that a use
-- passing [wanted] arguments reaches, every one for `None`, and the body left.  A
-- parameter that rebinds an earlier one ends them.
takeParams : Option Int -> List Pat -> CExpr -> (List Pat, CExpr)
takeParams wanted pats body = match body
  CLam more inner if short
    && not (any (rebinds (bindPats pats omEmpty)) more) =>
    -- Bound: one step per directly nested lambda literal.
    -- lint-disable-next-line rule-accumulator-append
    takeParams wanted (pats ++ more) inner
  _ => (pats, body)
  where
    short = match wanted
      Some n => length pats - leadingDictParams pats < n
      None => True

rebinds : OrdMap Unit -> Pat -> Bool
rebinds bound pat = any (x => omHasKey x bound) (patBinders pat)
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "noBinderId" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" false) (mem "CStmt" true) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_opt_held") ((mem "assigns" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "mapBodies" false) (mem "patBinders" false) (mem "rewriteExpr" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DTypeSig false "maxNamed" (TyCon "Int"))
(DFunDef false "maxNamed" () (ELit (LInt 64)))
(DData Private "Uses" () ((variant "Uses" (ConNamed (field "reads" (TyCon "Int")) (field "applied" (TyCon "Int")) (field "most" (TyCon "Int"))))) ())
(DTypeSig true "nameLocalLambdas" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "nameLocalLambdas" ((PVar "canMiss")) (EApp (EVar "mapBodies") (ELam (PWild (PVar "body")) (EBlock (DoLet false false (PVar "inLets") (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "e")) (EIf (EApp (EVar "letsLambda") (EVar "e")) (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n")))) (ELit (LInt 0))) (EVar "body"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">" (EVar "inLets") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "found") (PVar "e")) (EBinOp "||" (EVar "found") (EApp (EVar "blockLetsLambda") (EVar "e"))))) (EVar "False")) (EVar "body"))) (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EApp (EVar "foldExpr") (EVar "noteUses")) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EApp (EApp (EVar "rewriteExpr") (EApp (EApp (EApp (EVar "nameLambda") (EVar "canMiss")) (EBinOp "<=" (EVar "inLets") (EVar "maxNamed"))) (EVar "uses"))) (EVar "body")))) (EVar "body")))))))
(DTypeSig false "letsLambda" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "letsLambda" ((PCon "CLet" PWild (PCon "PVar" PWild PWild PWild) (PCon "CLam" PWild PWild) PWild)) (EVar "True"))
(DFunDef false "letsLambda" (PWild) (EVar "False"))
(DTypeSig false "blockLetsLambda" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "blockLetsLambda" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EVar "isLambdaLet")) (EVar "stmts")))
(DFunDef false "blockLetsLambda" (PWild) (EVar "False"))
(DTypeSig false "isLambdaLet" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "isLambdaLet" ((PCon "CSLet" PWild (PCon "PVar" PWild PWild PWild) (PCon "CLam" PWild PWild))) (EVar "True"))
(DFunDef false "isLambdaLet" (PWild) (EVar "False"))
(DTypeSig false "noteUses" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Uses")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Uses")))))
(DFunDef false "noteUses" ((PVar "acc") (PVar "e")) (ELetGroup ((lgb "note" (clause ((PVar "x") (PVar "change")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "change") (EApp (EApp (EVar "optionOr") (ERecordCreate "Uses" ((fa "reads" (ELit (LInt 0))) (fa "applied" (ELit (LInt 0))) (fa "most" (ELit (LInt 0)))))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "acc"))))) (EVar "acc"))))) (EMatch (EVar "e") (arm (PCon "CVar" (PVar "x") PWild) () (EApp (EApp (EVar "note") (EVar "x")) (ELam ((PVar "u")) (ERecordUpdate (EVar "u") ((fa "reads" (EBinOp "+" (EFieldAccess (EVar "u") "reads") (ELit (LInt 1))))))))) (arm (PCon "CDict" (PVar "x") PWild) () (EApp (EApp (EVar "note") (EVar "x")) (ELam ((PVar "u")) (ERecordUpdate (EVar "u") ((fa "reads" (EBinOp "+" (EFieldAccess (EVar "u") "reads") (ELit (LInt 1))))))))) (arm (PCon "CApp" (POr (PCon "CVar" (PVar "x") PWild) (PCon "CDict" (PVar "x") PWild)) (PVar "args") PWild) () (EApp (EApp (EVar "note") (EVar "x")) (ELam ((PVar "u")) (ERecordUpdate (EVar "u") ((fa "applied" (EBinOp "+" (EFieldAccess (EVar "u") "applied") (ELit (LInt 1)))) (fa "most" (EApp (EApp (EVar "max") (EFieldAccess (EVar "u") "most")) (EApp (EVar "length") (EVar "args"))))))))) (arm PWild () (EVar "acc")))))
(DTypeSig false "nameLambda" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Uses")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "nameLambda" ((PVar "canMiss") (PVar "namesLets") (PVar "uses") (PVar "e")) (ELetGroup ((lgb "nameStmts" (clause ((PVar "stmts")) (EMatch (EVar "stmts") (arm (PCons (PAs "s" (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "rhs"))) (PAs "rest" (PCons PWild PWild))) () (EBlock (DoLet false false (PVar "rest2") (EApp (EVar "nameStmts") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "functionOf") (EVar "isRec")) (EVar "pat")) (EVar "rhs")) (arm (PCon "Some" (PVar "b")) () (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EVar "CLetGroup") (EListLit (EVar "b"))) (EApp (EVar "blockOf") (EVar "rest2")))))) (arm (PCon "None") () (EBinOp "::" (EVar "s") (EVar "rest2"))))))) (arm (PCons (PVar "s") (PVar "rest")) () (EBinOp "::" (EVar "s") (EApp (EVar "nameStmts") (EVar "rest")))) (arm (PList) () (EListLit))))) (lgb "functionOf" (clause ((PVar "isRec") (PCon "PVar" (PVar "name") (PVar "site") PWild) (PAs "lam" (PCon "CLam" (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EVar "optionOr") (ERecordCreate "Uses" ((fa "reads" (ELit (LInt 0))) (fa "applied" (ELit (LInt 0))) (fa "most" (ELit (LInt 0)))))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "uses")))) (DoLet false false (PVar "wanted") (EIf (EBinOp ">" (EFieldAccess (EVar "used") "reads") (EFieldAccess (EVar "used") "applied")) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "used") "most")))) (DoLet false false (PTuple (PVar "params") (PVar "inner")) (EApp (EApp (EApp (EVar "takeParams") (EVar "wanted")) (EVar "pats")) (EVar "body"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "length") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "canMiss")) (EVar "params")))) (EBinOp "||" (EVar "isRec") (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "used") "reads") (ELit (LInt 1))) (EBinOp ">" (EFieldAccess (EVar "used") "applied") (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "name")) (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "lam"))))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EVar "params")) (EVar "inner")))) (EVar "site")) (EVar "noBinderId"))) (EVar "None"))))) (clause (PWild PWild PWild) (EVar "None")))) (EMatch (EVar "e") (arm (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body")) ((GBool (EVar "namesLets"))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EVar "CLetGroup") (EListLit (EVar "b"))) (EVar "body")))) (EApp (EApp (EApp (EVar "functionOf") (EVar "isRec")) (EVar "pat")) (EVar "rhs"))))) (arm (PCon "CBlock" (PVar "stmts")) ((GBool (EApp (EVar "namesBlock") (EVar "stmts")))) (EApp (EVar "CBlock") (EApp (EVar "nameStmts") (EVar "stmts")))) (arm PWild () (EVar "e")))))
(DTypeSig false "namesBlock" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool")))
(DFunDef false "namesBlock" ((PVar "stmts")) (EBlock (DoLet false false (PVar "lambdas") (EApp (EApp (EVar "count") (EVar "isLambdaLet")) (EVar "stmts"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "lambdas") (ELit (LInt 0))) (EBinOp "<=" (EVar "lambdas") (EVar "maxNamed"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "assigns")) (EVar "stmts")))))))
(DTypeSig false "blockOf" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr")))
(DFunDef false "blockOf" ((PList (PCon "CSExpr" (PVar "e")))) (EVar "e"))
(DFunDef false "blockOf" ((PVar "stmts")) (EApp (EVar "CBlock") (EVar "stmts")))
(DTypeSig false "takeParams" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "takeParams" ((PVar "wanted") (PVar "pats") (PVar "body")) (ELetGroup ((lgb "short" (clause () (EMatch (EVar "wanted") (arm (PCon "Some" (PVar "n")) () (EBinOp "<" (EBinOp "-" (EApp (EVar "length") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))) (EVar "n"))) (arm (PCon "None") () (EVar "True")))))) (EMatch (EVar "body") (arm (PCon "CLam" (PVar "more") (PVar "inner")) ((GBool (EBinOp "&&" (EVar "short") (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "rebinds") (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty")))) (EVar "more")))))) (EApp (EApp (EApp (EVar "takeParams") (EVar "wanted")) (EBinOp "++" (EVar "pats") (EVar "more"))) (EVar "inner"))) (arm PWild () (ETuple (EVar "pats") (EVar "body"))))))
(DTypeSig false "rebinds" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "rebinds" ((PVar "bound") (PVar "pat")) (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound")))) (EApp (EVar "patBinders") (EVar "pat"))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "noBinderId" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" false) (mem "CStmt" true) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_opt_held") ((mem "assigns" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "mapBodies" false) (mem "patBinders" false) (mem "rewriteExpr" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DTypeSig false "maxNamed" (TyCon "Int"))
(DFunDef false "maxNamed" () (ELit (LInt 64)))
(DData Private "Uses" () ((variant "Uses" (ConNamed (field "reads" (TyCon "Int")) (field "applied" (TyCon "Int")) (field "most" (TyCon "Int"))))) ())
(DTypeSig true "nameLocalLambdas" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "nameLocalLambdas" ((PVar "canMiss")) (EApp (EVar "mapBodies") (ELam (PWild (PVar "body")) (EBlock (DoLet false false (PVar "inLets") (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "e")) (EIf (EApp (EVar "letsLambda") (EVar "e")) (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n")))) (ELit (LInt 0))) (EVar "body"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">" (EVar "inLets") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "found") (PVar "e")) (EBinOp "||" (EVar "found") (EApp (EVar "blockLetsLambda") (EVar "e"))))) (EVar "False")) (EVar "body"))) (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EApp (EVar "foldExpr") (EVar "noteUses")) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EApp (EApp (EVar "rewriteExpr") (EApp (EApp (EApp (EVar "nameLambda") (EVar "canMiss")) (EBinOp "<=" (EVar "inLets") (EVar "maxNamed"))) (EVar "uses"))) (EVar "body")))) (EVar "body")))))))
(DTypeSig false "letsLambda" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "letsLambda" ((PCon "CLet" PWild (PCon "PVar" PWild PWild PWild) (PCon "CLam" PWild PWild) PWild)) (EVar "True"))
(DFunDef false "letsLambda" (PWild) (EVar "False"))
(DTypeSig false "blockLetsLambda" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "blockLetsLambda" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EVar "isLambdaLet")) (EVar "stmts")))
(DFunDef false "blockLetsLambda" (PWild) (EVar "False"))
(DTypeSig false "isLambdaLet" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "isLambdaLet" ((PCon "CSLet" PWild (PCon "PVar" PWild PWild PWild) (PCon "CLam" PWild PWild))) (EVar "True"))
(DFunDef false "isLambdaLet" (PWild) (EVar "False"))
(DTypeSig false "noteUses" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Uses")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Uses")))))
(DFunDef false "noteUses" ((PVar "acc") (PVar "e")) (ELetGroup ((lgb "note" (clause ((PVar "x") (PVar "change")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "change") (EApp (EApp (EVar "optionOr") (ERecordCreate "Uses" ((fa "reads" (ELit (LInt 0))) (fa "applied" (ELit (LInt 0))) (fa "most" (ELit (LInt 0)))))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "acc"))))) (EVar "acc"))))) (EMatch (EVar "e") (arm (PCon "CVar" (PVar "x") PWild) () (EApp (EApp (EVar "note") (EVar "x")) (ELam ((PVar "u")) (ERecordUpdate (EVar "u") ((fa "reads" (EBinOp "+" (EFieldAccess (EVar "u") "reads") (ELit (LInt 1))))))))) (arm (PCon "CDict" (PVar "x") PWild) () (EApp (EApp (EVar "note") (EVar "x")) (ELam ((PVar "u")) (ERecordUpdate (EVar "u") ((fa "reads" (EBinOp "+" (EFieldAccess (EVar "u") "reads") (ELit (LInt 1))))))))) (arm (PCon "CApp" (POr (PCon "CVar" (PVar "x") PWild) (PCon "CDict" (PVar "x") PWild)) (PVar "args") PWild) () (EApp (EApp (EVar "note") (EVar "x")) (ELam ((PVar "u")) (ERecordUpdate (EVar "u") ((fa "applied" (EBinOp "+" (EFieldAccess (EVar "u") "applied") (ELit (LInt 1)))) (fa "most" (EApp (EApp (EMethodRef "max") (EFieldAccess (EVar "u") "most")) (EApp (EMethodRef "length") (EVar "args"))))))))) (arm PWild () (EVar "acc")))))
(DTypeSig false "nameLambda" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Uses")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "nameLambda" ((PVar "canMiss") (PVar "namesLets") (PVar "uses") (PVar "e")) (ELetGroup ((lgb "nameStmts" (clause ((PVar "stmts")) (EMatch (EVar "stmts") (arm (PCons (PAs "s" (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "rhs"))) (PAs "rest" (PCons PWild PWild))) () (EBlock (DoLet false false (PVar "rest2") (EApp (EVar "nameStmts") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "functionOf") (EVar "isRec")) (EVar "pat")) (EVar "rhs")) (arm (PCon "Some" (PVar "b")) () (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EVar "CLetGroup") (EListLit (EVar "b"))) (EApp (EVar "blockOf") (EVar "rest2")))))) (arm (PCon "None") () (EBinOp "::" (EVar "s") (EVar "rest2"))))))) (arm (PCons (PVar "s") (PVar "rest")) () (EBinOp "::" (EVar "s") (EApp (EVar "nameStmts") (EVar "rest")))) (arm (PList) () (EListLit))))) (lgb "functionOf" (clause ((PVar "isRec") (PCon "PVar" (PVar "name") (PVar "site") PWild) (PAs "lam" (PCon "CLam" (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EVar "optionOr") (ERecordCreate "Uses" ((fa "reads" (ELit (LInt 0))) (fa "applied" (ELit (LInt 0))) (fa "most" (ELit (LInt 0)))))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "uses")))) (DoLet false false (PVar "wanted") (EIf (EBinOp ">" (EFieldAccess (EVar "used") "reads") (EFieldAccess (EVar "used") "applied")) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "used") "most")))) (DoLet false false (PTuple (PVar "params") (PVar "inner")) (EApp (EApp (EApp (EVar "takeParams") (EVar "wanted")) (EVar "pats")) (EVar "body"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EMethodRef "length") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "canMiss")) (EVar "params")))) (EBinOp "||" (EVar "isRec") (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "used") "reads") (ELit (LInt 1))) (EBinOp ">" (EFieldAccess (EVar "used") "applied") (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "name")) (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "lam"))))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EVar "params")) (EVar "inner")))) (EVar "site")) (EVar "noBinderId"))) (EVar "None"))))) (clause (PWild PWild PWild) (EVar "None")))) (EMatch (EVar "e") (arm (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body")) ((GBool (EVar "namesLets"))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EVar "CLetGroup") (EListLit (EVar "b"))) (EVar "body")))) (EApp (EApp (EApp (EVar "functionOf") (EVar "isRec")) (EVar "pat")) (EVar "rhs"))))) (arm (PCon "CBlock" (PVar "stmts")) ((GBool (EApp (EVar "namesBlock") (EVar "stmts")))) (EApp (EVar "CBlock") (EApp (EVar "nameStmts") (EVar "stmts")))) (arm PWild () (EVar "e")))))
(DTypeSig false "namesBlock" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool")))
(DFunDef false "namesBlock" ((PVar "stmts")) (EBlock (DoLet false false (PVar "lambdas") (EApp (EApp (EDictApp "count") (EVar "isLambdaLet")) (EVar "stmts"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "lambdas") (ELit (LInt 0))) (EBinOp "<=" (EVar "lambdas") (EVar "maxNamed"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "assigns")) (EVar "stmts")))))))
(DTypeSig false "blockOf" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "CExpr")))
(DFunDef false "blockOf" ((PList (PCon "CSExpr" (PVar "e")))) (EVar "e"))
(DFunDef false "blockOf" ((PVar "stmts")) (EApp (EVar "CBlock") (EVar "stmts")))
(DTypeSig false "takeParams" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "takeParams" ((PVar "wanted") (PVar "pats") (PVar "body")) (ELetGroup ((lgb "short" (clause () (EMatch (EVar "wanted") (arm (PCon "Some" (PVar "n")) () (EBinOp "<" (EBinOp "-" (EApp (EMethodRef "length") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))) (EVar "n"))) (arm (PCon "None") () (EVar "True")))))) (EMatch (EVar "body") (arm (PCon "CLam" (PVar "more") (PVar "inner")) ((GBool (EBinOp "&&" (EVar "short") (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "rebinds") (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty")))) (EVar "more")))))) (EApp (EApp (EApp (EVar "takeParams") (EVar "wanted")) (EBinOp "++" (EVar "pats") (EVar "more"))) (EVar "inner"))) (arm PWild () (ETuple (EVar "pats") (EVar "body"))))))
(DTypeSig false "rebinds" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "rebinds" ((PVar "bound") (PVar "pat")) (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound")))) (EApp (EVar "patBinders") (EVar "pat"))))
