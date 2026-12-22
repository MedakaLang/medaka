# META
source_lines=204
stages=DESUGAR,MARK
# SOURCE
import ir.core_ir.{
  CProgram(..), CBind(..), CClause(..), CExpr(..), CArm(..), CallSite(..),
  MethodEvidence(..), isGivenRooted
}
import frontend.ast.{Lit(..), Pat, Loc, BinderId, patBinders}
import types.runtime_types.{BinderRow, binderOrdinal}
import backend.trmc_analysis.{lastStmtExpr}
import backend.emit_support.{isExactCall}
import map as M
import list.{reverse}

public export data VmBridge = VmBridge {
  name : String,
  arity : Int,
  clauses : List CClause,
  site : Loc,
}

parameterNames : M.Map String Unit ->
  M.Map Int Unit ->
  List (String, BinderId) ->
  M.Map String Unit ->
  Result String (M.Map String Unit)
parameterNames globals ambiguousBinders = go
  where
    go [] names = Ok names
    go ((name, bid) :: rest) names =
      if M.has name globals || M.has (binderOrdinal bid) ambiguousBinders then
        Err "native VM bridge parameter collides with a global"
      else if M.has name names then
        Err "duplicate bridge parameter"
      else
        go rest (M.insert name () names)

valueSupported : M.Map String Unit -> CExpr -> Bool
valueSupported _ (CLit (LInt _)) = True
valueSupported _ (CLit (LBool _)) = True
valueSupported _ (CTuple []) = True
valueSupported names (CVar name _) = M.has name names
valueSupported names (CBinPrim op left right kind _) =
  kind == "Int"
    && (op == "+"
      || op == "-"
      || op == "*"
      || op == "/"
      || op == "%"
      || op == "=="
      || op == "!="
      || op == "<"
      || op == ">"
      || op == "<="
      || op == ">=")
    && valueSupported names left
    && valueSupported names right
valueSupported names (CIf condition yes no) =
  valueSupported names condition
    && valueSupported names yes
    && valueSupported names no
valueSupported _ (CStatic _ | CLit _ | CTuple _ | CApp _ _ _ | CLam _ _ | CLet _ _ _ _ | CLetGroup _ _ | CMatch _ _ | CDecision _ _ _ | CUnOp _ _ _ _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CBlock _ | CMethod _ _ | CDict _ _) =
  False

-- A supported body returns whether any of its paths ends by calling a parameter.
callbackBody : (M.Map String Unit -> CExpr -> Bool) ->
  M.Map String Unit ->
  CExpr ->
  Option Bool
callbackBody operand names = go
  where
    go (CIf condition yes no) =
      if operand names condition then do
        left <- go yes
        right <- go no
        Some (left || right)
      else
        None
    go (app@(CApp (CVar target _) arguments _)) =
      if M.has target names
        && not (isEmpty arguments)
        && all (operand names) arguments then
        Some True
      else
        value app
    go (app@(CApp (CMethod _ (MethodEvidence _ _ route _ _)) _ _)) =
      map (_ => isGivenRooted route) (value app)
    go expression = value expression
    value expression = if operand names expression then Some False else None

bridgeOf : (M.Map String Unit -> CExpr -> Bool) ->
  M.Map String Unit ->
  M.Map Int Unit ->
  CBind ->
  Result String (VmBridge, Bool)
bridgeOf operand globals ambiguousBinders (CBind name clauses site _) =
  match clauses
    (CClause parameters _) :: _ if not (isEmpty parameters) =>
      let arity = length parameters
      let checkClause (CClause pats body) = do
        names <- parameterNames
          globals
          ambiguousBinders
          (flatMap patBinders pats)
          empty
        if length pats /= arity then
          Err "native VM bridge clauses have different arities"
        else
          okOr
            "native VM bridge body is outside the supported value and tail-callback subset"
            (callbackBody operand names body)
      do
        callbacks <- traverse checkClause clauses
        Ok (VmBridge name arity clauses site, any (x => x) callbacks)
    _ => Err "native VM bridge needs at least one parameter"

selectVmBridges : M.Map String CBind ->
  M.Map String Unit ->
  M.Map Int Unit ->
  List String ->
  Result String (List VmBridge)
selectVmBridges table globals ambiguousBinders = go empty []
  where
    go _ plans [] = Ok (reverse plans)
    go seen plans (name :: rest) =
      if M.has name seen then
        Err "duplicate native VM bridge selection"
      else match M.get name table
        None => Err "unknown native VM bridge binding: \{name}"
        Some binding => do
          (plan, _) <- mapErr
            (message => "\{name}: \{message}")
            (bridgeOf valueSupported globals ambiguousBinders binding)
          go (M.insert name () seen) (plan :: plans) rest

export
planVmBridges : List String -> CProgram -> Result String (List VmBridge)
planVmBridges [] _ = Ok []
planVmBridges selected cp =
  let (table, globals, ambiguous) = bridgeInputs cp
  selectVmBridges table globals ambiguous selected

-- Package arguments use ordinary native evaluation. Any nested callback must
-- finish before the final call can transfer its frame to the VM.
export
packageVmBridges : List String -> CProgram -> List VmBridge
packageVmBridges [] _ = []
packageVmBridges selected cp =
  let (table, globals, ambiguous) = bridgeInputs cp
  let eligible name = match M.get name table
    Some binding => match bridgeOf (_ _ => True) globals ambiguous binding
      Ok (bridge, True) => [bridge]
      _ => []
    _ => []
  flatMap eligible selected

bridgeInputs : CProgram ->
  (M.Map String CBind, M.Map String Unit, M.Map Int Unit)
bridgeInputs (CProgram bindings constructors _ _ _ facts) =
  let table =
    fold
      (table (binding@(CBind name _ _ _)) => M.insert name binding table)
      empty
      bindings
  -- Lowering erases variable binder ids and may rename a colliding local before
  -- emission. Its published binder row preserves the original source spelling.
  let globals =
    fold
      (names name => M.insert name () names)
      empty
      (M.keys table ++ map fst constructors ++ M.keys facts.factExterns)
  let ambiguousBinders =
    fold
      (ids (row : BinderRow) =>
        if M.has row.brName globals then
          M.insert (binderOrdinal row.brId) () ids
        else
          ids)
      empty
      facts.factBinders
  (table, globals, ambiguousBinders)

export
clauseReturnsCallback : (List Pat, CExpr) -> Bool
clauseReturnsCallback (parameters, body) =
  let names =
    fold
      (m (name, _) => M.insert name () m)
      empty
      (flatMap patBinders parameters)
  optionOr False (callbackBody (_ _ => True) names body)

-- An exact tail call to a package export can return through its raw VM entry.
export
tailsToExport : M.Map String Int -> CExpr -> Bool
tailsToExport targets = go
  where
    go (CApp (CVar target _) args (CallSite mode tail _)) =
      tail && isExactCall mode && M.get target targets == Some (length args)
    go (CIf _ t f) = go t || go f
    go (CDecision _ arms _) = any armTail arms
    go (CLet _ _ _ body | CLetGroup _ body) = go body
    go (CBlock stmts) = optionOr False (map go (lastStmtExpr stmts))
    go (CStatic _ | CLit _ | CVar _ _ | CTuple _ | CApp _ _ _ | CLam _ _ | CMatch _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _) =
      False
    armTail (CArm _ _ body) = go body
    armTail (CArmAlt _ _ _) = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CArm" true) (mem "CallSite" true) (mem "MethodEvidence" true) (mem "isGivenRooted" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" false) (mem "Loc" false) (mem "BinderId" false) (mem "patBinders" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "binderOrdinal" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lastStmtExpr" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "isExactCall" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "VmBridge" () ((variant "VmBridge" (ConNamed (field "name" (TyCon "String")) (field "arity" (TyCon "Int")) (field "clauses" (TyApp (TyCon "List") (TyCon "CClause"))) (field "site" (TyCon "Loc"))))) ())
(DTypeSig false "parameterNames" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "parameterNames" ((PVar "globals") (PVar "ambiguousBinders")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "names")) (EApp (EVar "Ok") (EVar "names"))) (clause ((PCons (PTuple (PVar "name") (PVar "bid")) (PVar "rest")) (PVar "names")) (EIf (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "globals")) (EApp (EApp (EVar "M.has") (EApp (EVar "binderOrdinal") (EVar "bid"))) (EVar "ambiguousBinders"))) (EApp (EVar "Err") (ELit (LString "native VM bridge parameter collides with a global"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")) (EApp (EVar "Err") (ELit (LString "duplicate bridge parameter"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "names")))))))) (EVar "go")))
(DTypeSig false "valueSupported" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "valueSupported" (PWild (PCon "CLit" (PCon "LInt" PWild))) (EVar "True"))
(DFunDef false "valueSupported" (PWild (PCon "CLit" (PCon "LBool" PWild))) (EVar "True"))
(DFunDef false "valueSupported" (PWild (PCon "CTuple" (PList))) (EVar "True"))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CVar" (PVar "name") PWild)) (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CBinPrim" (PVar "op") (PVar "left") (PVar "right") (PVar "kind") PWild)) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "kind") (ELit (LString "Int"))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EBinOp "==" (EVar "op") (ELit (LString "-")))) (EBinOp "==" (EVar "op") (ELit (LString "*")))) (EBinOp "==" (EVar "op") (ELit (LString "/")))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBinOp "==" (EVar "op") (ELit (LString "==")))) (EBinOp "==" (EVar "op") (ELit (LString "!=")))) (EBinOp "==" (EVar "op") (ELit (LString "<")))) (EBinOp "==" (EVar "op") (ELit (LString ">")))) (EBinOp "==" (EVar "op") (ELit (LString "<=")))) (EBinOp "==" (EVar "op") (ELit (LString ">="))))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "left"))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "right"))))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CIf" (PVar "condition") (PVar "yes") (PVar "no"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "condition")) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "yes"))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "no"))))
(DFunDef false "valueSupported" (PWild (POr (PCon "CStatic" PWild) (PCon "CLit" PWild) (PCon "CTuple" PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "callbackBody" (TyFun (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "callbackBody" ((PVar "operand") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" (PVar "condition") (PVar "yes") (PVar "no"))) (EIf (EApp (EApp (EVar "operand") (EVar "names")) (EVar "condition")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "yes"))) (ELam ((PVar "left")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "no"))) (ELam ((PVar "right")) (EApp (EVar "Some") (EBinOp "||" (EVar "left") (EVar "right"))))))) (EVar "None"))) (clause ((PAs "app" (PCon "CApp" (PCon "CVar" (PVar "target") PWild) (PVar "arguments") PWild))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "target")) (EVar "names")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "arguments")))) (EApp (EApp (EVar "all") (EApp (EVar "operand") (EVar "names"))) (EVar "arguments"))) (EApp (EVar "Some") (EVar "True")) (EApp (EVar "value") (EVar "app")))) (clause ((PAs "app" (PCon "CApp" (PCon "CMethod" PWild (PCon "MethodEvidence" PWild PWild (PVar "route") PWild PWild)) PWild PWild))) (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "isGivenRooted") (EVar "route")))) (EApp (EVar "value") (EVar "app")))) (clause ((PVar "expression")) (EApp (EVar "value") (EVar "expression")))) (lgb "value" (clause ((PVar "expression")) (EIf (EApp (EApp (EVar "operand") (EVar "names")) (EVar "expression")) (EApp (EVar "Some") (EVar "False")) (EVar "None"))))) (EVar "go")))
(DTypeSig false "bridgeOf" (TyFun (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "VmBridge") (TyCon "Bool"))))))))
(DFunDef false "bridgeOf" ((PVar "operand") (PVar "globals") (PVar "ambiguousBinders") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") PWild)) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "parameters") PWild) PWild) ((GBool (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "parameters"))))) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "length") (EVar "parameters"))) (DoLet false true (PVar "checkClause") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parameterNames") (EVar "globals")) (EVar "ambiguousBinders")) (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "empty"))) (ELam ((PVar "names")) (EIf (EBinOp "/=" (EApp (EVar "length") (EVar "pats")) (EVar "arity")) (EApp (EVar "Err") (ELit (LString "native VM bridge clauses have different arities"))) (EApp (EApp (EVar "okOr") (ELit (LString "native VM bridge body is outside the supported value and tail-callback subset"))) (EApp (EApp (EApp (EVar "callbackBody") (EVar "operand")) (EVar "names")) (EVar "body")))))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "checkClause")) (EVar "clauses"))) (ELam ((PVar "callbacks")) (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EApp (EVar "VmBridge") (EVar "name")) (EVar "arity")) (EVar "clauses")) (EVar "site")) (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EVar "x"))) (EVar "callbacks"))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "native VM bridge needs at least one parameter"))))))
(DTypeSig false "selectVmBridges" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "CBind")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VmBridge"))))))))
(DFunDef false "selectVmBridges" ((PVar "table") (PVar "globals") (PVar "ambiguousBinders")) (ELetGroup ((lgb "go" (clause (PWild (PVar "plans") (PList)) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "plans")))) (clause ((PVar "seen") (PVar "plans") (PCons (PVar "name") (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "seen")) (EApp (EVar "Err") (ELit (LString "duplicate native VM bridge selection"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "table")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown native VM bridge binding: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "binding")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "message")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (EApp (EApp (EApp (EApp (EVar "bridgeOf") (EVar "valueSupported")) (EVar "globals")) (EVar "ambiguousBinders")) (EVar "binding")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "plan") PWild) () (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "plan") (EVar "plans"))) (EVar "rest")))))))))))) (EApp (EApp (EVar "go") (EVar "empty")) (EListLit))))
(DTypeSig true "planVmBridges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VmBridge"))))))
(DFunDef false "planVmBridges" ((PList) PWild) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "planVmBridges" ((PVar "selected") (PVar "cp")) (EBlock (DoLet false false (PTuple (PVar "table") (PVar "globals") (PVar "ambiguous")) (EApp (EVar "bridgeInputs") (EVar "cp"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "selectVmBridges") (EVar "table")) (EVar "globals")) (EVar "ambiguous")) (EVar "selected")))))
(DTypeSig true "packageVmBridges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "VmBridge")))))
(DFunDef false "packageVmBridges" ((PList) PWild) (EListLit))
(DFunDef false "packageVmBridges" ((PVar "selected") (PVar "cp")) (EBlock (DoLet false false (PTuple (PVar "table") (PVar "globals") (PVar "ambiguous")) (EApp (EVar "bridgeInputs") (EVar "cp"))) (DoLet false true (PVar "eligible") (ELam ((PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "table")) (arm (PCon "Some" (PVar "binding")) () (EMatch (EApp (EApp (EApp (EApp (EVar "bridgeOf") (ELam (PWild PWild) (EVar "True"))) (EVar "globals")) (EVar "ambiguous")) (EVar "binding")) (arm (PCon "Ok" (PTuple (PVar "bridge") (PCon "True"))) () (EListLit (EVar "bridge"))) (arm PWild () (EListLit)))) (arm PWild () (EListLit))))) (DoExpr (EApp (EApp (EVar "flatMap") (EVar "eligible")) (EVar "selected")))))
(DTypeSig false "bridgeInputs" (TyFun (TyCon "CProgram") (TyTuple (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "CBind")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "bridgeInputs" ((PCon "CProgram" (PVar "bindings") (PVar "constructors") PWild PWild PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "table") (PAs "binding" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "binding")) (EVar "table")))) (EVar "empty")) (EVar "bindings"))) (DoLet false false (PVar "globals") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "names") (PVar "name")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "names")))) (EVar "empty")) (EBinOp "++" (EBinOp "++" (EApp (EVar "M.keys") (EVar "table")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "constructors"))) (EApp (EVar "M.keys") (EFieldAccess (EVar "facts") "factExterns"))))) (DoLet false false (PVar "ambiguousBinders") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "BinderRow")) (EIf (EApp (EApp (EVar "M.has") (EFieldAccess (EVar "row") "brName")) (EVar "globals")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "row") "brId"))) (ELit LUnit)) (EVar "ids")) (EVar "ids"))))) (EVar "empty")) (EFieldAccess (EVar "facts") "factBinders"))) (DoExpr (ETuple (EVar "table") (EVar "globals") (EVar "ambiguousBinders")))))
(DTypeSig true "clauseReturnsCallback" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")) (TyCon "Bool")))
(DFunDef false "clauseReturnsCallback" ((PTuple (PVar "parameters") (PVar "body"))) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "name") PWild)) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "m")))) (EVar "empty")) (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "parameters")))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EApp (EVar "callbackBody") (ELam (PWild PWild) (EVar "True"))) (EVar "names")) (EVar "body"))))))
(DTypeSig true "tailsToExport" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "tailsToExport" ((PVar "targets")) (ELetGroup ((lgb "go" (clause ((PCon "CApp" (PCon "CVar" (PVar "target") PWild) (PVar "args") (PCon "CallSite" (PVar "mode") (PVar "tail") PWild))) (EBinOp "&&" (EBinOp "&&" (EVar "tail") (EApp (EVar "isExactCall") (EVar "mode"))) (EBinOp "==" (EApp (EApp (EVar "M.get") (EVar "target")) (EVar "targets")) (EApp (EVar "Some") (EApp (EVar "length") (EVar "args")))))) (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "||" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EVar "any") (EVar "armTail")) (EVar "arms"))) (clause ((POr (PCon "CLet" PWild PWild PWild (PVar "body")) (PCon "CLetGroup" PWild (PVar "body")))) (EApp (EVar "go") (EVar "body"))) (clause ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "map") (EVar "go")) (EApp (EVar "lastStmtExpr") (EVar "stmts"))))) (clause ((POr (PCon "CStatic" PWild) (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CTuple" PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))) (lgb "armTail" (clause ((PCon "CArm" PWild PWild (PVar "body"))) (EApp (EVar "go") (EVar "body"))) (clause ((PCon "CArmAlt" PWild PWild PWild)) (EVar "False")))) (EVar "go")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CArm" true) (mem "CallSite" true) (mem "MethodEvidence" true) (mem "isGivenRooted" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" false) (mem "Loc" false) (mem "BinderId" false) (mem "patBinders" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "binderOrdinal" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lastStmtExpr" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "isExactCall" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "VmBridge" () ((variant "VmBridge" (ConNamed (field "name" (TyCon "String")) (field "arity" (TyCon "Int")) (field "clauses" (TyApp (TyCon "List") (TyCon "CClause"))) (field "site" (TyCon "Loc"))))) ())
(DTypeSig false "parameterNames" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "parameterNames" ((PVar "globals") (PVar "ambiguousBinders")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "names")) (EApp (EVar "Ok") (EVar "names"))) (clause ((PCons (PTuple (PVar "name") (PVar "bid")) (PVar "rest")) (PVar "names")) (EIf (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "globals")) (EApp (EApp (EVar "M.has") (EApp (EVar "binderOrdinal") (EVar "bid"))) (EVar "ambiguousBinders"))) (EApp (EVar "Err") (ELit (LString "native VM bridge parameter collides with a global"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")) (EApp (EVar "Err") (ELit (LString "duplicate bridge parameter"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "names")))))))) (EVar "go")))
(DTypeSig false "valueSupported" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "valueSupported" (PWild (PCon "CLit" (PCon "LInt" PWild))) (EVar "True"))
(DFunDef false "valueSupported" (PWild (PCon "CLit" (PCon "LBool" PWild))) (EVar "True"))
(DFunDef false "valueSupported" (PWild (PCon "CTuple" (PList))) (EVar "True"))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CVar" (PVar "name") PWild)) (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CBinPrim" (PVar "op") (PVar "left") (PVar "right") (PVar "kind") PWild)) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "kind") (ELit (LString "Int"))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EBinOp "==" (EVar "op") (ELit (LString "-")))) (EBinOp "==" (EVar "op") (ELit (LString "*")))) (EBinOp "==" (EVar "op") (ELit (LString "/")))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBinOp "==" (EVar "op") (ELit (LString "==")))) (EBinOp "==" (EVar "op") (ELit (LString "!=")))) (EBinOp "==" (EVar "op") (ELit (LString "<")))) (EBinOp "==" (EVar "op") (ELit (LString ">")))) (EBinOp "==" (EVar "op") (ELit (LString "<=")))) (EBinOp "==" (EVar "op") (ELit (LString ">="))))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "left"))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "right"))))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CIf" (PVar "condition") (PVar "yes") (PVar "no"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "condition")) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "yes"))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "no"))))
(DFunDef false "valueSupported" (PWild (POr (PCon "CStatic" PWild) (PCon "CLit" PWild) (PCon "CTuple" PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "callbackBody" (TyFun (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "callbackBody" ((PVar "operand") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" (PVar "condition") (PVar "yes") (PVar "no"))) (EIf (EApp (EApp (EVar "operand") (EVar "names")) (EVar "condition")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "yes"))) (ELam ((PVar "left")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "no"))) (ELam ((PVar "right")) (EApp (EVar "Some") (EBinOp "||" (EVar "left") (EVar "right"))))))) (EVar "None"))) (clause ((PAs "app" (PCon "CApp" (PCon "CVar" (PVar "target") PWild) (PVar "arguments") PWild))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "target")) (EVar "names")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "arguments")))) (EApp (EApp (EDictApp "all") (EApp (EVar "operand") (EVar "names"))) (EVar "arguments"))) (EApp (EVar "Some") (EVar "True")) (EApp (EVar "value") (EVar "app")))) (clause ((PAs "app" (PCon "CApp" (PCon "CMethod" PWild (PCon "MethodEvidence" PWild PWild (PVar "route") PWild PWild)) PWild PWild))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "isGivenRooted") (EVar "route")))) (EApp (EVar "value") (EVar "app")))) (clause ((PVar "expression")) (EApp (EVar "value") (EVar "expression")))) (lgb "value" (clause ((PVar "expression")) (EIf (EApp (EApp (EVar "operand") (EVar "names")) (EVar "expression")) (EApp (EVar "Some") (EVar "False")) (EVar "None"))))) (EVar "go")))
(DTypeSig false "bridgeOf" (TyFun (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "VmBridge") (TyCon "Bool"))))))))
(DFunDef false "bridgeOf" ((PVar "operand") (PVar "globals") (PVar "ambiguousBinders") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") PWild)) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "parameters") PWild) PWild) ((GBool (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "parameters"))))) (EBlock (DoLet false false (PVar "arity") (EApp (EMethodRef "length") (EVar "parameters"))) (DoLet false true (PVar "checkClause") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parameterNames") (EVar "globals")) (EVar "ambiguousBinders")) (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (EMethodRef "empty"))) (ELam ((PVar "names")) (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EVar "pats")) (EVar "arity")) (EApp (EVar "Err") (ELit (LString "native VM bridge clauses have different arities"))) (EApp (EApp (EVar "okOr") (ELit (LString "native VM bridge body is outside the supported value and tail-callback subset"))) (EApp (EApp (EApp (EVar "callbackBody") (EVar "operand")) (EVar "names")) (EVar "body")))))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "checkClause")) (EVar "clauses"))) (ELam ((PVar "callbacks")) (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EApp (EVar "VmBridge") (EVar "name")) (EVar "arity")) (EVar "clauses")) (EVar "site")) (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EVar "x"))) (EVar "callbacks"))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "native VM bridge needs at least one parameter"))))))
(DTypeSig false "selectVmBridges" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "CBind")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VmBridge"))))))))
(DFunDef false "selectVmBridges" ((PVar "table") (PVar "globals") (PVar "ambiguousBinders")) (ELetGroup ((lgb "go" (clause (PWild (PVar "plans") (PList)) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "plans")))) (clause ((PVar "seen") (PVar "plans") (PCons (PVar "name") (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "seen")) (EApp (EVar "Err") (ELit (LString "duplicate native VM bridge selection"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "table")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown native VM bridge binding: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "binding")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "message")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (EApp (EApp (EApp (EApp (EVar "bridgeOf") (EVar "valueSupported")) (EVar "globals")) (EVar "ambiguousBinders")) (EVar "binding")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "plan") PWild) () (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "plan") (EVar "plans"))) (EVar "rest")))))))))))) (EApp (EApp (EVar "go") (EMethodRef "empty")) (EListLit))))
(DTypeSig true "planVmBridges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VmBridge"))))))
(DFunDef false "planVmBridges" ((PList) PWild) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "planVmBridges" ((PVar "selected") (PVar "cp")) (EBlock (DoLet false false (PTuple (PVar "table") (PVar "globals") (PVar "ambiguous")) (EApp (EVar "bridgeInputs") (EVar "cp"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "selectVmBridges") (EVar "table")) (EVar "globals")) (EVar "ambiguous")) (EVar "selected")))))
(DTypeSig true "packageVmBridges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "VmBridge")))))
(DFunDef false "packageVmBridges" ((PList) PWild) (EListLit))
(DFunDef false "packageVmBridges" ((PVar "selected") (PVar "cp")) (EBlock (DoLet false false (PTuple (PVar "table") (PVar "globals") (PVar "ambiguous")) (EApp (EVar "bridgeInputs") (EVar "cp"))) (DoLet false true (PVar "eligible") (ELam ((PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "table")) (arm (PCon "Some" (PVar "binding")) () (EMatch (EApp (EApp (EApp (EApp (EVar "bridgeOf") (ELam (PWild PWild) (EVar "True"))) (EVar "globals")) (EVar "ambiguous")) (EVar "binding")) (arm (PCon "Ok" (PTuple (PVar "bridge") (PCon "True"))) () (EListLit (EVar "bridge"))) (arm PWild () (EListLit)))) (arm PWild () (EListLit))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EVar "eligible")) (EVar "selected")))))
(DTypeSig false "bridgeInputs" (TyFun (TyCon "CProgram") (TyTuple (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "CBind")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "bridgeInputs" ((PCon "CProgram" (PVar "bindings") (PVar "constructors") PWild PWild PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "table") (PAs "binding" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "binding")) (EVar "table")))) (EMethodRef "empty")) (EVar "bindings"))) (DoLet false false (PVar "globals") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "names") (PVar "name")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "names")))) (EMethodRef "empty")) (EBinOp "++" (EBinOp "++" (EApp (EVar "M.keys") (EVar "table")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "constructors"))) (EApp (EVar "M.keys") (EFieldAccess (EVar "facts") "factExterns"))))) (DoLet false false (PVar "ambiguousBinders") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "BinderRow")) (EIf (EApp (EApp (EVar "M.has") (EFieldAccess (EVar "row") "brName")) (EVar "globals")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "row") "brId"))) (ELit LUnit)) (EVar "ids")) (EVar "ids"))))) (EMethodRef "empty")) (EFieldAccess (EVar "facts") "factBinders"))) (DoExpr (ETuple (EVar "table") (EVar "globals") (EVar "ambiguousBinders")))))
(DTypeSig true "clauseReturnsCallback" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")) (TyCon "Bool")))
(DFunDef false "clauseReturnsCallback" ((PTuple (PVar "parameters") (PVar "body"))) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "name") PWild)) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "m")))) (EMethodRef "empty")) (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "parameters")))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EApp (EVar "callbackBody") (ELam (PWild PWild) (EVar "True"))) (EVar "names")) (EVar "body"))))))
(DTypeSig true "tailsToExport" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "tailsToExport" ((PVar "targets")) (ELetGroup ((lgb "go" (clause ((PCon "CApp" (PCon "CVar" (PVar "target") PWild) (PVar "args") (PCon "CallSite" (PVar "mode") (PVar "tail") PWild))) (EBinOp "&&" (EBinOp "&&" (EVar "tail") (EApp (EVar "isExactCall") (EVar "mode"))) (EBinOp "==" (EApp (EApp (EVar "M.get") (EVar "target")) (EVar "targets")) (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "args")))))) (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "||" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EDictApp "any") (EVar "armTail")) (EVar "arms"))) (clause ((POr (PCon "CLet" PWild PWild PWild (PVar "body")) (PCon "CLetGroup" PWild (PVar "body")))) (EApp (EVar "go") (EVar "body"))) (clause ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EMethodRef "map") (EVar "go")) (EApp (EVar "lastStmtExpr") (EVar "stmts"))))) (clause ((POr (PCon "CStatic" PWild) (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CTuple" PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))) (lgb "armTail" (clause ((PCon "CArm" PWild PWild (PVar "body"))) (EApp (EVar "go") (EVar "body"))) (clause ((PCon "CArmAlt" PWild PWild PWild)) (EVar "False")))) (EVar "go")))
