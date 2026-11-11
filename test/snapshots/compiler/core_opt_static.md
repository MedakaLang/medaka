# META
source_lines=142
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
-- or 64-bit literal, a Bool, a nullary constructor, `[]`, or a bare reference to a
-- top-level function, which is a closure with no captures.  A constructor is recognised
-- by its declared arity, never by its spelling.  `Ref` is a constructor that
-- allocates mutable state, so it is never data; neither is an array, a float, a
-- negation, a method call (a negative I64 and a polymorphic literal are method
-- calls), a lambda, or any read of a local.

import ir.core_ir.{CExpr(..), CField(..), CBind(..), CClause(..), CProgram(..)}
import ir.core_walk.{fieldExpr, rewriteProgramScoped}
import ir.constructor_facts.{ConstructorFacts, declaredCtorArity}
import frontend.ast.{Lit(..), noDeclLoc}
import list.{reverse, splitAt, takeWhile}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey}

-- Wrap every maximal constant data node of the program in `CStatic`.  A list
-- literal with a non-constant element keeps that prefix and gives its constant
-- suffix the marker, so the suffix is built once.
export
markStaticData : ConstructorFacts -> CProgram -> CProgram
markStaticData facts p =
  rewriteProgramScoped (markNode facts (functionNames p)) p

-- The top-level bindings that take a parameter.  A bare reference to one outside
-- the scope of a local of the same name is a closure with no captures.
functionNames : CProgram -> OrdMap Unit
functionNames (CProgram binds _ _ _ _ _) =
  omFromNames (flatMap functionName binds) omEmpty

functionName : CBind -> List String
functionName (CBind name ((CClause (_ :: _) _) :: _) _ _) = [name]
functionName _ = []

-- Whether [e] is constant data, a leaf included.  [fns] names the functions a
-- bare reference to which is a leaf.  A marked node is the data it wraps.
export
isStaticData : ConstructorFacts -> OrdMap Unit -> CExpr -> Bool
isStaticData facts fns = go
  where
    go (CStatic e) = go e
    go e =
      isStaticLeaf facts fns e
        || (match dataChildren facts e
          Some kids => all go kids
          None => False)

-- A bottom-up step: the children are already marked, so a node is data when each
-- child is a leaf or a marked node.  It then takes the marker, and its children
-- give theirs up so that no marker nests.  [scope] holds the locals in force,
-- which shadow a function of the same name.
markNode : ConstructorFacts -> OrdMap Unit -> OrdMap Unit -> CExpr -> CExpr
markNode facts fns scope e = match dataChildren facts e
  Some kids =>
    if all (isMarkedOrLeaf facts fns scope) kids then
      CStatic (mapKids unmark e)
    else
      markSuffix facts fns scope e
  None => e

-- A list whose last elements are data: the longest such suffix is marked and the
-- elements before it are consed on in order, which is the order the list builds.
markSuffix : ConstructorFacts -> OrdMap Unit -> OrdMap Unit -> CExpr -> CExpr
markSuffix facts fns scope (CList es) =
  let suffixLen =
    length (takeWhile (isMarkedOrLeaf facts fns scope) (reverse es))
  if suffixLen == 0 then
    CList es
  else
    let (prefix, suffix) = splitAt (length es - suffixLen) es
    consOnto prefix (CStatic (CList (map unmark suffix)))
markSuffix _ _ _ e = e

consOnto : List CExpr -> CExpr -> CExpr
consOnto [] tl = tl
consOnto (x :: xs) tl = CBinPrim "::" x (consOnto xs tl) "" noDeclLoc

isMarkedOrLeaf : ConstructorFacts -> OrdMap Unit -> OrdMap Unit -> CExpr -> Bool
isMarkedOrLeaf _ _ _ (CStatic _) = True
isMarkedOrLeaf facts fns scope e = isStaticLeafIn facts fns scope e

unmark : CExpr -> CExpr
unmark (CStatic e) = e
unmark e = e

isStaticLeaf : ConstructorFacts -> OrdMap Unit -> CExpr -> Bool
isStaticLeaf facts fns = isStaticLeafIn facts fns omEmpty

isStaticLeafIn : ConstructorFacts -> OrdMap Unit -> OrdMap Unit -> CExpr -> Bool
isStaticLeafIn _ _ _ (CLit l) = isStaticLit l
isStaticLeafIn facts fns scope (CVar c _) =
  isDataCtor facts c 0
    || isBoolWord c
    || omHasKey c fns && not (omHasKey c scope)
isStaticLeafIn _ _ _ (CList []) = True
isStaticLeafIn _ _ _ _ = False

isStaticLit : Lit -> Bool
isStaticLit (LInt n) = n > -1073741824 && n < 1073741824
isStaticLit (LChar _) = True
isStaticLit LUnit = True
isStaticLit (LString _) = True
isStaticLit (LU64 _ _) = True
isStaticLit (LI64 _ _) = True
isStaticLit (LBool _) = True
isStaticLit (LFloat _ | LByte _) = False

-- `True` and `False` are reserved words, so no local rebinds them, and each is an
-- immediate word.
isBoolWord : String -> Bool
isBoolWord c = c == "True" || c == "False"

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
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CProgram" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "fieldExpr" false) (mem "rewriteProgramScoped" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "splitAt" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DTypeSig true "markStaticData" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "markStaticData" ((PVar "facts") (PVar "p")) (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EApp (EVar "markNode") (EVar "facts")) (EApp (EVar "functionNames") (EVar "p")))) (EVar "p")))
(DTypeSig false "functionNames" (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "functionNames" ((PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "functionName")) (EVar "binds"))) (EVar "omEmpty")))
(DTypeSig false "functionName" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "functionName" ((PCon "CBind" (PVar "name") (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild) PWild PWild)) (EListLit (EVar "name")))
(DFunDef false "functionName" (PWild) (EListLit))
(DTypeSig true "isStaticData" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isStaticData" ((PVar "facts") (PVar "fns")) (ELetGroup ((lgb "go" (clause ((PCon "CStatic" (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PVar "e")) (EBinOp "||" (EApp (EApp (EApp (EVar "isStaticLeaf") (EVar "facts")) (EVar "fns")) (EVar "e")) (EMatch (EApp (EApp (EVar "dataChildren") (EVar "facts")) (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EVar "all") (EVar "go")) (EVar "kids"))) (arm (PCon "None") () (EVar "False"))))))) (EVar "go")))
(DTypeSig false "markNode" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "markNode" ((PVar "facts") (PVar "fns") (PVar "scope") (PVar "e")) (EMatch (EApp (EApp (EVar "dataChildren") (EVar "facts")) (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EIf (EApp (EApp (EVar "all") (EApp (EApp (EApp (EVar "isMarkedOrLeaf") (EVar "facts")) (EVar "fns")) (EVar "scope"))) (EVar "kids")) (EApp (EVar "CStatic") (EApp (EApp (EVar "mapKids") (EVar "unmark")) (EVar "e"))) (EApp (EApp (EApp (EApp (EVar "markSuffix") (EVar "facts")) (EVar "fns")) (EVar "scope")) (EVar "e")))) (arm (PCon "None") () (EVar "e"))))
(DTypeSig false "markSuffix" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "markSuffix" ((PVar "facts") (PVar "fns") (PVar "scope") (PCon "CList" (PVar "es"))) (EBlock (DoLet false false (PVar "suffixLen") (EApp (EVar "length") (EApp (EApp (EVar "takeWhile") (EApp (EApp (EApp (EVar "isMarkedOrLeaf") (EVar "facts")) (EVar "fns")) (EVar "scope"))) (EApp (EVar "reverse") (EVar "es"))))) (DoExpr (EIf (EBinOp "==" (EVar "suffixLen") (ELit (LInt 0))) (EApp (EVar "CList") (EVar "es")) (EBlock (DoLet false false (PTuple (PVar "prefix") (PVar "suffix")) (EApp (EApp (EVar "splitAt") (EBinOp "-" (EApp (EVar "length") (EVar "es")) (EVar "suffixLen"))) (EVar "es"))) (DoExpr (EApp (EApp (EVar "consOnto") (EVar "prefix")) (EApp (EVar "CStatic") (EApp (EVar "CList") (EApp (EApp (EVar "map") (EVar "unmark")) (EVar "suffix")))))))))))
(DFunDef false "markSuffix" (PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "consOnto" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "consOnto" ((PList) (PVar "tl")) (EVar "tl"))
(DFunDef false "consOnto" ((PCons (PVar "x") (PVar "xs")) (PVar "tl")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (ELit (LString "::"))) (EVar "x")) (EApp (EApp (EVar "consOnto") (EVar "xs")) (EVar "tl"))) (ELit (LString ""))) (EVar "noDeclLoc")))
(DTypeSig false "isMarkedOrLeaf" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "isMarkedOrLeaf" (PWild PWild PWild (PCon "CStatic" PWild)) (EVar "True"))
(DFunDef false "isMarkedOrLeaf" ((PVar "facts") (PVar "fns") (PVar "scope") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "isStaticLeafIn") (EVar "facts")) (EVar "fns")) (EVar "scope")) (EVar "e")))
(DTypeSig false "unmark" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "unmark" ((PCon "CStatic" (PVar "e"))) (EVar "e"))
(DFunDef false "unmark" ((PVar "e")) (EVar "e"))
(DTypeSig false "isStaticLeaf" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isStaticLeaf" ((PVar "facts") (PVar "fns")) (EApp (EApp (EApp (EVar "isStaticLeafIn") (EVar "facts")) (EVar "fns")) (EVar "omEmpty")))
(DTypeSig false "isStaticLeafIn" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "isStaticLeafIn" (PWild PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "isStaticLit") (EVar "l")))
(DFunDef false "isStaticLeafIn" ((PVar "facts") (PVar "fns") (PVar "scope") (PCon "CVar" (PVar "c") PWild)) (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "isDataCtor") (EVar "facts")) (EVar "c")) (ELit (LInt 0))) (EApp (EVar "isBoolWord") (EVar "c"))) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "fns")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "scope"))))))
(DFunDef false "isStaticLeafIn" (PWild PWild PWild (PCon "CList" (PList))) (EVar "True"))
(DFunDef false "isStaticLeafIn" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "isStaticLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "isStaticLit" ((PCon "LInt" (PVar "n"))) (EBinOp "&&" (EBinOp ">" (EVar "n") (EUnOp "-" (ELit (LInt 1073741824)))) (EBinOp "<" (EVar "n") (ELit (LInt 1073741824)))))
(DFunDef false "isStaticLit" ((PCon "LChar" PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LUnit")) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LString" PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LU64" PWild PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LI64" PWild PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LBool" PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((POr (PCon "LFloat" PWild) (PCon "LByte" PWild))) (EVar "False"))
(DTypeSig false "isBoolWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBoolWord" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "True"))) (EBinOp "==" (EVar "c") (ELit (LString "False")))))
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
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CProgram" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "fieldExpr" false) (mem "rewriteProgramScoped" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "splitAt" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DTypeSig true "markStaticData" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "markStaticData" ((PVar "facts") (PVar "p")) (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EApp (EVar "markNode") (EVar "facts")) (EApp (EVar "functionNames") (EVar "p")))) (EVar "p")))
(DTypeSig false "functionNames" (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "functionNames" ((PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "functionName")) (EVar "binds"))) (EVar "omEmpty")))
(DTypeSig false "functionName" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "functionName" ((PCon "CBind" (PVar "name") (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild) PWild PWild)) (EListLit (EVar "name")))
(DFunDef false "functionName" (PWild) (EListLit))
(DTypeSig true "isStaticData" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isStaticData" ((PVar "facts") (PVar "fns")) (ELetGroup ((lgb "go" (clause ((PCon "CStatic" (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PVar "e")) (EBinOp "||" (EApp (EApp (EApp (EVar "isStaticLeaf") (EVar "facts")) (EVar "fns")) (EVar "e")) (EMatch (EApp (EApp (EVar "dataChildren") (EVar "facts")) (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EDictApp "all") (EVar "go")) (EVar "kids"))) (arm (PCon "None") () (EVar "False"))))))) (EVar "go")))
(DTypeSig false "markNode" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "markNode" ((PVar "facts") (PVar "fns") (PVar "scope") (PVar "e")) (EMatch (EApp (EApp (EVar "dataChildren") (EVar "facts")) (EVar "e")) (arm (PCon "Some" (PVar "kids")) () (EIf (EApp (EApp (EDictApp "all") (EApp (EApp (EApp (EVar "isMarkedOrLeaf") (EVar "facts")) (EVar "fns")) (EVar "scope"))) (EVar "kids")) (EApp (EVar "CStatic") (EApp (EApp (EVar "mapKids") (EVar "unmark")) (EVar "e"))) (EApp (EApp (EApp (EApp (EVar "markSuffix") (EVar "facts")) (EVar "fns")) (EVar "scope")) (EVar "e")))) (arm (PCon "None") () (EVar "e"))))
(DTypeSig false "markSuffix" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "markSuffix" ((PVar "facts") (PVar "fns") (PVar "scope") (PCon "CList" (PVar "es"))) (EBlock (DoLet false false (PVar "suffixLen") (EApp (EMethodRef "length") (EApp (EApp (EVar "takeWhile") (EApp (EApp (EApp (EVar "isMarkedOrLeaf") (EVar "facts")) (EVar "fns")) (EVar "scope"))) (EApp (EVar "reverse") (EVar "es"))))) (DoExpr (EIf (EBinOp "==" (EVar "suffixLen") (ELit (LInt 0))) (EApp (EVar "CList") (EVar "es")) (EBlock (DoLet false false (PTuple (PVar "prefix") (PVar "suffix")) (EApp (EApp (EVar "splitAt") (EBinOp "-" (EApp (EMethodRef "length") (EVar "es")) (EVar "suffixLen"))) (EVar "es"))) (DoExpr (EApp (EApp (EVar "consOnto") (EVar "prefix")) (EApp (EVar "CStatic") (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EVar "unmark")) (EVar "suffix")))))))))))
(DFunDef false "markSuffix" (PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "consOnto" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "consOnto" ((PList) (PVar "tl")) (EVar "tl"))
(DFunDef false "consOnto" ((PCons (PVar "x") (PVar "xs")) (PVar "tl")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (ELit (LString "::"))) (EVar "x")) (EApp (EApp (EVar "consOnto") (EVar "xs")) (EVar "tl"))) (ELit (LString ""))) (EVar "noDeclLoc")))
(DTypeSig false "isMarkedOrLeaf" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "isMarkedOrLeaf" (PWild PWild PWild (PCon "CStatic" PWild)) (EVar "True"))
(DFunDef false "isMarkedOrLeaf" ((PVar "facts") (PVar "fns") (PVar "scope") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "isStaticLeafIn") (EVar "facts")) (EVar "fns")) (EVar "scope")) (EVar "e")))
(DTypeSig false "unmark" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "unmark" ((PCon "CStatic" (PVar "e"))) (EVar "e"))
(DFunDef false "unmark" ((PVar "e")) (EVar "e"))
(DTypeSig false "isStaticLeaf" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isStaticLeaf" ((PVar "facts") (PVar "fns")) (EApp (EApp (EApp (EVar "isStaticLeafIn") (EVar "facts")) (EVar "fns")) (EVar "omEmpty")))
(DTypeSig false "isStaticLeafIn" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "isStaticLeafIn" (PWild PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "isStaticLit") (EVar "l")))
(DFunDef false "isStaticLeafIn" ((PVar "facts") (PVar "fns") (PVar "scope") (PCon "CVar" (PVar "c") PWild)) (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "isDataCtor") (EVar "facts")) (EVar "c")) (ELit (LInt 0))) (EApp (EVar "isBoolWord") (EVar "c"))) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "fns")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "scope"))))))
(DFunDef false "isStaticLeafIn" (PWild PWild PWild (PCon "CList" (PList))) (EVar "True"))
(DFunDef false "isStaticLeafIn" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "isStaticLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "isStaticLit" ((PCon "LInt" (PVar "n"))) (EBinOp "&&" (EBinOp ">" (EVar "n") (EUnOp "-" (ELit (LInt 1073741824)))) (EBinOp "<" (EVar "n") (ELit (LInt 1073741824)))))
(DFunDef false "isStaticLit" ((PCon "LChar" PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LUnit")) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LString" PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LU64" PWild PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LI64" PWild PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((PCon "LBool" PWild)) (EVar "True"))
(DFunDef false "isStaticLit" ((POr (PCon "LFloat" PWild) (PCon "LByte" PWild))) (EVar "False"))
(DTypeSig false "isBoolWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBoolWord" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "True"))) (EBinOp "==" (EVar "c") (ELit (LString "False")))))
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
