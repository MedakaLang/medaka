# META
source_lines=557
stages=DESUGAR,MARK
# SOURCE
-- `medaka gate run`: runs the selected gates one after another, each with a scratch directory
-- and a timeout, and reports what each one did.

import tools.gate_answer.{
  missingValueOverride, parseSelectors, registryPath, readRegistry, saidBy, emit
}
import tools.gate_oracles.{staleRefusal}
import support.path.{hostTextAt}
import json.{
  Json(..),
  jArray,
  jObject,
  render,
  parse as parseJson,
  get as jsonGet,
  asInt as jsonAsInt,
}
import driver.install_root.{installedRoot}
import support.replace_file.{writeWhole}
import fs.{makeDirAll}
import temp.{createDirIn}
import args.{
  ArgSpec,
  Args,
  spec,
  switch,
  value,
  withStrictDash,
  parse,
  flag,
  flagValue,
}
import tools.gate_registry.{
  Gate,
  Selector,
  parseRegistry,
  selectGates,
  joinSpace,
}
import tools.gate_pack.{
  timeoutFor,
}
import support.util.{
  envOr,
  joinWith,
  listLen,
  parseDecChecked,
  filterList,
  reverseL,
  splitNl,
}
import string.{
  contains as strContains,
  trimAscii,
}

-- A gate runs with a scratch directory of its own as `TMPDIR`, removed when it returns, and a
-- timeout.  Its stdout and stderr are captured apart and both shown when it fails, since the
-- warning of a stale binary is written to stderr alone.  The exit code is reported as the gate
-- gave it: `diff_compiler_must_fail` is red when it is healthy ([G-MUST-FAIL]), and the
-- registry does not say which gates are such.

-- One gate's outcome.  `spawnError` is "" unless the process could not be started (no script,
-- no scratch directory, no `env`), which is another fact than a gate that ran and failed.
-- `vacuous` is set for a native gate whose module ran no test at all: `medaka test --native`
-- exits 0 for that as it does for a pass, so its `--json` summary tells them apart.
data GateResult = GateResult {
  name : String,
  script : String,
  shell : String,
  exitCode : Int,
  timedOut : Bool,
  spawnError : String,
  seconds : Float,
  out : String,
  err : String,
  vacuous : Bool,
}

-- Everything a gate invocation needs that is the same for every gate in a run.
data RunEnv = RunEnv {
  root : String,
  medaka : String,
  emitter : String,
  scratchRoot : String,
  timeoutOverride : Int,
}

-- ── scratch ─────────────────────────────────────────────────────────────────

-- Where the scratch directories go, by test/lib_scratch.sh's rule: `TMPDIR`, unless it is
-- `/tmp`, which is held in memory on a development box; then `MEDAKA_SCRATCH`.
scratchRootOf : Unit -> <IO> String
scratchRootOf _ =
  let t = envOr "TMPDIR" ""
  if t /= "" && stripSlash t /= "/tmp" then
    t
  else
    envOr "MEDAKA_SCRATCH" "/var/tmp/medaka-scratch"

stripSlash : String -> String
stripSlash s =
  let n = stringLength s
  if n > 1 && stringSlice (n - 1) n s == "/" then stringSlice 0 (n - 1) s else s

makeGateScratch : String -> <IO> Result String String
makeGateScratch root = do
  () <- mapErr display (makeDirAll root)
  mapErr display (createDirIn root)

-- Removes a whole tree: a gate makes directories of its own under its scratch directory.
cleanupScratch : String -> <IO> Unit
cleanupScratch dir =
  bestEffort
    "removing the gate's scratch tree after the run; a leftover temp tree is harmless"
    (runCommand "rm" ["-rf", dir])

-- ── running one gate ────────────────────────────────────────────────────────

-- The interpreter the script's first line names: a gate written for bash fails under dash.
shellFor : String -> <IO> String
shellFor script = match readFile script
  Err _ => "sh"
  Ok src => if strContains "bash" (firstLineOf src) then "bash" else "sh"

firstLineOf : String -> String
firstLineOf s = match splitNl s
  [] => ""
  l :: _ => l

-- The command line of one gate.  `runCommand` takes no environment, so the variables go
-- through `env`; [env] already holds what this process's own environment gave for them.
--
-- `timeout` is GNU coreutils'.  It exits 124 when the time ran out, and 137 when the gate had
-- to be killed 5 seconds later.
gateArgs : RunEnv -> String -> Int -> List String -> List String
gateArgs env scratch secs cmd =
  "MEDAKA_ROOT=\{env.root}"
    :: "MEDAKA=\{env.medaka}"
    :: "MEDAKA_EMITTER=\{env.emitter}"
    :: "TMPDIR=\{scratch}"
    :: "MEDAKA_SCRATCH=\{scratch}"
    :: "JOBS=1"
    :: "timeout"
    :: "-k"
    :: "5s"
    :: "\{intToString secs}s"
    :: cmd

-- What runs a gate, and the label its result lines carry: a script by its own interpreter, a
-- `*_test.mdk` module by `medaka test --native`.
gateInvocation : RunEnv -> Gate -> String -> <IO> (String, List String)
gateInvocation env g script =
  if g.kind == "native" then
    ("medaka test --native", [env.medaka, "test", "--native", "--json", script])
  else
    let sh = shellFor script
    (sh, [sh, script])

spawnFailure : Gate -> String -> String -> Float -> GateResult
spawnFailure g script msg dt = GateResult {
  name = g.name,
  script = script,
  shell = "sh",
  exitCode = 127,
  timedOut = False,
  spawnError = msg,
  seconds = dt,
  out = "",
  err = "",
  vacuous = False,
}

-- The `passed` and `failed` counts of a `medaka test --native --json` answer, none when the
-- output is not one, as when a gate fails before it can print it.
nativeSummaryCounts : String -> Option (Int, Int)
nativeSummaryCounts out = match parseJson (trimAscii out)
  Err _ => None
  Ok j => summaryPassFail j

summaryPassFail : Json -> Option (Int, Int)
summaryPassFail j = do
  summary <- jsonGet "summary" j
  pj <- jsonGet "passed" summary
  fj <- jsonGet "failed" summary
  p <- jsonAsInt pj
  f <- jsonAsInt fj
  Some (p, f)

-- Whether a native gate passed without running one test.
nativeVacuous : Gate -> Int -> String -> Bool
nativeVacuous g code out =
  g.kind == "native"
    && code == 0
    && (match nativeSummaryCounts out
      Some (0, 0) => True
      _ => False)

-- One timed spawn of `cmd` under the gate's scratch dir and timeout.  `seconds`
-- counts from `t0`, the row's start, so a prepare's time is part of its row's.
-- `timeout` exits 124, or 137 when it had to kill, and so may the command
-- itself: only a spawn that lasted its limit timed out.
-- `named` is what a spawn failure says could not start.
spawnTimed : RunEnv ->
  String ->
  Int ->
  Float ->
  Gate ->
  String ->
  String ->
  String ->
  List String ->
  <IO> GateResult
spawnTimed env scratch secs t0 g script sh named cmd =
  let began = monotonicSec ()
  let res = runCommand "env" (gateArgs env scratch secs cmd)
  let ended = monotonicSec ()
  let dt = ended - t0
  match res
    Err e => spawnFailure g script "could not spawn \{named}: \{e}" dt
    Ok (code, out, errOut) => GateResult {
      name = g.name,
      script = script,
      shell = sh,
      exitCode = code,
      timedOut =
        (code == 124 || code == 137) && ended - began >= intToFloat secs,
      spawnError = "",
      seconds = dt,
      out = out,
      err = errOut,
      vacuous = False,
    }

-- The gate's `prepare` argv, run from the repository root through `sh` so the
-- directory change does not depend on GNU `env -C`.  `None` when there is
-- nothing to run or it exited 0; otherwise the failing gate's result, headed by
-- the prepare's own argv (the gate script never ran), whose `spawnError` names
-- the command and whose output is the command's.
runPrepare : RunEnv ->
  String ->
  Int ->
  Float ->
  Gate ->
  String ->
  <IO> Option GateResult
runPrepare _ _ _ _ g _
  | isEmpty g.prepare = None
runPrepare env scratch secs t0 g script =
  let argv = joinWith " " g.prepare
  let named = "prepare `\{argv}`"
  let cd = ["sh", "-c", "cd \"$1\" && shift && exec \"$@\"", "sh", env.root]
  let r = spawnTimed env scratch secs t0 g script "sh" named (cd ++ g.prepare)
  let note =
    if r.spawnError /= "" then
      r.spawnError
    else if r.timedOut then
      "\{named} timed out after \{intToString secs}s"
    else
      "\{named} failed (exit \{intToString r.exitCode})"
  if r.spawnError == "" && r.exitCode == 0 then
    None
  else
    Some ({ r | shell = "prepare", script = argv, spawnError = note })

runOneGate : RunEnv -> Gate -> <IO> GateResult
runOneGate env g =
  let script = "\{env.root}/\{g.run}"
  if not (fileExists script) then
    spawnFailure
      g
      script
      "gate script not found (registry `run` field): \{g.run}"
      0.0
  else
    let (sh, cmd) = gateInvocation env g script
    let secs = timeoutFor env.timeoutOverride g.cost
    let t0 = monotonicSec ()
    match makeGateScratch env.scratchRoot
      Err e => spawnFailure g script "could not create a scratch dir: \{e}" 0.0
      Ok scratch => match runPrepare env scratch secs t0 g script
        Some failed =>
          cleanupScratch scratch
          failed
        None =>
          let r = spawnTimed env scratch secs t0 g script sh "the gate" cmd
          cleanupScratch scratch
          { r | vacuous = nativeVacuous g r.exitCode r.out }

gateOk : GateResult -> Bool
gateOk r = r.spawnError == "" && r.exitCode == 0 && not r.vacuous

msOf : GateResult -> Int
msOf r = floatToInt (r.seconds * 1000.0)

resultLine : GateResult -> String
resultLine r
  | r.spawnError /= "" = "ERROR \{r.name}  (\{r.spawnError})\n"
  | r.timedOut =
    "TIMEOUT \{r.name}  (exit \{intToString r.exitCode} after \{intToString (msOf r)}ms)\n"
  | r.vacuous =
    "FAIL  \{r.name}  (vacuous: no doctests/props/`test \"…\"` ran, \{intToString (msOf r)}ms)\n"
  | r.exitCode == 0 = "PASS  \{r.name}  (\{intToString (msOf r)}ms)\n"
  | otherwise =
    "FAIL  \{r.name}  (exit \{intToString r.exitCode}, \{intToString (msOf r)}ms)\n"

-- Gates run one after another.  `--jobs` is read and shown in the report and the summary, and
-- changes nothing.
runGatesLoop : RunEnv -> List Gate -> List GateResult -> <IO> List GateResult
runGatesLoop _ [] acc = reverseL acc
runGatesLoop env (g :: gs) acc =
  let r = runOneGate env g
  putStr (resultLine r)
  flushStdout ()
  runGatesLoop env gs (r :: acc)

-- A failing gate's output, the last 200 lines of each stream: more than the longest list of
-- rows one gate prints.

-- The offset after the [want]-th newline of [cs].
afterNewlines : Array Char -> Int -> Int -> Int -> Int
afterNewlines cs i0 len want0 = go i0 want0
  where
    go i want
      | i >= len = len
      | want <= 0 = i
      | arrayGetUnsafe i cs == '\n' = go (i + 1) (want - 1)
      | otherwise = go (i + 1) want

tailLines : Int -> String -> String
tailLines n s =
  let k = listLen (splitNl s)
  if k <= n then
    s
  else
    let cs = stringToChars s
    stringSlice (afterNewlines cs 0 (arrayLength cs) (k - n)) (stringLength s) s

failureDetail : GateResult -> String
failureDetail r =
  let hdr =
    "\n───── \{r.name} — \{r.shell} \{r.script} (exit \{intToString r.exitCode}) ─────\n"
  let o =
    if trimAscii r.out == "" then
      "  (stdout: empty)\n"
    else
      "  ── stdout ──\n\{tailLines 200 r.out}\n"
  let e =
    if trimAscii r.err == "" then
      "  (stderr: empty)\n"
    else
      "  ── stderr ──\n\{tailLines 200 r.err}\n"
  "\{hdr}\{o}\{e}"

-- The results that are not passes.
failing : List GateResult -> List GateResult
failing rs = filterList (r => not (gateOk r)) rs

-- ── summary + report ────────────────────────────────────────────────────────

resultJson : GateResult -> Json
resultJson r = jObject [
  ("name", JString r.name),
  ("script", JString r.script),
  ("shell", JString r.shell),
  ("exit", JInt r.exitCode),
  ("timedOut", JBool r.timedOut),
  ("ms", JInt (msOf r)),
  ("seconds", JFloat r.seconds),
  ("ok", JBool (gateOk r)),
  ("vacuous", JBool r.vacuous),
  ("spawnError", JString r.spawnError),
  ("stdout", JString r.out),
  ("stderr", JString r.err),
]

{- | The machine-readable run report: per-gate timings plus the ok/failing
   tallies.  #2180 (the CI cost ratchet) is the intended consumer; NOTHING in
   this slice enforces a budget from it. -}
runReportJson : Int -> List GateResult -> String
runReportJson jobs rs =
  render
    (jObject [
      ("jobs", JInt jobs),
      ("parallel", JBool False),
      ("ok", JInt (listLen rs - listLen (failing rs))),
      ("failing", JInt (listLen (failing rs))),
      ("gates", jArray (map resultJson rs)),
    ])

-- `--dry-run`: one line a gate, with the interpreter, the script's absolute path, the timeout
-- and the oracles its row names.
dryLine : RunEnv -> Gate -> <IO> String
dryLine env g =
  let script = "\{env.root}/\{g.run}"
  let (sh, _cmd) =
    if fileExists script then gateInvocation env g script else ("sh", [])
  let orc = if isEmpty g.oracles then "-" else joinWith "," g.oracles
  "\{g.name}\t\{sh}\t\{script}\ttimeout=\{intToString (timeoutFor env.timeoutOverride g.cost)}s\toracles=\{orc}\n"

-- ── the `run` subcommand ────────────────────────────────────────────────────

data RunArgs = RunArgs {
  registry : Option String,
  selectors : List String,
  dryRun : Bool,
  json : Bool,
  report : Option String,
  timeoutSecs : Int,
  jobs : Int,
  noStaleCheck : Bool,
}

runArgSpec : ArgSpec
runArgSpec =
  withStrictDash
    (spec "gate run" [
      switch ["--dry-run"] "print what would run, without running it",
      switch ["--json"] "emit the machine-readable timing report",
      switch ["--no-stale-check"] "skip the stale-oracle refusal",
      value ["--registry"] "PATH" "override the gate registry path",
      value ["--report"] "PATH" "write the timing report here",
      value ["--timeout"] "N" "per-gate timeout, in seconds",
      value
        ["--jobs"]
        "N"
        "worker count (reported only; gates run sequentially)",
    ])

runMissingValue : List (String, String)
runMissingValue = [
  ("--registry", "medaka gate run: --registry needs a path"),
  ("--report", "medaka gate run: --report needs a path"),
  ("--timeout", "medaka gate run: --timeout needs a number of seconds"),
  ("--jobs", "medaka gate run: --jobs needs a number"),
]

-- `--timeout` and `--jobs` are read here and not by `args.intValue`, whose message for a value
-- that is no number is worded otherwise.
runTimeout : Args -> Result String Int
runTimeout a = match flagValue "--timeout" a
  None => Ok 0
  Some v => match parseDecChecked v
    None =>
      Err
        "medaka gate run: --timeout needs a whole number of seconds, got '\{v}'"
    Some n => Ok n

runJobs : Args -> Result String Int
runJobs a = match flagValue "--jobs" a
  None => Ok 1
  Some v => match parseDecChecked v
    None => Err "medaka gate run: --jobs needs a whole number, got '\{v}'"
    Some n => Ok n

parseRunArgs : List String -> Result String RunArgs
parseRunArgs argv = match parse runArgSpec argv
  Err m => Err (missingValueOverride runArgSpec runMissingValue m)
  Ok a => do
    timeoutSecs <- runTimeout a
    map
      (jobs => RunArgs {
        registry = flagValue "--registry" a,
        selectors = a.positionals,
        dryRun = flag "--dry-run" a,
        json = flag "--json" a,
        report = flagValue "--report" a,
        timeoutSecs = timeoutSecs,
        jobs = jobs,
        noStaleCheck = flag "--no-stale-check" a,
      })
      (runJobs a)

-- The gates the selectors pick.  A selection of none is an error: a mistyped selector would
-- otherwise pass for a gate that ran.
selectFor : String ->
  List String ->
  List Selector ->
  String ->
  Result String (List Gate)
selectFor path tokens sels src = match parseRegistry src
  Err m => Err "medaka gate run: \{m}"
  Ok gates => match selectGates sels gates
    [] =>
      if isEmpty tokens then
        Err "medaka gate run: \{path} contains no gates"
      else
        Err "medaka gate run: no gates match: \{joinSpace tokens}"
    sel => Ok sel

runEnvFor : RunArgs -> <IO> RunEnv
runEnvFor a =
  let root = installedRoot ()
  RunEnv {
    root = root,
    medaka = envOr "MEDAKA" "\{root}/medaka",
    emitter = envOr "MEDAKA_EMITTER" "\{root}/medaka_emitter",
    scratchRoot = scratchRootOf (),
    timeoutOverride = a.timeoutSecs,
  }

-- Writes the timing report, if one was asked for, and says whether that worked.
writeReport : Option String -> String -> <IO> Bool
writeReport None _ = True
writeReport (Some p) body = match writeWhole p body
  Err m =>
    ePutStrLn
      "medaka gate run: could not write --report \{p}: \{hostTextAt p m}"
    False
  Ok _ => True

summaryLine : Int -> List GateResult -> String
summaryLine jobs rs =
  let bad = listLen (failing rs)
  let ok = listLen rs - bad
  "\n=== gate run: \{intToString ok} ok, \{intToString bad} failing (\{intToString (listLen rs)} gates, --jobs \{intToString jobs} requested, run SEQUENTIALLY) ===\n"

-- Everything after the gates have run: details, summary, report, exit code.
finishRun : RunArgs -> List GateResult -> <IO> Unit
finishRun a rs =
  let wrote = writeReport a.report (runReportJson a.jobs rs ++ "\n")
  let bad = failing rs
  if a.json then
    putStr (runReportJson a.jobs rs ++ "\n")
  else
    putStr (stringConcat (map failureDetail bad))
    putStr (summaryLine a.jobs rs)
    if not (isEmpty bad) then
      putStr "FAILING: \{joinSpace (map (r => r.name) bad)}\n"
  if isEmpty bad && wrote then exit 0 else exit 1

runSelected : RunArgs -> List Gate -> <IO> Unit
runSelected a gs =
  let env = runEnvFor a
  if a.dryRun then
    putStr (stringConcat (map (dryLine env) gs))
  else match staleRefusal a.noStaleCheck env.root gs
    Some banner =>
      ePutStr banner
      exit 1
    None => finishRun a (runGatesLoop env gs [])

export
runRunCmdBody : List String -> <IO> Unit
runRunCmdBody argv = match selectionOf argv
  Err m => emit (Err m)
  Ok (a, gs) => runSelected a gs

-- The arguments, and the gates they select.
selectionOf : List String -> <IO> Result String (RunArgs, List Gate)
selectionOf argv = do
  a <- parseRunArgs argv
  sels <- saidBy "run" (parseSelectors a.selectors)
  let path = registryPath a.registry
  src <- readRegistry "run" path
  gs <- selectFor path a.selectors sels src
  Ok (a, gs)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "missingValueOverride" false) (mem "parseSelectors" false) (mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false))))
(DUse false (UseGroup ("tools" "gate_oracles") ((mem "staleRefusal" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "render" false) (mem "parse" false "parseJson") (mem "get" false "jsonGet") (mem "asInt" false "jsonAsInt"))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeWhole" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("temp") ((mem "createDirIn" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "Selector" false) (mem "parseRegistry" false) (mem "selectGates" false) (mem "joinSpace" false))))
(DUse false (UseGroup ("tools" "gate_pack") ((mem "timeoutFor" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinWith" false) (mem "listLen" false) (mem "parseDecChecked" false) (mem "filterList" false) (mem "reverseL" false) (mem "splitNl" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "strContains") (mem "trimAscii" false))))
(DData Private "GateResult" () ((variant "GateResult" (ConNamed (field "name" (TyCon "String")) (field "script" (TyCon "String")) (field "shell" (TyCon "String")) (field "exitCode" (TyCon "Int")) (field "timedOut" (TyCon "Bool")) (field "spawnError" (TyCon "String")) (field "seconds" (TyCon "Float")) (field "out" (TyCon "String")) (field "err" (TyCon "String")) (field "vacuous" (TyCon "Bool"))))) ())
(DData Private "RunEnv" () ((variant "RunEnv" (ConNamed (field "root" (TyCon "String")) (field "medaka" (TyCon "String")) (field "emitter" (TyCon "String")) (field "scratchRoot" (TyCon "String")) (field "timeoutOverride" (TyCon "Int"))))) ())
(DTypeSig false "scratchRootOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "scratchRootOf" (PWild) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "t") (ELit (LString ""))) (EBinOp "/=" (EApp (EVar "stripSlash") (EVar "t")) (ELit (LString "/tmp")))) (EVar "t") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (ELit (LString "/var/tmp/medaka-scratch")))))))
(DTypeSig false "stripSlash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripSlash" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "/")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "makeGateScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeGateScratch" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EVar "root")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "createDirIn") (EVar "root"))))))))
(DTypeSig false "cleanupScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "cleanupScratch" ((PVar "dir")) (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the gate's scratch tree after the run; a leftover temp tree is harmless"))) (EApp (EApp (EVar "runCommand") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (EVar "dir")))))
(DTypeSig false "shellFor" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "shellFor" ((PVar "script")) (EMatch (EApp (EVar "readFile") (EVar "script")) (arm (PCon "Err" PWild) () (ELit (LString "sh"))) (arm (PCon "Ok" (PVar "src")) () (EIf (EApp (EApp (EVar "strContains") (ELit (LString "bash"))) (EApp (EVar "firstLineOf") (EVar "src"))) (ELit (LString "bash")) (ELit (LString "sh"))))))
(DTypeSig false "firstLineOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLineOf" ((PVar "s")) (EMatch (EApp (EVar "splitNl") (EVar "s")) (arm (PList) () (ELit (LString ""))) (arm (PCons (PVar "l") PWild) () (EVar "l"))))
(DTypeSig false "gateArgs" (TyFun (TyCon "RunEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gateArgs" ((PVar "env") (PVar "scratch") (PVar "secs") (PVar "cmd")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "root"))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "medaka"))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_EMITTER=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "emitter"))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "TMPDIR=")) (EApp (EVar "$core.display") (EVar "scratch"))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_SCRATCH=")) (EApp (EVar "$core.display") (EVar "scratch"))) (ELit (LString ""))) (EBinOp "::" (ELit (LString "JOBS=1")) (EBinOp "::" (ELit (LString "timeout")) (EBinOp "::" (ELit (LString "-k")) (EBinOp "::" (ELit (LString "5s")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "secs")))) (ELit (LString "s"))) (EVar "cmd"))))))))))))
(DTypeSig false "gateInvocation" (TyFun (TyCon "RunEnv") (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "gateInvocation" ((PVar "env") (PVar "g") (PVar "script")) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (ETuple (ELit (LString "medaka test --native")) (EListLit (EFieldAccess (EVar "env") "medaka") (ELit (LString "test")) (ELit (LString "--native")) (ELit (LString "--json")) (EVar "script"))) (EBlock (DoLet false false (PVar "sh") (EApp (EVar "shellFor") (EVar "script"))) (DoExpr (ETuple (EVar "sh") (EListLit (EVar "sh") (EVar "script")))))))
(DTypeSig false "spawnFailure" (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyCon "GateResult"))))))
(DFunDef false "spawnFailure" ((PVar "g") (PVar "script") (PVar "msg") (PVar "dt")) (ERecordCreate "GateResult" ((fa "name" (EFieldAccess (EVar "g") "name")) (fa "script" (EVar "script")) (fa "shell" (ELit (LString "sh"))) (fa "exitCode" (ELit (LInt 127))) (fa "timedOut" (EVar "False")) (fa "spawnError" (EVar "msg")) (fa "seconds" (EVar "dt")) (fa "out" (ELit (LString ""))) (fa "err" (ELit (LString ""))) (fa "vacuous" (EVar "False")))))
(DTypeSig false "nativeSummaryCounts" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "nativeSummaryCounts" ((PVar "out")) (EMatch (EApp (EVar "parseJson") (EApp (EVar "trimAscii") (EVar "out"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "j")) () (EApp (EVar "summaryPassFail") (EVar "j")))))
(DTypeSig false "summaryPassFail" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "summaryPassFail" ((PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "jsonGet") (ELit (LString "summary"))) (EVar "j"))) (ELam ((PVar "summary")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "jsonGet") (ELit (LString "passed"))) (EVar "summary"))) (ELam ((PVar "pj")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "jsonGet") (ELit (LString "failed"))) (EVar "summary"))) (ELam ((PVar "fj")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "jsonAsInt") (EVar "pj"))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "jsonAsInt") (EVar "fj"))) (ELam ((PVar "f")) (EApp (EVar "Some") (ETuple (EVar "p") (EVar "f"))))))))))))))
(DTypeSig false "nativeVacuous" (TyFun (TyCon "Gate") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "nativeVacuous" ((PVar "g") (PVar "code") (PVar "out")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EBinOp "==" (EVar "code") (ELit (LInt 0)))) (EMatch (EApp (EVar "nativeSummaryCounts") (EVar "out")) (arm (PCon "Some" (PTuple (PLit (LInt 0)) (PLit (LInt 0)))) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "spawnTimed" (TyFun (TyCon "RunEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "GateResult"))))))))))))
(DFunDef false "spawnTimed" ((PVar "env") (PVar "scratch") (PVar "secs") (PVar "t0") (PVar "g") (PVar "script") (PVar "sh") (PVar "named") (PVar "cmd")) (EBlock (DoLet false false (PVar "began") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "res") (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EApp (EApp (EApp (EApp (EVar "gateArgs") (EVar "env")) (EVar "scratch")) (EVar "secs")) (EVar "cmd")))) (DoLet false false (PVar "ended") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "dt") (EBinOp "-" (EVar "ended") (EVar "t0"))) (DoExpr (EMatch (EVar "res") (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "spawnFailure") (EVar "g")) (EVar "script")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not spawn ")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "dt"))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "errOut"))) () (ERecordCreate "GateResult" ((fa "name" (EFieldAccess (EVar "g") "name")) (fa "script" (EVar "script")) (fa "shell" (EVar "sh")) (fa "exitCode" (EVar "code")) (fa "timedOut" (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "code") (ELit (LInt 124))) (EBinOp "==" (EVar "code") (ELit (LInt 137)))) (EBinOp ">=" (EBinOp "-" (EVar "ended") (EVar "began")) (EApp (EVar "intToFloat") (EVar "secs"))))) (fa "spawnError" (ELit (LString ""))) (fa "seconds" (EVar "dt")) (fa "out" (EVar "out")) (fa "err" (EVar "errOut")) (fa "vacuous" (EVar "False")))))))))
(DTypeSig false "runPrepare" (TyFun (TyCon "RunEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "GateResult"))))))))))
(DFunDef false "runPrepare" (PWild PWild PWild PWild (PVar "g") PWild) (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "g") "prepare")) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "runPrepare" ((PVar "env") (PVar "scratch") (PVar "secs") (PVar "t0") (PVar "g") (PVar "script")) (EBlock (DoLet false false (PVar "argv") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EFieldAccess (EVar "g") "prepare"))) (DoLet false false (PVar "named") (EBinOp "++" (EBinOp "++" (ELit (LString "prepare `")) (EApp (EVar "$core.display") (EVar "argv"))) (ELit (LString "`")))) (DoLet false false (PVar "cd") (EListLit (ELit (LString "sh")) (ELit (LString "-c")) (ELit (LString "cd \"$1\" && shift && exec \"$@\"")) (ELit (LString "sh")) (EFieldAccess (EVar "env") "root"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "spawnTimed") (EVar "env")) (EVar "scratch")) (EVar "secs")) (EVar "t0")) (EVar "g")) (EVar "script")) (ELit (LString "sh"))) (EVar "named")) (EBinOp "++" (EVar "cd") (EFieldAccess (EVar "g") "prepare")))) (DoLet false false (PVar "note") (EIf (EBinOp "/=" (EFieldAccess (EVar "r") "spawnError") (ELit (LString ""))) (EFieldAccess (EVar "r") "spawnError") (EIf (EFieldAccess (EVar "r") "timedOut") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString " timed out after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "secs")))) (ELit (LString "s"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString " failed (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "exitCode")))) (ELit (LString ")")))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "spawnError") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "r") "exitCode") (ELit (LInt 0)))) (EVar "None") (EApp (EVar "Some") (ERecordUpdate (EVar "r") ((fa "shell" (ELit (LString "prepare"))) (fa "script" (EVar "argv")) (fa "spawnError" (EVar "note")))))))))
(DTypeSig false "runOneGate" (TyFun (TyCon "RunEnv") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyCon "GateResult")))))
(DFunDef false "runOneGate" ((PVar "env") (PVar "g")) (EBlock (DoLet false false (PVar "script") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "script"))) (EApp (EApp (EApp (EApp (EVar "spawnFailure") (EVar "g")) (EVar "script")) (EBinOp "++" (EBinOp "++" (ELit (LString "gate script not found (registry `run` field): ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (ELit (LFloat 0.0))) (EBlock (DoLet false false (PTuple (PVar "sh") (PVar "cmd")) (EApp (EApp (EApp (EVar "gateInvocation") (EVar "env")) (EVar "g")) (EVar "script"))) (DoLet false false (PVar "secs") (EApp (EApp (EVar "timeoutFor") (EFieldAccess (EVar "env") "timeoutOverride")) (EFieldAccess (EVar "g") "cost"))) (DoLet false false (PVar "t0") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "makeGateScratch") (EFieldAccess (EVar "env") "scratchRoot")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "spawnFailure") (EVar "g")) (EVar "script")) (EBinOp "++" (EBinOp "++" (ELit (LString "could not create a scratch dir: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LFloat 0.0)))) (arm (PCon "Ok" (PVar "scratch")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPrepare") (EVar "env")) (EVar "scratch")) (EVar "secs")) (EVar "t0")) (EVar "g")) (EVar "script")) (arm (PCon "Some" (PVar "failed")) () (EBlock (DoExpr (EApp (EVar "cleanupScratch") (EVar "scratch"))) (DoExpr (EVar "failed")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "spawnTimed") (EVar "env")) (EVar "scratch")) (EVar "secs")) (EVar "t0")) (EVar "g")) (EVar "script")) (EVar "sh")) (ELit (LString "the gate"))) (EVar "cmd"))) (DoExpr (EApp (EVar "cleanupScratch") (EVar "scratch"))) (DoExpr (ERecordUpdate (EVar "r") ((fa "vacuous" (EApp (EApp (EApp (EVar "nativeVacuous") (EVar "g")) (EFieldAccess (EVar "r") "exitCode")) (EFieldAccess (EVar "r") "out")))))))))))))))))
(DTypeSig false "gateOk" (TyFun (TyCon "GateResult") (TyCon "Bool")))
(DFunDef false "gateOk" ((PVar "r")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "spawnError") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "r") "exitCode") (ELit (LInt 0)))) (EApp (EVar "not") (EFieldAccess (EVar "r") "vacuous"))))
(DTypeSig false "msOf" (TyFun (TyCon "GateResult") (TyCon "Int")))
(DFunDef false "msOf" ((PVar "r")) (EApp (EVar "floatToInt") (EBinOp "*" (EFieldAccess (EVar "r") "seconds") (ELit (LFloat 1000.0)))))
(DTypeSig false "resultLine" (TyFun (TyCon "GateResult") (TyCon "String")))
(DFunDef false "resultLine" ((PVar "r")) (EIf (EBinOp "/=" (EFieldAccess (EVar "r") "spawnError") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ERROR ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString "  ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "spawnError"))) (ELit (LString ")\n"))) (EIf (EFieldAccess (EVar "r") "timedOut") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TIMEOUT ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString "  (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "exitCode")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "msOf") (EVar "r"))))) (ELit (LString "ms)\n"))) (EIf (EFieldAccess (EVar "r") "vacuous") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FAIL  ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString "  (vacuous: no doctests/props/`test \"…\"` ran, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "msOf") (EVar "r"))))) (ELit (LString "ms)\n"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "exitCode") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PASS  ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString "  ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "msOf") (EVar "r"))))) (ELit (LString "ms)\n"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FAIL  ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString "  (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "exitCode")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "msOf") (EVar "r"))))) (ELit (LString "ms)\n"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "runGatesLoop" (TyFun (TyCon "RunEnv") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "GateResult")))))))
(DFunDef false "runGatesLoop" (PWild (PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "runGatesLoop" ((PVar "env") (PCons (PVar "g") (PVar "gs")) (PVar "acc")) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "runOneGate") (EVar "env")) (EVar "g"))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "resultLine") (EVar "r")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "runGatesLoop") (EVar "env")) (EVar "gs")) (EBinOp "::" (EVar "r") (EVar "acc"))))))
(DTypeSig false "afterNewlines" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "afterNewlines" ((PVar "cs") (PVar "i0") (PVar "len") (PVar "want0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "want")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "len") (EIf (EBinOp "<=" (EVar "want") (ELit (LInt 0))) (EVar "i") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "want") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "want")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "want0"))))
(DTypeSig false "tailLines" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "tailLines" ((PVar "n") (PVar "s")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "listLen") (EApp (EVar "splitNl") (EVar "s")))) (DoExpr (EIf (EBinOp "<=" (EVar "k") (EVar "n")) (EVar "s") (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EApp (EApp (EVar "afterNewlines") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "cs"))) (EBinOp "-" (EVar "k") (EVar "n")))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))))))))
(DTypeSig false "failureDetail" (TyFun (TyCon "GateResult") (TyCon "String")))
(DFunDef false "failureDetail" ((PVar "r")) (EBlock (DoLet false false (PVar "hdr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n───── ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString " — "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "shell"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "script"))) (ELit (LString " (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "exitCode")))) (ELit (LString ") ─────\n")))) (DoLet false false (PVar "o") (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EFieldAccess (EVar "r") "out")) (ELit (LString ""))) (ELit (LString "  (stdout: empty)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ── stdout ──\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailLines") (ELit (LInt 200))) (EFieldAccess (EVar "r") "out")))) (ELit (LString "\n"))))) (DoLet false false (PVar "e") (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EFieldAccess (EVar "r") "err")) (ELit (LString ""))) (ELit (LString "  (stderr: empty)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ── stderr ──\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailLines") (ELit (LInt 200))) (EFieldAccess (EVar "r") "err")))) (ELit (LString "\n"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "hdr"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))
(DTypeSig false "failing" (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyApp (TyCon "List") (TyCon "GateResult"))))
(DFunDef false "failing" ((PVar "rs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "gateOk") (EVar "r"))))) (EVar "rs")))
(DTypeSig false "resultJson" (TyFun (TyCon "GateResult") (TyCon "Json")))
(DFunDef false "resultJson" ((PVar "r")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "name"))) (ETuple (ELit (LString "script")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "script"))) (ETuple (ELit (LString "shell")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "shell"))) (ETuple (ELit (LString "exit")) (EApp (EVar "JInt") (EFieldAccess (EVar "r") "exitCode"))) (ETuple (ELit (LString "timedOut")) (EApp (EVar "JBool") (EFieldAccess (EVar "r") "timedOut"))) (ETuple (ELit (LString "ms")) (EApp (EVar "JInt") (EApp (EVar "msOf") (EVar "r")))) (ETuple (ELit (LString "seconds")) (EApp (EVar "JFloat") (EFieldAccess (EVar "r") "seconds"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "gateOk") (EVar "r")))) (ETuple (ELit (LString "vacuous")) (EApp (EVar "JBool") (EFieldAccess (EVar "r") "vacuous"))) (ETuple (ELit (LString "spawnError")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "spawnError"))) (ETuple (ELit (LString "stdout")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "out"))) (ETuple (ELit (LString "stderr")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "err"))))))
(DTypeSig false "runReportJson" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "String"))))
(DFunDef false "runReportJson" ((PVar "jobs") (PVar "rs")) (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jobs")) (EApp (EVar "JInt") (EVar "jobs"))) (ETuple (ELit (LString "parallel")) (EApp (EVar "JBool") (EVar "False"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EVar "listLen") (EVar "rs")) (EApp (EVar "listLen") (EApp (EVar "failing") (EVar "rs")))))) (ETuple (ELit (LString "failing")) (EApp (EVar "JInt") (EApp (EVar "listLen") (EApp (EVar "failing") (EVar "rs"))))) (ETuple (ELit (LString "gates")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "resultJson")) (EVar "rs"))))))))
(DTypeSig false "dryLine" (TyFun (TyCon "RunEnv") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "dryLine" ((PVar "env") (PVar "g")) (EBlock (DoLet false false (PVar "script") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (DoLet false false (PTuple (PVar "sh") (PVar "_cmd")) (EIf (EApp (EVar "fileExists") (EVar "script")) (EApp (EApp (EApp (EVar "gateInvocation") (EVar "env")) (EVar "g")) (EVar "script")) (ETuple (ELit (LString "sh")) (EListLit)))) (DoLet false false (PVar "orc") (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "g") "oracles")) (ELit (LString "-")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "g") "oracles")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "sh"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "script"))) (ELit (LString "\ttimeout="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "timeoutFor") (EFieldAccess (EVar "env") "timeoutOverride")) (EFieldAccess (EVar "g") "cost"))))) (ELit (LString "s\toracles="))) (EApp (EVar "$core.display") (EVar "orc"))) (ELit (LString "\n"))))))
(DData Private "RunArgs" () ((variant "RunArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "selectors" (TyApp (TyCon "List") (TyCon "String"))) (field "dryRun" (TyCon "Bool")) (field "json" (TyCon "Bool")) (field "report" (TyApp (TyCon "Option") (TyCon "String"))) (field "timeoutSecs" (TyCon "Int")) (field "jobs" (TyCon "Int")) (field "noStaleCheck" (TyCon "Bool"))))) ())
(DTypeSig false "runArgSpec" (TyCon "ArgSpec"))
(DFunDef false "runArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate run"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--dry-run")))) (ELit (LString "print what would run, without running it"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the machine-readable timing report"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--no-stale-check")))) (ELit (LString "skip the stale-oracle refusal"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--report")))) (ELit (LString "PATH"))) (ELit (LString "write the timing report here"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--timeout")))) (ELit (LString "N"))) (ELit (LString "per-gate timeout, in seconds"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--jobs")))) (ELit (LString "N"))) (ELit (LString "worker count (reported only; gates run sequentially)")))))))
(DTypeSig false "runMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "runMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate run: --registry needs a path"))) (ETuple (ELit (LString "--report")) (ELit (LString "medaka gate run: --report needs a path"))) (ETuple (ELit (LString "--timeout")) (ELit (LString "medaka gate run: --timeout needs a number of seconds"))) (ETuple (ELit (LString "--jobs")) (ELit (LString "medaka gate run: --jobs needs a number")))))
(DTypeSig false "runTimeout" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "runTimeout" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--timeout"))) (EVar "a")) (arm (PCon "None") () (EApp (EVar "Ok") (ELit (LInt 0)))) (arm (PCon "Some" (PVar "v")) () (EMatch (EApp (EVar "parseDecChecked") (EVar "v")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: --timeout needs a whole number of seconds, got '")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "'"))))) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EVar "n")))))))
(DTypeSig false "runJobs" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "runJobs" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--jobs"))) (EVar "a")) (arm (PCon "None") () (EApp (EVar "Ok") (ELit (LInt 1)))) (arm (PCon "Some" (PVar "v")) () (EMatch (EApp (EVar "parseDecChecked") (EVar "v")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: --jobs needs a whole number, got '")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "'"))))) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EVar "n")))))))
(DTypeSig false "parseRunArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunArgs"))))
(DFunDef false "parseRunArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "runArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "runArgSpec")) (EVar "runMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runTimeout") (EVar "a"))) (ELam ((PVar "timeoutSecs")) (EApp (EApp (EVar "map") (ELam ((PVar "jobs")) (ERecordCreate "RunArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "selectors" (EFieldAccess (EVar "a") "positionals")) (fa "dryRun" (EApp (EApp (EVar "flag") (ELit (LString "--dry-run"))) (EVar "a"))) (fa "json" (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (fa "report" (EApp (EApp (EVar "flagValue") (ELit (LString "--report"))) (EVar "a"))) (fa "timeoutSecs" (EVar "timeoutSecs")) (fa "jobs" (EVar "jobs")) (fa "noStaleCheck" (EApp (EApp (EVar "flag") (ELit (LString "--no-stale-check"))) (EVar "a"))))))) (EApp (EVar "runJobs") (EVar "a"))))))))
(DTypeSig false "selectFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Selector")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Gate"))))))))
(DFunDef false "selectFor" ((PVar "path") (PVar "tokens") (PVar "sels") (PVar "src")) (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EApp (EVar "selectGates") (EVar "sels")) (EVar "gates")) (arm (PList) () (EIf (EApp (EVar "isEmpty") (EVar "tokens")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " contains no gates")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: no gates match: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString "")))))) (arm (PVar "sel") () (EApp (EVar "Ok") (EVar "sel")))))))
(DTypeSig false "runEnvFor" (TyFun (TyCon "RunArgs") (TyEffect ("IO") None (TyCon "RunEnv"))))
(DFunDef false "runEnvFor" ((PVar "a")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoExpr (ERecordCreate "RunEnv" ((fa "root" (EVar "root")) (fa "medaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka"))))) (fa "emitter" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka_emitter"))))) (fa "scratchRoot" (EApp (EVar "scratchRootOf") (ELit LUnit))) (fa "timeoutOverride" (EFieldAccess (EVar "a") "timeoutSecs")))))))
(DTypeSig false "writeReport" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "writeReport" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "writeReport" ((PCon "Some" (PVar "p")) (PVar "body")) (EMatch (EApp (EApp (EVar "writeWhole") (EVar "p")) (EVar "body")) (arm (PCon "Err" (PVar "m")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: could not write --report ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "p")) (EVar "m")))) (ELit (LString ""))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EVar "True"))))
(DTypeSig false "summaryLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "String"))))
(DFunDef false "summaryLine" ((PVar "jobs") (PVar "rs")) (EBlock (DoLet false false (PVar "bad") (EApp (EVar "listLen") (EApp (EVar "failing") (EVar "rs")))) (DoLet false false (PVar "ok") (EBinOp "-" (EApp (EVar "listLen") (EVar "rs")) (EVar "bad"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n=== gate run: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ok")))) (ELit (LString " ok, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "bad")))) (ELit (LString " failing ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "rs"))))) (ELit (LString " gates, --jobs "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "jobs")))) (ELit (LString " requested, run SEQUENTIALLY) ===\n"))))))
(DTypeSig false "finishRun" (TyFun (TyCon "RunArgs") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "finishRun" ((PVar "a") (PVar "rs")) (EBlock (DoLet false false (PVar "wrote") (EApp (EApp (EVar "writeReport") (EFieldAccess (EVar "a") "report")) (EBinOp "++" (EApp (EApp (EVar "runReportJson") (EFieldAccess (EVar "a") "jobs")) (EVar "rs")) (ELit (LString "\n"))))) (DoLet false false (PVar "bad") (EApp (EVar "failing") (EVar "rs"))) (DoExpr (EIf (EFieldAccess (EVar "a") "json") (EApp (EVar "putStr") (EBinOp "++" (EApp (EApp (EVar "runReportJson") (EFieldAccess (EVar "a") "jobs")) (EVar "rs")) (ELit (LString "\n")))) (EBlock (DoExpr (EApp (EVar "putStr") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "failureDetail")) (EVar "bad"))))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EVar "summaryLine") (EFieldAccess (EVar "a") "jobs")) (EVar "rs")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "bad"))) (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (ELit (LString "FAILING: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "name"))) (EVar "bad"))))) (ELit (LString "\n")))) (ELit LUnit)))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "bad")) (EVar "wrote")) (EApp (EVar "exit") (ELit (LInt 0))) (EApp (EVar "exit") (ELit (LInt 1)))))))
(DTypeSig false "runSelected" (TyFun (TyCon "RunArgs") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runSelected" ((PVar "a") (PVar "gs")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "runEnvFor") (EVar "a"))) (DoExpr (EIf (EFieldAccess (EVar "a") "dryRun") (EApp (EVar "putStr") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EApp (EVar "dryLine") (EVar "env"))) (EVar "gs")))) (EMatch (EApp (EApp (EApp (EVar "staleRefusal") (EFieldAccess (EVar "a") "noStaleCheck")) (EFieldAccess (EVar "env") "root")) (EVar "gs")) (arm (PCon "Some" (PVar "banner")) () (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "banner"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1)))))) (arm (PCon "None") () (EApp (EApp (EVar "finishRun") (EVar "a")) (EApp (EApp (EApp (EVar "runGatesLoop") (EVar "env")) (EVar "gs")) (EListLit)))))))))
(DTypeSig true "runRunCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runRunCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "selectionOf") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PTuple (PVar "a") (PVar "gs"))) () (EApp (EApp (EVar "runSelected") (EVar "a")) (EVar "gs")))))
(DTypeSig false "selectionOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "RunArgs") (TyApp (TyCon "List") (TyCon "Gate")))))))
(DFunDef false "selectionOf" ((PVar "argv")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseRunArgs") (EVar "argv"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "run"))) (EApp (EVar "parseSelectors") (EFieldAccess (EVar "a") "selectors")))) (ELam ((PVar "sels")) (ELet false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "run"))) (EVar "path"))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "selectFor") (EVar "path")) (EFieldAccess (EVar "a") "selectors")) (EVar "sels")) (EVar "src"))) (ELam ((PVar "gs")) (EApp (EVar "Ok") (ETuple (EVar "a") (EVar "gs")))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "missingValueOverride" false) (mem "parseSelectors" false) (mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false))))
(DUse false (UseGroup ("tools" "gate_oracles") ((mem "staleRefusal" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "render" false) (mem "parse" false "parseJson") (mem "get" false "jsonGet") (mem "asInt" false "jsonAsInt"))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeWhole" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("temp") ((mem "createDirIn" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "Selector" false) (mem "parseRegistry" false) (mem "selectGates" false) (mem "joinSpace" false))))
(DUse false (UseGroup ("tools" "gate_pack") ((mem "timeoutFor" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinWith" false) (mem "listLen" false) (mem "parseDecChecked" false) (mem "filterList" false) (mem "reverseL" false) (mem "splitNl" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "strContains") (mem "trimAscii" false))))
(DData Private "GateResult" () ((variant "GateResult" (ConNamed (field "name" (TyCon "String")) (field "script" (TyCon "String")) (field "shell" (TyCon "String")) (field "exitCode" (TyCon "Int")) (field "timedOut" (TyCon "Bool")) (field "spawnError" (TyCon "String")) (field "seconds" (TyCon "Float")) (field "out" (TyCon "String")) (field "err" (TyCon "String")) (field "vacuous" (TyCon "Bool"))))) ())
(DData Private "RunEnv" () ((variant "RunEnv" (ConNamed (field "root" (TyCon "String")) (field "medaka" (TyCon "String")) (field "emitter" (TyCon "String")) (field "scratchRoot" (TyCon "String")) (field "timeoutOverride" (TyCon "Int"))))) ())
(DTypeSig false "scratchRootOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "scratchRootOf" (PWild) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "t") (ELit (LString ""))) (EBinOp "/=" (EApp (EVar "stripSlash") (EVar "t")) (ELit (LString "/tmp")))) (EVar "t") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (ELit (LString "/var/tmp/medaka-scratch")))))))
(DTypeSig false "stripSlash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripSlash" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "/")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "makeGateScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeGateScratch" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EVar "root")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "createDirIn") (EVar "root"))))))))
(DTypeSig false "cleanupScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "cleanupScratch" ((PVar "dir")) (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the gate's scratch tree after the run; a leftover temp tree is harmless"))) (EApp (EApp (EVar "runCommand") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (EVar "dir")))))
(DTypeSig false "shellFor" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "shellFor" ((PVar "script")) (EMatch (EApp (EVar "readFile") (EVar "script")) (arm (PCon "Err" PWild) () (ELit (LString "sh"))) (arm (PCon "Ok" (PVar "src")) () (EIf (EApp (EApp (EVar "strContains") (ELit (LString "bash"))) (EApp (EVar "firstLineOf") (EVar "src"))) (ELit (LString "bash")) (ELit (LString "sh"))))))
(DTypeSig false "firstLineOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLineOf" ((PVar "s")) (EMatch (EApp (EVar "splitNl") (EVar "s")) (arm (PList) () (ELit (LString ""))) (arm (PCons (PVar "l") PWild) () (EVar "l"))))
(DTypeSig false "gateArgs" (TyFun (TyCon "RunEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gateArgs" ((PVar "env") (PVar "scratch") (PVar "secs") (PVar "cmd")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "root"))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "medaka"))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_EMITTER=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "emitter"))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "TMPDIR=")) (EApp (EVar "$core.display") (EVar "scratch"))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_SCRATCH=")) (EApp (EVar "$core.display") (EVar "scratch"))) (ELit (LString ""))) (EBinOp "::" (ELit (LString "JOBS=1")) (EBinOp "::" (ELit (LString "timeout")) (EBinOp "::" (ELit (LString "-k")) (EBinOp "::" (ELit (LString "5s")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "secs")))) (ELit (LString "s"))) (EVar "cmd"))))))))))))
(DTypeSig false "gateInvocation" (TyFun (TyCon "RunEnv") (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "gateInvocation" ((PVar "env") (PVar "g") (PVar "script")) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (ETuple (ELit (LString "medaka test --native")) (EListLit (EFieldAccess (EVar "env") "medaka") (ELit (LString "test")) (ELit (LString "--native")) (ELit (LString "--json")) (EVar "script"))) (EBlock (DoLet false false (PVar "sh") (EApp (EVar "shellFor") (EVar "script"))) (DoExpr (ETuple (EVar "sh") (EListLit (EVar "sh") (EVar "script")))))))
(DTypeSig false "spawnFailure" (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyCon "GateResult"))))))
(DFunDef false "spawnFailure" ((PVar "g") (PVar "script") (PVar "msg") (PVar "dt")) (ERecordCreate "GateResult" ((fa "name" (EFieldAccess (EVar "g") "name")) (fa "script" (EVar "script")) (fa "shell" (ELit (LString "sh"))) (fa "exitCode" (ELit (LInt 127))) (fa "timedOut" (EVar "False")) (fa "spawnError" (EVar "msg")) (fa "seconds" (EVar "dt")) (fa "out" (ELit (LString ""))) (fa "err" (ELit (LString ""))) (fa "vacuous" (EVar "False")))))
(DTypeSig false "nativeSummaryCounts" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "nativeSummaryCounts" ((PVar "out")) (EMatch (EApp (EVar "parseJson") (EApp (EVar "trimAscii") (EVar "out"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "j")) () (EApp (EVar "summaryPassFail") (EVar "j")))))
(DTypeSig false "summaryPassFail" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "summaryPassFail" ((PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "jsonGet") (ELit (LString "summary"))) (EVar "j"))) (ELam ((PVar "summary")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "jsonGet") (ELit (LString "passed"))) (EVar "summary"))) (ELam ((PVar "pj")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "jsonGet") (ELit (LString "failed"))) (EVar "summary"))) (ELam ((PVar "fj")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "jsonAsInt") (EVar "pj"))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "jsonAsInt") (EVar "fj"))) (ELam ((PVar "f")) (EApp (EVar "Some") (ETuple (EVar "p") (EVar "f"))))))))))))))
(DTypeSig false "nativeVacuous" (TyFun (TyCon "Gate") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "nativeVacuous" ((PVar "g") (PVar "code") (PVar "out")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EBinOp "==" (EVar "code") (ELit (LInt 0)))) (EMatch (EApp (EVar "nativeSummaryCounts") (EVar "out")) (arm (PCon "Some" (PTuple (PLit (LInt 0)) (PLit (LInt 0)))) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "spawnTimed" (TyFun (TyCon "RunEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "GateResult"))))))))))))
(DFunDef false "spawnTimed" ((PVar "env") (PVar "scratch") (PVar "secs") (PVar "t0") (PVar "g") (PVar "script") (PVar "sh") (PVar "named") (PVar "cmd")) (EBlock (DoLet false false (PVar "began") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "res") (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EApp (EApp (EApp (EApp (EVar "gateArgs") (EVar "env")) (EVar "scratch")) (EVar "secs")) (EVar "cmd")))) (DoLet false false (PVar "ended") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "dt") (EBinOp "-" (EVar "ended") (EVar "t0"))) (DoExpr (EMatch (EVar "res") (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "spawnFailure") (EVar "g")) (EVar "script")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not spawn ")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "dt"))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "errOut"))) () (ERecordCreate "GateResult" ((fa "name" (EFieldAccess (EVar "g") "name")) (fa "script" (EVar "script")) (fa "shell" (EVar "sh")) (fa "exitCode" (EVar "code")) (fa "timedOut" (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "code") (ELit (LInt 124))) (EBinOp "==" (EVar "code") (ELit (LInt 137)))) (EBinOp ">=" (EBinOp "-" (EVar "ended") (EVar "began")) (EApp (EVar "intToFloat") (EVar "secs"))))) (fa "spawnError" (ELit (LString ""))) (fa "seconds" (EVar "dt")) (fa "out" (EVar "out")) (fa "err" (EVar "errOut")) (fa "vacuous" (EVar "False")))))))))
(DTypeSig false "runPrepare" (TyFun (TyCon "RunEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "GateResult"))))))))))
(DFunDef false "runPrepare" (PWild PWild PWild PWild (PVar "g") PWild) (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "g") "prepare")) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "runPrepare" ((PVar "env") (PVar "scratch") (PVar "secs") (PVar "t0") (PVar "g") (PVar "script")) (EBlock (DoLet false false (PVar "argv") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EFieldAccess (EVar "g") "prepare"))) (DoLet false false (PVar "named") (EBinOp "++" (EBinOp "++" (ELit (LString "prepare `")) (EApp (EVar "$core.display") (EVar "argv"))) (ELit (LString "`")))) (DoLet false false (PVar "cd") (EListLit (ELit (LString "sh")) (ELit (LString "-c")) (ELit (LString "cd \"$1\" && shift && exec \"$@\"")) (ELit (LString "sh")) (EFieldAccess (EVar "env") "root"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "spawnTimed") (EVar "env")) (EVar "scratch")) (EVar "secs")) (EVar "t0")) (EVar "g")) (EVar "script")) (ELit (LString "sh"))) (EVar "named")) (EBinOp "++" (EVar "cd") (EFieldAccess (EVar "g") "prepare")))) (DoLet false false (PVar "note") (EIf (EBinOp "/=" (EFieldAccess (EVar "r") "spawnError") (ELit (LString ""))) (EFieldAccess (EVar "r") "spawnError") (EIf (EFieldAccess (EVar "r") "timedOut") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString " timed out after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "secs")))) (ELit (LString "s"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString " failed (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "exitCode")))) (ELit (LString ")")))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "spawnError") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "r") "exitCode") (ELit (LInt 0)))) (EVar "None") (EApp (EVar "Some") (ERecordUpdate (EVar "r") ((fa "shell" (ELit (LString "prepare"))) (fa "script" (EVar "argv")) (fa "spawnError" (EVar "note")))))))))
(DTypeSig false "runOneGate" (TyFun (TyCon "RunEnv") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyCon "GateResult")))))
(DFunDef false "runOneGate" ((PVar "env") (PVar "g")) (EBlock (DoLet false false (PVar "script") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "script"))) (EApp (EApp (EApp (EApp (EVar "spawnFailure") (EVar "g")) (EVar "script")) (EBinOp "++" (EBinOp "++" (ELit (LString "gate script not found (registry `run` field): ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (ELit (LFloat 0.0))) (EBlock (DoLet false false (PTuple (PVar "sh") (PVar "cmd")) (EApp (EApp (EApp (EVar "gateInvocation") (EVar "env")) (EVar "g")) (EVar "script"))) (DoLet false false (PVar "secs") (EApp (EApp (EVar "timeoutFor") (EFieldAccess (EVar "env") "timeoutOverride")) (EFieldAccess (EVar "g") "cost"))) (DoLet false false (PVar "t0") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "makeGateScratch") (EFieldAccess (EVar "env") "scratchRoot")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "spawnFailure") (EVar "g")) (EVar "script")) (EBinOp "++" (EBinOp "++" (ELit (LString "could not create a scratch dir: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LFloat 0.0)))) (arm (PCon "Ok" (PVar "scratch")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPrepare") (EVar "env")) (EVar "scratch")) (EVar "secs")) (EVar "t0")) (EVar "g")) (EVar "script")) (arm (PCon "Some" (PVar "failed")) () (EBlock (DoExpr (EApp (EVar "cleanupScratch") (EVar "scratch"))) (DoExpr (EVar "failed")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "spawnTimed") (EVar "env")) (EVar "scratch")) (EVar "secs")) (EVar "t0")) (EVar "g")) (EVar "script")) (EVar "sh")) (ELit (LString "the gate"))) (EVar "cmd"))) (DoExpr (EApp (EVar "cleanupScratch") (EVar "scratch"))) (DoExpr (ERecordUpdate (EVar "r") ((fa "vacuous" (EApp (EApp (EApp (EVar "nativeVacuous") (EVar "g")) (EFieldAccess (EVar "r") "exitCode")) (EFieldAccess (EVar "r") "out")))))))))))))))))
(DTypeSig false "gateOk" (TyFun (TyCon "GateResult") (TyCon "Bool")))
(DFunDef false "gateOk" ((PVar "r")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "spawnError") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "r") "exitCode") (ELit (LInt 0)))) (EApp (EVar "not") (EFieldAccess (EVar "r") "vacuous"))))
(DTypeSig false "msOf" (TyFun (TyCon "GateResult") (TyCon "Int")))
(DFunDef false "msOf" ((PVar "r")) (EApp (EVar "floatToInt") (EBinOp "*" (EFieldAccess (EVar "r") "seconds") (ELit (LFloat 1000.0)))))
(DTypeSig false "resultLine" (TyFun (TyCon "GateResult") (TyCon "String")))
(DFunDef false "resultLine" ((PVar "r")) (EIf (EBinOp "/=" (EFieldAccess (EVar "r") "spawnError") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ERROR ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString "  ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "spawnError"))) (ELit (LString ")\n"))) (EIf (EFieldAccess (EVar "r") "timedOut") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TIMEOUT ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString "  (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "exitCode")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "msOf") (EVar "r"))))) (ELit (LString "ms)\n"))) (EIf (EFieldAccess (EVar "r") "vacuous") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FAIL  ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString "  (vacuous: no doctests/props/`test \"…\"` ran, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "msOf") (EVar "r"))))) (ELit (LString "ms)\n"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "exitCode") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PASS  ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString "  ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "msOf") (EVar "r"))))) (ELit (LString "ms)\n"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FAIL  ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString "  (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "exitCode")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "msOf") (EVar "r"))))) (ELit (LString "ms)\n"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "runGatesLoop" (TyFun (TyCon "RunEnv") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "GateResult")))))))
(DFunDef false "runGatesLoop" (PWild (PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "runGatesLoop" ((PVar "env") (PCons (PVar "g") (PVar "gs")) (PVar "acc")) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "runOneGate") (EVar "env")) (EVar "g"))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "resultLine") (EVar "r")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "runGatesLoop") (EVar "env")) (EVar "gs")) (EBinOp "::" (EVar "r") (EVar "acc"))))))
(DTypeSig false "afterNewlines" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "afterNewlines" ((PVar "cs") (PVar "i0") (PVar "len") (PVar "want0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "want")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "len") (EIf (EBinOp "<=" (EVar "want") (ELit (LInt 0))) (EVar "i") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "want") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "want")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "want0"))))
(DTypeSig false "tailLines" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "tailLines" ((PVar "n") (PVar "s")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "listLen") (EApp (EVar "splitNl") (EVar "s")))) (DoExpr (EIf (EBinOp "<=" (EVar "k") (EVar "n")) (EVar "s") (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EApp (EApp (EVar "afterNewlines") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "cs"))) (EBinOp "-" (EVar "k") (EVar "n")))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))))))))
(DTypeSig false "failureDetail" (TyFun (TyCon "GateResult") (TyCon "String")))
(DFunDef false "failureDetail" ((PVar "r")) (EBlock (DoLet false false (PVar "hdr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n───── ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString " — "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "shell"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "script"))) (ELit (LString " (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "exitCode")))) (ELit (LString ") ─────\n")))) (DoLet false false (PVar "o") (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EFieldAccess (EVar "r") "out")) (ELit (LString ""))) (ELit (LString "  (stdout: empty)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ── stdout ──\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailLines") (ELit (LInt 200))) (EFieldAccess (EVar "r") "out")))) (ELit (LString "\n"))))) (DoLet false false (PVar "e") (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EFieldAccess (EVar "r") "err")) (ELit (LString ""))) (ELit (LString "  (stderr: empty)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ── stderr ──\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailLines") (ELit (LInt 200))) (EFieldAccess (EVar "r") "err")))) (ELit (LString "\n"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "hdr"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))
(DTypeSig false "failing" (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyApp (TyCon "List") (TyCon "GateResult"))))
(DFunDef false "failing" ((PVar "rs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "gateOk") (EVar "r"))))) (EVar "rs")))
(DTypeSig false "resultJson" (TyFun (TyCon "GateResult") (TyCon "Json")))
(DFunDef false "resultJson" ((PVar "r")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "name"))) (ETuple (ELit (LString "script")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "script"))) (ETuple (ELit (LString "shell")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "shell"))) (ETuple (ELit (LString "exit")) (EApp (EVar "JInt") (EFieldAccess (EVar "r") "exitCode"))) (ETuple (ELit (LString "timedOut")) (EApp (EVar "JBool") (EFieldAccess (EVar "r") "timedOut"))) (ETuple (ELit (LString "ms")) (EApp (EVar "JInt") (EApp (EVar "msOf") (EVar "r")))) (ETuple (ELit (LString "seconds")) (EApp (EVar "JFloat") (EFieldAccess (EVar "r") "seconds"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "gateOk") (EVar "r")))) (ETuple (ELit (LString "vacuous")) (EApp (EVar "JBool") (EFieldAccess (EVar "r") "vacuous"))) (ETuple (ELit (LString "spawnError")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "spawnError"))) (ETuple (ELit (LString "stdout")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "out"))) (ETuple (ELit (LString "stderr")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "err"))))))
(DTypeSig false "runReportJson" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "String"))))
(DFunDef false "runReportJson" ((PVar "jobs") (PVar "rs")) (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jobs")) (EApp (EVar "JInt") (EVar "jobs"))) (ETuple (ELit (LString "parallel")) (EApp (EVar "JBool") (EVar "False"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EVar "listLen") (EVar "rs")) (EApp (EVar "listLen") (EApp (EVar "failing") (EVar "rs")))))) (ETuple (ELit (LString "failing")) (EApp (EVar "JInt") (EApp (EVar "listLen") (EApp (EVar "failing") (EVar "rs"))))) (ETuple (ELit (LString "gates")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "resultJson")) (EVar "rs"))))))))
(DTypeSig false "dryLine" (TyFun (TyCon "RunEnv") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "dryLine" ((PVar "env") (PVar "g")) (EBlock (DoLet false false (PVar "script") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (DoLet false false (PTuple (PVar "sh") (PVar "_cmd")) (EIf (EApp (EVar "fileExists") (EVar "script")) (EApp (EApp (EApp (EVar "gateInvocation") (EVar "env")) (EVar "g")) (EVar "script")) (ETuple (ELit (LString "sh")) (EListLit)))) (DoLet false false (PVar "orc") (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "g") "oracles")) (ELit (LString "-")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "g") "oracles")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "sh"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "script"))) (ELit (LString "\ttimeout="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "timeoutFor") (EFieldAccess (EVar "env") "timeoutOverride")) (EFieldAccess (EVar "g") "cost"))))) (ELit (LString "s\toracles="))) (EApp (EVar "$core.display") (EVar "orc"))) (ELit (LString "\n"))))))
(DData Private "RunArgs" () ((variant "RunArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "selectors" (TyApp (TyCon "List") (TyCon "String"))) (field "dryRun" (TyCon "Bool")) (field "json" (TyCon "Bool")) (field "report" (TyApp (TyCon "Option") (TyCon "String"))) (field "timeoutSecs" (TyCon "Int")) (field "jobs" (TyCon "Int")) (field "noStaleCheck" (TyCon "Bool"))))) ())
(DTypeSig false "runArgSpec" (TyCon "ArgSpec"))
(DFunDef false "runArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate run"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--dry-run")))) (ELit (LString "print what would run, without running it"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the machine-readable timing report"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--no-stale-check")))) (ELit (LString "skip the stale-oracle refusal"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--report")))) (ELit (LString "PATH"))) (ELit (LString "write the timing report here"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--timeout")))) (ELit (LString "N"))) (ELit (LString "per-gate timeout, in seconds"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--jobs")))) (ELit (LString "N"))) (ELit (LString "worker count (reported only; gates run sequentially)")))))))
(DTypeSig false "runMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "runMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate run: --registry needs a path"))) (ETuple (ELit (LString "--report")) (ELit (LString "medaka gate run: --report needs a path"))) (ETuple (ELit (LString "--timeout")) (ELit (LString "medaka gate run: --timeout needs a number of seconds"))) (ETuple (ELit (LString "--jobs")) (ELit (LString "medaka gate run: --jobs needs a number")))))
(DTypeSig false "runTimeout" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "runTimeout" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--timeout"))) (EVar "a")) (arm (PCon "None") () (EApp (EVar "Ok") (ELit (LInt 0)))) (arm (PCon "Some" (PVar "v")) () (EMatch (EApp (EVar "parseDecChecked") (EVar "v")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: --timeout needs a whole number of seconds, got '")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "'"))))) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EVar "n")))))))
(DTypeSig false "runJobs" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "runJobs" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--jobs"))) (EVar "a")) (arm (PCon "None") () (EApp (EVar "Ok") (ELit (LInt 1)))) (arm (PCon "Some" (PVar "v")) () (EMatch (EApp (EVar "parseDecChecked") (EVar "v")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: --jobs needs a whole number, got '")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "'"))))) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EVar "n")))))))
(DTypeSig false "parseRunArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunArgs"))))
(DFunDef false "parseRunArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "runArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "runArgSpec")) (EVar "runMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runTimeout") (EVar "a"))) (ELam ((PVar "timeoutSecs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "jobs")) (ERecordCreate "RunArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "selectors" (EFieldAccess (EVar "a") "positionals")) (fa "dryRun" (EApp (EApp (EVar "flag") (ELit (LString "--dry-run"))) (EVar "a"))) (fa "json" (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (fa "report" (EApp (EApp (EVar "flagValue") (ELit (LString "--report"))) (EVar "a"))) (fa "timeoutSecs" (EVar "timeoutSecs")) (fa "jobs" (EVar "jobs")) (fa "noStaleCheck" (EApp (EApp (EVar "flag") (ELit (LString "--no-stale-check"))) (EVar "a"))))))) (EApp (EVar "runJobs") (EVar "a"))))))))
(DTypeSig false "selectFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Selector")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Gate"))))))))
(DFunDef false "selectFor" ((PVar "path") (PVar "tokens") (PVar "sels") (PVar "src")) (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EApp (EVar "selectGates") (EVar "sels")) (EVar "gates")) (arm (PList) () (EIf (EApp (EMethodRef "isEmpty") (EVar "tokens")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " contains no gates")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: no gates match: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString "")))))) (arm (PVar "sel") () (EApp (EVar "Ok") (EVar "sel")))))))
(DTypeSig false "runEnvFor" (TyFun (TyCon "RunArgs") (TyEffect ("IO") None (TyCon "RunEnv"))))
(DFunDef false "runEnvFor" ((PVar "a")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoExpr (ERecordCreate "RunEnv" ((fa "root" (EVar "root")) (fa "medaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka"))))) (fa "emitter" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka_emitter"))))) (fa "scratchRoot" (EApp (EVar "scratchRootOf") (ELit LUnit))) (fa "timeoutOverride" (EFieldAccess (EVar "a") "timeoutSecs")))))))
(DTypeSig false "writeReport" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "writeReport" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "writeReport" ((PCon "Some" (PVar "p")) (PVar "body")) (EMatch (EApp (EApp (EVar "writeWhole") (EVar "p")) (EVar "body")) (arm (PCon "Err" (PVar "m")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: could not write --report ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "p")) (EVar "m")))) (ELit (LString ""))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EVar "True"))))
(DTypeSig false "summaryLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "String"))))
(DFunDef false "summaryLine" ((PVar "jobs") (PVar "rs")) (EBlock (DoLet false false (PVar "bad") (EApp (EVar "listLen") (EApp (EVar "failing") (EVar "rs")))) (DoLet false false (PVar "ok") (EBinOp "-" (EApp (EVar "listLen") (EVar "rs")) (EVar "bad"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n=== gate run: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ok")))) (ELit (LString " ok, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "bad")))) (ELit (LString " failing ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "rs"))))) (ELit (LString " gates, --jobs "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "jobs")))) (ELit (LString " requested, run SEQUENTIALLY) ===\n"))))))
(DTypeSig false "finishRun" (TyFun (TyCon "RunArgs") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "finishRun" ((PVar "a") (PVar "rs")) (EBlock (DoLet false false (PVar "wrote") (EApp (EApp (EVar "writeReport") (EFieldAccess (EVar "a") "report")) (EBinOp "++" (EApp (EApp (EVar "runReportJson") (EFieldAccess (EVar "a") "jobs")) (EVar "rs")) (ELit (LString "\n"))))) (DoLet false false (PVar "bad") (EApp (EVar "failing") (EVar "rs"))) (DoExpr (EIf (EFieldAccess (EVar "a") "json") (EApp (EVar "putStr") (EBinOp "++" (EApp (EApp (EVar "runReportJson") (EFieldAccess (EVar "a") "jobs")) (EVar "rs")) (ELit (LString "\n")))) (EBlock (DoExpr (EApp (EVar "putStr") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "failureDetail")) (EVar "bad"))))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EVar "summaryLine") (EFieldAccess (EVar "a") "jobs")) (EVar "rs")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "bad"))) (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (ELit (LString "FAILING: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "name"))) (EVar "bad"))))) (ELit (LString "\n")))) (ELit LUnit)))))) (DoExpr (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "bad")) (EVar "wrote")) (EApp (EVar "exit") (ELit (LInt 0))) (EApp (EVar "exit") (ELit (LInt 1)))))))
(DTypeSig false "runSelected" (TyFun (TyCon "RunArgs") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runSelected" ((PVar "a") (PVar "gs")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "runEnvFor") (EVar "a"))) (DoExpr (EIf (EFieldAccess (EVar "a") "dryRun") (EApp (EVar "putStr") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EApp (EVar "dryLine") (EVar "env"))) (EVar "gs")))) (EMatch (EApp (EApp (EApp (EVar "staleRefusal") (EFieldAccess (EVar "a") "noStaleCheck")) (EFieldAccess (EVar "env") "root")) (EVar "gs")) (arm (PCon "Some" (PVar "banner")) () (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "banner"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1)))))) (arm (PCon "None") () (EApp (EApp (EVar "finishRun") (EVar "a")) (EApp (EApp (EApp (EVar "runGatesLoop") (EVar "env")) (EVar "gs")) (EListLit)))))))))
(DTypeSig true "runRunCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runRunCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "selectionOf") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PTuple (PVar "a") (PVar "gs"))) () (EApp (EApp (EVar "runSelected") (EVar "a")) (EVar "gs")))))
(DTypeSig false "selectionOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "RunArgs") (TyApp (TyCon "List") (TyCon "Gate")))))))
(DFunDef false "selectionOf" ((PVar "argv")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseRunArgs") (EVar "argv"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "run"))) (EApp (EVar "parseSelectors") (EFieldAccess (EVar "a") "selectors")))) (ELam ((PVar "sels")) (ELet false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "run"))) (EVar "path"))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "selectFor") (EVar "path")) (EFieldAccess (EVar "a") "selectors")) (EVar "sels")) (EVar "src"))) (ELam ((PVar "gs")) (EApp (EVar "Ok") (ETuple (EVar "a") (EVar "gs")))))))))))))
