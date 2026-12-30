# META
source_lines=229
stages=DESUGAR,MARK
# SOURCE
import list.{reverse}
import string.{join, split, trim}
import support.util.{filterList}
import ir.core_ir.{CProgram}
import ir.core_ir_sexp.{cprogramToSexpWith, faithfulSexpMode}
import ir.core_lint.{lintProgram}
-- The runner for a declared list of Core IR passes.  A pass is a named
-- `CProgram -> CProgram` step over a context `c` that the pass list's owner
-- defines, so this module knows no pass and imports no lowering.

-- One step of a pipeline: [passRun] reads the context and rewrites the program.
public export data CorePass c = CorePass {
  passName : String,
  passRun : c -> CProgram -> CProgram,
}

-- Built once by the caller (a value, never ambient state).  [lint] says when the
-- runner checks the program (`LintWhen`); [dumpAfter] names the passes
-- whose output is captured, with "all" for every pass.  [wholeProgram] says the
-- program lowered is the entire program being compiled, which a pass that counts
-- implementations over it needs.  `defaultPassConfig` and `passConfigOfEnv` leave
-- it False, as does a lowering of a part (a prelude object's half); only
-- `wholeProgramConfigOfEnv` and `lowerProgramEmitWith` set it.  [noInline] names
-- top-level functions the inliner and specializer must leave alone, beyond those a
-- `@noinline` attribute marks.  [interpreted] says the Core is run as it leaves
-- the passes, by the bytecode VM: no later compiler inlines a call, so the
-- inliner takes every small function (`core_opt_inline`, P6).  [jitted] says a
-- JIT compiles the emitted code with call feedback, as V8 compiles WasmGC: it
-- inlines a call through a known function itself, so the static-argument pass
-- makes no copies, which would cost the module size and compile time, and the
-- inliner runs one round, not two.  [closedRoots] is `Some` only for a program
-- every instance of which is constructed by code in it: its entry bindings, from
-- which the reach passes keep what a run can use (`ir.dispatch_reach`).
-- [regionFunctions] names the functions a native lowering makes region sites
-- (`ir.core_region_sites`), a tool for testing and measuring the runtime's
-- regions: empty in every normal build.
public export data PassConfig = PassConfig {
  lint : LintWhen,
  dumpAfter : List String,
  wholeProgram : Bool,
  noInline : List String,
  interpreted : Bool,
  jitted : Bool,
  closedRoots : Option (List String),
  regionFunctions : List String,
}

-- When a run checks its program against `core_lint`.  `LintLast` checks the
-- program the last pass leaves, so a fault stops the build but names no pass;
-- `LintEveryPass` checks the input and the program after each pass, and names
-- the first pass that leaves a fault.
public export data LintWhen =
  | LintNever
  | LintLast
  | LintEveryPass
  deriving (Eq, Debug)

-- The library default: unlinted, because library callers (tests, tools) lower
-- programs that need not be well scoped.  The emit entries turn lint on.
export
defaultPassConfig : PassConfig
defaultPassConfig = PassConfig {
  lint = LintNever,
  dumpAfter = [],
  wholeProgram = False,
  noInline = [],
  interpreted = False,
  jitted = False,
  closedRoots = None,
  regionFunctions = [],
}

-- [config] for a backend a JIT compiles (`jitted`).
export
asJitted : PassConfig -> PassConfig
asJitted config = { config | jitted = True }

-- A broken invariant found after pass [faultPass], or in the input (`input`), or
-- in the program a `LintLast` run ends with (`outputLabel`).
public export data PassFault = PassFault {
  faultPass : String,
  faultMessage : String,
}

-- The internal-error text of a run's faults: the first fault's pass and every
-- finding of that pass.  A finding in the program of a `LintLast` run says how to
-- have the pass named.
export
faultReport : List PassFault -> Option String
faultReport [] = None
faultReport (fault :: rest) =
  let same = filterList (f => f.faultPass == fault.faultPass) (fault :: rest)
  let hint =
    if fault.faultPass == outputLabel then
      "\nMEDAKA_CORE_LINT=1 names the pass at fault"
    else
      ""
  Some
    ("core lint after \{fault.faultPass}: "
      ++ join "\n" (map (f => f.faultMessage) same)
      ++ hint)

-- The final program, the captured dumps as (pass name, sexp text) in list
-- order, and the faults found.
public export data PassRun = PassRun {
  program : CProgram,
  dumps : List (String, String),
  faults : List PassFault,
}

wantsDump : PassConfig -> String -> Bool
wantsDump config which =
  elem "all" config.dumpAfter || elem which config.dumpAfter

-- The name a `LintLast` run gives the program it checks, as `input` names the
-- program before the first pass.
export
outputLabel : String
outputLabel = "output"

-- The Core lint switch an emit entry reads: `1` checks the input and the program
-- after every pass, `0` checks nothing, and unset checks the program the last
-- pass leaves.  Any other value is an error naming the valid ones.
export
coreLintSwitch : Option String -> Result String LintWhen
coreLintSwitch None = Ok LintLast
coreLintSwitch (Some "1") = Ok LintEveryPass
coreLintSwitch (Some "0") = Ok LintNever
coreLintSwitch (Some other) = Err "unknown value `\{other}`; valid values: 0, 1"

-- An on/off switch an emit entry reads: `1` on, `0` off, unset on.  Any other
-- value is an error naming the valid ones.
export
lintSwitch : Option String -> Result String Bool
lintSwitch None = Ok True
lintSwitch (Some "1") = Ok True
lintSwitch (Some "0") = Ok False
lintSwitch (Some other) = Err "unknown value `\{other}`; valid values: 0, 1"

-- The jitted switch an emit entry reads: `1` lowers as for a jitted backend
-- (`PassConfig.jitted`), `0` off, unset off.  Any other value is an error naming
-- the valid ones.  The TMC census sets it on its LLVM arm, so that both backends
-- emit the same Core.
export
jittedSwitch : Option String -> Result String Bool
jittedSwitch None = Ok False
jittedSwitch (Some "1") = Ok True
jittedSwitch (Some "0") = Ok False
jittedSwitch (Some other) = Err "unknown value `\{other}`; valid values: 0, 1"

-- A comma-separated dump request against a pipeline whose passes are
-- [passNames].  Besides those names it may use `input` (the program before the
-- first pass) and `all` (every pass; `input` is dumped only when named).  An
-- unknown name is an error naming the valid ones.
export
dumpSwitch : List String -> Option String -> Result String (List String)
dumpSwitch passNames value =
  let valid = passNames ++ ["input", "all"]
  let names = match value
    Some text => filterList (/= "") (split "," text)
    None => []
  match filterList (n => not (elem n valid)) names
    [] => Ok names
    bad :: _ =>
      Err "unknown pass name `\{bad}`; valid names: \{join ", " valid}"

-- The functions an emit entry is asked to make region sites
-- (`PassConfig.regionFunctions`): comma-separated names, none when unset.
-- The names are not checked against the program, which the entry has not read.
export
regionFunctionsSwitch : Option String -> List String
regionFunctionsSwitch None = []
regionFunctionsSwitch (Some names) =
  filterList (/= "") (map trim (split "," names))

-- Runs [passes] left to right over [start].  A pass that panics is not caught.
-- Under `LintEveryPass` the start program is checked under the name `input` and
-- the program after each pass under that pass's name; under `LintLast` only the
-- final program is, under `outputLabel`.  A dump of `input` is the start program.
export
runPasses : PassConfig -> c -> List (CorePass c) -> CProgram -> PassRun
runPasses config ctx passes start =
  let first = PassRun {
    program = start,
    dumps =
      if elem "input" config.dumpAfter then [("input", dumped start)] else [],
    faults = reverse (lintFaults config "input" start),
  }
  let stepped = fold (step config ctx) first passes
  let faults = match config.lint
    LintLast => faultsOf outputLabel stepped.program
    LintNever => []
    LintEveryPass => reverse stepped.faults
  PassRun {
    program = stepped.program,
    dumps = reverse stepped.dumps,
    faults = faults,
  }

-- A dump of [prog], its dictionary routes with what each is built from.
dumped : CProgram -> String
dumped = cprogramToSexpWith faithfulSexpMode

-- The faults of [prog] under the name [which], when every pass is checked.
lintFaults : PassConfig -> String -> CProgram -> List PassFault
lintFaults config which prog = match config.lint
  LintEveryPass => faultsOf which prog
  LintNever => []
  LintLast => []

faultsOf : String -> CProgram -> List PassFault
faultsOf which prog =
  map
    (message => PassFault { faultPass = which, faultMessage = message })
    (lintProgram prog)

step : PassConfig -> c -> PassRun -> CorePass c -> PassRun
step config ctx acc pass =
  let next = pass.passRun ctx acc.program
  let dumps =
    if wantsDump config pass.passName then
      (pass.passName, dumped next) :: acc.dumps
    else
      acc.dumps
  PassRun {
    program = next,
    dumps = dumps,
    faults = reverse (lintFaults config pass.passName next) ++ acc.faults,
  }
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" false))))
(DUse false (UseGroup ("ir" "core_ir_sexp") ((mem "cprogramToSexpWith" false) (mem "faithfulSexpMode" false))))
(DUse false (UseGroup ("ir" "core_lint") ((mem "lintProgram" false))))
(DData Public "CorePass" ("c") ((variant "CorePass" (ConNamed (field "passName" (TyCon "String")) (field "passRun" (TyFun (TyVar "c") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))))) ())
(DData Public "PassConfig" () ((variant "PassConfig" (ConNamed (field "lint" (TyCon "LintWhen")) (field "dumpAfter" (TyApp (TyCon "List") (TyCon "String"))) (field "wholeProgram" (TyCon "Bool")) (field "noInline" (TyApp (TyCon "List") (TyCon "String"))) (field "interpreted" (TyCon "Bool")) (field "jitted" (TyCon "Bool")) (field "closedRoots" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (field "regionFunctions" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "LintWhen" () ((variant "LintNever" (ConPos)) (variant "LintLast" (ConPos)) (variant "LintEveryPass" (ConPos))) ())
(DImpl true "Eq" ((TyCon "LintWhen")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LintNever") (PCon "LintNever")) () (EVar "True")) (arm (PTuple (PCon "LintLast") (PCon "LintLast")) () (EVar "True")) (arm (PTuple (PCon "LintEveryPass") (PCon "LintEveryPass")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "LintWhen")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LintNever") () (ELit (LString "LintNever"))) (arm (PCon "LintLast") () (ELit (LString "LintLast"))) (arm (PCon "LintEveryPass") () (ELit (LString "LintEveryPass")))))))
(DTypeSig true "defaultPassConfig" (TyCon "PassConfig"))
(DFunDef false "defaultPassConfig" () (ERecordCreate "PassConfig" ((fa "lint" (EVar "LintNever")) (fa "dumpAfter" (EListLit)) (fa "wholeProgram" (EVar "False")) (fa "noInline" (EListLit)) (fa "interpreted" (EVar "False")) (fa "jitted" (EVar "False")) (fa "closedRoots" (EVar "None")) (fa "regionFunctions" (EListLit)))))
(DTypeSig true "asJitted" (TyFun (TyCon "PassConfig") (TyCon "PassConfig")))
(DFunDef false "asJitted" ((PVar "config")) (ERecordUpdate (EVar "config") ((fa "jitted" (EVar "True")))))
(DData Public "PassFault" () ((variant "PassFault" (ConNamed (field "faultPass" (TyCon "String")) (field "faultMessage" (TyCon "String"))))) ())
(DTypeSig true "faultReport" (TyFun (TyApp (TyCon "List") (TyCon "PassFault")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "faultReport" ((PList)) (EVar "None"))
(DFunDef false "faultReport" ((PCons (PVar "fault") (PVar "rest"))) (EBlock (DoLet false false (PVar "same") (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EBinOp "==" (EFieldAccess (EVar "f") "faultPass") (EFieldAccess (EVar "fault") "faultPass")))) (EBinOp "::" (EVar "fault") (EVar "rest")))) (DoLet false false (PVar "hint") (EIf (EBinOp "==" (EFieldAccess (EVar "fault") "faultPass") (EVar "outputLabel")) (ELit (LString "\nMEDAKA_CORE_LINT=1 names the pass at fault")) (ELit (LString "")))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "core lint after ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "faultPass"))) (ELit (LString ": "))) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "faultMessage"))) (EVar "same")))) (EVar "hint"))))))
(DData Public "PassRun" () ((variant "PassRun" (ConNamed (field "program" (TyCon "CProgram")) (field "dumps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "faults" (TyApp (TyCon "List") (TyCon "PassFault")))))) ())
(DTypeSig false "wantsDump" (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "wantsDump" ((PVar "config") (PVar "which")) (EBinOp "||" (EApp (EApp (EVar "elem") (ELit (LString "all"))) (EFieldAccess (EVar "config") "dumpAfter")) (EApp (EApp (EVar "elem") (EVar "which")) (EFieldAccess (EVar "config") "dumpAfter"))))
(DTypeSig true "outputLabel" (TyCon "String"))
(DFunDef false "outputLabel" () (ELit (LString "output")))
(DTypeSig true "coreLintSwitch" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LintWhen"))))
(DFunDef false "coreLintSwitch" ((PCon "None")) (EApp (EVar "Ok") (EVar "LintLast")))
(DFunDef false "coreLintSwitch" ((PCon "Some" (PLit (LString "1")))) (EApp (EVar "Ok") (EVar "LintEveryPass")))
(DFunDef false "coreLintSwitch" ((PCon "Some" (PLit (LString "0")))) (EApp (EVar "Ok") (EVar "LintNever")))
(DFunDef false "coreLintSwitch" ((PCon "Some" (PVar "other"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown value `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`; valid values: 0, 1")))))
(DTypeSig true "lintSwitch" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "lintSwitch" ((PCon "None")) (EApp (EVar "Ok") (EVar "True")))
(DFunDef false "lintSwitch" ((PCon "Some" (PLit (LString "1")))) (EApp (EVar "Ok") (EVar "True")))
(DFunDef false "lintSwitch" ((PCon "Some" (PLit (LString "0")))) (EApp (EVar "Ok") (EVar "False")))
(DFunDef false "lintSwitch" ((PCon "Some" (PVar "other"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown value `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`; valid values: 0, 1")))))
(DTypeSig true "jittedSwitch" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "jittedSwitch" ((PCon "None")) (EApp (EVar "Ok") (EVar "False")))
(DFunDef false "jittedSwitch" ((PCon "Some" (PLit (LString "1")))) (EApp (EVar "Ok") (EVar "True")))
(DFunDef false "jittedSwitch" ((PCon "Some" (PLit (LString "0")))) (EApp (EVar "Ok") (EVar "False")))
(DFunDef false "jittedSwitch" ((PCon "Some" (PVar "other"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown value `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`; valid values: 0, 1")))))
(DTypeSig true "dumpSwitch" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dumpSwitch" ((PVar "passNames") (PVar "value")) (EBlock (DoLet false false (PVar "valid") (EBinOp "++" (EVar "passNames") (EListLit (ELit (LString "input")) (ELit (LString "all"))))) (DoLet false false (PVar "names") (EMatch (EVar "value") (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "text")))) (arm (PCon "None") () (EListLit)))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "n")) (EVar "valid"))))) (EVar "names")) (arm (PList) () (EApp (EVar "Ok") (EVar "names"))) (arm (PCons (PVar "bad") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown pass name `")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "`; valid names: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "valid")))) (ELit (LString "")))))))))
(DTypeSig true "regionFunctionsSwitch" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "regionFunctionsSwitch" ((PCon "None")) (EListLit))
(DFunDef false "regionFunctionsSwitch" ((PCon "Some" (PVar "names"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "names")))))
(DTypeSig true "runPasses" (TyFun (TyCon "PassConfig") (TyFun (TyVar "c") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyVar "c"))) (TyFun (TyCon "CProgram") (TyCon "PassRun"))))))
(DFunDef false "runPasses" ((PVar "config") (PVar "ctx") (PVar "passes") (PVar "start")) (EBlock (DoLet false false (PVar "first") (ERecordCreate "PassRun" ((fa "program" (EVar "start")) (fa "dumps" (EIf (EApp (EApp (EVar "elem") (ELit (LString "input"))) (EFieldAccess (EVar "config") "dumpAfter")) (EListLit (ETuple (ELit (LString "input")) (EApp (EVar "dumped") (EVar "start")))) (EListLit))) (fa "faults" (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "lintFaults") (EVar "config")) (ELit (LString "input"))) (EVar "start"))))))) (DoLet false false (PVar "stepped") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "step") (EVar "config")) (EVar "ctx"))) (EVar "first")) (EVar "passes"))) (DoLet false false (PVar "faults") (EMatch (EFieldAccess (EVar "config") "lint") (arm (PCon "LintLast") () (EApp (EApp (EVar "faultsOf") (EVar "outputLabel")) (EFieldAccess (EVar "stepped") "program"))) (arm (PCon "LintNever") () (EListLit)) (arm (PCon "LintEveryPass") () (EApp (EVar "reverse") (EFieldAccess (EVar "stepped") "faults"))))) (DoExpr (ERecordCreate "PassRun" ((fa "program" (EFieldAccess (EVar "stepped") "program")) (fa "dumps" (EApp (EVar "reverse") (EFieldAccess (EVar "stepped") "dumps"))) (fa "faults" (EVar "faults")))))))
(DTypeSig false "dumped" (TyFun (TyCon "CProgram") (TyCon "String")))
(DFunDef false "dumped" () (EApp (EVar "cprogramToSexpWith") (EVar "faithfulSexpMode")))
(DTypeSig false "lintFaults" (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "PassFault"))))))
(DFunDef false "lintFaults" ((PVar "config") (PVar "which") (PVar "prog")) (EMatch (EFieldAccess (EVar "config") "lint") (arm (PCon "LintEveryPass") () (EApp (EApp (EVar "faultsOf") (EVar "which")) (EVar "prog"))) (arm (PCon "LintNever") () (EListLit)) (arm (PCon "LintLast") () (EListLit))))
(DTypeSig false "faultsOf" (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "PassFault")))))
(DFunDef false "faultsOf" ((PVar "which") (PVar "prog")) (EApp (EApp (EVar "map") (ELam ((PVar "message")) (ERecordCreate "PassFault" ((fa "faultPass" (EVar "which")) (fa "faultMessage" (EVar "message")))))) (EApp (EVar "lintProgram") (EVar "prog"))))
(DTypeSig false "step" (TyFun (TyCon "PassConfig") (TyFun (TyVar "c") (TyFun (TyCon "PassRun") (TyFun (TyApp (TyCon "CorePass") (TyVar "c")) (TyCon "PassRun"))))))
(DFunDef false "step" ((PVar "config") (PVar "ctx") (PVar "acc") (PVar "pass")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EFieldAccess (EVar "pass") "passRun") (EVar "ctx")) (EFieldAccess (EVar "acc") "program"))) (DoLet false false (PVar "dumps") (EIf (EApp (EApp (EVar "wantsDump") (EVar "config")) (EFieldAccess (EVar "pass") "passName")) (EBinOp "::" (ETuple (EFieldAccess (EVar "pass") "passName") (EApp (EVar "dumped") (EVar "next"))) (EFieldAccess (EVar "acc") "dumps")) (EFieldAccess (EVar "acc") "dumps"))) (DoExpr (ERecordCreate "PassRun" ((fa "program" (EVar "next")) (fa "dumps" (EVar "dumps")) (fa "faults" (EBinOp "++" (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "lintFaults") (EVar "config")) (EFieldAccess (EVar "pass") "passName")) (EVar "next"))) (EFieldAccess (EVar "acc") "faults"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" false))))
(DUse false (UseGroup ("ir" "core_ir_sexp") ((mem "cprogramToSexpWith" false) (mem "faithfulSexpMode" false))))
(DUse false (UseGroup ("ir" "core_lint") ((mem "lintProgram" false))))
(DData Public "CorePass" ("c") ((variant "CorePass" (ConNamed (field "passName" (TyCon "String")) (field "passRun" (TyFun (TyVar "c") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))))) ())
(DData Public "PassConfig" () ((variant "PassConfig" (ConNamed (field "lint" (TyCon "LintWhen")) (field "dumpAfter" (TyApp (TyCon "List") (TyCon "String"))) (field "wholeProgram" (TyCon "Bool")) (field "noInline" (TyApp (TyCon "List") (TyCon "String"))) (field "interpreted" (TyCon "Bool")) (field "jitted" (TyCon "Bool")) (field "closedRoots" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (field "regionFunctions" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "LintWhen" () ((variant "LintNever" (ConPos)) (variant "LintLast" (ConPos)) (variant "LintEveryPass" (ConPos))) ())
(DImpl true "Eq" ((TyCon "LintWhen")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LintNever") (PCon "LintNever")) () (EVar "True")) (arm (PTuple (PCon "LintLast") (PCon "LintLast")) () (EVar "True")) (arm (PTuple (PCon "LintEveryPass") (PCon "LintEveryPass")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "LintWhen")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LintNever") () (ELit (LString "LintNever"))) (arm (PCon "LintLast") () (ELit (LString "LintLast"))) (arm (PCon "LintEveryPass") () (ELit (LString "LintEveryPass")))))))
(DTypeSig true "defaultPassConfig" (TyCon "PassConfig"))
(DFunDef false "defaultPassConfig" () (ERecordCreate "PassConfig" ((fa "lint" (EVar "LintNever")) (fa "dumpAfter" (EListLit)) (fa "wholeProgram" (EVar "False")) (fa "noInline" (EListLit)) (fa "interpreted" (EVar "False")) (fa "jitted" (EVar "False")) (fa "closedRoots" (EVar "None")) (fa "regionFunctions" (EListLit)))))
(DTypeSig true "asJitted" (TyFun (TyCon "PassConfig") (TyCon "PassConfig")))
(DFunDef false "asJitted" ((PVar "config")) (ERecordUpdate (EVar "config") ((fa "jitted" (EVar "True")))))
(DData Public "PassFault" () ((variant "PassFault" (ConNamed (field "faultPass" (TyCon "String")) (field "faultMessage" (TyCon "String"))))) ())
(DTypeSig true "faultReport" (TyFun (TyApp (TyCon "List") (TyCon "PassFault")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "faultReport" ((PList)) (EVar "None"))
(DFunDef false "faultReport" ((PCons (PVar "fault") (PVar "rest"))) (EBlock (DoLet false false (PVar "same") (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EBinOp "==" (EFieldAccess (EVar "f") "faultPass") (EFieldAccess (EVar "fault") "faultPass")))) (EBinOp "::" (EVar "fault") (EVar "rest")))) (DoLet false false (PVar "hint") (EIf (EBinOp "==" (EFieldAccess (EVar "fault") "faultPass") (EVar "outputLabel")) (ELit (LString "\nMEDAKA_CORE_LINT=1 names the pass at fault")) (ELit (LString "")))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "core lint after ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "faultPass"))) (ELit (LString ": "))) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "faultMessage"))) (EVar "same")))) (EVar "hint"))))))
(DData Public "PassRun" () ((variant "PassRun" (ConNamed (field "program" (TyCon "CProgram")) (field "dumps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "faults" (TyApp (TyCon "List") (TyCon "PassFault")))))) ())
(DTypeSig false "wantsDump" (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "wantsDump" ((PVar "config") (PVar "which")) (EBinOp "||" (EApp (EApp (EDictApp "elem") (ELit (LString "all"))) (EFieldAccess (EVar "config") "dumpAfter")) (EApp (EApp (EDictApp "elem") (EVar "which")) (EFieldAccess (EVar "config") "dumpAfter"))))
(DTypeSig true "outputLabel" (TyCon "String"))
(DFunDef false "outputLabel" () (ELit (LString "output")))
(DTypeSig true "coreLintSwitch" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LintWhen"))))
(DFunDef false "coreLintSwitch" ((PCon "None")) (EApp (EVar "Ok") (EVar "LintLast")))
(DFunDef false "coreLintSwitch" ((PCon "Some" (PLit (LString "1")))) (EApp (EVar "Ok") (EVar "LintEveryPass")))
(DFunDef false "coreLintSwitch" ((PCon "Some" (PLit (LString "0")))) (EApp (EVar "Ok") (EVar "LintNever")))
(DFunDef false "coreLintSwitch" ((PCon "Some" (PVar "other"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown value `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`; valid values: 0, 1")))))
(DTypeSig true "lintSwitch" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "lintSwitch" ((PCon "None")) (EApp (EVar "Ok") (EVar "True")))
(DFunDef false "lintSwitch" ((PCon "Some" (PLit (LString "1")))) (EApp (EVar "Ok") (EVar "True")))
(DFunDef false "lintSwitch" ((PCon "Some" (PLit (LString "0")))) (EApp (EVar "Ok") (EVar "False")))
(DFunDef false "lintSwitch" ((PCon "Some" (PVar "other"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown value `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`; valid values: 0, 1")))))
(DTypeSig true "jittedSwitch" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "jittedSwitch" ((PCon "None")) (EApp (EVar "Ok") (EVar "False")))
(DFunDef false "jittedSwitch" ((PCon "Some" (PLit (LString "1")))) (EApp (EVar "Ok") (EVar "True")))
(DFunDef false "jittedSwitch" ((PCon "Some" (PLit (LString "0")))) (EApp (EVar "Ok") (EVar "False")))
(DFunDef false "jittedSwitch" ((PCon "Some" (PVar "other"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown value `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`; valid values: 0, 1")))))
(DTypeSig true "dumpSwitch" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dumpSwitch" ((PVar "passNames") (PVar "value")) (EBlock (DoLet false false (PVar "valid") (EBinOp "++" (EVar "passNames") (EListLit (ELit (LString "input")) (ELit (LString "all"))))) (DoLet false false (PVar "names") (EMatch (EVar "value") (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "text")))) (arm (PCon "None") () (EListLit)))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "valid"))))) (EVar "names")) (arm (PList) () (EApp (EVar "Ok") (EVar "names"))) (arm (PCons (PVar "bad") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown pass name `")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "`; valid names: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "valid")))) (ELit (LString "")))))))))
(DTypeSig true "regionFunctionsSwitch" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "regionFunctionsSwitch" ((PCon "None")) (EListLit))
(DFunDef false "regionFunctionsSwitch" ((PCon "Some" (PVar "names"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "names")))))
(DTypeSig true "runPasses" (TyFun (TyCon "PassConfig") (TyFun (TyVar "c") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyVar "c"))) (TyFun (TyCon "CProgram") (TyCon "PassRun"))))))
(DFunDef false "runPasses" ((PVar "config") (PVar "ctx") (PVar "passes") (PVar "start")) (EBlock (DoLet false false (PVar "first") (ERecordCreate "PassRun" ((fa "program" (EVar "start")) (fa "dumps" (EIf (EApp (EApp (EDictApp "elem") (ELit (LString "input"))) (EFieldAccess (EVar "config") "dumpAfter")) (EListLit (ETuple (ELit (LString "input")) (EApp (EVar "dumped") (EVar "start")))) (EListLit))) (fa "faults" (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "lintFaults") (EVar "config")) (ELit (LString "input"))) (EVar "start"))))))) (DoLet false false (PVar "stepped") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "step") (EVar "config")) (EVar "ctx"))) (EVar "first")) (EVar "passes"))) (DoLet false false (PVar "faults") (EMatch (EFieldAccess (EVar "config") "lint") (arm (PCon "LintLast") () (EApp (EApp (EVar "faultsOf") (EVar "outputLabel")) (EFieldAccess (EVar "stepped") "program"))) (arm (PCon "LintNever") () (EListLit)) (arm (PCon "LintEveryPass") () (EApp (EVar "reverse") (EFieldAccess (EVar "stepped") "faults"))))) (DoExpr (ERecordCreate "PassRun" ((fa "program" (EFieldAccess (EVar "stepped") "program")) (fa "dumps" (EApp (EVar "reverse") (EFieldAccess (EVar "stepped") "dumps"))) (fa "faults" (EVar "faults")))))))
(DTypeSig false "dumped" (TyFun (TyCon "CProgram") (TyCon "String")))
(DFunDef false "dumped" () (EApp (EVar "cprogramToSexpWith") (EVar "faithfulSexpMode")))
(DTypeSig false "lintFaults" (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "PassFault"))))))
(DFunDef false "lintFaults" ((PVar "config") (PVar "which") (PVar "prog")) (EMatch (EFieldAccess (EVar "config") "lint") (arm (PCon "LintEveryPass") () (EApp (EApp (EVar "faultsOf") (EVar "which")) (EVar "prog"))) (arm (PCon "LintNever") () (EListLit)) (arm (PCon "LintLast") () (EListLit))))
(DTypeSig false "faultsOf" (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "PassFault")))))
(DFunDef false "faultsOf" ((PVar "which") (PVar "prog")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "message")) (ERecordCreate "PassFault" ((fa "faultPass" (EVar "which")) (fa "faultMessage" (EVar "message")))))) (EApp (EVar "lintProgram") (EVar "prog"))))
(DTypeSig false "step" (TyFun (TyCon "PassConfig") (TyFun (TyVar "c") (TyFun (TyCon "PassRun") (TyFun (TyApp (TyCon "CorePass") (TyVar "c")) (TyCon "PassRun"))))))
(DFunDef false "step" ((PVar "config") (PVar "ctx") (PVar "acc") (PVar "pass")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EFieldAccess (EVar "pass") "passRun") (EVar "ctx")) (EFieldAccess (EVar "acc") "program"))) (DoLet false false (PVar "dumps") (EIf (EApp (EApp (EVar "wantsDump") (EVar "config")) (EFieldAccess (EVar "pass") "passName")) (EBinOp "::" (ETuple (EFieldAccess (EVar "pass") "passName") (EApp (EVar "dumped") (EVar "next"))) (EFieldAccess (EVar "acc") "dumps")) (EFieldAccess (EVar "acc") "dumps"))) (DoExpr (ERecordCreate "PassRun" ((fa "program" (EVar "next")) (fa "dumps" (EVar "dumps")) (fa "faults" (EBinOp "++" (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "lintFaults") (EVar "config")) (EFieldAccess (EVar "pass") "passName")) (EVar "next"))) (EFieldAccess (EVar "acc") "faults"))))))))
