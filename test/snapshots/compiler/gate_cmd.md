# META
source_lines=4236
stages=DESUGAR,MARK
# SOURCE
{- gate_cmd.mdk — `medaka gate`, the gate-registry driver (#2176, epic #2182).

   Four commands: `medaka gate list [<selector>...] [--json]` (the read path —
   the registry schema `test/gates.toml`, a reader for it, and the selector
   language live in the sibling `gate_registry.mdk`), `medaka gate run
   [<selector>...]`, which EXECUTES the selected gates, `medaka gate verify`
   (the drift gate: TEXT-ONLY, no build — every gate candidate
   enrolled-or-ledgered, every entry's `run`/`oracles`/`corpus` targets exist,
   every entry reachable by a selector, every `name` unique and inside a
   charset safe to interpolate into YAML and into a shell word) and `medaka gate
   explain <path>` (the reverse lookup: which entries does a CHANGED PATH
   select, via which `sources` glob or `corpus` directory, and what the
   registry-level fail-open policy says about it —
   `docs/ops/GATE-REGISTRY-DESIGN.md` §2/§3).

   For a `kind = "exec"` entry, `gate run` is a NEW WAY TO INVOKE a gate
   script, not a new way for a gate to behave: every assertion in the script
   and the meaning of every exit code it returns are untouched, and
   `sh test/run_gates.sh` remains authoritative.  A `kind = "native"` entry has
   no script at all — `gate run` compiles and runs its `_test.mdk` module
   directly (`medaka test --native --json`) and grades the JSON envelope, so
   for THAT kind `gate run` is the gate's only way to run, not a wrapper around
   one.  Either way, what `gate run` adds around the underlying execution is the
   SAME set of SERVICES — scratch-dir lifecycle, the stale-oracle refusal (exec
   only), a timeout, separated stdout/stderr capture, and a machine-readable
   timing report — provided once, natively, instead of re-hand-rolled per gate.
   See the `gate run` section below. -}

import support.path.{
  hostText, hostTextAt, dirOf, baseOf, joinPath, canonicalOrSelf
}
import json.{
  Json(..),
  jArray,
  jObject,
  render,
  parse as parseJson,
  get as jsonGet,
  asInt as jsonAsInt,
}
import driver.build_cmd.{defaultMedakaRoot}
import driver.loader.{
  entrySearchRoots,
  findProjectRootOrSelf,
  moduleFileOf,
  readDeps,
}
import array.{sliceClamped}
import int.{parse as parseInt}
import list.{isSortedBy, reverse}
import path.{normalize}
import fs.{makeDirAll}
import io.{runCommandOk}
import temp.{createDirIn}
import args.{
  ArgSpec,
  Args,
  Trailing(..),
  spec,
  switch,
  value,
  withTrailing,
  withStrictDash,
  parse,
  flag,
  flagValue,
  unknownFlagMessage,
  missingValueMessage,
}
import tools.gate_registry.{
  Gate,
  Shard,
  Selector,
  parseRegistry,
  parseShards,
  globMatch,
  parseSelector,
  tierPartOf,
  selectGates,
  renderJson,
  renderShardsJson,
  renderShards,
  renderNames,
  joinSpace,
}
import tools.gate_cost.{baselineKey}
import tools.gate_pack.{
  balNewText,
  balOtherJob,
  budgetOutput,
  timeoutFor,
}
import tools.gate_source.{
  charAtOr, importedModules, nativeRootMarkers, rootedPaths, shellRootMarkers,
  stripComments
}
import support.char.{isIdentChar}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omKeys}
import support.util.{
  envOr,
  anyList,
  contains,
  endsWith,
  escStr,
  filterList,
  joinNl,
  joinWith,
  listLen,
  parseDecChecked,
  reverseL,
  sortUniqS,
  splitNl,
  splitOnChar,
  startsWith,
}
import string.{
  contains as strContains,
  fromChars,
  split as strSplit,
  stripPrefix,
  trimAscii,
  words,
}
import char.{isAlphaAscii, isDigit, isLowerAscii}

-- `withStrictDash` (`args`): every `ArgSpec` in this file wraps its spec with
-- it so an undeclared `-x`-shaped token is rejected as an unknown flag rather
-- than silently accepted as a positional argument.

-- ── CLI ─────────────────────────────────────────────────────────────────────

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
  "`gate ci` section of compiler/tools/gate_cmd.mdk).\n", "\n",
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

-- Parsed `gate list` argv.
data ListArgs = ListArgs {
  json : Bool,
  shards : Bool,
  registry : Option String,
  selectors : List String,
}

-- S-3 (#2355): every subcommand's argv walk and its C2 unrecognized-flag
-- sentence now come from `stdlib/args.mdk` — `unknownFlagMessage` is the
-- ONE writer of that sentence tree-wide.  `args.mdk`'s own missing-value
-- wording ("<flag> requires a value") is uniform and NOT what this file has
-- always said; `missingValueOverride` below rewrites it back to the
-- pre-existing bespoke text verbatim, per verb, deliberately not normalized
-- this slice.
missingValueOverride : ArgSpec -> List (String, String) -> String -> String
missingValueOverride sp xs0 msg = go xs0
  where
    go [] = msg
    go ((flg, custom) :: rest) =
      if msg == missingValueMessage sp flg then custom else go rest

-- withStrictDash: see the note near the imports above.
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

parseSelectors : List String -> List Selector -> Result String (List Selector)
parseSelectors [] acc = Ok (reverseSels acc [])
parseSelectors (t :: ts) acc = match parseSelector t
  Err m => Err m
  Ok s => parseSelectors ts (s :: acc)

reverseSels : List Selector -> List Selector -> List Selector
reverseSels [] acc = acc
reverseSels (s :: ss) acc = reverseSels ss (s :: acc)

-- `<MEDAKA_ROOT>/test/gates.toml` unless --registry overrides it.  MEDAKA_ROOT
-- resolves exe-relative like every other asset (build_cmd.defaultMedakaRoot),
-- so a relocated binary finds its own tree, not the cwd.
registryPath : Option String -> <IO> String
registryPath (Some p) = p
registryPath None =
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  joinPath (joinPath root "test") "gates.toml"

-- The message for a registry that could not be read, shared by every verb.
registryReadError : String -> String -> String
registryReadError verb m =
  "medaka gate \{verb}: cannot read registry: \{hostText m}"

-- Every way `list` can end, as one value: the text to print, or the message to
-- die with.  Keeping this a `Result` rather than sprinkling `exit 1` gives the
-- command a SINGLE exit site (`emit`), so no error path can grow a
-- print-without-exit or an exit-without-print.
listOutput : List String -> <IO> Result String String
listOutput argv = do
  a <- parseListArgs argv
  match parseSelectors a.selectors []
    Err m => Err "medaka gate list: \{m}"
    Ok sels =>
      let path = registryPath a.registry
      match readFile path
        Err m => Err (registryReadError "list" m)
        Ok src =>
          if a.shards then
            shardsOutput a.json a.selectors src
          else match parseRegistry src
            Err m => Err "medaka gate list: \{m}"
            Ok gates =>
              selectionOutput a.json a.selectors (selectGates sels gates) path

-- `--shards` lists the MATRIX ROWS, which selectors do not range over — a
-- selector is a per-gate predicate, and silently ignoring one here would let
-- `list --shards area:eval` look like it had filtered something.
shardsOutput : Bool -> List String -> String -> Result String String
shardsOutput isJson tokens src
  | not (isEmptyStrs tokens) =
    Err
      "medaka gate list: --shards takes no selectors (got: \{joinSpace tokens})"
  | otherwise = match parseShards src
    Err m => Err "medaka gate list: \{m}"
    Ok shs =>
      if isJson then
        Ok (renderShardsJson shs ++ "\n")
      else
        Ok (renderShards shs)

-- A selector that selects nothing is a HARD ERROR (see the module header).
selectionOutput : Bool ->
  List String ->
  List Gate ->
  String ->
  Result String String
selectionOutput _ tokens [] path
  | isEmptyStrs tokens = Err "medaka gate list: \{path} contains no gates"
  | otherwise = Err "medaka gate list: no gates match: \{joinSpace tokens}"
selectionOutput isJson _ (g :: gs) _ =
  if isJson then
    Ok (renderJson (g :: gs) ++ "\n")
  else
    Ok (renderNames (g :: gs))

-- The command's only exit site.
emit : Result String String -> <IO> Unit
emit (Err msg) =
  ePutStrLn msg
  exit 1
emit (Ok out) = putStr out

isEmptyStrs : List String -> Bool
isEmptyStrs [] = True
isEmptyStrs _ = False

{- | `medaka gate <sub> …`. -}
export
runGateCmd : List String -> <IO> Unit
runGateCmd [] =
  emit
    (Err
      "usage: medaka gate <list|run|verify|explain|reach|ci|balance|budget> [<selector>...] [--json]")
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
      "medaka gate: unknown subcommand '\{sub}' (expected: list, run, verify, explain, reach, ci, balance, budget)")

-- ── `gate run` ──────────────────────────────────────────────────────────────
--
-- `medaka gate run <selector>...` executes the selected gates and provides,
-- once and natively, the services every individual gate script (and
-- `test/run_gates.sh` around them) reimplements ad hoc:
--
--   * a PER-GATE SCRATCH DIR, handed to the gate as `TMPDIR` so its own
--     `mktemp -d` lands inside it, and removed after the gate returns — on
--     failure and on timeout alike.  Routed through
--     `${MEDAKA_SCRATCH:-/var/tmp/medaka-scratch}`, never bare `/tmp`, because
--     `/tmp` is a RAM-BACKED tmpfs here and leaked scratch there is a MEMORY
--     leak with no guilty process (test/lib_scratch.sh).
--   * the [G-STALE-ORACLE] REFUSAL, including its deliberate disabled-in-CI arm.
--   * a TIMEOUT per gate — a fuse against a hang, which no gate has today.
--   * STDERR-PRESERVING capture: stdout and stderr are captured separately and
--     both surfaced on failure, so a stderr-only staleness warning ([B-STDERR])
--     can never be silently dropped.
--   * the `N ok, M failing` summary, and a machine-readable per-gate timing
--     report (`--json` / `--report <path>`) — #2180's future input.  This slice
--     ENFORCES NOTHING with those timings.
--
-- BEHAVIOR-NEUTRAL FOR EVERY EXISTING GATE.  This is a new alternate way to
-- INVOKE a gate script; the script, its assertions, and the meaning of its exit
-- code are untouched, and `sh test/run_gates.sh` remains authoritative.
--
-- ⚠️ NO OK/FAILING NORMALIZATION.  The raw exit code is reported as-is.
-- `diff_compiler_must_fail` has INVERTED polarity ([G-MUST-FAIL]) — RED is its
-- healthy state — and the registry carries no per-entry ok/failing semantic, so
-- nothing here may assume exit 0 means "good".  Interpreting polarity stays with
-- the human (or the shard) above this command, exactly as with `run_gates.sh`.

-- One gate's outcome.  `spawnError` is "" unless the process could not be
-- started at all (a missing script, a scratch directory error, an ENOENT on `env`) —
-- which is a DIFFERENT fact from "the gate ran and exited non-zero", and the
-- two must not be blurred into one failure count without saying which.
-- `vacuous` is set only for a `kind = "native"` gate whose `--json` summary
-- shows zero assertions of any kind (no doctests, no props, no `test "…"`
-- decls matched) — an exit-code-only contract for this record
-- cannot distinguish that from "ran and passed", so `medaka test --native
-- --json`'s own summary is parsed to tell the two apart (#2633).
public export data GateResult = GateResult {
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

-- The scratch ROOT, mirroring test/lib_scratch.sh's rule exactly: an explicit
-- TMPDIR wins unless it is the RAM-backed `/tmp`, in which case MEDAKA_SCRATCH
-- (default /var/tmp/medaka-scratch) takes over.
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

-- Best-effort recursive removal.  A gate writes an arbitrary TREE under its
-- scratch dir (fixtures, oracle output, its own nested mktemp dirs), so the
-- flat removeFile walk `medaka build` uses is not enough here.
cleanupScratch : String -> <IO> Unit
cleanupScratch dir =
  bestEffort
    "removing the gate's scratch tree after the run; a leftover temp tree is harmless"
    (runCommand "rm" ["-rf", dir])

-- ── [G-STALE-ORACLE] ────────────────────────────────────────────────────────
--
-- A stale oracle does not fail — it LIES, and its ordinary-looking FAIL is
-- indistinguishable from a real regression (test/run_gates.sh:183-298 tells the
-- three incidents).  So: refuse, name the probes, print the NARROW per-probe
-- rebuild command.
--
-- ⚠️ DISABLED WHEN `CI` IS SET, ON PURPOSE — this reproduces run_gates.sh:215
-- (`[ -z "${CI:-}" ]`) rather than dropping it.  CI restores test/bin from a
-- cache keyed on a CONTENT HASH of compiler/stdlib/runtime, which is strictly
-- stronger than an mtime comparison, while `actions/checkout` stamps fresh
-- mtimes on the sources — so mtime says "stale" about oracles proven current
-- and would red-light every shard.  Keep the weak local heuristic for local
-- trees; defer to the strong signal where it exists.
--
-- Like run_gates.sh, this ALSO scrapes `test/bin/<name>` out of each selected
-- gate's own script text, unioned with the registry's `oracles` field (S-2).
-- The registry field alone is not enough: it is deliberately FILTERED to
-- names build_oracles.sh's ENTRIES can build (S-2's `oracles = scrape ∩
-- ENTRIES`) — correct for driving builds, but a `test/bin/<name>` the filter
-- dropped (the wasm probes, mostly) is still a real binary a gate's script
-- can open, and staleness is about "is this specific binary current", not
-- "who builds it".  That second question belongs to `verify`'s EXISTENCE
-- check (`knownOracles`/`foreignOracles`, S-4) — which stays filtered on
-- purpose; do not conflate the two.

hasSourceExt : String -> Bool
hasSourceExt p = endsWith ".mdk" p || endsWith ".c" p || endsWith ".h" p

newestMtimeIn : String -> Float -> <IO> Float
newestMtimeIn path acc = match statFile path
  Err _ => acc
  Ok (_, isDir, _, mt) =>
    if isDir then match listDir path
      Err _ => acc
      Ok names => newestMtimeEntries path names acc
    else if hasSourceExt path && mt > acc then
      mt
    else
      acc

newestMtimeEntries : String -> List String -> Float -> <IO> Float
newestMtimeEntries _ [] acc = acc
newestMtimeEntries dir (n :: rest) acc =
  newestMtimeEntries dir rest (newestMtimeIn "\{dir}/\{n}" acc)

-- The same source set run_gates.sh scans: compiler/ and stdlib/ *.mdk, plus
-- runtime/ *.c and *.h.
newestSourceMtime : String -> <IO> Float
newestSourceMtime root =
  let a = newestMtimeIn "\{root}/compiler" 0.0
  let b = newestMtimeIn "\{root}/stdlib" a
  newestMtimeIn "\{root}/runtime" b

-- Every oracle the SELECTED gates read, deduped — never all of test/bin.  The
-- wasm probes are built by a different script and are routinely older than
-- source; complaining about one a run never opens is how this check gets
-- switched off wholesale.
selectedOracles : List Gate -> List String
selectedOracles [] = []
selectedOracles (g :: gs) = g.oracles ++ selectedOracles gs

-- The unfiltered scrape, mirroring run_gates.sh's own
-- `grep -ohE 'test/bin/[a-z_0-9]+' "$g" | sed 's|test/bin/||'` over one gate
-- script's text.
binTokenPrefix : String
binTokenPrefix = "test/bin/"

stripBinPrefix : String -> String
stripBinPrefix s =
  if startsWith binTokenPrefix s then
    stringSlice (stringLength binTokenPrefix) (stringLength s) s
  else
    s

scrapedOraclesIn : String -> <IO> List String
scrapedOraclesIn scriptPath =
  match runCommand "grep" ["-ohE", "test/bin/[a-z_0-9]+", scriptPath]
    Err _ => []
    Ok (_, out, _) => map stripBinPrefix (filterList nonBlankLine (splitNl out))

nonBlankLine : String -> Bool
nonBlankLine s = trimAscii s /= ""

scrapedOracles : String -> List Gate -> <IO> List String
scrapedOracles _ [] = []
scrapedOracles root (g :: gs) =
  scrapedOraclesIn "\{root}/\{g.run}" ++ scrapedOracles root gs

-- What `gate balance` and `gate budget` price a row's oracle builds from:
-- each schedulable gate's scrape, by registry name — `build_oracles.sh --for`'s
-- own derivation, which `gate_pack` then keeps to `knownOracles`.  A registry
-- that does not parse yields nothing here; `balNewText` reports the parse error.
balGateOracles : String -> String -> <IO> List (String, List String)
balGateOracles root regSrc = match parseRegistry regSrc
  Err _ => []
  Ok gates => balScrapeEach root gates

balScrapeEach : String -> List Gate -> <IO> List (String, List String)
balScrapeEach _ [] = []
balScrapeEach root (g :: gs)
  | g.shard == balOtherJob = balScrapeEach root gs
  | otherwise =
    (g.name, sortUniqS (scrapedOraclesIn "\{root}/\{g.run}"))
      :: balScrapeEach root gs

-- MISSING is not stale — the gate's own "oracle not built" exit-2 owns that
-- case and says so in its own words.
staleOf : String -> Float -> List String -> <IO> List String
-- Bound: a where-local go over this signature is let-generalised and dictionary-passes the loop (#4921, MonoLocalBinds).
-- lint-disable-next-line rule-threaded-invariant
staleOf _ _ [] = []
staleOf root newest (o :: os) =
  let rest = staleOf root newest os
  match statFile "\{root}/test/bin/\{o}"
    Err _ => rest
    Ok (_, _, _, mt) => if mt < newest then o :: rest else rest

indentedNames : List String -> List String
indentedNames [] = []
indentedNames (o :: os) = "  \{o}" :: indentedNames os

-- The rebuild commands for the stale names, `mc` being the names the multicall
-- oracle serves: they share one binary, so one multicall rebuild refreshes all
-- of them, and every other name is rebuilt alone.
staleBannerLines : List String -> List String -> List String
staleBannerLines mc stale =
  let served = filterList (o => contains o mc) stale
  let multi =
    if isEmptyStrs served then
      []
    else
      [
        "    FORCE=1 sh test/build_oracles.sh --build-multicall   # \{intToString (listLen served)} multicall-served name(s)",
      ]
  multi ++ staleSingleLines (filterList (o => not (contains o mc)) stale)

staleSingleLines : List String -> List String
staleSingleLines [] = []
staleSingleLines (o :: os) =
  "    FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one \{o}"
    :: staleSingleLines os

staleBanner : List String -> List String -> String
staleBanner mc stale =
  joinNl
    ([
        "════════════════════════════════════════════════════════════════════",
        "STALE ORACLES (\{intToString (listLen stale)}) — REFUSING TO RUN.",
        "",
        joinNl (indentedNames stale),
        "",
        "These probe binaries are OLDER than compiler/ stdlib/ runtime/ source.",
        "A gate reading one is testing a compiler that no longer exists — and it",
        "reports an ordinary-looking FAIL that is INDISTINGUISHABLE from a real",
        "regression.",
        "",
        "Rebuild ONLY what is stale:",
      ]
      ++ staleBannerLines mc stale
      ++ [
        "",
        "(Override with NO_STALE_CHECK=1, --no-stale-check, or CI=1 only if you",
        " know exactly why.  This check is skipped in CI on purpose — see the",
        " comment above staleOf.)",
        "════════════════════════════════════════════════════════════════════",
        ""
      ])

-- run_gates.sh's `[ -z "${VAR:-}" ]`: SET-BUT-EMPTY counts as unset.
envSet : String -> <IO> Bool
envSet name = envOr name "" /= ""

staleRefusal : Bool -> String -> List Gate -> <IO> Option String
staleRefusal True _ _ = None
staleRefusal False root gs =
  if envSet "CI" || envSet "NO_STALE_CHECK" then
    None
  else
    let names = sortUniqS (selectedOracles gs ++ scrapedOracles root gs)
    let newest = newestSourceMtime root
    match staleOf root newest names
      [] => None
      stale => Some (staleBanner (multicallOracles root) stale)

-- ── running one gate ────────────────────────────────────────────────────────

-- HONOR THE SHEBANG, do not hardcode `sh`.  Six gates under test/ and all 22
-- sqlite oracles are `#!/usr/bin/env bash` and use bashisms; under dash all 22
-- sqlite gates FAIL while passing perfectly when invoked directly, and "the
-- gate ran under an interpreter it wasn't written for" is the purest form of a
-- harness bug wearing a compiler bug's clothes (test/run_gates.sh:105-115).
shellFor : String -> <IO> String
shellFor script = match readFile script
  Err _ => "sh"
  Ok src => if strContains "bash" (firstLineOf src) then "bash" else "sh"

firstLineOf : String -> String
firstLineOf s = match splitNl s
  [] => ""
  l :: _ => l

-- The invocation.  `runCommand` takes no environment and Medaka has no setEnv,
-- so the environment goes through POSIX `env` — the same device
-- build_cmd.withEmitHalf uses.  The variables mirror run_gates.sh's exports
-- (defaults only: an explicit value in this process's environment already won,
-- via envOr, before it got here).  `JOBS=1` because this runner is sequential
-- (see the note on --jobs).
--
-- `timeout -k 5s <N>s` is GNU coreutils' (present on this box and on every CI
-- runner — CI is 100% ubuntu-latest, [B-CI-UBUNTU-ONLY]).  It exits 124 on the
-- SIGTERM path and 137 when the -k grace period had to escalate to SIGKILL;
-- both are reported as a timeout, with the raw code still printed so a genuine
-- 137 from elsewhere (an OOM kill, say) is not hidden by the label.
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

-- What runs a gate, and the label its result lines carry.
--
-- `kind = "exec"` is a script, so the interpreter comes from its shebang
-- (shellFor).  `kind = "native"` is a `*_test.mdk` module run by the compiler's
-- own test runner: `medaka test --native --json` exits 0 both when every
-- `test`/doctest/prop declaration passed AND when the module has none to run
-- at all (or `--filter` matched nothing) — exit code alone cannot tell those
-- two apart, so `runOneGate` also parses the `--json` summary to set
-- `GateResult.vacuous`, and `gateOk` reads both (#2633).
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

-- The `passed`/`failed` counts from a `medaka test --native --json`
-- envelope's `summary` object, or `None` when the output isn't that shape
-- (not JSON, or missing either field) — which this treats as "can't tell",
-- never as vacuous, so a native gate that fails before it can print a
-- summary is reported through its exit code exactly as before, not
-- misreported as vacuous.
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

-- A `kind = "native"` gate is vacuous when it exited 0 (so `gateInvocation`'s
-- exit-code contract is satisfied) but its own `--json` summary shows zero
-- assertions ran — the case `--filter`-matched-nothing and the zero-`test`-decl
-- case both collapse into (#2633).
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
  | isEmptyStrs g.prepare = None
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

-- ── the sequential loop ─────────────────────────────────────────────────────
--
-- ⚠️ SEQUENTIAL, and `--jobs` IS ACCEPTED BUT IGNORED.  Medaka has no
-- concurrency primitive to build a job pool out of: `runCommand` is a single
-- BLOCKING call and stdlib/runtime.mdk has no fork/waitpid/spawn extern (derive:
-- `grep -n 'fork\|waitPid\|spawn' stdlib/runtime.mdk` — nothing).
-- `run_gates.sh` gets its pool from `xargs -P`, which needs either a new extern
-- or a generated shell script that would have to re-own the scratch, timeout and
-- capture services this command exists to provide natively.  Rather than fake
-- it, `--jobs` is parsed, honoured in the report as the requested value, and
-- reported in the summary as `sequential` — see the report's Notes.
runGatesLoop : RunEnv -> List Gate -> List GateResult -> <IO> List GateResult
runGatesLoop _ [] acc = reverseL acc
runGatesLoop env (g :: gs) acc =
  let r = runOneGate env g
  putStr (resultLine r)
  flushStdout ()
  runGatesLoop env gs (r :: acc)

-- ── failure output ──────────────────────────────────────────────────────────
--
-- Print the failing gate's output.  run_gates.sh discarded it for a long time,
-- which made a red CI shard undiagnosable (its mktemp dir dies with the runner);
-- the fix there was to tail the log, and the bound is 200 lines because
-- `diff_compiler_must_fail` alone prints 77 on a single drained row.
--
-- STDOUT AND STDERR ARE PRINTED SEPARATELY AND BOTH ARE PRINTED ([B-STDERR]):
-- the stale-binary warning is stderr-only, and a gate that fails BECAUSE its
-- binary is stale says so nowhere else.

-- The offset just PAST the `want`-th newline — i.e. where the last
-- `total - want` lines begin.  Sliced out of the original string rather than
-- dropped off the head of `splitNl`'s list and rejoined: one pass over the
-- string, no intermediate list, for a 200-line output bound.
afterNewlines : Array Char -> Int -> Int -> Int -> Int
-- Bound: a where-local go over this signature is let-generalised and dictionary-passes the loop (#4921, MonoLocalBinds).
-- lint-disable-next-line rule-threaded-invariant
afterNewlines cs i len want
  | i >= len = len
  | want <= 0 = i
  | arrayGetUnsafe i cs == '\n' = afterNewlines cs (i + 1) len (want - 1)
  | otherwise = afterNewlines cs (i + 1) len want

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

failureDetails : List GateResult -> String
failureDetails [] = ""
failureDetails (r :: rs)
  | gateOk r = failureDetails rs
  | otherwise = failureDetail r ++ failureDetails rs

-- ── summary + report ────────────────────────────────────────────────────────

countOk : List GateResult -> Int
countOk [] = 0
countOk (r :: rs) = (if gateOk r then 1 else 0) + countOk rs

failingNames : List GateResult -> List String
failingNames [] = []
failingNames (r :: rs)
  | gateOk r = failingNames rs
  | otherwise = r.name :: failingNames rs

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
export
runReportJson : Int -> List GateResult -> String
runReportJson jobs rs =
  render
    (jObject [
      ("jobs", JInt jobs),
      ("parallel", JBool False),
      ("ok", JInt (countOk rs)),
      ("failing", JInt (listLen rs - countOk rs)),
      ("gates", jArray (map resultJson rs)),
    ])

-- ── the dry run ─────────────────────────────────────────────────────────────
--
-- The resolved INVOCATION PLAN, executing nothing.  One line per gate, in
-- registry order, carrying exactly what `run` would do: the interpreter, the
-- absolute script path, the fuse, and the oracles the stale check will consult.
-- The script path is the field a parity diff against `run_gates.sh`'s own
-- resolved gate list compares.
dryLine : RunEnv -> Gate -> <IO> String
dryLine env g =
  let script = "\{env.root}/\{g.run}"
  let (sh, _cmd) =
    if fileExists script then gateInvocation env g script else ("sh", [])
  let orc = if isEmptyStrs g.oracles then "-" else joinWith "," g.oracles
  "\{g.name}\t\{sh}\t\{script}\ttimeout=\{intToString (timeoutFor env.timeoutOverride g.cost)}s\toracles=\{orc}\n"

dryLines : RunEnv -> List Gate -> <IO> String
dryLines _ [] = ""
dryLines env (g :: gs) = dryLine env g ++ dryLines env gs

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

-- withStrictDash: see the note near the imports above.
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

-- `--timeout`/`--jobs` stay plain `value` flags (not `args.mdk`'s `intValue`)
-- so the pre-existing bespoke invalid-integer wording survives untouched —
-- `intValue`'s own sentence ("expected an integer, got 'x'") is not one of
-- this slice's six C2 sites and is not licensed to normalize.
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

-- The selection half, shared with `list`: read the registry, apply the
-- selectors, and treat a zero-gate selection as a HARD ERROR.  A mistyped
-- pattern that silently selects nothing is how a shard certifies coverage of a
-- gate that never ran (test/run_gates.sh:181).
selectFor : String ->
  List String ->
  List Selector ->
  String ->
  Result String (List Gate)
selectFor path tokens sels src = match parseRegistry src
  Err m => Err "medaka gate run: \{m}"
  Ok gates => match selectGates sels gates
    [] =>
      if isEmptyStrs tokens then
        Err "medaka gate run: \{path} contains no gates"
      else
        Err "medaka gate run: no gates match: \{joinSpace tokens}"
    sel => Ok sel

runEnvFor : RunArgs -> <IO> RunEnv
runEnvFor a =
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  RunEnv {
    root = root,
    medaka = envOr "MEDAKA" "\{root}/medaka",
    emitter = envOr "MEDAKA_EMITTER" "\{root}/medaka_emitter",
    scratchRoot = scratchRootOf (),
    timeoutOverride = a.timeoutSecs,
  }

-- Write the timing report, if one was asked for.  A failed write is LOUD: a
-- silently-absent report is exactly the shape of hole this registry exists to
-- close.
writeReport : Option String -> String -> <IO> Bool
writeReport None _ = True
writeReport (Some p) body = match writeFile p body
  Err m =>
    ePutStrLn
      "medaka gate run: could not write --report \{p}: \{hostTextAt p m}"
    False
  Ok _ => True

summaryLine : Int -> List GateResult -> String
summaryLine jobs rs =
  let ok = countOk rs
  let bad = listLen rs - ok
  "\n=== gate run: \{intToString ok} ok, \{intToString bad} failing (\{intToString (listLen rs)} gates, --jobs \{intToString jobs} requested, run SEQUENTIALLY) ===\n"

-- Everything after the gates have run: details, summary, report, exit code.
finishRun : RunArgs -> List GateResult -> <IO> Unit
finishRun a rs =
  let wrote = writeReport a.report (runReportJson a.jobs rs ++ "\n")
  let _ = if a.json then putStr (runReportJson a.jobs rs ++ "\n")
  let _ = if a.json then () else putStr (failureDetails rs)
  let _ = if a.json then () else putStr (summaryLine a.jobs rs)
  let bad = failingNames rs
  let _ =
    if a.json || isEmptyStrs bad then
      ()
    else
      putStr "FAILING: \{joinSpace bad}\n"
  if isEmptyStrs bad && wrote then exit 0 else exit 1

runSelected : RunArgs -> List Gate -> <IO> Unit
runSelected a gs =
  let env = runEnvFor a
  if a.dryRun then
    putStr (dryLines env gs)
  else match staleRefusal a.noStaleCheck env.root gs
    Some banner =>
      ePutStr banner
      exit 1
    None => finishRun a (runGatesLoop env gs [])

runRunCmdBody : List String -> <IO> Unit
runRunCmdBody argv = match parseRunArgs argv
  Err m => emit (Err m)
  Ok a => match parseSelectors a.selectors []
    Err m => emit (Err "medaka gate run: \{m}")
    Ok sels =>
      let path = registryPath a.registry
      match readFile path
        Err m => emit (Err (registryReadError "run" m))
        Ok src => match selectFor path a.selectors sels src
          Err m => emit (Err m)
          Ok gs => runSelected a gs

-- ── `gate verify` ───────────────────────────────────────────────────────────
--
-- The drift gate (docs/ops/GATE-REGISTRY-DESIGN.md §3).  TEXT-ONLY,
-- no build — runs everywhere, cheap.  Each check is its own violation class:
--
--   1. every gate CANDIDATE — test/preflight.sh's own `_gate_candidates`
--      (tracked-or-untracked `*.sh`, MINUS every name in
--      test/CI-COVERAGE-TOOLS.txt) — is ENROLLED (some entry's `run` equals
--      its path) or excluded there.  No third state.  This runs the SAME two
--      `git ls-files` calls preflight's own `_gate_candidates` does, rather
--      than re-deriving the universe — see the packet's own warning: any
--      drift here would make `verify` green over a corpus S-2 already
--      reconciled, proving nothing.  One deliberate difference from
--      preflight's copy: `_gate_candidates` also drops a candidate with
--      `[ -f "$ROOT/$_rel" ] || continue` (a path tracked in the index but
--      absent from the working tree, e.g. deleted-but-uncommitted);
--      `gateCandidates` below applies no such filter, so a candidate can
--      surface here that preflight would already have dropped.  Check 2
--      below (`run` target exists on disk) still catches the same case for
--      any REGISTERED gate, so the only exposure is an unenrolled candidate
--      of this exact shape — narrow enough that this is a stated, not a
--      silent, gap.
--   2. every entry's `run` target exists on disk.
--   3. every entry's non-empty `oracles` names a real
--      `test/build_oracles.sh --list` entry.
--   4. every entry is reachable by at least one selector.  Under today's
--      schema this is TRIVIALLY true for every well-formed entry (a literal
--      glob always matches itself) — the one shape that can fail is an entry
--      whose `name` itself contains a `:`, which the BARE-sugar CLI form
--      misparses as an unknown `field:` prefix (`parseSelector`) even though
--      the explicit `name:<name>` form still finds it.  Both are checked
--      here.
--   5. every `corpus` entry is a DIRECTORY that exists on disk (S-5).  A
--      corpus value is a literal path, never a glob, so this is a real check
--      and it is the one that catches bulk data rot: a fixture directory
--      renamed out from under the registry silently stops selecting its
--      consumers, which is a QUIETER failure than a red gate.
--   6-11. entry names are unique, safe to interpolate into ci.yml and a shell
--      word, and `cost`, `tiers` and `migration` carry declared values; a
--      `shell:*` migration is paired with its run script's own
--      `shell-because:` header.  Each is written up at its definition below.
--
--   12. every file a gate can be seen to read is named by its row ("what a gate
--      reads, against its row" below).
--
-- `sources` is deliberately NOT checked for existence, and that is not an
-- oversight: a `sources` value is a GLOB (`compiler/*/*.mdk`, `stdlib/*`),
-- every `*`/`?` string is syntactically valid by construction, and a glob that
-- matches nothing TODAY can be exactly right (it names where a file will land).
-- "Exists on disk" is a question `corpus` can answer and `sources` cannot.

nonBlank : String -> Bool
nonBlank s = trimAscii s /= ""

-- The exact two invocations test/preflight.sh's `_gate_candidates` makes,
-- scoped to THIS worktree (never a bare filesystem walk — this box keeps many
-- agent worktrees, and `git ls-files` stays scoped to the working tree it is
-- run in).
--
-- FAILS LOUD, not `[]` — a spawn failure or a nonzero `git` exit (the classic
-- "detected dubious ownership" exit 128 a container/shared runner produces)
-- must not read as "zero candidates," which `verifyClasses`' check 1 cannot
-- tell apart from a genuinely clean tree.  `toolNames`/`knownOracles` below
-- stay `Err _ => []` on purpose — that failure direction is SAFE for them
-- (every ledgered tool/oracle reports as *missing*, which reds loud) — but an
-- empty candidate list can't itself say "verify couldn't check anything," so
-- this one needs an explicit top-level error instead.
gitLsFilesSh : String ->
  List String ->
  String ->
  <IO> Result String (List String)
gitLsFilesSh root args pattern = gitLsFiles root (args ++ [pattern])

gitLsFiles : String -> List String -> <IO> Result String (List String)
gitLsFiles root args =
  match runCommandOk "git" (["-C", root, "ls-files"] ++ args)
    Err e => Err "git ls-files failed: \{e}"
    Ok (out, _) => Ok (filterList nonBlank (splitNl out))

-- Every candidate for ONE glob pattern, tracked or untracked.
candidatesFor : String -> String -> <IO> Result String (List String)
candidatesFor root pattern = do
  tracked <- gitLsFilesSh root [] pattern
  map (tracked ++ _) (gitLsFilesSh root ["-o", "--exclude-standard"] pattern)

-- Check 1's candidate universe: every `.sh` (the original corpus) PLUS every
-- `test/*_test.mdk` — the [P-TEST-SIBLING] native-gate naming convention
-- (`compiler/types/registry_test.mdk` tests `registry.mdk`; a gate's own
-- `run` module lives at `test/<name>_test.mdk`, e.g.
-- `test/effect_set_domain_test.mdk`) — so a native test module nobody
-- enrolled is flagged exactly like an unenrolled `.sh` script, rather than
-- silently invisible to `gate verify` (#2633).
-- git's pathspec glob does NOT stop `*` at `/` (`test/*_test.mdk` matches
-- `test/construct_fixtures/prop_test.mdk`, a data fixture some OTHER gate
-- reads, not a gate module of its own) — measured:
-- `git ls-files 'test/*_test.mdk'`, so the glob's matches are narrowed to the
-- top level of `test/` before joining the `.sh` candidates.
--
-- That narrowing bounds the census rather than describing every native gate.
-- A project's floor gate is a native `run` under its OWN `test/` directory
-- (`gzip/test/deflate_oracle_test.mdk`), which this corpus does not reach and so
-- gets no orphan protection. Widening to `*/test/*_test.mdk` would reach it
-- and would also sweep in ~29 `pds/test/*_test.mdk` and `sqlite/test/*_test.mdk`
-- modules that are in-language test suites some project gate RUNS, not gates
-- of their own — none is any entry's `run`, so every one would report
-- unenrolled. A census cannot tell those two apart by path, so it stops where
-- it can still be right.
directlyUnderTest : String -> Bool
directlyUnderTest p = listLen (splitOnChar '/' p) == 2

gateCandidates : String -> <IO> Result String (List String)
gateCandidates root = do
  shScripts <- candidatesFor root "*.sh"
  map
    (nativeTests =>
      sortUniqS (shScripts ++ filterList directlyUnderTest nativeTests))
    (candidatesFor root "test/*_test.mdk")

-- test/CI-COVERAGE-TOOLS.txt: one non-comment, non-blank line per excluded
-- tool, keyed by its FIRST whitespace-separated token (repo-relative path,
-- no `.sh`) — the same `awk 'NF { print $1 }'` preflight.sh runs.
liveLine : String -> Bool
liveLine l = nonBlank l && not (startsWith "#" (trimAscii l))

firstToken : String -> String
firstToken l = firstNonBlankTok (splitOnChar ' ' l)

firstNonBlankTok : List String -> String
firstNonBlankTok [] = ""
firstNonBlankTok (x :: xs) = if nonBlank x then x else firstNonBlankTok xs

toolNames : String -> <IO> List String
toolNames root = match readFile (joinPath root "test/CI-COVERAGE-TOOLS.txt")
  Err _ => []
  Ok src =>
    filterList nonBlank (map firstToken (filterList liveLine (splitNl src)))

stripSh : String -> String
stripSh p = if endsWith ".sh" p then stringSlice 0 (stringLength p - 3) p else p

allRuns : List Gate -> List String
allRuns [] = []
allRuns (g :: gs) = g.run :: allRuns gs

-- Check 1: every candidate is enrolled (its path is some entry's `run`) or
-- excluded (its path minus `.sh` is in test/CI-COVERAGE-TOOLS.txt).
unenrolledViolations : List String -> List String -> List String -> List String
unenrolledViolations tools runs xs0 = go xs0
  where
    go [] = []
    go (c :: cs)
      | contains (stripSh c) tools = go cs
      | contains c runs = go cs
      | otherwise =
        "unenrolled: \{c}  (not a `run` in test/gates.toml, not listed in test/CI-COVERAGE-TOOLS.txt)"
          :: go cs

-- Check 2: every entry's `run` target exists on disk (S-1/S-2's decision:
-- `run` is already the resolved relative path — a plain file-exists check,
-- not a re-glob against run_gates.sh's two-glob rule).
runTargetViolations : String -> List Gate -> <IO> List String
runTargetViolations _ [] = []
runTargetViolations root (g :: gs) =
  let rest = runTargetViolations root gs
  if fileExists "\{root}/\{g.run}" then
    rest
  else
    "\{g.name}: run target does not exist: \{g.run}" :: rest

-- Check 3: every non-empty oracle name is one of build_oracles.sh's own
-- ENTRIES (via its `--list` mode — no clang/libgc needed, builds nothing).
knownOracles : String -> <IO> List String
knownOracles root =
  match runCommand "sh" ["\{root}/test/build_oracles.sh", "--list"]
    Err _ => []
    Ok (_, out, _) => filterList nonBlank (splitNl out)

-- The ENTRIES names the multicall oracle serves (`--multicall-names`): no CI
-- row builds them, and one rebuild refreshes them all.
multicallOracles : String -> <IO> List String
multicallOracles root =
  match runCommand "sh" ["\{root}/test/build_oracles.sh", "--multicall-names"]
    Err _ => []
    Ok (_, out, _) => filterList nonBlank (splitNl out)

-- Two probe names build_oracles.sh deliberately does NOT list in ENTRIES,
-- because a DIFFERENT script builds them (test/wasm/build_wasm_oracle.sh) —
-- build_oracles.sh's own `_foreign` comment names exactly these two ("the
-- emit probes ... are not in ENTRIES at all; they are built by
-- test/wasm/build_wasm_oracle.sh"). Named here rather than re-derived, the
-- same "named exception" shape test/diff_compiler_project_enrolment.sh's
-- UNIVERSAL_GATES uses — treating them as unknown would red `verify` on the
-- clean tree over a probe that is real and does get built, just not by this
-- script.
foreignOracles : List String
foreignOracles = ["wasm_emit_typed_main", "wasm_emit_modules_main"]

oracleNamesMissing : List String -> String -> List String -> List String
oracleNamesMissing known gname xs0 = go xs0
  where
    go [] = []
    go (o :: os)
      | contains o known || contains o foreignOracles = go os
      | otherwise =
        "\{gname}: oracle not known to `test/build_oracles.sh --list` (nor the wasm-foreign set): \{o}"
          :: go os

oracleTargetViolations : List String -> List Gate -> List String
oracleTargetViolations _ [] = []
oracleTargetViolations known (g :: gs) =
  oracleNamesMissing known g.name g.oracles ++ oracleTargetViolations known gs

-- Check 4: every entry is reachable by at least one selector.  See the block
-- comment above for why this is near-vacuous under today's schema, and the
-- one shape (a `:` in `name`) that is not.
anyNamed : String -> List Gate -> Bool
anyNamed _ [] = False
anyNamed n (g :: gs) = g.name == n || anyNamed n gs

reachabilityFor : List Gate -> Gate -> List String
reachabilityFor all g = match parseSelector g.name
  Err m => [
    "\{g.name}: its own name is not a valid bare selector (\{m}) — reachable only via an explicit `name:\{g.name}`, not the bare CLI form",
  ]
  Ok sel =>
    if anyNamed g.name (selectGates [sel] all) then
      []
    else
      [
        "\{g.name}: `name:\{g.name}` does not select this entry (registry/selector bug)",
      ]

reachabilityViolations : List Gate -> List Gate -> List String
reachabilityViolations _ [] = []
reachabilityViolations all (g :: gs) =
  reachabilityFor all g ++ reachabilityViolations all gs

-- Check 5 (S-5): every `corpus` entry is a real DIRECTORY.  `listDir` is the
-- discriminator — `fileExists` is true for a plain file too, and a corpus
-- value that has decayed from a directory into a file is exactly the drift
-- worth naming.
dirExists : String -> <IO> Bool
dirExists p = match listDir p
  Err _ => False
  Ok _ => True

corpusDirsMissing : String -> String -> List String -> <IO> List String
corpusDirsMissing root gname xs0 = go xs0
  where
    go [] = []
    go (c :: cs) =
      let rest = go cs
      if dirExists (joinPath root c) then
        rest
      else
        "\{gname}: corpus directory does not exist: \{c}" :: rest

corpusTargetViolations : String -> List Gate -> <IO> List String
corpusTargetViolations _ [] = []
corpusTargetViolations root (g :: gs) =
  corpusDirsMissing root g.name g.corpus ++ corpusTargetViolations root gs

-- Check 6 (#2199): entry `name`s are UNIQUE.  Two entries sharing a name were
-- merely redundant while the registry only described gates; with `shard` on
-- the entry they are a GENERATION HAZARD — "which matrix row does `foo` go
-- in" stops having one answer, and the generator would have to pick, silently.
-- Nothing else catches it: `run` targets, oracles and corpora would all still
-- exist, and check 4's reachability is satisfied by EITHER twin.
gateNames : List Gate -> List String
gateNames [] = []
gateNames (g :: gs) = g.name :: gateNames gs

countName : String -> List Gate -> Int
countName _ [] = 0
countName n (g :: gs) = (if g.name == n then 1 else 0) + countName n gs

dupNameFrom : List Gate -> List String -> List String
dupNameFrom _ [] = []
dupNameFrom gates (n :: ns) =
  let k = countName n gates
  let rest = dupNameFrom gates ns
  if k > 1 then
    "\{n}: \{intToString k} entries share this name — a gate's shard row must not be ambiguous"
      :: rest
  else
    rest

duplicateNameViolations : List Gate -> List String
duplicateNameViolations gates = dupNameFrom gates (sortUniqS (gateNames gates))

-- Check 6b (#3335): derived `baselineKey`s are UNIQUE across entries, unless
-- the collision is declared.  The key is deliberately non-injective (an
-- `X_test.mdk` inherits `X.sh`'s cost history), so two entries whose `run`
-- paths differ can derive the same key and silently share one cost-history
-- row.  A migration that does this on purpose says so with a per-row
-- `shares_baseline_with = "<other entry>"`: a collision group is allowed when
-- every entry but exactly one (the anchor) names another member of the group.  The declaration is
-- checked for staleness so it cannot outlive the collision it excuses.
namesWithKey : String -> List Gate -> List String
namesWithKey _ [] = []
namesWithKey k (g :: gs) =
  if baselineKey g.run == k then
    g.name :: namesWithKey k gs
  else
    namesWithKey k gs

findGate : String -> List Gate -> Option Gate
findGate _ [] = None
findGate n (g :: gs) = if g.name == n then Some g else findGate n gs

-- True when `g` declares a partner that exists, is another entry, and has the
-- same derived key.
declaresLiveShare : List Gate -> Gate -> Bool
declaresLiveShare gates g
  | g.sharesBaselineWith == "" = False
  | g.sharesBaselineWith == g.name = False
  | otherwise = match findGate g.sharesBaselineWith gates
    None => False
    Some o => baselineKey o.run == baselineKey g.run

countUndeclared : List Gate -> List String -> Int
countUndeclared _ [] = 0
countUndeclared gates (n :: ns) =
  let rest = countUndeclared gates ns
  match findGate n gates
    Some g => if declaresLiveShare gates g then rest else rest + 1
    None => rest + 1

dupKeyFrom : List Gate -> List String -> List String
dupKeyFrom _ [] = []
dupKeyFrom gates (k :: ks) =
  let owners = namesWithKey k gates
  let rest = dupKeyFrom gates ks
  let open = countUndeclared gates owners
  if listLen owners < 2 || open == 1 then
    rest
  else if open == 0 then
    "\{k}: entries \{joinWith ", " owners} all declare shares_baseline_with, so the group has no anchor row — exactly one entry must stay unhatched"
      :: rest
  else
    "\{k}: entries \{joinWith ", " owners} derive the same baselineKey — their cost histories would be spliced together; declare a deliberate migration with shares_baseline_with"
      :: rest

staleShareViolations : List Gate -> List String
staleShareViolations [] = []
staleShareViolations all = staleShareFrom all all

staleShareFrom : List Gate -> List Gate -> List String
staleShareFrom _ [] = []
staleShareFrom all (g :: gs) =
  let rest = staleShareFrom all gs
  if g.sharesBaselineWith == "" || declaresLiveShare all g then
    rest
  else
    "\{g.name}: stale shares_baseline_with '\{g.sharesBaselineWith}' — it must name another entry deriving the same baselineKey; remove it once the old entry is gone"
      :: rest

duplicateBaselineKeyViolations : List Gate -> List String
duplicateBaselineKeyViolations gates =
  dupKeyFrom gates (sortUniqS (map (g => baselineKey g.run) gates))
    ++ staleShareViolations gates

-- Check 7 (#2204): every `name` — a gate's and a `[[shard]]` row's — is inside
-- a CONSERVATIVE CHARSET.
--
-- ⚠️ A name is not just an identifier here, it is INTERPOLATED INTO TWO
-- LANGUAGES it does not control.  `medaka gate ci` emits a gate name into
-- ci.yml as a single-quoted word inside a double-quoted YAML scalar
-- (`pattern: "'a' 'b'"`), which the job then hands to `sh test/run_gates.sh`
-- as an UNQUOTED shell word; and a `[[shard]]` name is emitted as a bare YAML
-- scalar (`- name: tools`) that also becomes the required status-check context
-- `gates (<name>)`.  A `'`, `"`, `$`, backtick, `;`, `&`, `|`, `<`, `>`, `(`,
-- `)`, `#`, `:`, a space or a newline in a name therefore does not produce a
-- bad NAME — it produces a different WORKFLOW, or a different COMMAND, with no
-- error anywhere in this tool.  Nothing else in `verify` looks at a name's
-- spelling: check 4 (reachability) proves a name is selectable, and a name
-- full of metacharacters is perfectly selectable.
--
-- The allowed set is `[A-Za-z0-9_./]`, first character alphanumeric or `_`.
-- DERIVED, not chosen: it is exactly the set the whole committed registry
-- already uses (`grep '^name = "' test/gates.toml | tr -d 'A-Za-z0-9_./'`
-- yields nothing), so it forbids only spellings nothing has ever needed.  `/`
-- is in because out-of-`test/` gates are named by path (`pds/test/repo_vectors`);
-- `-` is out because a leading one reads as a flag to every consumer, and no
-- name uses one.
nameCharOk : String -> Bool
nameCharOk c
  | c >= "a" && c <= "z" = True
  | c >= "A" && c <= "Z" = True
  | c >= "0" && c <= "9" = True
  | c == "_" = True
  | c == "." = True
  | c == "/" = True
  | otherwise = False

nameLeadOk : String -> Bool
nameLeadOk c
  | c == "." = False
  | c == "/" = False
  | otherwise = nameCharOk c

nameCharsOk : Array Char -> Int -> Int -> Bool
nameCharsOk cs i0 n = go i0
  where
    go i
      | i >= n = True
      | nameCharOk (charToStr (arrayGetUnsafe i cs)) = go (i + 1)
      | otherwise = False

-- The first character outside the set, as `<char>` at 1-based position — the
-- message has to name WHICH byte, or the reader is left eyeballing a string
-- whose whole problem is that it contains something invisible.
firstBadChar : Array Char -> Int -> Int -> String
firstBadChar cs i0 n = go i0
  where
    go i
      | i >= n = "(none)"
      | not (nameCharOk (charToStr (arrayGetUnsafe i cs))) =
        "'\{charToStr (arrayGetUnsafe i cs)}' at position \{intToString (i + 1)}"
      | otherwise = go (i + 1)

unsafeName : String -> String -> List String
unsafeName kind n
  | n == "" = [
    "(empty): a \{kind} name is empty — it cannot be selected, quoted or generated",
  ]
  | not (nameLeadOk (stringSlice 0 1 n)) =
    ["\{n}: \{kind} name must start with a letter, a digit or '_'"]
  | not (nameCharsOk (stringToChars n) 0 (stringLength n)) = [
    "\{n}: \{kind} name contains \{firstBadChar (stringToChars n) 0 (stringLength n)} — allowed characters are letters, digits, '_', '.' and '/' (a name is emitted into ci.yml and re-read as an unquoted shell word)",
  ]
  | otherwise = []

unsafeGateNames : List Gate -> List String
unsafeGateNames [] = []
unsafeGateNames (g :: gs) = unsafeName "gate" g.name ++ unsafeGateNames gs

unsafeShardNames : List Shard -> List String
unsafeShardNames [] = []
unsafeShardNames (s :: ss) =
  unsafeName "shard row" s.name ++ unsafeShardNames ss

unsafeNameViolations : List Gate -> List Shard -> List String
unsafeNameViolations gates shs = unsafeGateNames gates ++ unsafeShardNames shs

-- Check 8 (FR-5, review finding S2-3): every entry's `cost` is one of the
-- THREE classes `timeoutFor` actually matches (`cheap`/`medium`/`heavy`).
-- `cost` is a required TOML string with no enum check at parse time, so a
-- typo (`cost = "banana"`) would otherwise fall through `timeoutFor`'s `otherwise =
-- 900` fallback silently — same kill timeout as `medium`, but with no
-- registry-level signal that anything was wrong, and `gate budget` clause
-- (b) grading it against `medium`'s ceiling without ever having declared it.
costClassOk : String -> Bool
costClassOk c = c == "cheap" || c == "medium" || c == "heavy"

invalidCostViolations : List Gate -> List String
invalidCostViolations [] = []
invalidCostViolations (g :: gs)
  | costClassOk g.cost = invalidCostViolations gs
  | otherwise =
    "\{g.name}: cost '\{g.cost}' is not one of cheap/medium/heavy"
      :: invalidCostViolations gs

-- A gate of the merge tier runs on a pull request only when a changed path
-- selects it, so a row that names nothing it reads is a gate the merge queue is
-- the first to run.
unselectableViolations : List Gate -> List String
unselectableViolations gates =
  map unselectableText (filterList neverSelected gates)

neverSelected : Gate -> Bool
neverSelected g =
  anyEqStr "merge" g.tiers && isEmptyStrs g.sources && isEmptyStrs g.corpus

unselectableText : Gate -> String
unselectableText g =
  "\{g.name}: `sources` and `corpus` are both empty, so no changed path selects this merge-tier gate — name what it reads"

-- Check 9 (S-tier-is-data, #2181): every entry's `tiers` is a well-formed set of
-- RUN TOKENS.  A bare `tier : String` has no enum check either, but a bad
-- value there can only mis-answer a `tier:` selector; a bad value HERE also
-- mis-answers `test/diff_compiler_tier_drift.sh`, which compares these tokens
-- against the workflows.  A drift gate whose declared side can be arbitrary
-- text is a drift gate that reports on typos rather than on drift.
tierNameOk : String -> Bool
tierNameOk t = t == "merge" || t == "nightly" || t == "ondemand"

-- Whether a run token carries a `/` at all — the presence of a mode
-- separator, not the mode text itself. `modePartOf` alone cannot answer this:
-- it returns `""` both for "no `/`" (`"merge"`) and for "`/` present, empty
-- suffix" (`"ondemand/"`), so a caller that only tests `modePartOf tok /= ""`
-- cannot tell the two apart (F10, #2181 review finding). A token is longer
-- than its own tier part exactly when a `/` follows the tier.
hasModeSep : String -> Bool
hasModeSep tok = stringLength tok > stringLength (tierPartOf tok)

-- `ondemand` means "nothing invokes this automatically".  It cannot carry a
-- mode (there is no invocation for a mode to differ from) and cannot sit beside
-- another tier (a gate that runs somewhere is not on demand) — both would be
-- claims the drift gate must then reconcile with an empty derivation.
tierTokenErrors : String -> String -> List String
tierTokenErrors gname tok
  | not (tierNameOk (tierPartOf tok)) = [
    "\{gname}: run token '\{tok}' — tier '\{tierPartOf tok}' is not one of merge/nightly/ondemand",
  ]
  | tierPartOf tok == "ondemand" && hasModeSep tok = [
    "\{gname}: run token '\{tok}' — 'ondemand' cannot carry a mode; nothing invokes the gate, so there is no invocation for a mode to differ from",
  ]
  | otherwise = []

tierTokensErrors : String -> List String -> List String
tierTokensErrors _ [] = []
tierTokensErrors gname (t :: ts) =
  tierTokenErrors gname t ++ tierTokensErrors gname ts

hasOndemand : List String -> Bool
hasOndemand [] = False
hasOndemand (t :: ts) = tierPartOf t == "ondemand" || hasOndemand ts

invalidTiersViolations : List Gate -> List String
invalidTiersViolations [] = []
invalidTiersViolations (g :: gs) =
  gateTiersErrors g ++ invalidTiersViolations gs

-- Tiers must be sorted and unique, which strictly ascending says in one
-- predicate.  Sorted keeps a registry diff readable as a change of fact; unique
-- stops one run being declared twice, which would let a duplicate stand in for
-- a missing tier.
gateTiersErrors : Gate -> List String
gateTiersErrors g
  | isEmptyStrs g.tiers = [
    "\{g.name}: tiers is empty — every gate has at least one run; a gate nothing invokes is tiers = [\"ondemand\"]",
  ]
  | not (isSortedBy (<) g.tiers) =
    ["\{g.name}: tiers \{joinWith " " g.tiers} is not sorted and unique"]
  | hasOndemand g.tiers && listLen g.tiers > 1 = [
    "\{g.name}: tiers \{joinWith " " g.tiers} mixes 'ondemand' with a real run — 'ondemand' means nothing invokes this gate, so it appears alone or not at all",
  ]
  | otherwise = tierTokensErrors g.name g.tiers

-- Check 10 (#2591): every entry's `migration` is one of the destinations
-- the schema comment in `compiler/tools/gate_registry.mdk` defines.  `migration` is a required TOML string with
-- no enum check at parse time, exactly like `cost` before check 8 — and a
-- migration value nothing recognizes is worse than a typo'd cost, because the
-- whole point of the field is that a wave of the epic can select on it.  A
-- misspelled destination selects into no wave and reads as "already handled".
migrationClassOk : String -> Bool
migrationClassOk m =
  m == "native-wrap"
    || m == "native-rewrite"
    || m == "shell:trust-anchor"
    || m == "shell:instrumentation"
    || m == "shell:external-harness"
    || m == "blocked:interactive-handle"
    || m == "blocked:concurrent-spawn"
    || m == "blocked:detached-process"
    || m == "split-first"
    || m == "inverted-polarity"
    || m == "done"

migrationClassNames : String
migrationClassNames =
  "native-wrap/native-rewrite/shell:trust-anchor/shell:instrumentation/shell:external-harness/blocked:interactive-handle/blocked:concurrent-spawn/blocked:detached-process/split-first/inverted-polarity/done"

invalidMigrationViolations : List Gate -> List String
invalidMigrationViolations [] = []
invalidMigrationViolations (g :: gs)
  | migrationClassOk g.migration = invalidMigrationViolations gs
  | otherwise =
    "\{g.name}: migration '\{g.migration}' is not one of \{migrationClassNames}"
      :: invalidMigrationViolations gs

-- Check 13 (#4089): `link` names the link profile run_gates.sh gives the gate's
-- builds.  An unrecognized value would silently run as the production link,
-- which is the cost this field exists to remove.
invalidLinkViolations : List Gate -> List String
invalidLinkViolations [] = []
invalidLinkViolations (g :: gs)
  | g.link == "production" || g.link == "differential" =
    invalidLinkViolations gs
  | otherwise =
    "\{g.name}: link '\{g.link}' is not one of production/differential"
      :: invalidLinkViolations gs

-- A `prepare` argv is a program followed by its arguments, so its first element
-- is the program and cannot be empty.  `medaka gate run` is handed only the
-- `kind = "native"` rows (`test/run_gates.sh`), so a prepare on any other row
-- would pass verify and never run.
invalidPrepareViolations : List Gate -> List String
invalidPrepareViolations [] = []
invalidPrepareViolations (g :: gs) =
  let unrun =
    if g.kind /= "native" && not (isEmptyStrs g.prepare) then
      ["\{g.name}: `prepare` runs only for a native row (kind is `\{g.kind}`)"]
    else
      []
  let noProgram = match g.prepare
    "" :: _ => ["\{g.name}: prepare has an empty first element (the program)"]
    _ => []
  unrun ++ noProgram ++ invalidPrepareViolations gs

-- Checks 11 and 12 (#2591, #2595): the two PAIRED migration families.  Both are
-- claims about the script rather than about the epic's schedule, and a claim one
-- side grants itself is not reviewable — so the reason is stated where the
-- reader of the script will see it, on a header line naming the SAME class the
-- registry names.  A mismatch is the interesting failure: a script that stops
-- being a trust anchor, or that gains the capability it was waiting for, would
-- otherwise keep its old label with nothing anywhere disagreeing.
data HeaderPairing = HeaderPairing {
  prefix : String,
  tag : String,
  claim : String,
  classes : String,
}

-- Check 11: a `shell:*` migration is an EXEMPTION — this gate is never going
-- native.
shellPairing : HeaderPairing
shellPairing = HeaderPairing {
  prefix = "shell:",
  tag = "shell-because:",
  claim = "stays-shell exemption",
  classes = "reason classes",
}

-- Check 12: a `blocked:*` migration says a runner capability the native vehicle
-- does not have yet is what holds this row in shell.  That is a different claim
-- from `native-wrap`'s "needs nothing built first", and unlike an exemption it
-- EXPIRES: the day the capability lands the row is portable.  Pairing it with
-- the script is what makes the expiry findable — the registry and the script
-- have to name the same missing capability.
blockedPairing : HeaderPairing
blockedPairing = HeaderPairing {
  prefix = "blocked:",
  tag = "blocked-because:",
  claim = "capability blocker",
  classes = "capabilities",
}

-- The class a prefixed value names (`trust-anchor`, `detached-process`), or `""`
-- for every other migration value — the "this entry needs no header" answer.
classAfterPrefix : String -> String -> String
classAfterPrefix prefix m =
  if startsWith prefix m then
    stringSlice (stringLength prefix) (stringLength m) m
  else
    ""

-- A comment line's text with its leading `#`s and spaces removed.  The header
-- is a shell comment, so the tag never starts the raw line.
stripHash : String -> String
stripHash s =
  let t = trimAscii s
  if startsWith "#" t then stripHash (stringSlice 1 (stringLength t) t) else t

-- The class token of a header line, or `None` if the line is not one.
-- `firstToken` (check 1's helper) takes the first whitespace-separated word, so
-- the rest of the line is free prose.
becauseClassOf : String -> String -> Option String
becauseClassOf tag line =
  let t = stripHash line
  if startsWith tag t then
    Some
      (firstToken
        (trimAscii (stringSlice (stringLength tag) (stringLength t) t)))
  else
    None

becauseClasses : String -> List String -> List String
becauseClasses _ [] = []
becauseClasses tag (l :: ls) = match becauseClassOf tag l
  Some c => c :: becauseClasses tag ls
  None => becauseClasses tag ls

pairedHeaderErrors : HeaderPairing -> String -> Gate -> <IO> List String
pairedHeaderErrors p root g =
  let want = classAfterPrefix p.prefix g.migration
  if want == "" then
    []
  else match readFile (joinPath root g.run)
    Err m => [
      "\{g.name}: migration '\{g.migration}' but its run script cannot be read to confirm the reason: \{g.run}: \{hostTextAt (joinPath root g.run) m}",
    ]
    Ok src => match becauseClasses p.tag (splitNl src)
      [] => [
        "\{g.name}: migration '\{g.migration}' but \{g.run} carries no '\{p.tag} \{want}' header line — a \{p.claim} the script itself never states",
      ]
      c :: _ =>
        if c == want then
          []
        else
          [
            "\{g.name}: migration '\{g.migration}' but \{g.run} states '\{p.tag} \{c}' — registry and script name different \{p.classes}",
          ]

pairedHeaderViolations : HeaderPairing ->
  String ->
  List Gate ->
  <IO> List String
pairedHeaderViolations p root xs0 = go xs0
  where
    go [] = []
    go (g :: gs) = pairedHeaderErrors p root g ++ go gs

-- ── a native gate must grade the whole process it spawns (#2823, #2890) ─────

-- Every current way a `kind = "native"` module can launch a process and get
-- back its exit code and stderr alongside stdout: the sole `<Exec>`
-- primitive (`runVerb`/`runCommandOk`, `stdlib/io.mdk`) and the bounded
-- wrappers built on it (`boundedVerb`/`boundedVerbSeconds`/`boundedInTree`,
-- `runMedaka`, `checkRunBuild` — `stdlib/test_process.mdk` and
-- `test/compiler_cli_test_support.mdk`). This is deliberately about the
-- SPAWN PRIMITIVE, not about `./medaka` specifically — a module that spawns
-- an oracle binary through the same primitives is exactly as in-scope.
rawSpawnMarkers : List String
rawSpawnMarkers = [
  "runVerb",
  "runCommandOk",
  "boundedVerb",
  "boundedVerbSeconds",
  "boundedInTree",
  "runMedaka",
  "checkRunBuild",
]

-- Evidence a spawn's exit code or stderr was read, rather than its stdout
-- alone: a helper whose own contract already grades them (`binaryRanClean`,
-- `verdictOf`, the `expectCheck*`/`expectVerbExitStartsWith*` family,
-- `test_process`'s `expectSpawnFails`/`expectSpawnOk*`), an inline
-- comparison against a code-shaped binding, or the code interpolated into a
-- signature the gate diffs (the shape `diff_compiler_import_order_test.mdk`
-- uses, where `\{intToString checkCode}` is what actually gets compared).
-- A binding of the exit code under any other name is read by `gradesExitName`.
gradeEvidenceMarkers : List String
gradeEvidenceMarkers = [
  "binaryRanClean",
  "verdictOf",
  "expectCheckAccept",
  "expectCheckReject",
  "expectVerbExitStartsWith",
  "expectSpawnFails",
  "expectSpawnOk",
  "processFailure",
  "Code /=",
  "Code ==",
  "code /=",
  "code ==",
  "Code}",
  "code}",
  "expectEqual 0 code",
  "expectEqual 1 code",
]

anyMarker : List String -> String -> Bool
anyMarker [] _ = False
anyMarker (m :: ms) src = strContains m src || anyMarker ms src

{- | Structural grading evidence: a chunk whose text contains a match arm
   of the shape `Ok (<int literal>, ...) =>` — a spawn result tuple
   destructured directly on its exit code, with no marker string anywhere
   in sight (`sqlite/test/oracle_support.mdk`'s spawnRaw, #3261 item 2).
   Textual markers alone miss this: the code is read, but never through a
   name or comparison `gradeEvidenceMarkers` recognizes.

   The trailing `=>` is part of the shape, not decoration: without it the
   same text is a plain `Result` construction (`Ok (0, "", "")`), which
   grades nothing. And a tuple that fails the shape only rules itself out,
   so the scan runs to the end of the chunk: a wildcard arm `Ok (_, out, _)
   => Ok out` textually ahead of the grading one must not answer for it. -}
hasOkIntTuple : String -> Bool
hasOkIntTuple text =
  let cs = stringToChars text
  okIntTupleAt cs (arrayLength cs) 0

okIntTupleAt : Array Char -> Int -> Int -> Bool
okIntTupleAt cs n i0 = go i0
  where
    go i
      | i + 4 > n = False
      | okOpenAt cs i && okIntArmAt cs n i = True
      | otherwise = go (i + 1)

okOpenAt : Array Char -> Int -> Bool
okOpenAt cs i =
  arrayGetUnsafe i cs == 'O'
    && arrayGetUnsafe (i + 1) cs == 'k'
    && arrayGetUnsafe (i + 2) cs == ' '
    && arrayGetUnsafe (i + 3) cs == '('

-- `i` sits at the `O` of a matched `Ok (`: the tuple must open with an
-- integer literal followed by a comma, and the paren closing it must be
-- followed by the `=>` that makes the whole thing a match arm.
okIntArmAt : Array Char -> Int -> Int -> Bool
okIntArmAt cs n i =
  intLiteralThenComma cs n (skipLayout cs n (i + 4))
    && arrowAt cs n (skipLayout cs n (closeParen cs n (i + 4) 0))

-- Blanks and newlines alike: a match arm may be written across two lines,
-- and a chunk's text carries its newlines. Separate from the shared
-- `skipBlanks`, whose line-scoped callers must keep stopping at a newline.
skipLayout : Array Char -> Int -> Int -> Int
skipLayout cs n i0 = go i0
  where
    go i
      | i < n && (arrayGetUnsafe i cs == ' ' || arrayGetUnsafe i cs == '\n') =
        go (i + 1)
      | otherwise = i

arrowAt : Array Char -> Int -> Int -> Bool
arrowAt cs n i = charAtOr cs n i == '=' && charAtOr cs n (i + 1) == '>'

-- The index just past the paren that closes the tuple whose own open paren
-- ends at `i`. Nested parens and string literals inside the tuple are
-- stepped over, so `Ok (127, _, Some (e)) =>` and `Ok (0, ")", "")` both
-- close where the eye says they do. `n` when the text runs out first.
closeParen : Array Char -> Int -> Int -> Int -> Int
-- Bound: a where-local go over this signature is let-generalised and dictionary-passes the loop (#4921, MonoLocalBinds).
-- lint-disable-next-line rule-threaded-invariant
closeParen cs n i depth
  | i >= n = n
  | arrayGetUnsafe i cs == '"' = closeParen cs n (skipStrLit cs n (i + 1)) depth
  | arrayGetUnsafe i cs == '(' = closeParen cs n (i + 1) (depth + 1)
  | arrayGetUnsafe i cs /= ')' = closeParen cs n (i + 1) depth
  | depth == 0 = i + 1
  | otherwise = closeParen cs n (i + 1) (depth - 1)

-- Index just past the closing `"` of a string literal whose opening quote
-- has already been consumed; a backslashed character never closes it.
skipStrLit : Array Char -> Int -> Int -> Int
skipStrLit cs n i0 = go i0
  where
    go i
      | i >= n = n
      | arrayGetUnsafe i cs == '\\' = go (i + 2)
      | arrayGetUnsafe i cs == '"' = i + 1
      | otherwise = go (i + 1)

-- `i` sits just past `Ok (`, past any blanks: one or more digits followed
-- by a comma is the exit-code-then-rest-of-tuple shape.
intLiteralThenComma : Array Char -> Int -> Int -> Bool
intLiteralThenComma cs n i =
  i < n && isDigit (arrayGetUnsafe i cs) && afterIntLiteral cs n (i + 1)

afterIntLiteral : Array Char -> Int -> Int -> Bool
afterIntLiteral cs n i0 = go i0
  where
    go i
      | i < n && isDigit (arrayGetUnsafe i cs) = go (i + 1)
      | otherwise = i < n && arrayGetUnsafe i cs == ','

{- | Does `text` take a spawn's result apart under some name for the exit code,
   and compare or interpolate that name? The binding is the first component of
   the tuple in `Ok (rc, ...) =>`, `f (Ok (rc, ...)) =` or `(rc, ...) <-`; the
   comparison is `rc ==`, `/= rc`, `expectEqual <int> rc` or `rc}` inside an
   interpolation. Binding the name alone, or passing it on, grades nothing.

   > gradesExitName "  Ok (rc, out, _) => expectEqual 0 rc"
   True
   > gradesExitName "  (st, _, _) <- run ()\n  if st /= 0 then fail out else pass"
   True
   > gradesExitName "  Ok (rc, out, err) => Ok (rc, out, err)"
   False -}
gradesExitName : String -> Bool
gradesExitName text =
  let cs = stringToChars text
  anyList (comparesName cs) (exitNames cs)

-- Each lowercase name a tuple pattern of [cs] gives its first component, once.
exitNames : Array Char -> List String
exitNames cs = omKeys (go 0 omEmpty)
  where
    n = arrayLength cs
    go i seen
      | i >= n = seen
      | arrayGetUnsafe i cs == '"' = go (skipStrLit cs n (i + 1)) seen
      | arrayGetUnsafe i cs == '(' = match exitNameAt cs n i
        Some name => go (i + 1) (omInsert name () seen)
        None => go (i + 1) seen
      | otherwise = go (i + 1) seen

-- The name after the `(` at [i], when the tuple there is a pattern.
exitNameAt : Array Char -> Int -> Int -> Option String
exitNameAt cs n i =
  let start = skipLayout cs n (i + 1)
  let name = fromChars (identPrefixGo cs n start)
  let close = closeParen cs n (i + 1) 0
  if name /= ""
    && isLowerAscii (arrayGetUnsafe start cs)
    && charAtOr cs n (start + stringLength name) == ','
    && bindsTuple cs n (i >= 3 && okOpenAt cs (i - 3)) close then
    Some name
  else
    None

-- What follows a tuple's own `)` when the tuple is a pattern: `<-` always, and
-- `=>` or a clause's `=` after `Ok (...)`, whose brackets may close first.
bindsTuple : Array Char -> Int -> Bool -> Int -> Bool
bindsTuple cs n afterOk close =
  let i = skipClosers cs n close
  let c = charAtOr cs n i
  let next = charAtOr cs n (i + 1)
  c == '<' && next == '-' || afterOk && c == '=' && next /= '='

skipClosers : Array Char -> Int -> Int -> Int
skipClosers cs n i0 = go i0
  where
    go i =
      let c = charAtOr cs n i
      if i < n && (c == ' ' || c == '\n' || c == ')') then go (i + 1) else i

-- Is [name] an operand of `==` or `/=`, the actual of an `expectEqual` whose
-- expected value is an integer literal, or the end of an interpolation?
comparesName : Array Char -> String -> Bool
comparesName cs name = go 0
  where
    n = arrayLength cs
    width = stringLength name
    go i
      | i + width > n = False
      | wordAt i && (comparedAfter (i + width) || comparedBefore i) = True
      | otherwise = go (i + 1)
    first = charAtOr (stringToChars name) width 0
    wordAt i =
      arrayGetUnsafe i cs == first
        && textAt cs i width == name
        && (i == 0 || not (isIdentChar (arrayGetUnsafe (i - 1) cs)))
        && not (isIdentChar (charAtOr cs n (i + width)))
    comparedAfter i =
      charAtOr cs n i == '}'
        || contains (textAt cs (skipLayout cs n i) 2) ["==", "/="]
    comparedBefore i = match reverse (words (textAt cs (i - 40) 40))
      op :: _ if op == "==" || op == "/=" => True
      expected :: verb :: _ =>
        isSome (parseInt expected) && endsWith "expectEqual" verb
      _ => False

-- The characters of [cs] from [i], at most [width], clipped at both ends.
textAt : Array Char -> Int -> Int -> String
textAt cs i width = stringFromChars (sliceClamped i (i + width) cs)

-- Grading evidence, in any register: a textual marker, the structural
-- `Ok (<int>, ...)` shape, or a comparison of the name the exit code was bound
-- to. The three call sites below all reduce to this one predicate so the
-- registers can never drift apart between them.
hasGradingEvidence : String -> Bool
hasGradingEvidence text =
  anyMarker gradeEvidenceMarkers text
    || hasOkIntTuple text
    || gradesExitName text

{- | One top-level binding of a gate module: the comment-stripped lines from
   a column-0 identifier down to the next one, with a binding's signature and
   its several clauses folded back into one chunk.

   `callName` is the name other bindings call this one by. A `test "…"` block
   is named by its label instead and is called by nothing, so it carries
   `None` — two adjacent blocks would otherwise share the name `test`, fold
   into one chunk, and let either one's grading answer for the other's
   spawn.

   `file` is the module the chunk was read from, tree-root-relative. The
   analysis spans a gate module and the helper modules it imports, so a chunk
   no longer implies the gate's own `run` path, and `file` is what a violation
   message must name for the reader to open the right file. It is also half of
   a chunk's identity: two modules routinely hold a binding at the same line
   number. -}
data GateChunk = GateChunk {
  file : String,
  name : String,
  callName : Option String,
  line : Int,
  text : String,
}

startsChunk : String -> Bool
startsChunk l =
  let cs = stringToChars l
  if arrayLength cs == 0 then
    False
  else
    let c = arrayGetUnsafe 0 cs
    isAlphaAscii c || c == '_'

identPrefix : String -> String
identPrefix s =
  let cs = stringToChars s
  fromChars (identPrefixGo cs (arrayLength cs) 0)

identPrefixGo : Array Char -> Int -> Int -> List Char
identPrefixGo cs n i0 = go i0
  where
    go i
      | i >= n = []
      | isIdentChar (arrayGetUnsafe i cs) = arrayGetUnsafe i cs :: go (i + 1)
      | otherwise = []

testLabel : String -> Option String
testLabel l = match splitOnChar '"' l
  _ :: lbl :: _ :: _ => Some lbl
  _ => None

chunkNames : String -> (String, Option String)
chunkNames l =
  let h = identPrefix l
  if h /= "test" then
    (h, Some h)
  else match testLabel l
    Some lbl => ("test \{escStr lbl}", None)
    None => (h, Some h)

{- | The chunks of one module: its comment-stripped lines, split into top-level
   bindings, each stamped with `file` so a violation can name its own module. -}
gateChunks : String -> List String -> List GateChunk
gateChunks file ls = foldClauses (rawChunks file ls 1)

rawChunks : String -> List String -> Int -> List GateChunk
rawChunks _ [] _ = []
rawChunks file (l :: ls) n
  | not (startsChunk l) = rawChunks file ls (n + 1)
  | otherwise = match chunkBody ls (n + 1)
    (body, rest, n2) => match chunkNames l
      (nm, cn) =>
        GateChunk {
            file = file,
            name = nm,
            callName = cn,
            line = n,
            text = joinNl (l :: body),
          }
          :: rawChunks file rest n2

chunkBody : List String -> Int -> (List String, List String, Int)
chunkBody [] n = ([], [], n)
chunkBody (l :: ls) n
  | startsChunk l = ([], l :: ls, n)
  | otherwise = match chunkBody ls (n + 1)
    (body, rest, n2) => (l :: body, rest, n2)

-- A signature and its clauses, or the several clauses of one binding, are
-- consecutive chunks under one call name: fold them so that a binding is one
-- chunk. A `test` block has no call name, so two of them never fold.
foldClauses : List GateChunk -> List GateChunk
foldClauses [] = []
foldClauses (c :: cs) = match foldClauses cs
  [] => [c]
  d :: rest =>
    if isSome c.callName && c.callName == d.callName then
      GateChunk { c | text = "\{c.text}\n\{d.text}" } :: rest
    else
      c :: d :: rest

{- | Does `text` hold a spawn whose result is not discarded?

   A spawn bound to the wildcard — `let _ = runVerb "rm" ["-rf", scratch]` —
   is the scratch-cleanup shape: it asserts nothing, so it has nothing to
   grade and cannot be the vacuous row this clause exists to catch. -}
liveSpawn : String -> Bool
liveSpawn text = anyList liveSpawnLine (splitNl text)

liveSpawnLine : String -> Bool
liveSpawnLine l = anyList (m => liveSpawnAt m l) rawSpawnMarkers

liveSpawnAt : String -> String -> Bool
liveSpawnAt m l = match strSplit m l
  before :: _ :: _ => not (bindsWildcard before)
  _ => False

{- | True when `prefix` ends in a `let _ = ` binding: the `let` keyword, then
   a standalone `_`, then `=` (not the `_ =>` of a catch-all match arm).
   Scoped to `let`-bound wildcards specifically, not any wildcard anywhere in
   `prefix` — a clause head's own wildcard PARAMETER (`sweepOne _ = match
   spawn ...`) also puts a `_` ahead of an `=` on the line, but that `=` binds
   the clause's return value, not the spawn's result, to the wildcard.

   > bindsWildcard "let _ = "
   True

   > bindsWildcard "sweepOne _ = match "
   False

   > bindsWildcard "outlet _ = "
   False

   > bindsWildcard "n = "
   False -}
bindsWildcard : String -> Bool
bindsWildcard prefix =
  let cs = stringToChars prefix
  bindsWildcardGo cs (arrayLength cs) 0

bindsWildcardGo : Array Char -> Int -> Int -> Bool
bindsWildcardGo cs n i0 = go i0
  where
    go i
      | i >= n = False
      | arrayGetUnsafe i cs /= '_' = go (i + 1)
      | i > 0 && isIdentChar (arrayGetUnsafe (i - 1) cs) = go (i + 1)
      | otherwise =
        let j = skipBlanks cs n (i + 1)
        if charAtOr cs n j == '='
          && charAtOr cs n (j + 1) /= '>'
          && precededByLet cs i then
          True
        else
          go (i + 1)

skipBlanks : Array Char -> Int -> Int -> Int
skipBlanks cs n i0 = go i0
  where
    go i
      | i < n && arrayGetUnsafe i cs == ' ' = go (i + 1)
      | otherwise = i

skipBlanksBack : Array Char -> Int -> Int
skipBlanksBack cs i
  | i > 0 && arrayGetUnsafe (i - 1) cs == ' ' = skipBlanksBack cs (i - 1)
  | otherwise = i

-- True when the `let` keyword, as a whole word, immediately precedes
-- position `i` (blanks allowed between).
precededByLet : Array Char -> Int -> Bool
precededByLet cs i =
  let k = skipBlanksBack cs i
  k >= 3
    && arrayGetUnsafe (k - 3) cs == 'l'
    && arrayGetUnsafe (k - 2) cs == 'e'
    && arrayGetUnsafe (k - 1) cs == 't'
    && (k == 3 || not (isIdentChar (arrayGetUnsafe (k - 4) cs)))

-- `haystack` names `w` as a whole word, rather than as a fragment of some
-- longer identifier. `rule-stdlib-reimpl` matches on the declared signature
-- alone, which `string.contains` shares; taking its suggestion would drop the
-- boundary condition that is the entire point here, so a call name would match
-- inside any longer identifier that happens to embed it.
containsWord : String -> String -> Bool
-- lint-disable-next-line rule-stdlib-reimpl
containsWord w haystack = wordBoundary (strSplit w haystack)

wordBoundary : List String -> Bool
wordBoundary (a :: b :: rest) =
  not (endsIdent a) && not (startsIdent b) || wordBoundary (b :: rest)
wordBoundary _ = False

endsIdent : String -> Bool
endsIdent s =
  let cs = stringToChars s
  let n = arrayLength cs
  n > 0 && isIdentChar (arrayGetUnsafe (n - 1) cs)

startsIdent : String -> Bool
startsIdent s =
  let cs = stringToChars s
  arrayLength cs > 0 && isIdentChar (arrayGetUnsafe 0 cs)

{- | The spawn sites in `src` that no grading evidence answers for.

   Per SITE, not per file (#2899 route 3): once several gates share one
   runner module, a single graded row would otherwise clear every other row
   in that module — including a row added later that spawns a process and
   never grades it.

   A spawning chunk is answered for when the evidence sits in the chunk
   itself, in a chunk it calls, or in a chunk that calls it: the three ways a
   spawn's exit code legitimately leaves the binding that obtained it (graded
   here, handed to a grading helper, or returned to a grading caller). One
   level each way — the point is to see every row, not to chase a call
   graph.

   `cs` spans the gate module (`gateFile`, its comment-stripped text
   `gateText`) and the helper modules it imports, so a spawn routed through a
   helper is seen, and a helper's spawn is answered by the caller that grades
   it across the file boundary. -}
ungradedSpawnSites : String -> String -> List GateChunk -> List GateChunk
ungradedSpawnSites gateFile gateText cs =
  let sites =
    filterList (c => spawningChunk c && gateReaches gateFile gateText cs c) cs
  filterList (c => not (spawnAnswered gateFile cs c)) sites

spawningChunk : GateChunk -> Bool
spawningChunk c = c.name /= "import" && liveSpawn c.text

{- | Is this spawning chunk one THIS gate answers for?

   Everything in the gate's own module is. A followed helper's binding is
   when the gate names it — imports it, or calls it — or when the gate names
   another helper binding that itself names it. One helper serves many gates:
   `test/compiler_cli_test_support.mdk` serves eighteen, and without the
   naming requirement a spawn helper that eighteen of them never touch would
   be eighteen violations, each demanding grading from a gate that cannot
   reach the binding to grade it.

   The one relay hop mirrors `relaysFor` on the answering side: a helper
   module routinely exports a thin wrapper and keeps the spawn one call
   deeper, so a gate importing spawnOut never writes the name spawnRaw
   and would otherwise never LOOK at the binding that spawns. The relaying
   chunk must itself be named by the gate, so reach still stops at what the
   gate wrote; a helper binding no gate names stays out of that gate's
   report. An `import` chunk is not a relay — its text lists names rather
   than calling them, so any two names in one import block would vouch for
   each other. -}
gateReaches : String -> String -> List GateChunk -> GateChunk -> Bool
gateReaches gateFile gateText cs c =
  c.file == gateFile
    || namedInGateText gateText c
    || anyList (d => relayReaches gateText c d) cs

namedInGateText : String -> GateChunk -> Bool
namedInGateText gateText c = match c.callName
  None => False
  Some nm => containsWord nm gateText

-- `d` is a binding the gate itself names which in turn names `c`: the gate
-- reaches `c` through it.
relayReaches : String -> GateChunk -> GateChunk -> Bool
relayReaches gateText c d
  | d.name == "import" = False
  | d.file == c.file && d.line == c.line = False
  | otherwise = namedInGateText gateText d && namesOther d c

spawnAnswered : String -> List GateChunk -> GateChunk -> Bool
spawnAnswered gateFile cs c =
  hasGradingEvidence c.text
    || anyList (d => gradesFor c d) cs
    || c.file /= gateFile && anyList (d => relaysFor cs c d) cs

{- | `d` hands `c`'s spawn on to something that grades it: `d` names `c`, and
   `d` is itself answered.

   The one extra hop a followed helper earns, and only a followed helper. An
   import inserts a binding between the spawn primitive and the gate's own
   code — `boundedInTree` (helper) ← strictly (gate) ← expectWall (gate,
   grades) — so a helper's spawn sits one level further from its grading than
   an in-module spawn ever does. Within the gate's own module the rule stays
   exactly one level each way, so a gate that could report a site before still
   reports it. -}
relaysFor : List GateChunk -> GateChunk -> GateChunk -> Bool
relaysFor cs c d
  | d.name == "import" = False
  | d.file == c.file && d.line == c.line = False
  | not (namesOther d c) = False
  | hasGradingEvidence d.text = True
  | otherwise = anyList (e => gradesFor d e) cs

{- | `d` is grading evidence that answers for `c`'s spawn: `d` carries a
   marker and the two name each other.

   An `import` chunk can never be that `d`. Adjacent import lines fold into
   one chunk whose text unions every name on the run, so an import block that
   happens to bring in a marker name — `processFailure`, `expectSpawnFails` —
   would otherwise "grade" every other name the same block imports, including
   a spawn helper imported two lines down that nothing grades. The names sit
   in one block because a module needs both, which is not a code
   relationship. `spawningChunk` already rules an import chunk out on the `c`
   side; this is the same exclusion on the answering side. -}
gradesFor : GateChunk -> GateChunk -> Bool
gradesFor c d
  | d.name == "import" = False
  | d.file == c.file && d.line == c.line = False
  | not (hasGradingEvidence d.text) = False
  | otherwise = namesOther c d || namesOther d c

namesOther : GateChunk -> GateChunk -> Bool
namesOther a b = match b.callName
  None => False
  Some nm => containsWord nm a.text

siteError : String -> GateChunk -> String
siteError name c =
  "\{name}: \{c.file}:\{intToString c.line}: `\{c.name}` spawns a process (via runVerb/boundedVerb/boundedInTree/runMedaka/checkRunBuild) but neither it, anything it calls, nor anything calling it reads the exit code or stderr that spawn returned — grade them too, e.g. via compiler_cli_test_support's expectCheck*/expectVerbExitStartsWith*/binaryRanClean or test_process's expectSpawnFails/expectSpawnOkLine"

-- ── following a gate module's helper imports ────────────────────────────────

{- | Where one `import` in a gate module leads.

   `Followed` is a project-local module whose source the analysis reads: its
   spawns are the gate's spawns, and its grading is the gate's grading.
   `Elsewhere` is the stdlib or a declared dependency — code the gate consumes
   rather than owns, whose exported names the marker lists already speak for,
   so reading it would turn every `runVerb` in `stdlib/io.mdk` into a gate's
   ungraded site. `Unresolvable` is an import that names no module file at
   all: the analysis cannot see what it does, and saying so is the difference
   between "nothing to grade" and "nothing was looked at". -}
export data ImportTarget = Followed String String | Elsewhere | Unresolvable

{- | The chunks the grading clause judges for one gate module: its own, plus
   those of every project-local module it imports, together with a message for
   each import that could not be followed.

   `resolve` is the seam. The production caller hands it a resolver over the
   tree; a test hands it a table of fixture sources, which is why the
   following rules are checkable without a file on disk.

   One level: a followed helper's own imports are read only to recognise a
   cycle back to the gate, never to pull in a third module. The clause exists
   to see the spawn a gate reaches by importing one helper, not to close over
   a program. -}
gradeChunks : (String -> <IO> ImportTarget) ->
  String ->
  List String ->
  <IO> (List String, List GateChunk)
gradeChunks resolve file ls =
  match followImports resolve file (importedModules ls)
    (errs, helperChunks) => (errs, gateChunks file ls ++ helperChunks)

followImports : (String -> <IO> ImportTarget) ->
  String ->
  List String ->
  <IO> (List String, List GateChunk)
followImports resolve file xs0 = go xs0
  where
    go [] = ([], [])
    go (m :: ms) = match followOne resolve file m
      (errs, cs) => match go ms
        (errs2, cs2) => (errs ++ errs2, cs ++ cs2)

followOne : (String -> <IO> ImportTarget) ->
  String ->
  String ->
  <IO> (List String, List GateChunk)
followOne resolve file m = match resolve m
  Elsewhere => ([], [])
  Unresolvable => (
    [
      "imports '\{m}', which names no module file under the gate's own search roots, the stdlib, or a declared dependency — process grading cannot be checked through an import it cannot resolve",
    ],
    [],
  )
  Followed path src =>
    let ls = stripComments src
    if path == file then
      (
        [
          "imports '\{m}', which resolves back to the gate module itself — an import cycle, which the loader rejects before any grading question arises",
        ],
        [],
      )
    else if importsBack resolve file (importedModules ls) then
      (
        [
          "imports '\{m}', which imports it back — an import cycle, which the loader rejects before any grading question arises",
        ],
        [],
      )
    else
      ([], gateChunks path ls)

importsBack : (String -> <IO> ImportTarget) ->
  String ->
  List String ->
  <IO> Bool
importsBack resolve file mods0 = go mods0
  where
    go [] = False
    go (m :: ms) = match resolve m
      Followed path _ => path == file || go ms
      _ => go ms

{- | Resolve one import with the loader's own resolution (`moduleFileOf`) for
   a module sitting in `roots` (its own directory, then its project root):
   project-local first, then a `[dependencies]` module or the stdlib, neither
   of which is followed. -}
resolveGateImport : String ->
  List String ->
  List (String, String) ->
  String ->
  <IO> ImportTarget
resolveGateImport root roots deps m = match moduleFileOf [] roots m
  Some p => match readFile p
    Ok src => Followed (relToRoot root p) src
    Err _ => Unresolvable
  None =>
    if isSome (moduleFileOf deps [joinPath root "stdlib"] m) then
      Elsewhere
    else
      Unresolvable

relToRoot : String -> String -> String
relToRoot root p =
  let pre = "\{root}/"
  if startsWith pre p then
    stringSlice (stringLength pre) (stringLength p) p
  else
    p

nativeGradeErrors : String -> Gate -> <IO> List String
nativeGradeErrors root g
  | g.kind /= "native" = []
  | otherwise =
    let path = joinPath root g.run
    match readFile path
      Err m => [
        "\{g.name}: kind 'native' but its module cannot be read to check process grading: \{g.run}: \{hostTextAt path m}",
      ]
      Ok src =>
        let dir = dirOf path
        let roots = entrySearchRoots dir
        let deps = readDeps (findProjectRootOrSelf dir)
        gradeViolations
          (m => resolveGateImport root roots deps m)
          g.name
          g.run
          src

{- | Everything the native-grading clause has to say about one gate module,
   given a way to resolve its imports.

   The resolver is the seam the sibling test drives: a table of fixture
   sources in place of the tree, so which imports get followed, what a cycle
   or an unresolvable import says, and whose file:line a violation names are
   all checkable without a gate on disk. -}
export
gradeViolations : (String -> <IO> ImportTarget) ->
  String ->
  String ->
  String ->
  <IO> List String
gradeViolations resolve name file src =
  let ls = stripComments src
  let gateText = joinNl ls
  match gradeChunks resolve file ls
    (errs, cs) =>
      map (e => "\{name}: \{file}: \{e}") errs
        ++ map (siteError name) (ungradedSpawnSites file gateText cs)

nativeGradeViolations : String -> List Gate -> <IO> List String
nativeGradeViolations _ [] = []
nativeGradeViolations root (g :: gs) =
  nativeGradeErrors root g ++ nativeGradeViolations root gs

-- ── what a gate reads, against its row ──────────────────────────────────────
--
-- A row's `sources` and `corpus` are written by hand, and a file its gate reads
-- that they leave out is a change no pull request runs the gate for.  Four kinds
-- of input can be read off the tree with no exceptions to keep, so each is
-- compared with the row:
--
--   * a file the `run` file opens by a path from the tree's root (`rootedPaths`).
--     A path written any other way may be help text, a row of test data or a
--     path in a scratch tree, so it says nothing;
--   * a module of the tree a native gate imports;
--   * the two readers of a manifest, for a native gate that names one;
--   * the modules the gate's probes are built from.  Those are some two hundred
--     modules for most probes, and a row names the stage its gate is about, so
--     what is asked is that it names at least one.
--
-- A directory is not compared: test/preflight.sh finds the gates that read a
-- changed fixture directory from their text.  A path that runs the whole suite
-- anyway needs no entry: one the policy names (`blastRadiusPrefixes`,
-- `isScopingPath`), and a shell script no row names, which fails open to every
-- gate as a change to a shared part of the harness must.  Naming such a script in
-- one row would narrow that to the row.

manifestReaders : List String
manifestReaders =
  ["compiler/driver/loader.mdk", "compiler/driver/package_graph.mdk"]

gateInputs : String -> Gate -> <IO> List String
gateInputs root g = match readFile (joinPath root g.run)
  Err _ => []
  Ok src =>
    if g.kind == "native" then
      nativeInputs root g src
    else
      let live =
        filterList (l => not (startsWith "#" (trimAscii l))) (splitNl src)
      rootedPaths shellRootMarkers (joinNl live)

nativeInputs : String -> Gate -> String -> <IO> List String
nativeInputs root g src =
  let ls = stripComments src
  let text = joinNl ls
  let roots = entrySearchRoots (dirOf (joinPath root g.run))
  let readers = if strContains "medaka.toml" text then manifestReaders else []
  rootedPaths nativeRootMarkers text
    ++ readers
    ++ followedPaths root roots (importedModules ls)

followedPaths : String -> List String -> List String -> <IO> List String
followedPaths root roots ms =
  filterMap (m => map (relToRoot root) (moduleFileOf [] roots m)) ms

-- The files of the tree among `paths`: not a directory, not a build output.
treeFiles : String -> List String -> <IO> Result String (OrdMap Unit)
treeFiles _ [] = Ok omEmpty
treeFiles root paths =
  map
    (files => omFromNames files omEmpty)
    (gitLsFiles root (["-c", "-o", "--exclude-standard", "--"] ++ paths))

{- | One line for each file a gate reads that its row does not name. -}
unnamedInputViolations : String -> List Gate -> <IO> List String
unnamedInputViolations root gates =
  let inputs = map (g => (g, sortUniqS (gateInputs root g))) gates
  match treeFiles root (sortUniqS (flatMap snd inputs))
    Err e => [e]
    Ok files => flatMap ((g, ps) => unnamedInputs files gates g ps) inputs

unnamedInputs : OrdMap Unit -> List Gate -> Gate -> List String -> List String
unnamedInputs files gates g ps =
  map
    (p =>
      "\{g.name}: reads \{p}, which no `sources` or `corpus` entry of its row names")
    (filterList (p => omHasKey p files && isUnnamed gates g p) ps)

isUnnamed : List Gate -> Gate -> String -> Bool
isUnnamed gates g p =
  not (runsWholeSuite p)
    && isEmptyStrs (hitReasons (pathHit p g))
    && not (endsWith ".sh" p && not (isMappedBy (explainPathHits p gates)))

runsWholeSuite : String -> Bool
runsWholeSuite p = isSome (blastHit blastRadiusPrefixes p) || isScopingPath p

{- | One line for each gate of the pull request tier whose row names no module its
   probes are built from: no compiler change selects such a gate. -}
unnamedProbeViolations : String -> List Gate -> <IO> List String
unnamedProbeViolations root gates =
  flatMap (unnamedProbe root) (filterList isProbeGate gates)

isProbeGate : Gate -> Bool
isProbeGate g = anyEqStr "merge" g.tiers && not (isEmptyStrs g.oracles)

unnamedProbe : String -> Gate -> <IO> List String
unnamedProbe root g =
  let entries = map (o => "compiler/entries/\{o}.mdk") g.oracles
  if namesProbeModule root g entries then
    []
  else
    [
      "\{g.name}: reads the probes \{joinWith ", " g.oracles}, and no `sources` entry names a module they are built from",
    ]

-- Does the row name a module reached by imports from `entries`?
namesProbeModule : String -> Gate -> List String -> <IO> Bool
namesProbeModule root g entries = go omEmpty entries
  where
    go _ [] = False
    go seen (p :: ps)
      | omHasKey p seen = go seen ps
      | not (runsWholeSuite p) && any (sourceClaims p) g.sources = True
      | otherwise = go (omInsert p () seen) (probeImports root p ++ ps)

probeImports : String -> String -> <IO> List String
probeImports root p = match readFile (joinPath root p)
  Err _ => []
  Ok src =>
    followedPaths
      root
      [joinPath root "compiler"]
      (importedModules (stripComments src))

-- ── assembling and rendering the violation classes ──────────────────────────

verifyClasses : String ->
  List Gate ->
  List Shard ->
  <IO> Result String (List (String, List String))
verifyClasses root gates shs = match gateCandidates root
  Err m => Err "could not enumerate gate candidates: \{m}"
  Ok cands =>
    let tools = toolNames root
    let runs = allRuns gates
    let known = knownOracles root
    Ok [
      ("unenrolled gate scripts", unenrolledViolations tools runs cands),
      ("missing run targets", runTargetViolations root gates),
      ("missing oracle targets", oracleTargetViolations known gates),
      ("missing corpus targets", corpusTargetViolations root gates),
      ("unreachable entries", reachabilityViolations gates gates),
      ("duplicate entry names", duplicateNameViolations gates),
      ("duplicate baselineKeys", duplicateBaselineKeyViolations gates),
      ("unsafe entry names", unsafeNameViolations gates shs),
      ("invalid cost class", invalidCostViolations gates),
      ("invalid tiers", invalidTiersViolations gates),
      ("unselectable merge-tier gates", unselectableViolations gates),
      ("invalid migration class", invalidMigrationViolations gates),
      ("invalid link profile", invalidLinkViolations gates),
      ("invalid prepare", invalidPrepareViolations gates),
      (
        "unpaired shell-because",
        pairedHeaderViolations shellPairing root gates,
      ),
      (
        "unpaired blocked-because",
        pairedHeaderViolations blockedPairing root gates,
      ),
      ("native gate stdout-only grading", nativeGradeViolations root gates),
      ("gate inputs its row does not name", unnamedInputViolations root gates),
      ("probes its row names no module of", unnamedProbeViolations root gates),
    ]

renderClass : (String, List String) -> String
renderClass (title, []) = "OK    \{title}: 0\n"
renderClass (title, vs) =
  let names = joinNl (indentedNames vs)
  "FAIL  \{title}: \{intToString (listLen vs)}\n\{names}\n"

renderClasses : List (String, List String) -> String
renderClasses [] = ""
renderClasses (c :: cs) = renderClass c ++ renderClasses cs

totalViolations : List (String, List String) -> Int
totalViolations [] = 0
totalViolations ((_, vs) :: cs) = listLen vs + totalViolations cs

verifyOutput : String -> List Gate -> List Shard -> <IO> Result String String
verifyOutput root gates shs = match verifyClasses root gates shs
  Err m => Err "medaka gate verify: \{m}\n"
  Ok classes =>
    let n = totalViolations classes
    let body = renderClasses classes
    if n == 0 then
      Ok
        (body
          ++ "medaka gate verify: OK — \{intToString (listLen gates)} entries, 0 violations.\n")
    else
      Err
        (body
          ++ "medaka gate verify: FAIL — \{intToString n} violation(s) across \{intToString (listLen gates)} entries.\n")

-- `verify` prints its body even on failure — the message-carrying `Err`
-- string above IS the violation report, not a one-liner, so `emit`'s ordinary
-- "print to stderr and exit 1" path is exactly what we want here too.
data VerifyArgs = VerifyArgs { registry : Option String }

-- withStrictDash: see the note near the imports above.
verifyArgSpec : ArgSpec
verifyArgSpec =
  withStrictDash
    (spec "gate verify" [
      value ["--registry"] "PATH" "override the gate registry path",
    ])

verifyMissingValue : List (String, String)
verifyMissingValue =
  [("--registry", "medaka gate verify: --registry needs a path")]

-- `verify` takes no positionals at all (unlike `list`/`run`/`reach`) — a
-- leftover token, dash-shaped or not, was always rejected the same way as an
-- unclaimed flag, so a stray positional gets the SAME `unknownFlagMessage`
-- rendering `args.mdk`'s own unclaimed-token path would have produced.
parseVerifyArgs : List String -> Result String VerifyArgs
parseVerifyArgs argv = match parse verifyArgSpec argv
  Err m => Err (missingValueOverride verifyArgSpec verifyMissingValue m)
  Ok a => match a.positionals
    [] => Ok VerifyArgs { registry = flagValue "--registry" a }
    p :: _ => Err (unknownFlagMessage verifyArgSpec p)

verifyCmdBody : List String -> <IO> Unit
verifyCmdBody argv = match parseVerifyArgs argv
  Err m => emit (Err m)
  Ok a =>
    let path = registryPath a.registry
    match readFile path
      Err m => emit (Err (registryReadError "verify" m))
      Ok src => match parseRegistry src
        Err m => emit (Err "medaka gate verify: \{m}")
        Ok gates => match parseShards src
          Err m => emit (Err "medaka gate verify: \{m}")
          Ok shs =>
            let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
            emit (verifyOutput root gates shs)

-- ── `gate explain <path>` ────────────────────────────────────────────────────
--
-- The reverse lookup: given a CHANGED PATH, which registry entries select it,
-- and via which field?  Two layers, and they are deliberately SEPARATE code
-- paths rather than two flavours of the same match:
--
--   1. REGISTRY-LEVEL POLICY (design doc §2) — the transfer of
--      test/preflight.sh's mark_full and of its UNMAPPED fail-open.  A
--      blast-radius path selects the WHOLE suite whatever any entry says, and
--      a non-prose path no entry claims fails OPEN to the whole suite rather
--      than selecting nothing.  Neither is per-gate data: encoding them as
--      per-entry `sources` globs — giving every one of the entries a
--      `stdlib/*` source so it always matches — would make every entry's data
--      a lie about what that gate actually reads, and would leave nothing able
--      to answer "is this path mapped at all?".  preflight draws the same
--      line: mark_full is its own function, not another `add` case arm.
--   2. PER-ENTRY MATCHING against `sources` (globs, matched against the whole
--      path; `*` crosses `/`) and `corpus` (fixture/project DIRECTORIES — a
--      path matches when it IS the dir or lives under it).
--
-- Three refinements, each shared with `_registry_selection` in test/preflight.sh:
--
--   * WHOLE TREE (`wholeTreeGlob`).  A glob starting with `*`, `compiler/*` or
--     `test/*` selects its gate and never establishes that a path is MAPPED.
--     Such a gate looks at one property of every file, so it is no evidence
--     that anything examines what the file does; were it evidence, layer 1's
--     fail-open could never fire.
--   * SIBLING TESTS (`isSiblingTest`).  A `compiler/**/*_test.mdk` module is
--     linked into no binary, so a glob over its directory does not claim it.
--     The in-language suite runs it, so it is not UNMAPPED either.
--   * NIGHTLY.  A row without the `merge` tier runs on no pull request, so it
--     is reported and not selected, unless the path is its own `run` file.
--
-- Output uses preflight's own machine-readable prefixes (GATE / NIGHTLY / FULL /
-- UNMAPPED / INLANG), so the two derivations can be diffed line-for-line.

-- Layer 1a: the blast-radius prefixes.  These are exactly the paths
-- test/preflight.sh answers with mark_full (`compiler/support/*`,
-- `compiler/entries/*`, `stdlib/*|runtime/*`), and they are policy, not data.
export
blastRadiusPrefixes : List String
blastRadiusPrefixes =
  ["compiler/support/*", "compiler/entries/*", "stdlib/*", "runtime/*"]

blastHit : List String -> String -> Option String
blastHit [] _ = None
blastHit (p :: ps) path = if globMatch p path then Some p else blastHit ps path

{- | Layer 1b: is this path PROSE?  The same allowlist
   `.github/workflows/ci.yml`'s `detect` job applies (its nondoc case), kept
   in the same order for the same reason its own comment gives: `test/**` is
   NEVER prose (it holds functional goldens), while `docs/spec/SYNTAX.md`,
   `docs/guide/*.md`, `docs/advanced/*.md` and
   `compiler/DIAGNOSTIC-CODES-DESIGN.md` are executable documentation.

   > isProsePath "docs/ops/CI-ARCHITECTURE.md"
   True

   > isProsePath "docs/spec/SYNTAX.md"
   False

   > isProsePath "docs/ops/LINT-RULES.md"
   False

   > isProsePath "docs/advanced/effects-1-rows.md"
   False

   > isProsePath "test/gates.toml"
   False

   > isProsePath "compiler/tools/gate_cmd.mdk"
   False -}
export
isProsePath : String -> Bool
isProsePath p
  | startsWith "test/" p = False
  | p == "docs/spec/SYNTAX.md" = False
  | p == "compiler/DIAGNOSTIC-CODES-DESIGN.md" = False
  | p == "docs/ops/LINT-RULES.md" = False
  | startsWith "docs/guide/" p && endsWith ".md" p = False
  | startsWith "docs/advanced/" p && endsWith ".md" p = False
  | startsWith "docs/" p = True
  | p == "LICENSE" = True
  | startsWith "LICENSE." p = True
  | endsWith ".md" p = True
  | otherwise = False

{- | `medaka gate explain --prose <path>`: layer 1b's verdict ALONE, on one
   line, reading no registry at all.

   This is not a convenience.  `explainOutput` prints the prose note only when
   NO entry claims the path, so a `docs/` path some entry's `sources` happened
   to match would print GATE lines and never reveal its prose verdict — which
   makes the full `explain` output unusable as a classifier probe.  This
   surface is what test/diff_compiler_prose_classifier.sh (#2200) diffs,
   path by path, against the `case` block ci.yml's `detect` job actually runs
   (extracted from ci.yml between its `PROSE-ALLOWLIST:BEGIN`/`:END` markers
   and executed, not re-implemented) — the two hand-written copies of one
   allowlist now have a check tying them together.

   > proseVerdict "docs/ops/CI-ARCHITECTURE.md"
   "PROSE\n"

   > proseVerdict "test/gates.toml"
   "NONDOC\n" -}
export
proseVerdict : String -> String
proseVerdict p = if isProsePath p then "PROSE\n" else "NONDOC\n"

-- Layer 2: per-entry matching.

{- | Does this glob look at the tree rather than at the files of one subject?

   > map wholeTreeGlob ["*", "*.mdk", "compiler/*", "test/*_test.mdk"]
   [True, True, True, True]

   > map wholeTreeGlob ["compiler/types/*", "docs/spec/*.md", "test/gates.toml"]
   [False, False, False] -}
export
wholeTreeGlob : String -> Bool
wholeTreeGlob g =
  startsWith "*" g || startsWith "compiler/*" g || startsWith "test/*" g

{- | A test module of the compiler, which the in-language suite runs and no
   binary links.

   > isSiblingTest "compiler/types/repr_test.mdk"
   True

   > isSiblingTest "test/arch_boundaries_test.mdk"
   False -}
export
isSiblingTest : String -> Bool
isSiblingTest p = startsWith "compiler/" p && endsWith "_test.mdk" p

sourceClaims : String -> String -> Bool
sourceClaims path s =
  globMatch s path
    && (not (isSiblingTest path) || startsWith "*" s || endsWith "_test.mdk" s)

-- The globs of one row that claim `path`, whole-tree ones and the others apart.
sourceMatches : Bool -> String -> List String -> List String
sourceMatches whole path ss =
  map
    (s => "sources:\{s}")
    (filterList (s => wholeTreeGlob s == whole && sourceClaims path s) ss)

{- | A `corpus` entry is a DIRECTORY, not a glob: a changed path is in it when
   the path is that directory or lives under it.

   > underDir "test/llvm_fixtures" "test/llvm_fixtures/a.mdk"
   True

   > underDir "test/llvm_fixtures" "test/llvm_fixtures_typed/a.mdk"
   False -}
export
underDir : String -> String -> Bool
underDir d path = path == d || startsWith "\{d}/" path

corpusMatches : String -> List String -> List String
corpusMatches _ [] = []
corpusMatches path (c :: cs)
  | underDir c path = "corpus:\{c}" :: corpusMatches path cs
  | otherwise = corpusMatches path cs

-- A gate's own `run` file is an implicit source: editing it is editing what the
-- gate asserts, whether or not a `sources` glob also covers it.
runMatches : String -> Gate -> List String
runMatches path g = if path == g.run then ["run:\{g.run}"] else []

-- A probe's entry module IS the binary the gates naming it in `oracles` read.
oracleMatches : String -> List String -> List String
oracleMatches path os =
  map
    (o => "oracle:\{o}")
    (filterList (o => path == "compiler/entries/\{o}.mdk") os)

targetedReasons : String -> Gate -> List String
targetedReasons path g =
  sourceMatches False path g.sources
    ++ corpusMatches path g.corpus
    ++ runMatches path g
    ++ oracleMatches path g.oracles

-- Why a gate runs for `path`: the reasons that map the path, then the whole-tree
-- ones, which do not.
data PathHit = PathHit {
  gate : Gate,
  targeted : List String,
  wholeTree : List String,
}

explainPathHits : String -> List Gate -> List PathHit
explainPathHits path gates =
  filterList (h => not (isEmptyStrs (hitReasons h))) (map (pathHit path) gates)

pathHit : String -> Gate -> PathHit
pathHit path g = PathHit {
  gate = g,
  targeted = targetedReasons path g,
  wholeTree = map (s => "\{s}, whole-tree") (sourceMatches True path g.sources),
}

hitReasons : PathHit -> List String
hitReasons h = h.targeted ++ h.wholeTree

isMappedBy : List PathHit -> Bool
isMappedBy hits = any (h => not (isEmptyStrs h.targeted)) hits

-- Whether a pull request runs this gate for `path` at all.
runsOnPr : String -> Gate -> Bool
runsOnPr path g = anyEqStr "merge" g.tiers || path == g.run

-- ── the selector-token half (S-4): a bare token that IS a field value ───────

fieldHit : String -> Bool -> List String
fieldHit _ False = []
fieldHit field True = [field]

matchedFields : String -> Gate -> List String
matchedFields tok g =
  fieldHit "run" (tok == g.run)
    ++ fieldHit "name" (tok == g.name)
    ++ fieldHit "area" (tok == g.area)
    ++ fieldHit "project" (tok == g.project)
    ++ fieldHit "tiers" (anyEqStr tok g.tiers)

-- `tiers` is a list, so a bare token hits it when it IS one of the run tokens —
-- exact, not glob: `explain` is answering "is this word also a field value?",
-- and a glob answer there would claim a hit the user did not ask for.
anyEqStr : String -> List String -> Bool
anyEqStr _ [] = False
anyEqStr tok (x :: xs) = tok == x || anyEqStr tok xs

explainMatches : String -> List Gate -> List (Gate, List String)
explainMatches _ [] = []
explainMatches tok (g :: gs) =
  let fs = matchedFields tok g
  let rest = explainMatches tok gs
  if isEmptyStrs fs then rest else (g, fs) :: rest

isEmptyHits : List (Gate, List String) -> Bool
isEmptyHits [] = True
isEmptyHits _ = False

renderHit : String -> (Gate -> String) -> PathHit -> String
renderHit path extra h =
  let tag = if runsOnPr path h.gate then "GATE   " else "NIGHTLY"
  "  \{tag}   \{h.gate.name}  (\{joinWith ", " (hitReasons h)}\{extra h.gate})\n"

renderHits : String -> (Gate -> String) -> List PathHit -> String
renderHits path extra hits = stringConcat (map (renderHit path extra) hits)

noExtra : Gate -> String
noExtra _ = ""

-- Under a blast-radius verdict the whole suite runs anyway; the entries that
-- name the path are still listed, with what each costs to run locally, because
-- they are the gates most likely to go red.
blastExtra : Gate -> String
blastExtra g =
  if isEmptyStrs g.toolchain then
    "; cost \{g.cost}"
  else
    "; cost \{g.cost}; toolchain \{joinWith ", " g.toolchain}"

renderTokenLines : List (Gate, List String) -> String
renderTokenLines [] = ""
renderTokenLines ((g, fs) :: hs) =
  "  TOKEN     \{g.name}  (selector field: \{joinWith ", " fs})\n"
    ++ renderTokenLines hs

tokenSection : String -> List Gate -> String
tokenSection tok gates =
  let hits = explainMatches tok gates
  if isEmptyHits hits then "" else renderTokenLines hits

blastNote : String
blastNote =
  "  (registry-level policy, not per-entry data: a blast-radius path runs the\n"
    ++ "   WHOLE suite whatever any entry's sources say — design doc §2.)\n"

failOpenNote : String
failOpenNote =
  "  (no entry's sources/corpus claims this path and it is not prose, so the\n"
    ++ "   selection FAILS OPEN to the whole suite — never a silent empty set.)\n"

inlangNote : String
inlangNote =
  "  (a test module of the compiler: `make test` runs it, and no binary links it,\n"
    ++ "   so only a gate that names test modules or the whole tree reads it.)\n"

proseNote : String
proseNote =
  "  (prose: no entry claims it and it cannot widen the suite — ci.yml's own\n"
    ++ "   docs allowlist, `detect` job.)\n"

{- | `medaka gate explain <path>`: the policy verdict, then the entries that
   select the path and why. -}
export
explainOutput : String -> List Gate -> String
explainOutput path gates =
  let hits = explainPathHits path gates
  verdictLines path hits ++ tokenSection path gates

verdictLines : String -> List PathHit -> String
verdictLines path hits
  | isSiblingTest path =
    "  INLANG    \{path}\n" ++ inlangNote ++ renderHits path noExtra hits
  | otherwise = match blastHit blastRadiusPrefixes path
    Some p =>
      "  FULL      blast-radius:\{p}\n"
        ++ blastNote
        ++ renderHits path blastExtra hits
    None => mappingLines path hits

mappingLines : String -> List PathHit -> String
mappingLines path hits
  | isMappedBy hits = renderHits path noExtra hits
  | isProsePath path =
    "  UNMAPPED  \{path}\n" ++ proseNote ++ renderHits path noExtra hits
  | otherwise =
    "  UNMAPPED  \{path}\n  FULL      unmatched-non-prose:\{path}\n"
      ++ failOpenNote
      ++ renderHits path noExtra hits

data ExplainArgs = ExplainArgs {
  registry : Option String,
  path : Option String,
  prose : Bool,
}

-- withStrictDash: see the note near the imports above.
explainArgSpec : ArgSpec
explainArgSpec =
  withStrictDash
    (spec "gate explain" [
      value ["--registry"] "PATH" "override the gate registry path",
      switch ["--prose"] "print only the PROSE/NONDOC verdict",
    ])

explainMissingValue : List (String, String)
explainMissingValue =
  [("--registry", "medaka gate explain: --registry needs a path")]

parseExplainArgs : List String -> Result String ExplainArgs
parseExplainArgs argv = match parse explainArgSpec argv
  Err m => Err (missingValueOverride explainArgSpec explainMissingValue m)
  Ok a => match a.positionals
    [] => Ok ExplainArgs {
      registry = flagValue "--registry" a,
      path = None,
      prose = flag "--prose" a,
    }
    [p] => Ok ExplainArgs {
      registry = flagValue "--registry" a,
      path = Some p,
      prose = flag "--prose" a,
    }
    _ => Err "medaka gate explain: expected exactly one <path> argument"

-- The repo-relative form of an absolute path under the repo root.  `sources`
-- globs and `corpus` dirs are repo-relative, so an absolute spelling of the
-- same file must answer as the relative one.  A path outside the root fails
-- closed: falling through to UNMAPPED would read as a verdict about the tree.
-- `root` and `canon` are both canonical; `canon` is a prefix-tested string, so
-- `/repo-other/x` is not under `/repo`.
export
explainRelative : String -> String -> Result String String
explainRelative root canon =
  let prefix = if root == "/" then "/" else "\{root}/"
  if canon == root then
    Err
      "medaka gate explain: \{canon} is the repo root itself, not a path in it"
  else
    okOr
      "medaka gate explain: \{canon} is outside the repo root \{root}"
      (stripPrefix prefix canon)

-- The canonical form of an absolute path that may not exist.  `normalize` runs
-- FIRST: canonicalOrSelf hands back an unresolvable path unchanged, so a `..`
-- left in place would let `/repo/../etc/x` pass the prefix test as under
-- `/repo`.  An existing path is then canonicalized whole.  A missing one (a file
-- a diff deleted) has its PARENT canonicalized and its basename re-appended, so
-- a symlinked spelling of the root still reaches the canonical root.  A missing
-- parent is handed back as spelled and fails the prefix test rather than
-- matching by accident.
realAbsolute : String -> <IO> String
realAbsolute tok =
  let norm = normalize tok
  if fileExists norm then
    canonicalOrSelf norm
  else
    -- `dirOf "/x"` is "", which stands for the root.
    let dir = dirOf norm
    childOf (canonicalOrSelf (if dir == "" then "/" else dir)) (baseOf norm)

childOf : String -> String -> String
childOf dir name = if dir == "/" then "/\{name}" else joinPath dir name

-- A relative path is left as spelled, so its output does not change.  An
-- absolute one goes through `realAbsolute` before the root test.  `root` must
-- already be canonical.
export
explainTargetIn : String -> String -> <IO> Result String String
explainTargetIn root tok =
  if startsWith "/" tok then explainRelative root (realAbsolute tok) else Ok tok

explainTarget : String -> <IO> Result String String
explainTarget tok =
  explainTargetIn
    (canonicalOrSelf (envOr "MEDAKA_ROOT" (defaultMedakaRoot ())))
    tok

explainCmdBody : List String -> <IO> Unit
explainCmdBody argv = match parseExplainArgs argv
  Err m => emit (Err m)
  Ok a => match a.path
    None =>
      emit
        (Err "usage: medaka gate explain <path> [--prose] [--registry <path>]")
    Some raw => match explainTarget raw
      Err m => emit (Err m)
      Ok tok =>
        if a.prose then
          putStr (proseVerdict tok)
        else
          let path = registryPath a.registry
          match readFile path
            Err m => emit (Err (registryReadError "explain" m))
            Ok src => match parseRegistry src
              Err m => emit (Err "medaka gate explain: \{m}")
              Ok gates => putStr (explainOutput tok gates)

-- ── `gate reach` — which PROJECTS must a PR or queue entry run gates for? ───
--
-- (#2179, epic #2182.)  `medaka gate reach <changed-path>...` answers the
-- question a pull request run and a merge-queue entry ask before running a
-- library project's gates: given the changed paths, WHICH PROJECTS' gates have
-- to run?  Three rules:
--
--   1. DIRECT — a path under `<project>/` selects that project.  A path under
--      no library project's directory selects `compiler`, which owns the rest
--      of the tree, and selects no library project.
--   2. REVERSE DEPENDENCY — a selected project pulls in every project that
--      DECLARES it, transitively.  The edges come from the manifests'
--      `[dependencies]` sections, read with the LOADER's own `readDeps`, which
--      is the only path a cross-project import resolves through
--      (`driver/package_graph.mdk`: `resolveImport` reaches another package
--      only through a declared dependency name).  NEVER from import names:
--      an import name can coincide with a stdlib module's name, so an
--      import-grep graph invents edges no manifest declares.  Dep VALUES are
--      compared realpath-canonicalized rather than matched by the manifest KEY,
--      so `lib = "../lib"` and `l = "../lib"` are ONE edge —
--      `package_graph.rootName` draws exactly the same line for the same reason.
--   3. CORPUS — a gate whose `corpus` names a PROJECT reads that project's tree
--      as its fixture corpus (`wasm/diff_gzip` -> gzip, `wasm/diff_sqlite` ->
--      `sqlite`, both owned by `compiler`).  Those are reverse edges no manifest
--      can show, so a selected corpus project pulls its gates' OWNING project
--      back in.  Rules 2 and 3 are run to a JOINT fixpoint, not in two passes:
--      the corpus rule can select a project the dependency rule then widens
--      from, and stopping after one round of each would be a narrowing whose
--      correctness depended on today's edge set.
--
-- A compiler change therefore runs no library project's gates on its pull
-- request or its queue entry.  The library projects are graded against a
-- changed compiler by the daily unnarrowed run of `main` (ci.yml's schedule
-- event), which files a `known-red` issue when it fails
-- (docs/ops/CI-ARCHITECTURE.md §3.4).
--
-- Three inputs FAIL OPEN to the whole universe: an empty changed-path list, a
-- malformed path (empty or absolute), and a path that decides this scoping
-- (`isScopingPath`).  A derivation that answers "nothing" on input it does not
-- understand certifies coverage that never ran, and a change to the scoping
-- must not be able to scope itself out of the gates it changes.

{- | The project that owns the compiler's own gates.  Named rather than
   inlined because `reach` treats it as a SENTINEL, not as a directory: it is
   what a path under no library project's directory selects (rule 1). -}
compilerProject : String
compilerProject = "compiler"

-- The non-compiler projects whose directory contains `path`.
directHits : List String -> String -> List String
directHits [] _ = []
directHits (p :: ps) path
  | p == compilerProject = directHits ps path
  | underDir p path = p :: directHits ps path
  | otherwise = directHits ps path

-- Rule 1 for one path: the library projects whose directory holds it, or
-- `compiler` when none does.
selectedBy : List String -> String -> List String
selectedBy univ path = match directHits univ path
  [] => if contains compilerProject univ then [compilerProject] else []
  hits => hits

concatHits : List String -> List String -> List String
concatHits _ [] = []
concatHits univ (path :: rest) = selectedBy univ path ++ concatHits univ rest

{- | Does `path` decide the scoping itself?  The workflows and their actions,
   the registry, and the derivation ci.yml's `detect` job runs.

   > isScopingPath ".github/workflows/ci.yml"
   True

   > isScopingPath "test/gates.toml"
   True

   > isScopingPath "test/preflight.sh"
   True

   > isScopingPath "test/run_gates.sh"
   False -}
export
isScopingPath : String -> Bool
isScopingPath path =
  underDir ".github" path
    || path == "test/gates.toml"
    || path == "test/preflight.sh"

failsOpen : String -> Bool
failsOpen path =
  path == ""
    || startsWith "/" path
    || isScopingPath path
    || isLinkedRuntimePath path

{- | Is this path C that every built program links?  A change to it is in every
   library's binaries.  The VM's sources are linked into `medaka` alone.

   > isLinkedRuntimePath "runtime/medaka_rt.c"
   True

   > isLinkedRuntimePath "runtime/vm/apply.c"
   False
-}
isLinkedRuntimePath : String -> Bool
isLinkedRuntimePath path =
  underDir "runtime" path && not (underDir "runtime/vm" path)

{- | Must the answer for this changed-path list be the WHOLE project universe?
   True for an empty list, and true as soon as ONE path is malformed (an empty
   string, an absolute path), decides the scoping (`isScopingPath`) or is linked
   into every built program (`isLinkedRuntimePath`).  A
   `compiler/` or `stdlib/` path, a `test/` path and a doc are none of those.

   > reachIsFailOpen []
   True

   > reachIsFailOpen ["a/src/x.mdk"]
   False

   > reachIsFailOpen ["compiler/frontend/lexer.mdk"]
   False

   > reachIsFailOpen ["README.md"]
   False

   > reachIsFailOpen ["a/src/x.mdk", ""]
   True

   > reachIsFailOpen ["/etc/passwd"]
   True

   > reachIsFailOpen ["a/src/x.mdk", "test/gates.toml"]
   True -}
export
reachIsFailOpen : List String -> Bool
reachIsFailOpen paths = isEmptyStrs paths || anyList failsOpen paths

anyIn : List String -> List String -> Bool
anyIn [] _ = False
anyIn (x :: xs) sel = contains x sel || anyIn xs sel

-- One relation step: every LHS whose RHS meets the current selection.  Used for
-- BOTH edge kinds — the manifest edges (project -> its declared deps) and the
-- corpus edges (gate-owning project -> the projects in its `corpus`) are the
-- same shape and the same rule, so they share one traversal.
edgeAdds : List (String, List String) -> List String -> List String
edgeAdds [] _ = []
edgeAdds ((lhs, rhs) :: rest) sel
  | anyIn rhs sel = lhs :: edgeAdds rest sel
  | otherwise = edgeAdds rest sel

-- Joint fixpoint over both edge relations.  `fuel` bounds the walk by the size
-- of the universe: the selection is a subset of it and grows by at least one on
-- every non-final round, so it cannot loop even on a cyclic edge set.
closeGo : Int ->
  List (String, List String) ->
  List (String, List String) ->
  List String ->
  List String
-- Bound: a where-local go over this signature is let-generalised and dictionary-passes the loop (#4921, MonoLocalBinds).
-- lint-disable-next-line rule-threaded-invariant
closeGo fuel deps ces sel
  | fuel <= 0 = sel
  | otherwise =
    let nxt = sortUniqS (sel ++ edgeAdds deps sel ++ edgeAdds ces sel)
    if listLen nxt == listLen sel then sel else closeGo (fuel - 1) deps ces nxt

{- | The projects a diff touching `paths` must run gates for: `univ` is
   the project universe (every `project` value in the registry), `deps` the
   manifest edges (project -> the projects it declares), `ces` the registry's
   corpus edges (gate-owning project -> the projects its `corpus` names).
   Sorted and deduplicated.

   With a manifest edge `sqlite -> parsec`, a change to `parsec` must run
   sqlite's gates too, and since sqlite is a corpus project, `compiler` comes
   back in behind it:

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [("sqlite", ["parsec"])] [("compiler", ["gzip", "sqlite"])] ["parsec/src/x.mdk"]
   ["compiler", "parsec", "sqlite"]

   A project nothing declares selects only itself, plus the owner of any gate
   whose corpus IS that project:

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [("sqlite", ["parsec"])] [("compiler", ["gzip", "sqlite"])] ["gzip/src/x.mdk"]
   ["compiler", "gzip"]

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [("sqlite", ["parsec"])] [] ["gzip/src/x.mdk"]
   ["gzip"]

   A path under no library project's directory selects `compiler` and no
   library project, alone or beside a path that does select one:

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [] [] ["compiler/frontend/lexer.mdk"]
   ["compiler"]

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [] [] ["README.md"]
   ["compiler"]

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [("sqlite", ["parsec"])] [] ["stdlib/list.mdk", "parsec/src/x.mdk"]
   ["compiler", "parsec", "sqlite"]

   Fail-open: an empty list, malformed input and a path that decides the
   scoping all select the whole universe rather than erroring or selecting
   nothing.

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [] [] []
   ["compiler", "gzip", "parsec", "sqlite"]

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [] [] ["gzip/src/x.mdk", ""]
   ["compiler", "gzip", "parsec", "sqlite"]

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [] [] ["test/gates.toml"]
   ["compiler", "gzip", "parsec", "sqlite"] -}
export
reachProjects : List String ->
  List (String, List String) ->
  List (String, List String) ->
  List String ->
  List String
reachProjects univ deps ces paths =
  let all = sortUniqS univ
  if reachIsFailOpen paths then
    all
  else
    closeGo (listLen all + 1) deps ces (sortUniqS (concatHits all paths))

-- ── `gate reach`: building the two edge sets from the tree ──────────────────

{- | Every `project` value in the registry, sorted and deduplicated.  DERIVED,
   never listed: a project enrolled tomorrow appears here the moment its floor
   gate does ([W-PROJECT-BY-MANIFEST] makes that enrolment mandatory). -}
export
projectUniverse : List Gate -> List String
projectUniverse gs = sortUniqS (map (g => g.project) gs)

{- | The registry's corpus edges as (owning project, the corpus values that name
   a PROJECT).  A `corpus` naming a fixture directory (`test/…`) is not a project
   edge and is dropped; a gate left with none contributes no edge at all. -}
export
corpusProjectEdges : List String -> List Gate -> List (String, List String)
corpusProjectEdges _ [] = []
corpusProjectEdges univ (g :: gs) =
  let cs = filterList (c => contains c univ) g.corpus
  let rest = corpusProjectEdges univ gs
  if isEmptyStrs cs then rest else (g.project, cs) :: rest

-- realpath-compare one manifest-resolved dep root against each project dir, so
-- `app/../lib` and `lib` are recognised as the same directory.
projectForRoot : String -> List String -> String -> <IO> Option String
projectForRoot root xs0 dr =
  find (q => canonicalOrSelf (joinPath root q) == canonicalOrSelf dr) xs0

depRootsOf : List (String, String) -> List String
depRootsOf [] = []
depRootsOf ((_, r) :: rest) = r :: depRootsOf rest

depProjectsGo : String -> List String -> List String -> <IO> List String
depProjectsGo root univ xs0 = go xs0
  where
    go [] = []
    go (dr :: rest) = match projectForRoot root univ dr
      Some q => q :: go rest
      None => go rest

-- The projects `p`'s own medaka.toml declares in `[dependencies]`.  A dep
-- pointing outside the project universe (a vendored path, say) is dropped: it
-- has no gates of its own to run.
depProjectsOf : String -> List String -> String -> <IO> List String
depProjectsOf root univ p =
  sortUniqS (depProjectsGo root univ (depRootsOf (readDeps (joinPath root p))))

{- | The manifest dependency edges over the project universe. -}
projectDepEdges : String ->
  List String ->
  List String ->
  <IO> List (String, List String)
projectDepEdges root univ xs0 = go xs0
  where
    go [] = []
    go (p :: ps) =
      let ds = depProjectsOf root univ p
      let rest = go ps
      if isEmptyStrs ds then rest else (p, ds) :: rest

renderProjects : List String -> String
renderProjects [] = ""
renderProjects (p :: ps) = "\{p}\n" ++ renderProjects ps

{- | `--json`: the selection, whether it FAILED OPEN, and the changed-path list
   it was derived from.  `failOpen` is in the payload because the text rendering
   deliberately prints names and nothing else (it is read by `grep` and by a
   shell `for`), and a consumer that cannot tell a derived answer from a
   widened one cannot tell a narrowing bug from a safe default. -}
reachJson : Bool -> List String -> List String -> String
reachJson failOpen paths projects =
  render
      (jObject [
        ("projects", jArray (map JString projects)),
        ("failOpen", JBool failOpen),
        ("changed", jArray (map JString paths)),
      ])
    ++ "\n"

data ReachArgs = ReachArgs {
  registry : Option String,
  root : Option String,
  json : Bool,
  pathsFrom : Option String,
  paths : List String,
}

-- `--` ends flag parsing, so ANY string can be handed over as a path: a changed
-- path the classifier does not understand must fail OPEN (below), and that
-- promise would be worth nothing if a leading `-` could turn it into exit 1.
-- `args.mdk`'s `TrailingAfterSeparator` is exactly this policy: it consumes
-- the first bare `--` and hands everything after it back verbatim in `rest`.
-- withStrictDash: see the note near the imports above. Composes with
-- `withTrailing` below — the `--` escape hatch still hands anything after it
-- to `rest` verbatim, dash-shaped or not; strictDash only governs tokens
-- BEFORE the separator.
reachArgSpec : ArgSpec
reachArgSpec =
  withStrictDash
    (withTrailing
      TrailingAfterSeparator
      (spec "gate reach" [
        value ["--registry"] "PATH" "override the gate registry path",
        value ["--root"] "PATH" "override MEDAKA_ROOT",
        value ["--paths-from"] "PATH" "read changed paths from a file",
        switch ["--json"] "emit JSON",
      ]))

-- `reach` is the tree's only verb whose unrecognized-flag sentence carries an
-- extra hint after the shared `(known: …)` tail — appended here, on top of
-- the one-writer `unknownFlagMessage` rendering, not baked into it.  Since
-- `reach` declares no `OneOf`/`IntValue` flags, `invalidValueMessage` can
-- never fire, so any `Err` that survives the missing-value rewrites below
-- must be the unrecognized-flag one.
parseReachArgs : List String -> Result String ReachArgs
parseReachArgs argv = match parse reachArgSpec argv
  Err m => Err (reachRewriteErr m)
  Ok a => Ok ReachArgs {
    registry = flagValue "--registry" a,
    root = flagValue "--root" a,
    json = flag "--json" a,
    pathsFrom = flagValue "--paths-from" a,
    paths = a.positionals ++ a.rest,
  }

reachRewriteErr : String -> String
reachRewriteErr msg
  | msg == missingValueMessage reachArgSpec "--registry" =
    "medaka gate reach: --registry needs a path"
  | msg == missingValueMessage reachArgSpec "--root" =
    "medaka gate reach: --root needs a path"
  | msg == missingValueMessage reachArgSpec "--paths-from" =
    "medaka gate reach: --paths-from needs a path"
  | otherwise =
    -- The hint lands INSIDE the `(known: …)` parenthetical, matching the
    -- pre-migration wording exactly — splice before `unknownFlagMessage`'s
    -- trailing `)` rather than appending after it.
    stringSlice 0 (stringLength msg - 1) msg
      ++ "; use `--` before a path starting with '-')"

-- Blank lines are dropped from a `--paths-from` FILE and nowhere else.  `git
-- diff --name-only` ends in a newline, so its last line is always empty, and
-- classifying that would make every invocation fail open and the command
-- useless.  An empty POSITIONAL argument is NOT dropped: that one the caller
-- actually passed, and input this command cannot classify must widen, not vanish.
nonBlankPaths : List String -> List String
nonBlankPaths xs = filterList nonBlank xs

-- The changed-path list.  An unreadable `--paths-from` file FAILS OPEN (an
-- empty list selects the whole universe) rather than dying: this command sits
-- in front of a narrowing decision, so every unknown must widen.
reachPaths : ReachArgs -> <IO> List String
reachPaths a = match a.pathsFrom
  None => a.paths
  Some f => match readFile f
    Err m =>
      ePutStrLn
        "medaka gate reach: cannot read \{f} (\{hostTextAt f m}) — failing open to every project"
      []
    Ok src => a.paths ++ nonBlankPaths (splitNl src)

reachRoot : Option String -> <IO> String
reachRoot (Some p) = p
reachRoot None = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())

reachCmdBody : List String -> <IO> Unit
reachCmdBody argv = match parseReachArgs argv
  Err m => emit (Err m)
  Ok a =>
    let rpath = registryPath a.registry
    match readFile rpath
      Err m => emit (Err (registryReadError "reach" m))
      Ok src => match parseRegistry src
        Err m => emit (Err "medaka gate reach: \{m}")
        Ok gates =>
          let univ = projectUniverse gates
          let paths = reachPaths a
          let ces = corpusProjectEdges univ gates
          let deps = projectDepEdges (reachRoot a.root) univ univ
          let sel = reachProjects univ deps ces paths
          if a.json then
            putStr (reachJson (reachIsFailOpen paths) paths sel)
          else
            putStr (renderProjects sel)

-- ── `gate ci` — regenerate ci.yml's generated regions ───────────────────────
--
-- `medaka gate ci` (via `make gen-ci`) rewrites the marked regions in
-- `.github/workflows/ci.yml`: the `matrix.include:` blocks of the `gates` job
-- and of the `gates-early` job.  Each of the eight rows is a pure function of
-- the registry — the `[[shard]]` row (its runner options and the path to its
-- placement prose) plus every `[[gate]]` whose `shard` names it — so the
-- matrix can no longer disagree with the data `medaka gate list` answers from.
--
-- A row is in exactly one of the two jobs.  `gates` needs the `oracles` job,
-- so it holds the rows with `oracle_job = true`; `gates-early` needs only the
-- compiler build and holds the rest.  Which job a row waits for is a `needs:`
-- line, which a matrix key cannot vary, and that is why there are two regions.
--
-- Marker convention, following `docs/README.md`'s (`test/gen_docs_index.sh`):
-- a GENERATED region is delimited by two YAML comment lines at the region's
-- own indent, the file is otherwise hand-written, and regeneration is
-- idempotent.  The drift check is `medaka gate ci --check`, which compares in
-- memory and writes nothing — NOT `make gen-ci && git diff --exit-code`, which
-- heals an uncommitted hand-edit inside the region before the diff can see it
-- and also fires on an edit outside the region.
--
-- ⚠️ PATTERN BYTE-ORDER IS NOT PRESERVED, ON PURPOSE.  ci.yml's rows were
-- hand-written as GLOBS (`'diff_compiler_lex*'`); the registry stores one
-- `shard` per gate and no globs, so the only thing derivable from it is the
-- resolved gate-NAME list.  The generated `pattern:` therefore names every
-- gate in the row literally, in registry declaration order.  What is preserved
-- is what run_gates.sh actually consumes: the SET of gates each row resolves
-- to (contract §7.2(b)).  Quoting is reproduced exactly and is load-bearing on
-- both layers — outer double quotes make one YAML scalar, inner single quotes
-- survive into `sh` unexpanded (run_gates.sh runs under dash).
--
-- ⚠️ THE NAMED-GATE STEPS ARE NOT GENERATED, AND THAT IS A MEASUREMENT, NOT AN
-- OMISSION.  `soundness`/`compiler-soundness`/`wasm` invoke gates by literal
-- name rather than through a shard pattern, and the registry cannot say which
-- job runs which: `shard = "other-job"` is one sentinel covering seven
-- different jobs (S-1's report §7).  The counterexample is exact —
-- check_fingerprint_parity and check_keyword_sync carry IDENTICAL values
-- in every scheduling field (`area = "types"`, `shard = "other-job"`,
-- `project = "compiler"`, `tiers = ["merge"]`, `cost = "cheap"`,
-- `kind = "exec"`), yet the first is a step of `compiler-soundness` under that
-- job's `needs.detect` guard and the second is a step of `soundness`, which
-- ci.yml documents as DELIBERATELY UNGUARDED ("guarding a doc gate on
-- docs_only would skip it on precisely the PRs it exists to police").
-- Generating those steps would mean hard-coding a job -> gate-name table HERE,
-- which relocates the authority from ci.yml into this file without making the
-- registry the source of truth — strictly worse than the hand-written steps it
-- would replace.  Their coverage is a reachability question
-- (`diff_compiler_ci_shard_coverage.sh` already counts a literal name in a
-- step as covering that gate), not a placement one, and it belongs to S-4.
--
-- Byte-determinism: every list below is a fold over FILE ORDER (the registry's
-- own `[[shard]]` and `[[gate]]` order) — no sort, no locale-sensitive
-- comparison, nothing read from the environment.  `make gen-ci` still exports
-- `LC_ALL=C` as `test/gen_docs_index.sh` does, so the two generators keep one
-- story about reproducibility even though this one has no `sort` to pin.

-- The workflow file, and the region markers inside it.  Both markers are
-- matched as WHOLE LINES at the matrix's own indent, so a mention of either
-- string in prose elsewhere in the file cannot be mistaken for the region.
ciWorkflowRel : String
ciWorkflowRel = ".github/workflows/ci.yml"

ciMatrixBegin : String
ciMatrixBegin =
  "          # GENERATED:BEGIN gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND."

ciMatrixEnd : String
ciMatrixEnd = "          # GENERATED:END gates-matrix"

-- The `gates-early` job's region.  The name does not contain `gates-matrix`
-- after `GENERATED:BEGIN `, so a reader that looks for the first region by
-- that substring does not count this one.
ciEarlyBegin : String
ciEarlyBegin =
  "          # GENERATED:BEGIN early-gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND."

ciEarlyEnd : String
ciEarlyEnd = "          # GENERATED:END early-gates-matrix"

-- One line of a row's placement prose, as a YAML comment at the field indent.
-- A blank prose line becomes a bare `#`, never `# ` — a trailing space is
-- invisible in review and would make the output differ from a hand-edit.
ciProseLine : String -> String
ciProseLine "" = "            #"
ciProseLine l = "            # \{l}"

-- Drop the single empty segment `splitNl` leaves for a file's trailing
-- newline.  A prose file with a genuine blank LAST line would lose it; that is
-- the same normalization every other consumer of these files applies, and a
-- trailing blank comment line carries nothing.
dropTrailBlank : List String -> List String
dropTrailBlank [] = []
dropTrailBlank (x :: [])
  | x == "" = []
  | otherwise = [x]
dropTrailBlank (x :: xs) = x :: dropTrailBlank xs

-- `'a' 'b' 'c'` — the inner single-quoted token list of a row's pattern.
ciQuotedNames : List Gate -> String
ciQuotedNames [] = ""
ciQuotedNames (g :: []) = "'\{g.name}'"
ciQuotedNames (g :: gs) = "'\{g.name}' \{ciQuotedNames gs}"

-- The gates of one row, in registry order.
ciShardGates : String -> List Gate -> List Gate
ciShardGates nm gs = filterList (g => (g : Gate).shard == nm) gs

-- A `"1"` matrix key is emitted ONLY when the option is on — ci.yml omits the
-- key entirely when off, and that asymmetry is the file's convention, not the
-- registry's (`shardBool` insists the boolean is present in the registry for
-- exactly this reason).
ciOptLine : String -> Bool -> List String
ciOptLine _ False = []
ciOptLine key True = ["            \{key}: \"1\""]

ciRowLines : List Gate -> List String -> Shard -> List String
ciRowLines rowGates prose sh =
  ["          - name: \{sh.name}"]
    ++ map ciProseLine prose
    ++ ["            pattern: \"\{ciQuotedNames rowGates}\""]
    ++ ciOptLine "full_cores" sh.fullCores
    ++ ciOptLine "wasm_arm" sh.wasmArm
    ++ ciOptLine "oracle_job" sh.oracleJob

-- Build one row, reading its prose file.  A row with NO gates is a hard error:
-- ci.yml's own `plan` step fails such a shard with `::error::pattern matched NO
-- gates`, and emitting the empty pattern that produces it would be generating
-- a known-broken file.
ciOneRow : String -> List Gate -> Shard -> <IO> Result String (List String)
ciOneRow root gates sh = match ciShardGates sh.name gates
  [] =>
    Err
      "medaka gate ci: shard '\{sh.name}' has no gates in the registry — a row with an empty pattern fails its own shard in CI"
  rowGates => match readFile (joinPath root sh.rationale)
    Err m =>
      Err
        "medaka gate ci: shard '\{sh.name}': cannot read rationale \{sh.rationale}: \{hostTextAt (joinPath root sh.rationale) m}"
    Ok src => Ok (ciRowLines rowGates (dropTrailBlank (splitNl src)) sh)

ciRowsLoop : String ->
  List Gate ->
  List Shard ->
  List String ->
  <IO> Result String (List String)
ciRowsLoop root gates xs0 acc0 = go xs0 acc0
  where
    go [] acc = Ok (reverseL acc)
    go (sh :: shs) acc = match ciOneRow root gates sh
      Err m => Err m
      Ok ls => go shs (reverseL ls ++ acc)

-- Whether a row belongs to the `gates` job, which waits for the `oracles` job.
ciWaits : Shard -> Bool
ciWaits sh = sh.oracleJob

-- Is every gate's `shard` either a declared row or the `other-job` sentinel?
-- A typo'd shard name would otherwise drop that gate from the matrix SILENTLY
-- — the gate stays in the registry, answers `gate list`, and runs nowhere.
ciKnownShard : List Shard -> String -> Bool
ciKnownShard _ "other-job" = True
ciKnownShard [] _ = False
ciKnownShard (sh :: shs) nm = sh.name == nm || ciKnownShard shs nm

ciUnknownShards : List Shard -> List Gate -> List String
ciUnknownShards _ [] = []
ciUnknownShards shs (g :: gs)
  | ciKnownShard shs g.shard = ciUnknownShards shs gs
  | otherwise = "\{g.name} (shard '\{g.shard}')" :: ciUnknownShards shs gs

-- ── Splicing the region ─────────────────────────────────────────────────────

ciCountLine : String -> List String -> Int
ciCountLine _ [] = 0
ciCountLine want (l :: ls)
  | l == want = 1 + ciCountLine want ls
  | otherwise = ciCountLine want ls

ciIndexOf : String -> List String -> Int -> Int
ciIndexOf _ [] _ = -1
ciIndexOf want (l :: ls) i
  | l == want = i
  | otherwise = ciIndexOf want ls (i + 1)

-- Copy from the END marker `end` onward, verbatim.
ciAfterEnd : String -> List String -> List String
ciAfterEnd _ [] = []
ciAfterEnd end (l :: ls)
  | l == end = l :: ls
  | otherwise = ciAfterEnd end ls

ciSpliceGo : String -> String -> List String -> List String -> List String
ciSpliceGo begin end gen xs0 = go xs0
  where
    go [] = []
    go (l :: ls)
      | l == begin = l :: gen ++ ciAfterEnd end ls
      | otherwise = l :: go ls

-- The markers `begin` and `end` must appear EXACTLY once each, in order.
-- Anything else is a malformed file, and splicing it would quietly drop or
-- duplicate the region.
ciSpliceRegion : String ->
  String ->
  List String ->
  List String ->
  Result String (List String)
ciSpliceRegion begin end gen src
  | ciCountLine begin src /= 1 =
    Err
      "medaka gate ci: \{ciWorkflowRel} must contain exactly one BEGIN marker line (found \{intToString (ciCountLine begin src)}):\n\{begin}"
  | ciCountLine end src /= 1 =
    Err
      "medaka gate ci: \{ciWorkflowRel} must contain exactly one END marker line (found \{intToString (ciCountLine end src)}):\n\{end}"
  | ciIndexOf end src 0 < ciIndexOf begin src 0 =
    Err
      "medaka gate ci: \{ciWorkflowRel}: the END marker precedes the BEGIN marker"
  | otherwise = Ok (ciSpliceGo begin end gen src)

{- | Both regions spliced: `late` is the rows of the `gates` job and `early`
   the rows of `gates-early`.

   A job whose matrix has no row is not a valid workflow, so a workflow that
   has a job for rows the registry does not declare is refused, and so is a
   registry with rows the workflow has no job for.  A workflow with no
   `gates-early` region at all is accepted when no row is early. -}
ciSplice : List String ->
  List String ->
  List String ->
  Result String (List String)
ciSplice late early src
  | isEmptyStrs late =
    Err
      "medaka gate ci: no [[shard]] row has oracle_job = true, so the `gates` job of \{ciWorkflowRel} would have an empty matrix"
  | isEmptyStrs early && not (ciHasEarlyRegion src) =
    ciSpliceRegion ciMatrixBegin ciMatrixEnd late src
  | isEmptyStrs early =
    Err
      "medaka gate ci: no [[shard]] row has oracle_job = false, so the `gates-early` job of \{ciWorkflowRel} would have an empty matrix"
  | otherwise = do
    out <- ciSpliceRegion ciMatrixBegin ciMatrixEnd late src
    ciSpliceRegion ciEarlyBegin ciEarlyEnd early out

ciHasEarlyRegion : List String -> Bool
ciHasEarlyRegion src =
  ciCountLine ciEarlyBegin src > 0 || ciCountLine ciEarlyEnd src > 0

-- ── The command ─────────────────────────────────────────────────────────────

data CiArgs = CiArgs {
  registry : Option String,
  workflow : Option String,
  check : Bool,
}

parseCiArgs : List String -> CiArgs -> Result String CiArgs
parseCiArgs [] acc = Ok acc
parseCiArgs ("--registry" :: p :: rest) acc =
  parseCiArgs rest CiArgs { acc | registry = Some p }
parseCiArgs ("--registry" :: []) _ =
  Err "medaka gate ci: --registry needs a path"
parseCiArgs ("--workflow" :: p :: rest) acc =
  parseCiArgs rest CiArgs { acc | workflow = Some p }
parseCiArgs ("--workflow" :: []) _ =
  Err "medaka gate ci: --workflow needs a path"
parseCiArgs ("--check" :: rest) acc =
  parseCiArgs rest CiArgs { acc | check = True }
parseCiArgs (a :: _) _ = Err "medaka gate ci: unexpected argument: \{a}"

-- `<MEDAKA_ROOT>/.github/workflows/ci.yml` unless --workflow overrides it —
-- the same exe-relative resolution `registryPath` uses, for the same reason.
ciWorkflowPath : Option String -> String -> String
ciWorkflowPath (Some p) _ = p
ciWorkflowPath None root = joinPath root ciWorkflowRel

-- Everything that can go wrong before a byte is written, as one `Result`, so
-- the command keeps `emit`'s single exit site.
ciNewText : String -> String -> String -> String -> <IO> Result String String
ciNewText root regPath regSrc wfSrc = match parseRegistry regSrc
  Err m => Err "medaka gate ci: \{m}"
  Ok gates => match parseShards regSrc
    Err m => Err "medaka gate ci: \{m}"
    Ok shs => match ciUnknownShards shs gates
      [] => do
        late <- ciRowsLoop root gates (filterList ciWaits shs) []
        early <- ciRowsLoop
          root
          gates
          (filterList (sh => not (ciWaits sh)) shs)
          []
        map joinNl (ciSplice late early (splitNl wfSrc))
      bad =>
        Err
          "medaka gate ci: \{regPath}: gate(s) name a shard with no [[shard]] row: \{joinSpace bad}"

-- Write only on a real change: an unconditional write would touch the file's
-- mtime on every no-op run, and `make gen-ci` is meant to be free to re-run.
ciWrite : String -> String -> String -> <IO> Unit
ciWrite wfPath wfSrc out
  | out == wfSrc = putStr "medaka gate ci: \{wfPath} already up to date\n"
  | otherwise = match writeFile wfPath out
    Err m =>
      emit
        (Err "medaka gate ci: cannot write \{wfPath}: \{hostTextAt wfPath m}")
    Ok _ => putStr "medaka gate ci: regenerated the gates matrix in \{wfPath}\n"

-- The first line at which the on-disk file and the regenerated text part
-- company, rendered for a human.  `ciNewText` copies everything before the
-- BEGIN marker and everything from the END marker onward VERBATIM
-- (`ciSpliceGo`/`ciAfterEnd`), so any line this reports is necessarily inside
-- the generated region: an edit outside it appears identically on both sides
-- and can never be the first difference.
ciDiffAt : List String -> List String -> Int -> String
ciDiffAt [] [] _ = "  (the two texts differ only in trailing newline)"
ciDiffAt [] (g :: _) n =
  "  line \{intToString n}:\n    on disk:   <end of file>\n    generated: \{g}"
ciDiffAt (d :: _) [] n =
  "  line \{intToString n}:\n    on disk:   \{d}\n    generated: <end of file>"
ciDiffAt (d :: ds) (g :: gs) n
  | d == g = ciDiffAt ds gs (n + 1)
  | otherwise =
    "  line \{intToString n}:\n    on disk:   \{d}\n    generated: \{g}"

-- `--check`: the SAME comparison `ciWrite` makes, with no write and no shell
-- out to `git diff`.  Two reasons it is not "regenerate, then `git diff`":
-- writing first HEALS an uncommitted hand-edit inside the region before the
-- diff can see it (the check then passes having destroyed the edit), and
-- `git diff` on the whole file also fires on an uncommitted edit OUTSIDE the
-- region, which this check by construction does not (see `ciDiffAt`).
ciCheckResult : String -> String -> String -> Result String String
ciCheckResult wfPath wfSrc out
  | out == wfSrc = Ok "medaka gate ci: \{wfPath} already up to date\n"
  | otherwise =
    Err
      (stringConcat [
        "medaka gate ci: \{wfPath}: the generated gates-matrix region does not\n",
        "match what test/gates.toml generates.  First difference:\n",
        ciDiffAt (splitNl wfSrc) (splitNl out) 1,
        "\nRun 'make gen-ci' and commit the result.\n",
      ])

ciCmdBody : List String -> <IO> Unit
ciCmdBody argv = match parseCiArgs argv CiArgs {
  registry = None,
  workflow = None,
  check = False,
}
  Err m => emit (Err m)
  Ok a =>
    let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
    let regPath = registryPath a.registry
    let wfPath = ciWorkflowPath a.workflow root
    match readFile regPath
      Err m => emit (Err (registryReadError "ci" m))
      Ok regSrc => match readFile wfPath
        Err m =>
          emit
            (Err
              "medaka gate ci: cannot read \{wfPath}: \{hostTextAt wfPath m}")
        Ok wfSrc => match ciNewText root regPath regSrc wfSrc
          Err m => emit (Err m)
          Ok out =>
            if a.check then
              emit (ciCheckResult wfPath wfSrc out)
            else
              ciWrite wfPath wfSrc out

-- ── The command ─────────────────────────────────────────────────────────────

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

-- `<MEDAKA_ROOT>/test/gate_cost_baseline.json` unless --baseline overrides it,
-- the same exe-relative resolution `registryPath` uses.
balBaselinePath : Option String -> String -> String
balBaselinePath (Some p) _ = p
balBaselinePath None root =
  joinPath (joinPath root "test") "gate_cost_baseline.json"

-- Write only on a real change, like `ciWrite`: an unconditional write touches
-- the file's mtime on every no-op run, and a no-op run is the NORMAL case once
-- the matrix is balanced.
balWrite : String -> String -> String -> String -> <IO> Unit
balWrite regPath regSrc out head
  | out == regSrc =
    putStr
      "\{head}medaka gate balance: \{regPath} already balanced — no shard assignment changed\n"
  | otherwise = match writeFile regPath out
    Err m =>
      emit
        (Err
          "\{head}medaka gate balance: cannot write \{regPath}: \{hostTextAt regPath m}")
    Ok _ =>
      putStr
        "\{head}medaka gate balance: rewrote the shard assignments in \{regPath}\n"

-- `--check`: the SAME comparison `balWrite` makes, in memory, with no write —
-- `ciCheckResult`'s shape, and for its reason.  Regenerating first and then
-- shelling out to `git diff` would HEAL an uncommitted hand-edit before the
-- check could see it, and would also fire on an uncommitted edit to a field
-- this command never touches.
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

balCmdBody : List String -> <IO> Unit
balCmdBody argv = match parseBalArgs argv BalArgs {
  registry = None,
  baseline = None,
  check = False,
}
  Err m => emit (Err m)
  Ok a =>
    let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
    let regPath = registryPath a.registry
    let basePath = balBaselinePath a.baseline root
    match readFile regPath
      Err m => emit (Err (registryReadError "balance" m))
      Ok regSrc => match readFile basePath
        Err m =>
          emit
            (Err
              "medaka gate balance: cannot read cost baseline \{basePath}: \{hostTextAt basePath m}")
        Ok baseSrc =>
          let orcs = balGateOracles root regSrc
          let known = knownOracles root
          let mc = multicallOracles root
          match balNewText regPath regSrc baseSrc orcs known mc
            Err m => emit (Err m)
            Ok (head, out) =>
              if a.check then
                emit (balCheckResult regPath regSrc out head)
              else
                balWrite regPath regSrc out head

data BudgetArgs = BudgetArgs {
  registry : Option String,
  baseline : Option String,
  commitMessage : String,
}

-- withStrictDash: see the note near the imports above.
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

-- `budget`, like `verify`, takes no positionals — a leftover token is
-- rejected the same way an unclaimed flag would be.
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

budgetCmdBody : List String -> <IO> Unit
budgetCmdBody argv = match parseBudgetArgs argv
  Err m => emit (Err m)
  Ok a =>
    let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
    let regPath = registryPath a.registry
    let basePath = balBaselinePath a.baseline root
    match readFile regPath
      Err m => emit (Err (registryReadError "budget" m))
      Ok regSrc => match readFile basePath
        Err m =>
          emit
            (Err
              "medaka gate budget: cannot read cost baseline \{basePath}: \{hostTextAt basePath m}")
        Ok baseSrc =>
          emit
            (budgetOutput
              regPath
              regSrc
              baseSrc
              (balGateOracles root regSrc)
              (knownOracles root)
              (multicallOracles root)
              a.commitMessage)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "hostTextAt" false) (mem "dirOf" false) (mem "baseOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "render" false) (mem "parse" false "parseJson") (mem "get" false "jsonGet") (mem "asInt" false "jsonAsInt"))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "defaultMedakaRoot" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "entrySearchRoots" false) (mem "findProjectRootOrSelf" false) (mem "moduleFileOf" false) (mem "readDeps" false))))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("int") ((mem "parse" false "parseInt"))))
(DUse false (UseGroup ("list") ((mem "isSortedBy" false) (mem "reverse" false))))
(DUse false (UseGroup ("path") ((mem "normalize" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("temp") ((mem "createDirIn" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "Trailing" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withTrailing" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false) (mem "unknownFlagMessage" false) (mem "missingValueMessage" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "Shard" false) (mem "Selector" false) (mem "parseRegistry" false) (mem "parseShards" false) (mem "globMatch" false) (mem "parseSelector" false) (mem "tierPartOf" false) (mem "selectGates" false) (mem "renderJson" false) (mem "renderShardsJson" false) (mem "renderShards" false) (mem "renderNames" false) (mem "joinSpace" false))))
(DUse false (UseGroup ("tools" "gate_cost") ((mem "baselineKey" false))))
(DUse false (UseGroup ("tools" "gate_pack") ((mem "balNewText" false) (mem "balOtherJob" false) (mem "budgetOutput" false) (mem "timeoutFor" false))))
(DUse false (UseGroup ("tools" "gate_source") ((mem "charAtOr" false) (mem "importedModules" false) (mem "nativeRootMarkers" false) (mem "rootedPaths" false) (mem "shellRootMarkers" false) (mem "stripComments" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "anyList" false) (mem "contains" false) (mem "endsWith" false) (mem "escStr" false) (mem "filterList" false) (mem "joinNl" false) (mem "joinWith" false) (mem "listLen" false) (mem "parseDecChecked" false) (mem "reverseL" false) (mem "sortUniqS" false) (mem "splitNl" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "strContains") (mem "fromChars" false) (mem "split" false "strSplit") (mem "stripPrefix" false) (mem "trimAscii" false) (mem "words" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false) (mem "isDigit" false) (mem "isLowerAscii" false))))
(DTypeSig true "gateHelpText" (TyCon "String"))
(DFunDef false "gateHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka gate — Query the gate registry (test/gates.toml)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka gate list    [<selector>...] [--json] [--registry <path>]\n")) (ELit (LString "  medaka gate list    --shards [--json] [--registry <path>]\n")) (ELit (LString "  medaka gate run     [<selector>...] [--dry-run] [--json] [--report <path>]\n")) (ELit (LString "                      [--timeout <secs>] [--jobs <n>] [--no-stale-check]\n")) (ELit (LString "                      [--registry <path>]\n")) (ELit (LString "  medaka gate verify  [--registry <path>]\n")) (ELit (LString "  medaka gate explain <path> [--prose] [--registry <path>]\n")) (ELit (LString "  medaka gate reach   [<changed-path>...] [--paths-from <file>] [--json]\n")) (ELit (LString "                      [--registry <path>] [--root <path>]\n")) (ELit (LString "  medaka gate ci      [--check] [--registry <path>] [--workflow <path>]\n")) (ELit (LString "  medaka gate balance [--check] [--registry <path>] [--baseline <path>]\n")) (ELit (LString "  medaka gate budget  [--registry <path>] [--baseline <path>]\n")) (ELit (LString "                      [--commit-message <text>]\n")) (ELit (LString "\n")) (ELit (LString "Selectors (conjunction — a gate must match all of them):\n")) (ELit (LString "  name:<glob>      gate name, e.g. name:diff_compiler_*\n")) (ELit (LString "  area:<glob>      semantic area, e.g. area:backend\n")) (ELit (LString "  project:<glob>   owning project, e.g. project:sqlite\n")) (ELit (LString "  tier:<glob>      a RUN of this gate: merge | nightly | ondemand, optionally\n")) (ELit (LString "                   /<mode> (the invocation delta, e.g. nightly/PERF_DEEP=1).\n")) (ELit (LString "                   A gate can have several; the glob matches a whole token or\n")) (ELit (LString "                   its tier part, so tier:nightly selects every mode.\n")) (ELit (LString "  <glob>           sugar for name:<glob>\n")) (ELit (LString "\n")) (ELit (LString "A selector matching zero gates is an error, not an empty list.\n")) (ELit (LString "\n")) (ELit (LString "  --json             list: the registry entries as JSON.\n")) (ELit (LString "  --shards           list: the ci.yml `gates` matrix rows, not the gates.\n")) (ELit (LString "                     run: the machine-readable run report as JSON.\n")) (ELit (LString "  --registry <path>  read this registry instead of <MEDAKA_ROOT>/test/gates.toml\n")) (ELit (LString "\n")) (ELit (LString "`gate balance` only:\n")) (ELit (LString "  --check            derive the assignment in memory and report whether the\n")) (ELit (LString "                     committed one matches it; write nothing\n")) (ELit (LString "  --baseline <path>  read this cost baseline instead of\n")) (ELit (LString "                     <MEDAKA_ROOT>/test/gate_cost_baseline.json\n")) (ELit (LString "\n")) (ELit (LString "`gate balance` CHOOSES each gate's `shard` row from the registry's own\n")) (ELit (LString "constraints plus the measured cost baseline, and rewrites the `shard = \"...\"`\n")) (ELit (LString "lines in test/gates.toml in place. A full_cores row is CLOSED: its members\n")) (ELit (LString "are declared by that [[shard]] row's `pinned_gates` and checked in both\n")) (ELit (LString "directions, so they are neither packed nor hand-assignable. A gate needing\n")) (ELit (LString "wasm-tools/node only lands on a\n")) (ELit (LString "row with wasm_arm = true, and a gate reading an oracle the `oracles` job\n")) (ELit (LString "builds only on a row with oracle_job = true, which starts after that job.\n")) (ELit (LString "It refuses rather than pack from a missing cost,\n")) (ELit (LString "and fails when the assignment it would emit misses its pole/floor budget.\n")) (ELit (LString "\n")) (ELit (LString "`gate run` only:\n")) (ELit (LString "  --dry-run          print the resolved invocation plan; execute nothing\n")) (ELit (LString "  --report <path>    write the per-gate timing report (JSON) to <path>\n")) (ELit (LString "  --timeout <secs>   override the per-gate fuse (default by `cost`:\n")) (ELit (LString "                     cheap 300s, medium 900s, heavy 3600s)\n")) (ELit (LString "  --jobs <n>         ACCEPTED BUT IGNORED — this runner is sequential; the\n")) (ELit (LString "                     value is recorded in the report.  Medaka has no\n")) (ELit (LString "                     concurrency primitive (stdlib/runtime.mdk has no\n")) (ELit (LString "                     fork/waitpid) and runCommand blocks.\n")) (ELit (LString "  --no-stale-check   skip the stale-oracle refusal (as NO_STALE_CHECK=1 does;\n")) (ELit (LString "                     it is also skipped whenever CI is set, on purpose)\n")) (ELit (LString "\n")) (ELit (LString "`gate run` reports each gate's RAW exit code and never normalizes polarity:\n")) (ELit (LString "diff_compiler_must_fail is healthy when RED ([G-MUST-FAIL]).\n")) (ELit (LString "\n")) (ELit (LString "`gate verify` is the drift gate: text-only, no build. Checks every gate\n")) (ELit (LString "candidate (test/preflight.sh's own candidate universe) is enrolled or\n")) (ELit (LString "explicitly listed as a non-gate tool, every entry's run/oracles/corpus\n")) (ELit (LString "targets exist, every entry is reachable by a selector, no two entries\n")) (ELit (LString "share a `name`, every entry's `cost` and `tiers` are well formed, and\n")) (ELit (LString "every merge-tier entry names something it reads, and every entry names\n")) (ELit (LString "the files its gate can be seen to read.\n")) (ELit (LString "Exits nonzero on any violation. It checks the SHAPE of `tiers`, not\n")) (ELit (LString "whether it agrees with the workflows — that is\n")) (ELit (LString "test/diff_compiler_tier_drift.sh, which reads the workflow YAML.\n")) (ELit (LString "\n")) (ELit (LString "`gate ci` regenerates the marked GENERATED regions in\n")) (ELit (LString ".github/workflows/ci.yml — the matrix rows of the `gates` job and of\n")) (ELit (LString "the `gates-early` job, which does not wait for the oracles — from\n")) (ELit (LString "the registry's [[shard]] rows and every entry's `shard` field. Run it\n")) (ELit (LString "via `make gen-ci`.\n")) (ELit (LString "\n")) (ELit (LString "  --check            ci: compare only — compute the generated text and\n")) (ELit (LString "                     compare it IN MEMORY to the file on disk, writing\n")) (ELit (LString "                     nothing. Exit 0 when they agree, 1 with the first\n")) (ELit (LString "                     differing line when they do not. This is the drift\n")) (ELit (LString "                     check; regenerating first would heal an uncommitted\n")) (ELit (LString "                     hand-edit before any diff could see it, and diffing\n")) (ELit (LString "                     the whole file would also fire on an edit OUTSIDE\n")) (ELit (LString "                     the generated region.\n")) (ELit (LString "\n")) (ELit (LString "The named-gate steps in soundness/wasm are NOT\n")) (ELit (LString "generated — the registry cannot say which job runs which (see the\n")) (ELit (LString "`gate ci` section of compiler/tools/gate_cmd.mdk).\n")) (ELit (LString "\n")) (ELit (LString "`gate explain <path>` is the reverse lookup: which entries select a\n")) (ELit (LString "changed path, and why. Two layers, printed with preflight's own prefixes:\n")) (ELit (LString "the registry-level POLICY (FULL on a blast-radius path; UNMAPPED + FULL on\n")) (ELit (LString "an unmatched non-prose path; UNMAPPED alone on prose; INLANG on a test\n")) (ELit (LString "module of the compiler, which `make test` runs), then, on GATE lines, the\n")) (ELit (LString "entries whose `sources` globs, `corpus` directories, `run` file or\n")) (ELit (LString "`oracles` probe name the path. A glob starting with `*`, `compiler/*` or\n")) (ELit (LString "`test/*` is whole-tree: it selects its gate, but the path stays UNMAPPED\n")) (ELit (LString "without another reason. A gate no pull request runs is on a NIGHTLY line.\n")) (ELit (LString "A bare token that is also a field value (name/area/project/tier/run) gets\n")) (ELit (LString "TOKEN lines.\n")) (ELit (LString "\n")) (ELit (LString "`gate explain --prose <path>` prints ONLY layer 1b's verdict, `PROSE` or\n")) (ELit (LString "`NONDOC`, and reads no registry. It exists so that\n")) (ELit (LString "test/diff_compiler_prose_classifier.sh can diff this classifier against\n")) (ELit (LString "the one .github/workflows/ci.yml's `detect` job runs (#2200).\n")) (ELit (LString "\n")) (ELit (LString "`gate reach <changed-path>...` is the project scoping of a pull request\n")) (ELit (LString "run and a merge-queue entry (#2179): which projects must run their gates\n")) (ELit (LString "for a diff touching those paths. A path under <project>/ selects that\n")) (ELit (LString "project, plus every project whose medaka.toml [dependencies] reaches it,\n")) (ELit (LString "plus the owning project of every gate whose `corpus` names a selected\n")) (ELit (LString "project. Any other path selects `compiler` and no library project. An\n")) (ELit (LString "empty list, an empty or absolute path, and a path that decides the\n")) (ELit (LString "scoping (.github/, test/gates.toml, test/preflight.sh) FAIL OPEN to every\n")) (ELit (LString "project.\n")) (ELit (LString "\n")) (ELit (LString "`gate budget` is #2180's governor: text-only, no build. Reds when (a) a\n")) (ELit (LString "schedulable gate has no cost baseline entry, (b) a gate's measured cost\n")) (ELit (LString "has eaten into the tolerance-adjusted timeout its declared `cost` class\n")) (ELit (LString "implies, (c) the projected pole/floor (the same number `gate balance\n")) (ELit (LString "--check` derives) exceeds S-4's budget, or (d) a baseline row names no\n")) (ELit (LString "gate the registry currently declares. Any violation may be accepted on\n")) (ELit (LString "purpose with a `Gate-Budget-Override: <token>` trailer on the commit\n")) (ELit (LString "message (there is no PR body in a merge_group run) — the failing gate\n")) (ELit (LString "prints the exact trailer to paste.\n")) (ELit (LString "\n")) (ELit (LString "  --commit-message <text>  budget: the commit message to scan for\n")) (ELit (LString "                     `Gate-Budget-Override:` trailers. Omit for none.\n")))))
(DData Private "ListArgs" () ((variant "ListArgs" (ConNamed (field "json" (TyCon "Bool")) (field "shards" (TyCon "Bool")) (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "selectors" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "missingValueOverride" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "missingValueOverride" ((PVar "sp") (PVar "xs0") (PVar "msg")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "msg")) (clause ((PCons (PTuple (PVar "flg") (PVar "custom")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "sp")) (EVar "flg"))) (EVar "custom") (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "listArgSpec" (TyCon "ArgSpec"))
(DFunDef false "listArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate list"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit machine-readable JSON"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--shards")))) (ELit (LString "print each entry's shard placement"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path")))))))
(DTypeSig false "listMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "listMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate list: --registry needs a path")))))
(DTypeSig false "parseListArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ListArgs"))))
(DFunDef false "parseListArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "listArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "listArgSpec")) (EVar "listMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (ERecordCreate "ListArgs" ((fa "json" (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (fa "shards" (EApp (EApp (EVar "flag") (ELit (LString "--shards"))) (EVar "a"))) (fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "selectors" (EFieldAccess (EVar "a") "positionals"))))))))
(DTypeSig false "parseSelectors" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Selector")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Selector"))))))
(DFunDef false "parseSelectors" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseSels") (EVar "acc")) (EListLit))))
(DFunDef false "parseSelectors" ((PCons (PVar "t") (PVar "ts")) (PVar "acc")) (EMatch (EApp (EVar "parseSelector") (EVar "t")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "s")) () (EApp (EApp (EVar "parseSelectors") (EVar "ts")) (EBinOp "::" (EVar "s") (EVar "acc"))))))
(DTypeSig false "reverseSels" (TyFun (TyApp (TyCon "List") (TyCon "Selector")) (TyFun (TyApp (TyCon "List") (TyCon "Selector")) (TyApp (TyCon "List") (TyCon "Selector")))))
(DFunDef false "reverseSels" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseSels" ((PCons (PVar "s") (PVar "ss")) (PVar "acc")) (EApp (EApp (EVar "reverseSels") (EVar "ss")) (EBinOp "::" (EVar "s") (EVar "acc"))))
(DTypeSig false "registryPath" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "registryPath" ((PCon "Some" (PVar "p"))) (EVar "p"))
(DFunDef false "registryPath" ((PCon "None")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test")))) (ELit (LString "gates.toml"))))))
(DTypeSig false "registryReadError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "registryReadError" ((PVar "verb") (PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": cannot read registry: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "m")))) (ELit (LString ""))))
(DTypeSig false "listOutput" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "listOutput" ((PVar "argv")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseListArgs") (EVar "argv"))) (ELam ((PVar "a")) (EMatch (EApp (EApp (EVar "parseSelectors") (EFieldAccess (EVar "a") "selectors")) (EListLit)) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "sels")) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "list"))) (EVar "m")))) (arm (PCon "Ok" (PVar "src")) () (EIf (EFieldAccess (EVar "a") "shards") (EApp (EApp (EApp (EVar "shardsOutput") (EFieldAccess (EVar "a") "json")) (EFieldAccess (EVar "a") "selectors")) (EVar "src")) (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EApp (EApp (EApp (EApp (EVar "selectionOutput") (EFieldAccess (EVar "a") "json")) (EFieldAccess (EVar "a") "selectors")) (EApp (EApp (EVar "selectGates") (EVar "sels")) (EVar "gates"))) (EVar "path"))))))))))))))
(DTypeSig false "shardsOutput" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "shardsOutput" ((PVar "isJson") (PVar "tokens") (PVar "src")) (EIf (EApp (EVar "not") (EApp (EVar "isEmptyStrs") (EVar "tokens"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: --shards takes no selectors (got: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString ")")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "parseShards") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "shs")) () (EIf (EVar "isJson") (EApp (EVar "Ok") (EBinOp "++" (EApp (EVar "renderShardsJson") (EVar "shs")) (ELit (LString "\n")))) (EApp (EVar "Ok") (EApp (EVar "renderShards") (EVar "shs")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "selectionOutput" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "selectionOutput" (PWild (PVar "tokens") (PList) (PVar "path")) (EIf (EApp (EVar "isEmptyStrs") (EVar "tokens")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " contains no gates")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: no gates match: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "selectionOutput" ((PVar "isJson") PWild (PCons (PVar "g") (PVar "gs")) PWild) (EIf (EVar "isJson") (EApp (EVar "Ok") (EBinOp "++" (EApp (EVar "renderJson") (EBinOp "::" (EVar "g") (EVar "gs"))) (ELit (LString "\n")))) (EApp (EVar "Ok") (EApp (EVar "renderNames") (EBinOp "::" (EVar "g") (EVar "gs"))))))
(DTypeSig false "emit" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emit" ((PCon "Err" (PVar "msg"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1))))))
(DFunDef false "emit" ((PCon "Ok" (PVar "out"))) (EApp (EVar "putStr") (EVar "out")))
(DTypeSig false "isEmptyStrs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isEmptyStrs" ((PList)) (EVar "True"))
(DFunDef false "isEmptyStrs" (PWild) (EVar "False"))
(DTypeSig true "runGateCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runGateCmd" ((PList)) (EApp (EVar "emit") (EApp (EVar "Err") (ELit (LString "usage: medaka gate <list|run|verify|explain|reach|ci|balance|budget> [<selector>...] [--json]")))))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "list")) (PVar "rest"))) (EApp (EVar "emit") (EApp (EVar "listOutput") (EVar "rest"))))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "run")) (PVar "rest"))) (EApp (EVar "runRunCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "verify")) (PVar "rest"))) (EApp (EVar "verifyCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "explain")) (PVar "rest"))) (EApp (EVar "explainCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "reach")) (PVar "rest"))) (EApp (EVar "reachCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "ci")) (PVar "rest"))) (EApp (EVar "ciCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "balance")) (PVar "rest"))) (EApp (EVar "balCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "budget")) (PVar "rest"))) (EApp (EVar "budgetCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PVar "sub") PWild)) (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate: unknown subcommand '")) (EApp (EVar "$core.display") (EVar "sub"))) (ELit (LString "' (expected: list, run, verify, explain, reach, ci, balance, budget)"))))))
(DData Public "GateResult" () ((variant "GateResult" (ConNamed (field "name" (TyCon "String")) (field "script" (TyCon "String")) (field "shell" (TyCon "String")) (field "exitCode" (TyCon "Int")) (field "timedOut" (TyCon "Bool")) (field "spawnError" (TyCon "String")) (field "seconds" (TyCon "Float")) (field "out" (TyCon "String")) (field "err" (TyCon "String")) (field "vacuous" (TyCon "Bool"))))) ())
(DData Private "RunEnv" () ((variant "RunEnv" (ConNamed (field "root" (TyCon "String")) (field "medaka" (TyCon "String")) (field "emitter" (TyCon "String")) (field "scratchRoot" (TyCon "String")) (field "timeoutOverride" (TyCon "Int"))))) ())
(DTypeSig false "scratchRootOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "scratchRootOf" (PWild) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "t") (ELit (LString ""))) (EBinOp "/=" (EApp (EVar "stripSlash") (EVar "t")) (ELit (LString "/tmp")))) (EVar "t") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (ELit (LString "/var/tmp/medaka-scratch")))))))
(DTypeSig false "stripSlash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripSlash" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "/")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "makeGateScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeGateScratch" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EVar "root")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "createDirIn") (EVar "root"))))))))
(DTypeSig false "cleanupScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "cleanupScratch" ((PVar "dir")) (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the gate's scratch tree after the run; a leftover temp tree is harmless"))) (EApp (EApp (EVar "runCommand") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (EVar "dir")))))
(DTypeSig false "hasSourceExt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasSourceExt" ((PVar "p")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".c"))) (EVar "p"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".h"))) (EVar "p"))))
(DTypeSig false "newestMtimeIn" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Float")))))
(DFunDef false "newestMtimeIn" ((PVar "path") (PVar "acc")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "acc")) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild (PVar "mt"))) () (EIf (EVar "isDir") (EMatch (EApp (EVar "listDir") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "acc")) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EVar "newestMtimeEntries") (EVar "path")) (EVar "names")) (EVar "acc")))) (EIf (EBinOp "&&" (EApp (EVar "hasSourceExt") (EVar "path")) (EBinOp ">" (EVar "mt") (EVar "acc"))) (EVar "mt") (EVar "acc"))))))
(DTypeSig false "newestMtimeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Float"))))))
(DFunDef false "newestMtimeEntries" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "newestMtimeEntries" ((PVar "dir") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "newestMtimeEntries") (EVar "dir")) (EVar "rest")) (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (EVar "acc"))))
(DTypeSig false "newestSourceMtime" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "newestSourceMtime" ((PVar "root")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/compiler")))) (ELit (LFloat 0.0)))) (DoLet false false (PVar "b") (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/stdlib")))) (EVar "a"))) (DoExpr (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/runtime")))) (EVar "b")))))
(DTypeSig false "selectedOracles" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "selectedOracles" ((PList)) (EListLit))
(DFunDef false "selectedOracles" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EFieldAccess (EVar "g") "oracles") (EApp (EVar "selectedOracles") (EVar "gs"))))
(DTypeSig false "binTokenPrefix" (TyCon "String"))
(DFunDef false "binTokenPrefix" () (ELit (LString "test/bin/")))
(DTypeSig false "stripBinPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripBinPrefix" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (EVar "binTokenPrefix")) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "binTokenPrefix"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "s")))
(DTypeSig false "scrapedOraclesIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scrapedOraclesIn" ((PVar "scriptPath")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "grep"))) (EListLit (ELit (LString "-ohE")) (ELit (LString "test/bin/[a-z_0-9]+")) (EVar "scriptPath"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EApp (EVar "map") (EVar "stripBinPrefix")) (EApp (EApp (EVar "filterList") (EVar "nonBlankLine")) (EApp (EVar "splitNl") (EVar "out")))))))
(DTypeSig false "nonBlankLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nonBlankLine" ((PVar "s")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "s")) (ELit (LString ""))))
(DTypeSig false "scrapedOracles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "scrapedOracles" (PWild (PList)) (EListLit))
(DFunDef false "scrapedOracles" ((PVar "root") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EVar "scrapedOraclesIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (EApp (EApp (EVar "scrapedOracles") (EVar "root")) (EVar "gs"))))
(DTypeSig false "balGateOracles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "balGateOracles" ((PVar "root") (PVar "regSrc")) (EMatch (EApp (EVar "parseRegistry") (EVar "regSrc")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "gates")) () (EApp (EApp (EVar "balScrapeEach") (EVar "root")) (EVar "gates")))))
(DTypeSig false "balScrapeEach" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "balScrapeEach" (PWild (PList)) (EListLit))
(DFunDef false "balScrapeEach" ((PVar "root") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EVar "balScrapeEach") (EVar "root")) (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EFieldAccess (EVar "g") "name") (EApp (EVar "sortUniqS") (EApp (EVar "scrapedOraclesIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))))) (EApp (EApp (EVar "balScrapeEach") (EVar "root")) (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "staleOf" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "staleOf" (PWild PWild (PList)) (EListLit))
(DFunDef false "staleOf" ((PVar "root") (PVar "newest") (PCons (PVar "o") (PVar "os"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "staleOf") (EVar "root")) (EVar "newest")) (EVar "os"))) (DoExpr (EMatch (EApp (EVar "statFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/test/bin/"))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (EVar "rest")) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "mt"))) () (EIf (EBinOp "<" (EVar "mt") (EVar "newest")) (EBinOp "::" (EVar "o") (EVar "rest")) (EVar "rest")))))))
(DTypeSig false "indentedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "indentedNames" ((PList)) (EListLit))
(DFunDef false "indentedNames" ((PCons (PVar "o") (PVar "os"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))) (EApp (EVar "indentedNames") (EVar "os"))))
(DTypeSig false "staleBannerLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "staleBannerLines" ((PVar "mc") (PVar "stale")) (EBlock (DoLet false false (PVar "served") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "contains") (EVar "o")) (EVar "mc")))) (EVar "stale"))) (DoLet false false (PVar "multi") (EIf (EApp (EVar "isEmptyStrs") (EVar "served")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    FORCE=1 sh test/build_oracles.sh --build-multicall   # ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "served"))))) (ELit (LString " multicall-served name(s)")))))) (DoExpr (EBinOp "++" (EVar "multi") (EApp (EVar "staleSingleLines") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "o")) (EVar "mc"))))) (EVar "stale")))))))
(DTypeSig false "staleSingleLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "staleSingleLines" ((PList)) (EListLit))
(DFunDef false "staleSingleLines" ((PCons (PVar "o") (PVar "os"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "    FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))) (EApp (EVar "staleSingleLines") (EVar "os"))))
(DTypeSig false "staleBanner" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "staleBanner" ((PVar "mc") (PVar "stale")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "════════════════════════════════════════════════════════════════════")) (EBinOp "++" (EBinOp "++" (ELit (LString "STALE ORACLES (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "stale"))))) (ELit (LString ") — REFUSING TO RUN."))) (ELit (LString "")) (EApp (EVar "joinNl") (EApp (EVar "indentedNames") (EVar "stale"))) (ELit (LString "")) (ELit (LString "These probe binaries are OLDER than compiler/ stdlib/ runtime/ source.")) (ELit (LString "A gate reading one is testing a compiler that no longer exists — and it")) (ELit (LString "reports an ordinary-looking FAIL that is INDISTINGUISHABLE from a real")) (ELit (LString "regression.")) (ELit (LString "")) (ELit (LString "Rebuild ONLY what is stale:"))) (EApp (EApp (EVar "staleBannerLines") (EVar "mc")) (EVar "stale"))) (EListLit (ELit (LString "")) (ELit (LString "(Override with NO_STALE_CHECK=1, --no-stale-check, or CI=1 only if you")) (ELit (LString " know exactly why.  This check is skipped in CI on purpose — see the")) (ELit (LString " comment above staleOf.)")) (ELit (LString "════════════════════════════════════════════════════════════════════")) (ELit (LString ""))))))
(DTypeSig false "envSet" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "envSet" ((PVar "name")) (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "name")) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig false "staleRefusal" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "staleRefusal" ((PCon "True") PWild PWild) (EVar "None"))
(DFunDef false "staleRefusal" ((PCon "False") (PVar "root") (PVar "gs")) (EIf (EBinOp "||" (EApp (EVar "envSet") (ELit (LString "CI"))) (EApp (EVar "envSet") (ELit (LString "NO_STALE_CHECK")))) (EVar "None") (EBlock (DoLet false false (PVar "names") (EApp (EVar "sortUniqS") (EBinOp "++" (EApp (EVar "selectedOracles") (EVar "gs")) (EApp (EApp (EVar "scrapedOracles") (EVar "root")) (EVar "gs"))))) (DoLet false false (PVar "newest") (EApp (EVar "newestSourceMtime") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "staleOf") (EVar "root")) (EVar "newest")) (EVar "names")) (arm (PList) () (EVar "None")) (arm (PVar "stale") () (EApp (EVar "Some") (EApp (EApp (EVar "staleBanner") (EApp (EVar "multicallOracles") (EVar "root"))) (EVar "stale")))))))))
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
(DFunDef false "runPrepare" (PWild PWild PWild PWild (PVar "g") PWild) (EIf (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "prepare")) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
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
(DFunDef false "afterNewlines" ((PVar "cs") (PVar "i") (PVar "len") (PVar "want")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "len") (EIf (EBinOp "<=" (EVar "want") (ELit (LInt 0))) (EVar "i") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))) (EApp (EApp (EApp (EApp (EVar "afterNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "len")) (EBinOp "-" (EVar "want") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "afterNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "len")) (EVar "want")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "tailLines" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "tailLines" ((PVar "n") (PVar "s")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "listLen") (EApp (EVar "splitNl") (EVar "s")))) (DoExpr (EIf (EBinOp "<=" (EVar "k") (EVar "n")) (EVar "s") (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EApp (EApp (EVar "afterNewlines") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "cs"))) (EBinOp "-" (EVar "k") (EVar "n")))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))))))))
(DTypeSig false "failureDetail" (TyFun (TyCon "GateResult") (TyCon "String")))
(DFunDef false "failureDetail" ((PVar "r")) (EBlock (DoLet false false (PVar "hdr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n───── ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString " — "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "shell"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "script"))) (ELit (LString " (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "exitCode")))) (ELit (LString ") ─────\n")))) (DoLet false false (PVar "o") (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EFieldAccess (EVar "r") "out")) (ELit (LString ""))) (ELit (LString "  (stdout: empty)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ── stdout ──\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailLines") (ELit (LInt 200))) (EFieldAccess (EVar "r") "out")))) (ELit (LString "\n"))))) (DoLet false false (PVar "e") (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EFieldAccess (EVar "r") "err")) (ELit (LString ""))) (ELit (LString "  (stderr: empty)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ── stderr ──\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailLines") (ELit (LInt 200))) (EFieldAccess (EVar "r") "err")))) (ELit (LString "\n"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "hdr"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))
(DTypeSig false "failureDetails" (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "String")))
(DFunDef false "failureDetails" ((PList)) (ELit (LString "")))
(DFunDef false "failureDetails" ((PCons (PVar "r") (PVar "rs"))) (EIf (EApp (EVar "gateOk") (EVar "r")) (EApp (EVar "failureDetails") (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EVar "failureDetail") (EVar "r")) (EApp (EVar "failureDetails") (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "countOk" (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "Int")))
(DFunDef false "countOk" ((PList)) (ELit (LInt 0)))
(DFunDef false "countOk" ((PCons (PVar "r") (PVar "rs"))) (EBinOp "+" (EIf (EApp (EVar "gateOk") (EVar "r")) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EVar "countOk") (EVar "rs"))))
(DTypeSig false "failingNames" (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failingNames" ((PList)) (EListLit))
(DFunDef false "failingNames" ((PCons (PVar "r") (PVar "rs"))) (EIf (EApp (EVar "gateOk") (EVar "r")) (EApp (EVar "failingNames") (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "::" (EFieldAccess (EVar "r") "name") (EApp (EVar "failingNames") (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "resultJson" (TyFun (TyCon "GateResult") (TyCon "Json")))
(DFunDef false "resultJson" ((PVar "r")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "name"))) (ETuple (ELit (LString "script")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "script"))) (ETuple (ELit (LString "shell")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "shell"))) (ETuple (ELit (LString "exit")) (EApp (EVar "JInt") (EFieldAccess (EVar "r") "exitCode"))) (ETuple (ELit (LString "timedOut")) (EApp (EVar "JBool") (EFieldAccess (EVar "r") "timedOut"))) (ETuple (ELit (LString "ms")) (EApp (EVar "JInt") (EApp (EVar "msOf") (EVar "r")))) (ETuple (ELit (LString "seconds")) (EApp (EVar "JFloat") (EFieldAccess (EVar "r") "seconds"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "gateOk") (EVar "r")))) (ETuple (ELit (LString "vacuous")) (EApp (EVar "JBool") (EFieldAccess (EVar "r") "vacuous"))) (ETuple (ELit (LString "spawnError")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "spawnError"))) (ETuple (ELit (LString "stdout")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "out"))) (ETuple (ELit (LString "stderr")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "err"))))))
(DTypeSig true "runReportJson" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "String"))))
(DFunDef false "runReportJson" ((PVar "jobs") (PVar "rs")) (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jobs")) (EApp (EVar "JInt") (EVar "jobs"))) (ETuple (ELit (LString "parallel")) (EApp (EVar "JBool") (EVar "False"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JInt") (EApp (EVar "countOk") (EVar "rs")))) (ETuple (ELit (LString "failing")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EVar "listLen") (EVar "rs")) (EApp (EVar "countOk") (EVar "rs"))))) (ETuple (ELit (LString "gates")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "resultJson")) (EVar "rs"))))))))
(DTypeSig false "dryLine" (TyFun (TyCon "RunEnv") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "dryLine" ((PVar "env") (PVar "g")) (EBlock (DoLet false false (PVar "script") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (DoLet false false (PTuple (PVar "sh") (PVar "_cmd")) (EIf (EApp (EVar "fileExists") (EVar "script")) (EApp (EApp (EApp (EVar "gateInvocation") (EVar "env")) (EVar "g")) (EVar "script")) (ETuple (ELit (LString "sh")) (EListLit)))) (DoLet false false (PVar "orc") (EIf (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "oracles")) (ELit (LString "-")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "g") "oracles")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "sh"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "script"))) (ELit (LString "\ttimeout="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "timeoutFor") (EFieldAccess (EVar "env") "timeoutOverride")) (EFieldAccess (EVar "g") "cost"))))) (ELit (LString "s\toracles="))) (EApp (EVar "$core.display") (EVar "orc"))) (ELit (LString "\n"))))))
(DTypeSig false "dryLines" (TyFun (TyCon "RunEnv") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "dryLines" (PWild (PList)) (ELit (LString "")))
(DFunDef false "dryLines" ((PVar "env") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EVar "dryLine") (EVar "env")) (EVar "g")) (EApp (EApp (EVar "dryLines") (EVar "env")) (EVar "gs"))))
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
(DFunDef false "selectFor" ((PVar "path") (PVar "tokens") (PVar "sels") (PVar "src")) (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EApp (EVar "selectGates") (EVar "sels")) (EVar "gates")) (arm (PList) () (EIf (EApp (EVar "isEmptyStrs") (EVar "tokens")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " contains no gates")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: no gates match: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString "")))))) (arm (PVar "sel") () (EApp (EVar "Ok") (EVar "sel")))))))
(DTypeSig false "runEnvFor" (TyFun (TyCon "RunArgs") (TyEffect ("IO") None (TyCon "RunEnv"))))
(DFunDef false "runEnvFor" ((PVar "a")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoExpr (ERecordCreate "RunEnv" ((fa "root" (EVar "root")) (fa "medaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka"))))) (fa "emitter" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka_emitter"))))) (fa "scratchRoot" (EApp (EVar "scratchRootOf") (ELit LUnit))) (fa "timeoutOverride" (EFieldAccess (EVar "a") "timeoutSecs")))))))
(DTypeSig false "writeReport" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "writeReport" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "writeReport" ((PCon "Some" (PVar "p")) (PVar "body")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "p")) (EVar "body")) (arm (PCon "Err" (PVar "m")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: could not write --report ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "p")) (EVar "m")))) (ELit (LString ""))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EVar "True"))))
(DTypeSig false "summaryLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "String"))))
(DFunDef false "summaryLine" ((PVar "jobs") (PVar "rs")) (EBlock (DoLet false false (PVar "ok") (EApp (EVar "countOk") (EVar "rs"))) (DoLet false false (PVar "bad") (EBinOp "-" (EApp (EVar "listLen") (EVar "rs")) (EVar "ok"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n=== gate run: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ok")))) (ELit (LString " ok, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "bad")))) (ELit (LString " failing ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "rs"))))) (ELit (LString " gates, --jobs "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "jobs")))) (ELit (LString " requested, run SEQUENTIALLY) ===\n"))))))
(DTypeSig false "finishRun" (TyFun (TyCon "RunArgs") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "finishRun" ((PVar "a") (PVar "rs")) (EBlock (DoLet false false (PVar "wrote") (EApp (EApp (EVar "writeReport") (EFieldAccess (EVar "a") "report")) (EBinOp "++" (EApp (EApp (EVar "runReportJson") (EFieldAccess (EVar "a") "jobs")) (EVar "rs")) (ELit (LString "\n"))))) (DoLet false false PWild (EIf (EFieldAccess (EVar "a") "json") (EApp (EVar "putStr") (EBinOp "++" (EApp (EApp (EVar "runReportJson") (EFieldAccess (EVar "a") "jobs")) (EVar "rs")) (ELit (LString "\n")))) (ELit LUnit))) (DoLet false false PWild (EIf (EFieldAccess (EVar "a") "json") (ELit LUnit) (EApp (EVar "putStr") (EApp (EVar "failureDetails") (EVar "rs"))))) (DoLet false false PWild (EIf (EFieldAccess (EVar "a") "json") (ELit LUnit) (EApp (EVar "putStr") (EApp (EApp (EVar "summaryLine") (EFieldAccess (EVar "a") "jobs")) (EVar "rs"))))) (DoLet false false (PVar "bad") (EApp (EVar "failingNames") (EVar "rs"))) (DoLet false false PWild (EIf (EBinOp "||" (EFieldAccess (EVar "a") "json") (EApp (EVar "isEmptyStrs") (EVar "bad"))) (ELit LUnit) (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (ELit (LString "FAILING: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "bad")))) (ELit (LString "\n")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmptyStrs") (EVar "bad")) (EVar "wrote")) (EApp (EVar "exit") (ELit (LInt 0))) (EApp (EVar "exit") (ELit (LInt 1)))))))
(DTypeSig false "runSelected" (TyFun (TyCon "RunArgs") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runSelected" ((PVar "a") (PVar "gs")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "runEnvFor") (EVar "a"))) (DoExpr (EIf (EFieldAccess (EVar "a") "dryRun") (EApp (EVar "putStr") (EApp (EApp (EVar "dryLines") (EVar "env")) (EVar "gs"))) (EMatch (EApp (EApp (EApp (EVar "staleRefusal") (EFieldAccess (EVar "a") "noStaleCheck")) (EFieldAccess (EVar "env") "root")) (EVar "gs")) (arm (PCon "Some" (PVar "banner")) () (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "banner"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1)))))) (arm (PCon "None") () (EApp (EApp (EVar "finishRun") (EVar "a")) (EApp (EApp (EApp (EVar "runGatesLoop") (EVar "env")) (EVar "gs")) (EListLit)))))))))
(DTypeSig false "runRunCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runRunCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "parseRunArgs") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EApp (EApp (EVar "parseSelectors") (EFieldAccess (EVar "a") "selectors")) (EListLit)) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "sels")) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "run"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EApp (EApp (EVar "selectFor") (EVar "path")) (EFieldAccess (EVar "a") "selectors")) (EVar "sels")) (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "gs")) () (EApp (EApp (EVar "runSelected") (EVar "a")) (EVar "gs")))))))))))))
(DTypeSig false "nonBlank" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nonBlank" ((PVar "s")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "s")) (ELit (LString ""))))
(DTypeSig false "gitLsFilesSh" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "gitLsFilesSh" ((PVar "root") (PVar "args") (PVar "pattern")) (EApp (EApp (EVar "gitLsFiles") (EVar "root")) (EBinOp "++" (EVar "args") (EListLit (EVar "pattern")))))
(DTypeSig false "gitLsFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitLsFiles" ((PVar "root") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "git"))) (EBinOp "++" (EListLit (ELit (LString "-C")) (EVar "root") (ELit (LString "ls-files"))) (EVar "args"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git ls-files failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out")))))))
(DTypeSig false "candidatesFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "candidatesFor" ((PVar "root") (PVar "pattern")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "gitLsFilesSh") (EVar "root")) (EListLit)) (EVar "pattern"))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "tracked") (EVar "$sec$s")))) (EApp (EApp (EApp (EVar "gitLsFilesSh") (EVar "root")) (EListLit (ELit (LString "-o")) (ELit (LString "--exclude-standard")))) (EVar "pattern"))))))
(DTypeSig false "directlyUnderTest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "directlyUnderTest" ((PVar "p")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p"))) (ELit (LInt 2))))
(DTypeSig false "gateCandidates" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "gateCandidates" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "candidatesFor") (EVar "root")) (ELit (LString "*.sh")))) (ELam ((PVar "shScripts")) (EApp (EApp (EVar "map") (ELam ((PVar "nativeTests")) (EApp (EVar "sortUniqS") (EBinOp "++" (EVar "shScripts") (EApp (EApp (EVar "filterList") (EVar "directlyUnderTest")) (EVar "nativeTests")))))) (EApp (EApp (EVar "candidatesFor") (EVar "root")) (ELit (LString "test/*_test.mdk")))))))
(DTypeSig false "liveLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveLine" ((PVar "l")) (EBinOp "&&" (EApp (EVar "nonBlank") (EVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EApp (EVar "trimAscii") (EVar "l"))))))
(DTypeSig false "firstToken" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstToken" ((PVar "l")) (EApp (EVar "firstNonBlankTok") (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "l"))))
(DTypeSig false "firstNonBlankTok" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstNonBlankTok" ((PList)) (ELit (LString "")))
(DFunDef false "firstNonBlankTok" ((PCons (PVar "x") (PVar "xs"))) (EIf (EApp (EVar "nonBlank") (EVar "x")) (EVar "x") (EApp (EVar "firstNonBlankTok") (EVar "xs"))))
(DTypeSig false "toolNames" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "toolNames" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test/CI-COVERAGE-TOOLS.txt")))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EApp (EVar "map") (EVar "firstToken")) (EApp (EApp (EVar "filterList") (EVar "liveLine")) (EApp (EVar "splitNl") (EVar "src"))))))))
(DTypeSig false "stripSh" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripSh" ((PVar "p")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".sh"))) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "p")) (ELit (LInt 3)))) (EVar "p")) (EVar "p")))
(DTypeSig false "allRuns" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allRuns" ((PList)) (EListLit))
(DFunDef false "allRuns" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "::" (EFieldAccess (EVar "g") "run") (EApp (EVar "allRuns") (EVar "gs"))))
(DTypeSig false "unenrolledViolations" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unenrolledViolations" ((PVar "tools") (PVar "runs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "c") (PVar "cs"))) (EIf (EApp (EApp (EVar "contains") (EApp (EVar "stripSh") (EVar "c"))) (EVar "tools")) (EApp (EVar "go") (EVar "cs")) (EIf (EApp (EApp (EVar "contains") (EVar "c")) (EVar "runs")) (EApp (EVar "go") (EVar "cs")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "unenrolled: ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "  (not a `run` in test/gates.toml, not listed in test/CI-COVERAGE-TOOLS.txt)"))) (EApp (EVar "go") (EVar "cs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "runTargetViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "runTargetViolations" (PWild (PList)) (EListLit))
(DFunDef false "runTargetViolations" ((PVar "root") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "runTargetViolations") (EVar "root")) (EVar "gs"))) (DoExpr (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (EVar "rest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": run target does not exist: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ""))) (EVar "rest"))))))
(DTypeSig false "knownOracles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "knownOracles" ((PVar "root")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/test/build_oracles.sh"))) (ELit (LString "--list")))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out"))))))
(DTypeSig false "multicallOracles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "multicallOracles" ((PVar "root")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/test/build_oracles.sh"))) (ELit (LString "--multicall-names")))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out"))))))
(DTypeSig false "foreignOracles" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "foreignOracles" () (EListLit (ELit (LString "wasm_emit_typed_main")) (ELit (LString "wasm_emit_modules_main"))))
(DTypeSig false "oracleNamesMissing" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "oracleNamesMissing" ((PVar "known") (PVar "gname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "o") (PVar "os"))) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "o")) (EVar "known")) (EApp (EApp (EVar "contains") (EVar "o")) (EVar "foreignOracles"))) (EApp (EVar "go") (EVar "os")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": oracle not known to `test/build_oracles.sh --list` (nor the wasm-foreign set): "))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))) (EApp (EVar "go") (EVar "os"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "oracleTargetViolations" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "oracleTargetViolations" (PWild (PList)) (EListLit))
(DFunDef false "oracleTargetViolations" ((PVar "known") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EApp (EVar "oracleNamesMissing") (EVar "known")) (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "g") "oracles")) (EApp (EApp (EVar "oracleTargetViolations") (EVar "known")) (EVar "gs"))))
(DTypeSig false "anyNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "Bool"))))
(DFunDef false "anyNamed" (PWild (PList)) (EVar "False"))
(DFunDef false "anyNamed" ((PVar "n") (PCons (PVar "g") (PVar "gs"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")) (EApp (EApp (EVar "anyNamed") (EVar "n")) (EVar "gs"))))
(DTypeSig false "reachabilityFor" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachabilityFor" ((PVar "all") (PVar "g")) (EMatch (EApp (EVar "parseSelector") (EFieldAccess (EVar "g") "name")) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": its own name is not a valid bare selector ("))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ") — reachable only via an explicit `name:"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "`, not the bare CLI form"))))) (arm (PCon "Ok" (PVar "sel")) () (EIf (EApp (EApp (EVar "anyNamed") (EFieldAccess (EVar "g") "name")) (EApp (EApp (EVar "selectGates") (EListLit (EVar "sel"))) (EVar "all"))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `name:"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "` does not select this entry (registry/selector bug)"))))))))
(DTypeSig false "reachabilityViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachabilityViolations" (PWild (PList)) (EListLit))
(DFunDef false "reachabilityViolations" ((PVar "all") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EVar "reachabilityFor") (EVar "all")) (EVar "g")) (EApp (EApp (EVar "reachabilityViolations") (EVar "all")) (EVar "gs"))))
(DTypeSig false "dirExists" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "dirExists" ((PVar "p")) (EMatch (EApp (EVar "listDir") (EVar "p")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EVar "True"))))
(DTypeSig false "corpusDirsMissing" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "corpusDirsMissing" ((PVar "root") (PVar "gname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "c") (PVar "cs"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "cs"))) (DoExpr (EIf (EApp (EVar "dirExists") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "c"))) (EVar "rest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": corpus directory does not exist: "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ""))) (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "corpusTargetViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "corpusTargetViolations" (PWild (PList)) (EListLit))
(DFunDef false "corpusTargetViolations" ((PVar "root") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EApp (EVar "corpusDirsMissing") (EVar "root")) (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "g") "corpus")) (EApp (EApp (EVar "corpusTargetViolations") (EVar "root")) (EVar "gs"))))
(DTypeSig false "gateNames" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gateNames" ((PList)) (EListLit))
(DFunDef false "gateNames" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "::" (EFieldAccess (EVar "g") "name") (EApp (EVar "gateNames") (EVar "gs"))))
(DTypeSig false "countName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "Int"))))
(DFunDef false "countName" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "countName" ((PVar "n") (PCons (PVar "g") (PVar "gs"))) (EBinOp "+" (EIf (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EApp (EVar "countName") (EVar "n")) (EVar "gs"))))
(DTypeSig false "dupNameFrom" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dupNameFrom" (PWild (PList)) (EListLit))
(DFunDef false "dupNameFrom" ((PVar "gates") (PCons (PVar "n") (PVar "ns"))) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "countName") (EVar "n")) (EVar "gates"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "dupNameFrom") (EVar "gates")) (EVar "ns"))) (DoExpr (EIf (EBinOp ">" (EVar "k") (ELit (LInt 1))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString " entries share this name — a gate's shard row must not be ambiguous"))) (EVar "rest")) (EVar "rest")))))
(DTypeSig false "duplicateNameViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "duplicateNameViolations" ((PVar "gates")) (EApp (EApp (EVar "dupNameFrom") (EVar "gates")) (EApp (EVar "sortUniqS") (EApp (EVar "gateNames") (EVar "gates")))))
(DTypeSig false "namesWithKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "namesWithKey" (PWild (PList)) (EListLit))
(DFunDef false "namesWithKey" ((PVar "k") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")) (EVar "k")) (EBinOp "::" (EFieldAccess (EVar "g") "name") (EApp (EApp (EVar "namesWithKey") (EVar "k")) (EVar "gs"))) (EApp (EApp (EVar "namesWithKey") (EVar "k")) (EVar "gs"))))
(DTypeSig false "findGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "Option") (TyCon "Gate")))))
(DFunDef false "findGate" (PWild (PList)) (EVar "None"))
(DFunDef false "findGate" ((PVar "n") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")) (EApp (EVar "Some") (EVar "g")) (EApp (EApp (EVar "findGate") (EVar "n")) (EVar "gs"))))
(DTypeSig false "declaresLiveShare" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyCon "Bool"))))
(DFunDef false "declaresLiveShare" ((PVar "gates") (PVar "g")) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "sharesBaselineWith") (ELit (LString ""))) (EVar "False") (EIf (EBinOp "==" (EFieldAccess (EVar "g") "sharesBaselineWith") (EFieldAccess (EVar "g") "name")) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "findGate") (EFieldAccess (EVar "g") "sharesBaselineWith")) (EVar "gates")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "o")) () (EBinOp "==" (EApp (EVar "baselineKey") (EFieldAccess (EVar "o") "run")) (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "countUndeclared" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "countUndeclared" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "countUndeclared" ((PVar "gates") (PCons (PVar "n") (PVar "ns"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "countUndeclared") (EVar "gates")) (EVar "ns"))) (DoExpr (EMatch (EApp (EApp (EVar "findGate") (EVar "n")) (EVar "gates")) (arm (PCon "Some" (PVar "g")) () (EIf (EApp (EApp (EVar "declaresLiveShare") (EVar "gates")) (EVar "g")) (EVar "rest") (EBinOp "+" (EVar "rest") (ELit (LInt 1))))) (arm (PCon "None") () (EBinOp "+" (EVar "rest") (ELit (LInt 1))))))))
(DTypeSig false "dupKeyFrom" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dupKeyFrom" (PWild (PList)) (EListLit))
(DFunDef false "dupKeyFrom" ((PVar "gates") (PCons (PVar "k") (PVar "ks"))) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "namesWithKey") (EVar "k")) (EVar "gates"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "dupKeyFrom") (EVar "gates")) (EVar "ks"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "countUndeclared") (EVar "gates")) (EVar "owners"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "listLen") (EVar "owners")) (ELit (LInt 2))) (EBinOp "==" (EVar "open") (ELit (LInt 1)))) (EVar "rest") (EIf (EBinOp "==" (EVar "open") (ELit (LInt 0))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ": entries "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "owners")))) (ELit (LString " all declare shares_baseline_with, so the group has no anchor row — exactly one entry must stay unhatched"))) (EVar "rest")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ": entries "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "owners")))) (ELit (LString " derive the same baselineKey — their cost histories would be spliced together; declare a deliberate migration with shares_baseline_with"))) (EVar "rest")))))))
(DTypeSig false "staleShareViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "staleShareViolations" ((PList)) (EListLit))
(DFunDef false "staleShareViolations" ((PVar "all")) (EApp (EApp (EVar "staleShareFrom") (EVar "all")) (EVar "all")))
(DTypeSig false "staleShareFrom" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "staleShareFrom" (PWild (PList)) (EListLit))
(DFunDef false "staleShareFrom" ((PVar "all") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "staleShareFrom") (EVar "all")) (EVar "gs"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "g") "sharesBaselineWith") (ELit (LString ""))) (EApp (EApp (EVar "declaresLiveShare") (EVar "all")) (EVar "g"))) (EVar "rest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": stale shares_baseline_with '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "sharesBaselineWith"))) (ELit (LString "' — it must name another entry deriving the same baselineKey; remove it once the old entry is gone"))) (EVar "rest"))))))
(DTypeSig false "duplicateBaselineKeyViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "duplicateBaselineKeyViolations" ((PVar "gates")) (EBinOp "++" (EApp (EApp (EVar "dupKeyFrom") (EVar "gates")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")))) (EVar "gates")))) (EApp (EVar "staleShareViolations") (EVar "gates"))))
(DTypeSig false "nameCharOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nameCharOk" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "a"))) (EBinOp "<=" (EVar "c") (ELit (LString "z")))) (EVar "True") (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "A"))) (EBinOp "<=" (EVar "c") (ELit (LString "Z")))) (EVar "True") (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "0"))) (EBinOp "<=" (EVar "c") (ELit (LString "9")))) (EVar "True") (EIf (EBinOp "==" (EVar "c") (ELit (LString "_"))) (EVar "True") (EIf (EBinOp "==" (EVar "c") (ELit (LString "."))) (EVar "True") (EIf (EBinOp "==" (EVar "c") (ELit (LString "/"))) (EVar "True") (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "nameLeadOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nameLeadOk" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "."))) (EVar "False") (EIf (EBinOp "==" (EVar "c") (ELit (LString "/"))) (EVar "False") (EIf (EVar "otherwise") (EApp (EVar "nameCharOk") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "nameCharsOk" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "nameCharsOk" ((PVar "cs") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "True") (EIf (EApp (EVar "nameCharOk") (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "firstBadChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "firstBadChar" ((PVar "cs") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit (LString "(none)")) (EIf (EApp (EVar "not") (EApp (EVar "nameCharOk") (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))))) (ELit (LString "' at position "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString ""))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "unsafeName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unsafeName" ((PVar "kind") (PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(empty): a ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name is empty — it cannot be selected, quoted or generated")))) (EIf (EApp (EVar "not") (EApp (EVar "nameLeadOk") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "n")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name must start with a letter, a digit or '_'")))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "nameCharsOk") (EApp (EVar "stringToChars") (EVar "n"))) (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "n")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name contains "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "firstBadChar") (EApp (EVar "stringToChars") (EVar "n"))) (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "n"))))) (ELit (LString " — allowed characters are letters, digits, '_', '.' and '/' (a name is emitted into ci.yml and re-read as an unquoted shell word)")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "unsafeGateNames" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unsafeGateNames" ((PList)) (EListLit))
(DFunDef false "unsafeGateNames" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EVar "unsafeName") (ELit (LString "gate"))) (EFieldAccess (EVar "g") "name")) (EApp (EVar "unsafeGateNames") (EVar "gs"))))
(DTypeSig false "unsafeShardNames" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unsafeShardNames" ((PList)) (EListLit))
(DFunDef false "unsafeShardNames" ((PCons (PVar "s") (PVar "ss"))) (EBinOp "++" (EApp (EApp (EVar "unsafeName") (ELit (LString "shard row"))) (EFieldAccess (EVar "s") "name")) (EApp (EVar "unsafeShardNames") (EVar "ss"))))
(DTypeSig false "unsafeNameViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unsafeNameViolations" ((PVar "gates") (PVar "shs")) (EBinOp "++" (EApp (EVar "unsafeGateNames") (EVar "gates")) (EApp (EVar "unsafeShardNames") (EVar "shs"))))
(DTypeSig false "costClassOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "costClassOk" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "cheap"))) (EBinOp "==" (EVar "c") (ELit (LString "medium")))) (EBinOp "==" (EVar "c") (ELit (LString "heavy")))))
(DTypeSig false "invalidCostViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidCostViolations" ((PList)) (EListLit))
(DFunDef false "invalidCostViolations" ((PCons (PVar "g") (PVar "gs"))) (EIf (EApp (EVar "costClassOk") (EFieldAccess (EVar "g") "cost")) (EApp (EVar "invalidCostViolations") (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": cost '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString "' is not one of cheap/medium/heavy"))) (EApp (EVar "invalidCostViolations") (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unselectableViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unselectableViolations" ((PVar "gates")) (EApp (EApp (EVar "map") (EVar "unselectableText")) (EApp (EApp (EVar "filterList") (EVar "neverSelected")) (EVar "gates"))))
(DTypeSig false "neverSelected" (TyFun (TyCon "Gate") (TyCon "Bool")))
(DFunDef false "neverSelected" ((PVar "g")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "anyEqStr") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "sources"))) (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "corpus"))))
(DTypeSig false "unselectableText" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "unselectableText" ((PVar "g")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `sources` and `corpus` are both empty, so no changed path selects this merge-tier gate — name what it reads"))))
(DTypeSig false "tierNameOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "tierNameOk" ((PVar "t")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString "merge"))) (EBinOp "==" (EVar "t") (ELit (LString "nightly")))) (EBinOp "==" (EVar "t") (ELit (LString "ondemand")))))
(DTypeSig false "hasModeSep" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasModeSep" ((PVar "tok")) (EBinOp ">" (EApp (EVar "stringLength") (EVar "tok")) (EApp (EVar "stringLength") (EApp (EVar "tierPartOf") (EVar "tok")))))
(DTypeSig false "tierTokenErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tierTokenErrors" ((PVar "gname") (PVar "tok")) (EIf (EApp (EVar "not") (EApp (EVar "tierNameOk") (EApp (EVar "tierPartOf") (EVar "tok")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": run token '"))) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "' — tier '"))) (EApp (EVar "$core.display") (EApp (EVar "tierPartOf") (EVar "tok")))) (ELit (LString "' is not one of merge/nightly/ondemand")))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "tierPartOf") (EVar "tok")) (ELit (LString "ondemand"))) (EApp (EVar "hasModeSep") (EVar "tok"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": run token '"))) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "' — 'ondemand' cannot carry a mode; nothing invokes the gate, so there is no invocation for a mode to differ from")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "tierTokensErrors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tierTokensErrors" (PWild (PList)) (EListLit))
(DFunDef false "tierTokensErrors" ((PVar "gname") (PCons (PVar "t") (PVar "ts"))) (EBinOp "++" (EApp (EApp (EVar "tierTokenErrors") (EVar "gname")) (EVar "t")) (EApp (EApp (EVar "tierTokensErrors") (EVar "gname")) (EVar "ts"))))
(DTypeSig false "hasOndemand" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "hasOndemand" ((PList)) (EVar "False"))
(DFunDef false "hasOndemand" ((PCons (PVar "t") (PVar "ts"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "tierPartOf") (EVar "t")) (ELit (LString "ondemand"))) (EApp (EVar "hasOndemand") (EVar "ts"))))
(DTypeSig false "invalidTiersViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidTiersViolations" ((PList)) (EListLit))
(DFunDef false "invalidTiersViolations" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EVar "gateTiersErrors") (EVar "g")) (EApp (EVar "invalidTiersViolations") (EVar "gs"))))
(DTypeSig false "gateTiersErrors" (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gateTiersErrors" ((PVar "g")) (EIf (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "tiers")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers is empty — every gate has at least one run; a gate nothing invokes is tiers = [\"ondemand\"]")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "g") "tiers"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EFieldAccess (EVar "g") "tiers")))) (ELit (LString " is not sorted and unique")))) (EIf (EBinOp "&&" (EApp (EVar "hasOndemand") (EFieldAccess (EVar "g") "tiers")) (EBinOp ">" (EApp (EVar "listLen") (EFieldAccess (EVar "g") "tiers")) (ELit (LInt 1)))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EFieldAccess (EVar "g") "tiers")))) (ELit (LString " mixes 'ondemand' with a real run — 'ondemand' means nothing invokes this gate, so it appears alone or not at all")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "tierTokensErrors") (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "g") "tiers")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "migrationClassOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "migrationClassOk" ((PVar "m")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "m") (ELit (LString "native-wrap"))) (EBinOp "==" (EVar "m") (ELit (LString "native-rewrite")))) (EBinOp "==" (EVar "m") (ELit (LString "shell:trust-anchor")))) (EBinOp "==" (EVar "m") (ELit (LString "shell:instrumentation")))) (EBinOp "==" (EVar "m") (ELit (LString "shell:external-harness")))) (EBinOp "==" (EVar "m") (ELit (LString "blocked:interactive-handle")))) (EBinOp "==" (EVar "m") (ELit (LString "blocked:concurrent-spawn")))) (EBinOp "==" (EVar "m") (ELit (LString "blocked:detached-process")))) (EBinOp "==" (EVar "m") (ELit (LString "split-first")))) (EBinOp "==" (EVar "m") (ELit (LString "inverted-polarity")))) (EBinOp "==" (EVar "m") (ELit (LString "done")))))
(DTypeSig false "migrationClassNames" (TyCon "String"))
(DFunDef false "migrationClassNames" () (ELit (LString "native-wrap/native-rewrite/shell:trust-anchor/shell:instrumentation/shell:external-harness/blocked:interactive-handle/blocked:concurrent-spawn/blocked:detached-process/split-first/inverted-polarity/done")))
(DTypeSig false "invalidMigrationViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidMigrationViolations" ((PList)) (EListLit))
(DFunDef false "invalidMigrationViolations" ((PCons (PVar "g") (PVar "gs"))) (EIf (EApp (EVar "migrationClassOk") (EFieldAccess (EVar "g") "migration")) (EApp (EVar "invalidMigrationViolations") (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' is not one of "))) (EApp (EVar "$core.display") (EVar "migrationClassNames"))) (ELit (LString ""))) (EApp (EVar "invalidMigrationViolations") (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "invalidLinkViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidLinkViolations" ((PList)) (EListLit))
(DFunDef false "invalidLinkViolations" ((PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "g") "link") (ELit (LString "production"))) (EBinOp "==" (EFieldAccess (EVar "g") "link") (ELit (LString "differential")))) (EApp (EVar "invalidLinkViolations") (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": link '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "link"))) (ELit (LString "' is not one of production/differential"))) (EApp (EVar "invalidLinkViolations") (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "invalidPrepareViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidPrepareViolations" ((PList)) (EListLit))
(DFunDef false "invalidPrepareViolations" ((PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "unrun") (EIf (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EApp (EVar "not") (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "prepare")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `prepare` runs only for a native row (kind is `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "kind"))) (ELit (LString "`)")))) (EListLit))) (DoLet false false (PVar "noProgram") (EMatch (EFieldAccess (EVar "g") "prepare") (arm (PCons (PLit (LString "")) PWild) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": prepare has an empty first element (the program)"))))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "unrun") (EVar "noProgram")) (EApp (EVar "invalidPrepareViolations") (EVar "gs"))))))
(DData Private "HeaderPairing" () ((variant "HeaderPairing" (ConNamed (field "prefix" (TyCon "String")) (field "tag" (TyCon "String")) (field "claim" (TyCon "String")) (field "classes" (TyCon "String"))))) ())
(DTypeSig false "shellPairing" (TyCon "HeaderPairing"))
(DFunDef false "shellPairing" () (ERecordCreate "HeaderPairing" ((fa "prefix" (ELit (LString "shell:"))) (fa "tag" (ELit (LString "shell-because:"))) (fa "claim" (ELit (LString "stays-shell exemption"))) (fa "classes" (ELit (LString "reason classes"))))))
(DTypeSig false "blockedPairing" (TyCon "HeaderPairing"))
(DFunDef false "blockedPairing" () (ERecordCreate "HeaderPairing" ((fa "prefix" (ELit (LString "blocked:"))) (fa "tag" (ELit (LString "blocked-because:"))) (fa "claim" (ELit (LString "capability blocker"))) (fa "classes" (ELit (LString "capabilities"))))))
(DTypeSig false "classAfterPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "classAfterPrefix" ((PVar "prefix") (PVar "m")) (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "m")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "m"))) (EVar "m")) (ELit (LString ""))))
(DTypeSig false "stripHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripHash" ((PVar "s")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trimAscii") (EVar "s"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EVar "t")) (EApp (EVar "stripHash") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "t"))) (EVar "t"))) (EVar "t")))))
(DTypeSig false "becauseClassOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "becauseClassOf" ((PVar "tag") (PVar "line")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "stripHash") (EVar "line"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "tag")) (EVar "t")) (EApp (EVar "Some") (EApp (EVar "firstToken") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "tag"))) (EApp (EVar "stringLength") (EVar "t"))) (EVar "t"))))) (EVar "None")))))
(DTypeSig false "becauseClasses" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "becauseClasses" (PWild (PList)) (EListLit))
(DFunDef false "becauseClasses" ((PVar "tag") (PCons (PVar "l") (PVar "ls"))) (EMatch (EApp (EApp (EVar "becauseClassOf") (EVar "tag")) (EVar "l")) (arm (PCon "Some" (PVar "c")) () (EBinOp "::" (EVar "c") (EApp (EApp (EVar "becauseClasses") (EVar "tag")) (EVar "ls")))) (arm (PCon "None") () (EApp (EApp (EVar "becauseClasses") (EVar "tag")) (EVar "ls")))))
(DTypeSig false "pairedHeaderErrors" (TyFun (TyCon "HeaderPairing") (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pairedHeaderErrors" ((PVar "p") (PVar "root") (PVar "g")) (EBlock (DoLet false false (PVar "want") (EApp (EApp (EVar "classAfterPrefix") (EFieldAccess (EVar "p") "prefix")) (EFieldAccess (EVar "g") "migration"))) (DoExpr (EIf (EBinOp "==" (EVar "want") (ELit (LString ""))) (EListLit) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but its run script cannot be read to confirm the reason: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EVar "becauseClasses") (EFieldAccess (EVar "p") "tag")) (EApp (EVar "splitNl") (EVar "src"))) (arm (PList) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString " carries no '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "tag"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "want"))) (ELit (LString "' header line — a "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "claim"))) (ELit (LString " the script itself never states"))))) (arm (PCons (PVar "c") PWild) () (EIf (EBinOp "==" (EVar "c") (EVar "want")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString " states '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "tag"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "' — registry and script name different "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "classes"))) (ELit (LString "")))))))))))))
(DTypeSig false "pairedHeaderViolations" (TyFun (TyCon "HeaderPairing") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pairedHeaderViolations" ((PVar "p") (PVar "root") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EApp (EVar "pairedHeaderErrors") (EVar "p")) (EVar "root")) (EVar "g")) (EApp (EVar "go") (EVar "gs")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "rawSpawnMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "rawSpawnMarkers" () (EListLit (ELit (LString "runVerb")) (ELit (LString "runCommandOk")) (ELit (LString "boundedVerb")) (ELit (LString "boundedVerbSeconds")) (ELit (LString "boundedInTree")) (ELit (LString "runMedaka")) (ELit (LString "checkRunBuild"))))
(DTypeSig false "gradeEvidenceMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gradeEvidenceMarkers" () (EListLit (ELit (LString "binaryRanClean")) (ELit (LString "verdictOf")) (ELit (LString "expectCheckAccept")) (ELit (LString "expectCheckReject")) (ELit (LString "expectVerbExitStartsWith")) (ELit (LString "expectSpawnFails")) (ELit (LString "expectSpawnOk")) (ELit (LString "processFailure")) (ELit (LString "Code /=")) (ELit (LString "Code ==")) (ELit (LString "code /=")) (ELit (LString "code ==")) (ELit (LString "Code}")) (ELit (LString "code}")) (ELit (LString "expectEqual 0 code")) (ELit (LString "expectEqual 1 code"))))
(DTypeSig false "anyMarker" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "anyMarker" ((PList) PWild) (EVar "False"))
(DFunDef false "anyMarker" ((PCons (PVar "m") (PVar "ms")) (PVar "src")) (EBinOp "||" (EApp (EApp (EVar "strContains") (EVar "m")) (EVar "src")) (EApp (EApp (EVar "anyMarker") (EVar "ms")) (EVar "src"))))
(DTypeSig false "hasOkIntTuple" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasOkIntTuple" ((PVar "text")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "okIntTupleAt") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))))
(DTypeSig false "okIntTupleAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "okIntTupleAt" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (ELit (LInt 4))) (EVar "n")) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "okOpenAt") (EVar "cs")) (EVar "i")) (EApp (EApp (EApp (EVar "okIntArmAt") (EVar "cs")) (EVar "n")) (EVar "i"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "okOpenAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "okOpenAt" ((PVar "cs") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "O"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "k")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar " ")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "cs")) (ELit (LChar "(")))))
(DTypeSig false "okIntArmAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "okIntArmAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EApp (EApp (EApp (EVar "intLiteralThenComma") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 4))))) (EApp (EApp (EApp (EVar "arrowAt") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 4)))) (ELit (LInt 0)))))))
(DTypeSig false "skipLayout" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipLayout" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar " "))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "arrowAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "arrowAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i")) (ELit (LChar "="))) (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar ">")))))
(DTypeSig false "closeParen" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "closeParen" ((PVar "cs") (PVar "n") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "depth")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "("))) (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar ")"))) (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "skipStrLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipStrLit" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\\"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "intLiteralThenComma" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "intLiteralThenComma" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EApp (EVar "afterIntLiteral") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "afterIntLiteral" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "afterIntLiteral" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar ",")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "gradesExitName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "gradesExitName" ((PVar "text")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "text"))) (DoExpr (EApp (EApp (EVar "anyList") (EApp (EVar "comparesName") (EVar "cs"))) (EApp (EVar "exitNames") (EVar "cs"))))))
(DTypeSig false "exitNames" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exitNames" ((PVar "cs")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "i") (PVar "seen")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "seen") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "seen")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "("))) (EMatch (EApp (EApp (EApp (EVar "exitNameAt") (EVar "cs")) (EVar "n")) (EVar "i")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "seen")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "seen")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "omEmpty")))))
(DTypeSig false "exitNameAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "exitNameAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoLet false false (PVar "name") (EApp (EVar "fromChars") (EApp (EApp (EApp (EVar "identPrefixGo") (EVar "cs")) (EVar "n")) (EVar "start")))) (DoLet false false (PVar "close") (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EVar "isLowerAscii") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "cs")))) (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "start") (EApp (EVar "stringLength") (EVar "name")))) (ELit (LChar ",")))) (EApp (EApp (EApp (EApp (EVar "bindsTuple") (EVar "cs")) (EVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 3))) (EApp (EApp (EVar "okOpenAt") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 3)))))) (EVar "close"))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))))
(DTypeSig false "bindsTuple" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "bindsTuple" ((PVar "cs") (PVar "n") (PVar "afterOk") (PVar "close")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "skipClosers") (EVar "cs")) (EVar "n")) (EVar "close"))) (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "<"))) (EBinOp "==" (EVar "next") (ELit (LChar "-")))) (EBinOp "&&" (EBinOp "&&" (EVar "afterOk") (EBinOp "==" (EVar "c") (ELit (LChar "=")))) (EBinOp "/=" (EVar "next") (ELit (LChar "="))))))))
(DTypeSig false "skipClosers" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipClosers" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\n")))) (EBinOp "==" (EVar "c") (ELit (LChar ")"))))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i"))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "comparesName" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "comparesName" ((PVar "cs") (PVar "name")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "width" (clause () (EApp (EVar "stringLength") (EVar "name")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (EVar "width")) (EVar "n")) (EVar "False") (EIf (EBinOp "&&" (EApp (EVar "wordAt") (EVar "i")) (EBinOp "||" (EApp (EVar "comparedAfter") (EBinOp "+" (EVar "i") (EVar "width"))) (EApp (EVar "comparedBefore") (EVar "i")))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "first" (clause () (EApp (EApp (EApp (EVar "charAtOr") (EApp (EVar "stringToChars") (EVar "name"))) (EVar "width")) (ELit (LInt 0))))) (lgb "wordAt" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EVar "first")) (EBinOp "==" (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EVar "i")) (EVar "width")) (EVar "name"))) (EBinOp "||" (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")))))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (EVar "width")))))))) (lgb "comparedAfter" (clause ((PVar "i")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i")) (ELit (LChar "}"))) (EApp (EApp (EVar "contains") (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EVar "i"))) (ELit (LInt 2)))) (EListLit (ELit (LString "==")) (ELit (LString "/="))))))) (lgb "comparedBefore" (clause ((PVar "i")) (EMatch (EApp (EVar "reverse") (EApp (EVar "words") (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 40)))) (ELit (LInt 40))))) (arm (PCons (PVar "op") PWild) ((GBool (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBinOp "==" (EVar "op") (ELit (LString "/=")))))) (EVar "True")) (arm (PCons (PVar "expected") (PCons (PVar "verb") PWild)) () (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "expected"))) (EApp (EApp (EVar "endsWith") (ELit (LString "expectEqual"))) (EVar "verb")))) (arm PWild () (EVar "False")))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "textAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "textAt" ((PVar "cs") (PVar "i") (PVar "width")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "i")) (EBinOp "+" (EVar "i") (EVar "width"))) (EVar "cs"))))
(DTypeSig false "hasGradingEvidence" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasGradingEvidence" ((PVar "text")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "anyMarker") (EVar "gradeEvidenceMarkers")) (EVar "text")) (EApp (EVar "hasOkIntTuple") (EVar "text"))) (EApp (EVar "gradesExitName") (EVar "text"))))
(DData Private "GateChunk" () ((variant "GateChunk" (ConNamed (field "file" (TyCon "String")) (field "name" (TyCon "String")) (field "callName" (TyApp (TyCon "Option") (TyCon "String"))) (field "line" (TyCon "Int")) (field "text" (TyCon "String"))))) ())
(DTypeSig false "startsChunk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsChunk" ((PVar "l")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "l"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EVar "False") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))) (DoExpr (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_"))))))))))
(DTypeSig false "identPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "identPrefix" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EVar "fromChars") (EApp (EApp (EApp (EVar "identPrefixGo") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0)))))))
(DTypeSig false "identPrefixGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "identPrefixGo" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "testLabel" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "testLabel" ((PVar "l")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\""))) (EVar "l")) (arm (PCons PWild (PCons (PVar "lbl") (PCons PWild PWild))) () (EApp (EVar "Some") (EVar "lbl"))) (arm PWild () (EVar "None"))))
(DTypeSig false "chunkNames" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "chunkNames" ((PVar "l")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "identPrefix") (EVar "l"))) (DoExpr (EIf (EBinOp "/=" (EVar "h") (ELit (LString "test"))) (ETuple (EVar "h") (EApp (EVar "Some") (EVar "h"))) (EMatch (EApp (EVar "testLabel") (EVar "l")) (arm (PCon "Some" (PVar "lbl")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "test ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "lbl")))) (ELit (LString ""))) (EVar "None"))) (arm (PCon "None") () (ETuple (EVar "h") (EApp (EVar "Some") (EVar "h")))))))))
(DTypeSig false "gateChunks" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk")))))
(DFunDef false "gateChunks" ((PVar "file") (PVar "ls")) (EApp (EVar "foldClauses") (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "ls")) (ELit (LInt 1)))))
(DTypeSig false "rawChunks" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "GateChunk"))))))
(DFunDef false "rawChunks" (PWild (PList) PWild) (EListLit))
(DFunDef false "rawChunks" ((PVar "file") (PCons (PVar "l") (PVar "ls")) (PVar "n")) (EIf (EApp (EVar "not") (EApp (EVar "startsChunk") (EVar "l"))) (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "chunkBody") (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (arm (PTuple (PVar "body") (PVar "rest") (PVar "n2")) () (EMatch (EApp (EVar "chunkNames") (EVar "l")) (arm (PTuple (PVar "nm") (PVar "cn")) () (EBinOp "::" (ERecordCreate "GateChunk" ((fa "file" (EVar "file")) (fa "name" (EVar "nm")) (fa "callName" (EVar "cn")) (fa "line" (EVar "n")) (fa "text" (EApp (EVar "joinNl") (EBinOp "::" (EVar "l") (EVar "body")))))) (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "rest")) (EVar "n2"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chunkBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "chunkBody" ((PList) (PVar "n")) (ETuple (EListLit) (EListLit) (EVar "n")))
(DFunDef false "chunkBody" ((PCons (PVar "l") (PVar "ls")) (PVar "n")) (EIf (EApp (EVar "startsChunk") (EVar "l")) (ETuple (EListLit) (EBinOp "::" (EVar "l") (EVar "ls")) (EVar "n")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "chunkBody") (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (arm (PTuple (PVar "body") (PVar "rest") (PVar "n2")) () (ETuple (EBinOp "::" (EVar "l") (EVar "body")) (EVar "rest") (EVar "n2")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "foldClauses" (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyApp (TyCon "List") (TyCon "GateChunk"))))
(DFunDef false "foldClauses" ((PList)) (EListLit))
(DFunDef false "foldClauses" ((PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EVar "foldClauses") (EVar "cs")) (arm (PList) () (EListLit (EVar "c"))) (arm (PCons (PVar "d") (PVar "rest")) () (EIf (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "c") "callName")) (EBinOp "==" (EFieldAccess (EVar "c") "callName") (EFieldAccess (EVar "d") "callName"))) (EBinOp "::" (EVariantUpdate "GateChunk" (EVar "c") ((fa "text" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "text"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "text"))) (ELit (LString "")))))) (EVar "rest")) (EBinOp "::" (EVar "c") (EBinOp "::" (EVar "d") (EVar "rest")))))))
(DTypeSig false "liveSpawn" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveSpawn" ((PVar "text")) (EApp (EApp (EVar "anyList") (EVar "liveSpawnLine")) (EApp (EVar "splitNl") (EVar "text"))))
(DTypeSig false "liveSpawnLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveSpawnLine" ((PVar "l")) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "liveSpawnAt") (EVar "m")) (EVar "l")))) (EVar "rawSpawnMarkers")))
(DTypeSig false "liveSpawnAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "liveSpawnAt" ((PVar "m") (PVar "l")) (EMatch (EApp (EApp (EVar "strSplit") (EVar "m")) (EVar "l")) (arm (PCons (PVar "before") (PCons PWild PWild)) () (EApp (EVar "not") (EApp (EVar "bindsWildcard") (EVar "before")))) (arm PWild () (EVar "False"))))
(DTypeSig false "bindsWildcard" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "bindsWildcard" ((PVar "prefix")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "prefix"))) (DoExpr (EApp (EApp (EApp (EVar "bindsWildcardGo") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))))
(DTypeSig false "bindsWildcardGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "bindsWildcardGo" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "False") (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "_"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "skipBlanks") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "j")) (ELit (LChar "="))) (EBinOp "/=" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (ELit (LChar ">")))) (EApp (EApp (EVar "precededByLet") (EVar "cs")) (EVar "i"))) (EVar "True") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipBlanks" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipBlanks" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar " ")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipBlanksBack" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipBlanksBack" ((PVar "cs") (PVar "i")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar " ")))) (EApp (EApp (EVar "skipBlanksBack") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "precededByLet" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "precededByLet" ((PVar "cs") (PVar "i")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "skipBlanksBack") (EVar "cs")) (EVar "i"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 3)))) (EVar "cs")) (ELit (LChar "l")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar "e")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "t")))) (EBinOp "||" (EBinOp "==" (EVar "k") (ELit (LInt 3))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 4)))) (EVar "cs")))))))))
(DTypeSig false "containsWord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "containsWord" ((PVar "w") (PVar "haystack")) (EApp (EVar "wordBoundary") (EApp (EApp (EVar "strSplit") (EVar "w")) (EVar "haystack"))))
(DTypeSig false "wordBoundary" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "wordBoundary" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "endsIdent") (EVar "a"))) (EApp (EVar "not") (EApp (EVar "startsIdent") (EVar "b")))) (EApp (EVar "wordBoundary") (EBinOp "::" (EVar "b") (EVar "rest")))))
(DFunDef false "wordBoundary" (PWild) (EVar "False"))
(DTypeSig false "endsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "cs")))))))
(DTypeSig false "startsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))))))
(DTypeSig false "ungradedSpawnSites" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))
(DFunDef false "ungradedSpawnSites" ((PVar "gateFile") (PVar "gateText") (PVar "cs")) (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EVar "spawningChunk") (EVar "c")) (EApp (EApp (EApp (EApp (EVar "gateReaches") (EVar "gateFile")) (EVar "gateText")) (EVar "cs")) (EVar "c"))))) (EVar "cs"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "spawnAnswered") (EVar "gateFile")) (EVar "cs")) (EVar "c"))))) (EVar "sites")))))
(DTypeSig false "spawningChunk" (TyFun (TyCon "GateChunk") (TyCon "Bool")))
(DFunDef false "spawningChunk" ((PVar "c")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "c") "name") (ELit (LString "import"))) (EApp (EVar "liveSpawn") (EFieldAccess (EVar "c") "text"))))
(DTypeSig false "gateReaches" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyCon "Bool"))))))
(DFunDef false "gateReaches" ((PVar "gateFile") (PVar "gateText") (PVar "cs") (PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "c") "file") (EVar "gateFile")) (EApp (EApp (EVar "namedInGateText") (EVar "gateText")) (EVar "c"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "relayReaches") (EVar "gateText")) (EVar "c")) (EVar "d")))) (EVar "cs"))))
(DTypeSig false "namedInGateText" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "namedInGateText" ((PVar "gateText") (PVar "c")) (EMatch (EFieldAccess (EVar "c") "callName") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "nm")) () (EApp (EApp (EVar "containsWord") (EVar "nm")) (EVar "gateText")))))
(DTypeSig false "relayReaches" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "relayReaches" ((PVar "gateText") (PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EApp (EVar "namedInGateText") (EVar "gateText")) (EVar "d")) (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "spawnAnswered" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "spawnAnswered" ((PVar "gateFile") (PVar "cs") (PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "c") "text")) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EVar "gradesFor") (EVar "c")) (EVar "d")))) (EVar "cs"))) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "c") "file") (EVar "gateFile")) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "relaysFor") (EVar "cs")) (EVar "c")) (EVar "d")))) (EVar "cs")))))
(DTypeSig false "relaysFor" (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "relaysFor" ((PVar "cs") (PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EApp (EVar "not") (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EVar "False") (EIf (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "d") "text")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "gradesFor") (EVar "d")) (EVar "e")))) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "gradesFor" (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "gradesFor" ((PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EApp (EVar "not") (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "d") "text"))) (EVar "False") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EApp (EVar "namesOther") (EVar "c")) (EVar "d")) (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "namesOther" (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "namesOther" ((PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "b") "callName") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "nm")) () (EApp (EApp (EVar "containsWord") (EVar "nm")) (EFieldAccess (EVar "a") "text")))))
(DTypeSig false "siteError" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyCon "String"))))
(DFunDef false "siteError" ((PVar "name") (PVar "c")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "c") "line")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "name"))) (ELit (LString "` spawns a process (via runVerb/boundedVerb/boundedInTree/runMedaka/checkRunBuild) but neither it, anything it calls, nor anything calling it reads the exit code or stderr that spawn returned — grade them too, e.g. via compiler_cli_test_support's expectCheck*/expectVerbExitStartsWith*/binaryRanClean or test_process's expectSpawnFails/expectSpawnOkLine"))))
(DData Abstract "ImportTarget" () ((variant "Followed" (ConPos (TyCon "String") (TyCon "String"))) (variant "Elsewhere" (ConPos)) (variant "Unresolvable" (ConPos))) ())
(DTypeSig false "gradeChunks" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "gradeChunks" ((PVar "resolve") (PVar "file") (PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "followImports") (EVar "resolve")) (EVar "file")) (EApp (EVar "importedModules") (EVar "ls"))) (arm (PTuple (PVar "errs") (PVar "helperChunks")) () (ETuple (EVar "errs") (EBinOp "++" (EApp (EApp (EVar "gateChunks") (EVar "file")) (EVar "ls")) (EVar "helperChunks"))))))
(DTypeSig false "followImports" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "followImports" ((PVar "resolve") (PVar "file") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "m") (PVar "ms"))) (EMatch (EApp (EApp (EApp (EVar "followOne") (EVar "resolve")) (EVar "file")) (EVar "m")) (arm (PTuple (PVar "errs") (PVar "cs")) () (EMatch (EApp (EVar "go") (EVar "ms")) (arm (PTuple (PVar "errs2") (PVar "cs2")) () (ETuple (EBinOp "++" (EVar "errs") (EVar "errs2")) (EBinOp "++" (EVar "cs") (EVar "cs2")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "followOne" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "followOne" ((PVar "resolve") (PVar "file") (PVar "m")) (EMatch (EApp (EVar "resolve") (EVar "m")) (arm (PCon "Elsewhere") () (ETuple (EListLit) (EListLit))) (arm (PCon "Unresolvable") () (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which names no module file under the gate's own search roots, the stdlib, or a declared dependency — process grading cannot be checked through an import it cannot resolve")))) (EListLit))) (arm (PCon "Followed" (PVar "path") (PVar "src")) () (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "path") (EVar "file")) (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which resolves back to the gate module itself — an import cycle, which the loader rejects before any grading question arises")))) (EListLit)) (EIf (EApp (EApp (EApp (EVar "importsBack") (EVar "resolve")) (EVar "file")) (EApp (EVar "importedModules") (EVar "ls"))) (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which imports it back — an import cycle, which the loader rejects before any grading question arises")))) (EListLit)) (ETuple (EListLit) (EApp (EApp (EVar "gateChunks") (EVar "path")) (EVar "ls"))))))))))
(DTypeSig false "importsBack" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "importsBack" ((PVar "resolve") (PVar "file") (PVar "mods0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "m") (PVar "ms"))) (EMatch (EApp (EVar "resolve") (EVar "m")) (arm (PCon "Followed" (PVar "path") PWild) () (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "file")) (EApp (EVar "go") (EVar "ms")))) (arm PWild () (EApp (EVar "go") (EVar "ms"))))))) (EApp (EVar "go") (EVar "mods0"))))
(DTypeSig false "resolveGateImport" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget")))))))
(DFunDef false "resolveGateImport" ((PVar "root") (PVar "roots") (PVar "deps") (PVar "m")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "m")) (arm (PCon "Some" (PVar "p")) () (EMatch (EApp (EVar "readFile") (EVar "p")) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "Followed") (EApp (EApp (EVar "relToRoot") (EVar "root")) (EVar "p"))) (EVar "src"))) (arm (PCon "Err" PWild) () (EVar "Unresolvable")))) (arm (PCon "None") () (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib"))))) (EVar "m"))) (EVar "Elsewhere") (EVar "Unresolvable")))))
(DTypeSig false "relToRoot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relToRoot" ((PVar "root") (PVar "p")) (EBlock (DoLet false false (PVar "pre") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "p")) (EVar "p")))))
(DTypeSig false "nativeGradeErrors" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeGradeErrors" ((PVar "root") (PVar "g")) (EIf (EBinOp "/=" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": kind 'native' but its module cannot be read to check process grading: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "path"))) (DoLet false false (PVar "roots") (EApp (EVar "entrySearchRoots") (EVar "dir"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "dir")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "gradeViolations") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "resolveGateImport") (EVar "root")) (EVar "roots")) (EVar "deps")) (EVar "m")))) (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "g") "run")) (EVar "src")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "gradeViolations" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "gradeViolations" ((PVar "resolve") (PVar "name") (PVar "file") (PVar "src")) (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoLet false false (PVar "gateText") (EApp (EVar "joinNl") (EVar "ls"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "gradeChunks") (EVar "resolve")) (EVar "file")) (EVar "ls")) (arm (PTuple (PVar "errs") (PVar "cs")) () (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EVar "errs")) (EApp (EApp (EVar "map") (EApp (EVar "siteError") (EVar "name"))) (EApp (EApp (EApp (EVar "ungradedSpawnSites") (EVar "file")) (EVar "gateText")) (EVar "cs")))))))))
(DTypeSig false "nativeGradeViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeGradeViolations" (PWild (PList)) (EListLit))
(DFunDef false "nativeGradeViolations" ((PVar "root") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EVar "nativeGradeErrors") (EVar "root")) (EVar "g")) (EApp (EApp (EVar "nativeGradeViolations") (EVar "root")) (EVar "gs"))))
(DTypeSig false "manifestReaders" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "manifestReaders" () (EListLit (ELit (LString "compiler/driver/loader.mdk")) (ELit (LString "compiler/driver/package_graph.mdk"))))
(DTypeSig false "gateInputs" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "gateInputs" ((PVar "root") (PVar "g")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EIf (EBinOp "==" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EApp (EApp (EApp (EVar "nativeInputs") (EVar "root")) (EVar "g")) (EVar "src")) (EBlock (DoLet false false (PVar "live") (EApp (EApp (EVar "filterList") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EApp (EVar "trimAscii") (EVar "l")))))) (EApp (EVar "splitNl") (EVar "src")))) (DoExpr (EApp (EApp (EVar "rootedPaths") (EVar "shellRootMarkers")) (EApp (EVar "joinNl") (EVar "live")))))))))
(DTypeSig false "nativeInputs" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nativeInputs" ((PVar "root") (PVar "g") (PVar "src")) (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoLet false false (PVar "text") (EApp (EVar "joinNl") (EVar "ls"))) (DoLet false false (PVar "roots") (EApp (EVar "entrySearchRoots") (EApp (EVar "dirOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))))) (DoLet false false (PVar "readers") (EIf (EApp (EApp (EVar "strContains") (ELit (LString "medaka.toml"))) (EVar "text")) (EVar "manifestReaders") (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "rootedPaths") (EVar "nativeRootMarkers")) (EVar "text")) (EVar "readers")) (EApp (EApp (EApp (EVar "followedPaths") (EVar "root")) (EVar "roots")) (EApp (EVar "importedModules") (EVar "ls")))))))
(DTypeSig false "followedPaths" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "followedPaths" ((PVar "root") (PVar "roots") (PVar "ms")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (EApp (EVar "relToRoot") (EVar "root"))) (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "m"))))) (EVar "ms")))
(DTypeSig false "treeFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "treeFiles" (PWild (PList)) (EApp (EVar "Ok") (EVar "omEmpty")))
(DFunDef false "treeFiles" ((PVar "root") (PVar "paths")) (EApp (EApp (EVar "map") (ELam ((PVar "files")) (EApp (EApp (EVar "omFromNames") (EVar "files")) (EVar "omEmpty")))) (EApp (EApp (EVar "gitLsFiles") (EVar "root")) (EBinOp "++" (EListLit (ELit (LString "-c")) (ELit (LString "-o")) (ELit (LString "--exclude-standard")) (ELit (LString "--"))) (EVar "paths")))))
(DTypeSig false "unnamedInputViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedInputViolations" ((PVar "root") (PVar "gates")) (EBlock (DoLet false false (PVar "inputs") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (ETuple (EVar "g") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "gateInputs") (EVar "root")) (EVar "g")))))) (EVar "gates"))) (DoExpr (EMatch (EApp (EApp (EVar "treeFiles") (EVar "root")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "inputs")))) (arm (PCon "Err" (PVar "e")) () (EListLit (EVar "e"))) (arm (PCon "Ok" (PVar "files")) () (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "g") (PVar "ps"))) (EApp (EApp (EApp (EApp (EVar "unnamedInputs") (EVar "files")) (EVar "gates")) (EVar "g")) (EVar "ps")))) (EVar "inputs")))))))
(DTypeSig false "unnamedInputs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "unnamedInputs" ((PVar "files") (PVar "gates") (PVar "g") (PVar "ps")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": reads "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", which no `sources` or `corpus` entry of its row names"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "p")) (EVar "files")) (EApp (EApp (EApp (EVar "isUnnamed") (EVar "gates")) (EVar "g")) (EVar "p"))))) (EVar "ps"))))
(DTypeSig false "isUnnamed" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isUnnamed" ((PVar "gates") (PVar "g") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "runsWholeSuite") (EVar "p"))) (EApp (EVar "isEmptyStrs") (EApp (EVar "hitReasons") (EApp (EApp (EVar "pathHit") (EVar "p")) (EVar "g"))))) (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".sh"))) (EVar "p")) (EApp (EVar "not") (EApp (EVar "isMappedBy") (EApp (EApp (EVar "explainPathHits") (EVar "p")) (EVar "gates"))))))))
(DTypeSig false "runsWholeSuite" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "runsWholeSuite" ((PVar "p")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "blastHit") (EVar "blastRadiusPrefixes")) (EVar "p"))) (EApp (EVar "isScopingPath") (EVar "p"))))
(DTypeSig false "unnamedProbeViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedProbeViolations" ((PVar "root") (PVar "gates")) (EApp (EApp (EVar "flatMap") (EApp (EVar "unnamedProbe") (EVar "root"))) (EApp (EApp (EVar "filterList") (EVar "isProbeGate")) (EVar "gates"))))
(DTypeSig false "isProbeGate" (TyFun (TyCon "Gate") (TyCon "Bool")))
(DFunDef false "isProbeGate" ((PVar "g")) (EBinOp "&&" (EApp (EApp (EVar "anyEqStr") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EApp (EVar "not") (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "oracles")))))
(DTypeSig false "unnamedProbe" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedProbe" ((PVar "root") (PVar "g")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "compiler/entries/")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ".mdk"))))) (EFieldAccess (EVar "g") "oracles"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "namesProbeModule") (EVar "root")) (EVar "g")) (EVar "entries")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": reads the probes "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EFieldAccess (EVar "g") "oracles")))) (ELit (LString ", and no `sources` entry names a module they are built from"))))))))
(DTypeSig false "namesProbeModule" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "namesProbeModule" ((PVar "root") (PVar "g") (PVar "entries")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "seen") (PCons (PVar "p") (PVar "ps"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "p")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "ps")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "runsWholeSuite") (EVar "p"))) (EApp (EApp (EVar "any") (EApp (EVar "sourceClaims") (EVar "p"))) (EFieldAccess (EVar "g") "sources"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "p")) (ELit LUnit)) (EVar "seen"))) (EBinOp "++" (EApp (EApp (EVar "probeImports") (EVar "root")) (EVar "p")) (EVar "ps"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "entries"))))
(DTypeSig false "probeImports" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "probeImports" ((PVar "root") (PVar "p")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "p"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "followedPaths") (EVar "root")) (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler"))))) (EApp (EVar "importedModules") (EApp (EVar "stripComments") (EVar "src")))))))
(DTypeSig false "verifyClasses" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "verifyClasses" ((PVar "root") (PVar "gates") (PVar "shs")) (EMatch (EApp (EVar "gateCandidates") (EVar "root")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "could not enumerate gate candidates: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "cands")) () (EBlock (DoLet false false (PVar "tools") (EApp (EVar "toolNames") (EVar "root"))) (DoLet false false (PVar "runs") (EApp (EVar "allRuns") (EVar "gates"))) (DoLet false false (PVar "known") (EApp (EVar "knownOracles") (EVar "root"))) (DoExpr (EApp (EVar "Ok") (EListLit (ETuple (ELit (LString "unenrolled gate scripts")) (EApp (EApp (EApp (EVar "unenrolledViolations") (EVar "tools")) (EVar "runs")) (EVar "cands"))) (ETuple (ELit (LString "missing run targets")) (EApp (EApp (EVar "runTargetViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "missing oracle targets")) (EApp (EApp (EVar "oracleTargetViolations") (EVar "known")) (EVar "gates"))) (ETuple (ELit (LString "missing corpus targets")) (EApp (EApp (EVar "corpusTargetViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "unreachable entries")) (EApp (EApp (EVar "reachabilityViolations") (EVar "gates")) (EVar "gates"))) (ETuple (ELit (LString "duplicate entry names")) (EApp (EVar "duplicateNameViolations") (EVar "gates"))) (ETuple (ELit (LString "duplicate baselineKeys")) (EApp (EVar "duplicateBaselineKeyViolations") (EVar "gates"))) (ETuple (ELit (LString "unsafe entry names")) (EApp (EApp (EVar "unsafeNameViolations") (EVar "gates")) (EVar "shs"))) (ETuple (ELit (LString "invalid cost class")) (EApp (EVar "invalidCostViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid tiers")) (EApp (EVar "invalidTiersViolations") (EVar "gates"))) (ETuple (ELit (LString "unselectable merge-tier gates")) (EApp (EVar "unselectableViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid migration class")) (EApp (EVar "invalidMigrationViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid link profile")) (EApp (EVar "invalidLinkViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid prepare")) (EApp (EVar "invalidPrepareViolations") (EVar "gates"))) (ETuple (ELit (LString "unpaired shell-because")) (EApp (EApp (EApp (EVar "pairedHeaderViolations") (EVar "shellPairing")) (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "unpaired blocked-because")) (EApp (EApp (EApp (EVar "pairedHeaderViolations") (EVar "blockedPairing")) (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "native gate stdout-only grading")) (EApp (EApp (EVar "nativeGradeViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "gate inputs its row does not name")) (EApp (EApp (EVar "unnamedInputViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "probes its row names no module of")) (EApp (EApp (EVar "unnamedProbeViolations") (EVar "root")) (EVar "gates"))))))))))
(DTypeSig false "renderClass" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))
(DFunDef false "renderClass" ((PTuple (PVar "title") (PList))) (EBinOp "++" (EBinOp "++" (ELit (LString "OK    ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ": 0\n"))))
(DFunDef false "renderClass" ((PTuple (PVar "title") (PVar "vs"))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "joinNl") (EApp (EVar "indentedNames") (EVar "vs")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FAIL  ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "vs"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString "\n"))))))
(DTypeSig false "renderClasses" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "String")))
(DFunDef false "renderClasses" ((PList)) (ELit (LString "")))
(DFunDef false "renderClasses" ((PCons (PVar "c") (PVar "cs"))) (EBinOp "++" (EApp (EVar "renderClass") (EVar "c")) (EApp (EVar "renderClasses") (EVar "cs"))))
(DTypeSig false "totalViolations" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Int")))
(DFunDef false "totalViolations" ((PList)) (ELit (LInt 0)))
(DFunDef false "totalViolations" ((PCons (PTuple PWild (PVar "vs")) (PVar "cs"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "vs")) (EApp (EVar "totalViolations") (EVar "cs"))))
(DTypeSig false "verifyOutput" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "verifyOutput" ((PVar "root") (PVar "gates") (PVar "shs")) (EMatch (EApp (EApp (EApp (EVar "verifyClasses") (EVar "root")) (EVar "gates")) (EVar "shs")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))))) (arm (PCon "Ok" (PVar "classes")) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "totalViolations") (EVar "classes"))) (DoLet false false (PVar "body") (EApp (EVar "renderClasses") (EVar "classes"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Ok") (EBinOp "++" (EVar "body") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: OK — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "gates"))))) (ELit (LString " entries, 0 violations.\n"))))) (EApp (EVar "Err") (EBinOp "++" (EVar "body") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: FAIL — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " violation(s) across "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "gates"))))) (ELit (LString " entries.\n")))))))))))
(DData Private "VerifyArgs" () ((variant "VerifyArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "verifyArgSpec" (TyCon "ArgSpec"))
(DFunDef false "verifyArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate verify"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path")))))))
(DTypeSig false "verifyMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "verifyMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate verify: --registry needs a path")))))
(DTypeSig false "parseVerifyArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VerifyArgs"))))
(DFunDef false "parseVerifyArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "verifyArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "verifyArgSpec")) (EVar "verifyMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "VerifyArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))))))) (arm (PCons (PVar "p") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "unknownFlagMessage") (EVar "verifyArgSpec")) (EVar "p"))))))))
(DTypeSig false "verifyCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "verifyCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "parseVerifyArgs") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "verify"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EVar "parseShards") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "shs")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "emit") (EApp (EApp (EApp (EVar "verifyOutput") (EVar "root")) (EVar "gates")) (EVar "shs"))))))))))))))))
(DTypeSig true "blastRadiusPrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "blastRadiusPrefixes" () (EListLit (ELit (LString "compiler/support/*")) (ELit (LString "compiler/entries/*")) (ELit (LString "stdlib/*")) (ELit (LString "runtime/*"))))
(DTypeSig false "blastHit" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "blastHit" ((PList) PWild) (EVar "None"))
(DFunDef false "blastHit" ((PCons (PVar "p") (PVar "ps")) (PVar "path")) (EIf (EApp (EApp (EVar "globMatch") (EVar "p")) (EVar "path")) (EApp (EVar "Some") (EVar "p")) (EApp (EApp (EVar "blastHit") (EVar "ps")) (EVar "path"))))
(DTypeSig true "isProsePath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isProsePath" ((PVar "p")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "test/"))) (EVar "p")) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "docs/spec/SYNTAX.md"))) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "compiler/DIAGNOSTIC-CODES-DESIGN.md"))) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "docs/ops/LINT-RULES.md"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "docs/guide/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "docs/advanced/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p"))) (EVar "False") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "docs/"))) (EVar "p")) (EVar "True") (EIf (EBinOp "==" (EVar "p") (ELit (LString "LICENSE"))) (EVar "True") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "LICENSE."))) (EVar "p")) (EVar "True") (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p")) (EVar "True") (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))))
(DTypeSig true "proseVerdict" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "proseVerdict" ((PVar "p")) (EIf (EApp (EVar "isProsePath") (EVar "p")) (ELit (LString "PROSE\n")) (ELit (LString "NONDOC\n"))))
(DTypeSig true "wholeTreeGlob" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "wholeTreeGlob" ((PVar "g")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "*"))) (EVar "g")) (EApp (EApp (EVar "startsWith") (ELit (LString "compiler/*"))) (EVar "g"))) (EApp (EApp (EVar "startsWith") (ELit (LString "test/*"))) (EVar "g"))))
(DTypeSig true "isSiblingTest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSiblingTest" ((PVar "p")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "compiler/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "p"))))
(DTypeSig false "sourceClaims" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "sourceClaims" ((PVar "path") (PVar "s")) (EBinOp "&&" (EApp (EApp (EVar "globMatch") (EVar "s")) (EVar "path")) (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isSiblingTest") (EVar "path"))) (EApp (EApp (EVar "startsWith") (ELit (LString "*"))) (EVar "s"))) (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "s")))))
(DTypeSig false "sourceMatches" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceMatches" ((PVar "whole") (PVar "path") (PVar "ss")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "sources:")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "wholeTreeGlob") (EVar "s")) (EVar "whole")) (EApp (EApp (EVar "sourceClaims") (EVar "path")) (EVar "s"))))) (EVar "ss"))))
(DTypeSig true "underDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "underDir" ((PVar "d") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "d")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig false "corpusMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "corpusMatches" (PWild (PList)) (EListLit))
(DFunDef false "corpusMatches" ((PVar "path") (PCons (PVar "c") (PVar "cs"))) (EIf (EApp (EApp (EVar "underDir") (EVar "c")) (EVar "path")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "corpus:")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ""))) (EApp (EApp (EVar "corpusMatches") (EVar "path")) (EVar "cs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "corpusMatches") (EVar "path")) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "runMatches" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "runMatches" ((PVar "path") (PVar "g")) (EIf (EBinOp "==" (EVar "path") (EFieldAccess (EVar "g") "run")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "run:")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (EListLit)))
(DTypeSig false "oracleMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "oracleMatches" ((PVar "path") (PVar "os")) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "oracle:")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "==" (EVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "compiler/entries/")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ".mdk")))))) (EVar "os"))))
(DTypeSig false "targetedReasons" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "targetedReasons" ((PVar "path") (PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "sourceMatches") (EVar "False")) (EVar "path")) (EFieldAccess (EVar "g") "sources")) (EApp (EApp (EVar "corpusMatches") (EVar "path")) (EFieldAccess (EVar "g") "corpus"))) (EApp (EApp (EVar "runMatches") (EVar "path")) (EVar "g"))) (EApp (EApp (EVar "oracleMatches") (EVar "path")) (EFieldAccess (EVar "g") "oracles"))))
(DData Private "PathHit" () ((variant "PathHit" (ConNamed (field "gate" (TyCon "Gate")) (field "targeted" (TyApp (TyCon "List") (TyCon "String"))) (field "wholeTree" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "explainPathHits" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "PathHit")))))
(DFunDef false "explainPathHits" ((PVar "path") (PVar "gates")) (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EVar "not") (EApp (EVar "isEmptyStrs") (EApp (EVar "hitReasons") (EVar "h")))))) (EApp (EApp (EVar "map") (EApp (EVar "pathHit") (EVar "path"))) (EVar "gates"))))
(DTypeSig false "pathHit" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyCon "PathHit"))))
(DFunDef false "pathHit" ((PVar "path") (PVar "g")) (ERecordCreate "PathHit" ((fa "gate" (EVar "g")) (fa "targeted" (EApp (EApp (EVar "targetedReasons") (EVar "path")) (EVar "g"))) (fa "wholeTree" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ", whole-tree"))))) (EApp (EApp (EApp (EVar "sourceMatches") (EVar "True")) (EVar "path")) (EFieldAccess (EVar "g") "sources")))))))
(DTypeSig false "hitReasons" (TyFun (TyCon "PathHit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hitReasons" ((PVar "h")) (EBinOp "++" (EFieldAccess (EVar "h") "targeted") (EFieldAccess (EVar "h") "wholeTree")))
(DTypeSig false "isMappedBy" (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "Bool")))
(DFunDef false "isMappedBy" ((PVar "hits")) (EApp (EApp (EVar "any") (ELam ((PVar "h")) (EApp (EVar "not") (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "h") "targeted"))))) (EVar "hits")))
(DTypeSig false "runsOnPr" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyCon "Bool"))))
(DFunDef false "runsOnPr" ((PVar "path") (PVar "g")) (EBinOp "||" (EApp (EApp (EVar "anyEqStr") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EBinOp "==" (EVar "path") (EFieldAccess (EVar "g") "run"))))
(DTypeSig false "fieldHit" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldHit" (PWild (PCon "False")) (EListLit))
(DFunDef false "fieldHit" ((PVar "field") (PCon "True")) (EListLit (EVar "field")))
(DTypeSig false "matchedFields" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "matchedFields" ((PVar "tok") (PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "fieldHit") (ELit (LString "run"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "run"))) (EApp (EApp (EVar "fieldHit") (ELit (LString "name"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "name")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "area"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "area")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "project"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "project")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "tiers"))) (EApp (EApp (EVar "anyEqStr") (EVar "tok")) (EFieldAccess (EVar "g") "tiers")))))
(DTypeSig false "anyEqStr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "anyEqStr" (PWild (PList)) (EVar "False"))
(DFunDef false "anyEqStr" ((PVar "tok") (PCons (PVar "x") (PVar "xs"))) (EBinOp "||" (EBinOp "==" (EVar "tok") (EVar "x")) (EApp (EApp (EVar "anyEqStr") (EVar "tok")) (EVar "xs"))))
(DTypeSig false "explainMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyTuple (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "explainMatches" (PWild (PList)) (EListLit))
(DFunDef false "explainMatches" ((PVar "tok") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "fs") (EApp (EApp (EVar "matchedFields") (EVar "tok")) (EVar "g"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "explainMatches") (EVar "tok")) (EVar "gs"))) (DoExpr (EIf (EApp (EVar "isEmptyStrs") (EVar "fs")) (EVar "rest") (EBinOp "::" (ETuple (EVar "g") (EVar "fs")) (EVar "rest"))))))
(DTypeSig false "isEmptyHits" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Bool")))
(DFunDef false "isEmptyHits" ((PList)) (EVar "True"))
(DFunDef false "isEmptyHits" (PWild) (EVar "False"))
(DTypeSig false "renderHit" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Gate") (TyCon "String")) (TyFun (TyCon "PathHit") (TyCon "String")))))
(DFunDef false "renderHit" ((PVar "path") (PVar "extra") (PVar "h")) (EBlock (DoLet false false (PVar "tag") (EIf (EApp (EApp (EVar "runsOnPr") (EVar "path")) (EFieldAccess (EVar "h") "gate")) (ELit (LString "GATE   ")) (ELit (LString "NIGHTLY")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "h") "gate") "name"))) (ELit (LString "  ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "hitReasons") (EVar "h"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "extra") (EFieldAccess (EVar "h") "gate")))) (ELit (LString ")\n"))))))
(DTypeSig false "renderHits" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Gate") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String")))))
(DFunDef false "renderHits" ((PVar "path") (PVar "extra") (PVar "hits")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EApp (EApp (EVar "renderHit") (EVar "path")) (EVar "extra"))) (EVar "hits"))))
(DTypeSig false "noExtra" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "noExtra" (PWild) (ELit (LString "")))
(DTypeSig false "blastExtra" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "blastExtra" ((PVar "g")) (EIf (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "toolchain")) (EBinOp "++" (EBinOp "++" (ELit (LString "; cost ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; cost ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString "; toolchain "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EFieldAccess (EVar "g") "toolchain")))) (ELit (LString "")))))
(DTypeSig false "renderTokenLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "String")))
(DFunDef false "renderTokenLines" ((PList)) (ELit (LString "")))
(DFunDef false "renderTokenLines" ((PCons (PTuple (PVar "g") (PVar "fs")) (PVar "hs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  TOKEN     ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "  (selector field: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "fs")))) (ELit (LString ")\n"))) (EApp (EVar "renderTokenLines") (EVar "hs"))))
(DTypeSig false "tokenSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String"))))
(DFunDef false "tokenSection" ((PVar "tok") (PVar "gates")) (EBlock (DoLet false false (PVar "hits") (EApp (EApp (EVar "explainMatches") (EVar "tok")) (EVar "gates"))) (DoExpr (EIf (EApp (EVar "isEmptyHits") (EVar "hits")) (ELit (LString "")) (EApp (EVar "renderTokenLines") (EVar "hits"))))))
(DTypeSig false "blastNote" (TyCon "String"))
(DFunDef false "blastNote" () (EBinOp "++" (ELit (LString "  (registry-level policy, not per-entry data: a blast-radius path runs the\n")) (ELit (LString "   WHOLE suite whatever any entry's sources say — design doc §2.)\n"))))
(DTypeSig false "failOpenNote" (TyCon "String"))
(DFunDef false "failOpenNote" () (EBinOp "++" (ELit (LString "  (no entry's sources/corpus claims this path and it is not prose, so the\n")) (ELit (LString "   selection FAILS OPEN to the whole suite — never a silent empty set.)\n"))))
(DTypeSig false "inlangNote" (TyCon "String"))
(DFunDef false "inlangNote" () (EBinOp "++" (ELit (LString "  (a test module of the compiler: `make test` runs it, and no binary links it,\n")) (ELit (LString "   so only a gate that names test modules or the whole tree reads it.)\n"))))
(DTypeSig false "proseNote" (TyCon "String"))
(DFunDef false "proseNote" () (EBinOp "++" (ELit (LString "  (prose: no entry claims it and it cannot widen the suite — ci.yml's own\n")) (ELit (LString "   docs allowlist, `detect` job.)\n"))))
(DTypeSig true "explainOutput" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String"))))
(DFunDef false "explainOutput" ((PVar "path") (PVar "gates")) (EBlock (DoLet false false (PVar "hits") (EApp (EApp (EVar "explainPathHits") (EVar "path")) (EVar "gates"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "verdictLines") (EVar "path")) (EVar "hits")) (EApp (EApp (EVar "tokenSection") (EVar "path")) (EVar "gates"))))))
(DTypeSig false "verdictLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String"))))
(DFunDef false "verdictLines" ((PVar "path") (PVar "hits")) (EIf (EApp (EVar "isSiblingTest") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  INLANG    ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "inlangNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "blastHit") (EVar "blastRadiusPrefixes")) (EVar "path")) (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FULL      blast-radius:")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "\n"))) (EVar "blastNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "blastExtra")) (EVar "hits")))) (arm (PCon "None") () (EApp (EApp (EVar "mappingLines") (EVar "path")) (EVar "hits")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mappingLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String"))))
(DFunDef false "mappingLines" ((PVar "path") (PVar "hits")) (EIf (EApp (EVar "isMappedBy") (EVar "hits")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits")) (EIf (EApp (EVar "isProsePath") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  UNMAPPED  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "proseNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  UNMAPPED  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n  FULL      unmatched-non-prose:"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "failOpenNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Private "ExplainArgs" () ((variant "ExplainArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "path" (TyApp (TyCon "Option") (TyCon "String"))) (field "prose" (TyCon "Bool"))))) ())
(DTypeSig false "explainArgSpec" (TyCon "ArgSpec"))
(DFunDef false "explainArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate explain"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--prose")))) (ELit (LString "print only the PROSE/NONDOC verdict")))))))
(DTypeSig false "explainMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "explainMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate explain: --registry needs a path")))))
(DTypeSig false "parseExplainArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExplainArgs"))))
(DFunDef false "parseExplainArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "explainArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "explainArgSpec")) (EVar "explainMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "ExplainArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "path" (EVar "None")) (fa "prose" (EApp (EApp (EVar "flag") (ELit (LString "--prose"))) (EVar "a"))))))) (arm (PList (PVar "p")) () (EApp (EVar "Ok") (ERecordCreate "ExplainArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "path" (EApp (EVar "Some") (EVar "p"))) (fa "prose" (EApp (EApp (EVar "flag") (ELit (LString "--prose"))) (EVar "a"))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "medaka gate explain: expected exactly one <path> argument"))))))))
(DTypeSig true "explainRelative" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "explainRelative" ((PVar "root") (PVar "canon")) (EBlock (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "root") (ELit (LString "/"))) (ELit (LString "/")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))))) (DoExpr (EIf (EBinOp "==" (EVar "canon") (EVar "root")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate explain: ")) (EApp (EVar "$core.display") (EVar "canon"))) (ELit (LString " is the repo root itself, not a path in it")))) (EApp (EApp (EVar "okOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate explain: ")) (EApp (EVar "$core.display") (EVar "canon"))) (ELit (LString " is outside the repo root "))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "")))) (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "canon")))))))
(DTypeSig false "realAbsolute" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realAbsolute" ((PVar "tok")) (EBlock (DoLet false false (PVar "norm") (EApp (EVar "normalize") (EVar "tok"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "norm")) (EApp (EVar "canonicalOrSelf") (EVar "norm")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "norm"))) (DoExpr (EApp (EApp (EVar "childOf") (EApp (EVar "canonicalOrSelf") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "/")) (EVar "dir")))) (EApp (EVar "baseOf") (EVar "norm")))))))))
(DTypeSig false "childOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "childOf" ((PVar "dir") (PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))))
(DTypeSig true "explainTargetIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "explainTargetIn" ((PVar "root") (PVar "tok")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "tok")) (EApp (EApp (EVar "explainRelative") (EVar "root")) (EApp (EVar "realAbsolute") (EVar "tok"))) (EApp (EVar "Ok") (EVar "tok"))))
(DTypeSig false "explainTarget" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "explainTarget" ((PVar "tok")) (EApp (EApp (EVar "explainTargetIn") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))) (EVar "tok")))
(DTypeSig false "explainCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "explainCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "parseExplainArgs") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "path") (arm (PCon "None") () (EApp (EVar "emit") (EApp (EVar "Err") (ELit (LString "usage: medaka gate explain <path> [--prose] [--registry <path>]"))))) (arm (PCon "Some" (PVar "raw")) () (EMatch (EApp (EVar "explainTarget") (EVar "raw")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "tok")) () (EIf (EFieldAccess (EVar "a") "prose") (EApp (EVar "putStr") (EApp (EVar "proseVerdict") (EVar "tok"))) (EBlock (DoLet false false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "explain"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate explain: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "gates")) () (EApp (EVar "putStr") (EApp (EApp (EVar "explainOutput") (EVar "tok")) (EVar "gates")))))))))))))))))
(DTypeSig false "compilerProject" (TyCon "String"))
(DFunDef false "compilerProject" () (ELit (LString "compiler")))
(DTypeSig false "directHits" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "directHits" ((PList) PWild) (EListLit))
(DFunDef false "directHits" ((PCons (PVar "p") (PVar "ps")) (PVar "path")) (EIf (EBinOp "==" (EVar "p") (EVar "compilerProject")) (EApp (EApp (EVar "directHits") (EVar "ps")) (EVar "path")) (EIf (EApp (EApp (EVar "underDir") (EVar "p")) (EVar "path")) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "directHits") (EVar "ps")) (EVar "path"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "directHits") (EVar "ps")) (EVar "path")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "selectedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "selectedBy" ((PVar "univ") (PVar "path")) (EMatch (EApp (EApp (EVar "directHits") (EVar "univ")) (EVar "path")) (arm (PList) () (EIf (EApp (EApp (EVar "contains") (EVar "compilerProject")) (EVar "univ")) (EListLit (EVar "compilerProject")) (EListLit))) (arm (PVar "hits") () (EVar "hits"))))
(DTypeSig false "concatHits" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "concatHits" (PWild (PList)) (EListLit))
(DFunDef false "concatHits" ((PVar "univ") (PCons (PVar "path") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "selectedBy") (EVar "univ")) (EVar "path")) (EApp (EApp (EVar "concatHits") (EVar "univ")) (EVar "rest"))))
(DTypeSig true "isScopingPath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isScopingPath" ((PVar "path")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "underDir") (ELit (LString ".github"))) (EVar "path")) (EBinOp "==" (EVar "path") (ELit (LString "test/gates.toml")))) (EBinOp "==" (EVar "path") (ELit (LString "test/preflight.sh")))))
(DTypeSig false "failsOpen" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "failsOpen" ((PVar "path")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "isScopingPath") (EVar "path"))) (EApp (EVar "isLinkedRuntimePath") (EVar "path"))))
(DTypeSig false "isLinkedRuntimePath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLinkedRuntimePath" ((PVar "path")) (EBinOp "&&" (EApp (EApp (EVar "underDir") (ELit (LString "runtime"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "underDir") (ELit (LString "runtime/vm"))) (EVar "path")))))
(DTypeSig true "reachIsFailOpen" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "reachIsFailOpen" ((PVar "paths")) (EBinOp "||" (EApp (EVar "isEmptyStrs") (EVar "paths")) (EApp (EApp (EVar "anyList") (EVar "failsOpen")) (EVar "paths"))))
(DTypeSig false "anyIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "anyIn" ((PList) PWild) (EVar "False"))
(DFunDef false "anyIn" ((PCons (PVar "x") (PVar "xs")) (PVar "sel")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "x")) (EVar "sel")) (EApp (EApp (EVar "anyIn") (EVar "xs")) (EVar "sel"))))
(DTypeSig false "edgeAdds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "edgeAdds" ((PList) PWild) (EListLit))
(DFunDef false "edgeAdds" ((PCons (PTuple (PVar "lhs") (PVar "rhs")) (PVar "rest")) (PVar "sel")) (EIf (EApp (EApp (EVar "anyIn") (EVar "rhs")) (EVar "sel")) (EBinOp "::" (EVar "lhs") (EApp (EApp (EVar "edgeAdds") (EVar "rest")) (EVar "sel"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "edgeAdds") (EVar "rest")) (EVar "sel")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "closeGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closeGo" ((PVar "fuel") (PVar "deps") (PVar "ces") (PVar "sel")) (EIf (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EVar "sel") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "nxt") (EApp (EVar "sortUniqS") (EBinOp "++" (EBinOp "++" (EVar "sel") (EApp (EApp (EVar "edgeAdds") (EVar "deps")) (EVar "sel"))) (EApp (EApp (EVar "edgeAdds") (EVar "ces")) (EVar "sel"))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "nxt")) (EApp (EVar "listLen") (EVar "sel"))) (EVar "sel") (EApp (EApp (EApp (EApp (EVar "closeGo") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "deps")) (EVar "ces")) (EVar "nxt"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "reachProjects" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "reachProjects" ((PVar "univ") (PVar "deps") (PVar "ces") (PVar "paths")) (EBlock (DoLet false false (PVar "all") (EApp (EVar "sortUniqS") (EVar "univ"))) (DoExpr (EIf (EApp (EVar "reachIsFailOpen") (EVar "paths")) (EVar "all") (EApp (EApp (EApp (EApp (EVar "closeGo") (EBinOp "+" (EApp (EVar "listLen") (EVar "all")) (ELit (LInt 1)))) (EVar "deps")) (EVar "ces")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "concatHits") (EVar "all")) (EVar "paths"))))))))
(DTypeSig true "projectUniverse" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "projectUniverse" ((PVar "gs")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "project"))) (EVar "gs"))))
(DTypeSig true "corpusProjectEdges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "corpusProjectEdges" (PWild (PList)) (EListLit))
(DFunDef false "corpusProjectEdges" ((PVar "univ") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "cs") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "contains") (EVar "c")) (EVar "univ")))) (EFieldAccess (EVar "g") "corpus"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "corpusProjectEdges") (EVar "univ")) (EVar "gs"))) (DoExpr (EIf (EApp (EVar "isEmptyStrs") (EVar "cs")) (EVar "rest") (EBinOp "::" (ETuple (EFieldAccess (EVar "g") "project") (EVar "cs")) (EVar "rest"))))))
(DTypeSig false "projectForRoot" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "projectForRoot" ((PVar "root") (PVar "xs0") (PVar "dr")) (EApp (EApp (EVar "find") (ELam ((PVar "q")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "q"))) (EApp (EVar "canonicalOrSelf") (EVar "dr"))))) (EVar "xs0")))
(DTypeSig false "depRootsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "depRootsOf" ((PList)) (EListLit))
(DFunDef false "depRootsOf" ((PCons (PTuple PWild (PVar "r")) (PVar "rest"))) (EBinOp "::" (EVar "r") (EApp (EVar "depRootsOf") (EVar "rest"))))
(DTypeSig false "depProjectsGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depProjectsGo" ((PVar "root") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "dr") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "projectForRoot") (EVar "root")) (EVar "univ")) (EVar "dr")) (arm (PCon "Some" (PVar "q")) () (EBinOp "::" (EVar "q") (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "depProjectsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depProjectsOf" ((PVar "root") (PVar "univ") (PVar "p")) (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "depProjectsGo") (EVar "root")) (EVar "univ")) (EApp (EVar "depRootsOf") (EApp (EVar "readDeps") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "p")))))))
(DTypeSig false "projectDepEdges" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "projectDepEdges" ((PVar "root") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "p") (PVar "ps"))) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EApp (EVar "depProjectsOf") (EVar "root")) (EVar "univ")) (EVar "p"))) (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ps"))) (DoExpr (EIf (EApp (EVar "isEmptyStrs") (EVar "ds")) (EVar "rest") (EBinOp "::" (ETuple (EVar "p") (EVar "ds")) (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "renderProjects" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "renderProjects" ((PList)) (ELit (LString "")))
(DFunDef false "renderProjects" ((PCons (PVar "p") (PVar "ps"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "\n"))) (EApp (EVar "renderProjects") (EVar "ps"))))
(DTypeSig false "reachJson" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "reachJson" ((PVar "failOpen") (PVar "paths") (PVar "projects")) (EBinOp "++" (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "projects")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "projects")))) (ETuple (ELit (LString "failOpen")) (EApp (EVar "JBool") (EVar "failOpen"))) (ETuple (ELit (LString "changed")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "paths"))))))) (ELit (LString "\n"))))
(DData Private "ReachArgs" () ((variant "ReachArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "root" (TyApp (TyCon "Option") (TyCon "String"))) (field "json" (TyCon "Bool")) (field "pathsFrom" (TyApp (TyCon "Option") (TyCon "String"))) (field "paths" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "reachArgSpec" (TyCon "ArgSpec"))
(DFunDef false "reachArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "withTrailing") (EVar "TrailingAfterSeparator")) (EApp (EApp (EVar "spec") (ELit (LString "gate reach"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--root")))) (ELit (LString "PATH"))) (ELit (LString "override MEDAKA_ROOT"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--paths-from")))) (ELit (LString "PATH"))) (ELit (LString "read changed paths from a file"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit JSON"))))))))
(DTypeSig false "parseReachArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReachArgs"))))
(DFunDef false "parseReachArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "reachArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "reachRewriteErr") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (ERecordCreate "ReachArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "root" (EApp (EApp (EVar "flagValue") (ELit (LString "--root"))) (EVar "a"))) (fa "json" (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (fa "pathsFrom" (EApp (EApp (EVar "flagValue") (ELit (LString "--paths-from"))) (EVar "a"))) (fa "paths" (EBinOp "++" (EFieldAccess (EVar "a") "positionals") (EFieldAccess (EVar "a") "rest")))))))))
(DTypeSig false "reachRewriteErr" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "reachRewriteErr" ((PVar "msg")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--registry")))) (ELit (LString "medaka gate reach: --registry needs a path")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--root")))) (ELit (LString "medaka gate reach: --root needs a path")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--paths-from")))) (ELit (LString "medaka gate reach: --paths-from needs a path")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "msg")) (ELit (LInt 1)))) (EVar "msg")) (ELit (LString "; use `--` before a path starting with '-')"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "nonBlankPaths" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nonBlankPaths" ((PVar "xs")) (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EVar "xs")))
(DTypeSig false "reachPaths" (TyFun (TyCon "ReachArgs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachPaths" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "pathsFrom") (arm (PCon "None") () (EFieldAccess (EVar "a") "paths")) (arm (PCon "Some" (PVar "f")) () (EMatch (EApp (EVar "readFile") (EVar "f")) (arm (PCon "Err" (PVar "m")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate reach: cannot read ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "f")) (EVar "m")))) (ELit (LString ") — failing open to every project"))))) (DoExpr (EListLit)))) (arm (PCon "Ok" (PVar "src")) () (EBinOp "++" (EFieldAccess (EVar "a") "paths") (EApp (EVar "nonBlankPaths") (EApp (EVar "splitNl") (EVar "src")))))))))
(DTypeSig false "reachRoot" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "reachRoot" ((PCon "Some" (PVar "p"))) (EVar "p"))
(DFunDef false "reachRoot" ((PCon "None")) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))
(DTypeSig false "reachCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reachCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "parseReachArgs") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EBlock (DoLet false false (PVar "rpath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "rpath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "reach"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate reach: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "gates")) () (EBlock (DoLet false false (PVar "univ") (EApp (EVar "projectUniverse") (EVar "gates"))) (DoLet false false (PVar "paths") (EApp (EVar "reachPaths") (EVar "a"))) (DoLet false false (PVar "ces") (EApp (EApp (EVar "corpusProjectEdges") (EVar "univ")) (EVar "gates"))) (DoLet false false (PVar "deps") (EApp (EApp (EApp (EVar "projectDepEdges") (EApp (EVar "reachRoot") (EFieldAccess (EVar "a") "root"))) (EVar "univ")) (EVar "univ"))) (DoLet false false (PVar "sel") (EApp (EApp (EApp (EApp (EVar "reachProjects") (EVar "univ")) (EVar "deps")) (EVar "ces")) (EVar "paths"))) (DoExpr (EIf (EFieldAccess (EVar "a") "json") (EApp (EVar "putStr") (EApp (EApp (EApp (EVar "reachJson") (EApp (EVar "reachIsFailOpen") (EVar "paths"))) (EVar "paths")) (EVar "sel"))) (EApp (EVar "putStr") (EApp (EVar "renderProjects") (EVar "sel")))))))))))))))
(DTypeSig false "ciWorkflowRel" (TyCon "String"))
(DFunDef false "ciWorkflowRel" () (ELit (LString ".github/workflows/ci.yml")))
(DTypeSig false "ciMatrixBegin" (TyCon "String"))
(DFunDef false "ciMatrixBegin" () (ELit (LString "          # GENERATED:BEGIN gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND.")))
(DTypeSig false "ciMatrixEnd" (TyCon "String"))
(DFunDef false "ciMatrixEnd" () (ELit (LString "          # GENERATED:END gates-matrix")))
(DTypeSig false "ciEarlyBegin" (TyCon "String"))
(DFunDef false "ciEarlyBegin" () (ELit (LString "          # GENERATED:BEGIN early-gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND.")))
(DTypeSig false "ciEarlyEnd" (TyCon "String"))
(DFunDef false "ciEarlyEnd" () (ELit (LString "          # GENERATED:END early-gates-matrix")))
(DTypeSig false "ciProseLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ciProseLine" ((PLit (LString ""))) (ELit (LString "            #")))
(DFunDef false "ciProseLine" ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "            # ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))))
(DTypeSig false "dropTrailBlank" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropTrailBlank" ((PList)) (EListLit))
(DFunDef false "dropTrailBlank" ((PCons (PVar "x") (PList))) (EIf (EBinOp "==" (EVar "x") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "dropTrailBlank" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EApp (EVar "dropTrailBlank") (EVar "xs"))))
(DTypeSig false "ciQuotedNames" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String")))
(DFunDef false "ciQuotedNames" ((PList)) (ELit (LString "")))
(DFunDef false "ciQuotedNames" ((PCons (PVar "g") (PList))) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "'"))))
(DFunDef false "ciQuotedNames" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "' "))) (EApp (EVar "$core.display") (EApp (EVar "ciQuotedNames") (EVar "gs")))) (ELit (LString ""))))
(DTypeSig false "ciShardGates" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "Gate")))))
(DFunDef false "ciShardGates" ((PVar "nm") (PVar "gs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EAnnot (EVar "g") (TyCon "Gate")) "shard") (EVar "nm")))) (EVar "gs")))
(DTypeSig false "ciOptLine" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciOptLine" (PWild (PCon "False")) (EListLit))
(DFunDef false "ciOptLine" ((PVar "key") (PCon "True")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "            ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": \"1\"")))))
(DTypeSig false "ciRowLines" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Shard") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ciRowLines" ((PVar "rowGates") (PVar "prose") (PVar "sh")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "          - name: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "")))) (EApp (EApp (EVar "map") (EVar "ciProseLine")) (EVar "prose"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "            pattern: \"")) (EApp (EVar "$core.display") (EApp (EVar "ciQuotedNames") (EVar "rowGates")))) (ELit (LString "\""))))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "full_cores"))) (EFieldAccess (EVar "sh") "fullCores"))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "wasm_arm"))) (EFieldAccess (EVar "sh") "wasmArm"))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "oracle_job"))) (EFieldAccess (EVar "sh") "oracleJob"))))
(DTypeSig false "ciOneRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Shard") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ciOneRow" ((PVar "root") (PVar "gates") (PVar "sh")) (EMatch (EApp (EApp (EVar "ciShardGates") (EFieldAccess (EVar "sh") "name")) (EVar "gates")) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: shard '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "' has no gates in the registry — a row with an empty pattern fails its own shard in CI"))))) (arm (PVar "rowGates") () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "sh") "rationale"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: shard '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "': cannot read rationale "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "rationale"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "sh") "rationale"))) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ciRowLines") (EVar "rowGates")) (EApp (EVar "dropTrailBlank") (EApp (EVar "splitNl") (EVar "src")))) (EVar "sh"))))))))
(DTypeSig false "ciRowsLoop" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "ciRowsLoop" ((PVar "root") (PVar "gates") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverseL") (EVar "acc")))) (clause ((PCons (PVar "sh") (PVar "shs")) (PVar "acc")) (EMatch (EApp (EApp (EApp (EVar "ciOneRow") (EVar "root")) (EVar "gates")) (EVar "sh")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "ls")) () (EApp (EApp (EVar "go") (EVar "shs")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "ls")) (EVar "acc")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "ciWaits" (TyFun (TyCon "Shard") (TyCon "Bool")))
(DFunDef false "ciWaits" ((PVar "sh")) (EFieldAccess (EVar "sh") "oracleJob"))
(DTypeSig false "ciKnownShard" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ciKnownShard" (PWild (PLit (LString "other-job"))) (EVar "True"))
(DFunDef false "ciKnownShard" ((PList) PWild) (EVar "False"))
(DFunDef false "ciKnownShard" ((PCons (PVar "sh") (PVar "shs")) (PVar "nm")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "sh") "name") (EVar "nm")) (EApp (EApp (EVar "ciKnownShard") (EVar "shs")) (EVar "nm"))))
(DTypeSig false "ciUnknownShards" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciUnknownShards" (PWild (PList)) (EListLit))
(DFunDef false "ciUnknownShards" ((PVar "shs") (PCons (PVar "g") (PVar "gs"))) (EIf (EApp (EApp (EVar "ciKnownShard") (EVar "shs")) (EFieldAccess (EVar "g") "shard")) (EApp (EApp (EVar "ciUnknownShards") (EVar "shs")) (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString " (shard '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "shard"))) (ELit (LString "')"))) (EApp (EApp (EVar "ciUnknownShards") (EVar "shs")) (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciCountLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "ciCountLine" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "ciCountLine" ((PVar "want") (PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (EVar "want")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "ciCountLine") (EVar "want")) (EVar "ls"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "ciCountLine") (EVar "want")) (EVar "ls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciIndexOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "ciIndexOf" (PWild (PList) PWild) (EUnOp "-" (ELit (LInt 1))))
(DFunDef false "ciIndexOf" ((PVar "want") (PCons (PVar "l") (PVar "ls")) (PVar "i")) (EIf (EBinOp "==" (EVar "l") (EVar "want")) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "want")) (EVar "ls")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciAfterEnd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciAfterEnd" (PWild (PList)) (EListLit))
(DFunDef false "ciAfterEnd" ((PVar "end") (PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (EVar "end")) (EBinOp "::" (EVar "l") (EVar "ls")) (EIf (EVar "otherwise") (EApp (EApp (EVar "ciAfterEnd") (EVar "end")) (EVar "ls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciSpliceGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ciSpliceGo" ((PVar "begin") (PVar "end") (PVar "gen") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (EVar "begin")) (EBinOp "::" (EVar "l") (EBinOp "++" (EVar "gen") (EApp (EApp (EVar "ciAfterEnd") (EVar "end")) (EVar "ls")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "l") (EApp (EVar "go") (EVar "ls"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ciSpliceRegion" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ciSpliceRegion" ((PVar "begin") (PVar "end") (PVar "gen") (PVar "src")) (EIf (EBinOp "/=" (EApp (EApp (EVar "ciCountLine") (EVar "begin")) (EVar "src")) (ELit (LInt 1))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " must contain exactly one BEGIN marker line (found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "ciCountLine") (EVar "begin")) (EVar "src"))))) (ELit (LString "):\n"))) (EApp (EVar "$core.display") (EVar "begin"))) (ELit (LString "")))) (EIf (EBinOp "/=" (EApp (EApp (EVar "ciCountLine") (EVar "end")) (EVar "src")) (ELit (LInt 1))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " must contain exactly one END marker line (found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "ciCountLine") (EVar "end")) (EVar "src"))))) (ELit (LString "):\n"))) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString "")))) (EIf (EBinOp "<" (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "end")) (EVar "src")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "begin")) (EVar "src")) (ELit (LInt 0)))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString ": the END marker precedes the BEGIN marker")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "ciSpliceGo") (EVar "begin")) (EVar "end")) (EVar "gen")) (EVar "src"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "ciSplice" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ciSplice" ((PVar "late") (PVar "early") (PVar "src")) (EIf (EApp (EVar "isEmptyStrs") (EVar "late")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: no [[shard]] row has oracle_job = true, so the `gates` job of ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " would have an empty matrix")))) (EIf (EBinOp "&&" (EApp (EVar "isEmptyStrs") (EVar "early")) (EApp (EVar "not") (EApp (EVar "ciHasEarlyRegion") (EVar "src")))) (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciMatrixBegin")) (EVar "ciMatrixEnd")) (EVar "late")) (EVar "src")) (EIf (EApp (EVar "isEmptyStrs") (EVar "early")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: no [[shard]] row has oracle_job = false, so the `gates-early` job of ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " would have an empty matrix")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciMatrixBegin")) (EVar "ciMatrixEnd")) (EVar "late")) (EVar "src"))) (ELam ((PVar "out")) (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciEarlyBegin")) (EVar "ciEarlyEnd")) (EVar "early")) (EVar "out")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "ciHasEarlyRegion" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "ciHasEarlyRegion" ((PVar "src")) (EBinOp "||" (EBinOp ">" (EApp (EApp (EVar "ciCountLine") (EVar "ciEarlyBegin")) (EVar "src")) (ELit (LInt 0))) (EBinOp ">" (EApp (EApp (EVar "ciCountLine") (EVar "ciEarlyEnd")) (EVar "src")) (ELit (LInt 0)))))
(DData Private "CiArgs" () ((variant "CiArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "workflow" (TyApp (TyCon "Option") (TyCon "String"))) (field "check" (TyCon "Bool"))))) ())
(DTypeSig false "parseCiArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CiArgs") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "CiArgs")))))
(DFunDef false "parseCiArgs" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc")))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--registry")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "registry" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--registry")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate ci: --registry needs a path"))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--workflow")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "workflow" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--workflow")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate ci: --workflow needs a path"))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--check")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "check" (EVar "True"))))))
(DFunDef false "parseCiArgs" ((PCons (PVar "a") PWild) PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: unexpected argument: ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))
(DTypeSig false "ciWorkflowPath" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ciWorkflowPath" ((PCon "Some" (PVar "p")) PWild) (EVar "p"))
(DFunDef false "ciWorkflowPath" ((PCon "None") (PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "ciWorkflowRel")))
(DTypeSig false "ciNewText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "ciNewText" ((PVar "root") (PVar "regPath") (PVar "regSrc") (PVar "wfSrc")) (EMatch (EApp (EVar "parseRegistry") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EVar "parseShards") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "shs")) () (EMatch (EApp (EApp (EVar "ciUnknownShards") (EVar "shs")) (EVar "gates")) (arm (PList) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ciRowsLoop") (EVar "root")) (EVar "gates")) (EApp (EApp (EVar "filterList") (EVar "ciWaits")) (EVar "shs"))) (EListLit))) (ELam ((PVar "late")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ciRowsLoop") (EVar "root")) (EVar "gates")) (EApp (EApp (EVar "filterList") (ELam ((PVar "sh")) (EApp (EVar "not") (EApp (EVar "ciWaits") (EVar "sh"))))) (EVar "shs"))) (EListLit))) (ELam ((PVar "early")) (EApp (EApp (EVar "map") (EVar "joinNl")) (EApp (EApp (EApp (EVar "ciSplice") (EVar "late")) (EVar "early")) (EApp (EVar "splitNl") (EVar "wfSrc"))))))))) (arm (PVar "bad") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": gate(s) name a shard with no [[shard]] row: "))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "bad")))) (ELit (LString "")))))))))))
(DTypeSig false "ciWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "ciWrite" ((PVar "wfPath") (PVar "wfSrc") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (EVar "wfSrc")) (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString " already up to date\n")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "writeFile") (EVar "wfPath")) (EVar "out")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: cannot write ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "wfPath")) (EVar "m")))) (ELit (LString "")))))) (arm (PCon "Ok" PWild) () (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: regenerated the gates matrix in ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString "\n")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciDiffAt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "ciDiffAt" ((PList) (PList) PWild) (ELit (LString "  (the two texts differ only in trailing newline)")))
(DFunDef false "ciDiffAt" ((PList) (PCons (PVar "g") PWild) (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   <end of file>\n    generated: "))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))))
(DFunDef false "ciDiffAt" ((PCons (PVar "d") PWild) (PList) (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "\n    generated: <end of file>"))))
(DFunDef false "ciDiffAt" ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "g") (PVar "gs")) (PVar "n")) (EIf (EBinOp "==" (EVar "d") (EVar "g")) (EApp (EApp (EApp (EVar "ciDiffAt") (EVar "ds")) (EVar "gs")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "\n    generated: "))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciCheckResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ciCheckResult" ((PVar "wfPath") (PVar "wfSrc") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (EVar "wfSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString " already up to date\n")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": the generated gates-matrix region does not\n"))) (ELit (LString "match what test/gates.toml generates.  First difference:\n")) (EApp (EApp (EApp (EVar "ciDiffAt") (EApp (EVar "splitNl") (EVar "wfSrc"))) (EApp (EVar "splitNl") (EVar "out"))) (ELit (LInt 1))) (ELit (LString "\nRun 'make gen-ci' and commit the result.\n"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "ciCmdBody" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parseCiArgs") (EVar "argv")) (ERecordCreate "CiArgs" ((fa "registry" (EVar "None")) (fa "workflow" (EVar "None")) (fa "check" (EVar "False"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoLet false false (PVar "wfPath") (EApp (EApp (EVar "ciWorkflowPath") (EFieldAccess (EVar "a") "workflow")) (EVar "root"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "regPath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "ci"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "regSrc")) () (EMatch (EApp (EVar "readFile") (EVar "wfPath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: cannot read ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "wfPath")) (EVar "m")))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "wfSrc")) () (EMatch (EApp (EApp (EApp (EApp (EVar "ciNewText") (EVar "root")) (EVar "regPath")) (EVar "regSrc")) (EVar "wfSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "out")) () (EIf (EFieldAccess (EVar "a") "check") (EApp (EVar "emit") (EApp (EApp (EApp (EVar "ciCheckResult") (EVar "wfPath")) (EVar "wfSrc")) (EVar "out"))) (EApp (EApp (EApp (EVar "ciWrite") (EVar "wfPath")) (EVar "wfSrc")) (EVar "out"))))))))))))))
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
(DTypeSig false "balWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "balWrite" ((PVar "regPath") (PVar "regSrc") (PVar "out") (PVar "head")) (EIf (EBinOp "==" (EVar "out") (EVar "regSrc")) (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString " already balanced — no shard assignment changed\n")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "writeFile") (EVar "regPath")) (EVar "out")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: cannot write "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "regPath")) (EVar "m")))) (ELit (LString "")))))) (arm (PCon "Ok" PWild) () (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: rewrote the shard assignments in "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString "\n")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCheckResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "balCheckResult" ((PVar "regPath") (PVar "regSrc") (PVar "out") (PVar "head")) (EIf (EBinOp "==" (EVar "out") (EVar "regSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString " already balanced\n")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EVar "head") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": the committed shard assignment is not the\n"))) (ELit (LString "one the balancer derives from test/gate_cost_baseline.json.  A `shard` field\n")) (ELit (LString "is DERIVED DATA (#2178): it is not hand-editable, and a hand edit that keeps\n")) (ELit (LString "ci.yml self-consistent is exactly what this check exists to catch.  First\n")) (ELit (LString "differing line:\n")) (EApp (EApp (EApp (EVar "ciDiffAt") (EApp (EVar "splitNl") (EVar "regSrc"))) (EApp (EVar "splitNl") (EVar "out"))) (ELit (LInt 1))) (ELit (LString "\nRun 'medaka gate balance' then 'make gen-ci', and commit both.\n"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "balCmdBody" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parseBalArgs") (EVar "argv")) (ERecordCreate "BalArgs" ((fa "registry" (EVar "None")) (fa "baseline" (EVar "None")) (fa "check" (EVar "False"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoLet false false (PVar "basePath") (EApp (EApp (EVar "balBaselinePath") (EFieldAccess (EVar "a") "baseline")) (EVar "root"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "regPath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "balance"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "regSrc")) () (EMatch (EApp (EVar "readFile") (EVar "basePath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: cannot read cost baseline ")) (EApp (EVar "$core.display") (EVar "basePath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "basePath")) (EVar "m")))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "baseSrc")) () (EBlock (DoLet false false (PVar "orcs") (EApp (EApp (EVar "balGateOracles") (EVar "root")) (EVar "regSrc"))) (DoLet false false (PVar "known") (EApp (EVar "knownOracles") (EVar "root"))) (DoLet false false (PVar "mc") (EApp (EVar "multicallOracles") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "balNewText") (EVar "regPath")) (EVar "regSrc")) (EVar "baseSrc")) (EVar "orcs")) (EVar "known")) (EVar "mc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PTuple (PVar "head") (PVar "out"))) () (EIf (EFieldAccess (EVar "a") "check") (EApp (EVar "emit") (EApp (EApp (EApp (EApp (EVar "balCheckResult") (EVar "regPath")) (EVar "regSrc")) (EVar "out")) (EVar "head"))) (EApp (EApp (EApp (EApp (EVar "balWrite") (EVar "regPath")) (EVar "regSrc")) (EVar "out")) (EVar "head"))))))))))))))))
(DData Private "BudgetArgs" () ((variant "BudgetArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "baseline" (TyApp (TyCon "Option") (TyCon "String"))) (field "commitMessage" (TyCon "String"))))) ())
(DTypeSig false "budgetArgSpec" (TyCon "ArgSpec"))
(DFunDef false "budgetArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate budget"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--baseline")))) (ELit (LString "PATH"))) (ELit (LString "override the cost baseline path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--commit-message")))) (ELit (LString "TEXT"))) (ELit (LString "commit message to scan for a Gate-Budget-Override trailer")))))))
(DTypeSig false "budgetMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "budgetMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate budget: --registry needs a path"))) (ETuple (ELit (LString "--baseline")) (ELit (LString "medaka gate budget: --baseline needs a path"))) (ETuple (ELit (LString "--commit-message")) (ELit (LString "medaka gate budget: --commit-message needs a value")))))
(DTypeSig false "budgetCommitMessage" (TyFun (TyCon "Args") (TyCon "String")))
(DFunDef false "budgetCommitMessage" ((PVar "a")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "flagValue") (ELit (LString "--commit-message"))) (EVar "a"))))
(DTypeSig false "parseBudgetArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BudgetArgs"))))
(DFunDef false "parseBudgetArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "budgetArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "budgetArgSpec")) (EVar "budgetMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "BudgetArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "baseline" (EApp (EApp (EVar "flagValue") (ELit (LString "--baseline"))) (EVar "a"))) (fa "commitMessage" (EApp (EVar "budgetCommitMessage") (EVar "a"))))))) (arm (PCons (PVar "p") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "unknownFlagMessage") (EVar "budgetArgSpec")) (EVar "p"))))))))
(DTypeSig false "budgetCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "budgetCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "parseBudgetArgs") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoLet false false (PVar "basePath") (EApp (EApp (EVar "balBaselinePath") (EFieldAccess (EVar "a") "baseline")) (EVar "root"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "regPath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "budget"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "regSrc")) () (EMatch (EApp (EVar "readFile") (EVar "basePath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: cannot read cost baseline ")) (EApp (EVar "$core.display") (EVar "basePath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "basePath")) (EVar "m")))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "baseSrc")) () (EApp (EVar "emit") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "budgetOutput") (EVar "regPath")) (EVar "regSrc")) (EVar "baseSrc")) (EApp (EApp (EVar "balGateOracles") (EVar "root")) (EVar "regSrc"))) (EApp (EVar "knownOracles") (EVar "root"))) (EApp (EVar "multicallOracles") (EVar "root"))) (EFieldAccess (EVar "a") "commitMessage"))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "hostTextAt" false) (mem "dirOf" false) (mem "baseOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "render" false) (mem "parse" false "parseJson") (mem "get" false "jsonGet") (mem "asInt" false "jsonAsInt"))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "defaultMedakaRoot" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "entrySearchRoots" false) (mem "findProjectRootOrSelf" false) (mem "moduleFileOf" false) (mem "readDeps" false))))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("int") ((mem "parse" false "parseInt"))))
(DUse false (UseGroup ("list") ((mem "isSortedBy" false) (mem "reverse" false))))
(DUse false (UseGroup ("path") ((mem "normalize" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("temp") ((mem "createDirIn" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "Trailing" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withTrailing" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false) (mem "unknownFlagMessage" false) (mem "missingValueMessage" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "Shard" false) (mem "Selector" false) (mem "parseRegistry" false) (mem "parseShards" false) (mem "globMatch" false) (mem "parseSelector" false) (mem "tierPartOf" false) (mem "selectGates" false) (mem "renderJson" false) (mem "renderShardsJson" false) (mem "renderShards" false) (mem "renderNames" false) (mem "joinSpace" false))))
(DUse false (UseGroup ("tools" "gate_cost") ((mem "baselineKey" false))))
(DUse false (UseGroup ("tools" "gate_pack") ((mem "balNewText" false) (mem "balOtherJob" false) (mem "budgetOutput" false) (mem "timeoutFor" false))))
(DUse false (UseGroup ("tools" "gate_source") ((mem "charAtOr" false) (mem "importedModules" false) (mem "nativeRootMarkers" false) (mem "rootedPaths" false) (mem "shellRootMarkers" false) (mem "stripComments" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "anyList" false) (mem "contains" false) (mem "endsWith" false) (mem "escStr" false) (mem "filterList" false) (mem "joinNl" false) (mem "joinWith" false) (mem "listLen" false) (mem "parseDecChecked" false) (mem "reverseL" false) (mem "sortUniqS" false) (mem "splitNl" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "strContains") (mem "fromChars" false) (mem "split" false "strSplit") (mem "stripPrefix" false) (mem "trimAscii" false) (mem "words" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false) (mem "isDigit" false) (mem "isLowerAscii" false))))
(DTypeSig true "gateHelpText" (TyCon "String"))
(DFunDef false "gateHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka gate — Query the gate registry (test/gates.toml)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka gate list    [<selector>...] [--json] [--registry <path>]\n")) (ELit (LString "  medaka gate list    --shards [--json] [--registry <path>]\n")) (ELit (LString "  medaka gate run     [<selector>...] [--dry-run] [--json] [--report <path>]\n")) (ELit (LString "                      [--timeout <secs>] [--jobs <n>] [--no-stale-check]\n")) (ELit (LString "                      [--registry <path>]\n")) (ELit (LString "  medaka gate verify  [--registry <path>]\n")) (ELit (LString "  medaka gate explain <path> [--prose] [--registry <path>]\n")) (ELit (LString "  medaka gate reach   [<changed-path>...] [--paths-from <file>] [--json]\n")) (ELit (LString "                      [--registry <path>] [--root <path>]\n")) (ELit (LString "  medaka gate ci      [--check] [--registry <path>] [--workflow <path>]\n")) (ELit (LString "  medaka gate balance [--check] [--registry <path>] [--baseline <path>]\n")) (ELit (LString "  medaka gate budget  [--registry <path>] [--baseline <path>]\n")) (ELit (LString "                      [--commit-message <text>]\n")) (ELit (LString "\n")) (ELit (LString "Selectors (conjunction — a gate must match all of them):\n")) (ELit (LString "  name:<glob>      gate name, e.g. name:diff_compiler_*\n")) (ELit (LString "  area:<glob>      semantic area, e.g. area:backend\n")) (ELit (LString "  project:<glob>   owning project, e.g. project:sqlite\n")) (ELit (LString "  tier:<glob>      a RUN of this gate: merge | nightly | ondemand, optionally\n")) (ELit (LString "                   /<mode> (the invocation delta, e.g. nightly/PERF_DEEP=1).\n")) (ELit (LString "                   A gate can have several; the glob matches a whole token or\n")) (ELit (LString "                   its tier part, so tier:nightly selects every mode.\n")) (ELit (LString "  <glob>           sugar for name:<glob>\n")) (ELit (LString "\n")) (ELit (LString "A selector matching zero gates is an error, not an empty list.\n")) (ELit (LString "\n")) (ELit (LString "  --json             list: the registry entries as JSON.\n")) (ELit (LString "  --shards           list: the ci.yml `gates` matrix rows, not the gates.\n")) (ELit (LString "                     run: the machine-readable run report as JSON.\n")) (ELit (LString "  --registry <path>  read this registry instead of <MEDAKA_ROOT>/test/gates.toml\n")) (ELit (LString "\n")) (ELit (LString "`gate balance` only:\n")) (ELit (LString "  --check            derive the assignment in memory and report whether the\n")) (ELit (LString "                     committed one matches it; write nothing\n")) (ELit (LString "  --baseline <path>  read this cost baseline instead of\n")) (ELit (LString "                     <MEDAKA_ROOT>/test/gate_cost_baseline.json\n")) (ELit (LString "\n")) (ELit (LString "`gate balance` CHOOSES each gate's `shard` row from the registry's own\n")) (ELit (LString "constraints plus the measured cost baseline, and rewrites the `shard = \"...\"`\n")) (ELit (LString "lines in test/gates.toml in place. A full_cores row is CLOSED: its members\n")) (ELit (LString "are declared by that [[shard]] row's `pinned_gates` and checked in both\n")) (ELit (LString "directions, so they are neither packed nor hand-assignable. A gate needing\n")) (ELit (LString "wasm-tools/node only lands on a\n")) (ELit (LString "row with wasm_arm = true, and a gate reading an oracle the `oracles` job\n")) (ELit (LString "builds only on a row with oracle_job = true, which starts after that job.\n")) (ELit (LString "It refuses rather than pack from a missing cost,\n")) (ELit (LString "and fails when the assignment it would emit misses its pole/floor budget.\n")) (ELit (LString "\n")) (ELit (LString "`gate run` only:\n")) (ELit (LString "  --dry-run          print the resolved invocation plan; execute nothing\n")) (ELit (LString "  --report <path>    write the per-gate timing report (JSON) to <path>\n")) (ELit (LString "  --timeout <secs>   override the per-gate fuse (default by `cost`:\n")) (ELit (LString "                     cheap 300s, medium 900s, heavy 3600s)\n")) (ELit (LString "  --jobs <n>         ACCEPTED BUT IGNORED — this runner is sequential; the\n")) (ELit (LString "                     value is recorded in the report.  Medaka has no\n")) (ELit (LString "                     concurrency primitive (stdlib/runtime.mdk has no\n")) (ELit (LString "                     fork/waitpid) and runCommand blocks.\n")) (ELit (LString "  --no-stale-check   skip the stale-oracle refusal (as NO_STALE_CHECK=1 does;\n")) (ELit (LString "                     it is also skipped whenever CI is set, on purpose)\n")) (ELit (LString "\n")) (ELit (LString "`gate run` reports each gate's RAW exit code and never normalizes polarity:\n")) (ELit (LString "diff_compiler_must_fail is healthy when RED ([G-MUST-FAIL]).\n")) (ELit (LString "\n")) (ELit (LString "`gate verify` is the drift gate: text-only, no build. Checks every gate\n")) (ELit (LString "candidate (test/preflight.sh's own candidate universe) is enrolled or\n")) (ELit (LString "explicitly listed as a non-gate tool, every entry's run/oracles/corpus\n")) (ELit (LString "targets exist, every entry is reachable by a selector, no two entries\n")) (ELit (LString "share a `name`, every entry's `cost` and `tiers` are well formed, and\n")) (ELit (LString "every merge-tier entry names something it reads, and every entry names\n")) (ELit (LString "the files its gate can be seen to read.\n")) (ELit (LString "Exits nonzero on any violation. It checks the SHAPE of `tiers`, not\n")) (ELit (LString "whether it agrees with the workflows — that is\n")) (ELit (LString "test/diff_compiler_tier_drift.sh, which reads the workflow YAML.\n")) (ELit (LString "\n")) (ELit (LString "`gate ci` regenerates the marked GENERATED regions in\n")) (ELit (LString ".github/workflows/ci.yml — the matrix rows of the `gates` job and of\n")) (ELit (LString "the `gates-early` job, which does not wait for the oracles — from\n")) (ELit (LString "the registry's [[shard]] rows and every entry's `shard` field. Run it\n")) (ELit (LString "via `make gen-ci`.\n")) (ELit (LString "\n")) (ELit (LString "  --check            ci: compare only — compute the generated text and\n")) (ELit (LString "                     compare it IN MEMORY to the file on disk, writing\n")) (ELit (LString "                     nothing. Exit 0 when they agree, 1 with the first\n")) (ELit (LString "                     differing line when they do not. This is the drift\n")) (ELit (LString "                     check; regenerating first would heal an uncommitted\n")) (ELit (LString "                     hand-edit before any diff could see it, and diffing\n")) (ELit (LString "                     the whole file would also fire on an edit OUTSIDE\n")) (ELit (LString "                     the generated region.\n")) (ELit (LString "\n")) (ELit (LString "The named-gate steps in soundness/wasm are NOT\n")) (ELit (LString "generated — the registry cannot say which job runs which (see the\n")) (ELit (LString "`gate ci` section of compiler/tools/gate_cmd.mdk).\n")) (ELit (LString "\n")) (ELit (LString "`gate explain <path>` is the reverse lookup: which entries select a\n")) (ELit (LString "changed path, and why. Two layers, printed with preflight's own prefixes:\n")) (ELit (LString "the registry-level POLICY (FULL on a blast-radius path; UNMAPPED + FULL on\n")) (ELit (LString "an unmatched non-prose path; UNMAPPED alone on prose; INLANG on a test\n")) (ELit (LString "module of the compiler, which `make test` runs), then, on GATE lines, the\n")) (ELit (LString "entries whose `sources` globs, `corpus` directories, `run` file or\n")) (ELit (LString "`oracles` probe name the path. A glob starting with `*`, `compiler/*` or\n")) (ELit (LString "`test/*` is whole-tree: it selects its gate, but the path stays UNMAPPED\n")) (ELit (LString "without another reason. A gate no pull request runs is on a NIGHTLY line.\n")) (ELit (LString "A bare token that is also a field value (name/area/project/tier/run) gets\n")) (ELit (LString "TOKEN lines.\n")) (ELit (LString "\n")) (ELit (LString "`gate explain --prose <path>` prints ONLY layer 1b's verdict, `PROSE` or\n")) (ELit (LString "`NONDOC`, and reads no registry. It exists so that\n")) (ELit (LString "test/diff_compiler_prose_classifier.sh can diff this classifier against\n")) (ELit (LString "the one .github/workflows/ci.yml's `detect` job runs (#2200).\n")) (ELit (LString "\n")) (ELit (LString "`gate reach <changed-path>...` is the project scoping of a pull request\n")) (ELit (LString "run and a merge-queue entry (#2179): which projects must run their gates\n")) (ELit (LString "for a diff touching those paths. A path under <project>/ selects that\n")) (ELit (LString "project, plus every project whose medaka.toml [dependencies] reaches it,\n")) (ELit (LString "plus the owning project of every gate whose `corpus` names a selected\n")) (ELit (LString "project. Any other path selects `compiler` and no library project. An\n")) (ELit (LString "empty list, an empty or absolute path, and a path that decides the\n")) (ELit (LString "scoping (.github/, test/gates.toml, test/preflight.sh) FAIL OPEN to every\n")) (ELit (LString "project.\n")) (ELit (LString "\n")) (ELit (LString "`gate budget` is #2180's governor: text-only, no build. Reds when (a) a\n")) (ELit (LString "schedulable gate has no cost baseline entry, (b) a gate's measured cost\n")) (ELit (LString "has eaten into the tolerance-adjusted timeout its declared `cost` class\n")) (ELit (LString "implies, (c) the projected pole/floor (the same number `gate balance\n")) (ELit (LString "--check` derives) exceeds S-4's budget, or (d) a baseline row names no\n")) (ELit (LString "gate the registry currently declares. Any violation may be accepted on\n")) (ELit (LString "purpose with a `Gate-Budget-Override: <token>` trailer on the commit\n")) (ELit (LString "message (there is no PR body in a merge_group run) — the failing gate\n")) (ELit (LString "prints the exact trailer to paste.\n")) (ELit (LString "\n")) (ELit (LString "  --commit-message <text>  budget: the commit message to scan for\n")) (ELit (LString "                     `Gate-Budget-Override:` trailers. Omit for none.\n")))))
(DData Private "ListArgs" () ((variant "ListArgs" (ConNamed (field "json" (TyCon "Bool")) (field "shards" (TyCon "Bool")) (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "selectors" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "missingValueOverride" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "missingValueOverride" ((PVar "sp") (PVar "xs0") (PVar "msg")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "msg")) (clause ((PCons (PTuple (PVar "flg") (PVar "custom")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "sp")) (EVar "flg"))) (EVar "custom") (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "listArgSpec" (TyCon "ArgSpec"))
(DFunDef false "listArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate list"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit machine-readable JSON"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--shards")))) (ELit (LString "print each entry's shard placement"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path")))))))
(DTypeSig false "listMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "listMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate list: --registry needs a path")))))
(DTypeSig false "parseListArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ListArgs"))))
(DFunDef false "parseListArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "listArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "listArgSpec")) (EVar "listMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (ERecordCreate "ListArgs" ((fa "json" (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (fa "shards" (EApp (EApp (EVar "flag") (ELit (LString "--shards"))) (EVar "a"))) (fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "selectors" (EFieldAccess (EVar "a") "positionals"))))))))
(DTypeSig false "parseSelectors" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Selector")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Selector"))))))
(DFunDef false "parseSelectors" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseSels") (EVar "acc")) (EListLit))))
(DFunDef false "parseSelectors" ((PCons (PVar "t") (PVar "ts")) (PVar "acc")) (EMatch (EApp (EVar "parseSelector") (EVar "t")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "s")) () (EApp (EApp (EVar "parseSelectors") (EVar "ts")) (EBinOp "::" (EVar "s") (EVar "acc"))))))
(DTypeSig false "reverseSels" (TyFun (TyApp (TyCon "List") (TyCon "Selector")) (TyFun (TyApp (TyCon "List") (TyCon "Selector")) (TyApp (TyCon "List") (TyCon "Selector")))))
(DFunDef false "reverseSels" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseSels" ((PCons (PVar "s") (PVar "ss")) (PVar "acc")) (EApp (EApp (EVar "reverseSels") (EVar "ss")) (EBinOp "::" (EVar "s") (EVar "acc"))))
(DTypeSig false "registryPath" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "registryPath" ((PCon "Some" (PVar "p"))) (EVar "p"))
(DFunDef false "registryPath" ((PCon "None")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test")))) (ELit (LString "gates.toml"))))))
(DTypeSig false "registryReadError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "registryReadError" ((PVar "verb") (PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": cannot read registry: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "m")))) (ELit (LString ""))))
(DTypeSig false "listOutput" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "listOutput" ((PVar "argv")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseListArgs") (EVar "argv"))) (ELam ((PVar "a")) (EMatch (EApp (EApp (EVar "parseSelectors") (EFieldAccess (EVar "a") "selectors")) (EListLit)) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "sels")) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "list"))) (EVar "m")))) (arm (PCon "Ok" (PVar "src")) () (EIf (EFieldAccess (EVar "a") "shards") (EApp (EApp (EApp (EVar "shardsOutput") (EFieldAccess (EVar "a") "json")) (EFieldAccess (EVar "a") "selectors")) (EVar "src")) (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EApp (EApp (EApp (EApp (EVar "selectionOutput") (EFieldAccess (EVar "a") "json")) (EFieldAccess (EVar "a") "selectors")) (EApp (EApp (EVar "selectGates") (EVar "sels")) (EVar "gates"))) (EVar "path"))))))))))))))
(DTypeSig false "shardsOutput" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "shardsOutput" ((PVar "isJson") (PVar "tokens") (PVar "src")) (EIf (EApp (EVar "not") (EApp (EVar "isEmptyStrs") (EVar "tokens"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: --shards takes no selectors (got: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString ")")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "parseShards") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "shs")) () (EIf (EVar "isJson") (EApp (EVar "Ok") (EBinOp "++" (EApp (EVar "renderShardsJson") (EVar "shs")) (ELit (LString "\n")))) (EApp (EVar "Ok") (EApp (EVar "renderShards") (EVar "shs")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "selectionOutput" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "selectionOutput" (PWild (PVar "tokens") (PList) (PVar "path")) (EIf (EApp (EVar "isEmptyStrs") (EVar "tokens")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " contains no gates")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate list: no gates match: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "selectionOutput" ((PVar "isJson") PWild (PCons (PVar "g") (PVar "gs")) PWild) (EIf (EVar "isJson") (EApp (EVar "Ok") (EBinOp "++" (EApp (EVar "renderJson") (EBinOp "::" (EVar "g") (EVar "gs"))) (ELit (LString "\n")))) (EApp (EVar "Ok") (EApp (EVar "renderNames") (EBinOp "::" (EVar "g") (EVar "gs"))))))
(DTypeSig false "emit" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emit" ((PCon "Err" (PVar "msg"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1))))))
(DFunDef false "emit" ((PCon "Ok" (PVar "out"))) (EApp (EVar "putStr") (EVar "out")))
(DTypeSig false "isEmptyStrs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isEmptyStrs" ((PList)) (EVar "True"))
(DFunDef false "isEmptyStrs" (PWild) (EVar "False"))
(DTypeSig true "runGateCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runGateCmd" ((PList)) (EApp (EVar "emit") (EApp (EVar "Err") (ELit (LString "usage: medaka gate <list|run|verify|explain|reach|ci|balance|budget> [<selector>...] [--json]")))))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "list")) (PVar "rest"))) (EApp (EVar "emit") (EApp (EVar "listOutput") (EVar "rest"))))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "run")) (PVar "rest"))) (EApp (EVar "runRunCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "verify")) (PVar "rest"))) (EApp (EVar "verifyCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "explain")) (PVar "rest"))) (EApp (EVar "explainCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "reach")) (PVar "rest"))) (EApp (EVar "reachCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "ci")) (PVar "rest"))) (EApp (EVar "ciCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "balance")) (PVar "rest"))) (EApp (EVar "balCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PLit (LString "budget")) (PVar "rest"))) (EApp (EVar "budgetCmdBody") (EVar "rest")))
(DFunDef false "runGateCmd" ((PCons (PVar "sub") PWild)) (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate: unknown subcommand '")) (EApp (EVar "$core.display") (EMethodRef "sub"))) (ELit (LString "' (expected: list, run, verify, explain, reach, ci, balance, budget)"))))))
(DData Public "GateResult" () ((variant "GateResult" (ConNamed (field "name" (TyCon "String")) (field "script" (TyCon "String")) (field "shell" (TyCon "String")) (field "exitCode" (TyCon "Int")) (field "timedOut" (TyCon "Bool")) (field "spawnError" (TyCon "String")) (field "seconds" (TyCon "Float")) (field "out" (TyCon "String")) (field "err" (TyCon "String")) (field "vacuous" (TyCon "Bool"))))) ())
(DData Private "RunEnv" () ((variant "RunEnv" (ConNamed (field "root" (TyCon "String")) (field "medaka" (TyCon "String")) (field "emitter" (TyCon "String")) (field "scratchRoot" (TyCon "String")) (field "timeoutOverride" (TyCon "Int"))))) ())
(DTypeSig false "scratchRootOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "scratchRootOf" (PWild) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "t") (ELit (LString ""))) (EBinOp "/=" (EApp (EVar "stripSlash") (EVar "t")) (ELit (LString "/tmp")))) (EVar "t") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (ELit (LString "/var/tmp/medaka-scratch")))))))
(DTypeSig false "stripSlash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripSlash" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "/")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "makeGateScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeGateScratch" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EVar "root")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "createDirIn") (EVar "root"))))))))
(DTypeSig false "cleanupScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "cleanupScratch" ((PVar "dir")) (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the gate's scratch tree after the run; a leftover temp tree is harmless"))) (EApp (EApp (EVar "runCommand") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (EVar "dir")))))
(DTypeSig false "hasSourceExt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasSourceExt" ((PVar "p")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".c"))) (EVar "p"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".h"))) (EVar "p"))))
(DTypeSig false "newestMtimeIn" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Float")))))
(DFunDef false "newestMtimeIn" ((PVar "path") (PVar "acc")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "acc")) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild (PVar "mt"))) () (EIf (EVar "isDir") (EMatch (EApp (EVar "listDir") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "acc")) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EVar "newestMtimeEntries") (EVar "path")) (EVar "names")) (EVar "acc")))) (EIf (EBinOp "&&" (EApp (EVar "hasSourceExt") (EVar "path")) (EBinOp ">" (EVar "mt") (EVar "acc"))) (EVar "mt") (EVar "acc"))))))
(DTypeSig false "newestMtimeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Float"))))))
(DFunDef false "newestMtimeEntries" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "newestMtimeEntries" ((PVar "dir") (PCons (PVar "n") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "newestMtimeEntries") (EVar "dir")) (EVar "rest")) (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (EVar "acc"))))
(DTypeSig false "newestSourceMtime" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "newestSourceMtime" ((PVar "root")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/compiler")))) (ELit (LFloat 0.0)))) (DoLet false false (PVar "b") (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/stdlib")))) (EVar "a"))) (DoExpr (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/runtime")))) (EVar "b")))))
(DTypeSig false "selectedOracles" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "selectedOracles" ((PList)) (EListLit))
(DFunDef false "selectedOracles" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EFieldAccess (EVar "g") "oracles") (EApp (EVar "selectedOracles") (EVar "gs"))))
(DTypeSig false "binTokenPrefix" (TyCon "String"))
(DFunDef false "binTokenPrefix" () (ELit (LString "test/bin/")))
(DTypeSig false "stripBinPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripBinPrefix" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (EVar "binTokenPrefix")) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "binTokenPrefix"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "s")))
(DTypeSig false "scrapedOraclesIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scrapedOraclesIn" ((PVar "scriptPath")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "grep"))) (EListLit (ELit (LString "-ohE")) (ELit (LString "test/bin/[a-z_0-9]+")) (EVar "scriptPath"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EApp (EMethodRef "map") (EVar "stripBinPrefix")) (EApp (EApp (EVar "filterList") (EVar "nonBlankLine")) (EApp (EVar "splitNl") (EVar "out")))))))
(DTypeSig false "nonBlankLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nonBlankLine" ((PVar "s")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "s")) (ELit (LString ""))))
(DTypeSig false "scrapedOracles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "scrapedOracles" (PWild (PList)) (EListLit))
(DFunDef false "scrapedOracles" ((PVar "root") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EVar "scrapedOraclesIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (EApp (EApp (EVar "scrapedOracles") (EVar "root")) (EVar "gs"))))
(DTypeSig false "balGateOracles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "balGateOracles" ((PVar "root") (PVar "regSrc")) (EMatch (EApp (EVar "parseRegistry") (EVar "regSrc")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "gates")) () (EApp (EApp (EVar "balScrapeEach") (EVar "root")) (EVar "gates")))))
(DTypeSig false "balScrapeEach" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "balScrapeEach" (PWild (PList)) (EListLit))
(DFunDef false "balScrapeEach" ((PVar "root") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EVar "balScrapeEach") (EVar "root")) (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EFieldAccess (EVar "g") "name") (EApp (EVar "sortUniqS") (EApp (EVar "scrapedOraclesIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))))) (EApp (EApp (EVar "balScrapeEach") (EVar "root")) (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "staleOf" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "staleOf" (PWild PWild (PList)) (EListLit))
(DFunDef false "staleOf" ((PVar "root") (PVar "newest") (PCons (PVar "o") (PVar "os"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "staleOf") (EVar "root")) (EVar "newest")) (EVar "os"))) (DoExpr (EMatch (EApp (EVar "statFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/test/bin/"))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (EVar "rest")) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "mt"))) () (EIf (EBinOp "<" (EVar "mt") (EVar "newest")) (EBinOp "::" (EVar "o") (EVar "rest")) (EVar "rest")))))))
(DTypeSig false "indentedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "indentedNames" ((PList)) (EListLit))
(DFunDef false "indentedNames" ((PCons (PVar "o") (PVar "os"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))) (EApp (EVar "indentedNames") (EVar "os"))))
(DTypeSig false "staleBannerLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "staleBannerLines" ((PVar "mc") (PVar "stale")) (EBlock (DoLet false false (PVar "served") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "contains") (EVar "o")) (EVar "mc")))) (EVar "stale"))) (DoLet false false (PVar "multi") (EIf (EApp (EVar "isEmptyStrs") (EVar "served")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    FORCE=1 sh test/build_oracles.sh --build-multicall   # ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "served"))))) (ELit (LString " multicall-served name(s)")))))) (DoExpr (EBinOp "++" (EVar "multi") (EApp (EVar "staleSingleLines") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "o")) (EVar "mc"))))) (EVar "stale")))))))
(DTypeSig false "staleSingleLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "staleSingleLines" ((PList)) (EListLit))
(DFunDef false "staleSingleLines" ((PCons (PVar "o") (PVar "os"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "    FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))) (EApp (EVar "staleSingleLines") (EVar "os"))))
(DTypeSig false "staleBanner" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "staleBanner" ((PVar "mc") (PVar "stale")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "════════════════════════════════════════════════════════════════════")) (EBinOp "++" (EBinOp "++" (ELit (LString "STALE ORACLES (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "stale"))))) (ELit (LString ") — REFUSING TO RUN."))) (ELit (LString "")) (EApp (EVar "joinNl") (EApp (EVar "indentedNames") (EVar "stale"))) (ELit (LString "")) (ELit (LString "These probe binaries are OLDER than compiler/ stdlib/ runtime/ source.")) (ELit (LString "A gate reading one is testing a compiler that no longer exists — and it")) (ELit (LString "reports an ordinary-looking FAIL that is INDISTINGUISHABLE from a real")) (ELit (LString "regression.")) (ELit (LString "")) (ELit (LString "Rebuild ONLY what is stale:"))) (EApp (EApp (EVar "staleBannerLines") (EVar "mc")) (EVar "stale"))) (EListLit (ELit (LString "")) (ELit (LString "(Override with NO_STALE_CHECK=1, --no-stale-check, or CI=1 only if you")) (ELit (LString " know exactly why.  This check is skipped in CI on purpose — see the")) (ELit (LString " comment above staleOf.)")) (ELit (LString "════════════════════════════════════════════════════════════════════")) (ELit (LString ""))))))
(DTypeSig false "envSet" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "envSet" ((PVar "name")) (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "name")) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig false "staleRefusal" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "staleRefusal" ((PCon "True") PWild PWild) (EVar "None"))
(DFunDef false "staleRefusal" ((PCon "False") (PVar "root") (PVar "gs")) (EIf (EBinOp "||" (EApp (EVar "envSet") (ELit (LString "CI"))) (EApp (EVar "envSet") (ELit (LString "NO_STALE_CHECK")))) (EVar "None") (EBlock (DoLet false false (PVar "names") (EApp (EVar "sortUniqS") (EBinOp "++" (EApp (EVar "selectedOracles") (EVar "gs")) (EApp (EApp (EVar "scrapedOracles") (EVar "root")) (EVar "gs"))))) (DoLet false false (PVar "newest") (EApp (EVar "newestSourceMtime") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "staleOf") (EVar "root")) (EVar "newest")) (EVar "names")) (arm (PList) () (EVar "None")) (arm (PVar "stale") () (EApp (EVar "Some") (EApp (EApp (EVar "staleBanner") (EApp (EVar "multicallOracles") (EVar "root"))) (EVar "stale")))))))))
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
(DFunDef false "runPrepare" (PWild PWild PWild PWild (PVar "g") PWild) (EIf (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "prepare")) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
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
(DFunDef false "afterNewlines" ((PVar "cs") (PVar "i") (PVar "len") (PVar "want")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "len") (EIf (EBinOp "<=" (EVar "want") (ELit (LInt 0))) (EVar "i") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))) (EApp (EApp (EApp (EApp (EVar "afterNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "len")) (EBinOp "-" (EVar "want") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "afterNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "len")) (EVar "want")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "tailLines" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "tailLines" ((PVar "n") (PVar "s")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "listLen") (EApp (EVar "splitNl") (EVar "s")))) (DoExpr (EIf (EBinOp "<=" (EVar "k") (EVar "n")) (EVar "s") (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EApp (EApp (EVar "afterNewlines") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "cs"))) (EBinOp "-" (EVar "k") (EVar "n")))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))))))))
(DTypeSig false "failureDetail" (TyFun (TyCon "GateResult") (TyCon "String")))
(DFunDef false "failureDetail" ((PVar "r")) (EBlock (DoLet false false (PVar "hdr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n───── ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString " — "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "shell"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "script"))) (ELit (LString " (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "exitCode")))) (ELit (LString ") ─────\n")))) (DoLet false false (PVar "o") (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EFieldAccess (EVar "r") "out")) (ELit (LString ""))) (ELit (LString "  (stdout: empty)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ── stdout ──\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailLines") (ELit (LInt 200))) (EFieldAccess (EVar "r") "out")))) (ELit (LString "\n"))))) (DoLet false false (PVar "e") (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EFieldAccess (EVar "r") "err")) (ELit (LString ""))) (ELit (LString "  (stderr: empty)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ── stderr ──\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailLines") (ELit (LInt 200))) (EFieldAccess (EVar "r") "err")))) (ELit (LString "\n"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "hdr"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))
(DTypeSig false "failureDetails" (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "String")))
(DFunDef false "failureDetails" ((PList)) (ELit (LString "")))
(DFunDef false "failureDetails" ((PCons (PVar "r") (PVar "rs"))) (EIf (EApp (EVar "gateOk") (EVar "r")) (EApp (EVar "failureDetails") (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EVar "failureDetail") (EVar "r")) (EApp (EVar "failureDetails") (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "countOk" (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "Int")))
(DFunDef false "countOk" ((PList)) (ELit (LInt 0)))
(DFunDef false "countOk" ((PCons (PVar "r") (PVar "rs"))) (EBinOp "+" (EIf (EApp (EVar "gateOk") (EVar "r")) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EVar "countOk") (EVar "rs"))))
(DTypeSig false "failingNames" (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failingNames" ((PList)) (EListLit))
(DFunDef false "failingNames" ((PCons (PVar "r") (PVar "rs"))) (EIf (EApp (EVar "gateOk") (EVar "r")) (EApp (EVar "failingNames") (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "::" (EFieldAccess (EVar "r") "name") (EApp (EVar "failingNames") (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "resultJson" (TyFun (TyCon "GateResult") (TyCon "Json")))
(DFunDef false "resultJson" ((PVar "r")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "name"))) (ETuple (ELit (LString "script")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "script"))) (ETuple (ELit (LString "shell")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "shell"))) (ETuple (ELit (LString "exit")) (EApp (EVar "JInt") (EFieldAccess (EVar "r") "exitCode"))) (ETuple (ELit (LString "timedOut")) (EApp (EVar "JBool") (EFieldAccess (EVar "r") "timedOut"))) (ETuple (ELit (LString "ms")) (EApp (EVar "JInt") (EApp (EVar "msOf") (EVar "r")))) (ETuple (ELit (LString "seconds")) (EApp (EVar "JFloat") (EFieldAccess (EVar "r") "seconds"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "gateOk") (EVar "r")))) (ETuple (ELit (LString "vacuous")) (EApp (EVar "JBool") (EFieldAccess (EVar "r") "vacuous"))) (ETuple (ELit (LString "spawnError")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "spawnError"))) (ETuple (ELit (LString "stdout")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "out"))) (ETuple (ELit (LString "stderr")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "err"))))))
(DTypeSig true "runReportJson" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "String"))))
(DFunDef false "runReportJson" ((PVar "jobs") (PVar "rs")) (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jobs")) (EApp (EVar "JInt") (EVar "jobs"))) (ETuple (ELit (LString "parallel")) (EApp (EVar "JBool") (EVar "False"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JInt") (EApp (EVar "countOk") (EVar "rs")))) (ETuple (ELit (LString "failing")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EVar "listLen") (EVar "rs")) (EApp (EVar "countOk") (EVar "rs"))))) (ETuple (ELit (LString "gates")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "resultJson")) (EVar "rs"))))))))
(DTypeSig false "dryLine" (TyFun (TyCon "RunEnv") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "dryLine" ((PVar "env") (PVar "g")) (EBlock (DoLet false false (PVar "script") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "env") "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (DoLet false false (PTuple (PVar "sh") (PVar "_cmd")) (EIf (EApp (EVar "fileExists") (EVar "script")) (EApp (EApp (EApp (EVar "gateInvocation") (EVar "env")) (EVar "g")) (EVar "script")) (ETuple (ELit (LString "sh")) (EListLit)))) (DoLet false false (PVar "orc") (EIf (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "oracles")) (ELit (LString "-")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "g") "oracles")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "sh"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "script"))) (ELit (LString "\ttimeout="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "timeoutFor") (EFieldAccess (EVar "env") "timeoutOverride")) (EFieldAccess (EVar "g") "cost"))))) (ELit (LString "s\toracles="))) (EApp (EVar "$core.display") (EVar "orc"))) (ELit (LString "\n"))))))
(DTypeSig false "dryLines" (TyFun (TyCon "RunEnv") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "dryLines" (PWild (PList)) (ELit (LString "")))
(DFunDef false "dryLines" ((PVar "env") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EVar "dryLine") (EVar "env")) (EVar "g")) (EApp (EApp (EVar "dryLines") (EVar "env")) (EVar "gs"))))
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
(DFunDef false "selectFor" ((PVar "path") (PVar "tokens") (PVar "sels") (PVar "src")) (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EApp (EVar "selectGates") (EVar "sels")) (EVar "gates")) (arm (PList) () (EIf (EApp (EVar "isEmptyStrs") (EVar "tokens")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " contains no gates")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: no gates match: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "tokens")))) (ELit (LString "")))))) (arm (PVar "sel") () (EApp (EVar "Ok") (EVar "sel")))))))
(DTypeSig false "runEnvFor" (TyFun (TyCon "RunArgs") (TyEffect ("IO") None (TyCon "RunEnv"))))
(DFunDef false "runEnvFor" ((PVar "a")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoExpr (ERecordCreate "RunEnv" ((fa "root" (EVar "root")) (fa "medaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka"))))) (fa "emitter" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka_emitter"))))) (fa "scratchRoot" (EApp (EVar "scratchRootOf") (ELit LUnit))) (fa "timeoutOverride" (EFieldAccess (EVar "a") "timeoutSecs")))))))
(DTypeSig false "writeReport" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "writeReport" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "writeReport" ((PCon "Some" (PVar "p")) (PVar "body")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "p")) (EVar "body")) (arm (PCon "Err" (PVar "m")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: could not write --report ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "p")) (EVar "m")))) (ELit (LString ""))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EVar "True"))))
(DTypeSig false "summaryLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyCon "String"))))
(DFunDef false "summaryLine" ((PVar "jobs") (PVar "rs")) (EBlock (DoLet false false (PVar "ok") (EApp (EVar "countOk") (EVar "rs"))) (DoLet false false (PVar "bad") (EBinOp "-" (EApp (EVar "listLen") (EVar "rs")) (EVar "ok"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n=== gate run: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ok")))) (ELit (LString " ok, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "bad")))) (ELit (LString " failing ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "rs"))))) (ELit (LString " gates, --jobs "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "jobs")))) (ELit (LString " requested, run SEQUENTIALLY) ===\n"))))))
(DTypeSig false "finishRun" (TyFun (TyCon "RunArgs") (TyFun (TyApp (TyCon "List") (TyCon "GateResult")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "finishRun" ((PVar "a") (PVar "rs")) (EBlock (DoLet false false (PVar "wrote") (EApp (EApp (EVar "writeReport") (EFieldAccess (EVar "a") "report")) (EBinOp "++" (EApp (EApp (EVar "runReportJson") (EFieldAccess (EVar "a") "jobs")) (EVar "rs")) (ELit (LString "\n"))))) (DoLet false false PWild (EIf (EFieldAccess (EVar "a") "json") (EApp (EVar "putStr") (EBinOp "++" (EApp (EApp (EVar "runReportJson") (EFieldAccess (EVar "a") "jobs")) (EVar "rs")) (ELit (LString "\n")))) (ELit LUnit))) (DoLet false false PWild (EIf (EFieldAccess (EVar "a") "json") (ELit LUnit) (EApp (EVar "putStr") (EApp (EVar "failureDetails") (EVar "rs"))))) (DoLet false false PWild (EIf (EFieldAccess (EVar "a") "json") (ELit LUnit) (EApp (EVar "putStr") (EApp (EApp (EVar "summaryLine") (EFieldAccess (EVar "a") "jobs")) (EVar "rs"))))) (DoLet false false (PVar "bad") (EApp (EVar "failingNames") (EVar "rs"))) (DoLet false false PWild (EIf (EBinOp "||" (EFieldAccess (EVar "a") "json") (EApp (EVar "isEmptyStrs") (EVar "bad"))) (ELit LUnit) (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (ELit (LString "FAILING: ")) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "bad")))) (ELit (LString "\n")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmptyStrs") (EVar "bad")) (EVar "wrote")) (EApp (EVar "exit") (ELit (LInt 0))) (EApp (EVar "exit") (ELit (LInt 1)))))))
(DTypeSig false "runSelected" (TyFun (TyCon "RunArgs") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runSelected" ((PVar "a") (PVar "gs")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "runEnvFor") (EVar "a"))) (DoExpr (EIf (EFieldAccess (EVar "a") "dryRun") (EApp (EVar "putStr") (EApp (EApp (EVar "dryLines") (EVar "env")) (EVar "gs"))) (EMatch (EApp (EApp (EApp (EVar "staleRefusal") (EFieldAccess (EVar "a") "noStaleCheck")) (EFieldAccess (EVar "env") "root")) (EVar "gs")) (arm (PCon "Some" (PVar "banner")) () (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "banner"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1)))))) (arm (PCon "None") () (EApp (EApp (EVar "finishRun") (EVar "a")) (EApp (EApp (EApp (EVar "runGatesLoop") (EVar "env")) (EVar "gs")) (EListLit)))))))))
(DTypeSig false "runRunCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runRunCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "parseRunArgs") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EApp (EApp (EVar "parseSelectors") (EFieldAccess (EVar "a") "selectors")) (EListLit)) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate run: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "sels")) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "run"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EApp (EApp (EVar "selectFor") (EVar "path")) (EFieldAccess (EVar "a") "selectors")) (EVar "sels")) (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "gs")) () (EApp (EApp (EVar "runSelected") (EVar "a")) (EVar "gs")))))))))))))
(DTypeSig false "nonBlank" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nonBlank" ((PVar "s")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "s")) (ELit (LString ""))))
(DTypeSig false "gitLsFilesSh" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "gitLsFilesSh" ((PVar "root") (PVar "args") (PVar "pattern")) (EApp (EApp (EVar "gitLsFiles") (EVar "root")) (EBinOp "++" (EVar "args") (EListLit (EVar "pattern")))))
(DTypeSig false "gitLsFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitLsFiles" ((PVar "root") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "git"))) (EBinOp "++" (EListLit (ELit (LString "-C")) (EVar "root") (ELit (LString "ls-files"))) (EVar "args"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git ls-files failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out")))))))
(DTypeSig false "candidatesFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "candidatesFor" ((PVar "root") (PVar "pattern")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "gitLsFilesSh") (EVar "root")) (EListLit)) (EVar "pattern"))) (ELam ((PVar "tracked")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "tracked") (EVar "$sec$s")))) (EApp (EApp (EApp (EVar "gitLsFilesSh") (EVar "root")) (EListLit (ELit (LString "-o")) (ELit (LString "--exclude-standard")))) (EVar "pattern"))))))
(DTypeSig false "directlyUnderTest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "directlyUnderTest" ((PVar "p")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p"))) (ELit (LInt 2))))
(DTypeSig false "gateCandidates" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "gateCandidates" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "candidatesFor") (EVar "root")) (ELit (LString "*.sh")))) (ELam ((PVar "shScripts")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "nativeTests")) (EApp (EVar "sortUniqS") (EBinOp "++" (EVar "shScripts") (EApp (EApp (EVar "filterList") (EVar "directlyUnderTest")) (EVar "nativeTests")))))) (EApp (EApp (EVar "candidatesFor") (EVar "root")) (ELit (LString "test/*_test.mdk")))))))
(DTypeSig false "liveLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveLine" ((PVar "l")) (EBinOp "&&" (EApp (EVar "nonBlank") (EVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EApp (EVar "trimAscii") (EVar "l"))))))
(DTypeSig false "firstToken" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstToken" ((PVar "l")) (EApp (EVar "firstNonBlankTok") (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "l"))))
(DTypeSig false "firstNonBlankTok" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstNonBlankTok" ((PList)) (ELit (LString "")))
(DFunDef false "firstNonBlankTok" ((PCons (PVar "x") (PVar "xs"))) (EIf (EApp (EVar "nonBlank") (EVar "x")) (EVar "x") (EApp (EVar "firstNonBlankTok") (EVar "xs"))))
(DTypeSig false "toolNames" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "toolNames" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test/CI-COVERAGE-TOOLS.txt")))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EApp (EMethodRef "map") (EVar "firstToken")) (EApp (EApp (EVar "filterList") (EVar "liveLine")) (EApp (EVar "splitNl") (EVar "src"))))))))
(DTypeSig false "stripSh" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripSh" ((PVar "p")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".sh"))) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "p")) (ELit (LInt 3)))) (EVar "p")) (EVar "p")))
(DTypeSig false "allRuns" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allRuns" ((PList)) (EListLit))
(DFunDef false "allRuns" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "::" (EFieldAccess (EVar "g") "run") (EApp (EVar "allRuns") (EVar "gs"))))
(DTypeSig false "unenrolledViolations" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unenrolledViolations" ((PVar "tools") (PVar "runs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "c") (PVar "cs"))) (EIf (EApp (EApp (EVar "contains") (EApp (EVar "stripSh") (EVar "c"))) (EVar "tools")) (EApp (EVar "go") (EVar "cs")) (EIf (EApp (EApp (EVar "contains") (EVar "c")) (EVar "runs")) (EApp (EVar "go") (EVar "cs")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "unenrolled: ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "  (not a `run` in test/gates.toml, not listed in test/CI-COVERAGE-TOOLS.txt)"))) (EApp (EVar "go") (EVar "cs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "runTargetViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "runTargetViolations" (PWild (PList)) (EListLit))
(DFunDef false "runTargetViolations" ((PVar "root") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "runTargetViolations") (EVar "root")) (EVar "gs"))) (DoExpr (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (EVar "rest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": run target does not exist: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ""))) (EVar "rest"))))))
(DTypeSig false "knownOracles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "knownOracles" ((PVar "root")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/test/build_oracles.sh"))) (ELit (LString "--list")))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out"))))))
(DTypeSig false "multicallOracles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "multicallOracles" ((PVar "root")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/test/build_oracles.sh"))) (ELit (LString "--multicall-names")))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out"))))))
(DTypeSig false "foreignOracles" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "foreignOracles" () (EListLit (ELit (LString "wasm_emit_typed_main")) (ELit (LString "wasm_emit_modules_main"))))
(DTypeSig false "oracleNamesMissing" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "oracleNamesMissing" ((PVar "known") (PVar "gname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "o") (PVar "os"))) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "o")) (EVar "known")) (EApp (EApp (EVar "contains") (EVar "o")) (EVar "foreignOracles"))) (EApp (EVar "go") (EVar "os")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": oracle not known to `test/build_oracles.sh --list` (nor the wasm-foreign set): "))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))) (EApp (EVar "go") (EVar "os"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "oracleTargetViolations" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "oracleTargetViolations" (PWild (PList)) (EListLit))
(DFunDef false "oracleTargetViolations" ((PVar "known") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EApp (EVar "oracleNamesMissing") (EVar "known")) (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "g") "oracles")) (EApp (EApp (EVar "oracleTargetViolations") (EVar "known")) (EVar "gs"))))
(DTypeSig false "anyNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "Bool"))))
(DFunDef false "anyNamed" (PWild (PList)) (EVar "False"))
(DFunDef false "anyNamed" ((PVar "n") (PCons (PVar "g") (PVar "gs"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")) (EApp (EApp (EVar "anyNamed") (EVar "n")) (EVar "gs"))))
(DTypeSig false "reachabilityFor" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachabilityFor" ((PVar "all") (PVar "g")) (EMatch (EApp (EVar "parseSelector") (EFieldAccess (EVar "g") "name")) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": its own name is not a valid bare selector ("))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ") — reachable only via an explicit `name:"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "`, not the bare CLI form"))))) (arm (PCon "Ok" (PVar "sel")) () (EIf (EApp (EApp (EVar "anyNamed") (EFieldAccess (EVar "g") "name")) (EApp (EApp (EVar "selectGates") (EListLit (EVar "sel"))) (EDictApp "all"))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `name:"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "` does not select this entry (registry/selector bug)"))))))))
(DTypeSig false "reachabilityViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachabilityViolations" (PWild (PList)) (EListLit))
(DFunDef false "reachabilityViolations" ((PVar "all") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EVar "reachabilityFor") (EDictApp "all")) (EVar "g")) (EApp (EApp (EVar "reachabilityViolations") (EDictApp "all")) (EVar "gs"))))
(DTypeSig false "dirExists" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "dirExists" ((PVar "p")) (EMatch (EApp (EVar "listDir") (EVar "p")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EVar "True"))))
(DTypeSig false "corpusDirsMissing" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "corpusDirsMissing" ((PVar "root") (PVar "gname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "c") (PVar "cs"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "cs"))) (DoExpr (EIf (EApp (EVar "dirExists") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "c"))) (EVar "rest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": corpus directory does not exist: "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ""))) (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "corpusTargetViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "corpusTargetViolations" (PWild (PList)) (EListLit))
(DFunDef false "corpusTargetViolations" ((PVar "root") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EApp (EVar "corpusDirsMissing") (EVar "root")) (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "g") "corpus")) (EApp (EApp (EVar "corpusTargetViolations") (EVar "root")) (EVar "gs"))))
(DTypeSig false "gateNames" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gateNames" ((PList)) (EListLit))
(DFunDef false "gateNames" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "::" (EFieldAccess (EVar "g") "name") (EApp (EVar "gateNames") (EVar "gs"))))
(DTypeSig false "countName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "Int"))))
(DFunDef false "countName" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "countName" ((PVar "n") (PCons (PVar "g") (PVar "gs"))) (EBinOp "+" (EIf (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EApp (EVar "countName") (EVar "n")) (EVar "gs"))))
(DTypeSig false "dupNameFrom" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dupNameFrom" (PWild (PList)) (EListLit))
(DFunDef false "dupNameFrom" ((PVar "gates") (PCons (PVar "n") (PVar "ns"))) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "countName") (EVar "n")) (EVar "gates"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "dupNameFrom") (EVar "gates")) (EVar "ns"))) (DoExpr (EIf (EBinOp ">" (EVar "k") (ELit (LInt 1))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString " entries share this name — a gate's shard row must not be ambiguous"))) (EVar "rest")) (EVar "rest")))))
(DTypeSig false "duplicateNameViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "duplicateNameViolations" ((PVar "gates")) (EApp (EApp (EVar "dupNameFrom") (EVar "gates")) (EApp (EVar "sortUniqS") (EApp (EVar "gateNames") (EVar "gates")))))
(DTypeSig false "namesWithKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "namesWithKey" (PWild (PList)) (EListLit))
(DFunDef false "namesWithKey" ((PVar "k") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")) (EVar "k")) (EBinOp "::" (EFieldAccess (EVar "g") "name") (EApp (EApp (EVar "namesWithKey") (EVar "k")) (EVar "gs"))) (EApp (EApp (EVar "namesWithKey") (EVar "k")) (EVar "gs"))))
(DTypeSig false "findGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "Option") (TyCon "Gate")))))
(DFunDef false "findGate" (PWild (PList)) (EVar "None"))
(DFunDef false "findGate" ((PVar "n") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")) (EApp (EVar "Some") (EVar "g")) (EApp (EApp (EVar "findGate") (EVar "n")) (EVar "gs"))))
(DTypeSig false "declaresLiveShare" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyCon "Bool"))))
(DFunDef false "declaresLiveShare" ((PVar "gates") (PVar "g")) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "sharesBaselineWith") (ELit (LString ""))) (EVar "False") (EIf (EBinOp "==" (EFieldAccess (EVar "g") "sharesBaselineWith") (EFieldAccess (EVar "g") "name")) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "findGate") (EFieldAccess (EVar "g") "sharesBaselineWith")) (EVar "gates")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "o")) () (EBinOp "==" (EApp (EVar "baselineKey") (EFieldAccess (EVar "o") "run")) (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "countUndeclared" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "countUndeclared" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "countUndeclared" ((PVar "gates") (PCons (PVar "n") (PVar "ns"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "countUndeclared") (EVar "gates")) (EVar "ns"))) (DoExpr (EMatch (EApp (EApp (EVar "findGate") (EVar "n")) (EVar "gates")) (arm (PCon "Some" (PVar "g")) () (EIf (EApp (EApp (EVar "declaresLiveShare") (EVar "gates")) (EVar "g")) (EVar "rest") (EBinOp "+" (EVar "rest") (ELit (LInt 1))))) (arm (PCon "None") () (EBinOp "+" (EVar "rest") (ELit (LInt 1))))))))
(DTypeSig false "dupKeyFrom" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dupKeyFrom" (PWild (PList)) (EListLit))
(DFunDef false "dupKeyFrom" ((PVar "gates") (PCons (PVar "k") (PVar "ks"))) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "namesWithKey") (EVar "k")) (EVar "gates"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "dupKeyFrom") (EVar "gates")) (EVar "ks"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "countUndeclared") (EVar "gates")) (EVar "owners"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "listLen") (EVar "owners")) (ELit (LInt 2))) (EBinOp "==" (EVar "open") (ELit (LInt 1)))) (EVar "rest") (EIf (EBinOp "==" (EVar "open") (ELit (LInt 0))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ": entries "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "owners")))) (ELit (LString " all declare shares_baseline_with, so the group has no anchor row — exactly one entry must stay unhatched"))) (EVar "rest")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ": entries "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "owners")))) (ELit (LString " derive the same baselineKey — their cost histories would be spliced together; declare a deliberate migration with shares_baseline_with"))) (EVar "rest")))))))
(DTypeSig false "staleShareViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "staleShareViolations" ((PList)) (EListLit))
(DFunDef false "staleShareViolations" ((PVar "all")) (EApp (EApp (EVar "staleShareFrom") (EDictApp "all")) (EDictApp "all")))
(DTypeSig false "staleShareFrom" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "staleShareFrom" (PWild (PList)) (EListLit))
(DFunDef false "staleShareFrom" ((PVar "all") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "staleShareFrom") (EDictApp "all")) (EVar "gs"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "g") "sharesBaselineWith") (ELit (LString ""))) (EApp (EApp (EVar "declaresLiveShare") (EDictApp "all")) (EVar "g"))) (EVar "rest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": stale shares_baseline_with '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "sharesBaselineWith"))) (ELit (LString "' — it must name another entry deriving the same baselineKey; remove it once the old entry is gone"))) (EVar "rest"))))))
(DTypeSig false "duplicateBaselineKeyViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "duplicateBaselineKeyViolations" ((PVar "gates")) (EBinOp "++" (EApp (EApp (EVar "dupKeyFrom") (EVar "gates")) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")))) (EVar "gates")))) (EApp (EVar "staleShareViolations") (EVar "gates"))))
(DTypeSig false "nameCharOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nameCharOk" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "a"))) (EBinOp "<=" (EVar "c") (ELit (LString "z")))) (EVar "True") (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "A"))) (EBinOp "<=" (EVar "c") (ELit (LString "Z")))) (EVar "True") (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "0"))) (EBinOp "<=" (EVar "c") (ELit (LString "9")))) (EVar "True") (EIf (EBinOp "==" (EVar "c") (ELit (LString "_"))) (EVar "True") (EIf (EBinOp "==" (EVar "c") (ELit (LString "."))) (EVar "True") (EIf (EBinOp "==" (EVar "c") (ELit (LString "/"))) (EVar "True") (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "nameLeadOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nameLeadOk" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "."))) (EVar "False") (EIf (EBinOp "==" (EVar "c") (ELit (LString "/"))) (EVar "False") (EIf (EVar "otherwise") (EApp (EVar "nameCharOk") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "nameCharsOk" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "nameCharsOk" ((PVar "cs") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "True") (EIf (EApp (EVar "nameCharOk") (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "firstBadChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "firstBadChar" ((PVar "cs") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit (LString "(none)")) (EIf (EApp (EVar "not") (EApp (EVar "nameCharOk") (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))))) (ELit (LString "' at position "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString ""))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "unsafeName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unsafeName" ((PVar "kind") (PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(empty): a ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name is empty — it cannot be selected, quoted or generated")))) (EIf (EApp (EVar "not") (EApp (EVar "nameLeadOk") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "n")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name must start with a letter, a digit or '_'")))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "nameCharsOk") (EApp (EVar "stringToChars") (EVar "n"))) (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "n")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name contains "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "firstBadChar") (EApp (EVar "stringToChars") (EVar "n"))) (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "n"))))) (ELit (LString " — allowed characters are letters, digits, '_', '.' and '/' (a name is emitted into ci.yml and re-read as an unquoted shell word)")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "unsafeGateNames" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unsafeGateNames" ((PList)) (EListLit))
(DFunDef false "unsafeGateNames" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EVar "unsafeName") (ELit (LString "gate"))) (EFieldAccess (EVar "g") "name")) (EApp (EVar "unsafeGateNames") (EVar "gs"))))
(DTypeSig false "unsafeShardNames" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unsafeShardNames" ((PList)) (EListLit))
(DFunDef false "unsafeShardNames" ((PCons (PVar "s") (PVar "ss"))) (EBinOp "++" (EApp (EApp (EVar "unsafeName") (ELit (LString "shard row"))) (EFieldAccess (EVar "s") "name")) (EApp (EVar "unsafeShardNames") (EVar "ss"))))
(DTypeSig false "unsafeNameViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unsafeNameViolations" ((PVar "gates") (PVar "shs")) (EBinOp "++" (EApp (EVar "unsafeGateNames") (EVar "gates")) (EApp (EVar "unsafeShardNames") (EVar "shs"))))
(DTypeSig false "costClassOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "costClassOk" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "cheap"))) (EBinOp "==" (EVar "c") (ELit (LString "medium")))) (EBinOp "==" (EVar "c") (ELit (LString "heavy")))))
(DTypeSig false "invalidCostViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidCostViolations" ((PList)) (EListLit))
(DFunDef false "invalidCostViolations" ((PCons (PVar "g") (PVar "gs"))) (EIf (EApp (EVar "costClassOk") (EFieldAccess (EVar "g") "cost")) (EApp (EVar "invalidCostViolations") (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": cost '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString "' is not one of cheap/medium/heavy"))) (EApp (EVar "invalidCostViolations") (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unselectableViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unselectableViolations" ((PVar "gates")) (EApp (EApp (EMethodRef "map") (EVar "unselectableText")) (EApp (EApp (EVar "filterList") (EVar "neverSelected")) (EVar "gates"))))
(DTypeSig false "neverSelected" (TyFun (TyCon "Gate") (TyCon "Bool")))
(DFunDef false "neverSelected" ((PVar "g")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "anyEqStr") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "sources"))) (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "corpus"))))
(DTypeSig false "unselectableText" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "unselectableText" ((PVar "g")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `sources` and `corpus` are both empty, so no changed path selects this merge-tier gate — name what it reads"))))
(DTypeSig false "tierNameOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "tierNameOk" ((PVar "t")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString "merge"))) (EBinOp "==" (EVar "t") (ELit (LString "nightly")))) (EBinOp "==" (EVar "t") (ELit (LString "ondemand")))))
(DTypeSig false "hasModeSep" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasModeSep" ((PVar "tok")) (EBinOp ">" (EApp (EVar "stringLength") (EVar "tok")) (EApp (EVar "stringLength") (EApp (EVar "tierPartOf") (EVar "tok")))))
(DTypeSig false "tierTokenErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tierTokenErrors" ((PVar "gname") (PVar "tok")) (EIf (EApp (EVar "not") (EApp (EVar "tierNameOk") (EApp (EVar "tierPartOf") (EVar "tok")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": run token '"))) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "' — tier '"))) (EApp (EVar "$core.display") (EApp (EVar "tierPartOf") (EVar "tok")))) (ELit (LString "' is not one of merge/nightly/ondemand")))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "tierPartOf") (EVar "tok")) (ELit (LString "ondemand"))) (EApp (EVar "hasModeSep") (EVar "tok"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": run token '"))) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "' — 'ondemand' cannot carry a mode; nothing invokes the gate, so there is no invocation for a mode to differ from")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "tierTokensErrors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tierTokensErrors" (PWild (PList)) (EListLit))
(DFunDef false "tierTokensErrors" ((PVar "gname") (PCons (PVar "t") (PVar "ts"))) (EBinOp "++" (EApp (EApp (EVar "tierTokenErrors") (EVar "gname")) (EVar "t")) (EApp (EApp (EVar "tierTokensErrors") (EVar "gname")) (EVar "ts"))))
(DTypeSig false "hasOndemand" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "hasOndemand" ((PList)) (EVar "False"))
(DFunDef false "hasOndemand" ((PCons (PVar "t") (PVar "ts"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "tierPartOf") (EVar "t")) (ELit (LString "ondemand"))) (EApp (EVar "hasOndemand") (EVar "ts"))))
(DTypeSig false "invalidTiersViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidTiersViolations" ((PList)) (EListLit))
(DFunDef false "invalidTiersViolations" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EVar "gateTiersErrors") (EVar "g")) (EApp (EVar "invalidTiersViolations") (EVar "gs"))))
(DTypeSig false "gateTiersErrors" (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gateTiersErrors" ((PVar "g")) (EIf (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "tiers")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers is empty — every gate has at least one run; a gate nothing invokes is tiers = [\"ondemand\"]")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "g") "tiers"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EFieldAccess (EVar "g") "tiers")))) (ELit (LString " is not sorted and unique")))) (EIf (EBinOp "&&" (EApp (EVar "hasOndemand") (EFieldAccess (EVar "g") "tiers")) (EBinOp ">" (EApp (EVar "listLen") (EFieldAccess (EVar "g") "tiers")) (ELit (LInt 1)))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EFieldAccess (EVar "g") "tiers")))) (ELit (LString " mixes 'ondemand' with a real run — 'ondemand' means nothing invokes this gate, so it appears alone or not at all")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "tierTokensErrors") (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "g") "tiers")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "migrationClassOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "migrationClassOk" ((PVar "m")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "m") (ELit (LString "native-wrap"))) (EBinOp "==" (EVar "m") (ELit (LString "native-rewrite")))) (EBinOp "==" (EVar "m") (ELit (LString "shell:trust-anchor")))) (EBinOp "==" (EVar "m") (ELit (LString "shell:instrumentation")))) (EBinOp "==" (EVar "m") (ELit (LString "shell:external-harness")))) (EBinOp "==" (EVar "m") (ELit (LString "blocked:interactive-handle")))) (EBinOp "==" (EVar "m") (ELit (LString "blocked:concurrent-spawn")))) (EBinOp "==" (EVar "m") (ELit (LString "blocked:detached-process")))) (EBinOp "==" (EVar "m") (ELit (LString "split-first")))) (EBinOp "==" (EVar "m") (ELit (LString "inverted-polarity")))) (EBinOp "==" (EVar "m") (ELit (LString "done")))))
(DTypeSig false "migrationClassNames" (TyCon "String"))
(DFunDef false "migrationClassNames" () (ELit (LString "native-wrap/native-rewrite/shell:trust-anchor/shell:instrumentation/shell:external-harness/blocked:interactive-handle/blocked:concurrent-spawn/blocked:detached-process/split-first/inverted-polarity/done")))
(DTypeSig false "invalidMigrationViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidMigrationViolations" ((PList)) (EListLit))
(DFunDef false "invalidMigrationViolations" ((PCons (PVar "g") (PVar "gs"))) (EIf (EApp (EVar "migrationClassOk") (EFieldAccess (EVar "g") "migration")) (EApp (EVar "invalidMigrationViolations") (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' is not one of "))) (EApp (EVar "$core.display") (EVar "migrationClassNames"))) (ELit (LString ""))) (EApp (EVar "invalidMigrationViolations") (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "invalidLinkViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidLinkViolations" ((PList)) (EListLit))
(DFunDef false "invalidLinkViolations" ((PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "g") "link") (ELit (LString "production"))) (EBinOp "==" (EFieldAccess (EVar "g") "link") (ELit (LString "differential")))) (EApp (EVar "invalidLinkViolations") (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": link '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "link"))) (ELit (LString "' is not one of production/differential"))) (EApp (EVar "invalidLinkViolations") (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "invalidPrepareViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidPrepareViolations" ((PList)) (EListLit))
(DFunDef false "invalidPrepareViolations" ((PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "unrun") (EIf (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EApp (EVar "not") (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "prepare")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `prepare` runs only for a native row (kind is `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "kind"))) (ELit (LString "`)")))) (EListLit))) (DoLet false false (PVar "noProgram") (EMatch (EFieldAccess (EVar "g") "prepare") (arm (PCons (PLit (LString "")) PWild) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": prepare has an empty first element (the program)"))))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "unrun") (EVar "noProgram")) (EApp (EVar "invalidPrepareViolations") (EVar "gs"))))))
(DData Private "HeaderPairing" () ((variant "HeaderPairing" (ConNamed (field "prefix" (TyCon "String")) (field "tag" (TyCon "String")) (field "claim" (TyCon "String")) (field "classes" (TyCon "String"))))) ())
(DTypeSig false "shellPairing" (TyCon "HeaderPairing"))
(DFunDef false "shellPairing" () (ERecordCreate "HeaderPairing" ((fa "prefix" (ELit (LString "shell:"))) (fa "tag" (ELit (LString "shell-because:"))) (fa "claim" (ELit (LString "stays-shell exemption"))) (fa "classes" (ELit (LString "reason classes"))))))
(DTypeSig false "blockedPairing" (TyCon "HeaderPairing"))
(DFunDef false "blockedPairing" () (ERecordCreate "HeaderPairing" ((fa "prefix" (ELit (LString "blocked:"))) (fa "tag" (ELit (LString "blocked-because:"))) (fa "claim" (ELit (LString "capability blocker"))) (fa "classes" (ELit (LString "capabilities"))))))
(DTypeSig false "classAfterPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "classAfterPrefix" ((PVar "prefix") (PVar "m")) (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "m")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "m"))) (EVar "m")) (ELit (LString ""))))
(DTypeSig false "stripHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripHash" ((PVar "s")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trimAscii") (EVar "s"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EVar "t")) (EApp (EVar "stripHash") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "t"))) (EVar "t"))) (EVar "t")))))
(DTypeSig false "becauseClassOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "becauseClassOf" ((PVar "tag") (PVar "line")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "stripHash") (EVar "line"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "tag")) (EVar "t")) (EApp (EVar "Some") (EApp (EVar "firstToken") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "tag"))) (EApp (EVar "stringLength") (EVar "t"))) (EVar "t"))))) (EVar "None")))))
(DTypeSig false "becauseClasses" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "becauseClasses" (PWild (PList)) (EListLit))
(DFunDef false "becauseClasses" ((PVar "tag") (PCons (PVar "l") (PVar "ls"))) (EMatch (EApp (EApp (EVar "becauseClassOf") (EVar "tag")) (EVar "l")) (arm (PCon "Some" (PVar "c")) () (EBinOp "::" (EVar "c") (EApp (EApp (EVar "becauseClasses") (EVar "tag")) (EVar "ls")))) (arm (PCon "None") () (EApp (EApp (EVar "becauseClasses") (EVar "tag")) (EVar "ls")))))
(DTypeSig false "pairedHeaderErrors" (TyFun (TyCon "HeaderPairing") (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pairedHeaderErrors" ((PVar "p") (PVar "root") (PVar "g")) (EBlock (DoLet false false (PVar "want") (EApp (EApp (EVar "classAfterPrefix") (EFieldAccess (EVar "p") "prefix")) (EFieldAccess (EVar "g") "migration"))) (DoExpr (EIf (EBinOp "==" (EVar "want") (ELit (LString ""))) (EListLit) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but its run script cannot be read to confirm the reason: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EVar "becauseClasses") (EFieldAccess (EVar "p") "tag")) (EApp (EVar "splitNl") (EVar "src"))) (arm (PList) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString " carries no '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "tag"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "want"))) (ELit (LString "' header line — a "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "claim"))) (ELit (LString " the script itself never states"))))) (arm (PCons (PVar "c") PWild) () (EIf (EBinOp "==" (EVar "c") (EVar "want")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString " states '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "tag"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "' — registry and script name different "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "classes"))) (ELit (LString "")))))))))))))
(DTypeSig false "pairedHeaderViolations" (TyFun (TyCon "HeaderPairing") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pairedHeaderViolations" ((PVar "p") (PVar "root") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EApp (EVar "pairedHeaderErrors") (EVar "p")) (EVar "root")) (EVar "g")) (EApp (EVar "go") (EVar "gs")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "rawSpawnMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "rawSpawnMarkers" () (EListLit (ELit (LString "runVerb")) (ELit (LString "runCommandOk")) (ELit (LString "boundedVerb")) (ELit (LString "boundedVerbSeconds")) (ELit (LString "boundedInTree")) (ELit (LString "runMedaka")) (ELit (LString "checkRunBuild"))))
(DTypeSig false "gradeEvidenceMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gradeEvidenceMarkers" () (EListLit (ELit (LString "binaryRanClean")) (ELit (LString "verdictOf")) (ELit (LString "expectCheckAccept")) (ELit (LString "expectCheckReject")) (ELit (LString "expectVerbExitStartsWith")) (ELit (LString "expectSpawnFails")) (ELit (LString "expectSpawnOk")) (ELit (LString "processFailure")) (ELit (LString "Code /=")) (ELit (LString "Code ==")) (ELit (LString "code /=")) (ELit (LString "code ==")) (ELit (LString "Code}")) (ELit (LString "code}")) (ELit (LString "expectEqual 0 code")) (ELit (LString "expectEqual 1 code"))))
(DTypeSig false "anyMarker" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "anyMarker" ((PList) PWild) (EVar "False"))
(DFunDef false "anyMarker" ((PCons (PVar "m") (PVar "ms")) (PVar "src")) (EBinOp "||" (EApp (EApp (EVar "strContains") (EVar "m")) (EVar "src")) (EApp (EApp (EVar "anyMarker") (EVar "ms")) (EVar "src"))))
(DTypeSig false "hasOkIntTuple" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasOkIntTuple" ((PVar "text")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "okIntTupleAt") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))))
(DTypeSig false "okIntTupleAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "okIntTupleAt" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (ELit (LInt 4))) (EVar "n")) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "okOpenAt") (EVar "cs")) (EVar "i")) (EApp (EApp (EApp (EVar "okIntArmAt") (EVar "cs")) (EVar "n")) (EVar "i"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "okOpenAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "okOpenAt" ((PVar "cs") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "O"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "k")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar " ")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "cs")) (ELit (LChar "(")))))
(DTypeSig false "okIntArmAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "okIntArmAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EApp (EApp (EApp (EVar "intLiteralThenComma") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 4))))) (EApp (EApp (EApp (EVar "arrowAt") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 4)))) (ELit (LInt 0)))))))
(DTypeSig false "skipLayout" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipLayout" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar " "))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "arrowAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "arrowAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i")) (ELit (LChar "="))) (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar ">")))))
(DTypeSig false "closeParen" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "closeParen" ((PVar "cs") (PVar "n") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "depth")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "("))) (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar ")"))) (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "skipStrLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipStrLit" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\\"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "intLiteralThenComma" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "intLiteralThenComma" ((PVar "cs") (PVar "n") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EApp (EVar "afterIntLiteral") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "afterIntLiteral" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "afterIntLiteral" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar ",")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "gradesExitName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "gradesExitName" ((PVar "text")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "text"))) (DoExpr (EApp (EApp (EVar "anyList") (EApp (EVar "comparesName") (EVar "cs"))) (EApp (EVar "exitNames") (EVar "cs"))))))
(DTypeSig false "exitNames" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exitNames" ((PVar "cs")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "i") (PVar "seen")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "seen") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\""))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "skipStrLit") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "seen")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "("))) (EMatch (EApp (EApp (EApp (EVar "exitNameAt") (EVar "cs")) (EVar "n")) (EVar "i")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "seen")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "seen")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "omEmpty")))))
(DTypeSig false "exitNameAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "exitNameAt" ((PVar "cs") (PVar "n") (PVar "i")) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoLet false false (PVar "name") (EApp (EVar "fromChars") (EApp (EApp (EApp (EVar "identPrefixGo") (EVar "cs")) (EVar "n")) (EVar "start")))) (DoLet false false (PVar "close") (EApp (EApp (EApp (EApp (EVar "closeParen") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EVar "isLowerAscii") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "cs")))) (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "start") (EApp (EVar "stringLength") (EVar "name")))) (ELit (LChar ",")))) (EApp (EApp (EApp (EApp (EVar "bindsTuple") (EVar "cs")) (EVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 3))) (EApp (EApp (EVar "okOpenAt") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 3)))))) (EVar "close"))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))))
(DTypeSig false "bindsTuple" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "bindsTuple" ((PVar "cs") (PVar "n") (PVar "afterOk") (PVar "close")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "skipClosers") (EVar "cs")) (EVar "n")) (EVar "close"))) (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "<"))) (EBinOp "==" (EVar "next") (ELit (LChar "-")))) (EBinOp "&&" (EBinOp "&&" (EVar "afterOk") (EBinOp "==" (EVar "c") (ELit (LChar "=")))) (EBinOp "/=" (EVar "next") (ELit (LChar "="))))))))
(DTypeSig false "skipClosers" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipClosers" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\n")))) (EBinOp "==" (EVar "c") (ELit (LChar ")"))))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i"))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "comparesName" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "comparesName" ((PVar "cs") (PVar "name")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "width" (clause () (EApp (EVar "stringLength") (EVar "name")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (EVar "width")) (EVar "n")) (EVar "False") (EIf (EBinOp "&&" (EApp (EVar "wordAt") (EVar "i")) (EBinOp "||" (EApp (EVar "comparedAfter") (EBinOp "+" (EVar "i") (EVar "width"))) (EApp (EVar "comparedBefore") (EVar "i")))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "first" (clause () (EApp (EApp (EApp (EVar "charAtOr") (EApp (EVar "stringToChars") (EVar "name"))) (EVar "width")) (ELit (LInt 0))))) (lgb "wordAt" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EVar "first")) (EBinOp "==" (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EVar "i")) (EVar "width")) (EVar "name"))) (EBinOp "||" (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")))))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (EVar "width")))))))) (lgb "comparedAfter" (clause ((PVar "i")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "i")) (ELit (LChar "}"))) (EApp (EApp (EVar "contains") (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EApp (EApp (EApp (EVar "skipLayout") (EVar "cs")) (EVar "n")) (EVar "i"))) (ELit (LInt 2)))) (EListLit (ELit (LString "==")) (ELit (LString "/="))))))) (lgb "comparedBefore" (clause ((PVar "i")) (EMatch (EApp (EVar "reverse") (EApp (EVar "words") (EApp (EApp (EApp (EVar "textAt") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 40)))) (ELit (LInt 40))))) (arm (PCons (PVar "op") PWild) ((GBool (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBinOp "==" (EVar "op") (ELit (LString "/=")))))) (EVar "True")) (arm (PCons (PVar "expected") (PCons (PVar "verb") PWild)) () (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "expected"))) (EApp (EApp (EVar "endsWith") (ELit (LString "expectEqual"))) (EVar "verb")))) (arm PWild () (EVar "False")))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "textAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "textAt" ((PVar "cs") (PVar "i") (PVar "width")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "i")) (EBinOp "+" (EVar "i") (EVar "width"))) (EVar "cs"))))
(DTypeSig false "hasGradingEvidence" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasGradingEvidence" ((PVar "text")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "anyMarker") (EVar "gradeEvidenceMarkers")) (EVar "text")) (EApp (EVar "hasOkIntTuple") (EVar "text"))) (EApp (EVar "gradesExitName") (EVar "text"))))
(DData Private "GateChunk" () ((variant "GateChunk" (ConNamed (field "file" (TyCon "String")) (field "name" (TyCon "String")) (field "callName" (TyApp (TyCon "Option") (TyCon "String"))) (field "line" (TyCon "Int")) (field "text" (TyCon "String"))))) ())
(DTypeSig false "startsChunk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsChunk" ((PVar "l")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "l"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EVar "False") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))) (DoExpr (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_"))))))))))
(DTypeSig false "identPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "identPrefix" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EVar "fromChars") (EApp (EApp (EApp (EVar "identPrefixGo") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0)))))))
(DTypeSig false "identPrefixGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "identPrefixGo" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "testLabel" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "testLabel" ((PVar "l")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\""))) (EVar "l")) (arm (PCons PWild (PCons (PVar "lbl") (PCons PWild PWild))) () (EApp (EVar "Some") (EVar "lbl"))) (arm PWild () (EVar "None"))))
(DTypeSig false "chunkNames" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "chunkNames" ((PVar "l")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "identPrefix") (EVar "l"))) (DoExpr (EIf (EBinOp "/=" (EVar "h") (ELit (LString "test"))) (ETuple (EVar "h") (EApp (EVar "Some") (EVar "h"))) (EMatch (EApp (EVar "testLabel") (EVar "l")) (arm (PCon "Some" (PVar "lbl")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "test ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "lbl")))) (ELit (LString ""))) (EVar "None"))) (arm (PCon "None") () (ETuple (EVar "h") (EApp (EVar "Some") (EVar "h")))))))))
(DTypeSig false "gateChunks" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk")))))
(DFunDef false "gateChunks" ((PVar "file") (PVar "ls")) (EApp (EVar "foldClauses") (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "ls")) (ELit (LInt 1)))))
(DTypeSig false "rawChunks" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "GateChunk"))))))
(DFunDef false "rawChunks" (PWild (PList) PWild) (EListLit))
(DFunDef false "rawChunks" ((PVar "file") (PCons (PVar "l") (PVar "ls")) (PVar "n")) (EIf (EApp (EVar "not") (EApp (EVar "startsChunk") (EVar "l"))) (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "chunkBody") (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (arm (PTuple (PVar "body") (PVar "rest") (PVar "n2")) () (EMatch (EApp (EVar "chunkNames") (EVar "l")) (arm (PTuple (PVar "nm") (PVar "cn")) () (EBinOp "::" (ERecordCreate "GateChunk" ((fa "file" (EVar "file")) (fa "name" (EVar "nm")) (fa "callName" (EVar "cn")) (fa "line" (EVar "n")) (fa "text" (EApp (EVar "joinNl") (EBinOp "::" (EVar "l") (EVar "body")))))) (EApp (EApp (EApp (EVar "rawChunks") (EVar "file")) (EVar "rest")) (EVar "n2"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chunkBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "chunkBody" ((PList) (PVar "n")) (ETuple (EListLit) (EListLit) (EVar "n")))
(DFunDef false "chunkBody" ((PCons (PVar "l") (PVar "ls")) (PVar "n")) (EIf (EApp (EVar "startsChunk") (EVar "l")) (ETuple (EListLit) (EBinOp "::" (EVar "l") (EVar "ls")) (EVar "n")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "chunkBody") (EVar "ls")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (arm (PTuple (PVar "body") (PVar "rest") (PVar "n2")) () (ETuple (EBinOp "::" (EVar "l") (EVar "body")) (EVar "rest") (EVar "n2")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "foldClauses" (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyApp (TyCon "List") (TyCon "GateChunk"))))
(DFunDef false "foldClauses" ((PList)) (EListLit))
(DFunDef false "foldClauses" ((PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EVar "foldClauses") (EVar "cs")) (arm (PList) () (EListLit (EVar "c"))) (arm (PCons (PVar "d") (PVar "rest")) () (EIf (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "c") "callName")) (EBinOp "==" (EFieldAccess (EVar "c") "callName") (EFieldAccess (EVar "d") "callName"))) (EBinOp "::" (EVariantUpdate "GateChunk" (EVar "c") ((fa "text" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "text"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "text"))) (ELit (LString "")))))) (EVar "rest")) (EBinOp "::" (EVar "c") (EBinOp "::" (EVar "d") (EVar "rest")))))))
(DTypeSig false "liveSpawn" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveSpawn" ((PVar "text")) (EApp (EApp (EVar "anyList") (EVar "liveSpawnLine")) (EApp (EVar "splitNl") (EVar "text"))))
(DTypeSig false "liveSpawnLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveSpawnLine" ((PVar "l")) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "liveSpawnAt") (EVar "m")) (EVar "l")))) (EVar "rawSpawnMarkers")))
(DTypeSig false "liveSpawnAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "liveSpawnAt" ((PVar "m") (PVar "l")) (EMatch (EApp (EApp (EVar "strSplit") (EVar "m")) (EVar "l")) (arm (PCons (PVar "before") (PCons PWild PWild)) () (EApp (EVar "not") (EApp (EVar "bindsWildcard") (EVar "before")))) (arm PWild () (EVar "False"))))
(DTypeSig false "bindsWildcard" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "bindsWildcard" ((PVar "prefix")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "prefix"))) (DoExpr (EApp (EApp (EApp (EVar "bindsWildcardGo") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))))
(DTypeSig false "bindsWildcardGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "bindsWildcardGo" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "False") (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "_"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "skipBlanks") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EVar "j")) (ELit (LChar "="))) (EBinOp "/=" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (ELit (LChar ">")))) (EApp (EApp (EVar "precededByLet") (EVar "cs")) (EVar "i"))) (EVar "True") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipBlanks" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipBlanks" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar " ")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipBlanksBack" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipBlanksBack" ((PVar "cs") (PVar "i")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar " ")))) (EApp (EApp (EVar "skipBlanksBack") (EVar "cs")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "precededByLet" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "precededByLet" ((PVar "cs") (PVar "i")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "skipBlanksBack") (EVar "cs")) (EVar "i"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 3)))) (EVar "cs")) (ELit (LChar "l")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar "e")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "t")))) (EBinOp "||" (EBinOp "==" (EVar "k") (ELit (LInt 3))) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "k") (ELit (LInt 4)))) (EVar "cs")))))))))
(DTypeSig false "containsWord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "containsWord" ((PVar "w") (PVar "haystack")) (EApp (EVar "wordBoundary") (EApp (EApp (EVar "strSplit") (EVar "w")) (EVar "haystack"))))
(DTypeSig false "wordBoundary" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "wordBoundary" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "endsIdent") (EVar "a"))) (EApp (EVar "not") (EApp (EVar "startsIdent") (EVar "b")))) (EApp (EVar "wordBoundary") (EBinOp "::" (EVar "b") (EVar "rest")))))
(DFunDef false "wordBoundary" (PWild) (EVar "False"))
(DTypeSig false "endsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "cs")))))))
(DTypeSig false "startsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))))))
(DTypeSig false "ungradedSpawnSites" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))
(DFunDef false "ungradedSpawnSites" ((PVar "gateFile") (PVar "gateText") (PVar "cs")) (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EVar "spawningChunk") (EVar "c")) (EApp (EApp (EApp (EApp (EVar "gateReaches") (EVar "gateFile")) (EVar "gateText")) (EVar "cs")) (EVar "c"))))) (EVar "cs"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "spawnAnswered") (EVar "gateFile")) (EVar "cs")) (EVar "c"))))) (EVar "sites")))))
(DTypeSig false "spawningChunk" (TyFun (TyCon "GateChunk") (TyCon "Bool")))
(DFunDef false "spawningChunk" ((PVar "c")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "c") "name") (ELit (LString "import"))) (EApp (EVar "liveSpawn") (EFieldAccess (EVar "c") "text"))))
(DTypeSig false "gateReaches" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyCon "Bool"))))))
(DFunDef false "gateReaches" ((PVar "gateFile") (PVar "gateText") (PVar "cs") (PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "c") "file") (EVar "gateFile")) (EApp (EApp (EVar "namedInGateText") (EVar "gateText")) (EVar "c"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "relayReaches") (EVar "gateText")) (EVar "c")) (EVar "d")))) (EVar "cs"))))
(DTypeSig false "namedInGateText" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "namedInGateText" ((PVar "gateText") (PVar "c")) (EMatch (EFieldAccess (EVar "c") "callName") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "nm")) () (EApp (EApp (EVar "containsWord") (EVar "nm")) (EVar "gateText")))))
(DTypeSig false "relayReaches" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "relayReaches" ((PVar "gateText") (PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EApp (EVar "namedInGateText") (EVar "gateText")) (EVar "d")) (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "spawnAnswered" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "spawnAnswered" ((PVar "gateFile") (PVar "cs") (PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "c") "text")) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EVar "gradesFor") (EVar "c")) (EVar "d")))) (EVar "cs"))) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "c") "file") (EVar "gateFile")) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "relaysFor") (EVar "cs")) (EVar "c")) (EVar "d")))) (EVar "cs")))))
(DTypeSig false "relaysFor" (TyFun (TyApp (TyCon "List") (TyCon "GateChunk")) (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool")))))
(DFunDef false "relaysFor" ((PVar "cs") (PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EApp (EVar "not") (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EVar "False") (EIf (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "d") "text")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "gradesFor") (EVar "d")) (EVar "e")))) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "gradesFor" (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "gradesFor" ((PVar "c") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "name") (ELit (LString "import"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "file") (EFieldAccess (EVar "c") "file")) (EBinOp "==" (EFieldAccess (EVar "d") "line") (EFieldAccess (EVar "c") "line"))) (EVar "False") (EIf (EApp (EVar "not") (EApp (EVar "hasGradingEvidence") (EFieldAccess (EVar "d") "text"))) (EVar "False") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EApp (EVar "namesOther") (EVar "c")) (EVar "d")) (EApp (EApp (EVar "namesOther") (EVar "d")) (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "namesOther" (TyFun (TyCon "GateChunk") (TyFun (TyCon "GateChunk") (TyCon "Bool"))))
(DFunDef false "namesOther" ((PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "b") "callName") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "nm")) () (EApp (EApp (EVar "containsWord") (EVar "nm")) (EFieldAccess (EVar "a") "text")))))
(DTypeSig false "siteError" (TyFun (TyCon "String") (TyFun (TyCon "GateChunk") (TyCon "String"))))
(DFunDef false "siteError" ((PVar "name") (PVar "c")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "c") "line")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "name"))) (ELit (LString "` spawns a process (via runVerb/boundedVerb/boundedInTree/runMedaka/checkRunBuild) but neither it, anything it calls, nor anything calling it reads the exit code or stderr that spawn returned — grade them too, e.g. via compiler_cli_test_support's expectCheck*/expectVerbExitStartsWith*/binaryRanClean or test_process's expectSpawnFails/expectSpawnOkLine"))))
(DData Abstract "ImportTarget" () ((variant "Followed" (ConPos (TyCon "String") (TyCon "String"))) (variant "Elsewhere" (ConPos)) (variant "Unresolvable" (ConPos))) ())
(DTypeSig false "gradeChunks" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "gradeChunks" ((PVar "resolve") (PVar "file") (PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "followImports") (EVar "resolve")) (EVar "file")) (EApp (EVar "importedModules") (EVar "ls"))) (arm (PTuple (PVar "errs") (PVar "helperChunks")) () (ETuple (EVar "errs") (EBinOp "++" (EApp (EApp (EVar "gateChunks") (EVar "file")) (EVar "ls")) (EVar "helperChunks"))))))
(DTypeSig false "followImports" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "followImports" ((PVar "resolve") (PVar "file") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "m") (PVar "ms"))) (EMatch (EApp (EApp (EApp (EVar "followOne") (EVar "resolve")) (EVar "file")) (EVar "m")) (arm (PTuple (PVar "errs") (PVar "cs")) () (EMatch (EApp (EVar "go") (EVar "ms")) (arm (PTuple (PVar "errs2") (PVar "cs2")) () (ETuple (EBinOp "++" (EVar "errs") (EVar "errs2")) (EBinOp "++" (EVar "cs") (EVar "cs2")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "followOne" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateChunk"))))))))
(DFunDef false "followOne" ((PVar "resolve") (PVar "file") (PVar "m")) (EMatch (EApp (EVar "resolve") (EVar "m")) (arm (PCon "Elsewhere") () (ETuple (EListLit) (EListLit))) (arm (PCon "Unresolvable") () (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which names no module file under the gate's own search roots, the stdlib, or a declared dependency — process grading cannot be checked through an import it cannot resolve")))) (EListLit))) (arm (PCon "Followed" (PVar "path") (PVar "src")) () (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "path") (EVar "file")) (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which resolves back to the gate module itself — an import cycle, which the loader rejects before any grading question arises")))) (EListLit)) (EIf (EApp (EApp (EApp (EVar "importsBack") (EVar "resolve")) (EVar "file")) (EApp (EVar "importedModules") (EVar "ls"))) (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "imports '")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "', which imports it back — an import cycle, which the loader rejects before any grading question arises")))) (EListLit)) (ETuple (EListLit) (EApp (EApp (EVar "gateChunks") (EVar "path")) (EVar "ls"))))))))))
(DTypeSig false "importsBack" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "importsBack" ((PVar "resolve") (PVar "file") (PVar "mods0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "m") (PVar "ms"))) (EMatch (EApp (EVar "resolve") (EVar "m")) (arm (PCon "Followed" (PVar "path") PWild) () (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "file")) (EApp (EVar "go") (EVar "ms")))) (arm PWild () (EApp (EVar "go") (EVar "ms"))))))) (EApp (EVar "go") (EVar "mods0"))))
(DTypeSig false "resolveGateImport" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget")))))))
(DFunDef false "resolveGateImport" ((PVar "root") (PVar "roots") (PVar "deps") (PVar "m")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "m")) (arm (PCon "Some" (PVar "p")) () (EMatch (EApp (EVar "readFile") (EVar "p")) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "Followed") (EApp (EApp (EVar "relToRoot") (EVar "root")) (EVar "p"))) (EVar "src"))) (arm (PCon "Err" PWild) () (EVar "Unresolvable")))) (arm (PCon "None") () (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib"))))) (EVar "m"))) (EVar "Elsewhere") (EVar "Unresolvable")))))
(DTypeSig false "relToRoot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relToRoot" ((PVar "root") (PVar "p")) (EBlock (DoLet false false (PVar "pre") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "p")) (EVar "p")))))
(DTypeSig false "nativeGradeErrors" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeGradeErrors" ((PVar "root") (PVar "g")) (EIf (EBinOp "/=" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": kind 'native' but its module cannot be read to check process grading: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "path"))) (DoLet false false (PVar "roots") (EApp (EVar "entrySearchRoots") (EVar "dir"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "dir")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "gradeViolations") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "resolveGateImport") (EVar "root")) (EVar "roots")) (EVar "deps")) (EVar "m")))) (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "g") "run")) (EVar "src")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "gradeViolations" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "gradeViolations" ((PVar "resolve") (PVar "name") (PVar "file") (PVar "src")) (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoLet false false (PVar "gateText") (EApp (EVar "joinNl") (EVar "ls"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "gradeChunks") (EVar "resolve")) (EVar "file")) (EVar "ls")) (arm (PTuple (PVar "errs") (PVar "cs")) () (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EVar "errs")) (EApp (EApp (EMethodRef "map") (EApp (EVar "siteError") (EVar "name"))) (EApp (EApp (EApp (EVar "ungradedSpawnSites") (EVar "file")) (EVar "gateText")) (EVar "cs")))))))))
(DTypeSig false "nativeGradeViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeGradeViolations" (PWild (PList)) (EListLit))
(DFunDef false "nativeGradeViolations" ((PVar "root") (PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EApp (EApp (EVar "nativeGradeErrors") (EVar "root")) (EVar "g")) (EApp (EApp (EVar "nativeGradeViolations") (EVar "root")) (EVar "gs"))))
(DTypeSig false "manifestReaders" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "manifestReaders" () (EListLit (ELit (LString "compiler/driver/loader.mdk")) (ELit (LString "compiler/driver/package_graph.mdk"))))
(DTypeSig false "gateInputs" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "gateInputs" ((PVar "root") (PVar "g")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EIf (EBinOp "==" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EApp (EApp (EApp (EVar "nativeInputs") (EVar "root")) (EVar "g")) (EVar "src")) (EBlock (DoLet false false (PVar "live") (EApp (EApp (EVar "filterList") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EApp (EVar "trimAscii") (EVar "l")))))) (EApp (EVar "splitNl") (EVar "src")))) (DoExpr (EApp (EApp (EVar "rootedPaths") (EVar "shellRootMarkers")) (EApp (EVar "joinNl") (EVar "live")))))))))
(DTypeSig false "nativeInputs" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nativeInputs" ((PVar "root") (PVar "g") (PVar "src")) (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoLet false false (PVar "text") (EApp (EVar "joinNl") (EVar "ls"))) (DoLet false false (PVar "roots") (EApp (EVar "entrySearchRoots") (EApp (EVar "dirOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))))) (DoLet false false (PVar "readers") (EIf (EApp (EApp (EVar "strContains") (ELit (LString "medaka.toml"))) (EVar "text")) (EVar "manifestReaders") (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "rootedPaths") (EVar "nativeRootMarkers")) (EVar "text")) (EVar "readers")) (EApp (EApp (EApp (EVar "followedPaths") (EVar "root")) (EVar "roots")) (EApp (EVar "importedModules") (EVar "ls")))))))
(DTypeSig false "followedPaths" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "followedPaths" ((PVar "root") (PVar "roots") (PVar "ms")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (EApp (EVar "relToRoot") (EVar "root"))) (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "m"))))) (EVar "ms")))
(DTypeSig false "treeFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "treeFiles" (PWild (PList)) (EApp (EVar "Ok") (EVar "omEmpty")))
(DFunDef false "treeFiles" ((PVar "root") (PVar "paths")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "files")) (EApp (EApp (EVar "omFromNames") (EVar "files")) (EVar "omEmpty")))) (EApp (EApp (EVar "gitLsFiles") (EVar "root")) (EBinOp "++" (EListLit (ELit (LString "-c")) (ELit (LString "-o")) (ELit (LString "--exclude-standard")) (ELit (LString "--"))) (EVar "paths")))))
(DTypeSig false "unnamedInputViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedInputViolations" ((PVar "root") (PVar "gates")) (EBlock (DoLet false false (PVar "inputs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (ETuple (EVar "g") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "gateInputs") (EVar "root")) (EVar "g")))))) (EVar "gates"))) (DoExpr (EMatch (EApp (EApp (EVar "treeFiles") (EVar "root")) (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "inputs")))) (arm (PCon "Err" (PVar "e")) () (EListLit (EVar "e"))) (arm (PCon "Ok" (PVar "files")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "g") (PVar "ps"))) (EApp (EApp (EApp (EApp (EVar "unnamedInputs") (EVar "files")) (EVar "gates")) (EVar "g")) (EVar "ps")))) (EVar "inputs")))))))
(DTypeSig false "unnamedInputs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "unnamedInputs" ((PVar "files") (PVar "gates") (PVar "g") (PVar "ps")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": reads "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", which no `sources` or `corpus` entry of its row names"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "p")) (EVar "files")) (EApp (EApp (EApp (EVar "isUnnamed") (EVar "gates")) (EVar "g")) (EVar "p"))))) (EVar "ps"))))
(DTypeSig false "isUnnamed" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isUnnamed" ((PVar "gates") (PVar "g") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "runsWholeSuite") (EVar "p"))) (EApp (EVar "isEmptyStrs") (EApp (EVar "hitReasons") (EApp (EApp (EVar "pathHit") (EVar "p")) (EVar "g"))))) (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".sh"))) (EVar "p")) (EApp (EVar "not") (EApp (EVar "isMappedBy") (EApp (EApp (EVar "explainPathHits") (EVar "p")) (EVar "gates"))))))))
(DTypeSig false "runsWholeSuite" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "runsWholeSuite" ((PVar "p")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "blastHit") (EVar "blastRadiusPrefixes")) (EVar "p"))) (EApp (EVar "isScopingPath") (EVar "p"))))
(DTypeSig false "unnamedProbeViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedProbeViolations" ((PVar "root") (PVar "gates")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unnamedProbe") (EVar "root"))) (EApp (EApp (EVar "filterList") (EVar "isProbeGate")) (EVar "gates"))))
(DTypeSig false "isProbeGate" (TyFun (TyCon "Gate") (TyCon "Bool")))
(DFunDef false "isProbeGate" ((PVar "g")) (EBinOp "&&" (EApp (EApp (EVar "anyEqStr") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EApp (EVar "not") (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "oracles")))))
(DTypeSig false "unnamedProbe" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedProbe" ((PVar "root") (PVar "g")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "compiler/entries/")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ".mdk"))))) (EFieldAccess (EVar "g") "oracles"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "namesProbeModule") (EVar "root")) (EVar "g")) (EVar "entries")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": reads the probes "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EFieldAccess (EVar "g") "oracles")))) (ELit (LString ", and no `sources` entry names a module they are built from"))))))))
(DTypeSig false "namesProbeModule" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "namesProbeModule" ((PVar "root") (PVar "g") (PVar "entries")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "seen") (PCons (PVar "p") (PVar "ps"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "p")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "ps")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "runsWholeSuite") (EVar "p"))) (EApp (EApp (EDictApp "any") (EApp (EVar "sourceClaims") (EVar "p"))) (EFieldAccess (EVar "g") "sources"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "p")) (ELit LUnit)) (EVar "seen"))) (EBinOp "++" (EApp (EApp (EVar "probeImports") (EVar "root")) (EVar "p")) (EVar "ps"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "entries"))))
(DTypeSig false "probeImports" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "probeImports" ((PVar "root") (PVar "p")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "p"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "followedPaths") (EVar "root")) (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler"))))) (EApp (EVar "importedModules") (EApp (EVar "stripComments") (EVar "src")))))))
(DTypeSig false "verifyClasses" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "verifyClasses" ((PVar "root") (PVar "gates") (PVar "shs")) (EMatch (EApp (EVar "gateCandidates") (EVar "root")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "could not enumerate gate candidates: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "cands")) () (EBlock (DoLet false false (PVar "tools") (EApp (EVar "toolNames") (EVar "root"))) (DoLet false false (PVar "runs") (EApp (EVar "allRuns") (EVar "gates"))) (DoLet false false (PVar "known") (EApp (EVar "knownOracles") (EVar "root"))) (DoExpr (EApp (EVar "Ok") (EListLit (ETuple (ELit (LString "unenrolled gate scripts")) (EApp (EApp (EApp (EVar "unenrolledViolations") (EVar "tools")) (EVar "runs")) (EVar "cands"))) (ETuple (ELit (LString "missing run targets")) (EApp (EApp (EVar "runTargetViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "missing oracle targets")) (EApp (EApp (EVar "oracleTargetViolations") (EVar "known")) (EVar "gates"))) (ETuple (ELit (LString "missing corpus targets")) (EApp (EApp (EVar "corpusTargetViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "unreachable entries")) (EApp (EApp (EVar "reachabilityViolations") (EVar "gates")) (EVar "gates"))) (ETuple (ELit (LString "duplicate entry names")) (EApp (EVar "duplicateNameViolations") (EVar "gates"))) (ETuple (ELit (LString "duplicate baselineKeys")) (EApp (EVar "duplicateBaselineKeyViolations") (EVar "gates"))) (ETuple (ELit (LString "unsafe entry names")) (EApp (EApp (EVar "unsafeNameViolations") (EVar "gates")) (EVar "shs"))) (ETuple (ELit (LString "invalid cost class")) (EApp (EVar "invalidCostViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid tiers")) (EApp (EVar "invalidTiersViolations") (EVar "gates"))) (ETuple (ELit (LString "unselectable merge-tier gates")) (EApp (EVar "unselectableViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid migration class")) (EApp (EVar "invalidMigrationViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid link profile")) (EApp (EVar "invalidLinkViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid prepare")) (EApp (EVar "invalidPrepareViolations") (EVar "gates"))) (ETuple (ELit (LString "unpaired shell-because")) (EApp (EApp (EApp (EVar "pairedHeaderViolations") (EVar "shellPairing")) (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "unpaired blocked-because")) (EApp (EApp (EApp (EVar "pairedHeaderViolations") (EVar "blockedPairing")) (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "native gate stdout-only grading")) (EApp (EApp (EVar "nativeGradeViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "gate inputs its row does not name")) (EApp (EApp (EVar "unnamedInputViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "probes its row names no module of")) (EApp (EApp (EVar "unnamedProbeViolations") (EVar "root")) (EVar "gates"))))))))))
(DTypeSig false "renderClass" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))
(DFunDef false "renderClass" ((PTuple (PVar "title") (PList))) (EBinOp "++" (EBinOp "++" (ELit (LString "OK    ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ": 0\n"))))
(DFunDef false "renderClass" ((PTuple (PVar "title") (PVar "vs"))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "joinNl") (EApp (EVar "indentedNames") (EVar "vs")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FAIL  ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "vs"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString "\n"))))))
(DTypeSig false "renderClasses" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "String")))
(DFunDef false "renderClasses" ((PList)) (ELit (LString "")))
(DFunDef false "renderClasses" ((PCons (PVar "c") (PVar "cs"))) (EBinOp "++" (EApp (EVar "renderClass") (EVar "c")) (EApp (EVar "renderClasses") (EVar "cs"))))
(DTypeSig false "totalViolations" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Int")))
(DFunDef false "totalViolations" ((PList)) (ELit (LInt 0)))
(DFunDef false "totalViolations" ((PCons (PTuple PWild (PVar "vs")) (PVar "cs"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "vs")) (EApp (EVar "totalViolations") (EVar "cs"))))
(DTypeSig false "verifyOutput" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "verifyOutput" ((PVar "root") (PVar "gates") (PVar "shs")) (EMatch (EApp (EApp (EApp (EVar "verifyClasses") (EVar "root")) (EVar "gates")) (EVar "shs")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))))) (arm (PCon "Ok" (PVar "classes")) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "totalViolations") (EVar "classes"))) (DoLet false false (PVar "body") (EApp (EVar "renderClasses") (EVar "classes"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Ok") (EBinOp "++" (EVar "body") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: OK — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "gates"))))) (ELit (LString " entries, 0 violations.\n"))))) (EApp (EVar "Err") (EBinOp "++" (EVar "body") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: FAIL — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " violation(s) across "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "gates"))))) (ELit (LString " entries.\n")))))))))))
(DData Private "VerifyArgs" () ((variant "VerifyArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "verifyArgSpec" (TyCon "ArgSpec"))
(DFunDef false "verifyArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate verify"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path")))))))
(DTypeSig false "verifyMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "verifyMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate verify: --registry needs a path")))))
(DTypeSig false "parseVerifyArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VerifyArgs"))))
(DFunDef false "parseVerifyArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "verifyArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "verifyArgSpec")) (EVar "verifyMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "VerifyArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))))))) (arm (PCons (PVar "p") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "unknownFlagMessage") (EVar "verifyArgSpec")) (EVar "p"))))))))
(DTypeSig false "verifyCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "verifyCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "parseVerifyArgs") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "verify"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EVar "parseShards") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "shs")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "emit") (EApp (EApp (EApp (EVar "verifyOutput") (EVar "root")) (EVar "gates")) (EVar "shs"))))))))))))))))
(DTypeSig true "blastRadiusPrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "blastRadiusPrefixes" () (EListLit (ELit (LString "compiler/support/*")) (ELit (LString "compiler/entries/*")) (ELit (LString "stdlib/*")) (ELit (LString "runtime/*"))))
(DTypeSig false "blastHit" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "blastHit" ((PList) PWild) (EVar "None"))
(DFunDef false "blastHit" ((PCons (PVar "p") (PVar "ps")) (PVar "path")) (EIf (EApp (EApp (EVar "globMatch") (EVar "p")) (EVar "path")) (EApp (EVar "Some") (EVar "p")) (EApp (EApp (EVar "blastHit") (EVar "ps")) (EVar "path"))))
(DTypeSig true "isProsePath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isProsePath" ((PVar "p")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "test/"))) (EVar "p")) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "docs/spec/SYNTAX.md"))) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "compiler/DIAGNOSTIC-CODES-DESIGN.md"))) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "docs/ops/LINT-RULES.md"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "docs/guide/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "docs/advanced/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p"))) (EVar "False") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "docs/"))) (EVar "p")) (EVar "True") (EIf (EBinOp "==" (EVar "p") (ELit (LString "LICENSE"))) (EVar "True") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "LICENSE."))) (EVar "p")) (EVar "True") (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p")) (EVar "True") (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))))
(DTypeSig true "proseVerdict" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "proseVerdict" ((PVar "p")) (EIf (EApp (EVar "isProsePath") (EVar "p")) (ELit (LString "PROSE\n")) (ELit (LString "NONDOC\n"))))
(DTypeSig true "wholeTreeGlob" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "wholeTreeGlob" ((PVar "g")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "*"))) (EVar "g")) (EApp (EApp (EVar "startsWith") (ELit (LString "compiler/*"))) (EVar "g"))) (EApp (EApp (EVar "startsWith") (ELit (LString "test/*"))) (EVar "g"))))
(DTypeSig true "isSiblingTest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSiblingTest" ((PVar "p")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "compiler/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "p"))))
(DTypeSig false "sourceClaims" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "sourceClaims" ((PVar "path") (PVar "s")) (EBinOp "&&" (EApp (EApp (EVar "globMatch") (EVar "s")) (EVar "path")) (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isSiblingTest") (EVar "path"))) (EApp (EApp (EVar "startsWith") (ELit (LString "*"))) (EVar "s"))) (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "s")))))
(DTypeSig false "sourceMatches" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceMatches" ((PVar "whole") (PVar "path") (PVar "ss")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "sources:")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "wholeTreeGlob") (EVar "s")) (EVar "whole")) (EApp (EApp (EVar "sourceClaims") (EVar "path")) (EVar "s"))))) (EVar "ss"))))
(DTypeSig true "underDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "underDir" ((PVar "d") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "d")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig false "corpusMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "corpusMatches" (PWild (PList)) (EListLit))
(DFunDef false "corpusMatches" ((PVar "path") (PCons (PVar "c") (PVar "cs"))) (EIf (EApp (EApp (EVar "underDir") (EVar "c")) (EVar "path")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "corpus:")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ""))) (EApp (EApp (EVar "corpusMatches") (EVar "path")) (EVar "cs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "corpusMatches") (EVar "path")) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "runMatches" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "runMatches" ((PVar "path") (PVar "g")) (EIf (EBinOp "==" (EVar "path") (EFieldAccess (EVar "g") "run")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "run:")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (EListLit)))
(DTypeSig false "oracleMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "oracleMatches" ((PVar "path") (PVar "os")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "oracle:")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "==" (EVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "compiler/entries/")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ".mdk")))))) (EVar "os"))))
(DTypeSig false "targetedReasons" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "targetedReasons" ((PVar "path") (PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "sourceMatches") (EVar "False")) (EVar "path")) (EFieldAccess (EVar "g") "sources")) (EApp (EApp (EVar "corpusMatches") (EVar "path")) (EFieldAccess (EVar "g") "corpus"))) (EApp (EApp (EVar "runMatches") (EVar "path")) (EVar "g"))) (EApp (EApp (EVar "oracleMatches") (EVar "path")) (EFieldAccess (EVar "g") "oracles"))))
(DData Private "PathHit" () ((variant "PathHit" (ConNamed (field "gate" (TyCon "Gate")) (field "targeted" (TyApp (TyCon "List") (TyCon "String"))) (field "wholeTree" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "explainPathHits" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "PathHit")))))
(DFunDef false "explainPathHits" ((PVar "path") (PVar "gates")) (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EVar "not") (EApp (EVar "isEmptyStrs") (EApp (EVar "hitReasons") (EVar "h")))))) (EApp (EApp (EMethodRef "map") (EApp (EVar "pathHit") (EVar "path"))) (EVar "gates"))))
(DTypeSig false "pathHit" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyCon "PathHit"))))
(DFunDef false "pathHit" ((PVar "path") (PVar "g")) (ERecordCreate "PathHit" ((fa "gate" (EVar "g")) (fa "targeted" (EApp (EApp (EVar "targetedReasons") (EVar "path")) (EVar "g"))) (fa "wholeTree" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ", whole-tree"))))) (EApp (EApp (EApp (EVar "sourceMatches") (EVar "True")) (EVar "path")) (EFieldAccess (EVar "g") "sources")))))))
(DTypeSig false "hitReasons" (TyFun (TyCon "PathHit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hitReasons" ((PVar "h")) (EBinOp "++" (EFieldAccess (EVar "h") "targeted") (EFieldAccess (EVar "h") "wholeTree")))
(DTypeSig false "isMappedBy" (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "Bool")))
(DFunDef false "isMappedBy" ((PVar "hits")) (EApp (EApp (EDictApp "any") (ELam ((PVar "h")) (EApp (EVar "not") (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "h") "targeted"))))) (EVar "hits")))
(DTypeSig false "runsOnPr" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyCon "Bool"))))
(DFunDef false "runsOnPr" ((PVar "path") (PVar "g")) (EBinOp "||" (EApp (EApp (EVar "anyEqStr") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EBinOp "==" (EVar "path") (EFieldAccess (EVar "g") "run"))))
(DTypeSig false "fieldHit" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldHit" (PWild (PCon "False")) (EListLit))
(DFunDef false "fieldHit" ((PVar "field") (PCon "True")) (EListLit (EVar "field")))
(DTypeSig false "matchedFields" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "matchedFields" ((PVar "tok") (PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "fieldHit") (ELit (LString "run"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "run"))) (EApp (EApp (EVar "fieldHit") (ELit (LString "name"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "name")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "area"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "area")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "project"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "project")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "tiers"))) (EApp (EApp (EVar "anyEqStr") (EVar "tok")) (EFieldAccess (EVar "g") "tiers")))))
(DTypeSig false "anyEqStr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "anyEqStr" (PWild (PList)) (EVar "False"))
(DFunDef false "anyEqStr" ((PVar "tok") (PCons (PVar "x") (PVar "xs"))) (EBinOp "||" (EBinOp "==" (EVar "tok") (EVar "x")) (EApp (EApp (EVar "anyEqStr") (EVar "tok")) (EVar "xs"))))
(DTypeSig false "explainMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyTuple (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "explainMatches" (PWild (PList)) (EListLit))
(DFunDef false "explainMatches" ((PVar "tok") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "fs") (EApp (EApp (EVar "matchedFields") (EVar "tok")) (EVar "g"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "explainMatches") (EVar "tok")) (EVar "gs"))) (DoExpr (EIf (EApp (EVar "isEmptyStrs") (EVar "fs")) (EVar "rest") (EBinOp "::" (ETuple (EVar "g") (EVar "fs")) (EVar "rest"))))))
(DTypeSig false "isEmptyHits" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Bool")))
(DFunDef false "isEmptyHits" ((PList)) (EVar "True"))
(DFunDef false "isEmptyHits" (PWild) (EVar "False"))
(DTypeSig false "renderHit" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Gate") (TyCon "String")) (TyFun (TyCon "PathHit") (TyCon "String")))))
(DFunDef false "renderHit" ((PVar "path") (PVar "extra") (PVar "h")) (EBlock (DoLet false false (PVar "tag") (EIf (EApp (EApp (EVar "runsOnPr") (EVar "path")) (EFieldAccess (EVar "h") "gate")) (ELit (LString "GATE   ")) (ELit (LString "NIGHTLY")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "h") "gate") "name"))) (ELit (LString "  ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "hitReasons") (EVar "h"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "extra") (EFieldAccess (EVar "h") "gate")))) (ELit (LString ")\n"))))))
(DTypeSig false "renderHits" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Gate") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String")))))
(DFunDef false "renderHits" ((PVar "path") (PVar "extra") (PVar "hits")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "renderHit") (EVar "path")) (EVar "extra"))) (EVar "hits"))))
(DTypeSig false "noExtra" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "noExtra" (PWild) (ELit (LString "")))
(DTypeSig false "blastExtra" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "blastExtra" ((PVar "g")) (EIf (EApp (EVar "isEmptyStrs") (EFieldAccess (EVar "g") "toolchain")) (EBinOp "++" (EBinOp "++" (ELit (LString "; cost ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; cost ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString "; toolchain "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EFieldAccess (EVar "g") "toolchain")))) (ELit (LString "")))))
(DTypeSig false "renderTokenLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "String")))
(DFunDef false "renderTokenLines" ((PList)) (ELit (LString "")))
(DFunDef false "renderTokenLines" ((PCons (PTuple (PVar "g") (PVar "fs")) (PVar "hs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  TOKEN     ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "  (selector field: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "fs")))) (ELit (LString ")\n"))) (EApp (EVar "renderTokenLines") (EVar "hs"))))
(DTypeSig false "tokenSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String"))))
(DFunDef false "tokenSection" ((PVar "tok") (PVar "gates")) (EBlock (DoLet false false (PVar "hits") (EApp (EApp (EVar "explainMatches") (EVar "tok")) (EVar "gates"))) (DoExpr (EIf (EApp (EVar "isEmptyHits") (EVar "hits")) (ELit (LString "")) (EApp (EVar "renderTokenLines") (EVar "hits"))))))
(DTypeSig false "blastNote" (TyCon "String"))
(DFunDef false "blastNote" () (EBinOp "++" (ELit (LString "  (registry-level policy, not per-entry data: a blast-radius path runs the\n")) (ELit (LString "   WHOLE suite whatever any entry's sources say — design doc §2.)\n"))))
(DTypeSig false "failOpenNote" (TyCon "String"))
(DFunDef false "failOpenNote" () (EBinOp "++" (ELit (LString "  (no entry's sources/corpus claims this path and it is not prose, so the\n")) (ELit (LString "   selection FAILS OPEN to the whole suite — never a silent empty set.)\n"))))
(DTypeSig false "inlangNote" (TyCon "String"))
(DFunDef false "inlangNote" () (EBinOp "++" (ELit (LString "  (a test module of the compiler: `make test` runs it, and no binary links it,\n")) (ELit (LString "   so only a gate that names test modules or the whole tree reads it.)\n"))))
(DTypeSig false "proseNote" (TyCon "String"))
(DFunDef false "proseNote" () (EBinOp "++" (ELit (LString "  (prose: no entry claims it and it cannot widen the suite — ci.yml's own\n")) (ELit (LString "   docs allowlist, `detect` job.)\n"))))
(DTypeSig true "explainOutput" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String"))))
(DFunDef false "explainOutput" ((PVar "path") (PVar "gates")) (EBlock (DoLet false false (PVar "hits") (EApp (EApp (EVar "explainPathHits") (EVar "path")) (EVar "gates"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "verdictLines") (EVar "path")) (EVar "hits")) (EApp (EApp (EVar "tokenSection") (EVar "path")) (EVar "gates"))))))
(DTypeSig false "verdictLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String"))))
(DFunDef false "verdictLines" ((PVar "path") (PVar "hits")) (EIf (EApp (EVar "isSiblingTest") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  INLANG    ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "inlangNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "blastHit") (EVar "blastRadiusPrefixes")) (EVar "path")) (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FULL      blast-radius:")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "\n"))) (EVar "blastNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "blastExtra")) (EVar "hits")))) (arm (PCon "None") () (EApp (EApp (EVar "mappingLines") (EVar "path")) (EVar "hits")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mappingLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String"))))
(DFunDef false "mappingLines" ((PVar "path") (PVar "hits")) (EIf (EApp (EVar "isMappedBy") (EVar "hits")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits")) (EIf (EApp (EVar "isProsePath") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  UNMAPPED  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "proseNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  UNMAPPED  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n  FULL      unmatched-non-prose:"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "failOpenNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Private "ExplainArgs" () ((variant "ExplainArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "path" (TyApp (TyCon "Option") (TyCon "String"))) (field "prose" (TyCon "Bool"))))) ())
(DTypeSig false "explainArgSpec" (TyCon "ArgSpec"))
(DFunDef false "explainArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate explain"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--prose")))) (ELit (LString "print only the PROSE/NONDOC verdict")))))))
(DTypeSig false "explainMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "explainMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate explain: --registry needs a path")))))
(DTypeSig false "parseExplainArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExplainArgs"))))
(DFunDef false "parseExplainArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "explainArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "explainArgSpec")) (EVar "explainMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "ExplainArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "path" (EVar "None")) (fa "prose" (EApp (EApp (EVar "flag") (ELit (LString "--prose"))) (EVar "a"))))))) (arm (PList (PVar "p")) () (EApp (EVar "Ok") (ERecordCreate "ExplainArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "path" (EApp (EVar "Some") (EVar "p"))) (fa "prose" (EApp (EApp (EVar "flag") (ELit (LString "--prose"))) (EVar "a"))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "medaka gate explain: expected exactly one <path> argument"))))))))
(DTypeSig true "explainRelative" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "explainRelative" ((PVar "root") (PVar "canon")) (EBlock (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "root") (ELit (LString "/"))) (ELit (LString "/")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))))) (DoExpr (EIf (EBinOp "==" (EVar "canon") (EVar "root")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate explain: ")) (EApp (EVar "$core.display") (EVar "canon"))) (ELit (LString " is the repo root itself, not a path in it")))) (EApp (EApp (EVar "okOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate explain: ")) (EApp (EVar "$core.display") (EVar "canon"))) (ELit (LString " is outside the repo root "))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "")))) (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "canon")))))))
(DTypeSig false "realAbsolute" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realAbsolute" ((PVar "tok")) (EBlock (DoLet false false (PVar "norm") (EApp (EVar "normalize") (EVar "tok"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "norm")) (EApp (EVar "canonicalOrSelf") (EVar "norm")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "norm"))) (DoExpr (EApp (EApp (EVar "childOf") (EApp (EVar "canonicalOrSelf") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "/")) (EVar "dir")))) (EApp (EVar "baseOf") (EVar "norm")))))))))
(DTypeSig false "childOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "childOf" ((PVar "dir") (PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))))
(DTypeSig true "explainTargetIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "explainTargetIn" ((PVar "root") (PVar "tok")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "tok")) (EApp (EApp (EVar "explainRelative") (EVar "root")) (EApp (EVar "realAbsolute") (EVar "tok"))) (EApp (EVar "Ok") (EVar "tok"))))
(DTypeSig false "explainTarget" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "explainTarget" ((PVar "tok")) (EApp (EApp (EVar "explainTargetIn") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))) (EVar "tok")))
(DTypeSig false "explainCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "explainCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "parseExplainArgs") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "path") (arm (PCon "None") () (EApp (EVar "emit") (EApp (EVar "Err") (ELit (LString "usage: medaka gate explain <path> [--prose] [--registry <path>]"))))) (arm (PCon "Some" (PVar "raw")) () (EMatch (EApp (EVar "explainTarget") (EVar "raw")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "tok")) () (EIf (EFieldAccess (EVar "a") "prose") (EApp (EVar "putStr") (EApp (EVar "proseVerdict") (EVar "tok"))) (EBlock (DoLet false false (PVar "path") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "explain"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate explain: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "gates")) () (EApp (EVar "putStr") (EApp (EApp (EVar "explainOutput") (EVar "tok")) (EVar "gates")))))))))))))))))
(DTypeSig false "compilerProject" (TyCon "String"))
(DFunDef false "compilerProject" () (ELit (LString "compiler")))
(DTypeSig false "directHits" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "directHits" ((PList) PWild) (EListLit))
(DFunDef false "directHits" ((PCons (PVar "p") (PVar "ps")) (PVar "path")) (EIf (EBinOp "==" (EVar "p") (EVar "compilerProject")) (EApp (EApp (EVar "directHits") (EVar "ps")) (EVar "path")) (EIf (EApp (EApp (EVar "underDir") (EVar "p")) (EVar "path")) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "directHits") (EVar "ps")) (EVar "path"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "directHits") (EVar "ps")) (EVar "path")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "selectedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "selectedBy" ((PVar "univ") (PVar "path")) (EMatch (EApp (EApp (EVar "directHits") (EVar "univ")) (EVar "path")) (arm (PList) () (EIf (EApp (EApp (EVar "contains") (EVar "compilerProject")) (EVar "univ")) (EListLit (EVar "compilerProject")) (EListLit))) (arm (PVar "hits") () (EVar "hits"))))
(DTypeSig false "concatHits" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "concatHits" (PWild (PList)) (EListLit))
(DFunDef false "concatHits" ((PVar "univ") (PCons (PVar "path") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "selectedBy") (EVar "univ")) (EVar "path")) (EApp (EApp (EVar "concatHits") (EVar "univ")) (EVar "rest"))))
(DTypeSig true "isScopingPath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isScopingPath" ((PVar "path")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "underDir") (ELit (LString ".github"))) (EVar "path")) (EBinOp "==" (EVar "path") (ELit (LString "test/gates.toml")))) (EBinOp "==" (EVar "path") (ELit (LString "test/preflight.sh")))))
(DTypeSig false "failsOpen" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "failsOpen" ((PVar "path")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "isScopingPath") (EVar "path"))) (EApp (EVar "isLinkedRuntimePath") (EVar "path"))))
(DTypeSig false "isLinkedRuntimePath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLinkedRuntimePath" ((PVar "path")) (EBinOp "&&" (EApp (EApp (EVar "underDir") (ELit (LString "runtime"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "underDir") (ELit (LString "runtime/vm"))) (EVar "path")))))
(DTypeSig true "reachIsFailOpen" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "reachIsFailOpen" ((PVar "paths")) (EBinOp "||" (EApp (EVar "isEmptyStrs") (EVar "paths")) (EApp (EApp (EVar "anyList") (EVar "failsOpen")) (EVar "paths"))))
(DTypeSig false "anyIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "anyIn" ((PList) PWild) (EVar "False"))
(DFunDef false "anyIn" ((PCons (PVar "x") (PVar "xs")) (PVar "sel")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "x")) (EVar "sel")) (EApp (EApp (EVar "anyIn") (EVar "xs")) (EVar "sel"))))
(DTypeSig false "edgeAdds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "edgeAdds" ((PList) PWild) (EListLit))
(DFunDef false "edgeAdds" ((PCons (PTuple (PVar "lhs") (PVar "rhs")) (PVar "rest")) (PVar "sel")) (EIf (EApp (EApp (EVar "anyIn") (EVar "rhs")) (EVar "sel")) (EBinOp "::" (EVar "lhs") (EApp (EApp (EVar "edgeAdds") (EVar "rest")) (EVar "sel"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "edgeAdds") (EVar "rest")) (EVar "sel")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "closeGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closeGo" ((PVar "fuel") (PVar "deps") (PVar "ces") (PVar "sel")) (EIf (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EVar "sel") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "nxt") (EApp (EVar "sortUniqS") (EBinOp "++" (EBinOp "++" (EVar "sel") (EApp (EApp (EVar "edgeAdds") (EVar "deps")) (EVar "sel"))) (EApp (EApp (EVar "edgeAdds") (EVar "ces")) (EVar "sel"))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "nxt")) (EApp (EVar "listLen") (EVar "sel"))) (EVar "sel") (EApp (EApp (EApp (EApp (EVar "closeGo") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "deps")) (EVar "ces")) (EVar "nxt"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "reachProjects" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "reachProjects" ((PVar "univ") (PVar "deps") (PVar "ces") (PVar "paths")) (EBlock (DoLet false false (PVar "all") (EApp (EVar "sortUniqS") (EVar "univ"))) (DoExpr (EIf (EApp (EVar "reachIsFailOpen") (EVar "paths")) (EDictApp "all") (EApp (EApp (EApp (EApp (EVar "closeGo") (EBinOp "+" (EApp (EVar "listLen") (EDictApp "all")) (ELit (LInt 1)))) (EVar "deps")) (EVar "ces")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "concatHits") (EDictApp "all")) (EVar "paths"))))))))
(DTypeSig true "projectUniverse" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "projectUniverse" ((PVar "gs")) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "project"))) (EVar "gs"))))
(DTypeSig true "corpusProjectEdges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "corpusProjectEdges" (PWild (PList)) (EListLit))
(DFunDef false "corpusProjectEdges" ((PVar "univ") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "cs") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "contains") (EVar "c")) (EVar "univ")))) (EFieldAccess (EVar "g") "corpus"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "corpusProjectEdges") (EVar "univ")) (EVar "gs"))) (DoExpr (EIf (EApp (EVar "isEmptyStrs") (EVar "cs")) (EVar "rest") (EBinOp "::" (ETuple (EFieldAccess (EVar "g") "project") (EVar "cs")) (EVar "rest"))))))
(DTypeSig false "projectForRoot" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "projectForRoot" ((PVar "root") (PVar "xs0") (PVar "dr")) (EApp (EApp (EDictApp "find") (ELam ((PVar "q")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "q"))) (EApp (EVar "canonicalOrSelf") (EVar "dr"))))) (EVar "xs0")))
(DTypeSig false "depRootsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "depRootsOf" ((PList)) (EListLit))
(DFunDef false "depRootsOf" ((PCons (PTuple PWild (PVar "r")) (PVar "rest"))) (EBinOp "::" (EVar "r") (EApp (EVar "depRootsOf") (EVar "rest"))))
(DTypeSig false "depProjectsGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depProjectsGo" ((PVar "root") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "dr") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "projectForRoot") (EVar "root")) (EVar "univ")) (EVar "dr")) (arm (PCon "Some" (PVar "q")) () (EBinOp "::" (EVar "q") (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "depProjectsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depProjectsOf" ((PVar "root") (PVar "univ") (PVar "p")) (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "depProjectsGo") (EVar "root")) (EVar "univ")) (EApp (EVar "depRootsOf") (EApp (EVar "readDeps") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "p")))))))
(DTypeSig false "projectDepEdges" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "projectDepEdges" ((PVar "root") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "p") (PVar "ps"))) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EApp (EVar "depProjectsOf") (EVar "root")) (EVar "univ")) (EVar "p"))) (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ps"))) (DoExpr (EIf (EApp (EVar "isEmptyStrs") (EVar "ds")) (EVar "rest") (EBinOp "::" (ETuple (EVar "p") (EVar "ds")) (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "renderProjects" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "renderProjects" ((PList)) (ELit (LString "")))
(DFunDef false "renderProjects" ((PCons (PVar "p") (PVar "ps"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "\n"))) (EApp (EVar "renderProjects") (EVar "ps"))))
(DTypeSig false "reachJson" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "reachJson" ((PVar "failOpen") (PVar "paths") (PVar "projects")) (EBinOp "++" (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "projects")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "projects")))) (ETuple (ELit (LString "failOpen")) (EApp (EVar "JBool") (EVar "failOpen"))) (ETuple (ELit (LString "changed")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "paths"))))))) (ELit (LString "\n"))))
(DData Private "ReachArgs" () ((variant "ReachArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "root" (TyApp (TyCon "Option") (TyCon "String"))) (field "json" (TyCon "Bool")) (field "pathsFrom" (TyApp (TyCon "Option") (TyCon "String"))) (field "paths" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "reachArgSpec" (TyCon "ArgSpec"))
(DFunDef false "reachArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "withTrailing") (EVar "TrailingAfterSeparator")) (EApp (EApp (EVar "spec") (ELit (LString "gate reach"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--root")))) (ELit (LString "PATH"))) (ELit (LString "override MEDAKA_ROOT"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--paths-from")))) (ELit (LString "PATH"))) (ELit (LString "read changed paths from a file"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit JSON"))))))))
(DTypeSig false "parseReachArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReachArgs"))))
(DFunDef false "parseReachArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "reachArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "reachRewriteErr") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (ERecordCreate "ReachArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "root" (EApp (EApp (EVar "flagValue") (ELit (LString "--root"))) (EVar "a"))) (fa "json" (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (fa "pathsFrom" (EApp (EApp (EVar "flagValue") (ELit (LString "--paths-from"))) (EVar "a"))) (fa "paths" (EBinOp "++" (EFieldAccess (EVar "a") "positionals") (EFieldAccess (EVar "a") "rest")))))))))
(DTypeSig false "reachRewriteErr" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "reachRewriteErr" ((PVar "msg")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--registry")))) (ELit (LString "medaka gate reach: --registry needs a path")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--root")))) (ELit (LString "medaka gate reach: --root needs a path")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--paths-from")))) (ELit (LString "medaka gate reach: --paths-from needs a path")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "msg")) (ELit (LInt 1)))) (EVar "msg")) (ELit (LString "; use `--` before a path starting with '-')"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "nonBlankPaths" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nonBlankPaths" ((PVar "xs")) (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EVar "xs")))
(DTypeSig false "reachPaths" (TyFun (TyCon "ReachArgs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachPaths" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "pathsFrom") (arm (PCon "None") () (EFieldAccess (EVar "a") "paths")) (arm (PCon "Some" (PVar "f")) () (EMatch (EApp (EVar "readFile") (EVar "f")) (arm (PCon "Err" (PVar "m")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate reach: cannot read ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "f")) (EVar "m")))) (ELit (LString ") — failing open to every project"))))) (DoExpr (EListLit)))) (arm (PCon "Ok" (PVar "src")) () (EBinOp "++" (EFieldAccess (EVar "a") "paths") (EApp (EVar "nonBlankPaths") (EApp (EVar "splitNl") (EVar "src")))))))))
(DTypeSig false "reachRoot" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "reachRoot" ((PCon "Some" (PVar "p"))) (EVar "p"))
(DFunDef false "reachRoot" ((PCon "None")) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))
(DTypeSig false "reachCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reachCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "parseReachArgs") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EBlock (DoLet false false (PVar "rpath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "rpath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "reach"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "parseRegistry") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate reach: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "gates")) () (EBlock (DoLet false false (PVar "univ") (EApp (EVar "projectUniverse") (EVar "gates"))) (DoLet false false (PVar "paths") (EApp (EVar "reachPaths") (EVar "a"))) (DoLet false false (PVar "ces") (EApp (EApp (EVar "corpusProjectEdges") (EVar "univ")) (EVar "gates"))) (DoLet false false (PVar "deps") (EApp (EApp (EApp (EVar "projectDepEdges") (EApp (EVar "reachRoot") (EFieldAccess (EVar "a") "root"))) (EVar "univ")) (EVar "univ"))) (DoLet false false (PVar "sel") (EApp (EApp (EApp (EApp (EVar "reachProjects") (EVar "univ")) (EVar "deps")) (EVar "ces")) (EVar "paths"))) (DoExpr (EIf (EFieldAccess (EVar "a") "json") (EApp (EVar "putStr") (EApp (EApp (EApp (EVar "reachJson") (EApp (EVar "reachIsFailOpen") (EVar "paths"))) (EVar "paths")) (EVar "sel"))) (EApp (EVar "putStr") (EApp (EVar "renderProjects") (EVar "sel")))))))))))))))
(DTypeSig false "ciWorkflowRel" (TyCon "String"))
(DFunDef false "ciWorkflowRel" () (ELit (LString ".github/workflows/ci.yml")))
(DTypeSig false "ciMatrixBegin" (TyCon "String"))
(DFunDef false "ciMatrixBegin" () (ELit (LString "          # GENERATED:BEGIN gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND.")))
(DTypeSig false "ciMatrixEnd" (TyCon "String"))
(DFunDef false "ciMatrixEnd" () (ELit (LString "          # GENERATED:END gates-matrix")))
(DTypeSig false "ciEarlyBegin" (TyCon "String"))
(DFunDef false "ciEarlyBegin" () (ELit (LString "          # GENERATED:BEGIN early-gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND.")))
(DTypeSig false "ciEarlyEnd" (TyCon "String"))
(DFunDef false "ciEarlyEnd" () (ELit (LString "          # GENERATED:END early-gates-matrix")))
(DTypeSig false "ciProseLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ciProseLine" ((PLit (LString ""))) (ELit (LString "            #")))
(DFunDef false "ciProseLine" ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "            # ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))))
(DTypeSig false "dropTrailBlank" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropTrailBlank" ((PList)) (EListLit))
(DFunDef false "dropTrailBlank" ((PCons (PVar "x") (PList))) (EIf (EBinOp "==" (EVar "x") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "dropTrailBlank" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EApp (EVar "dropTrailBlank") (EVar "xs"))))
(DTypeSig false "ciQuotedNames" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String")))
(DFunDef false "ciQuotedNames" ((PList)) (ELit (LString "")))
(DFunDef false "ciQuotedNames" ((PCons (PVar "g") (PList))) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "'"))))
(DFunDef false "ciQuotedNames" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "' "))) (EApp (EVar "$core.display") (EApp (EVar "ciQuotedNames") (EVar "gs")))) (ELit (LString ""))))
(DTypeSig false "ciShardGates" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "Gate")))))
(DFunDef false "ciShardGates" ((PVar "nm") (PVar "gs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EAnnot (EVar "g") (TyCon "Gate")) "shard") (EVar "nm")))) (EVar "gs")))
(DTypeSig false "ciOptLine" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciOptLine" (PWild (PCon "False")) (EListLit))
(DFunDef false "ciOptLine" ((PVar "key") (PCon "True")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "            ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": \"1\"")))))
(DTypeSig false "ciRowLines" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Shard") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ciRowLines" ((PVar "rowGates") (PVar "prose") (PVar "sh")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "          - name: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "")))) (EApp (EApp (EMethodRef "map") (EVar "ciProseLine")) (EVar "prose"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "            pattern: \"")) (EApp (EVar "$core.display") (EApp (EVar "ciQuotedNames") (EVar "rowGates")))) (ELit (LString "\""))))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "full_cores"))) (EFieldAccess (EVar "sh") "fullCores"))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "wasm_arm"))) (EFieldAccess (EVar "sh") "wasmArm"))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "oracle_job"))) (EFieldAccess (EVar "sh") "oracleJob"))))
(DTypeSig false "ciOneRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Shard") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ciOneRow" ((PVar "root") (PVar "gates") (PVar "sh")) (EMatch (EApp (EApp (EVar "ciShardGates") (EFieldAccess (EVar "sh") "name")) (EVar "gates")) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: shard '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "' has no gates in the registry — a row with an empty pattern fails its own shard in CI"))))) (arm (PVar "rowGates") () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "sh") "rationale"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: shard '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "': cannot read rationale "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "rationale"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "sh") "rationale"))) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ciRowLines") (EVar "rowGates")) (EApp (EVar "dropTrailBlank") (EApp (EVar "splitNl") (EVar "src")))) (EVar "sh"))))))))
(DTypeSig false "ciRowsLoop" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "ciRowsLoop" ((PVar "root") (PVar "gates") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverseL") (EVar "acc")))) (clause ((PCons (PVar "sh") (PVar "shs")) (PVar "acc")) (EMatch (EApp (EApp (EApp (EVar "ciOneRow") (EVar "root")) (EVar "gates")) (EVar "sh")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "ls")) () (EApp (EApp (EVar "go") (EVar "shs")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "ls")) (EVar "acc")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "ciWaits" (TyFun (TyCon "Shard") (TyCon "Bool")))
(DFunDef false "ciWaits" ((PVar "sh")) (EFieldAccess (EVar "sh") "oracleJob"))
(DTypeSig false "ciKnownShard" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ciKnownShard" (PWild (PLit (LString "other-job"))) (EVar "True"))
(DFunDef false "ciKnownShard" ((PList) PWild) (EVar "False"))
(DFunDef false "ciKnownShard" ((PCons (PVar "sh") (PVar "shs")) (PVar "nm")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "sh") "name") (EVar "nm")) (EApp (EApp (EVar "ciKnownShard") (EVar "shs")) (EVar "nm"))))
(DTypeSig false "ciUnknownShards" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciUnknownShards" (PWild (PList)) (EListLit))
(DFunDef false "ciUnknownShards" ((PVar "shs") (PCons (PVar "g") (PVar "gs"))) (EIf (EApp (EApp (EVar "ciKnownShard") (EVar "shs")) (EFieldAccess (EVar "g") "shard")) (EApp (EApp (EVar "ciUnknownShards") (EVar "shs")) (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString " (shard '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "shard"))) (ELit (LString "')"))) (EApp (EApp (EVar "ciUnknownShards") (EVar "shs")) (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciCountLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "ciCountLine" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "ciCountLine" ((PVar "want") (PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (EVar "want")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "ciCountLine") (EVar "want")) (EVar "ls"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "ciCountLine") (EVar "want")) (EVar "ls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciIndexOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "ciIndexOf" (PWild (PList) PWild) (EUnOp "-" (ELit (LInt 1))))
(DFunDef false "ciIndexOf" ((PVar "want") (PCons (PVar "l") (PVar "ls")) (PVar "i")) (EIf (EBinOp "==" (EVar "l") (EVar "want")) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "want")) (EVar "ls")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciAfterEnd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciAfterEnd" (PWild (PList)) (EListLit))
(DFunDef false "ciAfterEnd" ((PVar "end") (PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (EVar "end")) (EBinOp "::" (EVar "l") (EVar "ls")) (EIf (EVar "otherwise") (EApp (EApp (EVar "ciAfterEnd") (EVar "end")) (EVar "ls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciSpliceGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ciSpliceGo" ((PVar "begin") (PVar "end") (PVar "gen") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (EVar "begin")) (EBinOp "::" (EVar "l") (EBinOp "++" (EVar "gen") (EApp (EApp (EVar "ciAfterEnd") (EVar "end")) (EVar "ls")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "l") (EApp (EVar "go") (EVar "ls"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ciSpliceRegion" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ciSpliceRegion" ((PVar "begin") (PVar "end") (PVar "gen") (PVar "src")) (EIf (EBinOp "/=" (EApp (EApp (EVar "ciCountLine") (EVar "begin")) (EVar "src")) (ELit (LInt 1))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " must contain exactly one BEGIN marker line (found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "ciCountLine") (EVar "begin")) (EVar "src"))))) (ELit (LString "):\n"))) (EApp (EVar "$core.display") (EVar "begin"))) (ELit (LString "")))) (EIf (EBinOp "/=" (EApp (EApp (EVar "ciCountLine") (EVar "end")) (EVar "src")) (ELit (LInt 1))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " must contain exactly one END marker line (found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "ciCountLine") (EVar "end")) (EVar "src"))))) (ELit (LString "):\n"))) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString "")))) (EIf (EBinOp "<" (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "end")) (EVar "src")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "begin")) (EVar "src")) (ELit (LInt 0)))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString ": the END marker precedes the BEGIN marker")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "ciSpliceGo") (EVar "begin")) (EVar "end")) (EVar "gen")) (EVar "src"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "ciSplice" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ciSplice" ((PVar "late") (PVar "early") (PVar "src")) (EIf (EApp (EVar "isEmptyStrs") (EVar "late")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: no [[shard]] row has oracle_job = true, so the `gates` job of ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " would have an empty matrix")))) (EIf (EBinOp "&&" (EApp (EVar "isEmptyStrs") (EVar "early")) (EApp (EVar "not") (EApp (EVar "ciHasEarlyRegion") (EVar "src")))) (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciMatrixBegin")) (EVar "ciMatrixEnd")) (EVar "late")) (EVar "src")) (EIf (EApp (EVar "isEmptyStrs") (EVar "early")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: no [[shard]] row has oracle_job = false, so the `gates-early` job of ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " would have an empty matrix")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciMatrixBegin")) (EVar "ciMatrixEnd")) (EVar "late")) (EVar "src"))) (ELam ((PVar "out")) (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciEarlyBegin")) (EVar "ciEarlyEnd")) (EVar "early")) (EVar "out")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "ciHasEarlyRegion" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "ciHasEarlyRegion" ((PVar "src")) (EBinOp "||" (EBinOp ">" (EApp (EApp (EVar "ciCountLine") (EVar "ciEarlyBegin")) (EVar "src")) (ELit (LInt 0))) (EBinOp ">" (EApp (EApp (EVar "ciCountLine") (EVar "ciEarlyEnd")) (EVar "src")) (ELit (LInt 0)))))
(DData Private "CiArgs" () ((variant "CiArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "workflow" (TyApp (TyCon "Option") (TyCon "String"))) (field "check" (TyCon "Bool"))))) ())
(DTypeSig false "parseCiArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CiArgs") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "CiArgs")))))
(DFunDef false "parseCiArgs" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc")))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--registry")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "registry" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--registry")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate ci: --registry needs a path"))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--workflow")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "workflow" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--workflow")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate ci: --workflow needs a path"))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--check")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "check" (EVar "True"))))))
(DFunDef false "parseCiArgs" ((PCons (PVar "a") PWild) PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: unexpected argument: ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))
(DTypeSig false "ciWorkflowPath" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ciWorkflowPath" ((PCon "Some" (PVar "p")) PWild) (EVar "p"))
(DFunDef false "ciWorkflowPath" ((PCon "None") (PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "ciWorkflowRel")))
(DTypeSig false "ciNewText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "ciNewText" ((PVar "root") (PVar "regPath") (PVar "regSrc") (PVar "wfSrc")) (EMatch (EApp (EVar "parseRegistry") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EVar "parseShards") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "shs")) () (EMatch (EApp (EApp (EVar "ciUnknownShards") (EVar "shs")) (EVar "gates")) (arm (PList) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ciRowsLoop") (EVar "root")) (EVar "gates")) (EApp (EApp (EVar "filterList") (EVar "ciWaits")) (EVar "shs"))) (EListLit))) (ELam ((PVar "late")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ciRowsLoop") (EVar "root")) (EVar "gates")) (EApp (EApp (EVar "filterList") (ELam ((PVar "sh")) (EApp (EVar "not") (EApp (EVar "ciWaits") (EVar "sh"))))) (EVar "shs"))) (EListLit))) (ELam ((PVar "early")) (EApp (EApp (EMethodRef "map") (EVar "joinNl")) (EApp (EApp (EApp (EVar "ciSplice") (EVar "late")) (EVar "early")) (EApp (EVar "splitNl") (EVar "wfSrc"))))))))) (arm (PVar "bad") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": gate(s) name a shard with no [[shard]] row: "))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "bad")))) (ELit (LString "")))))))))))
(DTypeSig false "ciWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "ciWrite" ((PVar "wfPath") (PVar "wfSrc") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (EVar "wfSrc")) (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString " already up to date\n")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "writeFile") (EVar "wfPath")) (EVar "out")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: cannot write ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "wfPath")) (EVar "m")))) (ELit (LString "")))))) (arm (PCon "Ok" PWild) () (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: regenerated the gates matrix in ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString "\n")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciDiffAt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "ciDiffAt" ((PList) (PList) PWild) (ELit (LString "  (the two texts differ only in trailing newline)")))
(DFunDef false "ciDiffAt" ((PList) (PCons (PVar "g") PWild) (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   <end of file>\n    generated: "))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))))
(DFunDef false "ciDiffAt" ((PCons (PVar "d") PWild) (PList) (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "\n    generated: <end of file>"))))
(DFunDef false "ciDiffAt" ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "g") (PVar "gs")) (PVar "n")) (EIf (EBinOp "==" (EVar "d") (EVar "g")) (EApp (EApp (EApp (EVar "ciDiffAt") (EVar "ds")) (EVar "gs")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "\n    generated: "))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciCheckResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ciCheckResult" ((PVar "wfPath") (PVar "wfSrc") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (EVar "wfSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString " already up to date\n")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": the generated gates-matrix region does not\n"))) (ELit (LString "match what test/gates.toml generates.  First difference:\n")) (EApp (EApp (EApp (EVar "ciDiffAt") (EApp (EVar "splitNl") (EVar "wfSrc"))) (EApp (EVar "splitNl") (EVar "out"))) (ELit (LInt 1))) (ELit (LString "\nRun 'make gen-ci' and commit the result.\n"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "ciCmdBody" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parseCiArgs") (EVar "argv")) (ERecordCreate "CiArgs" ((fa "registry" (EVar "None")) (fa "workflow" (EVar "None")) (fa "check" (EVar "False"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoLet false false (PVar "wfPath") (EApp (EApp (EVar "ciWorkflowPath") (EFieldAccess (EVar "a") "workflow")) (EVar "root"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "regPath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "ci"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "regSrc")) () (EMatch (EApp (EVar "readFile") (EVar "wfPath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: cannot read ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "wfPath")) (EVar "m")))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "wfSrc")) () (EMatch (EApp (EApp (EApp (EApp (EVar "ciNewText") (EVar "root")) (EVar "regPath")) (EVar "regSrc")) (EVar "wfSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "out")) () (EIf (EFieldAccess (EVar "a") "check") (EApp (EVar "emit") (EApp (EApp (EApp (EVar "ciCheckResult") (EVar "wfPath")) (EVar "wfSrc")) (EVar "out"))) (EApp (EApp (EApp (EVar "ciWrite") (EVar "wfPath")) (EVar "wfSrc")) (EVar "out"))))))))))))))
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
(DTypeSig false "balWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "balWrite" ((PVar "regPath") (PVar "regSrc") (PVar "out") (PVar "head")) (EIf (EBinOp "==" (EVar "out") (EVar "regSrc")) (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString " already balanced — no shard assignment changed\n")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "writeFile") (EVar "regPath")) (EVar "out")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: cannot write "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "regPath")) (EVar "m")))) (ELit (LString "")))))) (arm (PCon "Ok" PWild) () (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: rewrote the shard assignments in "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString "\n")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCheckResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "balCheckResult" ((PVar "regPath") (PVar "regSrc") (PVar "out") (PVar "head")) (EIf (EBinOp "==" (EVar "out") (EVar "regSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "medaka gate balance: "))) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString " already balanced\n")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EVar "head") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": the committed shard assignment is not the\n"))) (ELit (LString "one the balancer derives from test/gate_cost_baseline.json.  A `shard` field\n")) (ELit (LString "is DERIVED DATA (#2178): it is not hand-editable, and a hand edit that keeps\n")) (ELit (LString "ci.yml self-consistent is exactly what this check exists to catch.  First\n")) (ELit (LString "differing line:\n")) (EApp (EApp (EApp (EVar "ciDiffAt") (EApp (EVar "splitNl") (EVar "regSrc"))) (EApp (EVar "splitNl") (EVar "out"))) (ELit (LInt 1))) (ELit (LString "\nRun 'medaka gate balance' then 'make gen-ci', and commit both.\n"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "balCmdBody" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parseBalArgs") (EVar "argv")) (ERecordCreate "BalArgs" ((fa "registry" (EVar "None")) (fa "baseline" (EVar "None")) (fa "check" (EVar "False"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoLet false false (PVar "basePath") (EApp (EApp (EVar "balBaselinePath") (EFieldAccess (EVar "a") "baseline")) (EVar "root"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "regPath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "balance"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "regSrc")) () (EMatch (EApp (EVar "readFile") (EVar "basePath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: cannot read cost baseline ")) (EApp (EVar "$core.display") (EVar "basePath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "basePath")) (EVar "m")))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "baseSrc")) () (EBlock (DoLet false false (PVar "orcs") (EApp (EApp (EVar "balGateOracles") (EVar "root")) (EVar "regSrc"))) (DoLet false false (PVar "known") (EApp (EVar "knownOracles") (EVar "root"))) (DoLet false false (PVar "mc") (EApp (EVar "multicallOracles") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "balNewText") (EVar "regPath")) (EVar "regSrc")) (EVar "baseSrc")) (EVar "orcs")) (EVar "known")) (EVar "mc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PTuple (PVar "head") (PVar "out"))) () (EIf (EFieldAccess (EVar "a") "check") (EApp (EVar "emit") (EApp (EApp (EApp (EApp (EVar "balCheckResult") (EVar "regPath")) (EVar "regSrc")) (EVar "out")) (EVar "head"))) (EApp (EApp (EApp (EApp (EVar "balWrite") (EVar "regPath")) (EVar "regSrc")) (EVar "out")) (EVar "head"))))))))))))))))
(DData Private "BudgetArgs" () ((variant "BudgetArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "baseline" (TyApp (TyCon "Option") (TyCon "String"))) (field "commitMessage" (TyCon "String"))))) ())
(DTypeSig false "budgetArgSpec" (TyCon "ArgSpec"))
(DFunDef false "budgetArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate budget"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--baseline")))) (ELit (LString "PATH"))) (ELit (LString "override the cost baseline path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--commit-message")))) (ELit (LString "TEXT"))) (ELit (LString "commit message to scan for a Gate-Budget-Override trailer")))))))
(DTypeSig false "budgetMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "budgetMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate budget: --registry needs a path"))) (ETuple (ELit (LString "--baseline")) (ELit (LString "medaka gate budget: --baseline needs a path"))) (ETuple (ELit (LString "--commit-message")) (ELit (LString "medaka gate budget: --commit-message needs a value")))))
(DTypeSig false "budgetCommitMessage" (TyFun (TyCon "Args") (TyCon "String")))
(DFunDef false "budgetCommitMessage" ((PVar "a")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "flagValue") (ELit (LString "--commit-message"))) (EVar "a"))))
(DTypeSig false "parseBudgetArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BudgetArgs"))))
(DFunDef false "parseBudgetArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "budgetArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "budgetArgSpec")) (EVar "budgetMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "BudgetArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "baseline" (EApp (EApp (EVar "flagValue") (ELit (LString "--baseline"))) (EVar "a"))) (fa "commitMessage" (EApp (EVar "budgetCommitMessage") (EVar "a"))))))) (arm (PCons (PVar "p") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "unknownFlagMessage") (EVar "budgetArgSpec")) (EVar "p"))))))))
(DTypeSig false "budgetCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "budgetCmdBody" ((PVar "argv")) (EMatch (EApp (EVar "parseBudgetArgs") (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry"))) (DoLet false false (PVar "basePath") (EApp (EApp (EVar "balBaselinePath") (EFieldAccess (EVar "a") "baseline")) (EVar "root"))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "regPath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EApp (EApp (EVar "registryReadError") (ELit (LString "budget"))) (EVar "m"))))) (arm (PCon "Ok" (PVar "regSrc")) () (EMatch (EApp (EVar "readFile") (EVar "basePath")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: cannot read cost baseline ")) (EApp (EVar "$core.display") (EVar "basePath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "basePath")) (EVar "m")))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "baseSrc")) () (EApp (EVar "emit") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "budgetOutput") (EVar "regPath")) (EVar "regSrc")) (EVar "baseSrc")) (EApp (EApp (EVar "balGateOracles") (EVar "root")) (EVar "regSrc"))) (EApp (EVar "knownOracles") (EVar "root"))) (EApp (EVar "multicallOracles") (EVar "root"))) (EFieldAccess (EVar "a") "commitMessage"))))))))))))
