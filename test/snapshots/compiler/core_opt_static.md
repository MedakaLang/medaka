# META
source_lines=91
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/core_opt_static.mdk — mark the immutable constant data in Core IR.
--
-- `markStaticData` wraps each maximal constant data NODE in `CStatic`.  The marker
-- changes no meaning: every engine evaluates `CStatic e` as `e`.  It records that
-- `e` is closed, effect-free and immutable, so a later stage may build the value
-- once instead of at each evaluation.
--
-- Data is a leaf, or a constructor application, tuple, non-empty list, `::` or
-- record whose children are all data.  A leaf is a small Int, Char, Unit, String,
-- or 64-bit literal, a nullary constructor, or `[]`.  A constructor is recognised
-- by its declared arity, never by its spelling.  `Ref` is a constructor that
-- allocates mutable state, so it is never data; neither is an array, a float, a
-- negation, a method call (a negative I64 and a polymorphic literal are method
-- calls), a lambda, or any read of a local.

import ir.core_ir.{CExpr(..), CField(..), CProgram}
import ir.core_walk.{fieldExpr, rewriteProgram}
import ir.constructor_facts.{ConstructorFacts, declaredCtorArity}
import frontend.ast.{Lit(..)}

-- Wrap every maximal constant data node of the program in `CStatic`.
export
markStaticData : ConstructorFacts -> CProgram -> CProgram
markStaticData facts = rewriteProgram (markNode facts)

-- Whether [e] is constant data, a leaf included.  A marked node is the data it
-- wraps.
export
isStaticData : ConstructorFacts -> CExpr -> Bool
isStaticData facts (CStatic e) = isStaticData facts e
isStaticData facts e =
  isStaticLeaf facts e
    || (match dataChildren facts e
      Some kids => all (isStaticData facts) kids
      None => False)

-- A bottom-up step: the children are already marked, so a node is data when each
-- child is a leaf or a marked node.  It then takes the marker, and its children
-- give theirs up so that no marker nests.
markNode : ConstructorFacts -> CExpr -> CExpr
markNode facts e = match dataChildren facts e
  Some kids =>
    if all (isMarkedOrLeaf facts) kids then CStatic (mapKids unmark e) else e
  None => e

isMarkedOrLeaf : ConstructorFacts -> CExpr -> Bool
isMarkedOrLeaf _ (CStatic _) = True
isMarkedOrLeaf facts e = isStaticLeaf facts e

unmark : CExpr -> CExpr
unmark (CStatic e) = e
unmark e = e

isStaticLeaf : ConstructorFacts -> CExpr -> Bool
isStaticLeaf _ (CLit l) = isStaticLit l
isStaticLeaf facts (CVar c _) = isDataCtor facts c 0
isStaticLeaf _ (CList []) = True
isStaticLeaf _ _ = False

isStaticLit : Lit -> Bool
isStaticLit (LInt n) = n > -1073741824 && n < 1073741824
isStaticLit (LChar _) = True
isStaticLit LUnit = True
isStaticLit (LString _) = True
isStaticLit (LU64 _ _) = True
isStaticLit (LI64 _ _) = True
isStaticLit (LFloat _ | LByte _ | LBool _) = False

-- [c] is a constructor of arity [n] that builds immutable data.
isDataCtor : ConstructorFacts -> String -> Int -> Bool
isDataCtor facts c n = c /= "Ref" && declaredCtorArity facts c == Some n

-- The children of a node that is data when they all are.
dataChildren : ConstructorFacts -> CExpr -> Option (List CExpr)
dataChildren facts (CApp (CVar c _) args _) =
  if isDataCtor facts c (length args) then Some args else None
dataChildren _ (CTuple es) = Some es
dataChildren _ (CList (e :: es)) = Some (e :: es)
dataChildren _ (CBinPrim "::" l r _ _) = Some [l, r]
dataChildren _ (CRecord _ fields) = Some (map fieldExpr fields)
dataChildren _ _ = None

-- [f] on each child of a data node.
mapKids : (CExpr -> CExpr) -> CExpr -> CExpr
mapKids f (CApp h args site) = CApp h (map f args) site
mapKids f (CTuple es) = CTuple (map f es)
mapKids f (CList es) = CList (map f es)
mapKids f (CBinPrim op l r tag site) = CBinPrim op (f l) (f r) tag site
mapKids f (CRecord name fields) =
  CRecord name (map ((CField k o e) => CField k o (f e)) fields)
mapKids _ e = e
# DESUGAR
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CField" true) (mem "CProgram" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "fieldExpr" false) (mem "rewriteProgram" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DTypeSig true "markStaticData" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "markStaticData" ((PVar "facts")) (EApp (EVar "rewriteProgram") (EApp (EVar "markNode") (EVar "facts"))))
(DTypeSig true "isStaticData" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isStaticData" ((PVar "facts") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "isStaticData") (EVar "facts")) (EVar "e")))
(DFunDef false "isStaticData" ((PVar "facts") (PVar "e")) (EBinOp "||" (EApp (EApp (EVar "isStaticLeaf") (EVar "facts")) (EVar "e")) (EMatch (EApp (EApp (EVar "dataChildren") (EVar "facts")) (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EVar "all") (EApp (EVar "isStaticData") (EVar "facts"))) (EVar "kids"))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "markNode" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "markNode" ((PVar "facts") (PVar "e")) (EMatch (EApp (EApp (EVar "dataChildren") (EVar "facts")) (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EIf (EApp (EApp (EVar "all") (EApp (EVar "isMarkedOrLeaf") (EVar "facts"))) (EVar "kids")) (EApp (EVar "CStatic") (EApp (EApp (EVar "mapKids") (EVar "unmark")) (EVar "e"))) (EVar "e"))) (arm (PCon "None") () (EVar "e"))))
(DTypeSig false "isMarkedOrLeaf" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isMarkedOrLeaf" (PWild (PCon "CStatic" PWild)) (EVar "True"))
(DFunDef false "isMarkedOrLeaf" ((PVar "facts") (PVar "e")) (EApp (EApp (EVar "isStaticLeaf") (EVar "facts")) (EVar "e")))
(DTypeSig false "unmark" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "unmark" ((PCon "CStatic" (PVar "e"))) (EVar "e"))
(DFunDef false "unmark" ((PVar "e")) (EVar "e"))
(DTypeSig false "isStaticLeaf" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isStaticLeaf" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "isStaticLit") (EVar "l")))
(DFunDef false "isStaticLeaf" ((PVar "facts") (PCon "CVar" (PVar "c") PWild)) (EApp (EApp (EApp (EVar "isDataCtor") (EVar "facts")) (EVar "c")) (ELit (LInt 0))))
(DFunDef false "isStaticLeaf" (PWild (PCon "CList" (PList))) (EVar "True"))
(DFunDef false "isStaticLeaf" (PWild PWild) (EVar "False"))
(DTypeSig false "isStaticLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "isStaticLit" ((PCon "LInt" (PVar "n"))) (EBinOp "&&" (EBinOp ">" (EVar "n") (EUnOp "-" (ELit (LInt 1073741824)))) (EBinOp "<" (EVar "n") (ELit (LInt 1073741824)))))
(DFunDef false "isStaticLit" ((PCon "LChar" PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LUnit")) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LString" PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LU64" PWild PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LI64" PWild PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((POr (PCon "LFloat" PWild) (PCon "LByte" PWild) (PCon "LBool" PWild))) (EVar "False"))
(DTypeSig false "isDataCtor" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isDataCtor" ((PVar "facts") (PVar "c") (PVar "n")) (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LString "Ref"))) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "facts")) (EVar "c")) (EApp (EVar "Some") (EVar "n")))))
(DTypeSig false "dataChildren" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "dataChildren" ((PVar "facts") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (EIf (EApp (EApp (EApp (EVar "isDataCtor") (EVar "facts")) (EVar "c")) (EApp (EVar "length") (EVar "args"))) (EApp (EVar "Some") (EVar "args")) (EVar "None")))
(DFunDef false "dataChildren" (PWild (PCon "CTuple" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "dataChildren" (PWild (PCon "CList" (PCons (PVar "e") (PVar "es")))) (EApp (EVar "Some") (EBinOp "::" (EVar "e") (EVar "es"))))
(DFunDef false "dataChildren" (PWild (PCon "CBinPrim" (PLit (LString "::")) (PVar "l") (PVar "r") PWild PWild)) (EApp (EVar "Some") (EListLit (EVar "l") (EVar "r"))))
(DFunDef false "dataChildren" (PWild (PCon "CRecord" PWild (PVar "fields"))) (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "fieldExpr")) (EVar "fields"))))
(DFunDef false "dataChildren" (PWild PWild) (EVar "None"))
(DTypeSig false "mapKids" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "mapKids" ((PVar "f") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EVar "h")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "args"))) (EVar "site")))
(DFunDef false "mapKids" ((PVar "f") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EVar "f")) (EVar "es"))))
(DFunDef false "mapKids" ((PVar "f") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EVar "f")) (EVar "es"))))
(DFunDef false "mapKids" ((PVar "f") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EVar "f") (EVar "l"))) (EApp (EVar "f") (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "mapKids" ((PVar "f") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EVar "f") (EVar "e"))))) (EVar "fields"))))
(DFunDef false "mapKids" (PWild (PVar "e")) (EVar "e"))
# MARK
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CField" true) (mem "CProgram" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "fieldExpr" false) (mem "rewriteProgram" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DTypeSig true "markStaticData" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "markStaticData" ((PVar "facts")) (EApp (EVar "rewriteProgram") (EApp (EVar "markNode") (EVar "facts"))))
(DTypeSig true "isStaticData" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isStaticData" ((PVar "facts") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "isStaticData") (EVar "facts")) (EVar "e")))
(DFunDef false "isStaticData" ((PVar "facts") (PVar "e")) (EBinOp "||" (EApp (EApp (EVar "isStaticLeaf") (EVar "facts")) (EVar "e")) (EMatch (EApp (EApp (EVar "dataChildren") (EVar "facts")) (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EDictApp "all") (EApp (EVar "isStaticData") (EVar "facts"))) (EVar "kids"))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "markNode" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "markNode" ((PVar "facts") (PVar "e")) (EMatch (EApp (EApp (EVar "dataChildren") (EVar "facts")) (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EIf (EApp (EApp (EDictApp "all") (EApp (EVar "isMarkedOrLeaf") (EVar "facts"))) (EVar "kids")) (EApp (EVar "CStatic") (EApp (EApp (EVar "mapKids") (EVar "unmark")) (EVar "e"))) (EVar "e"))) (arm (PCon "None") () (EVar "e"))))
(DTypeSig false "isMarkedOrLeaf" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isMarkedOrLeaf" (PWild (PCon "CStatic" PWild)) (EVar "True"))
(DFunDef false "isMarkedOrLeaf" ((PVar "facts") (PVar "e")) (EApp (EApp (EVar "isStaticLeaf") (EVar "facts")) (EVar "e")))
(DTypeSig false "unmark" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "unmark" ((PCon "CStatic" (PVar "e"))) (EVar "e"))
(DFunDef false "unmark" ((PVar "e")) (EVar "e"))
(DTypeSig false "isStaticLeaf" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isStaticLeaf" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "isStaticLit") (EVar "l")))
(DFunDef false "isStaticLeaf" ((PVar "facts") (PCon "CVar" (PVar "c") PWild)) (EApp (EApp (EApp (EVar "isDataCtor") (EVar "facts")) (EVar "c")) (ELit (LInt 0))))
(DFunDef false "isStaticLeaf" (PWild (PCon "CList" (PList))) (EVar "True"))
(DFunDef false "isStaticLeaf" (PWild PWild) (EVar "False"))
(DTypeSig false "isStaticLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "isStaticLit" ((PCon "LInt" (PVar "n"))) (EBinOp "&&" (EBinOp ">" (EVar "n") (EUnOp "-" (ELit (LInt 1073741824)))) (EBinOp "<" (EVar "n") (ELit (LInt 1073741824)))))
(DFunDef false "isStaticLit" ((PCon "LChar" PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LUnit")) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LString" PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LU64" PWild PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LI64" PWild PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((POr (PCon "LFloat" PWild) (PCon "LByte" PWild) (PCon "LBool" PWild))) (EVar "False"))
(DTypeSig false "isDataCtor" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isDataCtor" ((PVar "facts") (PVar "c") (PVar "n")) (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LString "Ref"))) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "facts")) (EVar "c")) (EApp (EVar "Some") (EVar "n")))))
(DTypeSig false "dataChildren" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "dataChildren" ((PVar "facts") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (EIf (EApp (EApp (EApp (EVar "isDataCtor") (EVar "facts")) (EVar "c")) (EApp (EMethodRef "length") (EVar "args"))) (EApp (EVar "Some") (EVar "args")) (EVar "None")))
(DFunDef false "dataChildren" (PWild (PCon "CTuple" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "dataChildren" (PWild (PCon "CList" (PCons (PVar "e") (PVar "es")))) (EApp (EVar "Some") (EBinOp "::" (EVar "e") (EVar "es"))))
(DFunDef false "dataChildren" (PWild (PCon "CBinPrim" (PLit (LString "::")) (PVar "l") (PVar "r") PWild PWild)) (EApp (EVar "Some") (EListLit (EVar "l") (EVar "r"))))
(DFunDef false "dataChildren" (PWild (PCon "CRecord" PWild (PVar "fields"))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "fieldExpr")) (EVar "fields"))))
(DFunDef false "dataChildren" (PWild PWild) (EVar "None"))
(DTypeSig false "mapKids" (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "mapKids" ((PVar "f") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EVar "h")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "args"))) (EVar "site")))
(DFunDef false "mapKids" ((PVar "f") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "es"))))
(DFunDef false "mapKids" ((PVar "f") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "es"))))
(DFunDef false "mapKids" ((PVar "f") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EVar "f") (EVar "l"))) (EApp (EVar "f") (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "mapKids" ((PVar "f") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EVar "f") (EVar "e"))))) (EVar "fields"))))
(DFunDef false "mapKids" (PWild (PVar "e")) (EVar "e"))
