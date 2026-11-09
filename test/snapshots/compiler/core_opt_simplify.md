# META
source_lines=250
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Addr(..), BinderId, Lit(..), Pat(..)}
import ir.core_ir.{CExpr(..), CProgram, CStmt(..), litRuntimeType}
import ir.core_walk.{
  foldExpr,
  patBinders,
  rewriteExpr,
  rewriteExprScoped,
  rewriteProgram,
}
import list.{zipWith}
import support.ordmap.{OrdMap, omEmpty, omHasKey}
import support.util.{reverseL}
import types.runtime_types.{BinderRow(..), BinderTypeTable, binderRowIn}
-- Core IR simplification: the local rewrites GHC's simplifier makes that move,
-- duplicate and drop no evaluation of anything but an atom.
--
-- - a non-recursive `let` of one variable to an atom is substituted into its
--   continuation and dropped, as GHC's simplifier does for a trivial
--   right-hand side;
-- - a comparison of two `Int` literals folds to a `Bool` literal;
-- - an `if` on a `Bool` literal, or on the lowered constructor `True`/`False`, becomes the branch it takes;
-- - a non-recursive `let` of a tuple of variables and wildcards to a tuple
--   becomes one `let` per component, as GHC's case-of-known-constructor does.
--
-- The rules run to a fixpoint, bounded at `maxRounds` rounds.  Arithmetic is not
-- folded: a fixed-width wrap and an `Int` overflow are obligations of the
-- engine, not of this pass.

-- How many rounds the rules get; each round is one bottom-up rewrite.
maxRounds : Int
maxRounds = 4

-- [prog] simplified.  [table] is the binder table of the program's facts
-- (`pfBinders`); with none, no literal is substituted.
export
simplifyProgram : Option BinderTypeTable -> CProgram -> CProgram
simplifyProgram table prog = settleProgram table maxRounds prog

settleProgram : Option BinderTypeTable -> Int -> CProgram -> CProgram
settleProgram table rounds prog =
  if rounds <= 0 then
    prog
  else
    let fires = Ref 0
    let out = rewriteProgram (step table fires) prog
    if !fires == 0 then out else settleProgram table (rounds - 1) out

-- [e] simplified, for a pass that instantiates a body and wants it settled.
export
simplifyExpr : Option BinderTypeTable -> CExpr -> CExpr
simplifyExpr table e = settleExpr table maxRounds e

settleExpr : Option BinderTypeTable -> Int -> CExpr -> CExpr
settleExpr table rounds e =
  if rounds <= 0 then
    e
  else
    let fires = Ref 0
    let out = rewriteExpr (step table fires) e
    if !fires == 0 then out else settleExpr table (rounds - 1) out

-- [x] after counting one rule firing in [fires].
fired : Ref Int -> a -> a
fired fires x =
  fires := !fires + 1
  x

-- One rule at the root of [e].
step : Option BinderTypeTable -> Ref Int -> CExpr -> CExpr
step _ fires (CIf cond yes no)
  | (Some taken) <- knownBool cond = fired fires (if taken then yes else no)
step _ fires (e@(CBinPrim op (CLit (LInt a)) (CLit (LInt b)) "Int" _)) =
  optionOr
    e
    (map (answer => fired fires (CLit (LBool answer))) (compareInts op a b))
step table fires (e@(CLet False (PVar y _ bid) rhs body)) = optionOr e (do
  atom <- atomFor table bid rhs
  body2 <- substitute y atom body
  Some (fired fires body2))
step _ fires (e@(CLet False (PTuple pats) rhs body)) =
  optionOr
    e
    (map
      (stmts => fired fires (CBlock (stmts ++ [CSExpr body])))
      (splitTuple pats rhs body))
step table fires (CBlock stmts) = CBlock (stepStmts table fires stmts)
step _ _ e = e

-- The Bool a condition is known to be: a literal, or the lowered constructor
-- `True`/`False`, which a local binder cannot spell, so `AGlobal` is the scope
-- guard.
knownBool : CExpr -> Option Bool
knownBool (CLit (LBool b)) = Some b
knownBool (CVar "True" AGlobal) = Some True
knownBool (CVar "False" AGlobal) = Some False
knownBool _ = None

-- The comparison operators `CBinPrim` carries (`llvm_emit.intPred`).
compareInts : String -> Int -> Int -> Option Bool
compareInts "==" a b = Some (a == b)
compareInts "/=" a b = Some (a /= b)
compareInts "<" a b = Some (a < b)
compareInts "<=" a b = Some (a <= b)
compareInts ">" a b = Some (a > b)
compareInts ">=" a b = Some (a >= b)
compareInts _ _ _ = None

-- The statements of a block with the `let` rules applied to each statement and
-- the statements after it.
stepStmts : Option BinderTypeTable -> Ref Int -> List CStmt -> List CStmt
stepStmts table fires = go
  where
    go [] = []
    go (s :: rest) = match stmtRule table fires s rest
      Some stmts => go stmts
      None => s :: go rest

-- The statements [s] and [rest] become, when a `let` rule applies to [s].  A
-- `let` that is the last statement is left: it has no continuation to simplify.
stmtRule : Option BinderTypeTable ->
  Ref Int ->
  CStmt ->
  List CStmt ->
  Option (List CStmt)
stmtRule table fires (CSLet False (PVar y _ bid) rhs) (rest@(_ :: _)) = do
  atom <- atomFor table bid rhs
  (CBlock rest2) <- substitute y atom (CBlock rest)
  Some (fired fires rest2)
stmtRule _ fires (CSLet False (PTuple pats) rhs) rest =
  map (stmts => fired fires (stmts ++ rest)) (splitTuple pats rhs (CBlock rest))
stmtRule _ _ _ _ = None

-- ── atom substitution ──────────────────────────────────────────────────────

-- The atom a `let` of [rhs] to the binder [bid] may substitute.  A variable
-- always may.  A literal may when the binder's row states the runtime type the
-- literal has: an integer literal is written the same at every numeric type, so
-- the binder `let k = 3` can hold a `Float`, `U8` or `Int`, and replacing its
-- reads by `3` would give them another representation.  A string or a float is
-- not substituted, since each read would carry its own copy.
atomFor : Option BinderTypeTable -> BinderId -> CExpr -> Option CExpr
atomFor _ _ (rhs@(CVar _ _)) = Some rhs
atomFor table bid (rhs@(CLit l)) =
  if sharedLit l && statesType table bid l then Some rhs else None
atomFor _ _ _ = None

sharedLit : Lit -> Bool
sharedLit (LString _) = False
sharedLit (LFloat _) = False
sharedLit _ = True

statesType : Option BinderTypeTable -> BinderId -> Lit -> Bool
statesType table bid l = match binderRowIn table bid
  Some row => row.brType == litRuntimeType l
  None => False

-- [body] with each read of [y] replaced by [atom], or `None` when that is not
-- sound: a read sits under a binder of the atom's own name, which would capture
-- it, or the body assigns to [y] or to the atom.  A read under a binder of [y]
-- is another variable and stays.  A body that mentions neither name is returned
-- as it is, so a dead `let` costs a walk, not a rebuild of the rest of the block.
substitute : String -> CExpr -> CExpr -> Option CExpr
substitute y atom body =
  if not (mentions (y :: atomNames atom) body) then
    Some body
  else
    let blocked = Ref False
    let out = rewriteExprScoped (replaceRead y atom blocked) omEmpty body
    if !blocked then None else Some out

replaceRead : String -> CExpr -> Ref Bool -> OrdMap Unit -> CExpr -> CExpr
replaceRead y atom blocked scope (e@(CVar n _))
  | n == y && not (omHasKey y scope) =
    if capturedIn scope atom then block blocked e else atom
replaceRead y atom blocked _ (e@(CBlock stmts))
  | any (assignsTo (y :: atomNames atom)) stmts = block blocked e
replaceRead _ _ _ _ e = e

capturedIn : OrdMap Unit -> CExpr -> Bool
capturedIn scope (CVar x _) = omHasKey x scope
capturedIn _ _ = False

atomNames : CExpr -> List String
atomNames (CVar x _) = [x]
atomNames _ = []

block : Ref Bool -> a -> a
block blocked x =
  blocked := True
  x

assignsTo : List String -> CStmt -> Bool
assignsTo names (CSAssign x _) = elem x names
assignsTo _ _ = False

-- ── tuple split ────────────────────────────────────────────────────────────

-- The statements that bind a tuple pattern's variables one at a time, for
-- `let [pats] = [rhs]` before [continuation].  [rhs] is a tuple, or a block that
-- ends in one; the block's leading statements run first and the components are
-- bound in order, a wildcard component still evaluated.  `None` when a pattern is
-- not a variable or a wildcard, the arity differs, a component reads an earlier
-- component's name (the `let`s would capture it), or [continuation] reads a name
-- a leading statement binds (it would now see it).
splitTuple : List Pat -> CExpr -> CExpr -> Option (List CStmt)
splitTuple pats rhs continuation = do
  (lead, parts) <- tupleParts rhs
  if length parts == length pats
    && all simpleComponent pats
    && laterFree pats parts
    && not (mentions (flatMap leadBinders lead) continuation) then
    Some (lead ++ zipWith (CSLet False) pats parts)
  else
    None

tupleParts : CExpr -> Option (List CStmt, List CExpr)
tupleParts (CTuple parts) = Some ([], parts)
tupleParts (CBlock stmts) = match reverseL stmts
  (CSExpr (CTuple parts)) :: revLead => Some (reverseL revLead, parts)
  _ => None
tupleParts _ = None

export
simpleComponent : Pat -> Bool
simpleComponent (PVar _ _ _) = True
simpleComponent PWild = True
simpleComponent _ = False

-- No component reads the name an earlier component binds.
laterFree : List Pat -> List CExpr -> Bool
laterFree ((PVar x _ _) :: pats) (_ :: parts) =
  not (any (mentions [x]) parts) && laterFree pats parts
laterFree (_ :: pats) (_ :: parts) = laterFree pats parts
laterFree _ _ = True

leadBinders : CStmt -> List String
leadBinders (CSLet _ pat _) = patBinders pat
leadBinders _ = []

-- [e] reads or assigns one of [names] anywhere, shadowed or not.  A method or
-- constrained-function occurrence reads its name from the scope.
mentions : List String -> CExpr -> Bool
mentions names e = foldExpr (acc n => acc || touches names n) False e

touches : List String -> CExpr -> Bool
touches names (CVar x _) = elem x names
touches names (CMethod x _) = elem x names
touches names (CDict x _) = elem x names
touches names (CBlock stmts) = any (assignsTo names) stmts
touches _ _ = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" false) (mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CProgram" false) (mem "CStmt" true) (mem "litRuntimeType" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "patBinders" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false) (mem "rewriteProgram" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "binderRowIn" false))))
(DTypeSig false "maxRounds" (TyCon "Int"))
(DFunDef false "maxRounds" () (ELit (LInt 4)))
(DTypeSig true "simplifyProgram" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "simplifyProgram" ((PVar "table") (PVar "prog")) (EApp (EApp (EApp (EVar "settleProgram") (EVar "table")) (EVar "maxRounds")) (EVar "prog")))
(DTypeSig false "settleProgram" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "Int") (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "settleProgram" ((PVar "table") (PVar "rounds") (PVar "prog")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EVar "prog") (EBlock (DoLet false false (PVar "fires") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "out") (EApp (EApp (EVar "rewriteProgram") (EApp (EApp (EVar "step") (EVar "table")) (EVar "fires"))) (EVar "prog"))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "fires")) (ELit (LInt 0))) (EVar "out") (EApp (EApp (EApp (EVar "settleProgram") (EVar "table")) (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "out")))))))
(DTypeSig true "simplifyExpr" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "simplifyExpr" ((PVar "table") (PVar "e")) (EApp (EApp (EApp (EVar "settleExpr") (EVar "table")) (EVar "maxRounds")) (EVar "e")))
(DTypeSig false "settleExpr" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "settleExpr" ((PVar "table") (PVar "rounds") (PVar "e")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EVar "e") (EBlock (DoLet false false (PVar "fires") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "out") (EApp (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "step") (EVar "table")) (EVar "fires"))) (EVar "e"))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "fires")) (ELit (LInt 0))) (EVar "out") (EApp (EApp (EApp (EVar "settleExpr") (EVar "table")) (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "out")))))))
(DTypeSig false "fired" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "fired" ((PVar "fires") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))
(DTypeSig false "step" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "step" (PWild (PVar "fires") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EMatch (EApp (EVar "knownBool") (EVar "cond")) (arm (PCon "Some" (PVar "taken")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EIf (EVar "taken") (EVar "yes") (EVar "no")))) (arm PWild () (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DFunDef false "step" (PWild (PVar "fires") (PAs "e" (PCon "CBinPrim" (PVar "op") (PCon "CLit" (PCon "LInt" (PVar "a"))) (PCon "CLit" (PCon "LInt" (PVar "b"))) (PLit (LString "Int")) PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "answer")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "answer")))))) (EApp (EApp (EApp (EVar "compareInts") (EVar "op")) (EVar "a")) (EVar "b")))))
(DFunDef false "step" ((PVar "table") (PVar "fires") (PAs "e" (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "atomFor") (EVar "table")) (EVar "bid")) (EVar "rhs"))) (ELam ((PVar "atom")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "substitute") (EVar "y")) (EVar "atom")) (EVar "body"))) (ELam ((PVar "body2")) (EApp (EVar "Some") (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "body2")))))))))
(DFunDef false "step" (PWild (PVar "fires") (PAs "e" (PCon "CLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "stmts")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CBlock") (EBinOp "++" (EVar "stmts") (EListLit (EApp (EVar "CSExpr") (EVar "body")))))))) (EApp (EApp (EApp (EVar "splitTuple") (EVar "pats")) (EVar "rhs")) (EVar "body")))))
(DFunDef false "step" ((PVar "table") (PVar "fires") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "stepStmts") (EVar "table")) (EVar "fires")) (EVar "stmts"))))
(DFunDef false "step" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "knownBool" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "knownBool" ((PCon "CLit" (PCon "LBool" (PVar "b")))) (EApp (EVar "Some") (EVar "b")))
(DFunDef false "knownBool" ((PCon "CVar" (PLit (LString "True")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "True")))
(DFunDef false "knownBool" ((PCon "CVar" (PLit (LString "False")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "False")))
(DFunDef false "knownBool" (PWild) (EVar "None"))
(DTypeSig false "compareInts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "compareInts" ((PLit (LString "==")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "/=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "/=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "stepStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "stepStmts" ((PVar "table") (PVar "fires")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "s") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EVar "stmtRule") (EVar "table")) (EVar "fires")) (EVar "s")) (EVar "rest")) (arm (PCon "Some" (PVar "stmts")) () (EApp (EVar "go") (EVar "stmts"))) (arm (PCon "None") () (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "rest")))))))) (EVar "go")))
(DTypeSig false "stmtRule" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt"))))))))
(DFunDef false "stmtRule" ((PVar "table") (PVar "fires") (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs")) (PAs "rest" (PCons PWild PWild))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "atomFor") (EVar "table")) (EVar "bid")) (EVar "rhs"))) (ELam ((PVar "atom")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "substitute") (EVar "y")) (EVar "atom")) (EApp (EVar "CBlock") (EVar "rest")))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PCon "CBlock" (PVar "rest2")) () (EApp (EVar "Some") (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "rest2"))))))))))
(DFunDef false "stmtRule" (PWild (PVar "fires") (PCon "CSLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs")) (PVar "rest")) (EApp (EApp (EVar "map") (ELam ((PVar "stmts")) (EApp (EApp (EVar "fired") (EVar "fires")) (EBinOp "++" (EVar "stmts") (EVar "rest"))))) (EApp (EApp (EApp (EVar "splitTuple") (EVar "pats")) (EVar "rhs")) (EApp (EVar "CBlock") (EVar "rest")))))
(DFunDef false "stmtRule" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "atomFor" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "BinderId") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "atomFor" (PWild PWild (PAs "rhs" (PCon "CVar" PWild PWild))) (EApp (EVar "Some") (EVar "rhs")))
(DFunDef false "atomFor" ((PVar "table") (PVar "bid") (PAs "rhs" (PCon "CLit" (PVar "l")))) (EIf (EBinOp "&&" (EApp (EVar "sharedLit") (EVar "l")) (EApp (EApp (EApp (EVar "statesType") (EVar "table")) (EVar "bid")) (EVar "l"))) (EApp (EVar "Some") (EVar "rhs")) (EVar "None")))
(DFunDef false "atomFor" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "sharedLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "sharedLit" ((PCon "LString" PWild)) (EVar "False"))
(DFunDef false "sharedLit" ((PCon "LFloat" PWild)) (EVar "False"))
(DFunDef false "sharedLit" (PWild) (EVar "True"))
(DTypeSig false "statesType" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Lit") (TyCon "Bool")))))
(DFunDef false "statesType" ((PVar "table") (PVar "bid") (PVar "l")) (EMatch (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid")) (arm (PCon "Some" (PVar "row")) () (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EApp (EVar "litRuntimeType") (EVar "l")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "substitute" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "substitute" ((PVar "y") (PVar "atom") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "mentions") (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom")))) (EVar "body"))) (EApp (EVar "Some") (EVar "body")) (EBlock (DoLet false false (PVar "blocked") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "replaceRead") (EVar "y")) (EVar "atom")) (EVar "blocked"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "blocked")) (EVar "None") (EApp (EVar "Some") (EVar "out")))))))
(DTypeSig false "replaceRead" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "n") PWild))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "y")) (EVar "scope")))) (EIf (EApp (EApp (EVar "capturedIn") (EVar "scope")) (EVar "atom")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EVar "atom")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") PWild (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EIf (EApp (EApp (EVar "any") (EApp (EVar "assignsTo") (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom"))))) (EVar "stmts")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "replaceRead" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "capturedIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "capturedIn" ((PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))
(DFunDef false "capturedIn" (PWild PWild) (EVar "False"))
(DTypeSig false "atomNames" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "atomNames" ((PCon "CVar" (PVar "x") PWild)) (EListLit (EVar "x")))
(DFunDef false "atomNames" (PWild) (EListLit))
(DTypeSig false "block" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "block" ((PVar "blocked") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "blocked")) (EVar "True"))) (DoExpr (EVar "x"))))
(DTypeSig false "assignsTo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "assignsTo" ((PVar "names") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "assignsTo" (PWild PWild) (EVar "False"))
(DTypeSig false "splitTuple" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "splitTuple" ((PVar "pats") (PVar "rhs") (PVar "continuation")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tupleParts") (EVar "rhs"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "lead") (PVar "parts")) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "parts")) (EApp (EVar "length") (EVar "pats"))) (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts"))) (EApp (EVar "not") (EApp (EApp (EVar "mentions") (EApp (EApp (EVar "flatMap") (EVar "leadBinders")) (EVar "lead"))) (EVar "continuation")))) (EApp (EVar "Some") (EBinOp "++" (EVar "lead") (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "parts")))) (EVar "None")))))))
(DTypeSig false "tupleParts" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "tupleParts" ((PCon "CTuple" (PVar "parts"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "parts"))))
(DFunDef false "tupleParts" ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PCon "CTuple" (PVar "parts"))) (PVar "revLead")) () (EApp (EVar "Some") (ETuple (EApp (EVar "reverseL") (EVar "revLead")) (EVar "parts")))) (arm PWild () (EVar "None"))))
(DFunDef false "tupleParts" (PWild) (EVar "None"))
(DTypeSig true "simpleComponent" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "simpleComponent" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "simpleComponent" ((PCon "PWild")) (EVar "True"))
(DFunDef false "simpleComponent" (PWild) (EVar "False"))
(DTypeSig false "laterFree" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))
(DFunDef false "laterFree" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "pats")) (PCons PWild (PVar "parts"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "mentions") (EListLit (EVar "x")))) (EVar "parts"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts"))))
(DFunDef false "laterFree" ((PCons PWild (PVar "pats")) (PCons PWild (PVar "parts"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts")))
(DFunDef false "laterFree" (PWild PWild) (EVar "True"))
(DTypeSig false "leadBinders" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "leadBinders" ((PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EVar "patBinders") (EVar "pat")))
(DFunDef false "leadBinders" (PWild) (EListLit))
(DTypeSig false "mentions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "mentions" ((PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "touches") (EVar "names")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "touches" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "touches" ((PVar "names") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CMethod" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CDict" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "touches" (PWild PWild) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" false) (mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CProgram" false) (mem "CStmt" true) (mem "litRuntimeType" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "patBinders" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false) (mem "rewriteProgram" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "binderRowIn" false))))
(DTypeSig false "maxRounds" (TyCon "Int"))
(DFunDef false "maxRounds" () (ELit (LInt 4)))
(DTypeSig true "simplifyProgram" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "simplifyProgram" ((PVar "table") (PVar "prog")) (EApp (EApp (EApp (EVar "settleProgram") (EVar "table")) (EVar "maxRounds")) (EVar "prog")))
(DTypeSig false "settleProgram" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "Int") (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "settleProgram" ((PVar "table") (PVar "rounds") (PVar "prog")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EVar "prog") (EBlock (DoLet false false (PVar "fires") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "out") (EApp (EApp (EVar "rewriteProgram") (EApp (EApp (EVar "step") (EVar "table")) (EVar "fires"))) (EVar "prog"))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "fires")) (ELit (LInt 0))) (EVar "out") (EApp (EApp (EApp (EVar "settleProgram") (EVar "table")) (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "out")))))))
(DTypeSig true "simplifyExpr" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "simplifyExpr" ((PVar "table") (PVar "e")) (EApp (EApp (EApp (EVar "settleExpr") (EVar "table")) (EVar "maxRounds")) (EVar "e")))
(DTypeSig false "settleExpr" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "settleExpr" ((PVar "table") (PVar "rounds") (PVar "e")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EVar "e") (EBlock (DoLet false false (PVar "fires") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "out") (EApp (EApp (EVar "rewriteExpr") (EApp (EApp (EVar "step") (EVar "table")) (EVar "fires"))) (EVar "e"))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "fires")) (ELit (LInt 0))) (EVar "out") (EApp (EApp (EApp (EVar "settleExpr") (EVar "table")) (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "out")))))))
(DTypeSig false "fired" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "fired" ((PVar "fires") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "fires")) (EBinOp "+" (EUnOp "!" (EVar "fires")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))
(DTypeSig false "step" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "step" (PWild (PVar "fires") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EMatch (EApp (EVar "knownBool") (EVar "cond")) (arm (PCon "Some" (PVar "taken")) () (EApp (EApp (EVar "fired") (EVar "fires")) (EIf (EVar "taken") (EVar "yes") (EVar "no")))) (arm PWild () (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DFunDef false "step" (PWild (PVar "fires") (PAs "e" (PCon "CBinPrim" (PVar "op") (PCon "CLit" (PCon "LInt" (PVar "a"))) (PCon "CLit" (PCon "LInt" (PVar "b"))) (PLit (LString "Int")) PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "answer")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "answer")))))) (EApp (EApp (EApp (EVar "compareInts") (EVar "op")) (EVar "a")) (EVar "b")))))
(DFunDef false "step" ((PVar "table") (PVar "fires") (PAs "e" (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "atomFor") (EVar "table")) (EVar "bid")) (EVar "rhs"))) (ELam ((PVar "atom")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "substitute") (EVar "y")) (EVar "atom")) (EVar "body"))) (ELam ((PVar "body2")) (EApp (EVar "Some") (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "body2")))))))))
(DFunDef false "step" (PWild (PVar "fires") (PAs "e" (PCon "CLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs") (PVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "stmts")) (EApp (EApp (EVar "fired") (EVar "fires")) (EApp (EVar "CBlock") (EBinOp "++" (EVar "stmts") (EListLit (EApp (EVar "CSExpr") (EVar "body")))))))) (EApp (EApp (EApp (EVar "splitTuple") (EVar "pats")) (EVar "rhs")) (EVar "body")))))
(DFunDef false "step" ((PVar "table") (PVar "fires") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "stepStmts") (EVar "table")) (EVar "fires")) (EVar "stmts"))))
(DFunDef false "step" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "knownBool" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "knownBool" ((PCon "CLit" (PCon "LBool" (PVar "b")))) (EApp (EVar "Some") (EVar "b")))
(DFunDef false "knownBool" ((PCon "CVar" (PLit (LString "True")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "True")))
(DFunDef false "knownBool" ((PCon "CVar" (PLit (LString "False")) (PCon "AGlobal"))) (EApp (EVar "Some") (EVar "False")))
(DFunDef false "knownBool" (PWild) (EVar "None"))
(DTypeSig false "compareInts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "compareInts" ((PLit (LString "==")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "/=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "/=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString "<=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" ((PLit (LString ">=")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "compareInts" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "stepStmts" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "stepStmts" ((PVar "table") (PVar "fires")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "s") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EVar "stmtRule") (EVar "table")) (EVar "fires")) (EVar "s")) (EVar "rest")) (arm (PCon "Some" (PVar "stmts")) () (EApp (EVar "go") (EVar "stmts"))) (arm (PCon "None") () (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "rest")))))))) (EVar "go")))
(DTypeSig false "stmtRule" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt"))))))))
(DFunDef false "stmtRule" ((PVar "table") (PVar "fires") (PCon "CSLet" (PCon "False") (PCon "PVar" (PVar "y") PWild (PVar "bid")) (PVar "rhs")) (PAs "rest" (PCons PWild PWild))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "atomFor") (EVar "table")) (EVar "bid")) (EVar "rhs"))) (ELam ((PVar "atom")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "substitute") (EVar "y")) (EVar "atom")) (EApp (EVar "CBlock") (EVar "rest")))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PCon "CBlock" (PVar "rest2")) () (EApp (EVar "Some") (EApp (EApp (EVar "fired") (EVar "fires")) (EVar "rest2"))))))))))
(DFunDef false "stmtRule" (PWild (PVar "fires") (PCon "CSLet" (PCon "False") (PCon "PTuple" (PVar "pats")) (PVar "rhs")) (PVar "rest")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "stmts")) (EApp (EApp (EVar "fired") (EVar "fires")) (EBinOp "++" (EVar "stmts") (EVar "rest"))))) (EApp (EApp (EApp (EVar "splitTuple") (EVar "pats")) (EVar "rhs")) (EApp (EVar "CBlock") (EVar "rest")))))
(DFunDef false "stmtRule" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "atomFor" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "BinderId") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "atomFor" (PWild PWild (PAs "rhs" (PCon "CVar" PWild PWild))) (EApp (EVar "Some") (EVar "rhs")))
(DFunDef false "atomFor" ((PVar "table") (PVar "bid") (PAs "rhs" (PCon "CLit" (PVar "l")))) (EIf (EBinOp "&&" (EApp (EVar "sharedLit") (EVar "l")) (EApp (EApp (EApp (EVar "statesType") (EVar "table")) (EVar "bid")) (EVar "l"))) (EApp (EVar "Some") (EVar "rhs")) (EVar "None")))
(DFunDef false "atomFor" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "sharedLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "sharedLit" ((PCon "LString" PWild)) (EVar "False"))
(DFunDef false "sharedLit" ((PCon "LFloat" PWild)) (EVar "False"))
(DFunDef false "sharedLit" (PWild) (EVar "True"))
(DTypeSig false "statesType" (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Lit") (TyCon "Bool")))))
(DFunDef false "statesType" ((PVar "table") (PVar "bid") (PVar "l")) (EMatch (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid")) (arm (PCon "Some" (PVar "row")) () (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EApp (EVar "litRuntimeType") (EVar "l")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "substitute" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "substitute" ((PVar "y") (PVar "atom") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "mentions") (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom")))) (EVar "body"))) (EApp (EVar "Some") (EVar "body")) (EBlock (DoLet false false (PVar "blocked") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "replaceRead") (EVar "y")) (EVar "atom")) (EVar "blocked"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "blocked")) (EVar "None") (EApp (EVar "Some") (EVar "out")))))))
(DTypeSig false "replaceRead" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "n") PWild))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "y")) (EVar "scope")))) (EIf (EApp (EApp (EVar "capturedIn") (EVar "scope")) (EVar "atom")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EVar "atom")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "replaceRead" ((PVar "y") (PVar "atom") (PVar "blocked") PWild (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "assignsTo") (EBinOp "::" (EVar "y") (EApp (EVar "atomNames") (EVar "atom"))))) (EVar "stmts")) (EApp (EApp (EVar "block") (EVar "blocked")) (EVar "e")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "replaceRead" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "capturedIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "capturedIn" ((PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))
(DFunDef false "capturedIn" (PWild PWild) (EVar "False"))
(DTypeSig false "atomNames" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "atomNames" ((PCon "CVar" (PVar "x") PWild)) (EListLit (EVar "x")))
(DFunDef false "atomNames" (PWild) (EListLit))
(DTypeSig false "block" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "block" ((PVar "blocked") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "blocked")) (EVar "True"))) (DoExpr (EVar "x"))))
(DTypeSig false "assignsTo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "assignsTo" ((PVar "names") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "assignsTo" (PWild PWild) (EVar "False"))
(DTypeSig false "splitTuple" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CStmt")))))))
(DFunDef false "splitTuple" ((PVar "pats") (PVar "rhs") (PVar "continuation")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tupleParts") (EVar "rhs"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "lead") (PVar "parts")) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "parts")) (EApp (EMethodRef "length") (EVar "pats"))) (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts"))) (EApp (EVar "not") (EApp (EApp (EVar "mentions") (EApp (EApp (EDictApp "flatMap") (EVar "leadBinders")) (EVar "lead"))) (EVar "continuation")))) (EApp (EVar "Some") (EBinOp "++" (EVar "lead") (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "pats")) (EVar "parts")))) (EVar "None")))))))
(DTypeSig false "tupleParts" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "tupleParts" ((PCon "CTuple" (PVar "parts"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "parts"))))
(DFunDef false "tupleParts" ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "reverseL") (EVar "stmts")) (arm (PCons (PCon "CSExpr" (PCon "CTuple" (PVar "parts"))) (PVar "revLead")) () (EApp (EVar "Some") (ETuple (EApp (EVar "reverseL") (EVar "revLead")) (EVar "parts")))) (arm PWild () (EVar "None"))))
(DFunDef false "tupleParts" (PWild) (EVar "None"))
(DTypeSig true "simpleComponent" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "simpleComponent" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "simpleComponent" ((PCon "PWild")) (EVar "True"))
(DFunDef false "simpleComponent" (PWild) (EVar "False"))
(DTypeSig false "laterFree" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))
(DFunDef false "laterFree" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "pats")) (PCons PWild (PVar "parts"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "mentions") (EListLit (EVar "x")))) (EVar "parts"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts"))))
(DFunDef false "laterFree" ((PCons PWild (PVar "pats")) (PCons PWild (PVar "parts"))) (EApp (EApp (EVar "laterFree") (EVar "pats")) (EVar "parts")))
(DFunDef false "laterFree" (PWild PWild) (EVar "True"))
(DTypeSig false "leadBinders" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "leadBinders" ((PCon "CSLet" PWild (PVar "pat") PWild)) (EApp (EVar "patBinders") (EVar "pat")))
(DFunDef false "leadBinders" (PWild) (EListLit))
(DTypeSig false "mentions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "mentions" ((PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "touches") (EVar "names")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "touches" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "touches" ((PVar "names") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CMethod" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CDict" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "touches" (PWild PWild) (EVar "False"))
