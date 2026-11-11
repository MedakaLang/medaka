# META
source_lines=209
stages=DESUGAR,MARK
# SOURCE
import support.symbol_encoding.{encodePair}

-- Callers supply strict value-initializer roots and build emission plans over
-- the filtered program. Constructor facts remain intact for stable identities.
-- The open-program path retains all candidates of every reachable method.

import frontend.ast.{Route(..)}
import ir.core_ir.{
  CProgram(..),
  CExpr(..),
  MethodEvidence(..),
  CBind(..),
  CClause(..),
  CArm(..),
  CGuard(..),
  CStmt(..),
  CField(..),
  CImplEntry(..),
  CImplBody(..),
  entryKey,
}
import ir.core_walk.{foldExpr, clauseBody}
import support.util.{filterList}
import support.graph.{markReachable}
import backend.emit_support.{forEachU}
import hash_map.{HashMap, new, setInPlace, has, findWithDefault}

export
reachProgram : List String -> CProgram -> CProgram
reachProgram valueRoots (CProgram groups ctorArs ctorTypes impls mctx facts) =
  let reach = reachKeys valueRoots groups impls
  CProgram
    (filterList (b => has (bindKey b) reach) groups)
    ctorArs
    ctorTypes
    (filterList (e => has (implKey e) reach) impls)
    mctx
    facts

-- Closed VM programs construct every dictionary from an RKey in this artifact.
-- Reaching an instance retains all its slots, including unused defaults, and
-- their dependencies. Imported or host-created dictionaries are not supported.
export
reachClosedProgram : List String -> CProgram -> CProgram
reachClosedProgram valueRoots (CProgram groups ctorArs ctorTypes impls mctx facts) =
  let defined = definedKeys groups []
  let graph = new ()
  let add key refs = setInPlace key (refs ++ findWithDefault [] key graph) graph
  forEachU
    ((CBind name clauses _ _) =>
      add
        (valueKey defined name)
        (flatMap
          (clause => foldExpr (closedRefs defined) [] (clauseBody clause))
          clauses))
    groups
  forEachU
    (entry =>
      let body = match entry
        CImplEntry _ _ _ (CImplTagged _ _ _ _ _ _ expr) => expr
        CImplEntry _ _ _ (CImplDefault _ _ _ _ _ _ expr) => expr
      add (routeKey (entryKey entry)) (foldExpr (closedRefs defined) [] body))
    impls
  let seen = new ()
  markReachable graph seen (map (valueKey defined) valueRoots)
  CProgram
    (filterList (b => has (valueKey defined (bindKey b)) seen) groups)
    ctorArs
    ctorTypes
    (filterList (e => has (routeKey (entryKey e)) seen) impls)
    mctx
    facts

bindKey : CBind -> String
bindKey (CBind name _ _ _) = name

implKey : CImplEntry -> String
implKey (CImplEntry method _ _ _) = method

reachKeys : List String -> List CBind -> List CImplEntry -> HashMap String Unit
reachKeys valueRoots groups impls =
  let defined = definedKeys groups impls
  let graph = refGraph defined groups impls
  let seen = new ()
  let roots = map (canonKey defined) ("main" :: valueRoots)
  markReachable graph seen roots
  seen

valueKey : HashMap String Unit -> String -> String
valueKey defined name = encodePair "value" (canonKey defined name)

routeKey : String -> String
routeKey key = encodePair "instance" key

routeRefs : Route -> List String
routeRefs (RKey key reqs supers) =
  routeKey key :: flatMap routeRefs (reqs ++ supers)
routeRefs (RProj route _) = routeRefs route
routeRefs RNone = []
routeRefs (RDict _) = []
routeRefs (RDictFwd _) = []
routeRefs (RScalar _) = []

closedRefs : HashMap String Unit -> List String -> CExpr -> List String
closedRefs defined acc (CVar name _) = valueKey defined name :: acc
closedRefs defined acc (CDict name routes) =
  valueKey defined name :: flatMap routeRefs routes ++ acc
closedRefs _ acc (CMethod _ evidence) =
  flatMap
      routeRefs
      (evidence.meDispatch :: evidence.mePrereqs ++ evidence.meContext)
    ++ acc
closedRefs _ acc _ = acc

definedKeys : List CBind -> List CImplEntry -> HashMap String Unit
definedKeys groups impls =
  let s = new ()
  forEachU (b => setInPlace (bindKey b) () s) groups
  forEachU (e => setInPlace (implKey e) () s) impls
  s

canonKey : HashMap String Unit -> String -> String
canonKey defined n =
  let mangled = encodePair "core" n
  if has n defined then n else if has mangled defined then mangled else n

refGraph : HashMap String Unit ->
  List CBind ->
  List CImplEntry ->
  HashMap String (List String)
refGraph defined groups impls =
  let g = new ()
  forEachU (b => addBindEdges defined g b) groups
  forEachU (e => addImplEdges defined g e) impls
  g

addBindEdges : HashMap String Unit ->
  HashMap String (List String) ->
  CBind ->
  Unit
addBindEdges defined g (CBind name clauses _ _) =
  addEdges defined g name (flatMap refsClause clauses)

addImplEdges : HashMap String Unit ->
  HashMap String (List String) ->
  CImplEntry ->
  Unit
addImplEdges defined g (CImplEntry method _ _ body) =
  addEdges defined g method (refsImplBody body)

addEdges : HashMap String Unit ->
  HashMap String (List String) ->
  String ->
  List String ->
  Unit
addEdges defined g key refs =
  setInPlace key (map (canonKey defined) refs ++ findWithDefault [] key g) g

refsE : CExpr -> List String
refsE (CLit _) = []
refsE (CVar x _) = [x]
refsE (CApp f args _) = refsE f ++ flatMap refsE args
refsE (CLam _ body) = refsE body
refsE (CLet _ _ e1 e2) = refsE e1 ++ refsE e2
refsE (CLetGroup binds body) = flatMap refsBind binds ++ refsE body
refsE (CMatch scrut arms) = refsE scrut ++ flatMap refsArm arms
refsE (CDecision scrut arms _) = refsE scrut ++ flatMap refsArm arms
refsE (CIf c t f) = refsE c ++ refsE t ++ refsE f
refsE (CBinPrim _ l r _ _) = refsE l ++ refsE r
refsE (CUnOp _ x _) = refsE x
refsE (CTuple es) = flatMap refsE es
refsE (CList es) = flatMap refsE es
refsE (CRecord _ fields) = flatMap refsField fields
refsE (CFieldAccess e _ _ _) = refsE e
refsE (CRecordUpdate _ base updates) = refsE base ++ flatMap refsField updates
refsE (CVariantUpdate _ base updates) = refsE base ++ flatMap refsField updates
refsE (CArray es) = flatMap refsE es
refsE (CRangeList lo hi _) = refsE lo ++ refsE hi
refsE (CRangeArray lo hi _) = refsE lo ++ refsE hi
refsE (CBlock stmts) = flatMap refsStmt stmts
refsE (CMethod name _) = [name]
refsE (CDict name _) = [name]
refsE (CStatic e) = refsE e

refsBind : CBind -> List String
refsBind (CBind _ clauses _ _) = flatMap refsClause clauses

refsClause : CClause -> List String
refsClause (CClause _ body) = refsE body

refsArm : CArm -> List String
refsArm (CArm _ guards body) = flatMap refsGuard guards ++ refsE body
refsArm (CArmAlt _ guards _) = flatMap refsGuard guards

refsGuard : CGuard -> List String
refsGuard (CGBool e) = refsE e
refsGuard (CGBind _ e) = refsE e

refsStmt : CStmt -> List String
refsStmt (CSExpr e) = refsE e
refsStmt (CSLet _ _ e) = refsE e
refsStmt (CSAssign _ e) = refsE e

refsField : CField -> List String
refsField (CField _ _ e) = refsE e

refsImplBody : CImplBody -> List String
refsImplBody (CImplTagged _ _ _ _ _ _ body) = refsE body
refsImplBody (CImplDefault _ _ _ _ _ _ body) = refsE body
# DESUGAR
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CExpr" true) (mem "MethodEvidence" true) (mem "CBind" true) (mem "CClause" true) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "clauseBody" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("support" "graph") ((mem "markReachable" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "forEachU" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "setInPlace" false) (mem "has" false) (mem "findWithDefault" false))))
(DTypeSig true "reachProgram" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "reachProgram" ((PVar "valueRoots") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "reach") (EApp (EApp (EApp (EVar "reachKeys") (EVar "valueRoots")) (EVar "groups")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "has") (EApp (EVar "bindKey") (EVar "b"))) (EVar "reach")))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "has") (EApp (EVar "implKey") (EVar "e"))) (EVar "reach")))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig true "reachClosedProgram" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "reachClosedProgram" ((PVar "valueRoots") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "definedKeys") (EVar "groups")) (EListLit))) (DoLet false false (PVar "graph") (EApp (EVar "new") (ELit LUnit))) (DoLet false true (PVar "add") (ELam ((PVar "key")) (ELam ((PVar "refs")) (EApp (EApp (EApp (EVar "setInPlace") (EVar "key")) (EBinOp "++" (EVar "refs") (EApp (EApp (EApp (EVar "findWithDefault") (EListLit)) (EVar "key")) (EVar "graph")))) (EVar "graph"))))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "add") (EApp (EApp (EVar "valueKey") (EVar "defined")) (EVar "name"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "clause")) (EApp (EApp (EApp (EVar "foldExpr") (EApp (EVar "closedRefs") (EVar "defined"))) (EListLit)) (EApp (EVar "clauseBody") (EVar "clause"))))) (EVar "clauses"))))) (EVar "groups"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "body") (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "expr"))) () (EVar "expr")) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "expr"))) () (EVar "expr")))) (DoExpr (EApp (EApp (EVar "add") (EApp (EVar "routeKey") (EApp (EVar "entryKey") (EVar "entry")))) (EApp (EApp (EApp (EVar "foldExpr") (EApp (EVar "closedRefs") (EVar "defined"))) (EListLit)) (EVar "body"))))))) (EVar "impls"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "markReachable") (EVar "graph")) (EVar "seen")) (EApp (EApp (EVar "map") (EApp (EVar "valueKey") (EVar "defined"))) (EVar "valueRoots")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "has") (EApp (EApp (EVar "valueKey") (EVar "defined")) (EApp (EVar "bindKey") (EVar "b")))) (EVar "seen")))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "has") (EApp (EVar "routeKey") (EApp (EVar "entryKey") (EVar "e")))) (EVar "seen")))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "bindKey" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "bindKey" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))
(DTypeSig false "implKey" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implKey" ((PCon "CImplEntry" (PVar "method") PWild PWild PWild)) (EVar "method"))
(DTypeSig false "reachKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "reachKeys" ((PVar "valueRoots") (PVar "groups") (PVar "impls")) (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "definedKeys") (EVar "groups")) (EVar "impls"))) (DoLet false false (PVar "graph") (EApp (EApp (EApp (EVar "refGraph") (EVar "defined")) (EVar "groups")) (EVar "impls"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "map") (EApp (EVar "canonKey") (EVar "defined"))) (EBinOp "::" (ELit (LString "main")) (EVar "valueRoots")))) (DoExpr (EApp (EApp (EApp (EVar "markReachable") (EVar "graph")) (EVar "seen")) (EVar "roots"))) (DoExpr (EVar "seen"))))
(DTypeSig false "valueKey" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "valueKey" ((PVar "defined") (PVar "name")) (EApp (EApp (EVar "encodePair") (ELit (LString "value"))) (EApp (EApp (EVar "canonKey") (EVar "defined")) (EVar "name"))))
(DTypeSig false "routeKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "routeKey" ((PVar "key")) (EApp (EApp (EVar "encodePair") (ELit (LString "instance"))) (EVar "key")))
(DTypeSig false "routeRefs" (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "routeRefs" ((PCon "RKey" (PVar "key") (PVar "reqs") (PVar "supers"))) (EBinOp "::" (EApp (EVar "routeKey") (EVar "key")) (EApp (EApp (EVar "flatMap") (EVar "routeRefs")) (EBinOp "++" (EVar "reqs") (EVar "supers")))))
(DFunDef false "routeRefs" ((PCon "RProj" (PVar "route") PWild)) (EApp (EVar "routeRefs") (EVar "route")))
(DFunDef false "routeRefs" ((PCon "RNone")) (EListLit))
(DFunDef false "routeRefs" ((PCon "RDict" PWild)) (EListLit))
(DFunDef false "routeRefs" ((PCon "RDictFwd" PWild)) (EListLit))
(DFunDef false "routeRefs" ((PCon "RScalar" PWild)) (EListLit))
(DTypeSig false "closedRefs" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closedRefs" ((PVar "defined") (PVar "acc") (PCon "CVar" (PVar "name") PWild)) (EBinOp "::" (EApp (EApp (EVar "valueKey") (EVar "defined")) (EVar "name")) (EVar "acc")))
(DFunDef false "closedRefs" ((PVar "defined") (PVar "acc") (PCon "CDict" (PVar "name") (PVar "routes"))) (EBinOp "::" (EApp (EApp (EVar "valueKey") (EVar "defined")) (EVar "name")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "routeRefs")) (EVar "routes")) (EVar "acc"))))
(DFunDef false "closedRefs" (PWild (PVar "acc") (PCon "CMethod" PWild (PVar "evidence"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "routeRefs")) (EBinOp "::" (EFieldAccess (EVar "evidence") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "evidence") "mePrereqs") (EFieldAccess (EVar "evidence") "meContext")))) (EVar "acc")))
(DFunDef false "closedRefs" (PWild (PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "definedKeys" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "definedKeys" ((PVar "groups") (PVar "impls")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "setInPlace") (EApp (EVar "bindKey") (EVar "b"))) (ELit LUnit)) (EVar "s")))) (EVar "groups"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "setInPlace") (EApp (EVar "implKey") (EVar "e"))) (ELit LUnit)) (EVar "s")))) (EVar "impls"))) (DoExpr (EVar "s"))))
(DTypeSig false "canonKey" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonKey" ((PVar "defined") (PVar "n")) (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (DoExpr (EIf (EApp (EApp (EVar "has") (EVar "n")) (EVar "defined")) (EVar "n") (EIf (EApp (EApp (EVar "has") (EVar "mangled")) (EVar "defined")) (EVar "mangled") (EVar "n"))))))
(DTypeSig false "refGraph" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "refGraph" ((PVar "defined") (PVar "groups") (PVar "impls")) (EBlock (DoLet false false (PVar "g") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "addBindEdges") (EVar "defined")) (EVar "g")) (EVar "b")))) (EVar "groups"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "addImplEdges") (EVar "defined")) (EVar "g")) (EVar "e")))) (EVar "impls"))) (DoExpr (EVar "g"))))
(DTypeSig false "addBindEdges" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "CBind") (TyCon "Unit")))))
(DFunDef false "addBindEdges" ((PVar "defined") (PVar "g") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "addEdges") (EVar "defined")) (EVar "g")) (EVar "name")) (EApp (EApp (EVar "flatMap") (EVar "refsClause")) (EVar "clauses"))))
(DTypeSig false "addImplEdges" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "CImplEntry") (TyCon "Unit")))))
(DFunDef false "addImplEdges" ((PVar "defined") (PVar "g") (PCon "CImplEntry" (PVar "method") PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "addEdges") (EVar "defined")) (EVar "g")) (EVar "method")) (EApp (EVar "refsImplBody") (EVar "body"))))
(DTypeSig false "addEdges" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "addEdges" ((PVar "defined") (PVar "g") (PVar "key") (PVar "refs")) (EApp (EApp (EApp (EVar "setInPlace") (EVar "key")) (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "canonKey") (EVar "defined"))) (EVar "refs")) (EApp (EApp (EApp (EVar "findWithDefault") (EListLit)) (EVar "key")) (EVar "g")))) (EVar "g")))
(DTypeSig false "refsE" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsE" ((PCon "CLit" PWild)) (EListLit))
(DFunDef false "refsE" ((PCon "CVar" (PVar "x") PWild)) (EListLit (EVar "x")))
(DFunDef false "refsE" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "++" (EApp (EVar "refsE") (EVar "f")) (EApp (EApp (EVar "flatMap") (EVar "refsE")) (EVar "args"))))
(DFunDef false "refsE" ((PCon "CLam" PWild (PVar "body"))) (EApp (EVar "refsE") (EVar "body")))
(DFunDef false "refsE" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "++" (EApp (EVar "refsE") (EVar "e1")) (EApp (EVar "refsE") (EVar "e2"))))
(DFunDef false "refsE" ((PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "refsBind")) (EVar "binds")) (EApp (EVar "refsE") (EVar "body"))))
(DFunDef false "refsE" ((PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "++" (EApp (EVar "refsE") (EVar "scrut")) (EApp (EApp (EVar "flatMap") (EVar "refsArm")) (EVar "arms"))))
(DFunDef false "refsE" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "++" (EApp (EVar "refsE") (EVar "scrut")) (EApp (EApp (EVar "flatMap") (EVar "refsArm")) (EVar "arms"))))
(DFunDef false "refsE" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "refsE") (EVar "c")) (EApp (EVar "refsE") (EVar "t"))) (EApp (EVar "refsE") (EVar "f"))))
(DFunDef false "refsE" ((PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "++" (EApp (EVar "refsE") (EVar "l")) (EApp (EVar "refsE") (EVar "r"))))
(DFunDef false "refsE" ((PCon "CUnOp" PWild (PVar "x") PWild)) (EApp (EVar "refsE") (EVar "x")))
(DFunDef false "refsE" ((PCon "CTuple" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "refsE")) (EVar "es")))
(DFunDef false "refsE" ((PCon "CList" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "refsE")) (EVar "es")))
(DFunDef false "refsE" ((PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "flatMap") (EVar "refsField")) (EVar "fields")))
(DFunDef false "refsE" ((PCon "CFieldAccess" (PVar "e") PWild PWild PWild)) (EApp (EVar "refsE") (EVar "e")))
(DFunDef false "refsE" ((PCon "CRecordUpdate" PWild (PVar "base") (PVar "updates"))) (EBinOp "++" (EApp (EVar "refsE") (EVar "base")) (EApp (EApp (EVar "flatMap") (EVar "refsField")) (EVar "updates"))))
(DFunDef false "refsE" ((PCon "CVariantUpdate" PWild (PVar "base") (PVar "updates"))) (EBinOp "++" (EApp (EVar "refsE") (EVar "base")) (EApp (EApp (EVar "flatMap") (EVar "refsField")) (EVar "updates"))))
(DFunDef false "refsE" ((PCon "CArray" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "refsE")) (EVar "es")))
(DFunDef false "refsE" ((PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "refsE") (EVar "lo")) (EApp (EVar "refsE") (EVar "hi"))))
(DFunDef false "refsE" ((PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "refsE") (EVar "lo")) (EApp (EVar "refsE") (EVar "hi"))))
(DFunDef false "refsE" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "flatMap") (EVar "refsStmt")) (EVar "stmts")))
(DFunDef false "refsE" ((PCon "CMethod" (PVar "name") PWild)) (EListLit (EVar "name")))
(DFunDef false "refsE" ((PCon "CDict" (PVar "name") PWild)) (EListLit (EVar "name")))
(DFunDef false "refsE" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DTypeSig false "refsBind" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsBind" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "flatMap") (EVar "refsClause")) (EVar "clauses")))
(DTypeSig false "refsClause" (TyFun (TyCon "CClause") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsClause" ((PCon "CClause" PWild (PVar "body"))) (EApp (EVar "refsE") (EVar "body")))
(DTypeSig false "refsArm" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsArm" ((PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "refsGuard")) (EVar "guards")) (EApp (EVar "refsE") (EVar "body"))))
(DFunDef false "refsArm" ((PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EVar "flatMap") (EVar "refsGuard")) (EVar "guards")))
(DTypeSig false "refsGuard" (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsGuard" ((PCon "CGBool" (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DFunDef false "refsGuard" ((PCon "CGBind" PWild (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DTypeSig false "refsStmt" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsStmt" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DFunDef false "refsStmt" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DFunDef false "refsStmt" ((PCon "CSAssign" PWild (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DTypeSig false "refsField" (TyFun (TyCon "CField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsField" ((PCon "CField" PWild PWild (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DTypeSig false "refsImplBody" (TyFun (TyCon "CImplBody") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsImplBody" ((PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body"))) (EApp (EVar "refsE") (EVar "body")))
(DFunDef false "refsImplBody" ((PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body"))) (EApp (EVar "refsE") (EVar "body")))
# MARK
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CExpr" true) (mem "MethodEvidence" true) (mem "CBind" true) (mem "CClause" true) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "clauseBody" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("support" "graph") ((mem "markReachable" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "forEachU" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "setInPlace" false) (mem "has" false) (mem "findWithDefault" false))))
(DTypeSig true "reachProgram" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "reachProgram" ((PVar "valueRoots") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "reach") (EApp (EApp (EApp (EVar "reachKeys") (EVar "valueRoots")) (EVar "groups")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "has") (EApp (EVar "bindKey") (EVar "b"))) (EVar "reach")))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "has") (EApp (EVar "implKey") (EVar "e"))) (EVar "reach")))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig true "reachClosedProgram" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "reachClosedProgram" ((PVar "valueRoots") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "definedKeys") (EVar "groups")) (EListLit))) (DoLet false false (PVar "graph") (EApp (EVar "new") (ELit LUnit))) (DoLet false true (PVar "add") (ELam ((PVar "key")) (ELam ((PVar "refs")) (EApp (EApp (EApp (EVar "setInPlace") (EVar "key")) (EBinOp "++" (EVar "refs") (EApp (EApp (EApp (EVar "findWithDefault") (EListLit)) (EVar "key")) (EVar "graph")))) (EVar "graph"))))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EMethodRef "add") (EApp (EApp (EVar "valueKey") (EVar "defined")) (EVar "name"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "clause")) (EApp (EApp (EApp (EVar "foldExpr") (EApp (EVar "closedRefs") (EVar "defined"))) (EListLit)) (EApp (EVar "clauseBody") (EVar "clause"))))) (EVar "clauses"))))) (EVar "groups"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "body") (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "expr"))) () (EVar "expr")) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "expr"))) () (EVar "expr")))) (DoExpr (EApp (EApp (EMethodRef "add") (EApp (EVar "routeKey") (EApp (EVar "entryKey") (EVar "entry")))) (EApp (EApp (EApp (EVar "foldExpr") (EApp (EVar "closedRefs") (EVar "defined"))) (EListLit)) (EVar "body"))))))) (EVar "impls"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "markReachable") (EVar "graph")) (EVar "seen")) (EApp (EApp (EMethodRef "map") (EApp (EVar "valueKey") (EVar "defined"))) (EVar "valueRoots")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "has") (EApp (EApp (EVar "valueKey") (EVar "defined")) (EApp (EVar "bindKey") (EVar "b")))) (EVar "seen")))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "has") (EApp (EVar "routeKey") (EApp (EVar "entryKey") (EVar "e")))) (EVar "seen")))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "bindKey" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "bindKey" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))
(DTypeSig false "implKey" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implKey" ((PCon "CImplEntry" (PVar "method") PWild PWild PWild)) (EVar "method"))
(DTypeSig false "reachKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "reachKeys" ((PVar "valueRoots") (PVar "groups") (PVar "impls")) (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "definedKeys") (EVar "groups")) (EVar "impls"))) (DoLet false false (PVar "graph") (EApp (EApp (EApp (EVar "refGraph") (EVar "defined")) (EVar "groups")) (EVar "impls"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "roots") (EApp (EApp (EMethodRef "map") (EApp (EVar "canonKey") (EVar "defined"))) (EBinOp "::" (ELit (LString "main")) (EVar "valueRoots")))) (DoExpr (EApp (EApp (EApp (EVar "markReachable") (EVar "graph")) (EVar "seen")) (EVar "roots"))) (DoExpr (EVar "seen"))))
(DTypeSig false "valueKey" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "valueKey" ((PVar "defined") (PVar "name")) (EApp (EApp (EVar "encodePair") (ELit (LString "value"))) (EApp (EApp (EVar "canonKey") (EVar "defined")) (EVar "name"))))
(DTypeSig false "routeKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "routeKey" ((PVar "key")) (EApp (EApp (EVar "encodePair") (ELit (LString "instance"))) (EVar "key")))
(DTypeSig false "routeRefs" (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "routeRefs" ((PCon "RKey" (PVar "key") (PVar "reqs") (PVar "supers"))) (EBinOp "::" (EApp (EVar "routeKey") (EVar "key")) (EApp (EApp (EDictApp "flatMap") (EVar "routeRefs")) (EBinOp "++" (EVar "reqs") (EVar "supers")))))
(DFunDef false "routeRefs" ((PCon "RProj" (PVar "route") PWild)) (EApp (EVar "routeRefs") (EVar "route")))
(DFunDef false "routeRefs" ((PCon "RNone")) (EListLit))
(DFunDef false "routeRefs" ((PCon "RDict" PWild)) (EListLit))
(DFunDef false "routeRefs" ((PCon "RDictFwd" PWild)) (EListLit))
(DFunDef false "routeRefs" ((PCon "RScalar" PWild)) (EListLit))
(DTypeSig false "closedRefs" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closedRefs" ((PVar "defined") (PVar "acc") (PCon "CVar" (PVar "name") PWild)) (EBinOp "::" (EApp (EApp (EVar "valueKey") (EVar "defined")) (EVar "name")) (EVar "acc")))
(DFunDef false "closedRefs" ((PVar "defined") (PVar "acc") (PCon "CDict" (PVar "name") (PVar "routes"))) (EBinOp "::" (EApp (EApp (EVar "valueKey") (EVar "defined")) (EVar "name")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "routeRefs")) (EVar "routes")) (EVar "acc"))))
(DFunDef false "closedRefs" (PWild (PVar "acc") (PCon "CMethod" PWild (PVar "evidence"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "routeRefs")) (EBinOp "::" (EFieldAccess (EVar "evidence") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "evidence") "mePrereqs") (EFieldAccess (EVar "evidence") "meContext")))) (EVar "acc")))
(DFunDef false "closedRefs" (PWild (PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "definedKeys" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "definedKeys" ((PVar "groups") (PVar "impls")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "setInPlace") (EApp (EVar "bindKey") (EVar "b"))) (ELit LUnit)) (EVar "s")))) (EVar "groups"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "setInPlace") (EApp (EVar "implKey") (EVar "e"))) (ELit LUnit)) (EVar "s")))) (EVar "impls"))) (DoExpr (EVar "s"))))
(DTypeSig false "canonKey" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonKey" ((PVar "defined") (PVar "n")) (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (DoExpr (EIf (EApp (EApp (EVar "has") (EVar "n")) (EVar "defined")) (EVar "n") (EIf (EApp (EApp (EVar "has") (EVar "mangled")) (EVar "defined")) (EVar "mangled") (EVar "n"))))))
(DTypeSig false "refGraph" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "refGraph" ((PVar "defined") (PVar "groups") (PVar "impls")) (EBlock (DoLet false false (PVar "g") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "addBindEdges") (EVar "defined")) (EVar "g")) (EVar "b")))) (EVar "groups"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "addImplEdges") (EVar "defined")) (EVar "g")) (EVar "e")))) (EVar "impls"))) (DoExpr (EVar "g"))))
(DTypeSig false "addBindEdges" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "CBind") (TyCon "Unit")))))
(DFunDef false "addBindEdges" ((PVar "defined") (PVar "g") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "addEdges") (EVar "defined")) (EVar "g")) (EVar "name")) (EApp (EApp (EDictApp "flatMap") (EVar "refsClause")) (EVar "clauses"))))
(DTypeSig false "addImplEdges" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "CImplEntry") (TyCon "Unit")))))
(DFunDef false "addImplEdges" ((PVar "defined") (PVar "g") (PCon "CImplEntry" (PVar "method") PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "addEdges") (EVar "defined")) (EVar "g")) (EVar "method")) (EApp (EVar "refsImplBody") (EVar "body"))))
(DTypeSig false "addEdges" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "addEdges" ((PVar "defined") (PVar "g") (PVar "key") (PVar "refs")) (EApp (EApp (EApp (EVar "setInPlace") (EVar "key")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "canonKey") (EVar "defined"))) (EVar "refs")) (EApp (EApp (EApp (EVar "findWithDefault") (EListLit)) (EVar "key")) (EVar "g")))) (EVar "g")))
(DTypeSig false "refsE" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsE" ((PCon "CLit" PWild)) (EListLit))
(DFunDef false "refsE" ((PCon "CVar" (PVar "x") PWild)) (EListLit (EVar "x")))
(DFunDef false "refsE" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "++" (EApp (EVar "refsE") (EVar "f")) (EApp (EApp (EDictApp "flatMap") (EVar "refsE")) (EVar "args"))))
(DFunDef false "refsE" ((PCon "CLam" PWild (PVar "body"))) (EApp (EVar "refsE") (EVar "body")))
(DFunDef false "refsE" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "++" (EApp (EVar "refsE") (EVar "e1")) (EApp (EVar "refsE") (EVar "e2"))))
(DFunDef false "refsE" ((PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "refsBind")) (EVar "binds")) (EApp (EVar "refsE") (EVar "body"))))
(DFunDef false "refsE" ((PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "++" (EApp (EVar "refsE") (EVar "scrut")) (EApp (EApp (EDictApp "flatMap") (EVar "refsArm")) (EVar "arms"))))
(DFunDef false "refsE" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "++" (EApp (EVar "refsE") (EVar "scrut")) (EApp (EApp (EDictApp "flatMap") (EVar "refsArm")) (EVar "arms"))))
(DFunDef false "refsE" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "refsE") (EVar "c")) (EApp (EVar "refsE") (EVar "t"))) (EApp (EVar "refsE") (EVar "f"))))
(DFunDef false "refsE" ((PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "++" (EApp (EVar "refsE") (EVar "l")) (EApp (EVar "refsE") (EVar "r"))))
(DFunDef false "refsE" ((PCon "CUnOp" PWild (PVar "x") PWild)) (EApp (EVar "refsE") (EVar "x")))
(DFunDef false "refsE" ((PCon "CTuple" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "refsE")) (EVar "es")))
(DFunDef false "refsE" ((PCon "CList" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "refsE")) (EVar "es")))
(DFunDef false "refsE" ((PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EDictApp "flatMap") (EVar "refsField")) (EVar "fields")))
(DFunDef false "refsE" ((PCon "CFieldAccess" (PVar "e") PWild PWild PWild)) (EApp (EVar "refsE") (EVar "e")))
(DFunDef false "refsE" ((PCon "CRecordUpdate" PWild (PVar "base") (PVar "updates"))) (EBinOp "++" (EApp (EVar "refsE") (EVar "base")) (EApp (EApp (EDictApp "flatMap") (EVar "refsField")) (EVar "updates"))))
(DFunDef false "refsE" ((PCon "CVariantUpdate" PWild (PVar "base") (PVar "updates"))) (EBinOp "++" (EApp (EVar "refsE") (EVar "base")) (EApp (EApp (EDictApp "flatMap") (EVar "refsField")) (EVar "updates"))))
(DFunDef false "refsE" ((PCon "CArray" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "refsE")) (EVar "es")))
(DFunDef false "refsE" ((PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "refsE") (EVar "lo")) (EApp (EVar "refsE") (EVar "hi"))))
(DFunDef false "refsE" ((PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "++" (EApp (EVar "refsE") (EVar "lo")) (EApp (EVar "refsE") (EVar "hi"))))
(DFunDef false "refsE" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "flatMap") (EVar "refsStmt")) (EVar "stmts")))
(DFunDef false "refsE" ((PCon "CMethod" (PVar "name") PWild)) (EListLit (EVar "name")))
(DFunDef false "refsE" ((PCon "CDict" (PVar "name") PWild)) (EListLit (EVar "name")))
(DFunDef false "refsE" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DTypeSig false "refsBind" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsBind" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "refsClause")) (EVar "clauses")))
(DTypeSig false "refsClause" (TyFun (TyCon "CClause") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsClause" ((PCon "CClause" PWild (PVar "body"))) (EApp (EVar "refsE") (EVar "body")))
(DTypeSig false "refsArm" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsArm" ((PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "refsGuard")) (EVar "guards")) (EApp (EVar "refsE") (EVar "body"))))
(DFunDef false "refsArm" ((PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "refsGuard")) (EVar "guards")))
(DTypeSig false "refsGuard" (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsGuard" ((PCon "CGBool" (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DFunDef false "refsGuard" ((PCon "CGBind" PWild (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DTypeSig false "refsStmt" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsStmt" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DFunDef false "refsStmt" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DFunDef false "refsStmt" ((PCon "CSAssign" PWild (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DTypeSig false "refsField" (TyFun (TyCon "CField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsField" ((PCon "CField" PWild PWild (PVar "e"))) (EApp (EVar "refsE") (EVar "e")))
(DTypeSig false "refsImplBody" (TyFun (TyCon "CImplBody") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refsImplBody" ((PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body"))) (EApp (EVar "refsE") (EVar "body")))
(DFunDef false "refsImplBody" ((PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body"))) (EApp (EVar "refsE") (EVar "body")))
