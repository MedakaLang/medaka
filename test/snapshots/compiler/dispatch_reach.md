# META
source_lines=95
stages=DESUGAR,MARK
# SOURCE
import support.symbol_encoding.{encodePair}

-- Callers supply strict value-initializer roots and build emission plans over
-- the filtered program. Constructor facts remain intact for stable identities.

import frontend.ast.{Route(..)}
import ir.core_ir.{
  CProgram(..),
  CExpr(..),
  MethodEvidence(..),
  CBind(..),
  CImplEntry(..),
  CImplBody(..),
  entryKey,
}
import ir.core_walk.{foldExpr, clauseBody}
import support.util.{filterList}
import support.graph.{markReachable}
import backend.emit_support.{forEachU}
import hash_map.{HashMap, new, insertInPlace, has, getOr}

-- A closed program (the VM's, or a whole Wasm module's) constructs every dictionary
-- from an RKey in this artifact.
-- Reaching an instance retains all its slots, including unused defaults, and
-- their dependencies. Imported or host-created dictionaries are not supported.
export
reachProgram : List String -> CProgram -> CProgram
reachProgram valueRoots (CProgram groups ctorArs ctorTypes impls mctx facts) =
  let defined = definedKeys groups
  let graph = new ()
  let add key refs = insertInPlace key (refs ++ getOr [] key graph) graph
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

definedKeys : List CBind -> HashMap String Unit
definedKeys groups =
  let s = new ()
  forEachU (b => insertInPlace (bindKey b) () s) groups
  s

canonKey : HashMap String Unit -> String -> String
canonKey defined n =
  let mangled = encodePair "core" n
  if has n defined then n else if has mangled defined then mangled else n
# DESUGAR
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CExpr" true) (mem "MethodEvidence" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "clauseBody" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("support" "graph") ((mem "markReachable" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "forEachU" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "has" false) (mem "getOr" false))))
(DTypeSig true "reachProgram" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "reachProgram" ((PVar "valueRoots") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "defined") (EApp (EVar "definedKeys") (EVar "groups"))) (DoLet false false (PVar "graph") (EApp (EVar "new") (ELit LUnit))) (DoLet false true (PVar "add") (ELam ((PVar "key")) (ELam ((PVar "refs")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "++" (EVar "refs") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "graph")))) (EVar "graph"))))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "add") (EApp (EApp (EVar "valueKey") (EVar "defined")) (EVar "name"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "clause")) (EApp (EApp (EApp (EVar "foldExpr") (EApp (EVar "closedRefs") (EVar "defined"))) (EListLit)) (EApp (EVar "clauseBody") (EVar "clause"))))) (EVar "clauses"))))) (EVar "groups"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "body") (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "expr"))) () (EVar "expr")) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "expr"))) () (EVar "expr")))) (DoExpr (EApp (EApp (EVar "add") (EApp (EVar "routeKey") (EApp (EVar "entryKey") (EVar "entry")))) (EApp (EApp (EApp (EVar "foldExpr") (EApp (EVar "closedRefs") (EVar "defined"))) (EListLit)) (EVar "body"))))))) (EVar "impls"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "markReachable") (EVar "graph")) (EVar "seen")) (EApp (EApp (EVar "map") (EApp (EVar "valueKey") (EVar "defined"))) (EVar "valueRoots")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "has") (EApp (EApp (EVar "valueKey") (EVar "defined")) (EApp (EVar "bindKey") (EVar "b")))) (EVar "seen")))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "has") (EApp (EVar "routeKey") (EApp (EVar "entryKey") (EVar "e")))) (EVar "seen")))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "bindKey" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "bindKey" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))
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
(DTypeSig false "definedKeys" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "definedKeys" ((PVar "groups")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "bindKey") (EVar "b"))) (ELit LUnit)) (EVar "s")))) (EVar "groups"))) (DoExpr (EVar "s"))))
(DTypeSig false "canonKey" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonKey" ((PVar "defined") (PVar "n")) (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (DoExpr (EIf (EApp (EApp (EVar "has") (EVar "n")) (EVar "defined")) (EVar "n") (EIf (EApp (EApp (EVar "has") (EVar "mangled")) (EVar "defined")) (EVar "mangled") (EVar "n"))))))
# MARK
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CExpr" true) (mem "MethodEvidence" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "clauseBody" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("support" "graph") ((mem "markReachable" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "forEachU" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "has" false) (mem "getOr" false))))
(DTypeSig true "reachProgram" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "reachProgram" ((PVar "valueRoots") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "defined") (EApp (EVar "definedKeys") (EVar "groups"))) (DoLet false false (PVar "graph") (EApp (EVar "new") (ELit LUnit))) (DoLet false true (PVar "add") (ELam ((PVar "key")) (ELam ((PVar "refs")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "++" (EVar "refs") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "graph")))) (EVar "graph"))))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EMethodRef "add") (EApp (EApp (EVar "valueKey") (EVar "defined")) (EVar "name"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "clause")) (EApp (EApp (EApp (EVar "foldExpr") (EApp (EVar "closedRefs") (EVar "defined"))) (EListLit)) (EApp (EVar "clauseBody") (EVar "clause"))))) (EVar "clauses"))))) (EVar "groups"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "body") (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "expr"))) () (EVar "expr")) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "expr"))) () (EVar "expr")))) (DoExpr (EApp (EApp (EMethodRef "add") (EApp (EVar "routeKey") (EApp (EVar "entryKey") (EVar "entry")))) (EApp (EApp (EApp (EVar "foldExpr") (EApp (EVar "closedRefs") (EVar "defined"))) (EListLit)) (EVar "body"))))))) (EVar "impls"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "markReachable") (EVar "graph")) (EVar "seen")) (EApp (EApp (EMethodRef "map") (EApp (EVar "valueKey") (EVar "defined"))) (EVar "valueRoots")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "has") (EApp (EApp (EVar "valueKey") (EVar "defined")) (EApp (EVar "bindKey") (EVar "b")))) (EVar "seen")))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "has") (EApp (EVar "routeKey") (EApp (EVar "entryKey") (EVar "e")))) (EVar "seen")))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "bindKey" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "bindKey" ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))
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
(DTypeSig false "definedKeys" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "definedKeys" ((PVar "groups")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "bindKey") (EVar "b"))) (ELit LUnit)) (EVar "s")))) (EVar "groups"))) (DoExpr (EVar "s"))))
(DTypeSig false "canonKey" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonKey" ((PVar "defined") (PVar "n")) (EBlock (DoLet false false (PVar "mangled") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (DoExpr (EIf (EApp (EApp (EVar "has") (EVar "n")) (EVar "defined")) (EVar "n") (EIf (EApp (EApp (EVar "has") (EVar "mangled")) (EVar "defined")) (EVar "mangled") (EVar "n"))))))
