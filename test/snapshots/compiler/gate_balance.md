# META
source_lines=179
stages=DESUGAR,MARK
# SOURCE
-- `medaka gate balance` and `medaka gate budget`: the row each gate runs on, and the grade of
-- its cost, from the recorded costs that `gate_pack` reads.

import tools.gate_answer.{
  missingValueOverride, registryPath, readRegistry, emit
}
import tools.gate_oracles.{balGateOracles, knownOracles, multicallOracles}
import tools.gate_ci.{ciDiffAt}
import support.path.{hostTextAt, joinPath}
import driver.install_root.{installedRoot}
import support.replace_file.{rewriteSource}
import args.{
  ArgSpec,
  Args,
  spec,
  value,
  withStrictDash,
  parse,
  flagValue,
  unknownFlagMessage,
}
import tools.gate_pack.{
  balNewText,
  budgetOutput,
}
import support.util.{
  splitNl,
}

data BalArgs = BalArgs {
  registry : Option String,
  baseline : Option String,
  check : Bool,
}

parseBalArgs : List String -> BalArgs -> Result String BalArgs
parseBalArgs [] acc = Ok acc
parseBalArgs ("--registry" :: p :: rest) acc =
  parseBalArgs rest BalArgs { acc | registry = Some p }
parseBalArgs ("--registry" :: []) _ =
  Err "medaka gate balance: --registry needs a path"
parseBalArgs ("--baseline" :: p :: rest) acc =
  parseBalArgs rest BalArgs { acc | baseline = Some p }
parseBalArgs ("--baseline" :: []) _ =
  Err "medaka gate balance: --baseline needs a path"
parseBalArgs ("--check" :: rest) acc =
  parseBalArgs rest BalArgs { acc | check = True }
parseBalArgs (a :: _) _ = Err "medaka gate balance: unexpected argument: \{a}"

-- The cost baseline of the installed tree, unless `--baseline` names another.
balBaselinePath : Option String -> String -> String
balBaselinePath (Some p) _ = p
balBaselinePath None root =
  joinPath (joinPath root "test") "gate_cost_baseline.json"

-- Writes [out], unless the registry already holds it.
balWrite : String -> String -> String -> String -> <IO> Result String String
balWrite regPath regSrc out head
  | out == regSrc =
    Ok
      "\{head}medaka gate balance: \{regPath} already balanced — no shard assignment changed\n"
  | otherwise = match rewriteSource regPath regSrc out
    Err m =>
      Err
        "\{head}medaka gate balance: cannot write \{regPath}: \{hostTextAt regPath m}"
    Ok _ =>
      Ok
        "\{head}medaka gate balance: rewrote the shard assignments in \{regPath}\n"

-- `--check`: whether `balWrite` would write, without writing (see `gate_ci.ciCheckResult`).
balCheckResult : String -> String -> String -> String -> Result String String
balCheckResult regPath regSrc out head
  | out == regSrc =
    Ok "\{head}medaka gate balance: \{regPath} already balanced\n"
  | otherwise =
    Err
      (stringConcat [
        head,
        "medaka gate balance: \{regPath}: the committed shard assignment is not the\n",
        "one the balancer derives from test/gate_cost_baseline.json.  A `shard` field\n",
        "is DERIVED DATA (#2178): it is not hand-editable, and a hand edit that keeps\n",
        "ci.yml self-consistent is exactly what this check exists to catch.  First\n",
        "differing line:\n",
        ciDiffAt (splitNl regSrc) (splitNl out) 1,
        "\nRun 'medaka gate balance' then 'make gen-ci', and commit both.\n",
      ])

export
balCmdBody : List String -> <IO> Unit
balCmdBody argv = match parseBalArgs argv BalArgs {
  registry = None,
  baseline = None,
  check = False,
}
  Err m => emit (Err m)
  Ok a => emit (balOutput a)

balOutput : BalArgs -> <IO> Result String String
balOutput a = do
  let root = installedRoot ()
  let regPath = registryPath a.registry
  regSrc <- readRegistry "balance" regPath
  baseSrc <- readBaseline "balance" (balBaselinePath a.baseline root)
  (head, out) <- balNewText
    regPath
    regSrc
    baseSrc
    (balGateOracles root regSrc)
    (knownOracles root)
    (multicallOracles root)
  if a.check then
    balCheckResult regPath regSrc out head
  else
    balWrite regPath regSrc out head

-- The text of the cost baseline at [path], or what [verb] says when it cannot be
-- read.
readBaseline : String -> String -> <IO> Result String String
readBaseline verb path =
  mapErr
    (m =>
      "medaka gate \{verb}: cannot read cost baseline \{path}: \{hostTextAt path m}")
    (readFile path)

data BudgetArgs = BudgetArgs {
  registry : Option String,
  baseline : Option String,
  commitMessage : String,
}

budgetArgSpec : ArgSpec
budgetArgSpec =
  withStrictDash
    (spec "gate budget" [
      value ["--registry"] "PATH" "override the gate registry path",
      value ["--baseline"] "PATH" "override the cost baseline path",
      value
        ["--commit-message"]
        "TEXT"
        "commit message to scan for a Gate-Budget-Override trailer",
    ])

budgetMissingValue : List (String, String)
budgetMissingValue = [
  ("--registry", "medaka gate budget: --registry needs a path"),
  ("--baseline", "medaka gate budget: --baseline needs a path"),
  ("--commit-message", "medaka gate budget: --commit-message needs a value"),
]

budgetCommitMessage : Args -> String
budgetCommitMessage a = optionOr "" (flagValue "--commit-message" a)

parseBudgetArgs : List String -> Result String BudgetArgs
parseBudgetArgs argv = match parse budgetArgSpec argv
  Err m => Err (missingValueOverride budgetArgSpec budgetMissingValue m)
  Ok a => match a.positionals
    [] => Ok BudgetArgs {
      registry = flagValue "--registry" a,
      baseline = flagValue "--baseline" a,
      commitMessage = budgetCommitMessage a,
    }
    p :: _ => Err (unknownFlagMessage budgetArgSpec p)

export
budgetCmdBody : List String -> <IO> Unit
budgetCmdBody argv = emit (do
  a <- parseBudgetArgs argv
  let root = installedRoot ()
  let regPath = registryPath a.registry
  regSrc <- readRegistry "budget" regPath
  baseSrc <- readBaseline "budget" (balBaselinePath a.baseline root)
  budgetOutput
    regPath
    regSrc
    baseSrc
    (balGateOracles root regSrc)
    (knownOracles root)
    (multicallOracles root)
    a.commitMessage)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "missingValueOverride" false) (mem "registryPath" false) (mem "readRegistry" false) (mem "emit" false))))
(DUse false (UseGroup ("tools" "gate_oracles") ((mem "balGateOracles" false) (mem "knownOracles" false) (mem "multicallOracles" false))))
(DUse false (UseGroup ("tools" "gate_ci") ((mem "ciDiffAt" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "spec" false) (mem "value" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flagValue" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("tools" "gate_pack") ((mem "balNewText" false) (mem "budgetOutput" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitNl" false))))
(DData Private "BalArgs" () ((variant "BalArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "baseline" (TyApp (TyCon "Option") (TyCon "String"))) (field "check" (TyCon "Bool"))))) ())
(DTypeSig false "parseBalArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "BalArgs") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BalArgs")))))
(DFunDef false "parseBalArgs" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc")))
(DFunDef false "parseBalArgs" ((PCons (PLit (LString "--registry")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseBalArgs") (EVar "rest")) (EVariantUpdate "BalArgs" (EVar "acc") ((fa "registry" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseBalArgs" ((PCons (PLit (LString "--registry")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate balance: --registry needs a path"))))
(DFunDef false "parseBalArgs" ((PCons (PLit (LString "--baseline")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseBalArgs") (EVar "rest")) (EVariantUpdate "BalArgs" (EVar "acc") ((fa "baseline" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseBalArgs" ((PCons (PLit (LString "--baseline")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate balance: --baseline needs a path"))))
(DFunDef false "parseBalArgs" ((PCons (PLit (LString "--check")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "parseBalArgs") (EVar "rest")) (EVariantUpdate "BalArgs" (EVar "acc") ((fa "check" (EVar "True"))))))
(DFunDef false "parseBalArgs" ((PCons (PVar "a") PWild) PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: unexpected argument: ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))
(DTypeSig false "balBaselinePath" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "balBaselinePath" ((PCon "Some" (PVar "p")) PWild) (EVar "p"))
(DFunDef false "balBaselinePath" ((PCon "None") (PVar "root")) (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test")))) (ELit (LString "gate_cost_baseline.json"))))
(DTypeSig false "balWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "balWrite" ((PVar "regPath") (PVar "regSrc") (PVar "out") (PVar "head")) (EIf (EBinOp "==" (EVar "out") (EVar "regSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString " already balanced — no shard assignment changed\n")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "regPath")) (EVar "regSrc")) (EVar "out")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: cannot write "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "regPath")) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: rewrote the shard assignments in "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString "\n")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCheckResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "balCheckResult" ((PVar "regPath") (PVar "regSrc") (PVar "out") (PVar "head")) (EIf (EBinOp "==" (EVar "out") (EVar "regSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString " already balanced\n")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EVar "head") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": the committed shard assignment is not the\n"))) (ELit (LString "one the balancer derives from test/gate_cost_baseline.json.  A `shard` field\n")) (ELit (LString "is DERIVED DATA (#2178): it is not hand-editable, and a hand edit that keeps\n")) (ELit (LString "ci.yml self-consistent is exactly what this check exists to catch.  First\n")) (ELit (LString "differing line:\n")) (EApp (EApp (EApp (EVar "ciDiffAt") (EApp (EVar "splitNl") (EVar "regSrc"))) (EApp (EVar "splitNl") (EVar "out"))) (ELit (LInt 1))) (ELit (LString "\nRun 'medaka gate balance' then 'make gen-ci', and commit both.\n"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "balCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "balCmdBody" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parseBalArgs") (EVar "argv")) (ERecordCreate "BalArgs" ((fa "registry" (EVar "None")) (fa "baseline" (EVar "None")) (fa "check" (EVar "False"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "emit") (EApp (EVar "balOutput") (EVar "a"))))))
(DTypeSig false "balOutput" (TyFun (TyCon "BalArgs") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "balOutput" ((PVar "a")) (ELet false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit)) (ELet false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "balance"))) (EVar "regPath"))) (ELam ((PVar "regSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readBaseline") (ELit (LString "balance"))) (EApp (EApp (EVar "balBaselinePath") (EFieldAccess (EVar "a") "baseline")) (EVar "root")))) (ELam ((PVar "baseSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "balNewText") (EVar "regPath")) (EVar "regSrc")) (EVar "baseSrc")) (EApp (EApp (EVar "balGateOracles") (EVar "root")) (EVar "regSrc"))) (EApp (EVar "knownOracles") (EVar "root"))) (EApp (EVar "multicallOracles") (EVar "root")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "head") (PVar "out")) () (EIf (EFieldAccess (EVar "a") "check") (EApp (EApp (EApp (EApp (EVar "balCheckResult") (EVar "regPath")) (EVar "regSrc")) (EVar "out")) (EVar "head")) (EApp (EApp (EApp (EApp (EVar "balWrite") (EVar "regPath")) (EVar "regSrc")) (EVar "out")) (EVar "head"))))))))))))))
(DTypeSig false "readBaseline" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readBaseline" ((PVar "verb") (PVar "path")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": cannot read cost baseline "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "m")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "path"))))
(DData Private "BudgetArgs" () ((variant "BudgetArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "baseline" (TyApp (TyCon "Option") (TyCon "String"))) (field "commitMessage" (TyCon "String"))))) ())
(DTypeSig false "budgetArgSpec" (TyCon "ArgSpec"))
(DFunDef false "budgetArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate budget"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--baseline")))) (ELit (LString "PATH"))) (ELit (LString "override the cost baseline path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--commit-message")))) (ELit (LString "TEXT"))) (ELit (LString "commit message to scan for a Gate-Budget-Override trailer")))))))
(DTypeSig false "budgetMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "budgetMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate budget: --registry needs a path"))) (ETuple (ELit (LString "--baseline")) (ELit (LString "medaka gate budget: --baseline needs a path"))) (ETuple (ELit (LString "--commit-message")) (ELit (LString "medaka gate budget: --commit-message needs a value")))))
(DTypeSig false "budgetCommitMessage" (TyFun (TyCon "Args") (TyCon "String")))
(DFunDef false "budgetCommitMessage" ((PVar "a")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "flagValue") (ELit (LString "--commit-message"))) (EVar "a"))))
(DTypeSig false "parseBudgetArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BudgetArgs"))))
(DFunDef false "parseBudgetArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "budgetArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "budgetArgSpec")) (EVar "budgetMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "BudgetArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "baseline" (EApp (EApp (EVar "flagValue") (ELit (LString "--baseline"))) (EVar "a"))) (fa "commitMessage" (EApp (EVar "budgetCommitMessage") (EVar "a"))))))) (arm (PCons (PVar "p") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "unknownFlagMessage") (EVar "budgetArgSpec")) (EVar "p"))))))))
(DTypeSig true "budgetCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "budgetCmdBody" ((PVar "argv")) (EApp (EVar "emit") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseBudgetArgs") (EVar "argv"))) (ELam ((PVar "a")) (ELet false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit)) (ELet false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "budget"))) (EVar "regPath"))) (ELam ((PVar "regSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readBaseline") (ELit (LString "budget"))) (EApp (EApp (EVar "balBaselinePath") (EFieldAccess (EVar "a") "baseline")) (EVar "root")))) (ELam ((PVar "baseSrc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "budgetOutput") (EVar "regPath")) (EVar "regSrc")) (EVar "baseSrc")) (EApp (EApp (EVar "balGateOracles") (EVar "root")) (EVar "regSrc"))) (EApp (EVar "knownOracles") (EVar "root"))) (EApp (EVar "multicallOracles") (EVar "root"))) (EFieldAccess (EVar "a") "commitMessage"))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "missingValueOverride" false) (mem "registryPath" false) (mem "readRegistry" false) (mem "emit" false))))
(DUse false (UseGroup ("tools" "gate_oracles") ((mem "balGateOracles" false) (mem "knownOracles" false) (mem "multicallOracles" false))))
(DUse false (UseGroup ("tools" "gate_ci") ((mem "ciDiffAt" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "spec" false) (mem "value" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flagValue" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("tools" "gate_pack") ((mem "balNewText" false) (mem "budgetOutput" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitNl" false))))
(DData Private "BalArgs" () ((variant "BalArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "baseline" (TyApp (TyCon "Option") (TyCon "String"))) (field "check" (TyCon "Bool"))))) ())
(DTypeSig false "parseBalArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "BalArgs") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BalArgs")))))
(DFunDef false "parseBalArgs" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc")))
(DFunDef false "parseBalArgs" ((PCons (PLit (LString "--registry")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseBalArgs") (EVar "rest")) (EVariantUpdate "BalArgs" (EVar "acc") ((fa "registry" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseBalArgs" ((PCons (PLit (LString "--registry")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate balance: --registry needs a path"))))
(DFunDef false "parseBalArgs" ((PCons (PLit (LString "--baseline")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseBalArgs") (EVar "rest")) (EVariantUpdate "BalArgs" (EVar "acc") ((fa "baseline" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseBalArgs" ((PCons (PLit (LString "--baseline")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate balance: --baseline needs a path"))))
(DFunDef false "parseBalArgs" ((PCons (PLit (LString "--check")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "parseBalArgs") (EVar "rest")) (EVariantUpdate "BalArgs" (EVar "acc") ((fa "check" (EVar "True"))))))
(DFunDef false "parseBalArgs" ((PCons (PVar "a") PWild) PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: unexpected argument: ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))
(DTypeSig false "balBaselinePath" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "balBaselinePath" ((PCon "Some" (PVar "p")) PWild) (EVar "p"))
(DFunDef false "balBaselinePath" ((PCon "None") (PVar "root")) (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test")))) (ELit (LString "gate_cost_baseline.json"))))
(DTypeSig false "balWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "balWrite" ((PVar "regPath") (PVar "regSrc") (PVar "out") (PVar "head")) (EIf (EBinOp "==" (EVar "out") (EVar "regSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString " already balanced — no shard assignment changed\n")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "regPath")) (EVar "regSrc")) (EVar "out")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: cannot write "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "regPath")) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: rewrote the shard assignments in "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString "\n")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCheckResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "balCheckResult" ((PVar "regPath") (PVar "regSrc") (PVar "out") (PVar "head")) (EIf (EBinOp "==" (EVar "out") (EVar "regSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString " already balanced\n")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EVar "head") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": the committed shard assignment is not the\n"))) (ELit (LString "one the balancer derives from test/gate_cost_baseline.json.  A `shard` field\n")) (ELit (LString "is DERIVED DATA (#2178): it is not hand-editable, and a hand edit that keeps\n")) (ELit (LString "ci.yml self-consistent is exactly what this check exists to catch.  First\n")) (ELit (LString "differing line:\n")) (EApp (EApp (EApp (EVar "ciDiffAt") (EApp (EVar "splitNl") (EVar "regSrc"))) (EApp (EVar "splitNl") (EVar "out"))) (ELit (LInt 1))) (ELit (LString "\nRun 'medaka gate balance' then 'make gen-ci', and commit both.\n"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "balCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "balCmdBody" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parseBalArgs") (EVar "argv")) (ERecordCreate "BalArgs" ((fa "registry" (EVar "None")) (fa "baseline" (EVar "None")) (fa "check" (EVar "False"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "emit") (EApp (EVar "balOutput") (EVar "a"))))))
(DTypeSig false "balOutput" (TyFun (TyCon "BalArgs") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "balOutput" ((PVar "a")) (ELet false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit)) (ELet false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "balance"))) (EVar "regPath"))) (ELam ((PVar "regSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readBaseline") (ELit (LString "balance"))) (EApp (EApp (EVar "balBaselinePath") (EFieldAccess (EVar "a") "baseline")) (EVar "root")))) (ELam ((PVar "baseSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "balNewText") (EVar "regPath")) (EVar "regSrc")) (EVar "baseSrc")) (EApp (EApp (EVar "balGateOracles") (EVar "root")) (EVar "regSrc"))) (EApp (EVar "knownOracles") (EVar "root"))) (EApp (EVar "multicallOracles") (EVar "root")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "head") (PVar "out")) () (EIf (EFieldAccess (EVar "a") "check") (EApp (EApp (EApp (EApp (EVar "balCheckResult") (EVar "regPath")) (EVar "regSrc")) (EVar "out")) (EVar "head")) (EApp (EApp (EApp (EApp (EVar "balWrite") (EVar "regPath")) (EVar "regSrc")) (EVar "out")) (EVar "head"))))))))))))))
(DTypeSig false "readBaseline" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readBaseline" ((PVar "verb") (PVar "path")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": cannot read cost baseline "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "m")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "path"))))
(DData Private "BudgetArgs" () ((variant "BudgetArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "baseline" (TyApp (TyCon "Option") (TyCon "String"))) (field "commitMessage" (TyCon "String"))))) ())
(DTypeSig false "budgetArgSpec" (TyCon "ArgSpec"))
(DFunDef false "budgetArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate budget"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--baseline")))) (ELit (LString "PATH"))) (ELit (LString "override the cost baseline path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--commit-message")))) (ELit (LString "TEXT"))) (ELit (LString "commit message to scan for a Gate-Budget-Override trailer")))))))
(DTypeSig false "budgetMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "budgetMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate budget: --registry needs a path"))) (ETuple (ELit (LString "--baseline")) (ELit (LString "medaka gate budget: --baseline needs a path"))) (ETuple (ELit (LString "--commit-message")) (ELit (LString "medaka gate budget: --commit-message needs a value")))))
(DTypeSig false "budgetCommitMessage" (TyFun (TyCon "Args") (TyCon "String")))
(DFunDef false "budgetCommitMessage" ((PVar "a")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "flagValue") (ELit (LString "--commit-message"))) (EVar "a"))))
(DTypeSig false "parseBudgetArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BudgetArgs"))))
(DFunDef false "parseBudgetArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "budgetArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "budgetArgSpec")) (EVar "budgetMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "BudgetArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "baseline" (EApp (EApp (EVar "flagValue") (ELit (LString "--baseline"))) (EVar "a"))) (fa "commitMessage" (EApp (EVar "budgetCommitMessage") (EVar "a"))))))) (arm (PCons (PVar "p") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "unknownFlagMessage") (EVar "budgetArgSpec")) (EVar "p"))))))))
(DTypeSig true "budgetCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "budgetCmdBody" ((PVar "argv")) (EApp (EVar "emit") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseBudgetArgs") (EVar "argv"))) (ELam ((PVar "a")) (ELet false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit)) (ELet false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "budget"))) (EVar "regPath"))) (ELam ((PVar "regSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readBaseline") (ELit (LString "budget"))) (EApp (EApp (EVar "balBaselinePath") (EFieldAccess (EVar "a") "baseline")) (EVar "root")))) (ELam ((PVar "baseSrc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "budgetOutput") (EVar "regPath")) (EVar "regSrc")) (EVar "baseSrc")) (EApp (EApp (EVar "balGateOracles") (EVar "root")) (EVar "regSrc"))) (EApp (EVar "knownOracles") (EVar "root"))) (EApp (EVar "multicallOracles") (EVar "root"))) (EFieldAccess (EVar "a") "commitMessage"))))))))))))
