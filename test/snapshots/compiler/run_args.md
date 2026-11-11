# META
source_lines=62
stages=DESUGAR,MARK
# SOURCE
import string.{startsWith}

public export data RunEngine = EvalEngine | VmEngine

isSwitch : String -> Bool
isSwitch name =
  name == "--json"
    || name == "--release"
    || name == "--allow-internal"
    || name == "--types"

-- The first positional ends flag parsing; subsequent tokens belong to the program.
export
runArgvFilter : List String -> List String
runArgvFilter ("--target" :: _ :: rest) = runArgvFilter rest
runArgvFilter ("--engine" :: _ :: rest) = runArgvFilter rest
runArgvFilter (name :: rest)
  | isSwitch name
    || startsWith "--target=" name
    || startsWith "--engine=" name = runArgvFilter rest
runArgvFilter argv = argv

prefixValue : String -> List String -> Option String
prefixValue wanted = go None
  where
    go acc (name :: value :: rest)
      | name == "--target" || name == "--engine" =
        go (if name == wanted then Some value else acc) rest
    go acc (name :: rest)
      | startsWith (wanted ++ "=") name =
        go
          (Some
            (stringSlice (stringLength wanted + 1) (stringLength name) name))
          rest
      | isSwitch name
        || startsWith "--target=" name
        || startsWith "--engine=" name = go acc rest
      | otherwise = acc
    go acc [] = acc

export
runTargetFlag : List String -> Option String
runTargetFlag = prefixValue "--target"

export
runEngine : List String -> Result String RunEngine
runEngine argv = match prefixValue "--engine" argv
  None => Ok EvalEngine
  Some "eval" => Ok EvalEngine
  Some "vm" => Ok VmEngine
  Some other => Err ("unknown run engine: " ++ other ++ "; expected eval or vm")

export
runFlagGiven : String -> List String -> Bool
runFlagGiven _ [] = False
runFlagGiven wanted ("--target" :: _ :: rest) = runFlagGiven wanted rest
runFlagGiven wanted ("--engine" :: _ :: rest) = runFlagGiven wanted rest
runFlagGiven wanted (name :: rest)
  | isSwitch name
    || startsWith "--target=" name
    || startsWith "--engine=" name = name == wanted || runFlagGiven wanted rest
  | otherwise = False
# DESUGAR
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DData Public "RunEngine" () ((variant "EvalEngine" (ConPos)) (variant "VmEngine" (ConPos))) ())
(DTypeSig false "isSwitch" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSwitch" ((PVar "name")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "--json"))) (EBinOp "==" (EVar "name") (ELit (LString "--release")))) (EBinOp "==" (EVar "name") (ELit (LString "--allow-internal")))) (EBinOp "==" (EVar "name") (ELit (LString "--types")))))
(DTypeSig true "runArgvFilter" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "runArgvFilter" ((PCons (PLit (LString "--target")) (PCons PWild (PVar "rest")))) (EApp (EVar "runArgvFilter") (EVar "rest")))
(DFunDef false "runArgvFilter" ((PCons (PLit (LString "--engine")) (PCons PWild (PVar "rest")))) (EApp (EVar "runArgvFilter") (EVar "rest")))
(DFunDef false "runArgvFilter" ((PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "--target="))) (EVar "name"))) (EApp (EApp (EVar "startsWith") (ELit (LString "--engine="))) (EVar "name"))) (EApp (EVar "runArgvFilter") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "runArgvFilter" ((PVar "argv")) (EVar "argv"))
(DTypeSig false "prefixValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "prefixValue" ((PVar "wanted")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PCons (PVar "name") (PCons (PVar "value") (PVar "rest")))) (EIf (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "--target"))) (EBinOp "==" (EVar "name") (ELit (LString "--engine")))) (EApp (EApp (EVar "go") (EIf (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EVar "Some") (EVar "value")) (EVar "acc"))) (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit)))) (clause ((PVar "acc") (PCons (PVar "name") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "wanted") (ELit (LString "=")))) (EVar "name")) (EApp (EApp (EVar "go") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "wanted")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name")))) (EVar "rest")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "--target="))) (EVar "name"))) (EApp (EApp (EVar "startsWith") (ELit (LString "--engine="))) (EVar "name"))) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "rest")) (EIf (EVar "otherwise") (EVar "acc") (EApp (EVar "__fallthrough__") (ELit LUnit)))))) (clause ((PVar "acc") (PList)) (EVar "acc")))) (EApp (EVar "go") (EVar "None"))))
(DTypeSig true "runTargetFlag" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "runTargetFlag" () (EApp (EVar "prefixValue") (ELit (LString "--target"))))
(DTypeSig true "runEngine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunEngine"))))
(DFunDef false "runEngine" ((PVar "argv")) (EMatch (EApp (EApp (EVar "prefixValue") (ELit (LString "--engine"))) (EVar "argv")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "EvalEngine"))) (arm (PCon "Some" (PLit (LString "eval"))) () (EApp (EVar "Ok") (EVar "EvalEngine"))) (arm (PCon "Some" (PLit (LString "vm"))) () (EApp (EVar "Ok") (EVar "VmEngine"))) (arm (PCon "Some" (PVar "other")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown run engine: ")) (EVar "other")) (ELit (LString "; expected eval or vm")))))))
(DTypeSig true "runFlagGiven" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "runFlagGiven" (PWild (PList)) (EVar "False"))
(DFunDef false "runFlagGiven" ((PVar "wanted") (PCons (PLit (LString "--target")) (PCons PWild (PVar "rest")))) (EApp (EApp (EVar "runFlagGiven") (EVar "wanted")) (EVar "rest")))
(DFunDef false "runFlagGiven" ((PVar "wanted") (PCons (PLit (LString "--engine")) (PCons PWild (PVar "rest")))) (EApp (EApp (EVar "runFlagGiven") (EVar "wanted")) (EVar "rest")))
(DFunDef false "runFlagGiven" ((PVar "wanted") (PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "--target="))) (EVar "name"))) (EApp (EApp (EVar "startsWith") (ELit (LString "--engine="))) (EVar "name"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EApp (EVar "runFlagGiven") (EVar "wanted")) (EVar "rest"))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "__fallthrough__") (ELit LUnit)))))
# MARK
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DData Public "RunEngine" () ((variant "EvalEngine" (ConPos)) (variant "VmEngine" (ConPos))) ())
(DTypeSig false "isSwitch" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSwitch" ((PVar "name")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "--json"))) (EBinOp "==" (EVar "name") (ELit (LString "--release")))) (EBinOp "==" (EVar "name") (ELit (LString "--allow-internal")))) (EBinOp "==" (EVar "name") (ELit (LString "--types")))))
(DTypeSig true "runArgvFilter" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "runArgvFilter" ((PCons (PLit (LString "--target")) (PCons PWild (PVar "rest")))) (EApp (EVar "runArgvFilter") (EVar "rest")))
(DFunDef false "runArgvFilter" ((PCons (PLit (LString "--engine")) (PCons PWild (PVar "rest")))) (EApp (EVar "runArgvFilter") (EVar "rest")))
(DFunDef false "runArgvFilter" ((PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "--target="))) (EVar "name"))) (EApp (EApp (EVar "startsWith") (ELit (LString "--engine="))) (EVar "name"))) (EApp (EVar "runArgvFilter") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "runArgvFilter" ((PVar "argv")) (EVar "argv"))
(DTypeSig false "prefixValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "prefixValue" ((PVar "wanted")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PCons (PVar "name") (PCons (PVar "value") (PVar "rest")))) (EIf (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "--target"))) (EBinOp "==" (EVar "name") (ELit (LString "--engine")))) (EApp (EApp (EVar "go") (EIf (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EVar "Some") (EVar "value")) (EVar "acc"))) (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit)))) (clause ((PVar "acc") (PCons (PVar "name") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "wanted") (ELit (LString "=")))) (EVar "name")) (EApp (EApp (EVar "go") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "wanted")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name")))) (EVar "rest")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "--target="))) (EVar "name"))) (EApp (EApp (EVar "startsWith") (ELit (LString "--engine="))) (EVar "name"))) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "rest")) (EIf (EVar "otherwise") (EVar "acc") (EApp (EVar "__fallthrough__") (ELit LUnit)))))) (clause ((PVar "acc") (PList)) (EVar "acc")))) (EApp (EVar "go") (EVar "None"))))
(DTypeSig true "runTargetFlag" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "runTargetFlag" () (EApp (EVar "prefixValue") (ELit (LString "--target"))))
(DTypeSig true "runEngine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunEngine"))))
(DFunDef false "runEngine" ((PVar "argv")) (EMatch (EApp (EApp (EVar "prefixValue") (ELit (LString "--engine"))) (EVar "argv")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "EvalEngine"))) (arm (PCon "Some" (PLit (LString "eval"))) () (EApp (EVar "Ok") (EVar "EvalEngine"))) (arm (PCon "Some" (PLit (LString "vm"))) () (EApp (EVar "Ok") (EVar "VmEngine"))) (arm (PCon "Some" (PVar "other")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown run engine: ")) (EVar "other")) (ELit (LString "; expected eval or vm")))))))
(DTypeSig true "runFlagGiven" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "runFlagGiven" (PWild (PList)) (EVar "False"))
(DFunDef false "runFlagGiven" ((PVar "wanted") (PCons (PLit (LString "--target")) (PCons PWild (PVar "rest")))) (EApp (EApp (EVar "runFlagGiven") (EVar "wanted")) (EVar "rest")))
(DFunDef false "runFlagGiven" ((PVar "wanted") (PCons (PLit (LString "--engine")) (PCons PWild (PVar "rest")))) (EApp (EApp (EVar "runFlagGiven") (EVar "wanted")) (EVar "rest")))
(DFunDef false "runFlagGiven" ((PVar "wanted") (PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "--target="))) (EVar "name"))) (EApp (EApp (EVar "startsWith") (ELit (LString "--engine="))) (EVar "name"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EApp (EVar "runFlagGiven") (EVar "wanted")) (EVar "rest"))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "__fallthrough__") (ELit LUnit)))))
