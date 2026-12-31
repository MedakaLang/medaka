# META
source_lines=182
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer_spans.mdk — the source lines a node covers, which place comments and
-- blank lines, and the lines its layout units start and end at.

import array.{partitionPoint}
import frontend.ast.{
  firstTyLoc, Loc(..), Pat(..), RecPatField(..), Guard(..), Arm(..), DoStmt(..),
  GuardArm(..), FunClause(..), LetBind(..), Expr(..)
}
import frontend.ast_walk.{childExprs}
import list.{sortBy}

-- Where a node stands, from the `ELoc`/pattern locations inside it; all zero when it
-- carries none.
public export data Span = Span {
  startLine : Int,
  startCol : Int,
  endLine : Int,
  endCol : Int,
}

export
noSpan : Span
noSpan = Span 0 0 0 0

export
mergeSpan : Span -> Span -> Span
mergeSpan (a@(Span a1 c1 b1 d1)) (b@(Span a2 c2 b2 d2))
  | a1 == 0 = b
  | a2 == 0 = a
  | otherwise = match earliest (a1, c1) (a2, c2)
    (sl, sc) => match latest (b1, d1) (b2, d2)
      (el, ec) => Span sl sc el ec

earliest : (Int, Int) -> (Int, Int) -> (Int, Int)
earliest (l1, c1) (l2, c2) =
  if l1 < l2 || l1 == l2 && c1 <= c2 then (l1, c1) else (l2, c2)

latest : (Int, Int) -> (Int, Int) -> (Int, Int)
latest (l1, c1) (l2, c2) =
  if l1 > l2 || l1 == l2 && c1 >= c2 then (l1, c1) else (l2, c2)

export
spansOf : (a -> Span) -> List a -> Span
spansOf _ [] = noSpan
spansOf f [x] = f x
spansOf f (x :: xs) = mergeSpan (f x) (spansOf f xs)

export
locSpan : Loc -> Span
locSpan (Loc _ sl sc el ec) = Span sl sc el ec

-- A node whose children include patterns merges their spans too; any other
-- node spans its sub-expressions.
export
exprSpan : Expr -> Span
exprSpan (ELoc l _) = locSpan l
exprSpan (ELam pats body) = mergeSpan (spansOf patSpan pats) (exprSpan body)
exprSpan (ELet _ _ p rhs body) =
  mergeSpan (patSpan p) (mergeSpan (exprSpan rhs) (exprSpan body))
exprSpan (EMatch sc arms) = mergeSpan (exprSpan sc) (spansOf armSpan arms)
exprSpan (ELetGroup binds body) =
  mergeSpan (spansOf letBindSpan binds) (exprSpan body)
exprSpan (EBlock stmts) = spansOf stmtSpan stmts
exprSpan (EDo _ stmts) = spansOf stmtSpan stmts
exprSpan (EGuards arms) = spansOf guardArmSpan arms
exprSpan e = spansOf exprSpan (childExprs e)

export
kvSpan : (Expr, Expr) -> Span
kvSpan (k, v) = mergeSpan (exprSpan k) (exprSpan v)

letBindSpan : LetBind -> Span
letBindSpan (LetBind _ clauses _ _) = spansOf clauseSpan clauses

export
clauseSpan : FunClause -> Span
clauseSpan (FunClause pats body) =
  mergeSpan (spansOf patSpan pats) (exprSpan body)

export
patSpan : Pat -> Span
patSpan (PVar _ l _) = locSpan l
patSpan (PAs _ l _ p) = mergeSpan (locSpan l) (patSpan p)
patSpan (PCon _ _ ps) = spansOf patSpan ps
patSpan (PCons a b) = mergeSpan (patSpan a) (patSpan b)
patSpan (PTuple ps) = spansOf patSpan ps
patSpan (PList ps) = spansOf patSpan ps
patSpan (PRec _ _ fs _) = spansOf recPatFieldSpan fs
patSpan (POr ps) = spansOf patSpan ps
patSpan (PLoc _ p) = patSpan p
patSpan (PAnn p t) = match firstTyLoc t
  Some l => mergeSpan (patSpan p) (locSpan l)
  None => patSpan p
patSpan _ = noSpan

recPatFieldSpan : RecPatField -> Span
recPatFieldSpan (RecPatField _ l _ q) = match q
  Some p => mergeSpan (locSpan l) (patSpan p)
  None => locSpan l

guardSpan : Guard -> Span
guardSpan (GBool e) = exprSpan e
guardSpan (GBind p e) = mergeSpan (patSpan p) (exprSpan e)

export
armSpan : Arm -> Span
armSpan (Arm p gs body) =
  mergeSpan (patSpan p) (mergeSpan (spansOf guardSpan gs) (exprSpan body))

export
guardArmSpan : GuardArm -> Span
guardArmSpan (GuardArm gs body) =
  mergeSpan (spansOf guardSpan gs) (exprSpan body)

export
stmtSpan : DoStmt -> Span
stmtSpan (DoExpr e) = exprSpan e
stmtSpan (DoBind p e) = mergeSpan (patSpan p) (exprSpan e)
stmtSpan (DoLet _ _ p e _) = mergeSpan (patSpan p) (exprSpan e)
stmtSpan (DoAssign _ e) = exprSpan e

export
cmpPos : (Int, Int) -> (Int, Int) -> Ordering
cmpPos (l1, c1) (l2, c2) = if l1 == l2 then compare c1 c2 else compare l1 l2

-- number of entries strictly before (line, col)
export
posLowerBound : Array (Int, Int) -> Int -> Int -> Int
posLowerBound arr line col =
  partitionPoint ((l, c) => l < line || l == line && c < col) arr

-- Where the parser saw each layout unit start, sorted by (kind, line, column).  The AST
-- does not always carry a unit's first token (a bare constructor pattern, a `let`
-- keyword, a method name): the latest start of its kind at or before the first token it
-- does carry is the unit's.  The kinds are 0 an arm, 1 a statement, 2 an impl method, 3 a
-- where-clause, 4 a record field, 5 the `where` keyword of a declaration, and 6 the last
-- token of an interface member's signature.  Sorted, so that finding one for each unit of
-- a file is not quadratic.
unitStartsRef : Ref (Array (Int, Int, Int))
unitStartsRef = Ref (arrayFromList [])

export
setUnitStarts : List (Int, Int, Int) -> Unit
setUnitStarts ps = unitStartsRef := arrayFromList (sortBy cmpUnit ps)

cmpUnit : (Int, Int, Int) -> (Int, Int, Int) -> Ordering
cmpUnit (k1, l1, c1) (k2, l2, c2) =
  if k1 /= k2 then compare k1 k2 else cmpPos (l1, c1) (l2, c2)

-- number of entries at or before (kind, line, col)
unitUpperBound : Array (Int, Int, Int) -> (Int, Int, Int) -> Int
unitUpperBound arr (kind, line, col) =
  partitionPoint
    ((k, l, c) => k < kind || k == kind && (l < line || l == line && c <= col))
    arr

-- the latest recorded unit start of `kind` at or before (line, col); (line,
-- col) itself when none is recorded (or the unit carries no location at all)
export
unitStartAt : Int -> Int -> Int -> (Int, Int)
unitStartAt kind line col =
  if line == 0 then
    (0, 0)
  else
    let arr = !unitStartsRef
    let i = unitUpperBound arr (kind, line, col)
    if i == 0 then
      (line, col)
    else match arr[i - 1]
      (k, l, c) => if k == kind then (l, c) else (line, col)

-- the first recorded position of `kind` at or after (line, col), and (line, col)
-- itself when there is none
export
unitEndAfter : Int -> Int -> Int -> (Int, Int)
unitEndAfter kind line col =
  let arr = !unitStartsRef
  let i = unitUpperBound arr (kind, line, col - 1)
  if i >= arrayLength arr then
    (line, col)
  else match arr[i]
    (k, l, c) => if k == kind then (l, c) else (line, col)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "partitionPoint" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "firstTyLoc" false) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "GuardArm" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("list") ((mem "sortBy" false))))
(DData Public "Span" () ((variant "Span" (ConNamed (field "startLine" (TyCon "Int")) (field "startCol" (TyCon "Int")) (field "endLine" (TyCon "Int")) (field "endCol" (TyCon "Int"))))) ())
(DTypeSig true "noSpan" (TyCon "Span"))
(DFunDef false "noSpan" () (EApp (EApp (EApp (EApp (EVar "Span") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "mergeSpan" (TyFun (TyCon "Span") (TyFun (TyCon "Span") (TyCon "Span"))))
(DFunDef false "mergeSpan" ((PAs "a" (PCon "Span" (PVar "a1") (PVar "c1") (PVar "b1") (PVar "d1"))) (PAs "b" (PCon "Span" (PVar "a2") (PVar "c2") (PVar "b2") (PVar "d2")))) (EIf (EBinOp "==" (EVar "a1") (ELit (LInt 0))) (EVar "b") (EIf (EBinOp "==" (EVar "a2") (ELit (LInt 0))) (EVar "a") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "earliest") (ETuple (EVar "a1") (EVar "c1"))) (ETuple (EVar "a2") (EVar "c2"))) (arm (PTuple (PVar "sl") (PVar "sc")) () (EMatch (EApp (EApp (EVar "latest") (ETuple (EVar "b1") (EVar "d1"))) (ETuple (EVar "b2") (EVar "d2"))) (arm (PTuple (PVar "el") (PVar "ec")) () (EApp (EApp (EApp (EApp (EVar "Span") (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "earliest" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "earliest" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "l1") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "<=" (EVar "c1") (EVar "c2")))) (ETuple (EVar "l1") (EVar "c1")) (ETuple (EVar "l2") (EVar "c2"))))
(DTypeSig false "latest" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "latest" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "||" (EBinOp ">" (EVar "l1") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp ">=" (EVar "c1") (EVar "c2")))) (ETuple (EVar "l1") (EVar "c1")) (ETuple (EVar "l2") (EVar "c2"))))
(DTypeSig true "spansOf" (TyFun (TyFun (TyVar "a") (TyCon "Span")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Span"))))
(DFunDef false "spansOf" (PWild (PList)) (EVar "noSpan"))
(DFunDef false "spansOf" ((PVar "f") (PList (PVar "x"))) (EApp (EVar "f") (EVar "x")))
(DFunDef false "spansOf" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "f") (EVar "x"))) (EApp (EApp (EVar "spansOf") (EVar "f")) (EVar "xs"))))
(DTypeSig true "locSpan" (TyFun (TyCon "Loc") (TyCon "Span")))
(DFunDef false "locSpan" ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EVar "Span") (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))
(DTypeSig true "exprSpan" (TyFun (TyCon "Expr") (TyCon "Span")))
(DFunDef false "exprSpan" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "locSpan") (EVar "l")))
(DFunDef false "exprSpan" ((PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DFunDef false "exprSpan" ((PCon "ELet" PWild PWild (PVar "p") (PVar "rhs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "rhs"))) (EApp (EVar "exprSpan") (EVar "body")))))
(DFunDef false "exprSpan" ((PCon "EMatch" (PVar "sc") (PVar "arms"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "sc"))) (EApp (EApp (EVar "spansOf") (EVar "armSpan")) (EVar "arms"))))
(DFunDef false "exprSpan" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "letBindSpan")) (EVar "binds"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DFunDef false "exprSpan" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "spansOf") (EVar "stmtSpan")) (EVar "stmts")))
(DFunDef false "exprSpan" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "spansOf") (EVar "stmtSpan")) (EVar "stmts")))
(DFunDef false "exprSpan" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "spansOf") (EVar "guardArmSpan")) (EVar "arms")))
(DFunDef false "exprSpan" ((PVar "e")) (EApp (EApp (EVar "spansOf") (EVar "exprSpan")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig true "kvSpan" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Span")))
(DFunDef false "kvSpan" ((PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "k"))) (EApp (EVar "exprSpan") (EVar "v"))))
(DTypeSig false "letBindSpan" (TyFun (TyCon "LetBind") (TyCon "Span")))
(DFunDef false "letBindSpan" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "spansOf") (EVar "clauseSpan")) (EVar "clauses")))
(DTypeSig true "clauseSpan" (TyFun (TyCon "FunClause") (TyCon "Span")))
(DFunDef false "clauseSpan" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DTypeSig true "patSpan" (TyFun (TyCon "Pat") (TyCon "Span")))
(DFunDef false "patSpan" ((PCon "PVar" PWild (PVar "l") PWild)) (EApp (EVar "locSpan") (EVar "l")))
(DFunDef false "patSpan" ((PCon "PAs" PWild (PVar "l") PWild (PVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "locSpan") (EVar "l"))) (EApp (EVar "patSpan") (EVar "p"))))
(DFunDef false "patSpan" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "a"))) (EApp (EVar "patSpan") (EVar "b"))))
(DFunDef false "patSpan" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PRec" PWild PWild (PVar "fs") PWild)) (EApp (EApp (EVar "spansOf") (EVar "recPatFieldSpan")) (EVar "fs")))
(DFunDef false "patSpan" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "patSpan") (EVar "p")))
(DFunDef false "patSpan" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EMatch (EApp (EVar "firstTyLoc") (EVar "t")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "locSpan") (EVar "l")))) (arm (PCon "None") () (EApp (EVar "patSpan") (EVar "p")))))
(DFunDef false "patSpan" (PWild) (EVar "noSpan"))
(DTypeSig false "recPatFieldSpan" (TyFun (TyCon "RecPatField") (TyCon "Span")))
(DFunDef false "recPatFieldSpan" ((PCon "RecPatField" PWild (PVar "l") PWild (PVar "q"))) (EMatch (EVar "q") (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "mergeSpan") (EApp (EVar "locSpan") (EVar "l"))) (EApp (EVar "patSpan") (EVar "p")))) (arm (PCon "None") () (EApp (EVar "locSpan") (EVar "l")))))
(DTypeSig false "guardSpan" (TyFun (TyCon "Guard") (TyCon "Span")))
(DFunDef false "guardSpan" ((PCon "GBool" (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DFunDef false "guardSpan" ((PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DTypeSig true "armSpan" (TyFun (TyCon "Arm") (TyCon "Span")))
(DFunDef false "armSpan" ((PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "guardSpan")) (EVar "gs"))) (EApp (EVar "exprSpan") (EVar "body")))))
(DTypeSig true "guardArmSpan" (TyFun (TyCon "GuardArm") (TyCon "Span")))
(DFunDef false "guardArmSpan" ((PCon "GuardArm" (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "guardSpan")) (EVar "gs"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DTypeSig true "stmtSpan" (TyFun (TyCon "DoStmt") (TyCon "Span")))
(DFunDef false "stmtSpan" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DFunDef false "stmtSpan" ((PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DFunDef false "stmtSpan" ((PCon "DoLet" PWild PWild (PVar "p") (PVar "e") PWild)) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DFunDef false "stmtSpan" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DTypeSig true "cmpPos" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Ordering"))))
(DFunDef false "cmpPos" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "==" (EVar "l1") (EVar "l2")) (EApp (EApp (EVar "compare") (EVar "c1")) (EVar "c2")) (EApp (EApp (EVar "compare") (EVar "l1")) (EVar "l2"))))
(DTypeSig true "posLowerBound" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "posLowerBound" ((PVar "arr") (PVar "line") (PVar "col")) (EApp (EApp (EVar "partitionPoint") (ELam ((PTuple (PVar "l") (PVar "c"))) (EBinOp "||" (EBinOp "<" (EVar "l") (EVar "line")) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "<" (EVar "c") (EVar "col")))))) (EVar "arr")))
(DTypeSig false "unitStartsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "unitStartsRef" () (EApp (EVar "Ref") (EApp (EVar "arrayFromList") (EListLit))))
(DTypeSig true "setUnitStarts" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Unit")))
(DFunDef false "setUnitStarts" ((PVar "ps")) (EApp (EApp (EVar "$setRef") (EVar "unitStartsRef")) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "sortBy") (EVar "cmpUnit")) (EVar "ps")))))
(DTypeSig false "cmpUnit" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Ordering"))))
(DFunDef false "cmpUnit" ((PTuple (PVar "k1") (PVar "l1") (PVar "c1")) (PTuple (PVar "k2") (PVar "l2") (PVar "c2"))) (EIf (EBinOp "/=" (EVar "k1") (EVar "k2")) (EApp (EApp (EVar "compare") (EVar "k1")) (EVar "k2")) (EApp (EApp (EVar "cmpPos") (ETuple (EVar "l1") (EVar "c1"))) (ETuple (EVar "l2") (EVar "c2")))))
(DTypeSig false "unitUpperBound" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "unitUpperBound" ((PVar "arr") (PTuple (PVar "kind") (PVar "line") (PVar "col"))) (EApp (EApp (EVar "partitionPoint") (ELam ((PTuple (PVar "k") (PVar "l") (PVar "c"))) (EBinOp "||" (EBinOp "<" (EVar "k") (EVar "kind")) (EBinOp "&&" (EBinOp "==" (EVar "k") (EVar "kind")) (EBinOp "||" (EBinOp "<" (EVar "l") (EVar "line")) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "<=" (EVar "c") (EVar "col")))))))) (EVar "arr")))
(DTypeSig true "unitStartAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unitStartAt" ((PVar "kind") (PVar "line") (PVar "col")) (EIf (EBinOp "==" (EVar "line") (ELit (LInt 0))) (ETuple (ELit (LInt 0)) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "unitStartsRef"))) (DoLet false false (PVar "i") (EApp (EApp (EVar "unitUpperBound") (EVar "arr")) (ETuple (EVar "kind") (EVar "line") (EVar "col")))) (DoExpr (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (ETuple (EVar "line") (EVar "col")) (EMatch (EApp (EApp (EVar "$core.index") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (arm (PTuple (PVar "k") (PVar "l") (PVar "c")) () (EIf (EBinOp "==" (EVar "k") (EVar "kind")) (ETuple (EVar "l") (EVar "c")) (ETuple (EVar "line") (EVar "col"))))))))))
(DTypeSig true "unitEndAfter" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unitEndAfter" ((PVar "kind") (PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "unitStartsRef"))) (DoLet false false (PVar "i") (EApp (EApp (EVar "unitUpperBound") (EVar "arr")) (ETuple (EVar "kind") (EVar "line") (EBinOp "-" (EVar "col") (ELit (LInt 1)))))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (ETuple (EVar "line") (EVar "col")) (EMatch (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (arm (PTuple (PVar "k") (PVar "l") (PVar "c")) () (EIf (EBinOp "==" (EVar "k") (EVar "kind")) (ETuple (EVar "l") (EVar "c")) (ETuple (EVar "line") (EVar "col")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "partitionPoint" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "firstTyLoc" false) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "GuardArm" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("list") ((mem "sortBy" false))))
(DData Public "Span" () ((variant "Span" (ConNamed (field "startLine" (TyCon "Int")) (field "startCol" (TyCon "Int")) (field "endLine" (TyCon "Int")) (field "endCol" (TyCon "Int"))))) ())
(DTypeSig true "noSpan" (TyCon "Span"))
(DFunDef false "noSpan" () (EApp (EApp (EApp (EApp (EVar "Span") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "mergeSpan" (TyFun (TyCon "Span") (TyFun (TyCon "Span") (TyCon "Span"))))
(DFunDef false "mergeSpan" ((PAs "a" (PCon "Span" (PVar "a1") (PVar "c1") (PVar "b1") (PVar "d1"))) (PAs "b" (PCon "Span" (PVar "a2") (PVar "c2") (PVar "b2") (PVar "d2")))) (EIf (EBinOp "==" (EVar "a1") (ELit (LInt 0))) (EVar "b") (EIf (EBinOp "==" (EVar "a2") (ELit (LInt 0))) (EVar "a") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "earliest") (ETuple (EVar "a1") (EVar "c1"))) (ETuple (EVar "a2") (EVar "c2"))) (arm (PTuple (PVar "sl") (PVar "sc")) () (EMatch (EApp (EApp (EVar "latest") (ETuple (EVar "b1") (EVar "d1"))) (ETuple (EVar "b2") (EVar "d2"))) (arm (PTuple (PVar "el") (PVar "ec")) () (EApp (EApp (EApp (EApp (EVar "Span") (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "earliest" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "earliest" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "l1") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "<=" (EVar "c1") (EVar "c2")))) (ETuple (EVar "l1") (EVar "c1")) (ETuple (EVar "l2") (EVar "c2"))))
(DTypeSig false "latest" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "latest" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "||" (EBinOp ">" (EVar "l1") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp ">=" (EVar "c1") (EVar "c2")))) (ETuple (EVar "l1") (EVar "c1")) (ETuple (EVar "l2") (EVar "c2"))))
(DTypeSig true "spansOf" (TyFun (TyFun (TyVar "a") (TyCon "Span")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Span"))))
(DFunDef false "spansOf" (PWild (PList)) (EVar "noSpan"))
(DFunDef false "spansOf" ((PVar "f") (PList (PVar "x"))) (EApp (EVar "f") (EVar "x")))
(DFunDef false "spansOf" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "f") (EVar "x"))) (EApp (EApp (EVar "spansOf") (EVar "f")) (EVar "xs"))))
(DTypeSig true "locSpan" (TyFun (TyCon "Loc") (TyCon "Span")))
(DFunDef false "locSpan" ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EVar "Span") (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))
(DTypeSig true "exprSpan" (TyFun (TyCon "Expr") (TyCon "Span")))
(DFunDef false "exprSpan" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "locSpan") (EVar "l")))
(DFunDef false "exprSpan" ((PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DFunDef false "exprSpan" ((PCon "ELet" PWild PWild (PVar "p") (PVar "rhs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "rhs"))) (EApp (EVar "exprSpan") (EVar "body")))))
(DFunDef false "exprSpan" ((PCon "EMatch" (PVar "sc") (PVar "arms"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "sc"))) (EApp (EApp (EVar "spansOf") (EVar "armSpan")) (EVar "arms"))))
(DFunDef false "exprSpan" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "letBindSpan")) (EVar "binds"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DFunDef false "exprSpan" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "spansOf") (EVar "stmtSpan")) (EVar "stmts")))
(DFunDef false "exprSpan" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "spansOf") (EVar "stmtSpan")) (EVar "stmts")))
(DFunDef false "exprSpan" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "spansOf") (EVar "guardArmSpan")) (EVar "arms")))
(DFunDef false "exprSpan" ((PVar "e")) (EApp (EApp (EVar "spansOf") (EVar "exprSpan")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig true "kvSpan" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Span")))
(DFunDef false "kvSpan" ((PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "exprSpan") (EVar "k"))) (EApp (EVar "exprSpan") (EVar "v"))))
(DTypeSig false "letBindSpan" (TyFun (TyCon "LetBind") (TyCon "Span")))
(DFunDef false "letBindSpan" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "spansOf") (EVar "clauseSpan")) (EVar "clauses")))
(DTypeSig true "clauseSpan" (TyFun (TyCon "FunClause") (TyCon "Span")))
(DFunDef false "clauseSpan" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DTypeSig true "patSpan" (TyFun (TyCon "Pat") (TyCon "Span")))
(DFunDef false "patSpan" ((PCon "PVar" PWild (PVar "l") PWild)) (EApp (EVar "locSpan") (EVar "l")))
(DFunDef false "patSpan" ((PCon "PAs" PWild (PVar "l") PWild (PVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "locSpan") (EVar "l"))) (EApp (EVar "patSpan") (EVar "p"))))
(DFunDef false "patSpan" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "a"))) (EApp (EVar "patSpan") (EVar "b"))))
(DFunDef false "patSpan" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PRec" PWild PWild (PVar "fs") PWild)) (EApp (EApp (EVar "spansOf") (EVar "recPatFieldSpan")) (EVar "fs")))
(DFunDef false "patSpan" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "ps")))
(DFunDef false "patSpan" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "patSpan") (EVar "p")))
(DFunDef false "patSpan" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EMatch (EApp (EVar "firstTyLoc") (EVar "t")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "locSpan") (EVar "l")))) (arm (PCon "None") () (EApp (EVar "patSpan") (EVar "p")))))
(DFunDef false "patSpan" (PWild) (EVar "noSpan"))
(DTypeSig false "recPatFieldSpan" (TyFun (TyCon "RecPatField") (TyCon "Span")))
(DFunDef false "recPatFieldSpan" ((PCon "RecPatField" PWild (PVar "l") PWild (PVar "q"))) (EMatch (EVar "q") (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "mergeSpan") (EApp (EVar "locSpan") (EVar "l"))) (EApp (EVar "patSpan") (EVar "p")))) (arm (PCon "None") () (EApp (EVar "locSpan") (EVar "l")))))
(DTypeSig false "guardSpan" (TyFun (TyCon "Guard") (TyCon "Span")))
(DFunDef false "guardSpan" ((PCon "GBool" (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DFunDef false "guardSpan" ((PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DTypeSig true "armSpan" (TyFun (TyCon "Arm") (TyCon "Span")))
(DFunDef false "armSpan" ((PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "guardSpan")) (EVar "gs"))) (EApp (EVar "exprSpan") (EVar "body")))))
(DTypeSig true "guardArmSpan" (TyFun (TyCon "GuardArm") (TyCon "Span")))
(DFunDef false "guardArmSpan" ((PCon "GuardArm" (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "guardSpan")) (EVar "gs"))) (EApp (EVar "exprSpan") (EVar "body"))))
(DTypeSig true "stmtSpan" (TyFun (TyCon "DoStmt") (TyCon "Span")))
(DFunDef false "stmtSpan" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DFunDef false "stmtSpan" ((PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DFunDef false "stmtSpan" ((PCon "DoLet" PWild PWild (PVar "p") (PVar "e") PWild)) (EApp (EApp (EVar "mergeSpan") (EApp (EVar "patSpan") (EVar "p"))) (EApp (EVar "exprSpan") (EVar "e"))))
(DFunDef false "stmtSpan" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "exprSpan") (EVar "e")))
(DTypeSig true "cmpPos" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Ordering"))))
(DFunDef false "cmpPos" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EIf (EBinOp "==" (EVar "l1") (EVar "l2")) (EApp (EApp (EMethodRef "compare") (EVar "c1")) (EVar "c2")) (EApp (EApp (EMethodRef "compare") (EVar "l1")) (EVar "l2"))))
(DTypeSig true "posLowerBound" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "posLowerBound" ((PVar "arr") (PVar "line") (PVar "col")) (EApp (EApp (EVar "partitionPoint") (ELam ((PTuple (PVar "l") (PVar "c"))) (EBinOp "||" (EBinOp "<" (EVar "l") (EVar "line")) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "<" (EVar "c") (EVar "col")))))) (EVar "arr")))
(DTypeSig false "unitStartsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "unitStartsRef" () (EApp (EVar "Ref") (EApp (EVar "arrayFromList") (EListLit))))
(DTypeSig true "setUnitStarts" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Unit")))
(DFunDef false "setUnitStarts" ((PVar "ps")) (EApp (EApp (EVar "$setRef") (EVar "unitStartsRef")) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "sortBy") (EVar "cmpUnit")) (EVar "ps")))))
(DTypeSig false "cmpUnit" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Ordering"))))
(DFunDef false "cmpUnit" ((PTuple (PVar "k1") (PVar "l1") (PVar "c1")) (PTuple (PVar "k2") (PVar "l2") (PVar "c2"))) (EIf (EBinOp "/=" (EVar "k1") (EVar "k2")) (EApp (EApp (EMethodRef "compare") (EVar "k1")) (EVar "k2")) (EApp (EApp (EVar "cmpPos") (ETuple (EVar "l1") (EVar "c1"))) (ETuple (EVar "l2") (EVar "c2")))))
(DTypeSig false "unitUpperBound" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "unitUpperBound" ((PVar "arr") (PTuple (PVar "kind") (PVar "line") (PVar "col"))) (EApp (EApp (EVar "partitionPoint") (ELam ((PTuple (PVar "k") (PVar "l") (PVar "c"))) (EBinOp "||" (EBinOp "<" (EVar "k") (EVar "kind")) (EBinOp "&&" (EBinOp "==" (EVar "k") (EVar "kind")) (EBinOp "||" (EBinOp "<" (EVar "l") (EVar "line")) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "<=" (EVar "c") (EVar "col")))))))) (EVar "arr")))
(DTypeSig true "unitStartAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unitStartAt" ((PVar "kind") (PVar "line") (PVar "col")) (EIf (EBinOp "==" (EVar "line") (ELit (LInt 0))) (ETuple (ELit (LInt 0)) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "unitStartsRef"))) (DoLet false false (PVar "i") (EApp (EApp (EVar "unitUpperBound") (EVar "arr")) (ETuple (EVar "kind") (EVar "line") (EVar "col")))) (DoExpr (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (ETuple (EVar "line") (EVar "col")) (EMatch (EApp (EApp (EVar "$core.index") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (arm (PTuple (PVar "k") (PVar "l") (PVar "c")) () (EIf (EBinOp "==" (EVar "k") (EVar "kind")) (ETuple (EVar "l") (EVar "c")) (ETuple (EVar "line") (EVar "col"))))))))))
(DTypeSig true "unitEndAfter" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unitEndAfter" ((PVar "kind") (PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "unitStartsRef"))) (DoLet false false (PVar "i") (EApp (EApp (EVar "unitUpperBound") (EVar "arr")) (ETuple (EVar "kind") (EVar "line") (EBinOp "-" (EVar "col") (ELit (LInt 1)))))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (ETuple (EVar "line") (EVar "col")) (EMatch (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (arm (PTuple (PVar "k") (PVar "l") (PVar "c")) () (EIf (EBinOp "==" (EVar "k") (EVar "kind")) (ETuple (EVar "l") (EVar "c")) (ETuple (EVar "line") (EVar "col")))))))))
