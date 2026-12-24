# META
source_lines=132
stages=DESUGAR,MARK
# SOURCE
import support.symbol_encoding.{encodePair}

-- Callers supply strict value-initializer roots and build emission plans over
-- the filtered program. Constructor facts remain intact for stable identities.

import frontend.ast.{Route(..)}
import ir.core_ir.{
  CProgram(..),
  CClause(..),
  CExpr(..),
  MethodEvidence(..),
  CBind(..),
  CImplEntry(..),
  CImplBody(..),
  entryKey,
}
import ir.core_walk.{foldExpr, clauseBody}
import support.util.{filterList}
import hash_map.{
  HashMap, new, insertInPlace, has, getOr, getOrInsertWithInPlace
}

-- What a body can make a run use: a top-level binding or an instance.  Neither
-- case is a failure, so `Result` would misname both.
-- lint-disable-next-line rule-clone-type
data Reached = Function String | Instance String

-- [functions] and [instances] hold each one's bodies, [resolved] the binding a
-- name of the Core reads, and the marks what is on the worklist or walked.
data Reach = Reach {
  functions : HashMap String (List CExpr),
  instances : HashMap String (List CExpr),
  resolved : HashMap String (Option String),
  markedFunctions : HashMap String Unit,
  markedInstances : HashMap String Unit,
}

-- A closed program (the VM's, or a whole native or Wasm module's) constructs
-- every dictionary from an RKey in this artifact.
-- Reaching an instance retains all its slots, including unused defaults, and
-- their dependencies. Imported or host-created dictionaries are not supported.
-- Only reached bodies are walked, each once.
export
reachProgram : List String -> CProgram -> CProgram
reachProgram valueRoots (CProgram groups ctorArs ctorTypes impls mctx facts) =
  let reach = Reach {
    functions = new (),
    instances = new (),
    resolved = new (),
    markedFunctions = new (),
    markedInstances = new (),
  }
  each
    ((CBind name clauses _ _) =>
      addBodies name (map clauseBody clauses) reach.functions)
    groups
  each
    (entry => addBodies (entryKey entry) [entryBody entry] reach.instances)
    impls
  walkReached reach (fold (markFunction reach) [] valueRoots)
  CProgram
    (filterList ((CBind name _ _ _) => has name reach.markedFunctions) groups)
    ctorArs
    ctorTypes
    (filterList (entry => has (entryKey entry) reach.markedInstances) impls)
    mctx
    facts

addBodies : String -> List CExpr -> HashMap String (List CExpr) -> Unit
addBodies key bodies table =
  insertInPlace key (bodies ++ getOr [] key table) table

entryBody : CImplEntry -> CExpr
entryBody (CImplEntry _ _ _ (CImplTagged _ _ _ _ _ _ body)) = body
entryBody (CImplEntry _ _ _ (CImplDefault _ _ _ _ _ _ body)) = body

walkReached : Reach -> List Reached -> Unit
walkReached _ [] = ()
walkReached reach ((Function name) :: work) =
  walkReached reach (markBodies reach work (getOr [] name reach.functions))
walkReached reach ((Instance key) :: work) =
  walkReached reach (markBodies reach work (getOr [] key reach.instances))

markBodies : Reach -> List Reached -> List CExpr -> List Reached
markBodies reach = fold (foldExpr (markRefs reach))

markRefs : Reach -> List Reached -> CExpr -> List Reached
markRefs reach work (CVar name _) = markFunction reach work name
markRefs reach work (CDict name routes) =
  fold (markRoute reach) (markFunction reach work name) routes
markRefs reach work (CMethod _ evidence) =
  fold
    (markRoute reach)
    work
    (evidence.meDispatch :: evidence.mePrereqs ++ evidence.meContext)
markRefs _ work _ = work

-- [work] with the binding [name] reads, when it is one not marked before.
markFunction : Reach -> List Reached -> String -> List Reached
markFunction reach work name =
  match getOrInsertWithInPlace (bindingOf reach.functions) name reach.resolved
    Some binding if not (has binding reach.markedFunctions) =>
      insertInPlace binding () reach.markedFunctions
      Function binding :: work
    _ => work

markRoute : Reach -> List Reached -> Route -> List Reached
markRoute reach = go
  where
    go work (RKey key reqs supers) =
      fold go (markInstance reach work key) (reqs ++ supers)
    go work (RProj route _) = go work route
    go work RNone = work
    go work (RDict _) = work
    go work (RDictFwd _) = work
    go work (RScalar _) = work

markInstance : Reach -> List Reached -> String -> List Reached
markInstance reach work key
  | has key reach.markedInstances = work
  | otherwise =
    insertInPlace key () reach.markedInstances
    Instance key :: work

-- The top-level binding a name in the Core reads: its own spelling, or its
-- spelling as a `core` export.  A local's name reads none.
bindingOf : HashMap String (List CExpr) -> String -> Option String
bindingOf functions name
  | has name functions = Some name
  | otherwise =
    let exported = encodePair "core" name
    if has exported functions then Some exported else None
# DESUGAR
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CClause" true) (mem "CExpr" true) (mem "MethodEvidence" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "clauseBody" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "has" false) (mem "getOr" false) (mem "getOrInsertWithInPlace" false))))
(DData Private "Reached" () ((variant "Function" (ConPos (TyCon "String"))) (variant "Instance" (ConPos (TyCon "String")))) ())
(DData Private "Reach" () ((variant "Reach" (ConNamed (field "functions" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CExpr")))) (field "instances" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CExpr")))) (field "resolved" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))) (field "markedFunctions" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "markedInstances" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig true "reachProgram" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "reachProgram" ((PVar "valueRoots") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "reach") (ERecordCreate "Reach" ((fa "functions" (EApp (EVar "new") (ELit LUnit))) (fa "instances" (EApp (EVar "new") (ELit LUnit))) (fa "resolved" (EApp (EVar "new") (ELit LUnit))) (fa "markedFunctions" (EApp (EVar "new") (ELit LUnit))) (fa "markedInstances" (EApp (EVar "new") (ELit LUnit)))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "addBodies") (EVar "name")) (EApp (EApp (EVar "map") (EVar "clauseBody")) (EVar "clauses"))) (EFieldAccess (EVar "reach") "functions")))) (EVar "groups"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "entry")) (EApp (EApp (EApp (EVar "addBodies") (EApp (EVar "entryKey") (EVar "entry"))) (EListLit (EApp (EVar "entryBody") (EVar "entry")))) (EFieldAccess (EVar "reach") "instances")))) (EVar "impls"))) (DoExpr (EApp (EApp (EVar "walkReached") (EVar "reach")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "markFunction") (EVar "reach"))) (EListLit)) (EVar "valueRoots")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "filterList") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EApp (EApp (EVar "has") (EVar "name")) (EFieldAccess (EVar "reach") "markedFunctions")))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "filterList") (ELam ((PVar "entry")) (EApp (EApp (EVar "has") (EApp (EVar "entryKey") (EVar "entry"))) (EFieldAccess (EVar "reach") "markedInstances")))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "addBodies" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CExpr"))) (TyCon "Unit")))))
(DFunDef false "addBodies" ((PVar "key") (PVar "bodies") (PVar "table")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "++" (EVar "bodies") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "table")))) (EVar "table")))
(DTypeSig false "entryBody" (TyFun (TyCon "CImplEntry") (TyCon "CExpr")))
(DFunDef false "entryBody" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EVar "body"))
(DFunDef false "entryBody" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EVar "body"))
(DTypeSig false "walkReached" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyCon "Unit"))))
(DFunDef false "walkReached" (PWild (PList)) (ELit LUnit))
(DFunDef false "walkReached" ((PVar "reach") (PCons (PCon "Function" (PVar "name")) (PVar "work"))) (EApp (EApp (EVar "walkReached") (EVar "reach")) (EApp (EApp (EApp (EVar "markBodies") (EVar "reach")) (EVar "work")) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "name")) (EFieldAccess (EVar "reach") "functions")))))
(DFunDef false "walkReached" ((PVar "reach") (PCons (PCon "Instance" (PVar "key")) (PVar "work"))) (EApp (EApp (EVar "walkReached") (EVar "reach")) (EApp (EApp (EApp (EVar "markBodies") (EVar "reach")) (EVar "work")) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EFieldAccess (EVar "reach") "instances")))))
(DTypeSig false "markBodies" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "Reached"))))))
(DFunDef false "markBodies" ((PVar "reach")) (EApp (EVar "fold") (EApp (EVar "foldExpr") (EApp (EVar "markRefs") (EVar "reach")))))
(DTypeSig false "markRefs" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "Reached"))))))
(DFunDef false "markRefs" ((PVar "reach") (PVar "work") (PCon "CVar" (PVar "name") PWild)) (EApp (EApp (EApp (EVar "markFunction") (EVar "reach")) (EVar "work")) (EVar "name")))
(DFunDef false "markRefs" ((PVar "reach") (PVar "work") (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "markRoute") (EVar "reach"))) (EApp (EApp (EApp (EVar "markFunction") (EVar "reach")) (EVar "work")) (EVar "name"))) (EVar "routes")))
(DFunDef false "markRefs" ((PVar "reach") (PVar "work") (PCon "CMethod" PWild (PVar "evidence"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "markRoute") (EVar "reach"))) (EVar "work")) (EBinOp "::" (EFieldAccess (EVar "evidence") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "evidence") "mePrereqs") (EFieldAccess (EVar "evidence") "meContext")))))
(DFunDef false "markRefs" (PWild (PVar "work") PWild) (EVar "work"))
(DTypeSig false "markFunction" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Reached"))))))
(DFunDef false "markFunction" ((PVar "reach") (PVar "work") (PVar "name")) (EMatch (EApp (EApp (EApp (EVar "getOrInsertWithInPlace") (EApp (EVar "bindingOf") (EFieldAccess (EVar "reach") "functions"))) (EVar "name")) (EFieldAccess (EVar "reach") "resolved")) (arm (PCon "Some" (PVar "binding")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "binding")) (EFieldAccess (EVar "reach") "markedFunctions"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "binding")) (ELit LUnit)) (EFieldAccess (EVar "reach") "markedFunctions"))) (DoExpr (EBinOp "::" (EApp (EVar "Function") (EVar "binding")) (EVar "work"))))) (arm PWild () (EVar "work"))))
(DTypeSig false "markRoute" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "Reached"))))))
(DFunDef false "markRoute" ((PVar "reach")) (ELetGroup ((lgb "go" (clause ((PVar "work") (PCon "RKey" (PVar "key") (PVar "reqs") (PVar "supers"))) (EApp (EApp (EApp (EVar "fold") (EVar "go")) (EApp (EApp (EApp (EVar "markInstance") (EVar "reach")) (EVar "work")) (EVar "key"))) (EBinOp "++" (EVar "reqs") (EVar "supers")))) (clause ((PVar "work") (PCon "RProj" (PVar "route") PWild)) (EApp (EApp (EVar "go") (EVar "work")) (EVar "route"))) (clause ((PVar "work") (PCon "RNone")) (EVar "work")) (clause ((PVar "work") (PCon "RDict" PWild)) (EVar "work")) (clause ((PVar "work") (PCon "RDictFwd" PWild)) (EVar "work")) (clause ((PVar "work") (PCon "RScalar" PWild)) (EVar "work")))) (EVar "go")))
(DTypeSig false "markInstance" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Reached"))))))
(DFunDef false "markInstance" ((PVar "reach") (PVar "work") (PVar "key")) (EIf (EApp (EApp (EVar "has") (EVar "key")) (EFieldAccess (EVar "reach") "markedInstances")) (EVar "work") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (ELit LUnit)) (EFieldAccess (EVar "reach") "markedInstances"))) (DoExpr (EBinOp "::" (EApp (EVar "Instance") (EVar "key")) (EVar "work")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "bindingOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CExpr"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "bindingOf" ((PVar "functions") (PVar "name")) (EIf (EApp (EApp (EVar "has") (EVar "name")) (EVar "functions")) (EApp (EVar "Some") (EVar "name")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "has") (EVar "exported")) (EVar "functions")) (EApp (EVar "Some") (EVar "exported")) (EVar "None")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CClause" true) (mem "CExpr" true) (mem "MethodEvidence" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "clauseBody" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "has" false) (mem "getOr" false) (mem "getOrInsertWithInPlace" false))))
(DData Private "Reached" () ((variant "Function" (ConPos (TyCon "String"))) (variant "Instance" (ConPos (TyCon "String")))) ())
(DData Private "Reach" () ((variant "Reach" (ConNamed (field "functions" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CExpr")))) (field "instances" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CExpr")))) (field "resolved" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))) (field "markedFunctions" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "markedInstances" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig true "reachProgram" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "reachProgram" ((PVar "valueRoots") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "reach") (ERecordCreate "Reach" ((fa "functions" (EApp (EVar "new") (ELit LUnit))) (fa "instances" (EApp (EVar "new") (ELit LUnit))) (fa "resolved" (EApp (EVar "new") (ELit LUnit))) (fa "markedFunctions" (EApp (EVar "new") (ELit LUnit))) (fa "markedInstances" (EApp (EVar "new") (ELit LUnit)))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "addBodies") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "clauseBody")) (EVar "clauses"))) (EFieldAccess (EVar "reach") "functions")))) (EVar "groups"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "entry")) (EApp (EApp (EApp (EVar "addBodies") (EApp (EVar "entryKey") (EVar "entry"))) (EListLit (EApp (EVar "entryBody") (EVar "entry")))) (EFieldAccess (EVar "reach") "instances")))) (EVar "impls"))) (DoExpr (EApp (EApp (EVar "walkReached") (EVar "reach")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "markFunction") (EVar "reach"))) (EListLit)) (EVar "valueRoots")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "filterList") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EApp (EApp (EVar "has") (EVar "name")) (EFieldAccess (EVar "reach") "markedFunctions")))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "filterList") (ELam ((PVar "entry")) (EApp (EApp (EVar "has") (EApp (EVar "entryKey") (EVar "entry"))) (EFieldAccess (EVar "reach") "markedInstances")))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "addBodies" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CExpr"))) (TyCon "Unit")))))
(DFunDef false "addBodies" ((PVar "key") (PVar "bodies") (PVar "table")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "++" (EVar "bodies") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "table")))) (EVar "table")))
(DTypeSig false "entryBody" (TyFun (TyCon "CImplEntry") (TyCon "CExpr")))
(DFunDef false "entryBody" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EVar "body"))
(DFunDef false "entryBody" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EVar "body"))
(DTypeSig false "walkReached" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyCon "Unit"))))
(DFunDef false "walkReached" (PWild (PList)) (ELit LUnit))
(DFunDef false "walkReached" ((PVar "reach") (PCons (PCon "Function" (PVar "name")) (PVar "work"))) (EApp (EApp (EVar "walkReached") (EVar "reach")) (EApp (EApp (EApp (EVar "markBodies") (EVar "reach")) (EVar "work")) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "name")) (EFieldAccess (EVar "reach") "functions")))))
(DFunDef false "walkReached" ((PVar "reach") (PCons (PCon "Instance" (PVar "key")) (PVar "work"))) (EApp (EApp (EVar "walkReached") (EVar "reach")) (EApp (EApp (EApp (EVar "markBodies") (EVar "reach")) (EVar "work")) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EFieldAccess (EVar "reach") "instances")))))
(DTypeSig false "markBodies" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "Reached"))))))
(DFunDef false "markBodies" ((PVar "reach")) (EApp (EMethodRef "fold") (EApp (EVar "foldExpr") (EApp (EVar "markRefs") (EVar "reach")))))
(DTypeSig false "markRefs" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "Reached"))))))
(DFunDef false "markRefs" ((PVar "reach") (PVar "work") (PCon "CVar" (PVar "name") PWild)) (EApp (EApp (EApp (EVar "markFunction") (EVar "reach")) (EVar "work")) (EVar "name")))
(DFunDef false "markRefs" ((PVar "reach") (PVar "work") (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "markRoute") (EVar "reach"))) (EApp (EApp (EApp (EVar "markFunction") (EVar "reach")) (EVar "work")) (EVar "name"))) (EVar "routes")))
(DFunDef false "markRefs" ((PVar "reach") (PVar "work") (PCon "CMethod" PWild (PVar "evidence"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "markRoute") (EVar "reach"))) (EVar "work")) (EBinOp "::" (EFieldAccess (EVar "evidence") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "evidence") "mePrereqs") (EFieldAccess (EVar "evidence") "meContext")))))
(DFunDef false "markRefs" (PWild (PVar "work") PWild) (EVar "work"))
(DTypeSig false "markFunction" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Reached"))))))
(DFunDef false "markFunction" ((PVar "reach") (PVar "work") (PVar "name")) (EMatch (EApp (EApp (EApp (EVar "getOrInsertWithInPlace") (EApp (EVar "bindingOf") (EFieldAccess (EVar "reach") "functions"))) (EVar "name")) (EFieldAccess (EVar "reach") "resolved")) (arm (PCon "Some" (PVar "binding")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "binding")) (EFieldAccess (EVar "reach") "markedFunctions"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "binding")) (ELit LUnit)) (EFieldAccess (EVar "reach") "markedFunctions"))) (DoExpr (EBinOp "::" (EApp (EVar "Function") (EVar "binding")) (EVar "work"))))) (arm PWild () (EVar "work"))))
(DTypeSig false "markRoute" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "Reached"))))))
(DFunDef false "markRoute" ((PVar "reach")) (ELetGroup ((lgb "go" (clause ((PVar "work") (PCon "RKey" (PVar "key") (PVar "reqs") (PVar "supers"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "go")) (EApp (EApp (EApp (EVar "markInstance") (EVar "reach")) (EVar "work")) (EVar "key"))) (EBinOp "++" (EVar "reqs") (EVar "supers")))) (clause ((PVar "work") (PCon "RProj" (PVar "route") PWild)) (EApp (EApp (EVar "go") (EVar "work")) (EVar "route"))) (clause ((PVar "work") (PCon "RNone")) (EVar "work")) (clause ((PVar "work") (PCon "RDict" PWild)) (EVar "work")) (clause ((PVar "work") (PCon "RDictFwd" PWild)) (EVar "work")) (clause ((PVar "work") (PCon "RScalar" PWild)) (EVar "work")))) (EVar "go")))
(DTypeSig false "markInstance" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "Reached")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Reached"))))))
(DFunDef false "markInstance" ((PVar "reach") (PVar "work") (PVar "key")) (EIf (EApp (EApp (EVar "has") (EVar "key")) (EFieldAccess (EVar "reach") "markedInstances")) (EVar "work") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (ELit LUnit)) (EFieldAccess (EVar "reach") "markedInstances"))) (DoExpr (EBinOp "::" (EApp (EVar "Instance") (EVar "key")) (EVar "work")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "bindingOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CExpr"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "bindingOf" ((PVar "functions") (PVar "name")) (EIf (EApp (EApp (EVar "has") (EVar "name")) (EVar "functions")) (EApp (EVar "Some") (EVar "name")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "has") (EVar "exported")) (EVar "functions")) (EApp (EVar "Some") (EVar "exported")) (EVar "None")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
