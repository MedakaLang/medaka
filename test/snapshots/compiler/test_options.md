# META
source_lines=343
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_options.mdk — what a caller asks one `medaka test` run to
-- do: the verb's flags and help text, the engine names, and the values they
-- parse into (`TestOptions`, `Report`).
--
-- The verb itself, which reads argv into these, is `tools/test_verb.mdk`.

import tools.doctest.{Engine(..), engineName}
import driver.install_root.{installedRoot, libraryFiles, rootFault}
import driver.native_abi.{nativeRootFault}
import tools.probe_backend.{ProbeBackend(..), probeBackendOf, probeBackendReady}
import tools.probe_transcript.{PolicySource(..), testPolicyRef}
import tools.run_policy.{absoluteIn, machineRemarks, readPolicy, testRemarks}
import tools.run_cache.{machinePlaces}
import support.util.{filterList, joinWith}
import support.path.{hostTextAt}
import args.{
  ArgSpec, Args, spec, switch, value, internal, flag, flagValue, flagValues,
  withStrictDash
}
import string.{trimAscii, split}
import list.{findMap, unique}
import int as Int

-- Which rows of the human report print: every row, or (`--quiet`) every row but
-- a plain pass.  The three report printers (doctests, properties, `test "…"`
-- decls) take it; nothing else in the report depends on it.
public export data Report = EveryRow | OmitPlainPasses deriving (Eq, Debug)

-- Which phases run after the doctests: a report that carries no `test` decls
-- asks for the properties alone, and then no `test` body is evaluated.
public export data PhaseScope = PropsAndTests | PropsOnly deriving (Eq)

-- What the caller asked one run of a file to do: the engines to run it under,
-- the cases each property draws, the substring `--filter` keeps names by, and
-- the phases to run.
public export data TestOptions = TestOptions {
  engines : List Engine,
  cases : Int,
  filter : Option String,
  phases : PhaseScope,
}

export
testHelpText : String
testHelpText = stringConcat [
  "medaka test — Run doctests + property tests\n", "\n", "Usage:\n",
  "  medaka test [--native | --engines eval,native,wasm,vm] [--json | --quiet]\n",
  "              [--filter <substring>] [--seed <n>] [--cases <n>]\n",
  "              [--timeout <seconds>] [--policy <file>] [file.mdk | dir]\n",
  "\n",
  "  --native            run doctests, properties and `test \"…\"` decls through a\n",
  "                      compiled native binary (the default; shorthand\n",
  "                      for --engines native)\n",
  "  --engines e1,e2,...  run the listed engine set (known: eval, native,\n",
  "                      wasm, vm); all selected engines must pass. `eval`\n",
  "                      walks the tree and `vm` executes bytecode. `wasm` builds for\n",
  "                      wasmgc/node and runs it under node; property tests\n",
  "                      follow this selection\n",
  "  --json               emit a {\"file\":...,\"engine\":...,\"doctests\":...,\n",
  "                      \"properties\":...,\"tests\":...,\"summary\":...} JSON\n",
  "                      object instead of human text (single file.mdk target\n",
  "                      only; agrees with the human report's pass/fail counts\n",
  "                      on all three phases)\n",
  "  --quiet              print only what is not a plain pass: a passing doctest,\n",
  "                      property or `test \"…\"` prints no line, and neither does\n",
  "                      the `running doctests in <file>` header or a test's\n",
  "                      `running` line. A failure keeps its verdict line, its\n",
  "                      detail and its seed; summary\n",
  "                      lines, refusals and the exit code do not change, on\n",
  "                      every engine. Cannot be combined with --json\n",
  "  --filter <substring> restrict to doctests/`test \"…\"`/`prop \"…\"` whose\n",
  "                      name (or, for a doctest, input expression) contains\n",
  "                      <substring>\n",
  "  --seed <n>           seed the property-test RNG (printed on every prop\n",
  "                      failure so the counterexample is replayable); never\n",
  "                      affects a program under test's own random draws\n",
  "  --cases <n>           run each property with <n> generated cases\n",
  "                      instead of the default 100\n",
  "  --timeout <seconds>  stop a test, a doctest or a property that runs longer,\n",
  "                      report it as timed out, and go on with the next one;\n",
  "                      without it nothing is stopped. Building the file is not\n",
  "                      counted\n",
  "  --policy <file>      hold the run to the policy in <file>, the file\n",
  "                      `medaka run --policy` reads. Needs `--engines vm`: only\n",
  "                      the VM starts a program under a policy. Without one, a\n",
  "                      test that starts a subprocess is refused on the VM;\n",
  "                      under a policy that grants `Exec` it runs. The report\n",
  "                      is written to standard output and each test is marked\n",
  "                      on standard error, and the cases of a property are\n",
  "                      drawn at random, so `Stdout`, `Stderr` and `Rand` are\n",
  "                      granted besides what the file grants. The runtime's\n",
  "                      checks hold a test; the kernel does not, so a program\n",
  "                      a test starts is held by nothing\n", "\n",
  "  --eval-worker         internal evaluator worker, invoked by the test runner\n",
  "\n",
  "Random draws in the program under test use one seed per run: MEDAKA_SEED\n",
  "when set, else OS entropy. A run whose tests failed prints `seed: N (rerun with\n",
  "MEDAKA_SEED=N)` after the summary; a failing --json run adds a top-level\n",
  "`seed` member instead and keeps stderr empty. An abort under the eval\n",
  "engine (a runtime error, a stack overflow, running out of memory) ends the\n",
  "run with no summary: a single-file run prints the seed line on stderr after\n",
  "the error, a directory or project run prints it once on stdout, and under\n",
  "--json the run --json error envelope goes to stderr with a top-level `seed`\n",
  "(nothing on stdout).\n", "\n",
  "A `[target] profile` of the project's medaka.toml judges what `main` performs,\n",
  "as in `medaka check`. No test, doctest or property is held to it, so one that\n",
  "passes may use what the target does not serve: the run says so on stderr\n",
  "(not under --quiet or --json). --engines wasm refuses a test that reaches\n",
  "something wasmgc/node does not serve, whatever the profile.\n", "\n",
  "--native and --engines are mutually exclusive. With neither, the default\n",
  "is the native backend alone.\n", "\n",
  "--engines wasm needs MEDAKA_WASM_EMITTER set to a wasm emitter (build one\n",
  "with `sh test/wasm/build_wasm_oracle.sh`), wasm-tools and node on PATH, and\n",
  "<root>/test/wasm/run.js, where <root> is MEDAKA_ROOT, else the directory of\n",
  "the medaka binary. A missing piece is reported once per file, before\n",
  "anything is built, and that file fails.\n", "\n",
  "With no target, tests the project containing the current directory: the\n",
  "nearest directory at or above it with a medaka.toml, walked like a dir\n",
  "target. Outside any project, pass a file.mdk or dir target.\n"
]

-- Any `--`-prefixed token must be one of the known `medaka test` flags.
-- Dropping an unrecognized `--`-shaped token would let `--engines=native` (the
-- `=`-form, which nothing parses as `--engines`) vanish, so the run would fall
-- back to the default engine and exit 0 with no diagnostic.  The spec below
-- rejects it instead.
-- Declaration order is the roster order.
--
-- `--seed`/`--cases` are `value`, not `intValue`, and `--engines` is `value`,
-- not `oneOf`: their rejection sentences are `parseTestIntFlag`'s and
-- `parseEngineNames`'s own hand-written ones, kept verbatim here (converging
-- them onto `args.mdk`'s `invalidValueMessage` is a separate decision).
-- `withStrictDash`: an undeclared `-x` would otherwise fall through as a target
-- path; it is rejected as an unknown flag, like `--x`.
export
testArgSpec : ArgSpec
testArgSpec =
  withStrictDash
    (spec "test" [
      switch ["--native"] "shorthand for --engines native",
      switch ["--json"] "emit the structured-diagnostics envelope",
      switch ["--quiet"] "print failures and summaries only",
      value
        ["--engines"]
        "eval,native,wasm,vm"
        "engines to run each example under",
      value ["--filter"] "SUBSTRING" "run only matching examples",
      value ["--seed"] "N" "seed the property RNG",
      value ["--cases"] "N" "property cases per test",
      value ["--timeout"] "SECONDS" "the longest one test may run",
      value ["--policy"] "FILE" "policy the vm engine's run is held to",
      internal
        (switch
          ["--eval-worker"]
          "INTERNAL: run the isolated interpreter worker"),
    ])

-- `--cases <n>`/`--seed <n>` must parse as integers — same "named + located"
-- rejection style as an unknown engine name (`parseEngineNames`), not a
-- silent fall-through to the default.
export
parseTestIntFlag : String -> Args -> Result String (Option Int)
parseTestIntFlag nm a = match flagValue nm a
  None => Ok None
  Some s => match Int.parse s
    Some n => Ok (Some n)
    None => Err "\{nm} requires an integer value, got `\{s}`"

-- `--cases 0`/`--cases -3` parse as integers but `findFailurePlanned`'s `run >
-- maxTests` guard makes any `n <= 0` an instant vacuous pass (0 draws,
-- exit 0) — reject non-positive `--cases` the same "named + located" way
-- as an unparseable one, instead of silently degrading to a vacuous green.
export
parseTestCasesFlag : Args -> Result String (Option Int)
parseTestCasesFlag a = match parseTestIntFlag "--cases" a
  Err msg => Err msg
  Ok None => Ok None
  Ok (Some n) =>
    if n <= 0 then
      Err "--cases requires a positive integer, got \{intToString n}"
    else
      Ok (Some n)

-- `--timeout <seconds>`, a whole number of them from 1 up.
export
parseTestTimeoutFlag : Args -> Result String (Option Int)
parseTestTimeoutFlag a = match parseTestIntFlag "--timeout" a
  Ok (Some n) if n <= 0 =>
    Err "--timeout requires a positive number of seconds, got \{intToString n}"
  other => other

-- `--engines <list>` and `--native` are MUTUALLY EXCLUSIVE — not "--engines
-- silently wins". Letting one silently override the other reproduces, in
-- miniature, the exact "flag quietly does something other than what the user
-- asked" failure the whole --native/--engines split exists to remove: a user
-- who typed --native and got only `--engines`'s answer, with no diagnostic,
-- has no way to know --native was ignored. So both together is a hard error
-- naming both flags, not a silent pick, and so is `--engines` given twice,
-- of which the first would otherwise be the run.  With neither given, the default is
-- `[EngNative]`: the engine `medaka build` ships, so a test observes the
-- tail-call and TRMC space laws (docs/spec/EMITTER-SEMANTICS.md §6) and the
-- host externs the interpreter does not bind.
export
parseTestEngines : Args -> Result String (List Engine)
parseTestEngines a = match (flagValues "--engines" a, flag "--native" a)
  (_ :: _ :: _, _) =>
    Err
      "`--engines` is given more than once; give one list, as in `--engines eval,vm`"
  ([_], True) =>
    Err
      "--native and --engines are mutually exclusive; --native is shorthand for --engines native"
  ([spec], False) => parseEngineList spec
  ([], _) => Ok [EngNative]

-- `--policy <file>` holds the run to a policy, as `medaka run --policy` does.
-- Only the VM starts a program under one: a native or wasm probe is a built
-- program that nothing holds, and the tree evaluator starts no subprocess.  So
-- the flag is refused unless `vm` is the only engine, where letting it apply
-- to some engines would report tests as held that were not.  The file is read
-- here, so a policy that cannot be read fails a run that builds no probe too, and it is
-- read once: the processes the run spawns are given its text, [held] being what this one
-- was given.
export
adoptTestPolicy : Option PolicySource ->
  Args ->
  List Engine ->
  <IO> Result String Unit
adoptTestPolicy (held@(Some _)) _ _ =
  testPolicyRef := held
  Ok ()
adoptTestPolicy None a engines = match flagValues "--policy" a
  [] => Ok ()
  _ :: _ :: _ => Err "`--policy` is given more than once; give one policy file"
  [path] =>
    if not (onlyVm engines) then
      Err
        "--policy holds a run on the vm engine only, and this run's engines are \{joinWith ", " (map engineName engines)}; pass `--engines vm` with it"
    else match readFile path
      Err reason =>
        Err "cannot read the policy \{path}: \{hostTextAt path reason}"
      Ok text => match readPolicy path text
        Err reason => Err "the policy \{reason}"
        Ok _ if arrayLength (stringToUtf8Bytes text) > policyByteLimit =>
          Err
            "the policy \{path} is longer than \{policyByteLimit} bytes, the most `medaka test` can hand to the runs it starts"
        Ok policy =>
          let absolute = match currentDir ()
            Ok cwd => absoluteIn cwd
            Err _ => identity
          each
            (remark => ePutStrLn "warning: \{path}: \{remark}")
            (testRemarks absolute policy
              ++ machineRemarks absolute (machinePlaces ()) policy)
          testPolicyRef := Some PolicySource { psFile = path, psText = text }
          Ok ()

-- Linux takes no program argument of 128 KiB or more, and the text is passed as one.
policyByteLimit : Int
policyByteLimit = 100000

onlyVm : List Engine -> Bool
onlyVm [EngVm] = True
onlyVm _ = False

-- `--quiet` shortens the human report; `--json` has no human report to
-- shorten, so asking for both is refused rather than one flag winning.
-- What a run asks of each file it tests: a walk hands it to the child process that
-- tests one file as that child's own arguments.
public export data TestRequest = TestRequest {
  rqOptions : TestOptions,
  rqReport : Report,
  rqSeed : Option Int,
}

export
parseTestQuiet : Args -> Result String Report
parseTestQuiet a = match (flag "--quiet" a, flag "--json" a)
  (True, True) =>
    Err
      "--quiet and --json do not combine; --json already prints no per-test lines"
  (True, False) => Ok OmitPlainPasses
  (False, _) => Ok EveryRow

-- Comma list of engine names (`eval`/`native`/`wasm`) — mirrors `medaka snapshot
-- --stages a,b`'s `parseStages`: an unknown name is a hard error naming the
-- known set, not a silent drop.  The list is a set that keeps first-occurrence
-- order: a repeated engine would run, and be counted, twice.
parseEngineList : String -> Result String (List Engine)
parseEngineList spec =
  let names = split "," spec |> map trimAscii |> filterList (/= "") |> unique
  match names
    [] => Err "--engines requires at least one of: eval, native, wasm, vm"
    _ => parseEngineNames names

parseEngineNames : List String -> Result String (List Engine)
parseEngineNames [] = Ok []
parseEngineNames (n :: rest) = match engineOfName n
  None => Err "unknown engine `\{n}` (known: eval, native, wasm, vm)"
  Some e => map (e :: _) (parseEngineNames rest)

engineOfName : String -> Option Engine
engineOfName "eval" = Some EngInterp
engineOfName "native" = Some EngNative
engineOfName "wasm" = Some EngWasm
engineOfName "vm" = Some EngVm
engineOfName _ = None

export
hasInterpEngine : List Engine -> Bool
hasInterpEngine [] = False
hasInterpEngine (EngInterp :: _) = True
hasInterpEngine (_ :: rest) = hasInterpEngine rest

-- Every tool the selected engines need, checked before anything is built: the
-- first missing one, as the sentence that says how to supply it.
export
enginesReady : List Engine -> <IO> Result String Unit
enginesReady [] = Ok ()
enginesReady (engine :: rest) = match probeBackendOf engine
  Some backend => do
    _ <- probeBackendReady backend
    enginesReady rest
  None => enginesReady rest

-- Why no test can run from the install's root under [engines]: what one of them
-- reads is not there.  The root is every file's, so this is asked once.
export
enginesRootFault : List Engine -> <IO> Option String
enginesRootFault engines =
  let root = installedRoot ()
  findMap (engine => engineRootFault engine root) engines

engineRootFault : Engine -> String -> <IO> Option String
engineRootFault engine root =
  let user = "`medaka test --engines \{engineName engine}`"
  match engine
    EngNative => nativeRootFault user root
    EngWasm => rootFault user root (libraryFiles ++ ["test/wasm/run.js"])
    _ => rootFault user root libraryFiles

export
engineNotReady : String -> String -> String
engineNotReady target reason = "error: medaka test \{target}: \{reason}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true) (mem "engineName" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false) (mem "libraryFiles" false) (mem "rootFault" false))))
(DUse false (UseGroup ("driver" "native_abi") ((mem "nativeRootFault" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "probeBackendOf" false) (mem "probeBackendReady" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "PolicySource" true) (mem "testPolicyRef" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "absoluteIn" false) (mem "machineRemarks" false) (mem "readPolicy" false) (mem "testRemarks" false))))
(DUse false (UseGroup ("tools" "run_cache") ((mem "machinePlaces" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "joinWith" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "internal" false) (mem "flag" false) (mem "flagValue" false) (mem "flagValues" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false) (mem "split" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "unique" false))))
(DUse false (UseAlias ("int") "Int"))
(DData Public "Report" () ((variant "EveryRow" (ConPos)) (variant "OmitPlainPasses" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Report")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EveryRow") (PCon "EveryRow")) () (EVar "True")) (arm (PTuple (PCon "OmitPlainPasses") (PCon "OmitPlainPasses")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Report")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EveryRow") () (ELit (LString "EveryRow"))) (arm (PCon "OmitPlainPasses") () (ELit (LString "OmitPlainPasses")))))))
(DData Public "PhaseScope" () ((variant "PropsAndTests" (ConPos)) (variant "PropsOnly" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PhaseScope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PropsAndTests") (PCon "PropsAndTests")) () (EVar "True")) (arm (PTuple (PCon "PropsOnly") (PCon "PropsOnly")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "TestOptions" () ((variant "TestOptions" (ConNamed (field "engines" (TyApp (TyCon "List") (TyCon "Engine"))) (field "cases" (TyCon "Int")) (field "filter" (TyApp (TyCon "Option") (TyCon "String"))) (field "phases" (TyCon "PhaseScope"))))) ())
(DTypeSig true "testHelpText" (TyCon "String"))
(DFunDef false "testHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka test — Run doctests + property tests\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka test [--native | --engines eval,native,wasm,vm] [--json | --quiet]\n")) (ELit (LString "              [--filter <substring>] [--seed <n>] [--cases <n>]\n")) (ELit (LString "              [--timeout <seconds>] [--policy <file>] [file.mdk | dir]\n")) (ELit (LString "\n")) (ELit (LString "  --native            run doctests, properties and `test \"…\"` decls through a\n")) (ELit (LString "                      compiled native binary (the default; shorthand\n")) (ELit (LString "                      for --engines native)\n")) (ELit (LString "  --engines e1,e2,...  run the listed engine set (known: eval, native,\n")) (ELit (LString "                      wasm, vm); all selected engines must pass. `eval`\n")) (ELit (LString "                      walks the tree and `vm` executes bytecode. `wasm` builds for\n")) (ELit (LString "                      wasmgc/node and runs it under node; property tests\n")) (ELit (LString "                      follow this selection\n")) (ELit (LString "  --json               emit a {\"file\":...,\"engine\":...,\"doctests\":...,\n")) (ELit (LString "                      \"properties\":...,\"tests\":...,\"summary\":...} JSON\n")) (ELit (LString "                      object instead of human text (single file.mdk target\n")) (ELit (LString "                      only; agrees with the human report's pass/fail counts\n")) (ELit (LString "                      on all three phases)\n")) (ELit (LString "  --quiet              print only what is not a plain pass: a passing doctest,\n")) (ELit (LString "                      property or `test \"…\"` prints no line, and neither does\n")) (ELit (LString "                      the `running doctests in <file>` header or a test's\n")) (ELit (LString "                      `running` line. A failure keeps its verdict line, its\n")) (ELit (LString "                      detail and its seed; summary\n")) (ELit (LString "                      lines, refusals and the exit code do not change, on\n")) (ELit (LString "                      every engine. Cannot be combined with --json\n")) (ELit (LString "  --filter <substring> restrict to doctests/`test \"…\"`/`prop \"…\"` whose\n")) (ELit (LString "                      name (or, for a doctest, input expression) contains\n")) (ELit (LString "                      <substring>\n")) (ELit (LString "  --seed <n>           seed the property-test RNG (printed on every prop\n")) (ELit (LString "                      failure so the counterexample is replayable); never\n")) (ELit (LString "                      affects a program under test's own random draws\n")) (ELit (LString "  --cases <n>           run each property with <n> generated cases\n")) (ELit (LString "                      instead of the default 100\n")) (ELit (LString "  --timeout <seconds>  stop a test, a doctest or a property that runs longer,\n")) (ELit (LString "                      report it as timed out, and go on with the next one;\n")) (ELit (LString "                      without it nothing is stopped. Building the file is not\n")) (ELit (LString "                      counted\n")) (ELit (LString "  --policy <file>      hold the run to the policy in <file>, the file\n")) (ELit (LString "                      `medaka run --policy` reads. Needs `--engines vm`: only\n")) (ELit (LString "                      the VM starts a program under a policy. Without one, a\n")) (ELit (LString "                      test that starts a subprocess is refused on the VM;\n")) (ELit (LString "                      under a policy that grants `Exec` it runs. The report\n")) (ELit (LString "                      is written to standard output and each test is marked\n")) (ELit (LString "                      on standard error, and the cases of a property are\n")) (ELit (LString "                      drawn at random, so `Stdout`, `Stderr` and `Rand` are\n")) (ELit (LString "                      granted besides what the file grants. The runtime's\n")) (ELit (LString "                      checks hold a test; the kernel does not, so a program\n")) (ELit (LString "                      a test starts is held by nothing\n")) (ELit (LString "\n")) (ELit (LString "  --eval-worker         internal evaluator worker, invoked by the test runner\n")) (ELit (LString "\n")) (ELit (LString "Random draws in the program under test use one seed per run: MEDAKA_SEED\n")) (ELit (LString "when set, else OS entropy. A run whose tests failed prints `seed: N (rerun with\n")) (ELit (LString "MEDAKA_SEED=N)` after the summary; a failing --json run adds a top-level\n")) (ELit (LString "`seed` member instead and keeps stderr empty. An abort under the eval\n")) (ELit (LString "engine (a runtime error, a stack overflow, running out of memory) ends the\n")) (ELit (LString "run with no summary: a single-file run prints the seed line on stderr after\n")) (ELit (LString "the error, a directory or project run prints it once on stdout, and under\n")) (ELit (LString "--json the run --json error envelope goes to stderr with a top-level `seed`\n")) (ELit (LString "(nothing on stdout).\n")) (ELit (LString "\n")) (ELit (LString "A `[target] profile` of the project's medaka.toml judges what `main` performs,\n")) (ELit (LString "as in `medaka check`. No test, doctest or property is held to it, so one that\n")) (ELit (LString "passes may use what the target does not serve: the run says so on stderr\n")) (ELit (LString "(not under --quiet or --json). --engines wasm refuses a test that reaches\n")) (ELit (LString "something wasmgc/node does not serve, whatever the profile.\n")) (ELit (LString "\n")) (ELit (LString "--native and --engines are mutually exclusive. With neither, the default\n")) (ELit (LString "is the native backend alone.\n")) (ELit (LString "\n")) (ELit (LString "--engines wasm needs MEDAKA_WASM_EMITTER set to a wasm emitter (build one\n")) (ELit (LString "with `sh test/wasm/build_wasm_oracle.sh`), wasm-tools and node on PATH, and\n")) (ELit (LString "<root>/test/wasm/run.js, where <root> is MEDAKA_ROOT, else the directory of\n")) (ELit (LString "the medaka binary. A missing piece is reported once per file, before\n")) (ELit (LString "anything is built, and that file fails.\n")) (ELit (LString "\n")) (ELit (LString "With no target, tests the project containing the current directory: the\n")) (ELit (LString "nearest directory at or above it with a medaka.toml, walked like a dir\n")) (ELit (LString "target. Outside any project, pass a file.mdk or dir target.\n")))))
(DTypeSig true "testArgSpec" (TyCon "ArgSpec"))
(DFunDef false "testArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "test"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--native")))) (ELit (LString "shorthand for --engines native"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--quiet")))) (ELit (LString "print failures and summaries only"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--engines")))) (ELit (LString "eval,native,wasm,vm"))) (ELit (LString "engines to run each example under"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--filter")))) (ELit (LString "SUBSTRING"))) (ELit (LString "run only matching examples"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--seed")))) (ELit (LString "N"))) (ELit (LString "seed the property RNG"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--cases")))) (ELit (LString "N"))) (ELit (LString "property cases per test"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--timeout")))) (ELit (LString "SECONDS"))) (ELit (LString "the longest one test may run"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--policy")))) (ELit (LString "FILE"))) (ELit (LString "policy the vm engine's run is held to"))) (EApp (EVar "internal") (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--eval-worker")))) (ELit (LString "INTERNAL: run the isolated interpreter worker"))))))))
(DTypeSig true "parseTestIntFlag" (TyFun (TyCon "String") (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "parseTestIntFlag" ((PVar "nm") (PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (EVar "nm")) (EVar "a")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "s")) () (EMatch (EApp (EVar "Int.parse") (EVar "s")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "n")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "nm"))) (ELit (LString " requires an integer value, got `"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "`")))))))))
(DTypeSig true "parseTestCasesFlag" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "parseTestCasesFlag" ((PVar "a")) (EMatch (EApp (EApp (EVar "parseTestIntFlag") (ELit (LString "--cases"))) (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--cases requires a positive integer, got ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "n")))))))
(DTypeSig true "parseTestTimeoutFlag" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "parseTestTimeoutFlag" ((PVar "a")) (EMatch (EApp (EApp (EVar "parseTestIntFlag") (ELit (LString "--timeout"))) (EVar "a")) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) ((GBool (EBinOp "<=" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--timeout requires a positive number of seconds, got ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig true "parseTestEngines" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseTestEngines" ((PVar "a")) (EMatch (ETuple (EApp (EApp (EVar "flagValues") (ELit (LString "--engines"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--native"))) (EVar "a"))) (arm (PTuple (PCons PWild (PCons PWild PWild)) PWild) () (EApp (EVar "Err") (ELit (LString "`--engines` is given more than once; give one list, as in `--engines eval,vm`")))) (arm (PTuple (PList PWild) (PCon "True")) () (EApp (EVar "Err") (ELit (LString "--native and --engines are mutually exclusive; --native is shorthand for --engines native")))) (arm (PTuple (PList (PVar "spec")) (PCon "False")) () (EApp (EVar "parseEngineList") (EVar "spec"))) (arm (PTuple (PList) PWild) () (EApp (EVar "Ok") (EListLit (EVar "EngNative"))))))
(DTypeSig true "adoptTestPolicy" (TyFun (TyApp (TyCon "Option") (TyCon "PolicySource")) (TyFun (TyCon "Args") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "adoptTestPolicy" ((PAs "held" (PCon "Some" PWild)) PWild PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "testPolicyRef")) (EVar "held"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "adoptTestPolicy" ((PCon "None") (PVar "a") (PVar "engines")) (EMatch (EApp (EApp (EVar "flagValues") (ELit (LString "--policy"))) (EVar "a")) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons PWild (PCons PWild PWild)) () (EApp (EVar "Err") (ELit (LString "`--policy` is given more than once; give one policy file")))) (arm (PList (PVar "path")) () (EIf (EApp (EVar "not") (EApp (EVar "onlyVm") (EVar "engines"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--policy holds a run on the vm engine only, and this run's engines are ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "engineName")) (EVar "engines"))))) (ELit (LString "; pass `--engines vm` with it")))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read the policy ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "reason")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readPolicy") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the policy ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) ((GBool (EBinOp ">" (EApp (EVar "arrayLength") (EApp (EVar "stringToUtf8Bytes") (EVar "text"))) (EVar "policyByteLimit")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the policy ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is longer than "))) (EApp (EVar "$core.display") (EVar "policyByteLimit"))) (ELit (LString " bytes, the most `medaka test` can hand to the runs it starts"))))) (arm (PCon "Ok" (PVar "policy")) () (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (EVar "identity")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "warning: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EBinOp "++" (EApp (EApp (EVar "testRemarks") (EVar "absolute")) (EVar "policy")) (EApp (EApp (EApp (EVar "machineRemarks") (EVar "absolute")) (EApp (EVar "machinePlaces") (ELit LUnit))) (EVar "policy"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "testPolicyRef")) (EApp (EVar "Some") (ERecordCreate "PolicySource" ((fa "psFile" (EVar "path")) (fa "psText" (EVar "text"))))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit))))))))))))
(DTypeSig false "policyByteLimit" (TyCon "Int"))
(DFunDef false "policyByteLimit" () (ELit (LInt 100000)))
(DTypeSig false "onlyVm" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "onlyVm" ((PList (PCon "EngVm"))) (EVar "True"))
(DFunDef false "onlyVm" (PWild) (EVar "False"))
(DData Public "TestRequest" () ((variant "TestRequest" (ConNamed (field "rqOptions" (TyCon "TestOptions")) (field "rqReport" (TyCon "Report")) (field "rqSeed" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig true "parseTestQuiet" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Report"))))
(DFunDef false "parseTestQuiet" ((PVar "a")) (EMatch (ETuple (EApp (EApp (EVar "flag") (ELit (LString "--quiet"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (arm (PTuple (PCon "True") (PCon "True")) () (EApp (EVar "Err") (ELit (LString "--quiet and --json do not combine; --json already prints no per-test lines")))) (arm (PTuple (PCon "True") (PCon "False")) () (EApp (EVar "Ok") (EVar "OmitPlainPasses"))) (arm (PTuple (PCon "False") PWild) () (EApp (EVar "Ok") (EVar "EveryRow")))))
(DTypeSig false "parseEngineList" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseEngineList" ((PVar "spec")) (EBlock (DoLet false false (PVar "names") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "spec")) (EApp (EVar "map") (EVar "trimAscii"))) (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "")))))) (EVar "unique"))) (DoExpr (EMatch (EVar "names") (arm (PList) () (EApp (EVar "Err") (ELit (LString "--engines requires at least one of: eval, native, wasm, vm")))) (arm PWild () (EApp (EVar "parseEngineNames") (EVar "names")))))))
(DTypeSig false "parseEngineNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseEngineNames" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "parseEngineNames" ((PCons (PVar "n") (PVar "rest"))) (EMatch (EApp (EVar "engineOfName") (EVar "n")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown engine `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` (known: eval, native, wasm, vm)"))))) (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "e") (EVar "$sec$s")))) (EApp (EVar "parseEngineNames") (EVar "rest"))))))
(DTypeSig false "engineOfName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Engine"))))
(DFunDef false "engineOfName" ((PLit (LString "eval"))) (EApp (EVar "Some") (EVar "EngInterp")))
(DFunDef false "engineOfName" ((PLit (LString "native"))) (EApp (EVar "Some") (EVar "EngNative")))
(DFunDef false "engineOfName" ((PLit (LString "wasm"))) (EApp (EVar "Some") (EVar "EngWasm")))
(DFunDef false "engineOfName" ((PLit (LString "vm"))) (EApp (EVar "Some") (EVar "EngVm")))
(DFunDef false "engineOfName" (PWild) (EVar "None"))
(DTypeSig true "hasInterpEngine" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "hasInterpEngine" ((PList)) (EVar "False"))
(DFunDef false "hasInterpEngine" ((PCons (PCon "EngInterp") PWild)) (EVar "True"))
(DFunDef false "hasInterpEngine" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasInterpEngine") (EVar "rest")))
(DTypeSig true "enginesReady" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "enginesReady" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "enginesReady" ((PCons (PVar "engine") (PVar "rest"))) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendReady") (EVar "backend"))) (ELam (PWild) (EApp (EVar "enginesReady") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "enginesReady") (EVar "rest")))))
(DTypeSig true "enginesRootFault" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "enginesRootFault" ((PVar "engines")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "findMap") (ELam ((PVar "engine")) (EApp (EApp (EVar "engineRootFault") (EVar "engine")) (EVar "root")))) (EVar "engines")))))
(DTypeSig false "engineRootFault" (TyFun (TyCon "Engine") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "engineRootFault" ((PVar "engine") (PVar "root")) (EBlock (DoLet false false (PVar "user") (EBinOp "++" (EBinOp "++" (ELit (LString "`medaka test --engines ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString "`")))) (DoExpr (EMatch (EVar "engine") (arm (PCon "EngNative") () (EApp (EApp (EVar "nativeRootFault") (EVar "user")) (EVar "root"))) (arm (PCon "EngWasm") () (EApp (EApp (EApp (EVar "rootFault") (EVar "user")) (EVar "root")) (EBinOp "++" (EVar "libraryFiles") (EListLit (ELit (LString "test/wasm/run.js")))))) (arm PWild () (EApp (EApp (EApp (EVar "rootFault") (EVar "user")) (EVar "root")) (EVar "libraryFiles")))))))
(DTypeSig true "engineNotReady" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "engineNotReady" ((PVar "target") (PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: medaka test ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true) (mem "engineName" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false) (mem "libraryFiles" false) (mem "rootFault" false))))
(DUse false (UseGroup ("driver" "native_abi") ((mem "nativeRootFault" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "probeBackendOf" false) (mem "probeBackendReady" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "PolicySource" true) (mem "testPolicyRef" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "absoluteIn" false) (mem "machineRemarks" false) (mem "readPolicy" false) (mem "testRemarks" false))))
(DUse false (UseGroup ("tools" "run_cache") ((mem "machinePlaces" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "joinWith" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "internal" false) (mem "flag" false) (mem "flagValue" false) (mem "flagValues" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false) (mem "split" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "unique" false))))
(DUse false (UseAlias ("int") "Int"))
(DData Public "Report" () ((variant "EveryRow" (ConPos)) (variant "OmitPlainPasses" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Report")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EveryRow") (PCon "EveryRow")) () (EVar "True")) (arm (PTuple (PCon "OmitPlainPasses") (PCon "OmitPlainPasses")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Report")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EveryRow") () (ELit (LString "EveryRow"))) (arm (PCon "OmitPlainPasses") () (ELit (LString "OmitPlainPasses")))))))
(DData Public "PhaseScope" () ((variant "PropsAndTests" (ConPos)) (variant "PropsOnly" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PhaseScope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PropsAndTests") (PCon "PropsAndTests")) () (EVar "True")) (arm (PTuple (PCon "PropsOnly") (PCon "PropsOnly")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "TestOptions" () ((variant "TestOptions" (ConNamed (field "engines" (TyApp (TyCon "List") (TyCon "Engine"))) (field "cases" (TyCon "Int")) (field "filter" (TyApp (TyCon "Option") (TyCon "String"))) (field "phases" (TyCon "PhaseScope"))))) ())
(DTypeSig true "testHelpText" (TyCon "String"))
(DFunDef false "testHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka test — Run doctests + property tests\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka test [--native | --engines eval,native,wasm,vm] [--json | --quiet]\n")) (ELit (LString "              [--filter <substring>] [--seed <n>] [--cases <n>]\n")) (ELit (LString "              [--timeout <seconds>] [--policy <file>] [file.mdk | dir]\n")) (ELit (LString "\n")) (ELit (LString "  --native            run doctests, properties and `test \"…\"` decls through a\n")) (ELit (LString "                      compiled native binary (the default; shorthand\n")) (ELit (LString "                      for --engines native)\n")) (ELit (LString "  --engines e1,e2,...  run the listed engine set (known: eval, native,\n")) (ELit (LString "                      wasm, vm); all selected engines must pass. `eval`\n")) (ELit (LString "                      walks the tree and `vm` executes bytecode. `wasm` builds for\n")) (ELit (LString "                      wasmgc/node and runs it under node; property tests\n")) (ELit (LString "                      follow this selection\n")) (ELit (LString "  --json               emit a {\"file\":...,\"engine\":...,\"doctests\":...,\n")) (ELit (LString "                      \"properties\":...,\"tests\":...,\"summary\":...} JSON\n")) (ELit (LString "                      object instead of human text (single file.mdk target\n")) (ELit (LString "                      only; agrees with the human report's pass/fail counts\n")) (ELit (LString "                      on all three phases)\n")) (ELit (LString "  --quiet              print only what is not a plain pass: a passing doctest,\n")) (ELit (LString "                      property or `test \"…\"` prints no line, and neither does\n")) (ELit (LString "                      the `running doctests in <file>` header or a test's\n")) (ELit (LString "                      `running` line. A failure keeps its verdict line, its\n")) (ELit (LString "                      detail and its seed; summary\n")) (ELit (LString "                      lines, refusals and the exit code do not change, on\n")) (ELit (LString "                      every engine. Cannot be combined with --json\n")) (ELit (LString "  --filter <substring> restrict to doctests/`test \"…\"`/`prop \"…\"` whose\n")) (ELit (LString "                      name (or, for a doctest, input expression) contains\n")) (ELit (LString "                      <substring>\n")) (ELit (LString "  --seed <n>           seed the property-test RNG (printed on every prop\n")) (ELit (LString "                      failure so the counterexample is replayable); never\n")) (ELit (LString "                      affects a program under test's own random draws\n")) (ELit (LString "  --cases <n>           run each property with <n> generated cases\n")) (ELit (LString "                      instead of the default 100\n")) (ELit (LString "  --timeout <seconds>  stop a test, a doctest or a property that runs longer,\n")) (ELit (LString "                      report it as timed out, and go on with the next one;\n")) (ELit (LString "                      without it nothing is stopped. Building the file is not\n")) (ELit (LString "                      counted\n")) (ELit (LString "  --policy <file>      hold the run to the policy in <file>, the file\n")) (ELit (LString "                      `medaka run --policy` reads. Needs `--engines vm`: only\n")) (ELit (LString "                      the VM starts a program under a policy. Without one, a\n")) (ELit (LString "                      test that starts a subprocess is refused on the VM;\n")) (ELit (LString "                      under a policy that grants `Exec` it runs. The report\n")) (ELit (LString "                      is written to standard output and each test is marked\n")) (ELit (LString "                      on standard error, and the cases of a property are\n")) (ELit (LString "                      drawn at random, so `Stdout`, `Stderr` and `Rand` are\n")) (ELit (LString "                      granted besides what the file grants. The runtime's\n")) (ELit (LString "                      checks hold a test; the kernel does not, so a program\n")) (ELit (LString "                      a test starts is held by nothing\n")) (ELit (LString "\n")) (ELit (LString "  --eval-worker         internal evaluator worker, invoked by the test runner\n")) (ELit (LString "\n")) (ELit (LString "Random draws in the program under test use one seed per run: MEDAKA_SEED\n")) (ELit (LString "when set, else OS entropy. A run whose tests failed prints `seed: N (rerun with\n")) (ELit (LString "MEDAKA_SEED=N)` after the summary; a failing --json run adds a top-level\n")) (ELit (LString "`seed` member instead and keeps stderr empty. An abort under the eval\n")) (ELit (LString "engine (a runtime error, a stack overflow, running out of memory) ends the\n")) (ELit (LString "run with no summary: a single-file run prints the seed line on stderr after\n")) (ELit (LString "the error, a directory or project run prints it once on stdout, and under\n")) (ELit (LString "--json the run --json error envelope goes to stderr with a top-level `seed`\n")) (ELit (LString "(nothing on stdout).\n")) (ELit (LString "\n")) (ELit (LString "A `[target] profile` of the project's medaka.toml judges what `main` performs,\n")) (ELit (LString "as in `medaka check`. No test, doctest or property is held to it, so one that\n")) (ELit (LString "passes may use what the target does not serve: the run says so on stderr\n")) (ELit (LString "(not under --quiet or --json). --engines wasm refuses a test that reaches\n")) (ELit (LString "something wasmgc/node does not serve, whatever the profile.\n")) (ELit (LString "\n")) (ELit (LString "--native and --engines are mutually exclusive. With neither, the default\n")) (ELit (LString "is the native backend alone.\n")) (ELit (LString "\n")) (ELit (LString "--engines wasm needs MEDAKA_WASM_EMITTER set to a wasm emitter (build one\n")) (ELit (LString "with `sh test/wasm/build_wasm_oracle.sh`), wasm-tools and node on PATH, and\n")) (ELit (LString "<root>/test/wasm/run.js, where <root> is MEDAKA_ROOT, else the directory of\n")) (ELit (LString "the medaka binary. A missing piece is reported once per file, before\n")) (ELit (LString "anything is built, and that file fails.\n")) (ELit (LString "\n")) (ELit (LString "With no target, tests the project containing the current directory: the\n")) (ELit (LString "nearest directory at or above it with a medaka.toml, walked like a dir\n")) (ELit (LString "target. Outside any project, pass a file.mdk or dir target.\n")))))
(DTypeSig true "testArgSpec" (TyCon "ArgSpec"))
(DFunDef false "testArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "test"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--native")))) (ELit (LString "shorthand for --engines native"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--quiet")))) (ELit (LString "print failures and summaries only"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--engines")))) (ELit (LString "eval,native,wasm,vm"))) (ELit (LString "engines to run each example under"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--filter")))) (ELit (LString "SUBSTRING"))) (ELit (LString "run only matching examples"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--seed")))) (ELit (LString "N"))) (ELit (LString "seed the property RNG"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--cases")))) (ELit (LString "N"))) (ELit (LString "property cases per test"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--timeout")))) (ELit (LString "SECONDS"))) (ELit (LString "the longest one test may run"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--policy")))) (ELit (LString "FILE"))) (ELit (LString "policy the vm engine's run is held to"))) (EApp (EVar "internal") (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--eval-worker")))) (ELit (LString "INTERNAL: run the isolated interpreter worker"))))))))
(DTypeSig true "parseTestIntFlag" (TyFun (TyCon "String") (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "parseTestIntFlag" ((PVar "nm") (PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (EVar "nm")) (EVar "a")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "s")) () (EMatch (EApp (EVar "Int.parse") (EVar "s")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "n")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "nm"))) (ELit (LString " requires an integer value, got `"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "`")))))))))
(DTypeSig true "parseTestCasesFlag" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "parseTestCasesFlag" ((PVar "a")) (EMatch (EApp (EApp (EVar "parseTestIntFlag") (ELit (LString "--cases"))) (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--cases requires a positive integer, got ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "n")))))))
(DTypeSig true "parseTestTimeoutFlag" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "parseTestTimeoutFlag" ((PVar "a")) (EMatch (EApp (EApp (EVar "parseTestIntFlag") (ELit (LString "--timeout"))) (EVar "a")) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) ((GBool (EBinOp "<=" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--timeout requires a positive number of seconds, got ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig true "parseTestEngines" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseTestEngines" ((PVar "a")) (EMatch (ETuple (EApp (EApp (EVar "flagValues") (ELit (LString "--engines"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--native"))) (EVar "a"))) (arm (PTuple (PCons PWild (PCons PWild PWild)) PWild) () (EApp (EVar "Err") (ELit (LString "`--engines` is given more than once; give one list, as in `--engines eval,vm`")))) (arm (PTuple (PList PWild) (PCon "True")) () (EApp (EVar "Err") (ELit (LString "--native and --engines are mutually exclusive; --native is shorthand for --engines native")))) (arm (PTuple (PList (PVar "spec")) (PCon "False")) () (EApp (EVar "parseEngineList") (EVar "spec"))) (arm (PTuple (PList) PWild) () (EApp (EVar "Ok") (EListLit (EVar "EngNative"))))))
(DTypeSig true "adoptTestPolicy" (TyFun (TyApp (TyCon "Option") (TyCon "PolicySource")) (TyFun (TyCon "Args") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "adoptTestPolicy" ((PAs "held" (PCon "Some" PWild)) PWild PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "testPolicyRef")) (EVar "held"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "adoptTestPolicy" ((PCon "None") (PVar "a") (PVar "engines")) (EMatch (EApp (EApp (EVar "flagValues") (ELit (LString "--policy"))) (EVar "a")) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons PWild (PCons PWild PWild)) () (EApp (EVar "Err") (ELit (LString "`--policy` is given more than once; give one policy file")))) (arm (PList (PVar "path")) () (EIf (EApp (EVar "not") (EApp (EVar "onlyVm") (EVar "engines"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--policy holds a run on the vm engine only, and this run's engines are ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "engineName")) (EVar "engines"))))) (ELit (LString "; pass `--engines vm` with it")))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read the policy ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "reason")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readPolicy") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the policy ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) ((GBool (EBinOp ">" (EApp (EVar "arrayLength") (EApp (EVar "stringToUtf8Bytes") (EVar "text"))) (EVar "policyByteLimit")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the policy ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is longer than "))) (EApp (EVar "$core.display") (EVar "policyByteLimit"))) (ELit (LString " bytes, the most `medaka test` can hand to the runs it starts"))))) (arm (PCon "Ok" (PVar "policy")) () (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (EVar "identity")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "warning: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EBinOp "++" (EApp (EApp (EVar "testRemarks") (EVar "absolute")) (EVar "policy")) (EApp (EApp (EApp (EVar "machineRemarks") (EVar "absolute")) (EApp (EVar "machinePlaces") (ELit LUnit))) (EVar "policy"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "testPolicyRef")) (EApp (EVar "Some") (ERecordCreate "PolicySource" ((fa "psFile" (EVar "path")) (fa "psText" (EVar "text"))))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit))))))))))))
(DTypeSig false "policyByteLimit" (TyCon "Int"))
(DFunDef false "policyByteLimit" () (ELit (LInt 100000)))
(DTypeSig false "onlyVm" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "onlyVm" ((PList (PCon "EngVm"))) (EVar "True"))
(DFunDef false "onlyVm" (PWild) (EVar "False"))
(DData Public "TestRequest" () ((variant "TestRequest" (ConNamed (field "rqOptions" (TyCon "TestOptions")) (field "rqReport" (TyCon "Report")) (field "rqSeed" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig true "parseTestQuiet" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Report"))))
(DFunDef false "parseTestQuiet" ((PVar "a")) (EMatch (ETuple (EApp (EApp (EVar "flag") (ELit (LString "--quiet"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (arm (PTuple (PCon "True") (PCon "True")) () (EApp (EVar "Err") (ELit (LString "--quiet and --json do not combine; --json already prints no per-test lines")))) (arm (PTuple (PCon "True") (PCon "False")) () (EApp (EVar "Ok") (EVar "OmitPlainPasses"))) (arm (PTuple (PCon "False") PWild) () (EApp (EVar "Ok") (EVar "EveryRow")))))
(DTypeSig false "parseEngineList" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseEngineList" ((PVar "spec")) (EBlock (DoLet false false (PVar "names") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "spec")) (EApp (EMethodRef "map") (EVar "trimAscii"))) (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "")))))) (EVar "unique"))) (DoExpr (EMatch (EVar "names") (arm (PList) () (EApp (EVar "Err") (ELit (LString "--engines requires at least one of: eval, native, wasm, vm")))) (arm PWild () (EApp (EVar "parseEngineNames") (EVar "names")))))))
(DTypeSig false "parseEngineNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseEngineNames" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "parseEngineNames" ((PCons (PVar "n") (PVar "rest"))) (EMatch (EApp (EVar "engineOfName") (EVar "n")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown engine `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` (known: eval, native, wasm, vm)"))))) (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "e") (EVar "$sec$s")))) (EApp (EVar "parseEngineNames") (EVar "rest"))))))
(DTypeSig false "engineOfName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Engine"))))
(DFunDef false "engineOfName" ((PLit (LString "eval"))) (EApp (EVar "Some") (EVar "EngInterp")))
(DFunDef false "engineOfName" ((PLit (LString "native"))) (EApp (EVar "Some") (EVar "EngNative")))
(DFunDef false "engineOfName" ((PLit (LString "wasm"))) (EApp (EVar "Some") (EVar "EngWasm")))
(DFunDef false "engineOfName" ((PLit (LString "vm"))) (EApp (EVar "Some") (EVar "EngVm")))
(DFunDef false "engineOfName" (PWild) (EVar "None"))
(DTypeSig true "hasInterpEngine" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "hasInterpEngine" ((PList)) (EVar "False"))
(DFunDef false "hasInterpEngine" ((PCons (PCon "EngInterp") PWild)) (EVar "True"))
(DFunDef false "hasInterpEngine" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasInterpEngine") (EVar "rest")))
(DTypeSig true "enginesReady" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "enginesReady" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "enginesReady" ((PCons (PVar "engine") (PVar "rest"))) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendReady") (EVar "backend"))) (ELam (PWild) (EApp (EVar "enginesReady") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "enginesReady") (EVar "rest")))))
(DTypeSig true "enginesRootFault" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "enginesRootFault" ((PVar "engines")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "findMap") (ELam ((PVar "engine")) (EApp (EApp (EVar "engineRootFault") (EVar "engine")) (EVar "root")))) (EVar "engines")))))
(DTypeSig false "engineRootFault" (TyFun (TyCon "Engine") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "engineRootFault" ((PVar "engine") (PVar "root")) (EBlock (DoLet false false (PVar "user") (EBinOp "++" (EBinOp "++" (ELit (LString "`medaka test --engines ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString "`")))) (DoExpr (EMatch (EVar "engine") (arm (PCon "EngNative") () (EApp (EApp (EVar "nativeRootFault") (EVar "user")) (EVar "root"))) (arm (PCon "EngWasm") () (EApp (EApp (EApp (EVar "rootFault") (EVar "user")) (EVar "root")) (EBinOp "++" (EVar "libraryFiles") (EListLit (ELit (LString "test/wasm/run.js")))))) (arm PWild () (EApp (EApp (EApp (EVar "rootFault") (EVar "user")) (EVar "root")) (EVar "libraryFiles")))))))
(DTypeSig true "engineNotReady" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "engineNotReady" ((PVar "target") (PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: medaka test ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))
