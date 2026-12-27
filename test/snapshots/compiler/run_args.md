# META
source_lines=107
stages=DESUGAR,MARK
# SOURCE
import list.{head, takeWhile, unique}
import string.{split, startsWith}
import support.util.{joinWith}

public export data RunEngine = EvalEngine | VmEngine

isSwitch : String -> Bool
isSwitch name =
  name == "--json"
    || name == "--release"
    || name == "--allow-internal"
    || name == "--no-confine"
    || name == "--types"

-- The one roster of valued flags. Each takes the next token as its value, and
-- also has a glued `--flag=value` form. Adding a valued flag is one line here.
valuedFlags : List String
valuedFlags = ["--target", "--engine", "--policy"]

isValuedFlag : String -> Bool
isValuedFlag name = elem name valuedFlags

isGluedValued : String -> Bool
isGluedValued name = any (flag => startsWith (flag ++ "=") name) valuedFlags

-- The first positional ends flag parsing; subsequent tokens belong to the program.
export
runArgvFilter : List String -> List String
runArgvFilter (name :: _ :: rest)
  | isValuedFlag name = runArgvFilter rest
runArgvFilter (name :: rest)
  | isSwitch name || isGluedValued name = runArgvFilter rest
runArgvFilter argv = argv

-- The flags that change what a run may do or what runs it.  The others of `run`, such as
-- `--json`, are names a program often gives flags of its own.
notedFlags : List String
notedFlags = ["--policy", "--no-confine", "--engine"]

-- What to say where [args], the arguments of the program at [target], hold one of
-- `notedFlags`, which only counts before the file.  A `--` says that what follows is
-- the program's.
export
misplacedFlagNote : String -> List String -> Option String
misplacedFlagNote target args =
  match (args
    |> takeWhile (/= "--")
    |> filterMap (head << split "=")
    |> filter (a => elem a notedFlags)
    |> unique)
    [] => None
    flags =>
      let named = joinWith ", " (map (f => "`\{f}`") flags)
      let (verb, it) = match flags
        [_] => ("goes", "it")
        _ => ("go", "them")
      Some
        "\{named} after `\{target}` \{verb} to the program, not to `medaka run`; write \{it} before `\{target}`, or `--` before the program's arguments if that is meant"

prefixValue : String -> List String -> Option String
prefixValue wanted argv =
  fold (_ value => Some value) None (prefixValues wanted argv)

-- Every value [wanted] is given before the first positional, in order.
prefixValues : String -> List String -> List String
prefixValues wanted = go
  where
    go (name :: value :: rest)
      | isValuedFlag name = if name == wanted then value :: go rest else go rest
    go (name :: rest)
      | startsWith (wanted ++ "=") name =
        stringSlice (stringLength wanted + 1) (stringLength name) name
          :: go rest
      | isSwitch name || isGluedValued name = go rest
      | otherwise = []
    go [] = []

export
runTargetFlag : List String -> Option String
runTargetFlag = prefixValue "--target"

-- The policy file the run is held to (`tools.run_policy`).  A run is held to
-- one policy: of two, neither is silently the one that counts.
export
runPolicyFlag : List String -> Result String (Option String)
runPolicyFlag argv = match prefixValues "--policy" argv
  [] => Ok None
  [path] => Ok (Some path)
  _ => Err "`--policy` is given more than once; give one policy file"

export
runEngine : List String -> Result String RunEngine
runEngine argv = match prefixValue "--engine" argv
  None => Ok VmEngine
  Some "eval" => Ok EvalEngine
  Some "vm" => Ok VmEngine
  Some other => Err ("unknown run engine: " ++ other ++ "; expected eval or vm")

export
runFlagGiven : String -> List String -> Bool
runFlagGiven _ [] = False
runFlagGiven wanted (name :: _ :: rest)
  | isValuedFlag name = runFlagGiven wanted rest
runFlagGiven wanted (name :: rest)
  | isSwitch name || isGluedValued name =
    name == wanted || runFlagGiven wanted rest
  | otherwise = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "takeWhile" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DData Public "RunEngine" () ((variant "EvalEngine" (ConPos)) (variant "VmEngine" (ConPos))) ())
(DTypeSig false "isSwitch" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSwitch" ((PVar "name")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "--json"))) (EBinOp "==" (EVar "name") (ELit (LString "--release")))) (EBinOp "==" (EVar "name") (ELit (LString "--allow-internal")))) (EBinOp "==" (EVar "name") (ELit (LString "--no-confine")))) (EBinOp "==" (EVar "name") (ELit (LString "--types")))))
(DTypeSig false "valuedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "valuedFlags" () (EListLit (ELit (LString "--target")) (ELit (LString "--engine")) (ELit (LString "--policy"))))
(DTypeSig false "isValuedFlag" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isValuedFlag" ((PVar "name")) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "valuedFlags")))
(DTypeSig false "isGluedValued" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isGluedValued" ((PVar "name")) (EApp (EApp (EVar "any") (ELam ((PVar "flag")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "flag") (ELit (LString "=")))) (EVar "name")))) (EVar "valuedFlags")))
(DTypeSig true "runArgvFilter" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "runArgvFilter" ((PCons (PVar "name") (PCons PWild (PVar "rest")))) (EIf (EApp (EVar "isValuedFlag") (EVar "name")) (EApp (EVar "runArgvFilter") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "runArgvFilter" ((PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EVar "isGluedValued") (EVar "name"))) (EApp (EVar "runArgvFilter") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "runArgvFilter" ((PVar "argv")) (EVar "argv"))
(DTypeSig false "notedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "notedFlags" () (EListLit (ELit (LString "--policy")) (ELit (LString "--no-confine")) (ELit (LString "--engine"))))
(DTypeSig true "misplacedFlagNote" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "misplacedFlagNote" ((PVar "target") (PVar "args")) (EMatch (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "args") (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "--")))))) (EApp (EVar "filterMap") (EBinOp "<<" (EVar "head") (EApp (EVar "split") (ELit (LString "=")))))) (EApp (EVar "filter") (ELam ((PVar "a")) (EApp (EApp (EVar "elem") (EVar "a")) (EVar "notedFlags"))))) (EVar "unique")) (arm (PList) () (EVar "None")) (arm (PVar "flags") () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "`"))))) (EVar "flags")))) (DoLet false false (PTuple (PVar "verb") (PVar "it")) (EMatch (EVar "flags") (arm (PList PWild) () (ETuple (ELit (LString "goes")) (ELit (LString "it")))) (arm PWild () (ETuple (ELit (LString "go")) (ELit (LString "them")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString " after `"))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString " to the program, not to `medaka run`; write "))) (EApp (EVar "$core.display") (EVar "it"))) (ELit (LString " before `"))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`, or `--` before the program's arguments if that is meant")))))))))
(DTypeSig false "prefixValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "prefixValue" ((PVar "wanted") (PVar "argv")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "value")) (EApp (EVar "Some") (EVar "value")))) (EVar "None")) (EApp (EApp (EVar "prefixValues") (EVar "wanted")) (EVar "argv"))))
(DTypeSig false "prefixValues" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "prefixValues" ((PVar "wanted")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "name") (PCons (PVar "value") (PVar "rest")))) (EIf (EApp (EVar "isValuedFlag") (EVar "name")) (EIf (EBinOp "==" (EVar "name") (EVar "wanted")) (EBinOp "::" (EVar "value") (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "name") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "wanted") (ELit (LString "=")))) (EVar "name")) (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "wanted")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name")) (EApp (EVar "go") (EVar "rest"))) (EIf (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EVar "isGluedValued") (EVar "name"))) (EApp (EVar "go") (EVar "rest")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (clause ((PList)) (EListLit)))) (EVar "go")))
(DTypeSig true "runTargetFlag" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "runTargetFlag" () (EApp (EVar "prefixValue") (ELit (LString "--target"))))
(DTypeSig true "runPolicyFlag" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "runPolicyFlag" ((PVar "argv")) (EMatch (EApp (EApp (EVar "prefixValues") (ELit (LString "--policy"))) (EVar "argv")) (arm (PList) () (EApp (EVar "Ok") (EVar "None"))) (arm (PList (PVar "path")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "path")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "`--policy` is given more than once; give one policy file"))))))
(DTypeSig true "runEngine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunEngine"))))
(DFunDef false "runEngine" ((PVar "argv")) (EMatch (EApp (EApp (EVar "prefixValue") (ELit (LString "--engine"))) (EVar "argv")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "VmEngine"))) (arm (PCon "Some" (PLit (LString "eval"))) () (EApp (EVar "Ok") (EVar "EvalEngine"))) (arm (PCon "Some" (PLit (LString "vm"))) () (EApp (EVar "Ok") (EVar "VmEngine"))) (arm (PCon "Some" (PVar "other")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown run engine: ")) (EVar "other")) (ELit (LString "; expected eval or vm")))))))
(DTypeSig true "runFlagGiven" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "runFlagGiven" (PWild (PList)) (EVar "False"))
(DFunDef false "runFlagGiven" ((PVar "wanted") (PCons (PVar "name") (PCons PWild (PVar "rest")))) (EIf (EApp (EVar "isValuedFlag") (EVar "name")) (EApp (EApp (EVar "runFlagGiven") (EVar "wanted")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "runFlagGiven" ((PVar "wanted") (PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EVar "isGluedValued") (EVar "name"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EApp (EVar "runFlagGiven") (EVar "wanted")) (EVar "rest"))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "takeWhile" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DData Public "RunEngine" () ((variant "EvalEngine" (ConPos)) (variant "VmEngine" (ConPos))) ())
(DTypeSig false "isSwitch" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSwitch" ((PVar "name")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "--json"))) (EBinOp "==" (EVar "name") (ELit (LString "--release")))) (EBinOp "==" (EVar "name") (ELit (LString "--allow-internal")))) (EBinOp "==" (EVar "name") (ELit (LString "--no-confine")))) (EBinOp "==" (EVar "name") (ELit (LString "--types")))))
(DTypeSig false "valuedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "valuedFlags" () (EListLit (ELit (LString "--target")) (ELit (LString "--engine")) (ELit (LString "--policy"))))
(DTypeSig false "isValuedFlag" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isValuedFlag" ((PVar "name")) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "valuedFlags")))
(DTypeSig false "isGluedValued" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isGluedValued" ((PVar "name")) (EApp (EApp (EDictApp "any") (ELam ((PVar "flag")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "flag") (ELit (LString "=")))) (EVar "name")))) (EVar "valuedFlags")))
(DTypeSig true "runArgvFilter" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "runArgvFilter" ((PCons (PVar "name") (PCons PWild (PVar "rest")))) (EIf (EApp (EVar "isValuedFlag") (EVar "name")) (EApp (EVar "runArgvFilter") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "runArgvFilter" ((PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EVar "isGluedValued") (EVar "name"))) (EApp (EVar "runArgvFilter") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "runArgvFilter" ((PVar "argv")) (EVar "argv"))
(DTypeSig false "notedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "notedFlags" () (EListLit (ELit (LString "--policy")) (ELit (LString "--no-confine")) (ELit (LString "--engine"))))
(DTypeSig true "misplacedFlagNote" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "misplacedFlagNote" ((PVar "target") (PVar "args")) (EMatch (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "args") (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "--")))))) (EApp (EMethodRef "filterMap") (EBinOp "<<" (EVar "head") (EApp (EVar "split") (ELit (LString "=")))))) (EApp (EMethodRef "filter") (ELam ((PVar "a")) (EApp (EApp (EDictApp "elem") (EVar "a")) (EVar "notedFlags"))))) (EVar "unique")) (arm (PList) () (EVar "None")) (arm (PVar "flags") () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "`"))))) (EVar "flags")))) (DoLet false false (PTuple (PVar "verb") (PVar "it")) (EMatch (EVar "flags") (arm (PList PWild) () (ETuple (ELit (LString "goes")) (ELit (LString "it")))) (arm PWild () (ETuple (ELit (LString "go")) (ELit (LString "them")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString " after `"))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString " to the program, not to `medaka run`; write "))) (EApp (EVar "$core.display") (EVar "it"))) (ELit (LString " before `"))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`, or `--` before the program's arguments if that is meant")))))))))
(DTypeSig false "prefixValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "prefixValue" ((PVar "wanted") (PVar "argv")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "value")) (EApp (EVar "Some") (EVar "value")))) (EVar "None")) (EApp (EApp (EVar "prefixValues") (EVar "wanted")) (EVar "argv"))))
(DTypeSig false "prefixValues" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "prefixValues" ((PVar "wanted")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "name") (PCons (PVar "value") (PVar "rest")))) (EIf (EApp (EVar "isValuedFlag") (EVar "name")) (EIf (EBinOp "==" (EVar "name") (EVar "wanted")) (EBinOp "::" (EVar "value") (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "name") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "wanted") (ELit (LString "=")))) (EVar "name")) (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "wanted")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name")) (EApp (EVar "go") (EVar "rest"))) (EIf (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EVar "isGluedValued") (EVar "name"))) (EApp (EVar "go") (EVar "rest")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (clause ((PList)) (EListLit)))) (EVar "go")))
(DTypeSig true "runTargetFlag" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "runTargetFlag" () (EApp (EVar "prefixValue") (ELit (LString "--target"))))
(DTypeSig true "runPolicyFlag" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "runPolicyFlag" ((PVar "argv")) (EMatch (EApp (EApp (EVar "prefixValues") (ELit (LString "--policy"))) (EVar "argv")) (arm (PList) () (EApp (EVar "Ok") (EVar "None"))) (arm (PList (PVar "path")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "path")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "`--policy` is given more than once; give one policy file"))))))
(DTypeSig true "runEngine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunEngine"))))
(DFunDef false "runEngine" ((PVar "argv")) (EMatch (EApp (EApp (EVar "prefixValue") (ELit (LString "--engine"))) (EVar "argv")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "VmEngine"))) (arm (PCon "Some" (PLit (LString "eval"))) () (EApp (EVar "Ok") (EVar "EvalEngine"))) (arm (PCon "Some" (PLit (LString "vm"))) () (EApp (EVar "Ok") (EVar "VmEngine"))) (arm (PCon "Some" (PVar "other")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown run engine: ")) (EVar "other")) (ELit (LString "; expected eval or vm")))))))
(DTypeSig true "runFlagGiven" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "runFlagGiven" (PWild (PList)) (EVar "False"))
(DFunDef false "runFlagGiven" ((PVar "wanted") (PCons (PVar "name") (PCons PWild (PVar "rest")))) (EIf (EApp (EVar "isValuedFlag") (EVar "name")) (EApp (EApp (EVar "runFlagGiven") (EVar "wanted")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "runFlagGiven" ((PVar "wanted") (PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "||" (EApp (EVar "isSwitch") (EVar "name")) (EApp (EVar "isGluedValued") (EVar "name"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EApp (EVar "runFlagGiven") (EVar "wanted")) (EVar "rest"))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))
