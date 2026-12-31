# META
source_lines=168
stages=DESUGAR,MARK
# SOURCE
-- A module's top-level functions and values: their clauses grouped by name,
-- installed into the module's cells, and initialised in the carried order.

import eval.clauses.{
  SitedClause(..), funClauseToClause, orClauses, groupSite, clauseClosure,
  isNullary
}
import eval.env.{findCell}
import eval.expr.{eval}
import eval.value.{Value(..), EvalEnv}
import frontend.ast.{Loc, FunClause, LetBind(..), Decl(..)}
import support.ordmap.{OrdMap, omEmpty, omFromPairs, omLookup}
import support.util.{
  dedup, preludeModuleId, contains, reverseL, lookupAssoc, isEmptyL, filterList
}
import types.program_facts.{ProgramFacts}

-- A top-level binding with no parameters is a value, whose cell holds `VUninit` until
-- `groupInits` runs it; `main` stays a deferred expression.
topGroupValue : EvalEnv (Value e) -> String -> List SitedClause -> Value e
topGroupValue env name clauses = topClausesValue env name (orClauses clauses)

topClausesValue : EvalEnv (Value e) -> String -> List SitedClause -> Value e
topClausesValue env name [SitedClause pats body site]
  | isNullary pats =
    if name == "main" then VThunk (_ => eval env body) else VUninit
  | otherwise = VClosure env pats body site
topClausesValue env _ clauses =
  VMulti (map (clauseClosure env (groupSite clauses)) clauses)

-- Run the initialiser of each of [names] in order into the value's cell, skipping
-- a name [inits] lacks: the carried order lists values by source name.
runInits : List (String, (Ref (Value e), Unit -> <e> Value e)) ->
  List String ->
  <e> Unit
runInits inits names =
  let index = omFromPairs (reverseL inits) omEmpty
  each (runInit index) names

runInit : OrdMap (Ref (Value e), Unit -> <e> Value e) -> String -> <e> Unit
runInit index name = match omLookup name index
  Some (cell, run) => cell := run ()
  None => ()

-- The initialisers of the value groups of [groups] (one clause, no parameters,
-- not `main`), in source order, each writing into its cell of [cells].
export
groupInits : EvalEnv (Value e) ->
  List (String, Ref (Value e)) ->
  List (String, List SitedClause) ->
  List (String, (Ref (Value e), Unit -> <e> Value e))
groupInits env cells groups = flatMap (groupInit env cells) groups

groupInit : EvalEnv (Value e) ->
  List (String, Ref (Value e)) ->
  (String, List SitedClause) ->
  List (String, (Ref (Value e), Unit -> <e> Value e))
groupInit env cells (name, clauses) = match orClauses clauses
  [SitedClause pats body _] =>
    if isNullary pats && name /= "main" then
      [(name, (findCell cells name, _ => eval env body))]
    else
      []
  _ => []

-- Initialise one scope's values: the prelude's (row `core`, always first) or module
-- [mid]'s, whose row follows it even when it is itself named `core`.  Carried order
-- when typed (no row is an internal error), source order when untyped.
export
initScope : ProgramFacts ->
  Bool ->
  String ->
  List (String, (Ref (Value e), Unit -> <e> Value e)) ->
  <e> Unit
initScope facts isPrelude mid inits = match facts.pfInitOrders
  None => runInits inits (map fst inits)
  Some rows =>
    match lookupAssoc mid (if isPrelude then rows else afterPrelude rows)
      Some names => runInits inits names
      None =>
        panic "internal error: no initialisation order for module `\{mid}`"

afterPrelude : List (String, List String) -> List (String, List String)
afterPrelude ((mid, _) :: rest)
  | mid == preludeModuleId = rest
afterPrelude rows = rows

funDefs : List Decl -> List (String, SitedClause)
-- The typechecker flattens declarations too.  This copy keeps each clause's site, and an
-- untyped program is evaluated with no typechecker.
funDefs [] = []
funDefs ((DFunDef _ n pats body site _) :: rest) =
  (n, SitedClause pats body site) :: funDefs rest
-- Each binding of a top-level `let rec … with …` is a function of its clauses.
funDefs ((DLetGroup _ binds) :: rest) = letGroupDefs binds ++ funDefs rest
funDefs ((DAttrib _ d) :: rest) = funDefs (d :: rest)
funDefs (_ :: rest) = funDefs rest

letGroupDefs : List LetBind -> List (String, SitedClause)
letGroupDefs [] = []
letGroupDefs ((LetBind n clauses site _) :: rest) =
  map (clauseDef n site) clauses ++ letGroupDefs rest

clauseDef : String -> Loc -> FunClause -> (String, SitedClause)
clauseDef n site clause = (n, funClauseToClause site clause)

clausesForName : String -> List (String, SitedClause) -> List SitedClause
clausesForName name clauses =
  filterMap ((n, c) => if n == name then Some c else None) clauses

mkGroup : List (String, SitedClause) -> String -> (String, List SitedClause)
mkGroup defs name = (name, clausesForName name defs)

export
installGroups : EvalEnv (Value e) ->
  List (String, Ref (Value e)) ->
  List (String, List SitedClause) ->
  <e> Unit
installGroups env cells groups0 = go groups0
  where
    go [] = ()
    go ((n, clauses) :: rest) =
      findCell cells n := topGroupValue env n clauses
      go rest

export
funNamesOf : List Decl -> List String
funNamesOf decls = map fst (funDefs decls)

-- [decls] without the functions named in [names].
export
dropShadowed : List String -> List Decl -> List Decl
dropShadowed names decls = filterList (d => not (shadowedFun names d)) decls

shadowedFun : List String -> Decl -> Bool
shadowedFun names (DFunDef _ n _ _ _ _) = contains n names
shadowedFun _ _ = False

export
groupsOf : List Decl -> List (String, List SitedClause)
groupsOf decls =
  let defs = funDefs decls
  map (mkGroup defs) (dedup (map fst defs))

-- [facts] with the carried order keyed by the one module [rootId] this wrapper
-- runs: the program holds every checked module's values, and the prelude's too
-- when [preludeDecls] is empty (the prelude may itself be the program under test),
-- so those rows join in carried order.
export
oneModuleFacts : ProgramFacts -> List Decl -> String -> ProgramFacts
oneModuleFacts facts preludeDecls rootId = match facts.pfInitOrders
  Some rows =>
    let keyed =
      if isEmptyL preludeDecls then
        [(preludeModuleId, []), (rootId, flatMap snd rows)]
      else
        [
          (
            preludeModuleId,
            optionOr [] (lookupAssoc preludeModuleId rows),
          ),
          (
            rootId,
            flatMap snd (filterList (r => fst r /= preludeModuleId) rows),
          ),
        ]
    { facts | pfInitOrders = Some keyed }
  None => facts
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "clauses") ((mem "SitedClause" true) (mem "funClauseToClause" false) (mem "orClauses" false) (mem "groupSite" false) (mem "clauseClosure" false) (mem "isNullary" false))))
(DUse false (UseGroup ("eval" "env") ((mem "findCell" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "eval" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "FunClause" false) (mem "LetBind" true) (mem "Decl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "preludeModuleId" false) (mem "contains" false) (mem "reverseL" false) (mem "lookupAssoc" false) (mem "isEmptyL" false) (mem "filterList" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DTypeSig false "topGroupValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "topGroupValue" ((PVar "env") (PVar "name") (PVar "clauses")) (EApp (EApp (EApp (EVar "topClausesValue") (EVar "env")) (EVar "name")) (EApp (EVar "orClauses") (EVar "clauses"))))
(DTypeSig false "topClausesValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "topClausesValue" ((PVar "env") (PVar "name") (PList (PCon "SitedClause" (PVar "pats") (PVar "body") (PVar "site")))) (EIf (EApp (EVar "isNullary") (EVar "pats")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EVar "VThunk") (ELam (PWild) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "body")))) (EVar "VUninit")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "topClausesValue" ((PVar "env") PWild (PVar "clauses")) (EApp (EVar "VMulti") (EApp (EApp (EVar "map") (EApp (EApp (EVar "clauseClosure") (EVar "env")) (EApp (EVar "groupSite") (EVar "clauses")))) (EVar "clauses"))))
(DTypeSig false "runInits" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "runInits" ((PVar "inits") (PVar "names")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "inits"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "runInit") (EVar "index"))) (EVar "names")))))
(DTypeSig false "runInit" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "runInit" ((PVar "index") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "index")) (arm (PCon "Some" (PTuple (PVar "cell") (PVar "run"))) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "run") (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "groupInits" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "groupInits" ((PVar "env") (PVar "cells") (PVar "groups")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "groupInit") (EVar "env")) (EVar "cells"))) (EVar "groups")))
(DTypeSig false "groupInit" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "groupInit" ((PVar "env") (PVar "cells") (PTuple (PVar "name") (PVar "clauses"))) (EMatch (EApp (EVar "orClauses") (EVar "clauses")) (arm (PList (PCon "SitedClause" (PVar "pats") (PVar "body") PWild)) () (EIf (EBinOp "&&" (EApp (EVar "isNullary") (EVar "pats")) (EBinOp "/=" (EVar "name") (ELit (LString "main")))) (EListLit (ETuple (EVar "name") (ETuple (EApp (EApp (EVar "findCell") (EVar "cells")) (EVar "name")) (ELam (PWild) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "body")))))) (EListLit))) (arm PWild () (EListLit))))
(DTypeSig true "initScope" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))) (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "initScope" ((PVar "facts") (PVar "isPrelude") (PVar "mid") (PVar "inits")) (EMatch (EFieldAccess (EVar "facts") "pfInitOrders") (arm (PCon "None") () (EApp (EApp (EVar "runInits") (EVar "inits")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "inits")))) (arm (PCon "Some" (PVar "rows")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EIf (EVar "isPrelude") (EVar "rows") (EApp (EVar "afterPrelude") (EVar "rows")))) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EVar "runInits") (EVar "inits")) (EVar "names"))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: no initialisation order for module `")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`")))))))))
(DTypeSig false "afterPrelude" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "afterPrelude" ((PCons (PTuple (PVar "mid") PWild) (PVar "rest"))) (EIf (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EVar "rest") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "afterPrelude" ((PVar "rows")) (EVar "rows"))
(DTypeSig false "funDefs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SitedClause")))))
(DFunDef false "funDefs" ((PList)) (EListLit))
(DFunDef false "funDefs" ((PCons (PCon "DFunDef" PWild (PVar "n") (PVar "pats") (PVar "body") (PVar "site") PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EApp (EVar "SitedClause") (EVar "pats")) (EVar "body")) (EVar "site"))) (EApp (EVar "funDefs") (EVar "rest"))))
(DFunDef false "funDefs" ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "letGroupDefs") (EVar "binds")) (EApp (EVar "funDefs") (EVar "rest"))))
(DFunDef false "funDefs" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "funDefs") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "funDefs" ((PCons PWild (PVar "rest"))) (EApp (EVar "funDefs") (EVar "rest")))
(DTypeSig false "letGroupDefs" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SitedClause")))))
(DFunDef false "letGroupDefs" ((PList)) (EListLit))
(DFunDef false "letGroupDefs" ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EApp (EVar "clauseDef") (EVar "n")) (EVar "site"))) (EVar "clauses")) (EApp (EVar "letGroupDefs") (EVar "rest"))))
(DTypeSig false "clauseDef" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "FunClause") (TyTuple (TyCon "String") (TyCon "SitedClause"))))))
(DFunDef false "clauseDef" ((PVar "n") (PVar "site") (PVar "clause")) (ETuple (EVar "n") (EApp (EApp (EVar "funClauseToClause") (EVar "site")) (EVar "clause"))))
(DTypeSig false "clausesForName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SitedClause"))) (TyApp (TyCon "List") (TyCon "SitedClause")))))
(DFunDef false "clausesForName" ((PVar "name") (PVar "clauses")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "n") (PVar "c"))) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "c")) (EVar "None")))) (EVar "clauses")))
(DTypeSig false "mkGroup" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SitedClause"))) (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause"))))))
(DFunDef false "mkGroup" ((PVar "defs") (PVar "name")) (ETuple (EVar "name") (EApp (EApp (EVar "clausesForName") (EVar "name")) (EVar "defs"))))
(DTypeSig true "installGroups" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause")))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "installGroups" ((PVar "env") (PVar "cells") (PVar "groups0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "n") (PVar "clauses")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "findCell") (EVar "cells")) (EVar "n"))) (EApp (EApp (EApp (EVar "topGroupValue") (EVar "env")) (EVar "n")) (EVar "clauses")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "groups0"))))
(DTypeSig true "funNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "funNamesOf" ((PVar "decls")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "funDefs") (EVar "decls"))))
(DTypeSig true "dropShadowed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "dropShadowed" ((PVar "names") (PVar "decls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "shadowedFun") (EVar "names")) (EVar "d"))))) (EVar "decls")))
(DTypeSig false "shadowedFun" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "shadowedFun" ((PVar "names") (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "names")))
(DFunDef false "shadowedFun" (PWild PWild) (EVar "False"))
(DTypeSig true "groupsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause"))))))
(DFunDef false "groupsOf" ((PVar "decls")) (EBlock (DoLet false false (PVar "defs") (EApp (EVar "funDefs") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "mkGroup") (EVar "defs"))) (EApp (EVar "dedup") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "defs")))))))
(DTypeSig true "oneModuleFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "ProgramFacts")))))
(DFunDef false "oneModuleFacts" ((PVar "facts") (PVar "preludeDecls") (PVar "rootId")) (EMatch (EFieldAccess (EVar "facts") "pfInitOrders") (arm (PCon "Some" (PVar "rows")) () (EBlock (DoLet false false (PVar "keyed") (EIf (EApp (EVar "isEmptyL") (EVar "preludeDecls")) (EListLit (ETuple (EVar "preludeModuleId") (EListLit)) (ETuple (EVar "rootId") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "rows")))) (EListLit (ETuple (EVar "preludeModuleId") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupAssoc") (EVar "preludeModuleId")) (EVar "rows")))) (ETuple (EVar "rootId") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "fst") (EVar "r")) (EVar "preludeModuleId")))) (EVar "rows"))))))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "pfInitOrders" (EApp (EVar "Some") (EVar "keyed")))))))) (arm (PCon "None") () (EVar "facts"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "clauses") ((mem "SitedClause" true) (mem "funClauseToClause" false) (mem "orClauses" false) (mem "groupSite" false) (mem "clauseClosure" false) (mem "isNullary" false))))
(DUse false (UseGroup ("eval" "env") ((mem "findCell" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "eval" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "FunClause" false) (mem "LetBind" true) (mem "Decl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "preludeModuleId" false) (mem "contains" false) (mem "reverseL" false) (mem "lookupAssoc" false) (mem "isEmptyL" false) (mem "filterList" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DTypeSig false "topGroupValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "topGroupValue" ((PVar "env") (PVar "name") (PVar "clauses")) (EApp (EApp (EApp (EVar "topClausesValue") (EVar "env")) (EVar "name")) (EApp (EVar "orClauses") (EVar "clauses"))))
(DTypeSig false "topClausesValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "topClausesValue" ((PVar "env") (PVar "name") (PList (PCon "SitedClause" (PVar "pats") (PVar "body") (PVar "site")))) (EIf (EApp (EVar "isNullary") (EVar "pats")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EVar "VThunk") (ELam (PWild) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "body")))) (EVar "VUninit")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "topClausesValue" ((PVar "env") PWild (PVar "clauses")) (EApp (EVar "VMulti") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "clauseClosure") (EVar "env")) (EApp (EVar "groupSite") (EVar "clauses")))) (EVar "clauses"))))
(DTypeSig false "runInits" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "runInits" ((PVar "inits") (PVar "names")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "inits"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "runInit") (EMethodRef "index"))) (EVar "names")))))
(DTypeSig false "runInit" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "runInit" ((PVar "index") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EMethodRef "index")) (arm (PCon "Some" (PTuple (PVar "cell") (PVar "run"))) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "run") (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "groupInits" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "groupInits" ((PVar "env") (PVar "cells") (PVar "groups")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "groupInit") (EVar "env")) (EVar "cells"))) (EVar "groups")))
(DTypeSig false "groupInit" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "groupInit" ((PVar "env") (PVar "cells") (PTuple (PVar "name") (PVar "clauses"))) (EMatch (EApp (EVar "orClauses") (EVar "clauses")) (arm (PList (PCon "SitedClause" (PVar "pats") (PVar "body") PWild)) () (EIf (EBinOp "&&" (EApp (EVar "isNullary") (EVar "pats")) (EBinOp "/=" (EVar "name") (ELit (LString "main")))) (EListLit (ETuple (EVar "name") (ETuple (EApp (EApp (EVar "findCell") (EVar "cells")) (EVar "name")) (ELam (PWild) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "body")))))) (EListLit))) (arm PWild () (EListLit))))
(DTypeSig true "initScope" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))) (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "initScope" ((PVar "facts") (PVar "isPrelude") (PVar "mid") (PVar "inits")) (EMatch (EFieldAccess (EVar "facts") "pfInitOrders") (arm (PCon "None") () (EApp (EApp (EVar "runInits") (EVar "inits")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "inits")))) (arm (PCon "Some" (PVar "rows")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EIf (EVar "isPrelude") (EVar "rows") (EApp (EVar "afterPrelude") (EVar "rows")))) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EVar "runInits") (EVar "inits")) (EVar "names"))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: no initialisation order for module `")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`")))))))))
(DTypeSig false "afterPrelude" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "afterPrelude" ((PCons (PTuple (PVar "mid") PWild) (PVar "rest"))) (EIf (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EVar "rest") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "afterPrelude" ((PVar "rows")) (EVar "rows"))
(DTypeSig false "funDefs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SitedClause")))))
(DFunDef false "funDefs" ((PList)) (EListLit))
(DFunDef false "funDefs" ((PCons (PCon "DFunDef" PWild (PVar "n") (PVar "pats") (PVar "body") (PVar "site") PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EApp (EVar "SitedClause") (EVar "pats")) (EVar "body")) (EVar "site"))) (EApp (EVar "funDefs") (EVar "rest"))))
(DFunDef false "funDefs" ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "letGroupDefs") (EVar "binds")) (EApp (EVar "funDefs") (EVar "rest"))))
(DFunDef false "funDefs" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "funDefs") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "funDefs" ((PCons PWild (PVar "rest"))) (EApp (EVar "funDefs") (EVar "rest")))
(DTypeSig false "letGroupDefs" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SitedClause")))))
(DFunDef false "letGroupDefs" ((PList)) (EListLit))
(DFunDef false "letGroupDefs" ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "clauseDef") (EVar "n")) (EVar "site"))) (EVar "clauses")) (EApp (EVar "letGroupDefs") (EVar "rest"))))
(DTypeSig false "clauseDef" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "FunClause") (TyTuple (TyCon "String") (TyCon "SitedClause"))))))
(DFunDef false "clauseDef" ((PVar "n") (PVar "site") (PVar "clause")) (ETuple (EVar "n") (EApp (EApp (EVar "funClauseToClause") (EVar "site")) (EVar "clause"))))
(DTypeSig false "clausesForName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SitedClause"))) (TyApp (TyCon "List") (TyCon "SitedClause")))))
(DFunDef false "clausesForName" ((PVar "name") (PVar "clauses")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "n") (PVar "c"))) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "c")) (EVar "None")))) (EVar "clauses")))
(DTypeSig false "mkGroup" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SitedClause"))) (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause"))))))
(DFunDef false "mkGroup" ((PVar "defs") (PVar "name")) (ETuple (EVar "name") (EApp (EApp (EVar "clausesForName") (EVar "name")) (EVar "defs"))))
(DTypeSig true "installGroups" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause")))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "installGroups" ((PVar "env") (PVar "cells") (PVar "groups0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "n") (PVar "clauses")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "findCell") (EVar "cells")) (EVar "n"))) (EApp (EApp (EApp (EVar "topGroupValue") (EVar "env")) (EVar "n")) (EVar "clauses")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "groups0"))))
(DTypeSig true "funNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "funNamesOf" ((PVar "decls")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "funDefs") (EVar "decls"))))
(DTypeSig true "dropShadowed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "dropShadowed" ((PVar "names") (PVar "decls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "shadowedFun") (EVar "names")) (EVar "d"))))) (EVar "decls")))
(DTypeSig false "shadowedFun" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "shadowedFun" ((PVar "names") (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "names")))
(DFunDef false "shadowedFun" (PWild PWild) (EVar "False"))
(DTypeSig true "groupsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause"))))))
(DFunDef false "groupsOf" ((PVar "decls")) (EBlock (DoLet false false (PVar "defs") (EApp (EVar "funDefs") (EVar "decls"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "mkGroup") (EVar "defs"))) (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "defs")))))))
(DTypeSig true "oneModuleFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "ProgramFacts")))))
(DFunDef false "oneModuleFacts" ((PVar "facts") (PVar "preludeDecls") (PVar "rootId")) (EMatch (EFieldAccess (EVar "facts") "pfInitOrders") (arm (PCon "Some" (PVar "rows")) () (EBlock (DoLet false false (PVar "keyed") (EIf (EApp (EVar "isEmptyL") (EVar "preludeDecls")) (EListLit (ETuple (EVar "preludeModuleId") (EListLit)) (ETuple (EVar "rootId") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "rows")))) (EListLit (ETuple (EVar "preludeModuleId") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupAssoc") (EVar "preludeModuleId")) (EVar "rows")))) (ETuple (EVar "rootId") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "fst") (EVar "r")) (EVar "preludeModuleId")))) (EVar "rows"))))))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "pfInitOrders" (EApp (EVar "Some") (EVar "keyed")))))))) (arm (PCon "None") () (EVar "facts"))))
