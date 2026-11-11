# META
source_lines=129
stages=DESUGAR,MARK
# SOURCE
import ir.core_ir.{CProgram(..), CBind(..), CClause(..), CExpr(..)}
import frontend.ast.{Pat(..), Lit(..), Loc}
import types.runtime_types.{BinderRow, binderOrdinal}
import map as M
import list.{reverse}

public export data VmBridge = VmBridge {
  name : String,
  parameters : List Pat,
  body : CExpr,
  site : Loc,
}

parameterNames : M.Map String Unit ->
  M.Map Int Unit ->
  List Pat ->
  M.Map String Unit ->
  Result String (M.Map String Unit)
parameterNames globals ambiguousBinders = go
  where
    go [] names = Ok names
    go ((PVar name _ bid) :: rest) names =
      if M.has name globals || M.has (binderOrdinal bid) ambiguousBinders then
        Err "native VM bridge parameter collides with a global"
      else if M.has name names then
        Err "duplicate bridge parameter"
      else
        go rest (M.set name () names)
    go _ _ = Err "native VM bridge parameters must be plain variables"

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
valueSupported _ (CStatic _ | CLit _ | CTuple _ | CApp _ _ _ | CLam _ _ | CLet _ _ _ _ | CLetGroup _ _ | CMatch _ _ | CDecision _ _ _ | CUnOp _ _ _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CBlock _ | CMethod _ _ | CDict _ _) =
  False

bodySupported : M.Map String Unit -> CExpr -> Bool
bodySupported names (CIf condition yes no) =
  valueSupported names condition
    && bodySupported names yes
    && bodySupported names no
bodySupported names (CApp (CVar target _) arguments _) =
  M.has target names
    && not (isEmpty arguments)
    && all (valueSupported names) arguments
bodySupported names expression = valueSupported names expression

bridgeOf : M.Map String Unit ->
  M.Map Int Unit ->
  CBind ->
  Result String VmBridge
bridgeOf globals ambiguousBinders (CBind name [CClause parameters body] site _) =
  do
    names <- parameterNames globals ambiguousBinders parameters empty
    if isEmpty parameters then
      Err "native VM bridge needs at least one parameter"
    else if bodySupported names body then
      Ok (VmBridge name parameters body site)
    else
      Err
        "native VM bridge body is outside the supported value and tail-callback subset"
bridgeOf _ _ _ = Err "native VM bridge needs a single clause"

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
          plan <- mapErr
            (message => "\{name}: \{message}")
            (bridgeOf globals ambiguousBinders binding)
          go (M.set name () seen) (plan :: plans) rest

export
planVmBridges : List String -> CProgram -> Result String (List VmBridge)
planVmBridges [] _ = Ok []
planVmBridges selected (CProgram bindings constructors _ _ _ facts) =
  let table =
    fold
      (table (binding@(CBind name _ _ _)) => M.set name binding table)
      empty
      bindings
  -- Lowering erases variable binder ids and may rename a colliding local before
  -- emission. Its published binder row preserves the original source spelling.
  let globals =
    fold
      (names name => M.set name () names)
      empty
      (M.keys table ++ map fst constructors ++ M.keys facts.factExterns)
  let ambiguousBinders =
    fold
      (ids (row : BinderRow) =>
        if M.has row.brName globals then
          M.set (binderOrdinal row.brId) () ids
        else
          ids)
      empty
      facts.factBinders
  selectVmBridges table globals ambiguousBinders selected
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Lit" true) (mem "Loc" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "binderOrdinal" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "VmBridge" () ((variant "VmBridge" (ConNamed (field "name" (TyCon "String")) (field "parameters" (TyApp (TyCon "List") (TyCon "Pat"))) (field "body" (TyCon "CExpr")) (field "site" (TyCon "Loc"))))) ())
(DTypeSig false "parameterNames" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "parameterNames" ((PVar "globals") (PVar "ambiguousBinders")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "names")) (EApp (EVar "Ok") (EVar "names"))) (clause ((PCons (PCon "PVar" (PVar "name") PWild (PVar "bid")) (PVar "rest")) (PVar "names")) (EIf (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "globals")) (EApp (EApp (EVar "M.has") (EApp (EVar "binderOrdinal") (EVar "bid"))) (EVar "ambiguousBinders"))) (EApp (EVar "Err") (ELit (LString "native VM bridge parameter collides with a global"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")) (EApp (EVar "Err") (ELit (LString "duplicate bridge parameter"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "names")))))) (clause (PWild PWild) (EApp (EVar "Err") (ELit (LString "native VM bridge parameters must be plain variables")))))) (EVar "go")))
(DTypeSig false "valueSupported" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "valueSupported" (PWild (PCon "CLit" (PCon "LInt" PWild))) (EVar "True"))
(DFunDef false "valueSupported" (PWild (PCon "CLit" (PCon "LBool" PWild))) (EVar "True"))
(DFunDef false "valueSupported" (PWild (PCon "CTuple" (PList))) (EVar "True"))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CVar" (PVar "name") PWild)) (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CBinPrim" (PVar "op") (PVar "left") (PVar "right") (PVar "kind") PWild)) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "kind") (ELit (LString "Int"))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EBinOp "==" (EVar "op") (ELit (LString "-")))) (EBinOp "==" (EVar "op") (ELit (LString "*")))) (EBinOp "==" (EVar "op") (ELit (LString "/")))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBinOp "==" (EVar "op") (ELit (LString "==")))) (EBinOp "==" (EVar "op") (ELit (LString "!=")))) (EBinOp "==" (EVar "op") (ELit (LString "<")))) (EBinOp "==" (EVar "op") (ELit (LString ">")))) (EBinOp "==" (EVar "op") (ELit (LString "<=")))) (EBinOp "==" (EVar "op") (ELit (LString ">="))))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "left"))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "right"))))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CIf" (PVar "condition") (PVar "yes") (PVar "no"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "condition")) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "yes"))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "no"))))
(DFunDef false "valueSupported" (PWild (POr (PCon "CStatic" PWild) (PCon "CLit" PWild) (PCon "CTuple" PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "bodySupported" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "bodySupported" ((PVar "names") (PCon "CIf" (PVar "condition") (PVar "yes") (PVar "no"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "condition")) (EApp (EApp (EVar "bodySupported") (EVar "names")) (EVar "yes"))) (EApp (EApp (EVar "bodySupported") (EVar "names")) (EVar "no"))))
(DFunDef false "bodySupported" ((PVar "names") (PCon "CApp" (PCon "CVar" (PVar "target") PWild) (PVar "arguments") PWild)) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "target")) (EVar "names")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "arguments")))) (EApp (EApp (EVar "all") (EApp (EVar "valueSupported") (EVar "names"))) (EVar "arguments"))))
(DFunDef false "bodySupported" ((PVar "names") (PVar "expression")) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "expression")))
(DTypeSig false "bridgeOf" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmBridge"))))))
(DFunDef false "bridgeOf" ((PVar "globals") (PVar "ambiguousBinders") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "parameters") (PVar "body"))) (PVar "site") PWild)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parameterNames") (EVar "globals")) (EVar "ambiguousBinders")) (EVar "parameters")) (EVar "empty"))) (ELam ((PVar "names")) (EIf (EApp (EVar "isEmpty") (EVar "parameters")) (EApp (EVar "Err") (ELit (LString "native VM bridge needs at least one parameter"))) (EIf (EApp (EApp (EVar "bodySupported") (EVar "names")) (EVar "body")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "VmBridge") (EVar "name")) (EVar "parameters")) (EVar "body")) (EVar "site"))) (EApp (EVar "Err") (ELit (LString "native VM bridge body is outside the supported value and tail-callback subset"))))))))
(DFunDef false "bridgeOf" (PWild PWild PWild) (EApp (EVar "Err") (ELit (LString "native VM bridge needs a single clause"))))
(DTypeSig false "selectVmBridges" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "CBind")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VmBridge"))))))))
(DFunDef false "selectVmBridges" ((PVar "table") (PVar "globals") (PVar "ambiguousBinders")) (ELetGroup ((lgb "go" (clause (PWild (PVar "plans") (PList)) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "plans")))) (clause ((PVar "seen") (PVar "plans") (PCons (PVar "name") (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "seen")) (EApp (EVar "Err") (ELit (LString "duplicate native VM bridge selection"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "table")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown native VM bridge binding: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "binding")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "message")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (EApp (EApp (EApp (EVar "bridgeOf") (EVar "globals")) (EVar "ambiguousBinders")) (EVar "binding")))) (ELam ((PVar "plan")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "plan") (EVar "plans"))) (EVar "rest")))))))))) (EApp (EApp (EVar "go") (EVar "empty")) (EListLit))))
(DTypeSig true "planVmBridges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VmBridge"))))))
(DFunDef false "planVmBridges" ((PList) PWild) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "planVmBridges" ((PVar "selected") (PCon "CProgram" (PVar "bindings") (PVar "constructors") PWild PWild PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "table") (PAs "binding" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (EVar "binding")) (EVar "table")))) (EVar "empty")) (EVar "bindings"))) (DoLet false false (PVar "globals") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "names") (PVar "name")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "names")))) (EVar "empty")) (EBinOp "++" (EBinOp "++" (EApp (EVar "M.keys") (EVar "table")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "constructors"))) (EApp (EVar "M.keys") (EFieldAccess (EVar "facts") "factExterns"))))) (DoLet false false (PVar "ambiguousBinders") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "BinderRow")) (EIf (EApp (EApp (EVar "M.has") (EFieldAccess (EVar "row") "brName")) (EVar "globals")) (EApp (EApp (EApp (EVar "M.set") (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "row") "brId"))) (ELit LUnit)) (EVar "ids")) (EVar "ids"))))) (EVar "empty")) (EFieldAccess (EVar "facts") "factBinders"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "selectVmBridges") (EVar "table")) (EVar "globals")) (EVar "ambiguousBinders")) (EVar "selected")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Lit" true) (mem "Loc" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "binderOrdinal" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "VmBridge" () ((variant "VmBridge" (ConNamed (field "name" (TyCon "String")) (field "parameters" (TyApp (TyCon "List") (TyCon "Pat"))) (field "body" (TyCon "CExpr")) (field "site" (TyCon "Loc"))))) ())
(DTypeSig false "parameterNames" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "parameterNames" ((PVar "globals") (PVar "ambiguousBinders")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "names")) (EApp (EVar "Ok") (EVar "names"))) (clause ((PCons (PCon "PVar" (PVar "name") PWild (PVar "bid")) (PVar "rest")) (PVar "names")) (EIf (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "globals")) (EApp (EApp (EVar "M.has") (EApp (EVar "binderOrdinal") (EVar "bid"))) (EVar "ambiguousBinders"))) (EApp (EVar "Err") (ELit (LString "native VM bridge parameter collides with a global"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")) (EApp (EVar "Err") (ELit (LString "duplicate bridge parameter"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "names")))))) (clause (PWild PWild) (EApp (EVar "Err") (ELit (LString "native VM bridge parameters must be plain variables")))))) (EVar "go")))
(DTypeSig false "valueSupported" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "valueSupported" (PWild (PCon "CLit" (PCon "LInt" PWild))) (EVar "True"))
(DFunDef false "valueSupported" (PWild (PCon "CLit" (PCon "LBool" PWild))) (EVar "True"))
(DFunDef false "valueSupported" (PWild (PCon "CTuple" (PList))) (EVar "True"))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CVar" (PVar "name") PWild)) (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CBinPrim" (PVar "op") (PVar "left") (PVar "right") (PVar "kind") PWild)) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "kind") (ELit (LString "Int"))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EBinOp "==" (EVar "op") (ELit (LString "-")))) (EBinOp "==" (EVar "op") (ELit (LString "*")))) (EBinOp "==" (EVar "op") (ELit (LString "/")))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBinOp "==" (EVar "op") (ELit (LString "==")))) (EBinOp "==" (EVar "op") (ELit (LString "!=")))) (EBinOp "==" (EVar "op") (ELit (LString "<")))) (EBinOp "==" (EVar "op") (ELit (LString ">")))) (EBinOp "==" (EVar "op") (ELit (LString "<=")))) (EBinOp "==" (EVar "op") (ELit (LString ">="))))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "left"))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "right"))))
(DFunDef false "valueSupported" ((PVar "names") (PCon "CIf" (PVar "condition") (PVar "yes") (PVar "no"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "condition")) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "yes"))) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "no"))))
(DFunDef false "valueSupported" (PWild (POr (PCon "CStatic" PWild) (PCon "CLit" PWild) (PCon "CTuple" PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "bodySupported" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "bodySupported" ((PVar "names") (PCon "CIf" (PVar "condition") (PVar "yes") (PVar "no"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "condition")) (EApp (EApp (EVar "bodySupported") (EVar "names")) (EVar "yes"))) (EApp (EApp (EVar "bodySupported") (EVar "names")) (EVar "no"))))
(DFunDef false "bodySupported" ((PVar "names") (PCon "CApp" (PCon "CVar" (PVar "target") PWild) (PVar "arguments") PWild)) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "target")) (EVar "names")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "arguments")))) (EApp (EApp (EDictApp "all") (EApp (EVar "valueSupported") (EVar "names"))) (EVar "arguments"))))
(DFunDef false "bodySupported" ((PVar "names") (PVar "expression")) (EApp (EApp (EVar "valueSupported") (EVar "names")) (EVar "expression")))
(DTypeSig false "bridgeOf" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmBridge"))))))
(DFunDef false "bridgeOf" ((PVar "globals") (PVar "ambiguousBinders") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "parameters") (PVar "body"))) (PVar "site") PWild)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parameterNames") (EVar "globals")) (EVar "ambiguousBinders")) (EVar "parameters")) (EMethodRef "empty"))) (ELam ((PVar "names")) (EIf (EApp (EMethodRef "isEmpty") (EVar "parameters")) (EApp (EVar "Err") (ELit (LString "native VM bridge needs at least one parameter"))) (EIf (EApp (EApp (EVar "bodySupported") (EVar "names")) (EVar "body")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "VmBridge") (EVar "name")) (EVar "parameters")) (EVar "body")) (EVar "site"))) (EApp (EVar "Err") (ELit (LString "native VM bridge body is outside the supported value and tail-callback subset"))))))))
(DFunDef false "bridgeOf" (PWild PWild PWild) (EApp (EVar "Err") (ELit (LString "native VM bridge needs a single clause"))))
(DTypeSig false "selectVmBridges" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "CBind")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VmBridge"))))))))
(DFunDef false "selectVmBridges" ((PVar "table") (PVar "globals") (PVar "ambiguousBinders")) (ELetGroup ((lgb "go" (clause (PWild (PVar "plans") (PList)) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "plans")))) (clause ((PVar "seen") (PVar "plans") (PCons (PVar "name") (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "seen")) (EApp (EVar "Err") (ELit (LString "duplicate native VM bridge selection"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "table")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown native VM bridge binding: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "binding")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "message")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (EApp (EApp (EApp (EVar "bridgeOf") (EVar "globals")) (EVar "ambiguousBinders")) (EVar "binding")))) (ELam ((PVar "plan")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "plan") (EVar "plans"))) (EVar "rest")))))))))) (EApp (EApp (EVar "go") (EMethodRef "empty")) (EListLit))))
(DTypeSig true "planVmBridges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VmBridge"))))))
(DFunDef false "planVmBridges" ((PList) PWild) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "planVmBridges" ((PVar "selected") (PCon "CProgram" (PVar "bindings") (PVar "constructors") PWild PWild PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "table") (PAs "binding" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (EVar "binding")) (EVar "table")))) (EMethodRef "empty")) (EVar "bindings"))) (DoLet false false (PVar "globals") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "names") (PVar "name")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "names")))) (EMethodRef "empty")) (EBinOp "++" (EBinOp "++" (EApp (EVar "M.keys") (EVar "table")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "constructors"))) (EApp (EVar "M.keys") (EFieldAccess (EVar "facts") "factExterns"))))) (DoLet false false (PVar "ambiguousBinders") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "BinderRow")) (EIf (EApp (EApp (EVar "M.has") (EFieldAccess (EVar "row") "brName")) (EVar "globals")) (EApp (EApp (EApp (EVar "M.set") (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "row") "brId"))) (ELit LUnit)) (EVar "ids")) (EVar "ids"))))) (EMethodRef "empty")) (EFieldAccess (EVar "facts") "factBinders"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "selectVmBridges") (EVar "table")) (EVar "globals")) (EVar "ambiguousBinders")) (EVar "selected")))))
