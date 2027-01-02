# META
source_lines=376
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/medaka_cli.mdk — the `medaka` command, the entry `make medaka`
-- compiles to `./medaka`: the staleness check at start-up, then one arm per verb.
--
-- A verb's flags, report and exit codes are its own module's (`tools/<name>_verb.mdk` or
-- `tools/<name>_cmd.mdk`).  Only `repl`, `lsp` and `mcp`, which start a loop over stdin,
-- read their argv here.  A flag vocabulary is one `ArgSpec` value, which its rejection
-- sentence, its `(known: …)` roster and its parse all render
-- (`docs/design/ARGS-DESIGN.md`).

import driver.staleness_guard.{buildSources, checkSourceStaleness}
import driver.cli_args.{requireArgs}
import tools.check_verb.{checkHelpText, runCheckCmd}
import tools.fmt_verb.{fmtHelpText, runFmtCmd}
import tools.codemod_verb.{runCodemodCmd}
import tools.build_verb.{runBuildCmd}
import tools.test_verb.{runTestCmd}
import tools.doc_verb.{runDocCmd}
import tools.docs_cmd.{docsHelpText, runDocsCmd}
import tools.policy_verb.{runCheckPolicyCmd, runManifestCmd}
import tools.lint_verb.{runLintCmd}
import tools.snapshot_verb.{snapshotHelpText, runSnapshotCmd}
import tools.run_cmd.{runRunCmd, runHelpText, runVmProbeCmd}
import tools.emitter_cmd.{runEmitter}
import driver.version.{medakaVersion}
import driver.cli_diagnostics.{
  takeShippedPrelude, flushStaleNoticeProse, dieMsg, orExit, loadCheckPrelude,
  unstaged
}
import tools.gate_cmd.{gateHelpText, runGateCmd}
import tools.interface_cmd.{interfaceHelpText, runInterfaceCmd}
import tools.new_cmd.{runNewCmd}
import tools.fetch_cmd.{runFetch, fetchHelpText, fetchArgSpec}
import tools.add_cmd.{runAdd, addHelpText, addArgSpec}
import tools.regions_cmd.{regionsHelpText}
import tools.regions_verb.{runRegionsCmd}
import driver.install_root.{installedRoot}
import driver.prelude_sources.{readPreludeSources}
import driver.module_store.{checkMadeBy}
import driver.source_closure.{noteMakers}
import support.stage_count.{stageCountInit, stageDump, stageExit}
import driver.source_stamp.{BuildSources(..)}
import args.{ArgSpec, Args(..), spec, oneOf, lastValue, unknownFlagMessage}
import frontend.desugar_cache.{desugaredPrelude}
import driver.module_trust.{EntryTrust}
import tools.test_options.{testHelpText, Report(..)}
import tools.probe_transcript.{PolicySource(..)}
import tools.repl.{initSession, judgeReplProject, replLoop}
import types.target_profile.{profileName, selectedProfile}
import tools.repl_vm.{openHost, newSession, sessionLoop}
import tools.lsp.{runServer}
import tools.mcp.{runMcpServer}
import tools.index_maker.{indexMadeBy}
import tools.doc.{docHelpText}
import tools.codemod.{codemodHelpText}
import tools.lint_cmd.{lintHelpText}
import tools.probe_group.{runGroupBuildCmd}
import tools.check_policy.{checkPolicyHelpText, manifestHelpText}

-- What `medaka --version` prints: the version, with the commit and build date that
-- `test/build_native_medaka.sh` stamps into the binary (`buildCommit`, `buildDate`), or
-- alone when neither is stamped.  The MCP handshake reports the bare `medakaVersion`: a
-- string that changes on every commit is unstable as a protocol field.
medakaVersionString : Unit -> <IO> String
medakaVersionString _ =
  let commit = buildCommit ()
  let date = buildDate ()
  if commit == "" && date == "" then
    "medaka " ++ medakaVersion
  else if commit == "" then
    "medaka \{medakaVersion} (built \{date})"
  else if date == "" then
    "medaka \{medakaVersion} (\{commit})"
  else
    "medaka \{medakaVersion} (\{commit}, built \{date})"

printVersion : Unit -> <IO> Unit
printVersion _ = putStrLn (medakaVersionString ())

-- Emitter mode comes before all other start-up work: a binary run as the
-- emitter is compiling a tree newer than itself, and may print nothing the
-- emitter does not.  runtime/medaka_cli_gc.c sets the variable for a binary
-- started under the name medaka_emitter.
main : <IO, FFI "c"> Unit
main = match getEnv "MEDAKA_EMITTER_MODE"
  Some "1" => runEmitter ()
  _ => runNamedVerb ()

runNamedVerb : Unit -> <IO, FFI "c"> Unit
runNamedVerb () =
  stageCountInit ()
  let sources = buildSources ()
  checkSourceStaleness sources (args ())
  -- The one moment this is known of a compiler: later its sources are edited, and a
  -- compiler that starts then finds the makers of its stores named here.
  if sources == MatchingSources then
    noteMakers [indexMadeBy, checkMadeBy] (buildFingerprint ())
  runCli sources
  stageDump ()

runCli : BuildSources -> <IO, FFI "c"> Unit
runCli sources = match args ()
  [] => usage ()
  "help" :: _ => usage ()
  "--help" :: _ => usage ()
  "-h" :: _ => usage ()
  "--version" :: _ => printVersion ()
  "-v" :: _ => printVersion ()
  "version" :: _ => printVersion ()
  "check" :: rest => dispatchSub checkHelpText runCheckCmd rest
  "fmt" :: rest => dispatchSub fmtHelpText runFmtCmd rest
  "new" :: rest => runNewCmd rest
  "fetch" :: rest => dispatchSub fetchHelpText runFetchCmd rest
  "add" :: rest => dispatchSub addHelpText runAddCmd rest
  "build" :: rest => runBuildCmd rest
  "regions" :: rest => dispatchSub regionsHelpText runRegionsCmd rest
  "run" :: rest =>
    dispatchSub runHelpText (runRunCmd (sources == MatchingSources)) rest
  "test" :: "--vm-probe" :: rest =>
    runVmProbeCmd (sources == MatchingSources) rest
  "test" :: "--group-probe" :: rest => runGroupBuildCmd rest
  "test" :: "--held" :: file :: text :: rest =>
    runTestCmd (Some PolicySource { psFile = file, psText = text }) rest
  "test" :: rest => dispatchSub testHelpText (runTestCmd None) rest
  "snapshot" :: rest => dispatchSub snapshotHelpText runSnapshotCmd rest
  "doc" :: rest => dispatchSub docHelpText runDocCmd rest
  "docs" :: rest => dispatchSub docsHelpText runDocsCmd rest
  "lint" :: rest => dispatchSub lintHelpText runLintCmd rest
  "codemod" :: rest => dispatchSub codemodHelpText runCodemodCmd rest
  "check-policy" :: rest =>
    dispatchSub checkPolicyHelpText runCheckPolicyCmd rest
  "manifest" :: rest => dispatchSub manifestHelpText runManifestCmd rest
  "gate" :: rest => dispatchSub gateHelpText runGateCmd rest
  "interface" :: rest => dispatchSub interfaceHelpText runInterfaceCmd rest
  "repl" :: rest => runReplCmd rest
  "lsp" :: rest => runLspCmd rest
  "mcp" :: rest => runMcpCmd rest
  sub :: _ => unknownSubcommand sub

-- `medaka <sub> --help` and `-h`, for a verb that declares neither in its `ArgSpec`.
-- Only the first position counts: after a target, `--help` belongs to the program
-- (`medaka run prog.mdk --help`).
dispatchSub : String ->
  (List String -> <IO, FFI "c"> Unit) ->
  List String ->
  <IO, FFI "c"> Unit
dispatchSub help _ ("--help" :: _) =
  flushStaleNoticeProse ()
  putStrLn help
  stageExit 0
dispatchSub help _ ("-h" :: _) =
  flushStaleNoticeProse ()
  putStrLn help
  stageExit 0
dispatchSub _ run rest = run rest

-- ── usage ─────────────────────────────────────────────────────────────────
-- Takes Unit so the interpreter's top-level-value evaluation doesn't fire its
-- IO eagerly (native build only runs main); native CLI prints it on demand.
usage : Unit -> <IO> Unit
usage _ =
  putStrLn
    (stringConcat [
      "medaka. A functional language compiler\n", "\n", "Usage:\n",
      "  medaka                    Show this message\n",
      "  medaka run [--json] [--allow-internal] [--release] [--engine eval|vm] <file.mdk | -> [args...]   Type-check and run a program\n",
      "  medaka build <file.mdk> [-o <out>] [--keep-ir]  Compile to a native binary (LLVM + clang)\n",
      "  medaka regions <file.mdk> [-- <argument>...]  Choose a program's region sites from runs of it, for `build` to place\n",
      "  medaka check [--json | --types | --quiet] [--allow-internal] <file.mdk | dir>...    Type-check without running (--json takes one file)\n",
      "  medaka test [--native | --engines eval,native,wasm,vm] [--filter <substring>] [--seed <n>] [--cases <n>] [file.mdk]    Run doctests + prop tests (--native runs doctests through a compiled native binary INSTEAD of the interpreter; --engines runs the listed set, exit is the AND; wasm needs MEDAKA_WASM_EMITTER, wasm-tools and node)\n",
      "  medaka docs [<topic>]     Look up Medaka's own documentation: a library name, a module, a page, a diagnostic code, or words to search for\n",
      "  medaka doc <file.mdk>     Generate Markdown documentation from your file's comments (one file; required)\n",
      "  medaka lint [paths...]    Lint files/dirs (style rules; --fix, --cache, --disable/--only/--deny=<rules,...>)\n",
      "  medaka codemod <name> [flags] [paths...]  Apply a named source-preserving AST transform (--write/--stdout)\n",
      "  medaka snapshot [--check|--new|--bless] [paths...]  Per-stage snapshot tests (--out <dir>, --stages <a,b,..>)\n",
      "  medaka fmt [paths...]     Report unformatted files (default; use --write to rewrite in place)\n",
      "  medaka new <name>         Scaffold a new project directory\n",
      "  medaka fetch [<path>]     Fetch the git dependencies of a project into the package cache\n",
      "  medaka add <url>[@<ref>]  Pin a git dependency in the project's medaka.toml and fetch it\n",
      "  medaka repl               Start an interactive REPL (reads stdin until EOF or :quit)\n",
      "  medaka lsp                Run the language server over stdio\n",
      "  medaka mcp                Run the MCP server over stdio (JSON-RPC for agents)\n",
      "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name] [--target <profile>]  Check a plugin's inferred effects against a policy\n",
      "  medaka manifest <file.mdk> [--fn name] [--target <profile>]  Emit the verified capability manifest as TOML\n",
      "  medaka gate list [<selector>...] [--json]  Query the gate registry (test/gates.toml)\n",
      "  medaka gate run [<selector>...] [--dry-run]  Run the selected gates\n",
      "  medaka interface write|verify <module.mdk>, show <file.mdki>  Write, show or verify the prelude interface file\n",
      "  medaka help               Show this message\n",
      "  medaka --version          Show the compiler version\n"
    ])

-- ── unmatched subcommand ──────────────────────────────────────────────────
-- `runCli` matches every verb by literal, so this is reached by exactly the tokens
-- that are no verb: a typo, a removed verb, or a `--`-shaped token in verb position
-- (`medaka --zz`).  The message names the token and points at the roster
-- (docs/ops/CLI-CONFORMANCE.md C2).
unknownSubcommand : String -> <IO> Unit
unknownSubcommand sub =
  dieMsg
    "medaka: unknown subcommand `\{sub}`; run `medaka help` for the list of subcommands"

-- ── fetch ─────────────────────────────────────────────────────────────────
-- `medaka fetch` and `medaka add` are the verbs that run a networked `git` and
-- fill the package cache; check, run, build and test read it and say to run
-- `medaka fetch` when an entry is missing.
runFetchCmd : List String -> <IO> Unit
runFetchCmd argv =
  let a = requireArgs fetchArgSpec argv
  let root = installedRoot ()
  let code = runFetch (root ++ "/stdlib") a.positionals
  if code == 0 then () else stageExit code

-- `medaka add` is the other: it reaches `git` through `tools/fetch_cmd.mdk`.
runAddCmd : List String -> <IO> Unit
runAddCmd argv =
  let a = requireArgs addArgSpec argv
  let root = installedRoot ()
  let code = runAdd (root ++ "/stdlib") a.positionals
  if code == 0 then () else stageExit code

-- ── repl ──────────────────────────────────────────────────────────────────
-- Read MEDAKA_ROOT/stdlib/{runtime,core}.mdk, init the session, then run the
-- interactive REPL loop.
-- `repl` takes one flag and no positional argument.
replArgSpec : ArgSpec
replArgSpec = spec "repl" [
  oneOf ["--engine"] ["eval", "vm"] "evaluation engine (default: vm)",
]

replUsageLine : String
replUsageLine = stringConcat [
  "medaka repl — Start the interactive REPL\n", "\n", "Usage:\n",
  "  medaka repl     Start an interactive session that reads expressions\n",
  "                 from stdin, evaluates them, and prints results until\n",
  "                 stdin closes (EOF) or you enter :quit.\n", "\n",
  "Options:\n",
  "  --engine eval|vm   evaluation engine (default: vm). `eval` walks the\n",
  "                     tree and calls nothing that reaches a file, the\n",
  "                     environment or a process: a call of one ends the\n",
  "                     session\n", "\n",
  "Inputs run on this machine. A `[target] profile` of the project's medaka.toml\n",
  "is not applied to them, and the session says so when it starts.\n"
]

-- The working directory's project, judged before the prompt: a fault stops
-- the start as `check` words it, and the bit says whether the session may
-- reference internal-only externs (`judgeReplProject`).
judgeReplCwd : String -> <IO> EntryTrust
judgeReplCwd stdlibDir = orExit (judgeReplProject stdlibDir)

-- The loop blocks on stdin, so argv is judged before it starts: an argument that fell
-- through to it would leave the command waiting with nothing said.
runReplCmd : List String -> <IO> Unit
runReplCmd ("--help" :: _) =
  putStrLn replUsageLine
  stageExit 0
runReplCmd ("-h" :: _) =
  putStrLn replUsageLine
  stageExit 0
runReplCmd argv =
  let a = requireArgs replArgSpec argv
  match a.positionals
    [] => startRepl (lastValue "--engine" a /= Some "eval")
    stray :: _ =>
      ePutStrLn (unknownFlagMessage replArgSpec stray)
      dieMsg replUsageLine

-- The prompt over a VM session of the linked standard library when [session],
-- else over the tree evaluator, which re-runs the accumulated declarations for
-- each input.
startRepl : Bool -> <IO> Unit
startRepl session =
  let root = installedRoot ()
  let trusted = judgeReplCwd (root ++ "/stdlib")
  each
    (profile =>
      putStrLn
        "The project's target profile `\{profileName profile}` is not applied here: an input may use what the target does not serve.")
    (toList !selectedProfile)
  let r = do
    prelude <- readPreludeSources (root ++ "/stdlib")
    let runtimeDecls = desugaredPrelude prelude.pnRuntimeSrc
    let preludeDecls = desugaredPrelude prelude.pnCoreSrc
    let _ = initSession (root ++ "/stdlib") runtimeDecls preludeDecls trusted
    let _ = takeShippedPrelude unstaged prelude
    if session then do
      host <- openHost (root ++ "/stdlib") prelude trusted
      opened <- newSession host
      Ok (sessionLoop host opened)
    else
      Ok (replLoop ())
  match r
    Err msg => dieMsg msg
    Ok v => v

-- ── lsp ───────────────────────────────────────────────────────────────────
-- Read MEDAKA_ROOT/stdlib/{runtime,core}.mdk, then run the JSON-RPC-over-stdio
-- loop (initialize handshake + publishDiagnostics on didOpen/didChange).
-- `lsp` takes no flags.
lspArgSpec : ArgSpec
lspArgSpec = spec "lsp" []

lspUsageLine : String
lspUsageLine = stringConcat [
  "medaka lsp — Run the Language Server Protocol server over stdio\n", "\n",
  "Usage:\n",
  "  medaka lsp     Start the server; it reads JSON-RPC requests from stdin\n",
  "                 and writes responses to stdout until stdin closes (EOF).\n",
  "                 This is the normal, correct behavior for an LSP stdio\n",
  "                 server — it is not supposed to be interactive.\n"
]

-- The server blocks on stdin, so argv is judged before it starts, as `runReplCmd` does.
runLspCmd : List String -> <IO> Unit
runLspCmd [] = runLspServerFromEnv ()
runLspCmd ("--help" :: _) =
  putStrLn lspUsageLine
  stageExit 0
runLspCmd ("-h" :: _) =
  putStrLn lspUsageLine
  stageExit 0
runLspCmd (bad :: _) =
  ePutStrLn (unknownFlagMessage lspArgSpec bad)
  dieMsg lspUsageLine

runLspServerFromEnv : Unit -> <IO> Unit
runLspServerFromEnv _ =
  let root = installedRoot ()
  let stdlibDir = root ++ "/stdlib"
  let r = do
    prelude <- readPreludeSources stdlibDir
    let _ = loadCheckPrelude prelude
    Ok (runServer prelude medakaVersion)
  match r
    Err msg => dieMsg msg
    Ok v => v

-- ── mcp ───────────────────────────────────────────────────────────────────
-- `mcp` takes no flags.
mcpArgSpec : ArgSpec
mcpArgSpec = spec "mcp" []

mcpUsageLine : String
mcpUsageLine = stringConcat [
  "medaka mcp — Run the MCP server over stdio (JSON-RPC for agents)\n", "\n",
  "Usage:\n",
  "  medaka mcp     Start the server; it reads JSON-RPC requests from stdin\n",
  "                 and writes responses to stdout until stdin closes (EOF).\n",
  "                 This is the normal, correct behavior for an MCP stdio\n",
  "                 server — it is not supposed to be interactive.\n"
]

-- The MCP (Model Context Protocol) server over stdio.  It blocks on stdin, so argv is
-- judged before it starts, as `runReplCmd` does.
runMcpCmd : List String -> <IO> Unit
runMcpCmd [] = runMcpServerFromEnv ()
runMcpCmd ("--help" :: _) =
  putStrLn mcpUsageLine
  stageExit 0
runMcpCmd ("-h" :: _) =
  putStrLn mcpUsageLine
  stageExit 0
runMcpCmd (bad :: _) =
  ePutStrLn (unknownFlagMessage mcpArgSpec bad)
  dieMsg mcpUsageLine

runMcpServerFromEnv : Unit -> <IO> Unit
runMcpServerFromEnv _ =
  let root = installedRoot ()
  let stdlibDir = root ++ "/stdlib"
  let r = do
    prelude <- readPreludeSources stdlibDir
    let _ = loadCheckPrelude prelude
    Ok (runMcpServer prelude buildSources medakaVersion)
  match r
    Err msg => dieMsg msg
    Ok v => v
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "staleness_guard") ((mem "buildSources" false) (mem "checkSourceStaleness" false))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("tools" "check_verb") ((mem "checkHelpText" false) (mem "runCheckCmd" false))))
(DUse false (UseGroup ("tools" "fmt_verb") ((mem "fmtHelpText" false) (mem "runFmtCmd" false))))
(DUse false (UseGroup ("tools" "codemod_verb") ((mem "runCodemodCmd" false))))
(DUse false (UseGroup ("tools" "build_verb") ((mem "runBuildCmd" false))))
(DUse false (UseGroup ("tools" "test_verb") ((mem "runTestCmd" false))))
(DUse false (UseGroup ("tools" "doc_verb") ((mem "runDocCmd" false))))
(DUse false (UseGroup ("tools" "docs_cmd") ((mem "docsHelpText" false) (mem "runDocsCmd" false))))
(DUse false (UseGroup ("tools" "policy_verb") ((mem "runCheckPolicyCmd" false) (mem "runManifestCmd" false))))
(DUse false (UseGroup ("tools" "lint_verb") ((mem "runLintCmd" false))))
(DUse false (UseGroup ("tools" "snapshot_verb") ((mem "snapshotHelpText" false) (mem "runSnapshotCmd" false))))
(DUse false (UseGroup ("tools" "run_cmd") ((mem "runRunCmd" false) (mem "runHelpText" false) (mem "runVmProbeCmd" false))))
(DUse false (UseGroup ("tools" "emitter_cmd") ((mem "runEmitter" false))))
(DUse false (UseGroup ("driver" "version") ((mem "medakaVersion" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "takeShippedPrelude" false) (mem "flushStaleNoticeProse" false) (mem "dieMsg" false) (mem "orExit" false) (mem "loadCheckPrelude" false) (mem "unstaged" false))))
(DUse false (UseGroup ("tools" "gate_cmd") ((mem "gateHelpText" false) (mem "runGateCmd" false))))
(DUse false (UseGroup ("tools" "interface_cmd") ((mem "interfaceHelpText" false) (mem "runInterfaceCmd" false))))
(DUse false (UseGroup ("tools" "new_cmd") ((mem "runNewCmd" false))))
(DUse false (UseGroup ("tools" "fetch_cmd") ((mem "runFetch" false) (mem "fetchHelpText" false) (mem "fetchArgSpec" false))))
(DUse false (UseGroup ("tools" "add_cmd") ((mem "runAdd" false) (mem "addHelpText" false) (mem "addArgSpec" false))))
(DUse false (UseGroup ("tools" "regions_cmd") ((mem "regionsHelpText" false))))
(DUse false (UseGroup ("tools" "regions_verb") ((mem "runRegionsCmd" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "module_store") ((mem "checkMadeBy" false))))
(DUse false (UseGroup ("driver" "source_closure") ((mem "noteMakers" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageCountInit" false) (mem "stageDump" false) (mem "stageExit" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "oneOf" false) (mem "lastValue" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "EntryTrust" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "testHelpText" false) (mem "Report" true))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "PolicySource" true))))
(DUse false (UseGroup ("tools" "repl") ((mem "initSession" false) (mem "judgeReplProject" false) (mem "replLoop" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "repl_vm") ((mem "openHost" false) (mem "newSession" false) (mem "sessionLoop" false))))
(DUse false (UseGroup ("tools" "lsp") ((mem "runServer" false))))
(DUse false (UseGroup ("tools" "mcp") ((mem "runMcpServer" false))))
(DUse false (UseGroup ("tools" "index_maker") ((mem "indexMadeBy" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "docHelpText" false))))
(DUse false (UseGroup ("tools" "codemod") ((mem "codemodHelpText" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "lintHelpText" false))))
(DUse false (UseGroup ("tools" "probe_group") ((mem "runGroupBuildCmd" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "checkPolicyHelpText" false) (mem "manifestHelpText" false))))
(DTypeSig false "medakaVersionString" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "medakaVersionString" (PWild) (EBlock (DoLet false false (PVar "commit") (EApp (EVar "buildCommit") (ELit LUnit))) (DoLet false false (PVar "date") (EApp (EVar "buildDate") (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "commit") (ELit (LString ""))) (EBinOp "==" (EVar "date") (ELit (LString "")))) (EBinOp "++" (ELit (LString "medaka ")) (EVar "medakaVersion")) (EIf (EBinOp "==" (EVar "commit") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " (built "))) (EApp (EVar "$core.display") (EVar "date"))) (ELit (LString ")"))) (EIf (EBinOp "==" (EVar "date") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ", built "))) (EApp (EVar "$core.display") (EVar "date"))) (ELit (LString ")")))))))))
(DTypeSig false "printVersion" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printVersion" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "medakaVersionString") (ELit LUnit))))
(DTypeSig false "main" (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))
(DFunDef false "main" () (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMITTER_MODE"))) (arm (PCon "Some" (PLit (LString "1"))) () (EApp (EVar "runEmitter") (ELit LUnit))) (arm PWild () (EApp (EVar "runNamedVerb") (ELit LUnit)))))
(DTypeSig false "runNamedVerb" (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runNamedVerb" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "stageCountInit") (ELit LUnit))) (DoLet false false (PVar "sources") (EApp (EVar "buildSources") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "checkSourceStaleness") (EVar "sources")) (EApp (EVar "args") (ELit LUnit)))) (DoExpr (EIf (EBinOp "==" (EVar "sources") (EVar "MatchingSources")) (EApp (EApp (EVar "noteMakers") (EListLit (EVar "indexMadeBy") (EVar "checkMadeBy"))) (EApp (EVar "buildFingerprint") (ELit LUnit))) (ELit LUnit))) (DoExpr (EApp (EVar "runCli") (EVar "sources"))) (DoExpr (EApp (EVar "stageDump") (ELit LUnit)))))
(DTypeSig false "runCli" (TyFun (TyCon "BuildSources") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runCli" ((PVar "sources")) (EMatch (EApp (EVar "args") (ELit LUnit)) (arm (PList) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "help")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "--help")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "-h")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "--version")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "-v")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "version")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "check")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "checkHelpText")) (EVar "runCheckCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "fmt")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "fmtHelpText")) (EVar "runFmtCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "new")) (PVar "rest")) () (EApp (EVar "runNewCmd") (EVar "rest"))) (arm (PCons (PLit (LString "fetch")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "fetchHelpText")) (EVar "runFetchCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "add")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "addHelpText")) (EVar "runAddCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "build")) (PVar "rest")) () (EApp (EVar "runBuildCmd") (EVar "rest"))) (arm (PCons (PLit (LString "regions")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "regionsHelpText")) (EVar "runRegionsCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "run")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "runHelpText")) (EApp (EVar "runRunCmd") (EBinOp "==" (EVar "sources") (EVar "MatchingSources")))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--vm-probe")) (PVar "rest"))) () (EApp (EApp (EVar "runVmProbeCmd") (EBinOp "==" (EVar "sources") (EVar "MatchingSources"))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--group-probe")) (PVar "rest"))) () (EApp (EVar "runGroupBuildCmd") (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--held")) (PCons (PVar "file") (PCons (PVar "text") (PVar "rest"))))) () (EApp (EApp (EVar "runTestCmd") (EApp (EVar "Some") (ERecordCreate "PolicySource" ((fa "psFile" (EVar "file")) (fa "psText" (EVar "text")))))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "testHelpText")) (EApp (EVar "runTestCmd") (EVar "None"))) (EVar "rest"))) (arm (PCons (PLit (LString "snapshot")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "snapshotHelpText")) (EVar "runSnapshotCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "doc")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "docHelpText")) (EVar "runDocCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "docs")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "docsHelpText")) (EVar "runDocsCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "lint")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "lintHelpText")) (EVar "runLintCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "codemod")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "codemodHelpText")) (EVar "runCodemodCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "check-policy")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "checkPolicyHelpText")) (EVar "runCheckPolicyCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "manifest")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "manifestHelpText")) (EVar "runManifestCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "gate")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "gateHelpText")) (EVar "runGateCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "interface")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "interfaceHelpText")) (EVar "runInterfaceCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "repl")) (PVar "rest")) () (EApp (EVar "runReplCmd") (EVar "rest"))) (arm (PCons (PLit (LString "lsp")) (PVar "rest")) () (EApp (EVar "runLspCmd") (EVar "rest"))) (arm (PCons (PLit (LString "mcp")) (PVar "rest")) () (EApp (EVar "runMcpCmd") (EVar "rest"))) (arm (PCons (PVar "sub") PWild) () (EApp (EVar "unknownSubcommand") (EVar "sub")))))
(DTypeSig false "dispatchSub" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))
(DFunDef false "dispatchSub" ((PVar "help") PWild (PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EVar "help"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "dispatchSub" ((PVar "help") PWild (PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EVar "help"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "dispatchSub" (PWild (PVar "run") (PVar "rest")) (EApp (EVar "run") (EVar "rest")))
(DTypeSig false "usage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "usage" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka. A functional language compiler\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka                    Show this message\n")) (ELit (LString "  medaka run [--json] [--allow-internal] [--release] [--engine eval|vm] <file.mdk | -> [args...]   Type-check and run a program\n")) (ELit (LString "  medaka build <file.mdk> [-o <out>] [--keep-ir]  Compile to a native binary (LLVM + clang)\n")) (ELit (LString "  medaka regions <file.mdk> [-- <argument>...]  Choose a program's region sites from runs of it, for `build` to place\n")) (ELit (LString "  medaka check [--json | --types | --quiet] [--allow-internal] <file.mdk | dir>...    Type-check without running (--json takes one file)\n")) (ELit (LString "  medaka test [--native | --engines eval,native,wasm,vm] [--filter <substring>] [--seed <n>] [--cases <n>] [file.mdk]    Run doctests + prop tests (--native runs doctests through a compiled native binary INSTEAD of the interpreter; --engines runs the listed set, exit is the AND; wasm needs MEDAKA_WASM_EMITTER, wasm-tools and node)\n")) (ELit (LString "  medaka docs [<topic>]     Look up Medaka's own documentation: a library name, a module, a page, a diagnostic code, or words to search for\n")) (ELit (LString "  medaka doc <file.mdk>     Generate Markdown documentation from your file's comments (one file; required)\n")) (ELit (LString "  medaka lint [paths...]    Lint files/dirs (style rules; --fix, --cache, --disable/--only/--deny=<rules,...>)\n")) (ELit (LString "  medaka codemod <name> [flags] [paths...]  Apply a named source-preserving AST transform (--write/--stdout)\n")) (ELit (LString "  medaka snapshot [--check|--new|--bless] [paths...]  Per-stage snapshot tests (--out <dir>, --stages <a,b,..>)\n")) (ELit (LString "  medaka fmt [paths...]     Report unformatted files (default; use --write to rewrite in place)\n")) (ELit (LString "  medaka new <name>         Scaffold a new project directory\n")) (ELit (LString "  medaka fetch [<path>]     Fetch the git dependencies of a project into the package cache\n")) (ELit (LString "  medaka add <url>[@<ref>]  Pin a git dependency in the project's medaka.toml and fetch it\n")) (ELit (LString "  medaka repl               Start an interactive REPL (reads stdin until EOF or :quit)\n")) (ELit (LString "  medaka lsp                Run the language server over stdio\n")) (ELit (LString "  medaka mcp                Run the MCP server over stdio (JSON-RPC for agents)\n")) (ELit (LString "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name] [--target <profile>]  Check a plugin's inferred effects against a policy\n")) (ELit (LString "  medaka manifest <file.mdk> [--fn name] [--target <profile>]  Emit the verified capability manifest as TOML\n")) (ELit (LString "  medaka gate list [<selector>...] [--json]  Query the gate registry (test/gates.toml)\n")) (ELit (LString "  medaka gate run [<selector>...] [--dry-run]  Run the selected gates\n")) (ELit (LString "  medaka interface write|verify <module.mdk>, show <file.mdki>  Write, show or verify the prelude interface file\n")) (ELit (LString "  medaka help               Show this message\n")) (ELit (LString "  medaka --version          Show the compiler version\n"))))))
(DTypeSig false "unknownSubcommand" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "unknownSubcommand" ((PVar "sub")) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka: unknown subcommand `")) (EApp (EVar "$core.display") (EVar "sub"))) (ELit (LString "`; run `medaka help` for the list of subcommands")))))
(DTypeSig false "runFetchCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFetchCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "fetchArgSpec")) (EVar "argv"))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "code") (EApp (EApp (EVar "runFetch") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))
(DTypeSig false "runAddCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runAddCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "addArgSpec")) (EVar "argv"))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "code") (EApp (EApp (EVar "runAdd") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))
(DTypeSig false "replArgSpec" (TyCon "ArgSpec"))
(DFunDef false "replArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "repl"))) (EListLit (EApp (EApp (EApp (EVar "oneOf") (EListLit (ELit (LString "--engine")))) (EListLit (ELit (LString "eval")) (ELit (LString "vm")))) (ELit (LString "evaluation engine (default: vm)"))))))
(DTypeSig false "replUsageLine" (TyCon "String"))
(DFunDef false "replUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka repl — Start the interactive REPL\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka repl     Start an interactive session that reads expressions\n")) (ELit (LString "                 from stdin, evaluates them, and prints results until\n")) (ELit (LString "                 stdin closes (EOF) or you enter :quit.\n")) (ELit (LString "\n")) (ELit (LString "Options:\n")) (ELit (LString "  --engine eval|vm   evaluation engine (default: vm). `eval` walks the\n")) (ELit (LString "                     tree and calls nothing that reaches a file, the\n")) (ELit (LString "                     environment or a process: a call of one ends the\n")) (ELit (LString "                     session\n")) (ELit (LString "\n")) (ELit (LString "Inputs run on this machine. A `[target] profile` of the project's medaka.toml\n")) (ELit (LString "is not applied to them, and the session says so when it starts.\n")))))
(DTypeSig false "judgeReplCwd" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust"))))
(DFunDef false "judgeReplCwd" ((PVar "stdlibDir")) (EApp (EVar "orExit") (EApp (EVar "judgeReplProject") (EVar "stdlibDir"))))
(DTypeSig false "runReplCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runReplCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "replUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runReplCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "replUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runReplCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "replArgSpec")) (EVar "argv"))) (DoExpr (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "startRepl") (EBinOp "/=" (EApp (EApp (EVar "lastValue") (ELit (LString "--engine"))) (EVar "a")) (EApp (EVar "Some") (ELit (LString "eval")))))) (arm (PCons (PVar "stray") PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "replArgSpec")) (EVar "stray")))) (DoExpr (EApp (EVar "dieMsg") (EVar "replUsageLine")))))))))
(DTypeSig false "startRepl" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "startRepl" ((PVar "session")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "trusted") (EApp (EVar "judgeReplCwd") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "profile")) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "The project's target profile `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "` is not applied here: an input may use what the target does not serve.")))))) (EApp (EVar "toList") (EUnOp "!" (EVar "selectedProfile"))))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib"))))) (ELam ((PVar "prelude")) (ELet false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (ELet false (PVar "preludeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "initSession") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "trusted")) (ELet false PWild (EApp (EApp (EVar "takeShippedPrelude") (EVar "unstaged")) (EVar "prelude")) (EIf (EVar "session") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "openHost") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EVar "prelude")) (EVar "trusted"))) (ELam ((PVar "host")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "newSession") (EVar "host"))) (ELam ((PVar "opened")) (EApp (EVar "Ok") (EApp (EApp (EVar "sessionLoop") (EVar "host")) (EVar "opened"))))))) (EApp (EVar "Ok") (EApp (EVar "replLoop") (ELit LUnit))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "lspArgSpec" (TyCon "ArgSpec"))
(DFunDef false "lspArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "lsp"))) (EListLit)))
(DTypeSig false "lspUsageLine" (TyCon "String"))
(DFunDef false "lspUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka lsp — Run the Language Server Protocol server over stdio\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka lsp     Start the server; it reads JSON-RPC requests from stdin\n")) (ELit (LString "                 and writes responses to stdout until stdin closes (EOF).\n")) (ELit (LString "                 This is the normal, correct behavior for an LSP stdio\n")) (ELit (LString "                 server — it is not supposed to be interactive.\n")))))
(DTypeSig false "runLspCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLspCmd" ((PList)) (EApp (EVar "runLspServerFromEnv") (ELit LUnit)))
(DFunDef false "runLspCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "lspUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runLspCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "lspUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runLspCmd" ((PCons (PVar "bad") PWild)) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "lspArgSpec")) (EVar "bad")))) (DoExpr (EApp (EVar "dieMsg") (EVar "lspUsageLine")))))
(DTypeSig false "runLspServerFromEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLspServerFromEnv" (PWild) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EVar "Ok") (EApp (EApp (EVar "runServer") (EVar "prelude")) (EVar "medakaVersion"))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "mcpArgSpec" (TyCon "ArgSpec"))
(DFunDef false "mcpArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "mcp"))) (EListLit)))
(DTypeSig false "mcpUsageLine" (TyCon "String"))
(DFunDef false "mcpUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka mcp — Run the MCP server over stdio (JSON-RPC for agents)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka mcp     Start the server; it reads JSON-RPC requests from stdin\n")) (ELit (LString "                 and writes responses to stdout until stdin closes (EOF).\n")) (ELit (LString "                 This is the normal, correct behavior for an MCP stdio\n")) (ELit (LString "                 server — it is not supposed to be interactive.\n")))))
(DTypeSig false "runMcpCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runMcpCmd" ((PList)) (EApp (EVar "runMcpServerFromEnv") (ELit LUnit)))
(DFunDef false "runMcpCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "mcpUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runMcpCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "mcpUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runMcpCmd" ((PCons (PVar "bad") PWild)) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "mcpArgSpec")) (EVar "bad")))) (DoExpr (EApp (EVar "dieMsg") (EVar "mcpUsageLine")))))
(DTypeSig false "runMcpServerFromEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runMcpServerFromEnv" (PWild) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "runMcpServer") (EVar "prelude")) (EVar "buildSources")) (EVar "medakaVersion"))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "staleness_guard") ((mem "buildSources" false) (mem "checkSourceStaleness" false))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("tools" "check_verb") ((mem "checkHelpText" false) (mem "runCheckCmd" false))))
(DUse false (UseGroup ("tools" "fmt_verb") ((mem "fmtHelpText" false) (mem "runFmtCmd" false))))
(DUse false (UseGroup ("tools" "codemod_verb") ((mem "runCodemodCmd" false))))
(DUse false (UseGroup ("tools" "build_verb") ((mem "runBuildCmd" false))))
(DUse false (UseGroup ("tools" "test_verb") ((mem "runTestCmd" false))))
(DUse false (UseGroup ("tools" "doc_verb") ((mem "runDocCmd" false))))
(DUse false (UseGroup ("tools" "docs_cmd") ((mem "docsHelpText" false) (mem "runDocsCmd" false))))
(DUse false (UseGroup ("tools" "policy_verb") ((mem "runCheckPolicyCmd" false) (mem "runManifestCmd" false))))
(DUse false (UseGroup ("tools" "lint_verb") ((mem "runLintCmd" false))))
(DUse false (UseGroup ("tools" "snapshot_verb") ((mem "snapshotHelpText" false) (mem "runSnapshotCmd" false))))
(DUse false (UseGroup ("tools" "run_cmd") ((mem "runRunCmd" false) (mem "runHelpText" false) (mem "runVmProbeCmd" false))))
(DUse false (UseGroup ("tools" "emitter_cmd") ((mem "runEmitter" false))))
(DUse false (UseGroup ("driver" "version") ((mem "medakaVersion" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "takeShippedPrelude" false) (mem "flushStaleNoticeProse" false) (mem "dieMsg" false) (mem "orExit" false) (mem "loadCheckPrelude" false) (mem "unstaged" false))))
(DUse false (UseGroup ("tools" "gate_cmd") ((mem "gateHelpText" false) (mem "runGateCmd" false))))
(DUse false (UseGroup ("tools" "interface_cmd") ((mem "interfaceHelpText" false) (mem "runInterfaceCmd" false))))
(DUse false (UseGroup ("tools" "new_cmd") ((mem "runNewCmd" false))))
(DUse false (UseGroup ("tools" "fetch_cmd") ((mem "runFetch" false) (mem "fetchHelpText" false) (mem "fetchArgSpec" false))))
(DUse false (UseGroup ("tools" "add_cmd") ((mem "runAdd" false) (mem "addHelpText" false) (mem "addArgSpec" false))))
(DUse false (UseGroup ("tools" "regions_cmd") ((mem "regionsHelpText" false))))
(DUse false (UseGroup ("tools" "regions_verb") ((mem "runRegionsCmd" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "module_store") ((mem "checkMadeBy" false))))
(DUse false (UseGroup ("driver" "source_closure") ((mem "noteMakers" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageCountInit" false) (mem "stageDump" false) (mem "stageExit" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "oneOf" false) (mem "lastValue" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "EntryTrust" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "testHelpText" false) (mem "Report" true))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "PolicySource" true))))
(DUse false (UseGroup ("tools" "repl") ((mem "initSession" false) (mem "judgeReplProject" false) (mem "replLoop" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "repl_vm") ((mem "openHost" false) (mem "newSession" false) (mem "sessionLoop" false))))
(DUse false (UseGroup ("tools" "lsp") ((mem "runServer" false))))
(DUse false (UseGroup ("tools" "mcp") ((mem "runMcpServer" false))))
(DUse false (UseGroup ("tools" "index_maker") ((mem "indexMadeBy" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "docHelpText" false))))
(DUse false (UseGroup ("tools" "codemod") ((mem "codemodHelpText" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "lintHelpText" false))))
(DUse false (UseGroup ("tools" "probe_group") ((mem "runGroupBuildCmd" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "checkPolicyHelpText" false) (mem "manifestHelpText" false))))
(DTypeSig false "medakaVersionString" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "medakaVersionString" (PWild) (EBlock (DoLet false false (PVar "commit") (EApp (EVar "buildCommit") (ELit LUnit))) (DoLet false false (PVar "date") (EApp (EVar "buildDate") (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "commit") (ELit (LString ""))) (EBinOp "==" (EVar "date") (ELit (LString "")))) (EBinOp "++" (ELit (LString "medaka ")) (EVar "medakaVersion")) (EIf (EBinOp "==" (EVar "commit") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " (built "))) (EApp (EVar "$core.display") (EVar "date"))) (ELit (LString ")"))) (EIf (EBinOp "==" (EVar "date") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ", built "))) (EApp (EVar "$core.display") (EVar "date"))) (ELit (LString ")")))))))))
(DTypeSig false "printVersion" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printVersion" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "medakaVersionString") (ELit LUnit))))
(DTypeSig false "main" (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))
(DFunDef false "main" () (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMITTER_MODE"))) (arm (PCon "Some" (PLit (LString "1"))) () (EApp (EVar "runEmitter") (ELit LUnit))) (arm PWild () (EApp (EVar "runNamedVerb") (ELit LUnit)))))
(DTypeSig false "runNamedVerb" (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runNamedVerb" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "stageCountInit") (ELit LUnit))) (DoLet false false (PVar "sources") (EApp (EVar "buildSources") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "checkSourceStaleness") (EVar "sources")) (EApp (EVar "args") (ELit LUnit)))) (DoExpr (EIf (EBinOp "==" (EVar "sources") (EVar "MatchingSources")) (EApp (EApp (EVar "noteMakers") (EListLit (EVar "indexMadeBy") (EVar "checkMadeBy"))) (EApp (EVar "buildFingerprint") (ELit LUnit))) (ELit LUnit))) (DoExpr (EApp (EVar "runCli") (EVar "sources"))) (DoExpr (EApp (EVar "stageDump") (ELit LUnit)))))
(DTypeSig false "runCli" (TyFun (TyCon "BuildSources") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runCli" ((PVar "sources")) (EMatch (EApp (EVar "args") (ELit LUnit)) (arm (PList) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "help")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "--help")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "-h")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "--version")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "-v")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "version")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "check")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "checkHelpText")) (EVar "runCheckCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "fmt")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "fmtHelpText")) (EVar "runFmtCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "new")) (PVar "rest")) () (EApp (EVar "runNewCmd") (EVar "rest"))) (arm (PCons (PLit (LString "fetch")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "fetchHelpText")) (EVar "runFetchCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "add")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "addHelpText")) (EVar "runAddCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "build")) (PVar "rest")) () (EApp (EVar "runBuildCmd") (EVar "rest"))) (arm (PCons (PLit (LString "regions")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "regionsHelpText")) (EVar "runRegionsCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "run")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "runHelpText")) (EApp (EVar "runRunCmd") (EBinOp "==" (EVar "sources") (EVar "MatchingSources")))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--vm-probe")) (PVar "rest"))) () (EApp (EApp (EVar "runVmProbeCmd") (EBinOp "==" (EVar "sources") (EVar "MatchingSources"))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--group-probe")) (PVar "rest"))) () (EApp (EVar "runGroupBuildCmd") (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--held")) (PCons (PVar "file") (PCons (PVar "text") (PVar "rest"))))) () (EApp (EApp (EVar "runTestCmd") (EApp (EVar "Some") (ERecordCreate "PolicySource" ((fa "psFile" (EVar "file")) (fa "psText" (EVar "text")))))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "testHelpText")) (EApp (EVar "runTestCmd") (EVar "None"))) (EVar "rest"))) (arm (PCons (PLit (LString "snapshot")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "snapshotHelpText")) (EVar "runSnapshotCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "doc")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "docHelpText")) (EVar "runDocCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "docs")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "docsHelpText")) (EVar "runDocsCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "lint")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "lintHelpText")) (EVar "runLintCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "codemod")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "codemodHelpText")) (EVar "runCodemodCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "check-policy")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "checkPolicyHelpText")) (EVar "runCheckPolicyCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "manifest")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "manifestHelpText")) (EVar "runManifestCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "gate")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "gateHelpText")) (EVar "runGateCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "interface")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "interfaceHelpText")) (EVar "runInterfaceCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "repl")) (PVar "rest")) () (EApp (EVar "runReplCmd") (EVar "rest"))) (arm (PCons (PLit (LString "lsp")) (PVar "rest")) () (EApp (EVar "runLspCmd") (EVar "rest"))) (arm (PCons (PLit (LString "mcp")) (PVar "rest")) () (EApp (EVar "runMcpCmd") (EVar "rest"))) (arm (PCons (PVar "sub") PWild) () (EApp (EVar "unknownSubcommand") (EMethodRef "sub")))))
(DTypeSig false "dispatchSub" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))
(DFunDef false "dispatchSub" ((PVar "help") PWild (PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EVar "help"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "dispatchSub" ((PVar "help") PWild (PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EVar "help"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "dispatchSub" (PWild (PVar "run") (PVar "rest")) (EApp (EVar "run") (EVar "rest")))
(DTypeSig false "usage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "usage" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka. A functional language compiler\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka                    Show this message\n")) (ELit (LString "  medaka run [--json] [--allow-internal] [--release] [--engine eval|vm] <file.mdk | -> [args...]   Type-check and run a program\n")) (ELit (LString "  medaka build <file.mdk> [-o <out>] [--keep-ir]  Compile to a native binary (LLVM + clang)\n")) (ELit (LString "  medaka regions <file.mdk> [-- <argument>...]  Choose a program's region sites from runs of it, for `build` to place\n")) (ELit (LString "  medaka check [--json | --types | --quiet] [--allow-internal] <file.mdk | dir>...    Type-check without running (--json takes one file)\n")) (ELit (LString "  medaka test [--native | --engines eval,native,wasm,vm] [--filter <substring>] [--seed <n>] [--cases <n>] [file.mdk]    Run doctests + prop tests (--native runs doctests through a compiled native binary INSTEAD of the interpreter; --engines runs the listed set, exit is the AND; wasm needs MEDAKA_WASM_EMITTER, wasm-tools and node)\n")) (ELit (LString "  medaka docs [<topic>]     Look up Medaka's own documentation: a library name, a module, a page, a diagnostic code, or words to search for\n")) (ELit (LString "  medaka doc <file.mdk>     Generate Markdown documentation from your file's comments (one file; required)\n")) (ELit (LString "  medaka lint [paths...]    Lint files/dirs (style rules; --fix, --cache, --disable/--only/--deny=<rules,...>)\n")) (ELit (LString "  medaka codemod <name> [flags] [paths...]  Apply a named source-preserving AST transform (--write/--stdout)\n")) (ELit (LString "  medaka snapshot [--check|--new|--bless] [paths...]  Per-stage snapshot tests (--out <dir>, --stages <a,b,..>)\n")) (ELit (LString "  medaka fmt [paths...]     Report unformatted files (default; use --write to rewrite in place)\n")) (ELit (LString "  medaka new <name>         Scaffold a new project directory\n")) (ELit (LString "  medaka fetch [<path>]     Fetch the git dependencies of a project into the package cache\n")) (ELit (LString "  medaka add <url>[@<ref>]  Pin a git dependency in the project's medaka.toml and fetch it\n")) (ELit (LString "  medaka repl               Start an interactive REPL (reads stdin until EOF or :quit)\n")) (ELit (LString "  medaka lsp                Run the language server over stdio\n")) (ELit (LString "  medaka mcp                Run the MCP server over stdio (JSON-RPC for agents)\n")) (ELit (LString "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name] [--target <profile>]  Check a plugin's inferred effects against a policy\n")) (ELit (LString "  medaka manifest <file.mdk> [--fn name] [--target <profile>]  Emit the verified capability manifest as TOML\n")) (ELit (LString "  medaka gate list [<selector>...] [--json]  Query the gate registry (test/gates.toml)\n")) (ELit (LString "  medaka gate run [<selector>...] [--dry-run]  Run the selected gates\n")) (ELit (LString "  medaka interface write|verify <module.mdk>, show <file.mdki>  Write, show or verify the prelude interface file\n")) (ELit (LString "  medaka help               Show this message\n")) (ELit (LString "  medaka --version          Show the compiler version\n"))))))
(DTypeSig false "unknownSubcommand" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "unknownSubcommand" ((PVar "sub")) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka: unknown subcommand `")) (EApp (EVar "$core.display") (EMethodRef "sub"))) (ELit (LString "`; run `medaka help` for the list of subcommands")))))
(DTypeSig false "runFetchCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFetchCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "fetchArgSpec")) (EVar "argv"))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "code") (EApp (EApp (EVar "runFetch") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))
(DTypeSig false "runAddCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runAddCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "addArgSpec")) (EVar "argv"))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "code") (EApp (EApp (EVar "runAdd") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))
(DTypeSig false "replArgSpec" (TyCon "ArgSpec"))
(DFunDef false "replArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "repl"))) (EListLit (EApp (EApp (EApp (EVar "oneOf") (EListLit (ELit (LString "--engine")))) (EListLit (ELit (LString "eval")) (ELit (LString "vm")))) (ELit (LString "evaluation engine (default: vm)"))))))
(DTypeSig false "replUsageLine" (TyCon "String"))
(DFunDef false "replUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka repl — Start the interactive REPL\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka repl     Start an interactive session that reads expressions\n")) (ELit (LString "                 from stdin, evaluates them, and prints results until\n")) (ELit (LString "                 stdin closes (EOF) or you enter :quit.\n")) (ELit (LString "\n")) (ELit (LString "Options:\n")) (ELit (LString "  --engine eval|vm   evaluation engine (default: vm). `eval` walks the\n")) (ELit (LString "                     tree and calls nothing that reaches a file, the\n")) (ELit (LString "                     environment or a process: a call of one ends the\n")) (ELit (LString "                     session\n")) (ELit (LString "\n")) (ELit (LString "Inputs run on this machine. A `[target] profile` of the project's medaka.toml\n")) (ELit (LString "is not applied to them, and the session says so when it starts.\n")))))
(DTypeSig false "judgeReplCwd" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust"))))
(DFunDef false "judgeReplCwd" ((PVar "stdlibDir")) (EApp (EVar "orExit") (EApp (EVar "judgeReplProject") (EVar "stdlibDir"))))
(DTypeSig false "runReplCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runReplCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "replUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runReplCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "replUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runReplCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "replArgSpec")) (EVar "argv"))) (DoExpr (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "startRepl") (EBinOp "/=" (EApp (EApp (EVar "lastValue") (ELit (LString "--engine"))) (EVar "a")) (EApp (EVar "Some") (ELit (LString "eval")))))) (arm (PCons (PVar "stray") PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "replArgSpec")) (EVar "stray")))) (DoExpr (EApp (EVar "dieMsg") (EVar "replUsageLine")))))))))
(DTypeSig false "startRepl" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "startRepl" ((PVar "session")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "trusted") (EApp (EVar "judgeReplCwd") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "profile")) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "The project's target profile `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "` is not applied here: an input may use what the target does not serve.")))))) (EApp (EMethodRef "toList") (EUnOp "!" (EVar "selectedProfile"))))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib"))))) (ELam ((PVar "prelude")) (ELet false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (ELet false (PVar "preludeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "initSession") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "trusted")) (ELet false PWild (EApp (EApp (EVar "takeShippedPrelude") (EVar "unstaged")) (EVar "prelude")) (EIf (EVar "session") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "openHost") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EVar "prelude")) (EVar "trusted"))) (ELam ((PVar "host")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "newSession") (EVar "host"))) (ELam ((PVar "opened")) (EApp (EVar "Ok") (EApp (EApp (EVar "sessionLoop") (EVar "host")) (EVar "opened"))))))) (EApp (EVar "Ok") (EApp (EVar "replLoop") (ELit LUnit))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "lspArgSpec" (TyCon "ArgSpec"))
(DFunDef false "lspArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "lsp"))) (EListLit)))
(DTypeSig false "lspUsageLine" (TyCon "String"))
(DFunDef false "lspUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka lsp — Run the Language Server Protocol server over stdio\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka lsp     Start the server; it reads JSON-RPC requests from stdin\n")) (ELit (LString "                 and writes responses to stdout until stdin closes (EOF).\n")) (ELit (LString "                 This is the normal, correct behavior for an LSP stdio\n")) (ELit (LString "                 server — it is not supposed to be interactive.\n")))))
(DTypeSig false "runLspCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLspCmd" ((PList)) (EApp (EVar "runLspServerFromEnv") (ELit LUnit)))
(DFunDef false "runLspCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "lspUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runLspCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "lspUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runLspCmd" ((PCons (PVar "bad") PWild)) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "lspArgSpec")) (EVar "bad")))) (DoExpr (EApp (EVar "dieMsg") (EVar "lspUsageLine")))))
(DTypeSig false "runLspServerFromEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLspServerFromEnv" (PWild) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EVar "Ok") (EApp (EApp (EVar "runServer") (EVar "prelude")) (EVar "medakaVersion"))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "mcpArgSpec" (TyCon "ArgSpec"))
(DFunDef false "mcpArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "mcp"))) (EListLit)))
(DTypeSig false "mcpUsageLine" (TyCon "String"))
(DFunDef false "mcpUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka mcp — Run the MCP server over stdio (JSON-RPC for agents)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka mcp     Start the server; it reads JSON-RPC requests from stdin\n")) (ELit (LString "                 and writes responses to stdout until stdin closes (EOF).\n")) (ELit (LString "                 This is the normal, correct behavior for an MCP stdio\n")) (ELit (LString "                 server — it is not supposed to be interactive.\n")))))
(DTypeSig false "runMcpCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runMcpCmd" ((PList)) (EApp (EVar "runMcpServerFromEnv") (ELit LUnit)))
(DFunDef false "runMcpCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "mcpUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runMcpCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "mcpUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runMcpCmd" ((PCons (PVar "bad") PWild)) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "mcpArgSpec")) (EVar "bad")))) (DoExpr (EApp (EVar "dieMsg") (EVar "mcpUsageLine")))))
(DTypeSig false "runMcpServerFromEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runMcpServerFromEnv" (PWild) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "runMcpServer") (EVar "prelude")) (EVar "buildSources")) (EVar "medakaVersion"))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
