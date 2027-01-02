# META
source_lines=265
stages=DESUGAR,MARK
# SOURCE
{- | `medaka gate`: its help text, `gate list`, and the choice of the subcommand.

   Each other subcommand is a module: gate_run, gate_verify, gate_explain, gate_reach, gate_ci
   and gate_balance.  The registry's schema and the selector language are in gate_registry.

   `gate run` is another way to start a gate script, and changes nothing the script asserts:
   it gives each gate a scratch directory, a timeout, its two output streams apart and a
   timing report.  For a gate of `kind = "native"`, which is a test module, it is the only
   way (docs/ops/GATE-REGISTRY-DESIGN.md). -}

import tools.gate_answer.{
  missingValueOverride, parseSelectors, registryPath, readRegistry, saidBy, emit
}
import tools.gate_run.{runRunCmdBody}
import tools.gate_verify.{verifyCmdBody}
import tools.gate_explain.{explainCmdBody}
import tools.gate_reach.{reachCmdBody}
import tools.gate_ci.{ciCmdBody}
import tools.gate_balance.{balCmdBody, budgetCmdBody}
import args.{
  ArgSpec,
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
  parseRegistry,
  parseShards,
  selectGates,
  renderJson,
  renderShardsJson,
  renderShards,
  renderNames,
  joinSpace,
}

import list.{takeWhile}
import support.util.{contains, joinWith}

export
gateHelpText : String
gateHelpText = stringConcat [
  "medaka gate — Query the gate registry (test/gates.toml)\n", "\n", "Usage:\n",
  "  medaka gate list    [<selector>...] [--json] [--registry <path>]\n",
  "  medaka gate list    --shards [--json] [--registry <path>]\n",
  "  medaka gate run     [<selector>...] [--dry-run] [--json] [--report <path>]\n",
  "                      [--timeout <secs>] [--jobs <n>] [--no-stale-check]\n",
  "                      [--registry <path>]\n",
  "  medaka gate verify  [--registry <path>]\n",
  "  medaka gate explain <path> [--prose] [--registry <path>]\n",
  "  medaka gate reach   [<changed-path>...] [--paths-from <file>] [--json]\n",
  "                      [--registry <path>] [--root <path>]\n",
  "  medaka gate ci      [--check] [--registry <path>] [--workflow <path>]\n",
  "  medaka gate balance [--check] [--registry <path>] [--baseline <path>]\n",
  "  medaka gate budget  [--registry <path>] [--baseline <path>]\n",
  "                      [--commit-message <text>]\n", "\n",
  "Selectors (conjunction — a gate must match all of them):\n",
  "  name:<glob>      gate name, e.g. name:diff_compiler_*\n",
  "  area:<glob>      semantic area, e.g. area:backend\n",
  "  project:<glob>   owning project, e.g. project:sqlite\n",
  "  tier:<glob>      a RUN of this gate: merge | nightly | ondemand, optionally\n",
  "                   /<mode> (the invocation delta, e.g. nightly/PERF_DEEP=1).\n",
  "                   A gate can have several; the glob matches a whole token or\n",
  "                   its tier part, so tier:nightly selects every mode.\n",
  "  <glob>           sugar for name:<glob>\n", "\n",
  "A selector matching zero gates is an error, not an empty list.\n", "\n",
  "  --json             list: the registry entries as JSON.\n",
  "  --shards           list: the ci.yml `gates` matrix rows, not the gates.\n",
  "                     run: the machine-readable run report as JSON.\n",
  "  --registry <path>  read this registry instead of <MEDAKA_ROOT>/test/gates.toml\n",
  "\n", "`gate balance` only:\n",
  "  --check            derive the assignment in memory and report whether the\n",
  "                     committed one matches it; write nothing\n",
  "  --baseline <path>  read this cost baseline instead of\n",
  "                     <MEDAKA_ROOT>/test/gate_cost_baseline.json\n", "\n",
  "`gate balance` CHOOSES each gate's `shard` row from the registry's own\n",
  "constraints plus the measured cost baseline, and rewrites the `shard = \"...\"`\n",
  "lines in test/gates.toml in place. A full_cores row is CLOSED: its members\n",
  "are declared by that [[shard]] row's `pinned_gates` and checked in both\n",
  "directions, so they are neither packed nor hand-assignable. A gate needing\n",
  "wasm-tools/node only lands on a\n",
  "row with wasm_arm = true, and a gate reading an oracle the `oracles` job\n",
  "builds only on a row with oracle_job = true, which starts after that job.\n",
  "It refuses rather than pack from a missing cost,\n",
  "and fails when the assignment it would emit misses its pole/floor budget.\n",
  "\n", "`gate run` only:\n",
  "  --dry-run          print the resolved invocation plan; execute nothing\n",
  "  --report <path>    write the per-gate timing report (JSON) to <path>\n",
  "  --timeout <secs>   override the per-gate fuse (default by `cost`:\n",
  "                     cheap 300s, medium 900s, heavy 3600s)\n",
  "  --jobs <n>         ACCEPTED BUT IGNORED — this runner is sequential; the\n",
  "                     value is recorded in the report.  Medaka has no\n",
  "                     concurrency primitive (stdlib/runtime.mdk has no\n",
  "                     fork/waitpid) and runCommand blocks.\n",
  "  --no-stale-check   skip the stale-oracle refusal (as NO_STALE_CHECK=1 does;\n",
  "                     it is also skipped whenever CI is set, on purpose)\n",
  "\n",
  "`gate run` reports each gate's RAW exit code and never normalizes polarity:\n",
  "diff_compiler_must_fail is healthy when RED ([G-MUST-FAIL]).\n", "\n",
  "`gate verify` is the drift gate: text-only, no build. Checks every gate\n",
  "candidate (test/preflight.sh's own candidate universe) is enrolled or\n",
  "explicitly listed as a non-gate tool, every entry's run/oracles/corpus\n",
  "targets exist, every entry is reachable by a selector, no two entries\n",
  "share a `name`, every entry's `cost` and `tiers` are well formed, and\n",
  "every merge-tier entry names something it reads, and every entry names\n",
  "the files its gate can be seen to read.\n",
  "Exits nonzero on any violation. It checks the SHAPE of `tiers`, not\n",
  "whether it agrees with the workflows — that is\n",
  "test/diff_compiler_tier_drift.sh, which reads the workflow YAML.\n", "\n",
  "`gate ci` regenerates the marked GENERATED regions in\n",
  ".github/workflows/ci.yml — the matrix rows of the `gates` job and of\n",
  "the `gates-early` job, which does not wait for the oracles — from\n",
  "the registry's [[shard]] rows and every entry's `shard` field. Run it\n",
  "via `make gen-ci`.\n", "\n",
  "  --check            ci: compare only — compute the generated text and\n",
  "                     compare it IN MEMORY to the file on disk, writing\n",
  "                     nothing. Exit 0 when they agree, 1 with the first\n",
  "                     differing line when they do not. This is the drift\n",
  "                     check; regenerating first would heal an uncommitted\n",
  "                     hand-edit before any diff could see it, and diffing\n",
  "                     the whole file would also fire on an edit OUTSIDE\n",
  "                     the generated region.\n", "\n",
  "The named-gate steps in soundness/wasm are NOT\n",
  "generated — the registry cannot say which job runs which (see the\n",
  "`gate ci` section of compiler/tools/gate_ci.mdk).\n", "\n",
  "`gate explain <path>` is the reverse lookup: which entries select a\n",
  "changed path, and why. Two layers, printed with preflight's own prefixes:\n",
  "the registry-level POLICY (FULL on a blast-radius path; UNMAPPED + FULL on\n",
  "an unmatched non-prose path; UNMAPPED alone on prose; INLANG on a test\n",
  "module of the compiler, which `make test` runs), then, on GATE lines, the\n",
  "entries whose `sources` globs, `corpus` directories, `run` file or\n",
  "`oracles` probe name the path. A glob starting with `*`, `compiler/*` or\n",
  "`test/*` is whole-tree: it selects its gate, but the path stays UNMAPPED\n",
  "without another reason. A gate no pull request runs is on a NIGHTLY line.\n",
  "A bare token that is also a field value (name/area/project/tier/run) gets\n",
  "TOKEN lines.\n", "\n",
  "`gate explain --prose <path>` prints ONLY layer 1b's verdict, `PROSE` or\n",
  "`NONDOC`, and reads no registry. It exists so that\n",
  "test/diff_compiler_prose_classifier.sh can diff this classifier against\n",
  "the one .github/workflows/ci.yml's `detect` job runs (#2200).\n", "\n",
  "`gate reach <changed-path>...` is the project scoping of a pull request\n",
  "run and a merge-queue entry (#2179): which projects must run their gates\n",
  "for a diff touching those paths. A path under <project>/ selects that\n",
  "project, plus every project whose medaka.toml [dependencies] reaches it,\n",
  "plus the owning project of every gate whose `corpus` names a selected\n",
  "project. Any other path selects `compiler` and no library project. An\n",
  "empty list, an empty or absolute path, and a path that decides the\n",
  "scoping (.github/, test/gates.toml, test/preflight.sh) FAIL OPEN to every\n",
  "project.\n", "\n",
  "`gate budget` is #2180's governor: text-only, no build. Reds when (a) a\n",
  "schedulable gate has no cost baseline entry, (b) a gate's measured cost\n",
  "has eaten into the tolerance-adjusted timeout its declared `cost` class\n",
  "implies, (c) the projected pole/floor (the same number `gate balance\n",
  "--check` derives) exceeds S-4's budget, or (d) a baseline row names no\n",
  "gate the registry currently declares. Any violation may be accepted on\n",
  "purpose with a `Gate-Budget-Override: <token>` trailer on the commit\n",
  "message (there is no PR body in a merge_group run) — the failing gate\n",
  "prints the exact trailer to paste.\n", "\n",
  "  --commit-message <text>  budget: the commit message to scan for\n",
  "                     `Gate-Budget-Override:` trailers. Omit for none.\n"
]

data ListArgs = ListArgs {
  json : Bool,
  shards : Bool,
  registry : Option String,
  selectors : List String,
}

listArgSpec : ArgSpec
listArgSpec =
  withStrictDash
    (spec "gate list" [
      switch ["--json"] "emit machine-readable JSON",
      switch ["--shards"] "print each entry's shard placement",
      value ["--registry"] "PATH" "override the gate registry path",
    ])

listMissingValue : List (String, String)
listMissingValue = [("--registry", "medaka gate list: --registry needs a path")]

parseListArgs : List String -> Result String ListArgs
parseListArgs argv = match parse listArgSpec argv
  Err m => Err (missingValueOverride listArgSpec listMissingValue m)
  Ok a => Ok ListArgs {
    json = flag "--json" a,
    shards = flag "--shards" a,
    registry = flagValue "--registry" a,
    selectors = a.positionals,
  }

listOutput : List String -> <IO> Result String String
listOutput argv = do
  a <- parseListArgs argv
  sels <- saidBy "list" (parseSelectors a.selectors)
  let path = registryPath a.registry
  src <- readRegistry "list" path
  if a.shards then
    shardsOutput a.json a.selectors src
  else do
    gates <- saidBy "list" (parseRegistry src)
    selectionOutput a.json a.selectors (selectGates sels gates) path

-- `--shards` lists the rows of the matrix.  A selector picks gates, so one given here is an
-- error and not ignored.
shardsOutput : Bool -> List String -> String -> Result String String
shardsOutput isJson tokens src
  | not (isEmpty tokens) =
    Err
      "medaka gate list: --shards takes no selectors (got: \{joinSpace tokens})"
  | otherwise =
    map
      (shs => if isJson then renderShardsJson shs ++ "\n" else renderShards shs)
      (saidBy "list" (parseShards src))

-- A selector that picks no gate is an error, as in `gate run`.
selectionOutput : Bool ->
  List String ->
  List Gate ->
  String ->
  Result String String
selectionOutput _ tokens [] path
  | isEmpty tokens = Err "medaka gate list: \{path} contains no gates"
  | otherwise = Err "medaka gate list: no gates match: \{joinSpace tokens}"
selectionOutput isJson _ (g :: gs) _ =
  if isJson then
    Ok (renderJson (g :: gs) ++ "\n")
  else
    Ok (renderNames (g :: gs))

{- | `medaka gate <sub> …`. -}
export
runGateCmd : List String -> <IO> Unit
runGateCmd [] =
  emit
    (Err
      "usage: medaka gate <list|run|verify|explain|reach|ci|balance|budget> [<selector>...] [--json]")
-- What follows a `--` is a path, as `gate reach` reads it.
runGateCmd (sub :: rest)
  | contains sub subcommands && any asksHelp (takeWhile (/= "--") rest) =
    putStrLn gateHelpText
runGateCmd ("list" :: rest) = emit (listOutput rest)
runGateCmd ("run" :: rest) = runRunCmdBody rest
runGateCmd ("verify" :: rest) = verifyCmdBody rest
runGateCmd ("explain" :: rest) = explainCmdBody rest
runGateCmd ("reach" :: rest) = reachCmdBody rest
runGateCmd ("ci" :: rest) = ciCmdBody rest
runGateCmd ("balance" :: rest) = balCmdBody rest
runGateCmd ("budget" :: rest) = budgetCmdBody rest
runGateCmd (sub :: _) =
  emit
    (Err
      "medaka gate: unknown subcommand '\{sub}' (expected: \{joinWith ", " subcommands})")

subcommands : List String
subcommands =
  ["list", "run", "verify", "explain", "reach", "ci", "balance", "budget"]

asksHelp : String -> Bool
asksHelp token = token == "--help" || token == "-h"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "missingValueOverride" false) (mem "parseSelectors" false) (mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false))))
(DUse false (UseGroup ("tools" "gate_run") ((mem "runRunCmdBody" false))))
(DUse false (UseGroup ("tools" "gate_verify") ((mem "verifyCmdBody" false))))
(DUse false (UseGroup ("tools" "gate_explain") ((mem "explainCmdBody" false))))
(DUse false (UseGroup ("tools" "gate_reach") ((mem "reachCmdBody" false))))
(DUse false (UseGroup ("tools" "gate_ci") ((mem "ciCmdBody" false))))
(DUse false (UseGroup ("tools" "gate_balance") ((mem "balCmdBody" false) (mem "budgetCmdBody" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "parseRegistry" false) (mem "parseShards" false) (mem "selectGates" false) (mem "renderJson" false) (mem "renderShardsJson" false) (mem "renderShards" false) (mem "renderNames" false) (mem "joinSpace" false))))
(DUse false (UseGroup ("list") ((mem "takeWhile" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "joinWith" false))))
(DTypeSig true "gateHelpText" (TyCon "String"))
(DFunDef false "gateHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka gate — Query the gate registry (test/gates.toml)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka gate list    [<selector>...] [--json] [--registry <path>]\n")) (ELit (LString "  medaka gate list    --shards [--json] [--registry <path>]\n")) (ELit (LString "  medaka gate run     [<selector>...] [--dry-run] [--json] [--report <path>]\n")) (ELit (LString "                      [--timeout <secs>] [--jobs <n>] [--no-stale-check]\n")) (ELit (LString "                      [--registry <path>]\n")) (ELit (LString "  medaka gate verify  [--registry <path>]\n")) (ELit (LString "  medaka gate explain <path> [--prose] [--registry <path>]\n")) (ELit (LString "  medaka gate reach   [<changed-path>...] [--paths-from <file>] [--json]\n")) (ELit (LString "                      [--registry <path>] [--root <path>]\n")) (ELit (LString "  medaka gate ci      [--check] [--registry <path>] [--workflow <path>]\n")) (ELit (LString "  medaka gate balance [--check] [--registry <path>] [--baseline <path>]\n")) (ELit (LString "  medaka gate budget  [--registry <path>] [--baseline <path>]\n")) (ELit (LString "                      [--commit-message <text>]\n")) (ELit (LString "\n")) (ELit (LString "Selectors (conjunction — a gate must match all of them):\n")) (ELit (LString "  name:<glob>      gate name, e.g. name:diff_compiler_*\n")) (ELit (LString "  area:<glob>      semantic area, e.g. area:backend\n")) (ELit (LString "  project:<glob>   owning project, e.g. project:sqlite\n")) (ELit (LString "  tier:<glob>      a RUN of this gate: merge | nightly | ondemand, optionally\n")) (ELit (LString "                   /<mode> (the invocation delta, e.g. nightly/PERF_DEEP=1).\n")) (ELit (LString "                   A gate can have several; the glob matches a whole token or\n")) (ELit (LString "                   its tier part, so tier:nightly selects every mode.\n")) (ELit (LString "  <glob>           sugar for name:<glob>\n")) (ELit (LString "\n")) (ELit (LString "A selector matching zero gates is an error, not an empty list.\n")) (ELit (LString "\n")) (ELit (LString "  --json             list: the registry entries as JSON.\n")) (ELit (LString "  --shards           list: the ci.yml `gates` matrix rows, not the gates.\n")) (ELit (LString "                     run: the machine-readable run report as JSON.\n")) (ELit (LString "  --registry <path>  read this registry instead of <MEDAKA_ROOT>/test/gates.toml\n")) (ELit (LString "\n")) (ELit (LString "`gate balance` only:\n")) (ELit (LString "  --check            derive the assignment in memory and report whether the\n")) (ELit (LString "                     committed one matches it; write nothing\n")) (ELit (LString "  --baseline <path>  read this cost baseline instead of\n")) (ELit (LString "                     <MEDAKA_ROOT>/test/gate_cost_baseline.json\n")) (ELit (LString "\n")) (ELit (LString "`gate balance` CHOOSES each gate's `shard` row from the registry's own\n")) (ELit (LString "constraints plus the measured cost baseline, and rewrites the `shard = \"...\"`\n")) (ELit (LString "lines in test/gates.toml in place. A full_cores row is CLOSED: its members\n")) (ELit (LString "are declared by that [[shard]] row's `pinned_gates` and checked in both\n")) (ELit (LString "directions, so they are neither packed nor hand-assignable. A gate needing\n")) (ELit (LString "wasm-tools/node only lands on a\n")) (ELit (LString "row with wasm_arm = true, and a gate reading an oracle the `oracles` job\n")) (ELit (LString "builds only on a row with oracle_job = true, which starts after that job.\n")) (ELit (LString "It refuses rather than pack from a missing cost,\n")) (ELit (LString "and fails when the assignment it would emit misses its pole/floor budget.\n")) (ELit (LString "\n")) (ELit (LString "`gate run` only:\n")) (ELit (LString "  --dry-run          print the resolved invocation plan; execute nothing\n")) (ELit (LString "  --report <path>    write the per-gate timing report (JSON) to <path>\n")) (ELit (LString "  --timeout <secs>   override the per-gate fuse (default by `cost`:\n")) (ELit (LString "                     cheap 300s, medium 900s, heavy 3600s)\n")) (ELit (LString "  --jobs <n>         ACCEPTED BUT IGNORED — this runner is sequential; the\n")) (ELit (LString "                     value is recorded in the report.  Medaka has no\n")) (ELit (LString "                     concurrency primitive (stdlib/runtime.mdk has no\n")) (ELit (LString "                     fork/waitpid) and runCommand blocks.\n")) (ELit (LString "  --no-stale-check   skip the stale-oracle refusal (as NO_STALE_CHECK=1 does;\n")) (ELit (LString "                     it is also skipped whenever CI is set, on purpose)\n")) (ELit (LString "\n")) (ELit (LString "`gate run` reports each gate's RAW exit code and never normalizes polarity:\n")) (ELit (LString "diff_compiler_must_fail is healthy when RED ([G-MUST-FAIL]).\n")) (ELit (LString "\n")) (ELit (LString "`gate verify` is the drift gate: text-only, no build. Checks every gate\n")) (ELit (LString "candidate (test/preflight.sh's own candidate universe) is enrolled or\n")) (ELit (LString "explicitly listed as a non-gate tool, every entry's run/oracles/corpus\n")) (ELit (LString "targets exist, every entry is reachable by a selector, no two entries\n")) (ELit (LString "share a `name`, every entry's `cost` and `tiers` are well formed, and\n")) (ELit (LString "every merge-tier entry names something it reads, and every entry names\n")) (ELit (LString "the files its gate can be seen to read.\n")) (ELit (LString "Exits nonzero on any violation. It checks the SHAPE of `tiers`, not\n")) (ELit (LString "whether it agrees with the workflows — that is\n")) (ELit (LString "test/diff_compiler_tier_drift.sh, which reads the workflow YAML.\n")) (ELit (LString "\n")) (ELit (LString "`gate ci` regenerates the marked GENERATED regions in\n")) (ELit (LString ".github/workflows/ci.yml — the matrix rows of the `gates` job and of\n")) (ELit (LString "the `gates-early` job, which does not wait for the oracles — from\n")) (ELit (LString "the registry's [[shard]] rows and every entry's `shard` field. Run it\n")) (ELit (LString "via `make gen-ci`.\n")) (ELit (LString "\n")) (ELit (LString "  --check            ci: compare only — compute the generated text and\n")) (ELit (LString "                     compare it IN MEMORY to the file on disk, writing\n")) (ELit (LString "                     nothing. Exit 0 when they agree, 1 with the first\n")) (ELit (LString "                     differing line when they do not. This is the drift\n")) (ELit (LString "                     check; regenerating first would heal an uncommitted\n")) (ELit (LString "                     hand-edit before any diff could see it, and diffing\n")) (ELit (LString "                     the whole file would also fire on an edit OUTSIDE\n")) (ELit (LString "                     the generated region.\n")) (ELit (LString "\n")) (ELit (LString "The named-gate steps in soundness/wasm are NOT\n")) (ELit (LString "generated — the registry cannot say which job runs which (see the\n")) (ELit (LString "`gate ci` section of compiler/tools/gate_ci.mdk).\n")) (ELit (LString "\n")) (ELit (LString "`gate explain <path>` is the reverse lookup: which entries select a\n")) (ELit (LString "changed path, and why. Two layers, printed with preflight's own prefixes:\n")) (ELit (LString "the registry-level POLICY (FULL on a blast-radius path; UNMAPPED + FULL on\n")) (ELit (LString "an unmatched non-prose path; UNMAPPED alone on prose; INLANG on a test\n")) (ELit (LString "module of the compiler, which `make test` runs), then, on GATE lines, the\n")) (ELit (LString "entries whose `sources` globs, `corpus` directories, `run` file or\n")) (ELit (LString "`oracles` probe name the path. A glob starting with `*`, `compiler/*` or\n")) (ELit (LString "`test/*` is whole-tree: it selects its gate, but the path stays UNMAPPED\n")) (ELit (LString "without another reason. A gate no pull request runs is on a NIGHTLY line.\n")) (ELit (LString "A bare token that is also a field value (name/area/project/tier/run) gets\n")) (ELit (LString "TOKEN lines.\n")) (ELit (LString "\n")) (ELit (LString "`gate explain --prose <path>` prints ONLY layer 1b's verdict, `PROSE` or\n")) (ELit (LString "`NONDOC`, and reads no registry. It exists so that\n")) (ELit (LString "test/diff_compiler_prose_classifier.sh can diff this classifier against\n")) (ELit (LString "the one .github/workflows/ci.yml's `detect` job runs (#2200).\n")) (ELit (LString "\n")) (ELit (LString "`gate reach <changed-path>...` is the project scoping of a pull request\n")) (ELit (LString "run and a merge-queue entry (#2179): which projects must run their gates\n")) (ELit (LString "for a diff touching those paths. A path under <project>/ selects that\n")) (ELit (LString "project, plus every project whose medaka.toml [dependencies] reaches it,\n")) (ELit (LString "plus the owning project of every gate whose `corpus` names a selected\n")) (ELit (LString "project. Any other path selects `compiler` and no library project. An\n")) (ELit (LString "empty list, an empty or absolute path, and a path that decides the\n")) (ELit (LString "scoping (.github/, test/gates.toml, test/preflight.sh) FAIL OPEN to every\n")) (ELit (LString "project.\n")) (ELit (LString "\n")) (ELit (LString "`gate budget` is #2180's governor: text-only, no build. Reds when (a) a\n")) (ELit (LString "schedulable gate has no cost baseline entry, (b) a gate's measured cost\n")) (ELit (LString "has eaten into the tolerance-adjusted timeout its declared `cost` class\n")) (ELit (LString "implies, (c) the projected pole/floor (the same number `gate balance\n")) (ELit (LString "--check` derives) exceeds S-4's budget, or (d) a baseline row names no\n")) (ELit (LString "gate the registry currently declares. Any violation may be accepted on\n")) (ELit (LString "purpose with a `Gate-Budget-Override: <token>` trailer on the commit\n")) (ELit (LString "message (there is no PR body in a merge_group run) — the failing gate\n")) (ELit (LString "prints the exact trailer to paste.\n")) (ELit (LString "\n")) (ELit (LString "  --commit-message <text>  budget: the commit message to scan for\n")) (ELit (LString "                     `Gate-Budget-Override:` trailers. Omit for none.\n")))))
(DData Private "ListArgs" () ((variant "ListArgs" (ConNamed (field "json" (TyCon "Bool")) (field "shards" (TyCon "Bool")) (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "selectors" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "listArgSpec" (TyCon "ArgSpec"))
(DFunDef false "listArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate list"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit machine-readable JSON"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--shards")))) (ELit (LString "print each entry's shard placement"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path")))))))
(DTypeSig false "listMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "listMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate list: --registry needs a path")))))
(DTypeSig false "parseListArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ListArgs"))))
(DFunDef false "parseListArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "listArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "listArgSpec")) (EVar "listMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (ERecordCreate "ListArgs" ((fa "json" (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (fa "shards" (EApp (EApp (EVar "flag") (ELit (LString "--shards"))) (EVar "a"))) (fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "selectors" (EFieldAccess (EVar "a") "positionals"))))))))
(DTypeSig false "listOutput" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "listOutput" ((PVar "argv")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseListArgs") (EVar "argv"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "list"))) (EApp (EVar "parseSelectors") (EFieldAccess (EVar "a") "selectors")))) (ELam ((PVar "sels")) (ELet false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "list"))) (EVar "path"))) (ELam ((PVar "src")) (EIf (EFieldAccess (EVar "a") "shards") (EApp (EApp (EApp (EVar "shardsOutput") (EFieldAccess (EVar "a") "json")) (EFieldAccess (EVar "a") "selectors")) (EVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "list"))) (EApp (EVar "parseRegistry") (EVar "src")))) (ELam ((PVar "gates")) (EApp (EApp (EApp (EApp (EVar "selectionOutput") (EFieldAccess (EVar "a") "json")) (EFieldAccess (EVar "a") "selectors")) (EApp (EApp (EVar "selectGates") (EVar "sels")) (EVar "gates"))) (EVar "path")))))))))))))
(DTypeSig false "shardsOutput" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "shardsOutput" ((PVar "isJson") (PVar "tokens") (PVar "src")) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "tokens"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: --shards takes no selectors (got: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString ")")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "map") (ELam ((PVar "shs")) (EIf (EVar "isJson") (EBinOp "++" (EApp (EVar "renderShardsJson") (EVar "shs")) (ELit (LString "\n"))) (EApp (EVar "renderShards") (EVar "shs"))))) (EApp (EApp (EVar "saidBy") (ELit (LString "list"))) (EApp (EVar "parseShards") (EVar "src")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "selectionOutput" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "selectionOutput" (PWild (PVar "tokens") (PList) (PVar "path")) (EIf (EApp (EVar "isEmpty") (EVar "tokens")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " contains no gates")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: no gates match: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "selectionOutput" ((PVar "isJson") PWild (PCons (PVar "g") (PVar "gs")) PWild) (EIf (EVar "isJson") (EApp (EVar "Ok") (EBinOp "++" (EApp (EVar "renderJson") (EBinOp "::" (EVar "g") (EVar "gs"))) (ELit (LString "\n")))) (EApp (EVar "Ok") (EApp (EVar "renderNames") (EBinOp "::" (EVar "g") (EVar "gs"))))))
(DTypeSig true "runGateCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runGateCmd" ((PList)) (EApp (EVar "emit") (EApp (EVar "Err") (ELit (LString "usage: medaka gate <list|run|verify|explain|reach|ci|balance|budget> [<selector>...] [--json]")))))
(DFunDef false "runGateCmd" ((PCons (PVar "sub") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "sub")) (EVar "subcommands")) (EApp (EApp (EVar "any") (EVar "asksHelp")) (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "--"))))) (EVar "rest")))) (EApp (EVar "putStrLn") (EVar "gateHelpText")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "list")) (PVar "rest"))) (EApp (EVar "emit") (EApp (EVar "listOutput") (EVar "rest"))))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "run")) (PVar "rest"))) (EApp (EVar "runRunCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "verify")) (PVar "rest"))) (EApp (EVar "verifyCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "explain")) (PVar "rest"))) (EApp (EVar "explainCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "reach")) (PVar "rest"))) (EApp (EVar "reachCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "ci")) (PVar "rest"))) (EApp (EVar "ciCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "balance")) (PVar "rest"))) (EApp (EVar "balCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "budget")) (PVar "rest"))) (EApp (EVar "budgetCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PVar "sub") PWild)) (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate: unknown subcommand '")) (EApp (EVar "$core.display") (EVar "sub"))) (ELit (LString "' (expected: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "subcommands")))) (ELit (LString ")"))))))
(DTypeSig false "subcommands" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "subcommands" () (EListLit (ELit (LString "list")) (ELit (LString "run")) (ELit (LString "verify")) (ELit (LString "explain")) (ELit (LString "reach")) (ELit (LString "ci")) (ELit (LString "balance")) (ELit (LString "budget"))))
(DTypeSig false "asksHelp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "asksHelp" ((PVar "token")) (EBinOp "||" (EBinOp "==" (EVar "token") (ELit (LString "--help"))) (EBinOp "==" (EVar "token") (ELit (LString "-h")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "missingValueOverride" false) (mem "parseSelectors" false) (mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false))))
(DUse false (UseGroup ("tools" "gate_run") ((mem "runRunCmdBody" false))))
(DUse false (UseGroup ("tools" "gate_verify") ((mem "verifyCmdBody" false))))
(DUse false (UseGroup ("tools" "gate_explain") ((mem "explainCmdBody" false))))
(DUse false (UseGroup ("tools" "gate_reach") ((mem "reachCmdBody" false))))
(DUse false (UseGroup ("tools" "gate_ci") ((mem "ciCmdBody" false))))
(DUse false (UseGroup ("tools" "gate_balance") ((mem "balCmdBody" false) (mem "budgetCmdBody" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "parseRegistry" false) (mem "parseShards" false) (mem "selectGates" false) (mem "renderJson" false) (mem "renderShardsJson" false) (mem "renderShards" false) (mem "renderNames" false) (mem "joinSpace" false))))
(DUse false (UseGroup ("list") ((mem "takeWhile" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "joinWith" false))))
(DTypeSig true "gateHelpText" (TyCon "String"))
(DFunDef false "gateHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka gate — Query the gate registry (test/gates.toml)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka gate list    [<selector>...] [--json] [--registry <path>]\n")) (ELit (LString "  medaka gate list    --shards [--json] [--registry <path>]\n")) (ELit (LString "  medaka gate run     [<selector>...] [--dry-run] [--json] [--report <path>]\n")) (ELit (LString "                      [--timeout <secs>] [--jobs <n>] [--no-stale-check]\n")) (ELit (LString "                      [--registry <path>]\n")) (ELit (LString "  medaka gate verify  [--registry <path>]\n")) (ELit (LString "  medaka gate explain <path> [--prose] [--registry <path>]\n")) (ELit (LString "  medaka gate reach   [<changed-path>...] [--paths-from <file>] [--json]\n")) (ELit (LString "                      [--registry <path>] [--root <path>]\n")) (ELit (LString "  medaka gate ci      [--check] [--registry <path>] [--workflow <path>]\n")) (ELit (LString "  medaka gate balance [--check] [--registry <path>] [--baseline <path>]\n")) (ELit (LString "  medaka gate budget  [--registry <path>] [--baseline <path>]\n")) (ELit (LString "                      [--commit-message <text>]\n")) (ELit (LString "\n")) (ELit (LString "Selectors (conjunction — a gate must match all of them):\n")) (ELit (LString "  name:<glob>      gate name, e.g. name:diff_compiler_*\n")) (ELit (LString "  area:<glob>      semantic area, e.g. area:backend\n")) (ELit (LString "  project:<glob>   owning project, e.g. project:sqlite\n")) (ELit (LString "  tier:<glob>      a RUN of this gate: merge | nightly | ondemand, optionally\n")) (ELit (LString "                   /<mode> (the invocation delta, e.g. nightly/PERF_DEEP=1).\n")) (ELit (LString "                   A gate can have several; the glob matches a whole token or\n")) (ELit (LString "                   its tier part, so tier:nightly selects every mode.\n")) (ELit (LString "  <glob>           sugar for name:<glob>\n")) (ELit (LString "\n")) (ELit (LString "A selector matching zero gates is an error, not an empty list.\n")) (ELit (LString "\n")) (ELit (LString "  --json             list: the registry entries as JSON.\n")) (ELit (LString "  --shards           list: the ci.yml `gates` matrix rows, not the gates.\n")) (ELit (LString "                     run: the machine-readable run report as JSON.\n")) (ELit (LString "  --registry <path>  read this registry instead of <MEDAKA_ROOT>/test/gates.toml\n")) (ELit (LString "\n")) (ELit (LString "`gate balance` only:\n")) (ELit (LString "  --check            derive the assignment in memory and report whether the\n")) (ELit (LString "                     committed one matches it; write nothing\n")) (ELit (LString "  --baseline <path>  read this cost baseline instead of\n")) (ELit (LString "                     <MEDAKA_ROOT>/test/gate_cost_baseline.json\n")) (ELit (LString "\n")) (ELit (LString "`gate balance` CHOOSES each gate's `shard` row from the registry's own\n")) (ELit (LString "constraints plus the measured cost baseline, and rewrites the `shard = \"...\"`\n")) (ELit (LString "lines in test/gates.toml in place. A full_cores row is CLOSED: its members\n")) (ELit (LString "are declared by that [[shard]] row's `pinned_gates` and checked in both\n")) (ELit (LString "directions, so they are neither packed nor hand-assignable. A gate needing\n")) (ELit (LString "wasm-tools/node only lands on a\n")) (ELit (LString "row with wasm_arm = true, and a gate reading an oracle the `oracles` job\n")) (ELit (LString "builds only on a row with oracle_job = true, which starts after that job.\n")) (ELit (LString "It refuses rather than pack from a missing cost,\n")) (ELit (LString "and fails when the assignment it would emit misses its pole/floor budget.\n")) (ELit (LString "\n")) (ELit (LString "`gate run` only:\n")) (ELit (LString "  --dry-run          print the resolved invocation plan; execute nothing\n")) (ELit (LString "  --report <path>    write the per-gate timing report (JSON) to <path>\n")) (ELit (LString "  --timeout <secs>   override the per-gate fuse (default by `cost`:\n")) (ELit (LString "                     cheap 300s, medium 900s, heavy 3600s)\n")) (ELit (LString "  --jobs <n>         ACCEPTED BUT IGNORED — this runner is sequential; the\n")) (ELit (LString "                     value is recorded in the report.  Medaka has no\n")) (ELit (LString "                     concurrency primitive (stdlib/runtime.mdk has no\n")) (ELit (LString "                     fork/waitpid) and runCommand blocks.\n")) (ELit (LString "  --no-stale-check   skip the stale-oracle refusal (as NO_STALE_CHECK=1 does;\n")) (ELit (LString "                     it is also skipped whenever CI is set, on purpose)\n")) (ELit (LString "\n")) (ELit (LString "`gate run` reports each gate's RAW exit code and never normalizes polarity:\n")) (ELit (LString "diff_compiler_must_fail is healthy when RED ([G-MUST-FAIL]).\n")) (ELit (LString "\n")) (ELit (LString "`gate verify` is the drift gate: text-only, no build. Checks every gate\n")) (ELit (LString "candidate (test/preflight.sh's own candidate universe) is enrolled or\n")) (ELit (LString "explicitly listed as a non-gate tool, every entry's run/oracles/corpus\n")) (ELit (LString "targets exist, every entry is reachable by a selector, no two entries\n")) (ELit (LString "share a `name`, every entry's `cost` and `tiers` are well formed, and\n")) (ELit (LString "every merge-tier entry names something it reads, and every entry names\n")) (ELit (LString "the files its gate can be seen to read.\n")) (ELit (LString "Exits nonzero on any violation. It checks the SHAPE of `tiers`, not\n")) (ELit (LString "whether it agrees with the workflows — that is\n")) (ELit (LString "test/diff_compiler_tier_drift.sh, which reads the workflow YAML.\n")) (ELit (LString "\n")) (ELit (LString "`gate ci` regenerates the marked GENERATED regions in\n")) (ELit (LString ".github/workflows/ci.yml — the matrix rows of the `gates` job and of\n")) (ELit (LString "the `gates-early` job, which does not wait for the oracles — from\n")) (ELit (LString "the registry's [[shard]] rows and every entry's `shard` field. Run it\n")) (ELit (LString "via `make gen-ci`.\n")) (ELit (LString "\n")) (ELit (LString "  --check            ci: compare only — compute the generated text and\n")) (ELit (LString "                     compare it IN MEMORY to the file on disk, writing\n")) (ELit (LString "                     nothing. Exit 0 when they agree, 1 with the first\n")) (ELit (LString "                     differing line when they do not. This is the drift\n")) (ELit (LString "                     check; regenerating first would heal an uncommitted\n")) (ELit (LString "                     hand-edit before any diff could see it, and diffing\n")) (ELit (LString "                     the whole file would also fire on an edit OUTSIDE\n")) (ELit (LString "                     the generated region.\n")) (ELit (LString "\n")) (ELit (LString "The named-gate steps in soundness/wasm are NOT\n")) (ELit (LString "generated — the registry cannot say which job runs which (see the\n")) (ELit (LString "`gate ci` section of compiler/tools/gate_ci.mdk).\n")) (ELit (LString "\n")) (ELit (LString "`gate explain <path>` is the reverse lookup: which entries select a\n")) (ELit (LString "changed path, and why. Two layers, printed with preflight's own prefixes:\n")) (ELit (LString "the registry-level POLICY (FULL on a blast-radius path; UNMAPPED + FULL on\n")) (ELit (LString "an unmatched non-prose path; UNMAPPED alone on prose; INLANG on a test\n")) (ELit (LString "module of the compiler, which `make test` runs), then, on GATE lines, the\n")) (ELit (LString "entries whose `sources` globs, `corpus` directories, `run` file or\n")) (ELit (LString "`oracles` probe name the path. A glob starting with `*`, `compiler/*` or\n")) (ELit (LString "`test/*` is whole-tree: it selects its gate, but the path stays UNMAPPED\n")) (ELit (LString "without another reason. A gate no pull request runs is on a NIGHTLY line.\n")) (ELit (LString "A bare token that is also a field value (name/area/project/tier/run) gets\n")) (ELit (LString "TOKEN lines.\n")) (ELit (LString "\n")) (ELit (LString "`gate explain --prose <path>` prints ONLY layer 1b's verdict, `PROSE` or\n")) (ELit (LString "`NONDOC`, and reads no registry. It exists so that\n")) (ELit (LString "test/diff_compiler_prose_classifier.sh can diff this classifier against\n")) (ELit (LString "the one .github/workflows/ci.yml's `detect` job runs (#2200).\n")) (ELit (LString "\n")) (ELit (LString "`gate reach <changed-path>...` is the project scoping of a pull request\n")) (ELit (LString "run and a merge-queue entry (#2179): which projects must run their gates\n")) (ELit (LString "for a diff touching those paths. A path under <project>/ selects that\n")) (ELit (LString "project, plus every project whose medaka.toml [dependencies] reaches it,\n")) (ELit (LString "plus the owning project of every gate whose `corpus` names a selected\n")) (ELit (LString "project. Any other path selects `compiler` and no library project. An\n")) (ELit (LString "empty list, an empty or absolute path, and a path that decides the\n")) (ELit (LString "scoping (.github/, test/gates.toml, test/preflight.sh) FAIL OPEN to every\n")) (ELit (LString "project.\n")) (ELit (LString "\n")) (ELit (LString "`gate budget` is #2180's governor: text-only, no build. Reds when (a) a\n")) (ELit (LString "schedulable gate has no cost baseline entry, (b) a gate's measured cost\n")) (ELit (LString "has eaten into the tolerance-adjusted timeout its declared `cost` class\n")) (ELit (LString "implies, (c) the projected pole/floor (the same number `gate balance\n")) (ELit (LString "--check` derives) exceeds S-4's budget, or (d) a baseline row names no\n")) (ELit (LString "gate the registry currently declares. Any violation may be accepted on\n")) (ELit (LString "purpose with a `Gate-Budget-Override: <token>` trailer on the commit\n")) (ELit (LString "message (there is no PR body in a merge_group run) — the failing gate\n")) (ELit (LString "prints the exact trailer to paste.\n")) (ELit (LString "\n")) (ELit (LString "  --commit-message <text>  budget: the commit message to scan for\n")) (ELit (LString "                     `Gate-Budget-Override:` trailers. Omit for none.\n")))))
(DData Private "ListArgs" () ((variant "ListArgs" (ConNamed (field "json" (TyCon "Bool")) (field "shards" (TyCon "Bool")) (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "selectors" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "listArgSpec" (TyCon "ArgSpec"))
(DFunDef false "listArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate list"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit machine-readable JSON"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--shards")))) (ELit (LString "print each entry's shard placement"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path")))))))
(DTypeSig false "listMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "listMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate list: --registry needs a path")))))
(DTypeSig false "parseListArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ListArgs"))))
(DFunDef false "parseListArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "listArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "listArgSpec")) (EVar "listMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (ERecordCreate "ListArgs" ((fa "json" (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (fa "shards" (EApp (EApp (EVar "flag") (ELit (LString "--shards"))) (EVar "a"))) (fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "selectors" (EFieldAccess (EVar "a") "positionals"))))))))
(DTypeSig false "listOutput" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "listOutput" ((PVar "argv")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseListArgs") (EVar "argv"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "list"))) (EApp (EVar "parseSelectors") (EFieldAccess (EVar "a") "selectors")))) (ELam ((PVar "sels")) (ELet false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "list"))) (EVar "path"))) (ELam ((PVar "src")) (EIf (EFieldAccess (EVar "a") "shards") (EApp (EApp (EApp (EVar "shardsOutput") (EFieldAccess (EVar "a") "json")) (EFieldAccess (EVar "a") "selectors")) (EVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "list"))) (EApp (EVar "parseRegistry") (EVar "src")))) (ELam ((PVar "gates")) (EApp (EApp (EApp (EApp (EVar "selectionOutput") (EFieldAccess (EVar "a") "json")) (EFieldAccess (EVar "a") "selectors")) (EApp (EApp (EVar "selectGates") (EVar "sels")) (EVar "gates"))) (EVar "path")))))))))))))
(DTypeSig false "shardsOutput" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "shardsOutput" ((PVar "isJson") (PVar "tokens") (PVar "src")) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "tokens"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: --shards takes no selectors (got: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString ")")))) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "map") (ELam ((PVar "shs")) (EIf (EVar "isJson") (EBinOp "++" (EApp (EVar "renderShardsJson") (EVar "shs")) (ELit (LString "\n"))) (EApp (EVar "renderShards") (EVar "shs"))))) (EApp (EApp (EVar "saidBy") (ELit (LString "list"))) (EApp (EVar "parseShards") (EVar "src")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "selectionOutput" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "selectionOutput" (PWild (PVar "tokens") (PList) (PVar "path")) (EIf (EApp (EMethodRef "isEmpty") (EVar "tokens")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " contains no gates")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: no gates match: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "selectionOutput" ((PVar "isJson") PWild (PCons (PVar "g") (PVar "gs")) PWild) (EIf (EVar "isJson") (EApp (EVar "Ok") (EBinOp "++" (EApp (EVar "renderJson") (EBinOp "::" (EVar "g") (EVar "gs"))) (ELit (LString "\n")))) (EApp (EVar "Ok") (EApp (EVar "renderNames") (EBinOp "::" (EVar "g") (EVar "gs"))))))
(DTypeSig true "runGateCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runGateCmd" ((PList)) (EApp (EVar "emit") (EApp (EVar "Err") (ELit (LString "usage: medaka gate <list|run|verify|explain|reach|ci|balance|budget> [<selector>...] [--json]")))))
(DFunDef false "runGateCmd" ((PCons (PVar "sub") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EMethodRef "sub")) (EVar "subcommands")) (EApp (EApp (EDictApp "any") (EVar "asksHelp")) (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "--"))))) (EVar "rest")))) (EApp (EVar "putStrLn") (EVar "gateHelpText")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "list")) (PVar "rest"))) (EApp (EVar "emit") (EApp (EVar "listOutput") (EVar "rest"))))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "run")) (PVar "rest"))) (EApp (EVar "runRunCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "verify")) (PVar "rest"))) (EApp (EVar "verifyCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "explain")) (PVar "rest"))) (EApp (EVar "explainCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "reach")) (PVar "rest"))) (EApp (EVar "reachCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "ci")) (PVar "rest"))) (EApp (EVar "ciCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "balance")) (PVar "rest"))) (EApp (EVar "balCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "budget")) (PVar "rest"))) (EApp (EVar "budgetCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PVar "sub") PWild)) (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate: unknown subcommand '")) (EApp (EVar "$core.display") (EMethodRef "sub"))) (ELit (LString "' (expected: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "subcommands")))) (ELit (LString ")"))))))
(DTypeSig false "subcommands" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "subcommands" () (EListLit (ELit (LString "list")) (ELit (LString "run")) (ELit (LString "verify")) (ELit (LString "explain")) (ELit (LString "reach")) (ELit (LString "ci")) (ELit (LString "balance")) (ELit (LString "budget"))))
(DTypeSig false "asksHelp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "asksHelp" ((PVar "token")) (EBinOp "||" (EBinOp "==" (EVar "token") (ELit (LString "--help"))) (EBinOp "==" (EVar "token") (ELit (LString "-h")))))
