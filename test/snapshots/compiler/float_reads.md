# META
source_lines=208
stages=DESUGAR,MARK
# SOURCE
-- compiler/backend/float_reads.mdk — how a function body reads one of its Float
-- locals: as a `double`, or as a word, which needs the Float's heap box.
--
-- The native emitter holds a Float local as a `double` where that saves its box
-- (`llvm_emit_raw_plan`).  How many reads there are of each kind steers the
-- choice of a representation and never its correctness: a read this analysis
-- counts as the other kind is still emitted right.
--
-- That there is a `double` read is more than that.  `readsAsDouble` in `llvm_emit_raw_plan`
-- takes it as the proof that a parameter whose stamp names no type is a `Float`,
-- and a word taken for a `Float` by mistake is a wrong value or a wild load.  So
-- `asDouble` holds only on a fact about the type of the very variable read:
--
--   * it is an operand of an operation typecheck stamped `Float`, or
--   * it stands in an argument position a function takes as a `double`, where the
--     head of the call is that function and no local of the same name.
--
-- A `let` to a variable and the arms of a branch pass the type on.  The walk keeps
-- every name bound around a node, since only a name bound nowhere there is the
-- program's.

import frontend.ast.{Pat(..)}
import ir.core_ir.{
  CArm(..),
  CBind(..),
  CClause(..),
  CExpr(..),
  CField(..),
  CGuard(..),
  CStmt(..),
}
import ir.core_walk.{patBinders}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omLookup}

-- Whether some read takes the local as a `double`, and the most reads of it as a
-- word that one run of the body makes.
public export data FloatReads = FloatReads { asDouble : Bool, asWord : Int }

-- The reads of [name] in [body].  [argReads] says, of a call by name with so many
-- arguments, which of them the function reads as a `double`; an argument past the
-- end of its answer is read as a word.  It is asked of no name that [body] binds
-- around the call, and answers `[]` for one bound around [body].  At most [budget] nodes are
-- visited, and a longer body is one that reads the local often as a word.
export
floatReads : (String -> Int -> List Bool) ->
  Int ->
  String ->
  CExpr ->
  FloatReads
floatReads argReads budget name body =
  let walk =
    Walk { argReads = argReads, left = Ref budget, seenDouble = Ref False }
  let words = wordReads walk (omInsert name True omEmpty) False body
  FloatReads { asDouble = !walk.seenDouble, asWord = words }

data Walk = Walk {
  argReads : String -> Int -> List Bool,
  left : Ref Int,
  seenDouble : Ref Bool,
}

-- The locals bound so far: `True` for one that holds the Float.
type Locals = OrdMap Bool

holdsFloat : Locals -> String -> Bool
holdsFloat names x = omLookup x names == Some True

-- The word reads in [ex] of the locals that hold the Float.  [double] says
-- whether the value of [ex] is itself read as a `double`.
wordReads : Walk -> Locals -> Bool -> CExpr -> Int
wordReads walk names double ex =
  walk.left := !walk.left - 1
  if !walk.left < 0 then
    2
  else match ex
    CVar x _ =>
      if not (holdsFloat names x) then
        0
      else if double then
        walk.seenDouble := True
        0
      else
        1
    CLit _ | CMethod _ _ | CDict _ _ => 0
    CBinPrim _ l r tag _ =>
      let scalar = tag == "Float"
      wordReads walk names scalar l + wordReads walk names scalar r
    CUnOp _ x tag _ => wordReads walk names (tag == "Float") x
    CIf c t f =>
      let cond = wordReads walk names False c
      let yes = wordReads walk names double t
      let no = wordReads walk names double f
      cond + max yes no
    CLet recursive pat rhs rest =>
      let (n, inner) = letReads walk names recursive pat rhs
      n + wordReads walk inner double rest
    CLetGroup binds rest =>
      let inner = fold (acc (CBind b _ _ _) => omInsert b False acc) names binds
      sumOf (bindReads walk inner) binds + wordReads walk inner double rest
    CBlock stmts => blockReads walk names double stmts
    CDecision scrut arms _ =>
      wordReads walk names False scrut + armReads walk names double arms
    CMatch scrut arms =>
      wordReads walk names False scrut + armReads walk names double arms
    CLam pats body => captureReads walk (bindAll pats names) body
    CApp (CVar f _) args _ if not (omHasKey f names) =>
      argumentReads walk names (walk.argReads f (length args)) args
    CApp head args _ =>
      wordReads walk names False head + argumentReads walk names [] args
    CStatic x => wordReads walk names double x
    CTuple xs | CList xs | CArray xs => sumOf (wordReads walk names False) xs
    CRecord _ fields => sumOf (fieldReads walk names) fields
    CFieldAccess x _ _ _ => wordReads walk names False x
    CRecordUpdate _ x fields =>
      wordReads walk names False x + sumOf (fieldReads walk names) fields
    CVariantUpdate _ x fields =>
      wordReads walk names False x + sumOf (fieldReads walk names) fields
    CRangeList lo hi _ | CRangeArray lo hi _ =>
      wordReads walk names False lo + wordReads walk names False hi

sumOf : (a -> Int) -> List a -> Int
sumOf f xs = fold (n x => n + f x) 0 xs

-- [names] with what [pats] bind, none of which holds the Float.
bindAll : List Pat -> Locals -> Locals
bindAll pats names =
  fold (acc x => omInsert x False acc) names (flatMap patBinders pats)

fieldReads : Walk -> Locals -> CField -> Int
fieldReads walk names (CField _ _ x) = wordReads walk names False x

-- the answers and the arguments step together, so nothing is left to close over
-- lint-disable-next-line rule-threaded-invariant
argumentReads : Walk -> Locals -> List Bool -> List CExpr -> Int
argumentReads _ _ _ [] = 0
argumentReads walk names (double :: doubles) (x :: xs) =
  wordReads walk names double x + argumentReads walk names doubles xs
argumentReads walk names [] (x :: xs) =
  wordReads walk names False x + argumentReads walk names [] xs

-- A closure holds the box of what it captures, however its body reads it.
captureReads : Walk -> Locals -> CExpr -> Int
captureReads walk names body =
  let outside = !walk.seenDouble
  walk.seenDouble := False
  let words = wordReads walk names False body
  let captured = words > 0 || !walk.seenDouble
  walk.seenDouble := outside
  if captured then 1 else 0

bindReads : Walk -> Locals -> CBind -> Int
bindReads walk names (CBind _ clauses _ _) = match clauses
  [CClause [] rhs] => wordReads walk names False rhs
  _ =>
    min
      1
      (sumOf
        ((CClause pats body) => captureReads walk (bindAll pats names) body)
        clauses)

-- A `let` of one of [names] to a variable names the Float once more.
-- A [recursive] one binds its names in its own right-hand side too.
letReads : Walk -> Locals -> Bool -> Pat -> CExpr -> (Int, Locals)
letReads walk names recursive pat rhs = match (pat, rhs)
  (PVar x _ _, CVar y _) if not recursive && holdsFloat names y =>
    (0, omInsert x True names)
  _ =>
    let inner = bindAll [pat] names
    (wordReads walk (if recursive then inner else names) False rhs, inner)

-- The budget ends the walk of a long block too, which is searched from each `let`.
blockReads : Walk -> Locals -> Bool -> List CStmt -> Int
blockReads walk names0 double = go names0
  where
    go _ [] = 0
    go names [CSExpr x] = wordReads walk names double x
    go names (stmt :: rest) =
      if !walk.left < 0 then
        2
      else match stmt
        CSExpr x => wordReads walk names False x + go names rest
        CSLet recursive pat rhs =>
          let (n, inner) = letReads walk names recursive pat rhs
          n + go inner rest
        CSAssign x rhs =>
          wordReads walk names False rhs + go (omInsert x False names) rest

armReads : Walk -> Locals -> Bool -> List CArm -> Int
armReads walk names double arms =
  fold (most arm => max most (oneArmReads walk names double arm)) 0 arms

oneArmReads : Walk -> Locals -> Bool -> CArm -> Int
oneArmReads walk names double (CArm pat guards body) =
  let (n, inner) = guardReads walk (bindAll [pat] names) guards
  n + wordReads walk inner double body
oneArmReads walk names _ (CArmAlt pat guards _) =
  fst (guardReads walk (bindAll [pat] names) guards)

guardReads : Walk -> Locals -> List CGuard -> (Int, Locals)
guardReads _ names [] = (0, names)
guardReads walk names ((CGBool x) :: rest) =
  let n = wordReads walk names False x
  let (m, inner) = guardReads walk names rest
  (n + m, inner)
guardReads walk names ((CGBind pat x) :: rest) =
  let n = wordReads walk names False x
  let (m, inner) = guardReads walk (bindAll [pat] names) rest
  (n + m, inner)
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DData Public "FloatReads" () ((variant "FloatReads" (ConNamed (field "asDouble" (TyCon "Bool")) (field "asWord" (TyCon "Int"))))) ())
(DTypeSig true "floatReads" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Bool")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "FloatReads"))))))
(DFunDef false "floatReads" ((PVar "argReads") (PVar "budget") (PVar "name") (PVar "body")) (EBlock (DoLet false false (PVar "walk") (ERecordCreate "Walk" ((fa "argReads" (EVar "argReads")) (fa "left" (EApp (EVar "Ref") (EVar "budget"))) (fa "seenDouble" (EApp (EVar "Ref") (EVar "False")))))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "True")) (EVar "omEmpty"))) (EVar "False")) (EVar "body"))) (DoExpr (ERecordCreate "FloatReads" ((fa "asDouble" (EUnOp "!" (EFieldAccess (EVar "walk") "seenDouble"))) (fa "asWord" (EVar "words")))))))
(DData Private "Walk" () ((variant "Walk" (ConNamed (field "argReads" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Bool"))))) (field "left" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "seenDouble" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeAlias false "Locals" () (TyApp (TyCon "OrdMap") (TyCon "Bool")))
(DTypeSig false "holdsFloat" (TyFun (TyCon "Locals") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "holdsFloat" ((PVar "names") (PVar "x")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "names")) (EApp (EVar "Some") (EVar "True"))))
(DTypeSig false "wordReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "Int"))))))
(DFunDef false "wordReads" ((PVar "walk") (PVar "names") (PVar "double") (PVar "ex")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "walk") "left")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "walk") "left")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EUnOp "!" (EFieldAccess (EVar "walk") "left")) (ELit (LInt 0))) (ELit (LInt 2)) (EMatch (EVar "ex") (arm (PCon "CVar" (PVar "x") PWild) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "holdsFloat") (EVar "names")) (EVar "x"))) (ELit (LInt 0)) (EIf (EVar "double") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "walk") "seenDouble")) (EVar "True"))) (DoExpr (ELit (LInt 0)))) (ELit (LInt 1))))) (arm (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild)) () (ELit (LInt 0))) (arm (PCon "CBinPrim" PWild (PVar "l") (PVar "r") (PVar "tag") PWild) () (EBlock (DoLet false false (PVar "scalar") (EBinOp "==" (EVar "tag") (ELit (LString "Float")))) (DoExpr (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "scalar")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "scalar")) (EVar "r")))))) (arm (PCon "CUnOp" PWild (PVar "x") (PVar "tag") PWild) () (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EBinOp "==" (EVar "tag") (ELit (LString "Float")))) (EVar "x"))) (arm (PCon "CIf" (PVar "c") (PVar "t") (PVar "f")) () (EBlock (DoLet false false (PVar "cond") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "c"))) (DoLet false false (PVar "yes") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "t"))) (DoLet false false (PVar "no") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "f"))) (DoExpr (EBinOp "+" (EVar "cond") (EApp (EApp (EVar "max") (EVar "yes")) (EVar "no")))))) (arm (PCon "CLet" (PVar "recursive") (PVar "pat") (PVar "rhs") (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "n") (PVar "inner")) (EApp (EApp (EApp (EApp (EApp (EVar "letReads") (EVar "walk")) (EVar "names")) (EVar "recursive")) (EVar "pat")) (EVar "rhs"))) (DoExpr (EBinOp "+" (EVar "n") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "inner")) (EVar "double")) (EVar "rest")))))) (arm (PCon "CLetGroup" (PVar "binds") (PVar "rest")) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "b") PWild PWild PWild)) (EApp (EApp (EApp (EVar "omInsert") (EVar "b")) (EVar "False")) (EVar "acc")))) (EVar "names")) (EVar "binds"))) (DoExpr (EBinOp "+" (EApp (EApp (EVar "sumOf") (EApp (EApp (EVar "bindReads") (EVar "walk")) (EVar "inner"))) (EVar "binds")) (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "inner")) (EVar "double")) (EVar "rest")))))) (arm (PCon "CBlock" (PVar "stmts")) () (EApp (EApp (EApp (EApp (EVar "blockReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "stmts"))) (arm (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "scrut")) (EApp (EApp (EApp (EApp (EVar "armReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "arms")))) (arm (PCon "CMatch" (PVar "scrut") (PVar "arms")) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "scrut")) (EApp (EApp (EApp (EApp (EVar "armReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "arms")))) (arm (PCon "CLam" (PVar "pats") (PVar "body")) () (EApp (EApp (EApp (EVar "captureReads") (EVar "walk")) (EApp (EApp (EVar "bindAll") (EVar "pats")) (EVar "names"))) (EVar "body"))) (arm (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "names"))))) (EApp (EApp (EApp (EApp (EVar "argumentReads") (EVar "walk")) (EVar "names")) (EApp (EApp (EFieldAccess (EVar "walk") "argReads") (EVar "f")) (EApp (EVar "length") (EVar "args")))) (EVar "args"))) (arm (PCon "CApp" (PVar "head") (PVar "args") PWild) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "head")) (EApp (EApp (EApp (EApp (EVar "argumentReads") (EVar "walk")) (EVar "names")) (EListLit)) (EVar "args")))) (arm (PCon "CStatic" (PVar "x")) () (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "x"))) (arm (POr (PCon "CTuple" (PVar "xs")) (PCon "CList" (PVar "xs")) (PCon "CArray" (PVar "xs"))) () (EApp (EApp (EVar "sumOf") (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False"))) (EVar "xs"))) (arm (PCon "CRecord" PWild (PVar "fields")) () (EApp (EApp (EVar "sumOf") (EApp (EApp (EVar "fieldReads") (EVar "walk")) (EVar "names"))) (EVar "fields"))) (arm (PCon "CFieldAccess" (PVar "x") PWild PWild PWild) () (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x"))) (arm (PCon "CRecordUpdate" PWild (PVar "x") (PVar "fields")) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x")) (EApp (EApp (EVar "sumOf") (EApp (EApp (EVar "fieldReads") (EVar "walk")) (EVar "names"))) (EVar "fields")))) (arm (PCon "CVariantUpdate" PWild (PVar "x") (PVar "fields")) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x")) (EApp (EApp (EVar "sumOf") (EApp (EApp (EVar "fieldReads") (EVar "walk")) (EVar "names"))) (EVar "fields")))) (arm (POr (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild) (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "hi")))))))))
(DTypeSig false "sumOf" (TyFun (TyFun (TyVar "a") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int"))))
(DFunDef false "sumOf" ((PVar "f") (PVar "xs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "x")) (EBinOp "+" (EVar "n") (EApp (EVar "f") (EVar "x"))))) (ELit (LInt 0))) (EVar "xs")))
(DTypeSig false "bindAll" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Locals") (TyCon "Locals"))))
(DFunDef false "bindAll" ((PVar "pats") (PVar "names")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "False")) (EVar "acc")))) (EVar "names")) (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))))
(DTypeSig false "fieldReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "CField") (TyCon "Int")))))
(DFunDef false "fieldReads" ((PVar "walk") (PVar "names") (PCon "CField" PWild PWild (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x")))
(DTypeSig false "argumentReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Int"))))))
(DFunDef false "argumentReads" (PWild PWild PWild (PList)) (ELit (LInt 0)))
(DFunDef false "argumentReads" ((PVar "walk") (PVar "names") (PCons (PVar "double") (PVar "doubles")) (PCons (PVar "x") (PVar "xs"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "argumentReads") (EVar "walk")) (EVar "names")) (EVar "doubles")) (EVar "xs"))))
(DFunDef false "argumentReads" ((PVar "walk") (PVar "names") (PList) (PCons (PVar "x") (PVar "xs"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "argumentReads") (EVar "walk")) (EVar "names")) (EListLit)) (EVar "xs"))))
(DTypeSig false "captureReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "captureReads" ((PVar "walk") (PVar "names") (PVar "body")) (EBlock (DoLet false false (PVar "outside") (EUnOp "!" (EFieldAccess (EVar "walk") "seenDouble"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "walk") "seenDouble")) (EVar "False"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "body"))) (DoLet false false (PVar "captured") (EBinOp "||" (EBinOp ">" (EVar "words") (ELit (LInt 0))) (EUnOp "!" (EFieldAccess (EVar "walk") "seenDouble")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "walk") "seenDouble")) (EVar "outside"))) (DoExpr (EIf (EVar "captured") (ELit (LInt 1)) (ELit (LInt 0))))))
(DTypeSig false "bindReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "CBind") (TyCon "Int")))))
(DFunDef false "bindReads" ((PVar "walk") (PVar "names") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EMatch (EVar "clauses") (arm (PList (PCon "CClause" (PList) (PVar "rhs"))) () (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "rhs"))) (arm PWild () (EApp (EApp (EVar "min") (ELit (LInt 1))) (EApp (EApp (EVar "sumOf") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "captureReads") (EVar "walk")) (EApp (EApp (EVar "bindAll") (EVar "pats")) (EVar "names"))) (EVar "body")))) (EVar "clauses"))))))
(DTypeSig false "letReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyTuple (TyCon "Int") (TyCon "Locals"))))))))
(DFunDef false "letReads" ((PVar "walk") (PVar "names") (PVar "recursive") (PVar "pat") (PVar "rhs")) (EMatch (ETuple (EVar "pat") (EVar "rhs")) (arm (PTuple (PCon "PVar" (PVar "x") PWild PWild) (PCon "CVar" (PVar "y") PWild)) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "recursive")) (EApp (EApp (EVar "holdsFloat") (EVar "names")) (EVar "y"))))) (ETuple (ELit (LInt 0)) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "True")) (EVar "names")))) (arm PWild () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindAll") (EListLit (EVar "pat"))) (EVar "names"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EIf (EVar "recursive") (EVar "inner") (EVar "names"))) (EVar "False")) (EVar "rhs")) (EVar "inner")))))))
(DTypeSig false "blockReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Int"))))))
(DFunDef false "blockReads" ((PVar "walk") (PVar "names0") (PVar "double")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit (LInt 0))) (clause ((PVar "names") (PList (PCon "CSExpr" (PVar "x")))) (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "x"))) (clause ((PVar "names") (PCons (PVar "stmt") (PVar "rest"))) (EIf (EBinOp "<" (EUnOp "!" (EFieldAccess (EVar "walk") "left")) (ELit (LInt 0))) (ELit (LInt 2)) (EMatch (EVar "stmt") (arm (PCon "CSExpr" (PVar "x")) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x")) (EApp (EApp (EVar "go") (EVar "names")) (EVar "rest")))) (arm (PCon "CSLet" (PVar "recursive") (PVar "pat") (PVar "rhs")) () (EBlock (DoLet false false (PTuple (PVar "n") (PVar "inner")) (EApp (EApp (EApp (EApp (EApp (EVar "letReads") (EVar "walk")) (EVar "names")) (EVar "recursive")) (EVar "pat")) (EVar "rhs"))) (DoExpr (EBinOp "+" (EVar "n") (EApp (EApp (EVar "go") (EVar "inner")) (EVar "rest")))))) (arm (PCon "CSAssign" (PVar "x") (PVar "rhs")) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "rhs")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "False")) (EVar "names"))) (EVar "rest"))))))))) (EApp (EVar "go") (EVar "names0"))))
(DTypeSig false "armReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Int"))))))
(DFunDef false "armReads" ((PVar "walk") (PVar "names") (PVar "double") (PVar "arms")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "most") (PVar "arm")) (EApp (EApp (EVar "max") (EVar "most")) (EApp (EApp (EApp (EApp (EVar "oneArmReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "arm"))))) (ELit (LInt 0))) (EVar "arms")))
(DTypeSig false "oneArmReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "Bool") (TyFun (TyCon "CArm") (TyCon "Int"))))))
(DFunDef false "oneArmReads" ((PVar "walk") (PVar "names") (PVar "double") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "n") (PVar "inner")) (EApp (EApp (EApp (EVar "guardReads") (EVar "walk")) (EApp (EApp (EVar "bindAll") (EListLit (EVar "pat"))) (EVar "names"))) (EVar "guards"))) (DoExpr (EBinOp "+" (EVar "n") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "inner")) (EVar "double")) (EVar "body"))))))
(DFunDef false "oneArmReads" ((PVar "walk") (PVar "names") PWild (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "guardReads") (EVar "walk")) (EApp (EApp (EVar "bindAll") (EListLit (EVar "pat"))) (EVar "names"))) (EVar "guards"))))
(DTypeSig false "guardReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyCon "Int") (TyCon "Locals"))))))
(DFunDef false "guardReads" (PWild (PVar "names") (PList)) (ETuple (ELit (LInt 0)) (EVar "names")))
(DFunDef false "guardReads" ((PVar "walk") (PVar "names") (PCons (PCon "CGBool" (PVar "x")) (PVar "rest"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x"))) (DoLet false false (PTuple (PVar "m") (PVar "inner")) (EApp (EApp (EApp (EVar "guardReads") (EVar "walk")) (EVar "names")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "+" (EVar "n") (EVar "m")) (EVar "inner")))))
(DFunDef false "guardReads" ((PVar "walk") (PVar "names") (PCons (PCon "CGBind" (PVar "pat") (PVar "x")) (PVar "rest"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x"))) (DoLet false false (PTuple (PVar "m") (PVar "inner")) (EApp (EApp (EApp (EVar "guardReads") (EVar "walk")) (EApp (EApp (EVar "bindAll") (EListLit (EVar "pat"))) (EVar "names"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "+" (EVar "n") (EVar "m")) (EVar "inner")))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DData Public "FloatReads" () ((variant "FloatReads" (ConNamed (field "asDouble" (TyCon "Bool")) (field "asWord" (TyCon "Int"))))) ())
(DTypeSig true "floatReads" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Bool")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "FloatReads"))))))
(DFunDef false "floatReads" ((PVar "argReads") (PVar "budget") (PVar "name") (PVar "body")) (EBlock (DoLet false false (PVar "walk") (ERecordCreate "Walk" ((fa "argReads" (EVar "argReads")) (fa "left" (EApp (EVar "Ref") (EVar "budget"))) (fa "seenDouble" (EApp (EVar "Ref") (EVar "False")))))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "True")) (EVar "omEmpty"))) (EVar "False")) (EVar "body"))) (DoExpr (ERecordCreate "FloatReads" ((fa "asDouble" (EUnOp "!" (EFieldAccess (EVar "walk") "seenDouble"))) (fa "asWord" (EVar "words")))))))
(DData Private "Walk" () ((variant "Walk" (ConNamed (field "argReads" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Bool"))))) (field "left" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "seenDouble" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeAlias false "Locals" () (TyApp (TyCon "OrdMap") (TyCon "Bool")))
(DTypeSig false "holdsFloat" (TyFun (TyCon "Locals") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "holdsFloat" ((PVar "names") (PVar "x")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "names")) (EApp (EVar "Some") (EVar "True"))))
(DTypeSig false "wordReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "Int"))))))
(DFunDef false "wordReads" ((PVar "walk") (PVar "names") (PVar "double") (PVar "ex")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "walk") "left")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "walk") "left")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EUnOp "!" (EFieldAccess (EVar "walk") "left")) (ELit (LInt 0))) (ELit (LInt 2)) (EMatch (EVar "ex") (arm (PCon "CVar" (PVar "x") PWild) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "holdsFloat") (EVar "names")) (EVar "x"))) (ELit (LInt 0)) (EIf (EVar "double") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "walk") "seenDouble")) (EVar "True"))) (DoExpr (ELit (LInt 0)))) (ELit (LInt 1))))) (arm (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild)) () (ELit (LInt 0))) (arm (PCon "CBinPrim" PWild (PVar "l") (PVar "r") (PVar "tag") PWild) () (EBlock (DoLet false false (PVar "scalar") (EBinOp "==" (EVar "tag") (ELit (LString "Float")))) (DoExpr (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "scalar")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "scalar")) (EVar "r")))))) (arm (PCon "CUnOp" PWild (PVar "x") (PVar "tag") PWild) () (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EBinOp "==" (EVar "tag") (ELit (LString "Float")))) (EVar "x"))) (arm (PCon "CIf" (PVar "c") (PVar "t") (PVar "f")) () (EBlock (DoLet false false (PVar "cond") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "c"))) (DoLet false false (PVar "yes") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "t"))) (DoLet false false (PVar "no") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "f"))) (DoExpr (EBinOp "+" (EVar "cond") (EApp (EApp (EMethodRef "max") (EVar "yes")) (EVar "no")))))) (arm (PCon "CLet" (PVar "recursive") (PVar "pat") (PVar "rhs") (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "n") (PVar "inner")) (EApp (EApp (EApp (EApp (EApp (EVar "letReads") (EVar "walk")) (EVar "names")) (EVar "recursive")) (EVar "pat")) (EVar "rhs"))) (DoExpr (EBinOp "+" (EVar "n") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "inner")) (EVar "double")) (EVar "rest")))))) (arm (PCon "CLetGroup" (PVar "binds") (PVar "rest")) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "b") PWild PWild PWild)) (EApp (EApp (EApp (EVar "omInsert") (EVar "b")) (EVar "False")) (EVar "acc")))) (EVar "names")) (EVar "binds"))) (DoExpr (EBinOp "+" (EApp (EApp (EVar "sumOf") (EApp (EApp (EVar "bindReads") (EVar "walk")) (EVar "inner"))) (EVar "binds")) (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "inner")) (EVar "double")) (EVar "rest")))))) (arm (PCon "CBlock" (PVar "stmts")) () (EApp (EApp (EApp (EApp (EVar "blockReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "stmts"))) (arm (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "scrut")) (EApp (EApp (EApp (EApp (EVar "armReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "arms")))) (arm (PCon "CMatch" (PVar "scrut") (PVar "arms")) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "scrut")) (EApp (EApp (EApp (EApp (EVar "armReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "arms")))) (arm (PCon "CLam" (PVar "pats") (PVar "body")) () (EApp (EApp (EApp (EVar "captureReads") (EVar "walk")) (EApp (EApp (EVar "bindAll") (EVar "pats")) (EVar "names"))) (EVar "body"))) (arm (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "names"))))) (EApp (EApp (EApp (EApp (EVar "argumentReads") (EVar "walk")) (EVar "names")) (EApp (EApp (EFieldAccess (EVar "walk") "argReads") (EVar "f")) (EApp (EMethodRef "length") (EVar "args")))) (EVar "args"))) (arm (PCon "CApp" (PVar "head") (PVar "args") PWild) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "head")) (EApp (EApp (EApp (EApp (EVar "argumentReads") (EVar "walk")) (EVar "names")) (EListLit)) (EVar "args")))) (arm (PCon "CStatic" (PVar "x")) () (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "x"))) (arm (POr (PCon "CTuple" (PVar "xs")) (PCon "CList" (PVar "xs")) (PCon "CArray" (PVar "xs"))) () (EApp (EApp (EVar "sumOf") (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False"))) (EVar "xs"))) (arm (PCon "CRecord" PWild (PVar "fields")) () (EApp (EApp (EVar "sumOf") (EApp (EApp (EVar "fieldReads") (EVar "walk")) (EVar "names"))) (EVar "fields"))) (arm (PCon "CFieldAccess" (PVar "x") PWild PWild PWild) () (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x"))) (arm (PCon "CRecordUpdate" PWild (PVar "x") (PVar "fields")) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x")) (EApp (EApp (EVar "sumOf") (EApp (EApp (EVar "fieldReads") (EVar "walk")) (EVar "names"))) (EVar "fields")))) (arm (PCon "CVariantUpdate" PWild (PVar "x") (PVar "fields")) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x")) (EApp (EApp (EVar "sumOf") (EApp (EApp (EVar "fieldReads") (EVar "walk")) (EVar "names"))) (EVar "fields")))) (arm (POr (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild) (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "hi")))))))))
(DTypeSig false "sumOf" (TyFun (TyFun (TyVar "a") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int"))))
(DFunDef false "sumOf" ((PVar "f") (PVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "x")) (EBinOp "+" (EVar "n") (EApp (EVar "f") (EVar "x"))))) (ELit (LInt 0))) (EVar "xs")))
(DTypeSig false "bindAll" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Locals") (TyCon "Locals"))))
(DFunDef false "bindAll" ((PVar "pats") (PVar "names")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "False")) (EVar "acc")))) (EVar "names")) (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))))
(DTypeSig false "fieldReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "CField") (TyCon "Int")))))
(DFunDef false "fieldReads" ((PVar "walk") (PVar "names") (PCon "CField" PWild PWild (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x")))
(DTypeSig false "argumentReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Int"))))))
(DFunDef false "argumentReads" (PWild PWild PWild (PList)) (ELit (LInt 0)))
(DFunDef false "argumentReads" ((PVar "walk") (PVar "names") (PCons (PVar "double") (PVar "doubles")) (PCons (PVar "x") (PVar "xs"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "argumentReads") (EVar "walk")) (EVar "names")) (EVar "doubles")) (EVar "xs"))))
(DFunDef false "argumentReads" ((PVar "walk") (PVar "names") (PList) (PCons (PVar "x") (PVar "xs"))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "argumentReads") (EVar "walk")) (EVar "names")) (EListLit)) (EVar "xs"))))
(DTypeSig false "captureReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "captureReads" ((PVar "walk") (PVar "names") (PVar "body")) (EBlock (DoLet false false (PVar "outside") (EUnOp "!" (EFieldAccess (EVar "walk") "seenDouble"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "walk") "seenDouble")) (EVar "False"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "body"))) (DoLet false false (PVar "captured") (EBinOp "||" (EBinOp ">" (EVar "words") (ELit (LInt 0))) (EUnOp "!" (EFieldAccess (EVar "walk") "seenDouble")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "walk") "seenDouble")) (EVar "outside"))) (DoExpr (EIf (EVar "captured") (ELit (LInt 1)) (ELit (LInt 0))))))
(DTypeSig false "bindReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "CBind") (TyCon "Int")))))
(DFunDef false "bindReads" ((PVar "walk") (PVar "names") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EMatch (EVar "clauses") (arm (PList (PCon "CClause" (PList) (PVar "rhs"))) () (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "rhs"))) (arm PWild () (EApp (EApp (EMethodRef "min") (ELit (LInt 1))) (EApp (EApp (EVar "sumOf") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "captureReads") (EVar "walk")) (EApp (EApp (EVar "bindAll") (EVar "pats")) (EVar "names"))) (EVar "body")))) (EVar "clauses"))))))
(DTypeSig false "letReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyTuple (TyCon "Int") (TyCon "Locals"))))))))
(DFunDef false "letReads" ((PVar "walk") (PVar "names") (PVar "recursive") (PVar "pat") (PVar "rhs")) (EMatch (ETuple (EVar "pat") (EVar "rhs")) (arm (PTuple (PCon "PVar" (PVar "x") PWild PWild) (PCon "CVar" (PVar "y") PWild)) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "recursive")) (EApp (EApp (EVar "holdsFloat") (EVar "names")) (EVar "y"))))) (ETuple (ELit (LInt 0)) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "True")) (EVar "names")))) (arm PWild () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindAll") (EListLit (EVar "pat"))) (EVar "names"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EIf (EVar "recursive") (EVar "inner") (EVar "names"))) (EVar "False")) (EVar "rhs")) (EVar "inner")))))))
(DTypeSig false "blockReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Int"))))))
(DFunDef false "blockReads" ((PVar "walk") (PVar "names0") (PVar "double")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit (LInt 0))) (clause ((PVar "names") (PList (PCon "CSExpr" (PVar "x")))) (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "x"))) (clause ((PVar "names") (PCons (PVar "stmt") (PVar "rest"))) (EIf (EBinOp "<" (EUnOp "!" (EFieldAccess (EVar "walk") "left")) (ELit (LInt 0))) (ELit (LInt 2)) (EMatch (EVar "stmt") (arm (PCon "CSExpr" (PVar "x")) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x")) (EApp (EApp (EVar "go") (EVar "names")) (EVar "rest")))) (arm (PCon "CSLet" (PVar "recursive") (PVar "pat") (PVar "rhs")) () (EBlock (DoLet false false (PTuple (PVar "n") (PVar "inner")) (EApp (EApp (EApp (EApp (EApp (EVar "letReads") (EVar "walk")) (EVar "names")) (EVar "recursive")) (EVar "pat")) (EVar "rhs"))) (DoExpr (EBinOp "+" (EVar "n") (EApp (EApp (EVar "go") (EVar "inner")) (EVar "rest")))))) (arm (PCon "CSAssign" (PVar "x") (PVar "rhs")) () (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "rhs")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "False")) (EVar "names"))) (EVar "rest"))))))))) (EApp (EVar "go") (EVar "names0"))))
(DTypeSig false "armReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Int"))))))
(DFunDef false "armReads" ((PVar "walk") (PVar "names") (PVar "double") (PVar "arms")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "most") (PVar "arm")) (EApp (EApp (EMethodRef "max") (EVar "most")) (EApp (EApp (EApp (EApp (EVar "oneArmReads") (EVar "walk")) (EVar "names")) (EVar "double")) (EVar "arm"))))) (ELit (LInt 0))) (EVar "arms")))
(DTypeSig false "oneArmReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyCon "Bool") (TyFun (TyCon "CArm") (TyCon "Int"))))))
(DFunDef false "oneArmReads" ((PVar "walk") (PVar "names") (PVar "double") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "n") (PVar "inner")) (EApp (EApp (EApp (EVar "guardReads") (EVar "walk")) (EApp (EApp (EVar "bindAll") (EListLit (EVar "pat"))) (EVar "names"))) (EVar "guards"))) (DoExpr (EBinOp "+" (EVar "n") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "inner")) (EVar "double")) (EVar "body"))))))
(DFunDef false "oneArmReads" ((PVar "walk") (PVar "names") PWild (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "guardReads") (EVar "walk")) (EApp (EApp (EVar "bindAll") (EListLit (EVar "pat"))) (EVar "names"))) (EVar "guards"))))
(DTypeSig false "guardReads" (TyFun (TyCon "Walk") (TyFun (TyCon "Locals") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyCon "Int") (TyCon "Locals"))))))
(DFunDef false "guardReads" (PWild (PVar "names") (PList)) (ETuple (ELit (LInt 0)) (EVar "names")))
(DFunDef false "guardReads" ((PVar "walk") (PVar "names") (PCons (PCon "CGBool" (PVar "x")) (PVar "rest"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x"))) (DoLet false false (PTuple (PVar "m") (PVar "inner")) (EApp (EApp (EApp (EVar "guardReads") (EVar "walk")) (EVar "names")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "+" (EVar "n") (EVar "m")) (EVar "inner")))))
(DFunDef false "guardReads" ((PVar "walk") (PVar "names") (PCons (PCon "CGBind" (PVar "pat") (PVar "x")) (PVar "rest"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EApp (EApp (EVar "wordReads") (EVar "walk")) (EVar "names")) (EVar "False")) (EVar "x"))) (DoLet false false (PTuple (PVar "m") (PVar "inner")) (EApp (EApp (EApp (EVar "guardReads") (EVar "walk")) (EApp (EApp (EVar "bindAll") (EListLit (EVar "pat"))) (EVar "names"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "+" (EVar "n") (EVar "m")) (EVar "inner")))))
