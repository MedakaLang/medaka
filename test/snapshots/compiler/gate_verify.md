# META
source_lines=540
stages=DESUGAR,MARK
# SOURCE
-- `medaka gate verify`: the registry against the tree, one class of violation at a time.

import tools.gate_answer.{
  missingValueOverride, registryPath, readRegistry, saidBy, emit, indentedNames,
  nonBlank
}
import tools.gate_oracles.{knownOracles}
import tools.gate_grading.{nativeGradeViolations}
import tools.gate_inputs.{
  gitLsFiles, unnamedInputViolations, unnamedProbeViolations
}
import support.path.{hostTextAt, joinPath}
import driver.install_root.{installedRoot}
import list.{isSortedBy, zip}
import args.{
  ArgSpec,
  spec,
  value,
  withStrictDash,
  parse,
  flagValue,
  unknownFlagMessage,
}
import tools.gate_registry.{
  Gate,
  Shard,
  parseRegistry,
  parseShards,
  parseSelector,
  tierPartOf,
  selectGates,
}
import tools.gate_cost.{baselineKey}
import support.util.{
  contains,
  endsWith,
  filterList,
  joinNl,
  joinWith,
  listLen,
  sortUniqS,
  splitNl,
  splitOnChar,
  startsWith,
}
import string.{stripPrefix, toChars, trimAscii}
import char.{isAlphaNumAscii}

-- The checks read text and build nothing.  Each is a class of violation of its own, listed in
-- `verifyClasses` and stated at its definition.
--
-- A `sources` value is not checked for existence, as a `corpus` directory is: it is a glob, and
-- one that matches no file yet may name where a file will be.

-- The files of the tree that match [pattern], tracked or not, from the two `git ls-files` calls
-- test/preflight.sh makes.  A `git` that fails is an error: read as no candidates, it would pass
-- for a tree in which every gate is enrolled.
candidatesFor : String -> String -> <IO> Result String (List String)
candidatesFor root pattern = do
  tracked <- gitLsFiles root [pattern]
  map (tracked ++ _) (gitLsFiles root ["-o", "--exclude-standard", pattern])

-- What must be enrolled: every script, and every `*_test.mdk` directly under `test/`.  The `*` of
-- a git pathspec crosses `/`, so the second is narrowed to the top level, where every module is a
-- gate's.  Below it, and under a project's own `test/`, some modules are fixtures or suites that
-- a gate runs, and a path does not tell those from a gate.
directlyUnderTest : String -> Bool
directlyUnderTest p = listLen (splitOnChar '/' p) == 2

gateCandidates : String -> <IO> Result String (List String)
gateCandidates root = do
  shScripts <- candidatesFor root "*.sh"
  map
    (nativeTests =>
      sortUniqS (shScripts ++ filterList directlyUnderTest nativeTests))
    (candidatesFor root "test/*_test.mdk")

-- The scripts that are no gate, from test/CI-COVERAGE-TOOLS.txt: the first word of each line that
-- is not a comment, a path without its `.sh`.
liveLine : String -> Bool
liveLine l = nonBlank l && not (startsWith "#" (trimAscii l))

firstToken : String -> String
firstToken l = optionOr "" (find nonBlank (splitOnChar ' ' l))

toolNames : String -> <IO> List String
toolNames root = match readFile (joinPath root "test/CI-COVERAGE-TOOLS.txt")
  Err _ => []
  Ok src =>
    filterList nonBlank (map firstToken (filterList liveLine (splitNl src)))

stripSh : String -> String
stripSh p = if endsWith ".sh" p then stringSlice 0 (stringLength p - 3) p else p

-- Every candidate is some entry's `run`, or a script listed as no gate.
unenrolledViolations : List String -> List String -> List String -> List String
unenrolledViolations tools runs candidates =
  map
    (c =>
      "unenrolled: \{c}  (not a `run` in test/gates.toml, not listed in test/CI-COVERAGE-TOOLS.txt)")
    (filterList
      (c => not (contains (stripSh c) tools || contains c runs))
      candidates)

-- Every entry's `run` file exists.
runTargetViolations : String -> List Gate -> <IO> List String
runTargetViolations root gates =
  map
    (g => "\{g.name}: run target does not exist: \{g.run}")
    (filter (g => not (fileExists "\{root}/\{g.run}")) gates)

-- The probes test/wasm/build_wasm_oracle.sh builds, which test/build_oracles.sh does not list.
foreignOracles : List String
foreignOracles = ["wasm_emit_typed_main", "wasm_emit_modules_main"]

oracleTargetViolations : List String -> List Gate -> List String
oracleTargetViolations known gates = flatMap ofGate gates
  where
    ofGate g =
      map
        (o =>
          "\{g.name}: oracle not known to `test/build_oracles.sh --list` (nor the wasm-foreign set): \{o}")
        (filterList unknown g.oracles)
    unknown o = not (contains o known || contains o foreignOracles)

-- Every entry's name selects it.  A name with a `:` in it would be read as `field:pattern`.
reachabilityFor : List Gate -> Gate -> List String
reachabilityFor all g = match parseSelector g.name
  Err m => [
    "\{g.name}: its own name is not a valid bare selector (\{m}) — reachable only via an explicit `name:\{g.name}`, not the bare CLI form",
  ]
  Ok sel =>
    if any (h => h.name == g.name) (selectGates [sel] all) then
      []
    else
      [
        "\{g.name}: `name:\{g.name}` does not select this entry (registry/selector bug)",
      ]

reachabilityViolations : List Gate -> List String
reachabilityViolations gates = flatMap (reachabilityFor gates) gates

-- Every `corpus` entry is a directory.  One that was renamed would select its gate for no change,
-- and `fileExists` is true of a plain file too.
dirExists : String -> <IO> Bool
dirExists p = match listDir p
  Err _ => False
  Ok _ => True

corpusTargetViolations : String -> List Gate -> <IO> List String
corpusTargetViolations root gates =
  flatMap
    (g =>
      map
        (c => "\{g.name}: corpus directory does not exist: \{c}")
        (filter (c => not (dirExists (joinPath root c))) g.corpus))
    gates

-- Names are unique.  With two entries of one name, the matrix row the name is in has two answers.
duplicateNameViolations : List Gate -> List String
duplicateNameViolations gates =
  map
    ((n, k) =>
      "\{n}: \{intToString k} entries share this name — a gate's shard row must not be ambiguous")
    (filterList
      ((_, k) => k > 1)
      (map
        (n => (n, count (g => g.name == n) gates))
        (sortUniqS (map (g => g.name) gates))))

-- Derived `baselineKey`s are unique, unless an entry declares the collision.  Entries whose `run`
-- paths differ can have one key, since `X_test.mdk` inherits the cost history of `X.sh`, and they
-- then share a row of that history.  A migration that means this says
-- `shares_baseline_with = "<other entry>"` on every entry of the group but one, the anchor.  A
-- declaration with no collision left to excuse is a violation too.
namesWithKey : String -> List Gate -> List String
namesWithKey k gates =
  map (g => g.name) (filterList (g => baselineKey g.run == k) gates)

findGate : String -> List Gate -> Option Gate
findGate n gates = find (g => g.name == n) gates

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
countUndeclared gates names =
  count
    (n => match findGate n gates
      Some g => not (declaresLiveShare gates g)
      None => True)
    names

-- What is wrong with the entries that derive the key [k], if anything.
sharedKeyViolation : List Gate -> String -> Option String
sharedKeyViolation gates k =
  let owners = namesWithKey k gates
  let open = countUndeclared gates owners
  if listLen owners < 2 || open == 1 then
    None
  else if open == 0 then
    Some
      "\{k}: entries \{joinWith ", " owners} all declare shares_baseline_with, so the group has no anchor row — exactly one entry must stay unhatched"
  else
    Some
      "\{k}: entries \{joinWith ", " owners} derive the same baselineKey — their cost histories would be spliced together; declare a deliberate migration with shares_baseline_with"

staleShareViolations : List Gate -> List String
staleShareViolations gates =
  map
    (g =>
      "\{g.name}: stale shares_baseline_with '\{g.sharesBaselineWith}' — it must name another entry deriving the same baselineKey; remove it once the old entry is gone")
    (filterList
      (g => g.sharesBaselineWith /= "" && not (declaresLiveShare gates g))
      gates)

duplicateBaselineKeyViolations : List Gate -> List String
duplicateBaselineKeyViolations gates =
  filterMap
      (sharedKeyViolation gates)
      (sortUniqS (map (g => baselineKey g.run) gates))
    ++ staleShareViolations gates

-- Every gate's and every matrix row's name is spelled in `[A-Za-z0-9_./]` and starts with a
-- letter, a digit or `_`.  `medaka gate ci` writes a gate's name into ci.yml as a quoted word
-- inside a quoted YAML scalar, which the job hands to test/run_gates.sh as a shell word, and a
-- row's name as a bare YAML scalar.  Any other character could make another workflow or another
-- command of it, and no other check looks at the spelling.  A `/` is allowed since a gate outside
-- `test/` is named by its path, and a `-` is not since a leading one reads as a flag.
nameCharOk : Char -> Bool
nameCharOk c = isAlphaNumAscii c || c == '_' || c == '.' || c == '/'

nameLeadOk : Char -> Bool
nameLeadOk c = isAlphaNumAscii c || c == '_'

-- The first character of [cs] outside the set, with its position from 1: it may
-- be one that cannot be seen in the name.
firstBadChar : List Char -> Option (Char, Int)
firstBadChar cs = find ((c, _) => not (nameCharOk c)) (zip cs [1..=length cs])

unsafeName : String -> String -> List String
unsafeName kind n = match toList (toChars n)
  [] => [
    "(empty): a \{kind} name is empty — it cannot be selected, quoted or generated",
  ]
  lead :: _ if not (nameLeadOk lead) =>
    ["\{n}: \{kind} name must start with a letter, a digit or '_'"]
  cs => match firstBadChar cs
    None => []
    Some (c, at) => [
      "\{n}: \{kind} name contains '\{charToStr c}' at position \{intToString at} — allowed characters are letters, digits, '_', '.' and '/' (a name is emitted into ci.yml and re-read as an unquoted shell word)",
    ]

unsafeNameViolations : List Gate -> List Shard -> List String
unsafeNameViolations gates shs =
  flatMap (g => unsafeName "gate" g.name) gates
    ++ flatMap (s => unsafeName "shard row" s.name) shs

-- Every `cost` is one of the classes `timeoutFor` knows; any other gets the timeout of `medium`.
costClassOk : String -> Bool
costClassOk c = c == "cheap" || c == "medium" || c == "heavy"

invalidCostViolations : List Gate -> List String
invalidCostViolations gates =
  map
    (g => "\{g.name}: cost '\{g.cost}' is not one of cheap/medium/heavy")
    (filterList (g => not (costClassOk g.cost)) gates)

-- A gate of the merge tier runs on a pull request only when a changed path
-- selects it, so a row that names nothing it reads is a gate the merge queue is
-- the first to run.
unselectableViolations : List Gate -> List String
unselectableViolations gates =
  map unselectableText (filterList neverSelected gates)

neverSelected : Gate -> Bool
neverSelected g =
  contains "merge" g.tiers && isEmpty g.sources && isEmpty g.corpus

unselectableText : Gate -> String
unselectableText g =
  "\{g.name}: `sources` and `corpus` are both empty, so no changed path selects this merge-tier gate — name what it reads"

-- Every `tiers` is a set of run tokens.  test/diff_compiler_tier_drift.sh compares them with the
-- workflows, and must not report a misspelling as a drift.
tierNameOk : String -> Bool
tierNameOk t = t == "merge" || t == "nightly" || t == "ondemand"

-- Whether a run token has a mode, an empty one after its `/` included, which `modePartOf` does
-- not tell from none.
hasModeSep : String -> Bool
hasModeSep tok = stringLength tok > stringLength (tierPartOf tok)

-- `ondemand` says that nothing runs the gate by itself, so it has no mode and stands beside no
-- other tier.
tierTokenErrors : String -> String -> List String
tierTokenErrors gname tok
  | not (tierNameOk (tierPartOf tok)) = [
    "\{gname}: run token '\{tok}' — tier '\{tierPartOf tok}' is not one of merge/nightly/ondemand",
  ]
  | tierPartOf tok == "ondemand" && hasModeSep tok = [
    "\{gname}: run token '\{tok}' — 'ondemand' cannot carry a mode; nothing invokes the gate, so there is no invocation for a mode to differ from",
  ]
  | otherwise = []

hasOndemand : List String -> Bool
hasOndemand tokens = any (t => tierPartOf t == "ondemand") tokens

-- Strictly ascending is sorted and unique at once.
gateTiersErrors : Gate -> List String
gateTiersErrors g
  | isEmpty g.tiers = [
    "\{g.name}: tiers is empty — every gate has at least one run; a gate nothing invokes is tiers = [\"ondemand\"]",
  ]
  | not (isSortedBy (<) g.tiers) =
    ["\{g.name}: tiers \{joinWith " " g.tiers} is not sorted and unique"]
  | hasOndemand g.tiers && listLen g.tiers > 1 = [
    "\{g.name}: tiers \{joinWith " " g.tiers} mixes 'ondemand' with a real run — 'ondemand' means nothing invokes this gate, so it appears alone or not at all",
  ]
  | otherwise = flatMap (tierTokenErrors g.name) g.tiers

-- Every `migration` is one of the destinations compiler/tools/gate_registry.mdk describes.
migrationClasses : List String
migrationClasses = [
  "native-wrap",
  "native-rewrite",
  "shell:trust-anchor",
  "shell:instrumentation",
  "shell:external-harness",
  "blocked:interactive-handle",
  "blocked:concurrent-spawn",
  "blocked:detached-process",
  "split-first",
  "inverted-polarity",
  "done",
]

invalidMigrationViolations : List Gate -> List String
invalidMigrationViolations gates =
  map
    (g =>
      "\{g.name}: migration '\{g.migration}' is not one of \{joinWith "/" migrationClasses}")
    (filterList (g => not (contains g.migration migrationClasses)) gates)

-- Every `link` is a profile test/run_gates.sh knows; any other would run as the production link.
invalidLinkViolations : List Gate -> List String
invalidLinkViolations gates =
  map
    (g => "\{g.name}: link '\{g.link}' is not one of production/differential")
    (filterList
      (g => not (contains g.link ["production", "differential"]))
      gates)

-- A `prepare` argv is a program followed by its arguments, so its first element
-- is the program and cannot be empty.  `medaka gate run` is handed only the
-- `kind = "native"` rows (`test/run_gates.sh`), so a prepare on any other row
-- would pass verify and never run.
invalidPrepareViolations : List Gate -> List String
invalidPrepareViolations gates = flatMap prepareErrors gates

prepareErrors : Gate -> List String
prepareErrors g =
  let unrun =
    if g.kind /= "native" && not (isEmpty g.prepare) then
      ["\{g.name}: `prepare` runs only for a native row (kind is `\{g.kind}`)"]
    else
      []
  let noProgram = match g.prepare
    "" :: _ => ["\{g.name}: prepare has an empty first element (the program)"]
    _ => []
  unrun ++ noProgram

-- A `shell:*` or a `blocked:*` migration is a claim about the script, so the script states it too:
-- a header line of it names the class the registry names.  A script that stops being what its
-- label says then disagrees with something.
data HeaderPairing = HeaderPairing {
  prefix : String,
  tag : String,
  claim : String,
  classes : String,
}

-- `shell:*`: the gate stays a shell script.
shellPairing : HeaderPairing
shellPairing = HeaderPairing {
  prefix = "shell:",
  tag = "shell-because:",
  claim = "stays-shell exemption",
  classes = "reason classes",
}

-- `blocked:*`: the gate waits for something the native runner cannot do yet, and can be ported when
-- it can.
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
classAfterPrefix prefix m = optionOr "" (stripPrefix prefix m)

-- A comment line's text without its leading `#`s and spaces.
stripHash : String -> String
stripHash s =
  let t = trimAscii s
  if startsWith "#" t then stripHash (stringSlice 1 (stringLength t) t) else t

-- The class a header line names, its first word after the tag; none for any other line.
becauseClassOf : String -> String -> Option String
becauseClassOf tag line =
  map (rest => firstToken (trimAscii rest)) (stripPrefix tag (stripHash line))

pairedHeaderErrors : HeaderPairing -> String -> Gate -> <IO> List String
pairedHeaderErrors p root g =
  let want = classAfterPrefix p.prefix g.migration
  if want == "" then
    []
  else match readFile (joinPath root g.run)
    Err m => [
      "\{g.name}: migration '\{g.migration}' but its run script cannot be read to confirm the reason: \{g.run}: \{hostTextAt (joinPath root g.run) m}",
    ]
    Ok src => match filterMap (becauseClassOf p.tag) (splitNl src)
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
pairedHeaderViolations p root gates = flatMap (pairedHeaderErrors p root) gates

-- ── assembling and rendering the violation classes ──────────────────────────

verifyClasses : String ->
  List Gate ->
  List Shard ->
  <IO> Result String (List (String, List String))
verifyClasses root gates shs = match gateCandidates root
  Err m => Err "could not enumerate gate candidates: \{m}"
  Ok cands =>
    let tools = toolNames root
    let runs = map (g => g.run) gates
    let known = knownOracles root
    Ok [
      ("unenrolled gate scripts", unenrolledViolations tools runs cands),
      ("missing run targets", runTargetViolations root gates),
      ("missing oracle targets", oracleTargetViolations known gates),
      ("missing corpus targets", corpusTargetViolations root gates),
      ("unreachable entries", reachabilityViolations gates),
      ("duplicate entry names", duplicateNameViolations gates),
      ("duplicate baselineKeys", duplicateBaselineKeyViolations gates),
      ("unsafe entry names", unsafeNameViolations gates shs),
      ("invalid cost class", invalidCostViolations gates),
      ("invalid tiers", flatMap gateTiersErrors gates),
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

verifyOutput : String -> List Gate -> List Shard -> <IO> Result String String
verifyOutput root gates shs = match verifyClasses root gates shs
  Err m => Err "medaka gate verify: \{m}\n"
  Ok classes =>
    let n = sum (map ((_, vs) => listLen vs) classes)
    let body = stringConcat (map renderClass classes)
    if n == 0 then
      Ok
        (body
          ++ "medaka gate verify: OK — \{intToString (listLen gates)} entries, 0 violations.\n")
    else
      Err
        (body
          ++ "medaka gate verify: FAIL — \{intToString n} violation(s) across \{intToString (listLen gates)} entries.\n")

data VerifyArgs = VerifyArgs { registry : Option String }

verifyArgSpec : ArgSpec
verifyArgSpec =
  withStrictDash
    (spec "gate verify" [
      value ["--registry"] "PATH" "override the gate registry path",
    ])

verifyMissingValue : List (String, String)
verifyMissingValue =
  [("--registry", "medaka gate verify: --registry needs a path")]

parseVerifyArgs : List String -> Result String VerifyArgs
parseVerifyArgs argv = match parse verifyArgSpec argv
  Err m => Err (missingValueOverride verifyArgSpec verifyMissingValue m)
  Ok a => match a.positionals
    [] => Ok VerifyArgs { registry = flagValue "--registry" a }
    p :: _ => Err (unknownFlagMessage verifyArgSpec p)

export
verifyCmdBody : List String -> <IO> Unit
verifyCmdBody argv = emit (do
  a <- parseVerifyArgs argv
  src <- readRegistry "verify" (registryPath a.registry)
  gates <- saidBy "verify" (parseRegistry src)
  shs <- saidBy "verify" (parseShards src)
  verifyOutput (installedRoot ()) gates shs)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "missingValueOverride" false) (mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false) (mem "indentedNames" false) (mem "nonBlank" false))))
(DUse false (UseGroup ("tools" "gate_oracles") ((mem "knownOracles" false))))
(DUse false (UseGroup ("tools" "gate_grading") ((mem "nativeGradeViolations" false))))
(DUse false (UseGroup ("tools" "gate_inputs") ((mem "gitLsFiles" false) (mem "unnamedInputViolations" false) (mem "unnamedProbeViolations" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("list") ((mem "isSortedBy" false) (mem "zip" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "value" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flagValue" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "Shard" false) (mem "parseRegistry" false) (mem "parseShards" false) (mem "parseSelector" false) (mem "tierPartOf" false) (mem "selectGates" false))))
(DUse false (UseGroup ("tools" "gate_cost") ((mem "baselineKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "endsWith" false) (mem "filterList" false) (mem "joinNl" false) (mem "joinWith" false) (mem "listLen" false) (mem "sortUniqS" false) (mem "splitNl" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false) (mem "toChars" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false))))
(DTypeSig false "candidatesFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "candidatesFor" ((PVar "root") (PVar "pattern")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitLsFiles") (EVar "root")) (EListLit (EVar "pattern")))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "tracked") (EVar "$sec$s")))) (EApp (EApp (EVar "gitLsFiles") (EVar "root")) (EListLit (ELit (LString "-o")) (ELit (LString "--exclude-standard")) (EVar "pattern")))))))
(DTypeSig false "directlyUnderTest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "directlyUnderTest" ((PVar "p")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p"))) (ELit (LInt 2))))
(DTypeSig false "gateCandidates" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "gateCandidates" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "candidatesFor") (EVar "root")) (ELit (LString "*.sh")))) (ELam ((PVar "shScripts")) (EApp (EApp (EVar "map") (ELam ((PVar "nativeTests")) (EApp (EVar "sortUniqS") (EBinOp "++" (EVar "shScripts") (EApp (EApp (EVar "filterList") (EVar "directlyUnderTest")) (EVar "nativeTests")))))) (EApp (EApp (EVar "candidatesFor") (EVar "root")) (ELit (LString "test/*_test.mdk")))))))
(DTypeSig false "liveLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveLine" ((PVar "l")) (EBinOp "&&" (EApp (EVar "nonBlank") (EVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EApp (EVar "trimAscii") (EVar "l"))))))
(DTypeSig false "firstToken" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstToken" ((PVar "l")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "find") (EVar "nonBlank")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "l")))))
(DTypeSig false "toolNames" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "toolNames" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test/CI-COVERAGE-TOOLS.txt")))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EApp (EVar "map") (EVar "firstToken")) (EApp (EApp (EVar "filterList") (EVar "liveLine")) (EApp (EVar "splitNl") (EVar "src"))))))))
(DTypeSig false "stripSh" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripSh" ((PVar "p")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".sh"))) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "p")) (ELit (LInt 3)))) (EVar "p")) (EVar "p")))
(DTypeSig false "unenrolledViolations" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unenrolledViolations" ((PVar "tools") (PVar "runs") (PVar "candidates")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (ELit (LString "unenrolled: ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "  (not a `run` in test/gates.toml, not listed in test/CI-COVERAGE-TOOLS.txt)"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (EApp (EVar "stripSh") (EVar "c"))) (EVar "tools")) (EApp (EApp (EVar "contains") (EVar "c")) (EVar "runs")))))) (EVar "candidates"))))
(DTypeSig false "runTargetViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "runTargetViolations" ((PVar "root") (PVar "gates")) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": run target does not exist: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ""))))) (EApp (EApp (EVar "filter") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ""))))))) (EVar "gates"))))
(DTypeSig false "foreignOracles" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "foreignOracles" () (EListLit (ELit (LString "wasm_emit_typed_main")) (ELit (LString "wasm_emit_modules_main"))))
(DTypeSig false "oracleTargetViolations" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "oracleTargetViolations" ((PVar "known") (PVar "gates")) (ELetGroup ((lgb "ofGate" (clause ((PVar "g")) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": oracle not known to `test/build_oracles.sh --list` (nor the wasm-foreign set): "))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (EVar "unknown")) (EFieldAccess (EVar "g") "oracles"))))) (lgb "unknown" (clause ((PVar "o")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "o")) (EVar "known")) (EApp (EApp (EVar "contains") (EVar "o")) (EVar "foreignOracles"))))))) (EApp (EApp (EVar "flatMap") (EVar "ofGate")) (EVar "gates"))))
(DTypeSig false "reachabilityFor" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachabilityFor" ((PVar "all") (PVar "g")) (EMatch (EApp (EVar "parseSelector") (EFieldAccess (EVar "g") "name")) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": its own name is not a valid bare selector ("))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ") — reachable only via an explicit `name:"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "`, not the bare CLI form"))))) (arm (PCon "Ok" (PVar "sel")) () (EIf (EApp (EApp (EVar "any") (ELam ((PVar "h")) (EBinOp "==" (EFieldAccess (EVar "h") "name") (EFieldAccess (EVar "g") "name")))) (EApp (EApp (EVar "selectGates") (EListLit (EVar "sel"))) (EVar "all"))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `name:"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "` does not select this entry (registry/selector bug)"))))))))
(DTypeSig false "reachabilityViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reachabilityViolations" ((PVar "gates")) (EApp (EApp (EVar "flatMap") (EApp (EVar "reachabilityFor") (EVar "gates"))) (EVar "gates")))
(DTypeSig false "dirExists" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "dirExists" ((PVar "p")) (EMatch (EApp (EVar "listDir") (EVar "p")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EVar "True"))))
(DTypeSig false "corpusTargetViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "corpusTargetViolations" ((PVar "root") (PVar "gates")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": corpus directory does not exist: "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ""))))) (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EVar "dirExists") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "c")))))) (EFieldAccess (EVar "g") "corpus"))))) (EVar "gates")))
(DTypeSig false "duplicateNameViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "duplicateNameViolations" ((PVar "gates")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "k"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString " entries share this name — a gate's shard row must not be ambiguous"))))) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "k"))) (EBinOp ">" (EVar "k") (ELit (LInt 1))))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EVar "count") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")))) (EVar "gates"))))) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "name"))) (EVar "gates")))))))
(DTypeSig false "namesWithKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "namesWithKey" ((PVar "k") (PVar "gates")) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "name"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EBinOp "==" (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")) (EVar "k")))) (EVar "gates"))))
(DTypeSig false "findGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "Option") (TyCon "Gate")))))
(DFunDef false "findGate" ((PVar "n") (PVar "gates")) (EApp (EApp (EVar "find") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")))) (EVar "gates")))
(DTypeSig false "declaresLiveShare" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyCon "Bool"))))
(DFunDef false "declaresLiveShare" ((PVar "gates") (PVar "g")) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "sharesBaselineWith") (ELit (LString ""))) (EVar "False") (EIf (EBinOp "==" (EFieldAccess (EVar "g") "sharesBaselineWith") (EFieldAccess (EVar "g") "name")) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "findGate") (EFieldAccess (EVar "g") "sharesBaselineWith")) (EVar "gates")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "o")) () (EBinOp "==" (EApp (EVar "baselineKey") (EFieldAccess (EVar "o") "run")) (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "countUndeclared" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "countUndeclared" ((PVar "gates") (PVar "names")) (EApp (EApp (EVar "count") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "findGate") (EVar "n")) (EVar "gates")) (arm (PCon "Some" (PVar "g")) () (EApp (EVar "not") (EApp (EApp (EVar "declaresLiveShare") (EVar "gates")) (EVar "g")))) (arm (PCon "None") () (EVar "True"))))) (EVar "names")))
(DTypeSig false "sharedKeyViolation" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sharedKeyViolation" ((PVar "gates") (PVar "k")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "namesWithKey") (EVar "k")) (EVar "gates"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "countUndeclared") (EVar "gates")) (EVar "owners"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "listLen") (EVar "owners")) (ELit (LInt 2))) (EBinOp "==" (EVar "open") (ELit (LInt 1)))) (EVar "None") (EIf (EBinOp "==" (EVar "open") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ": entries "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "owners")))) (ELit (LString " all declare shares_baseline_with, so the group has no anchor row — exactly one entry must stay unhatched")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ": entries "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "owners")))) (ELit (LString " derive the same baselineKey — their cost histories would be spliced together; declare a deliberate migration with shares_baseline_with")))))))))
(DTypeSig false "staleShareViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "staleShareViolations" ((PVar "gates")) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": stale shares_baseline_with '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "sharesBaselineWith"))) (ELit (LString "' — it must name another entry deriving the same baselineKey; remove it once the old entry is gone"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "g") "sharesBaselineWith") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "declaresLiveShare") (EVar "gates")) (EVar "g")))))) (EVar "gates"))))
(DTypeSig false "duplicateBaselineKeyViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "duplicateBaselineKeyViolations" ((PVar "gates")) (EBinOp "++" (EApp (EApp (EVar "filterMap") (EApp (EVar "sharedKeyViolation") (EVar "gates"))) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")))) (EVar "gates")))) (EApp (EVar "staleShareViolations") (EVar "gates"))))
(DTypeSig false "nameCharOk" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "nameCharOk" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "/")))))
(DTypeSig false "nameLeadOk" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "nameLeadOk" ((PVar "c")) (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DTypeSig false "firstBadChar" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyTuple (TyCon "Char") (TyCon "Int")))))
(DFunDef false "firstBadChar" ((PVar "cs")) (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "c") PWild)) (EApp (EVar "not") (EApp (EVar "nameCharOk") (EVar "c"))))) (EApp (EApp (EVar "zip") (EVar "cs")) (ERangeList (ELit (LInt 1)) (EApp (EVar "length") (EVar "cs")) true))))
(DTypeSig false "unsafeName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unsafeName" ((PVar "kind") (PVar "n")) (EMatch (EApp (EVar "toList") (EApp (EVar "toChars") (EVar "n"))) (arm (PList) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(empty): a ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name is empty — it cannot be selected, quoted or generated"))))) (arm (PCons (PVar "lead") PWild) ((GBool (EApp (EVar "not") (EApp (EVar "nameLeadOk") (EVar "lead"))))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name must start with a letter, a digit or '_'"))))) (arm (PVar "cs") () (EMatch (EApp (EVar "firstBadChar") (EVar "cs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "c") (PVar "at"))) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name contains '"))) (EApp (EVar "$core.display") (EApp (EVar "charToStr") (EVar "c")))) (ELit (LString "' at position "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "at")))) (ELit (LString " — allowed characters are letters, digits, '_', '.' and '/' (a name is emitted into ci.yml and re-read as an unquoted shell word)")))))))))
(DTypeSig false "unsafeNameViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unsafeNameViolations" ((PVar "gates") (PVar "shs")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "unsafeName") (ELit (LString "gate"))) (EFieldAccess (EVar "g") "name")))) (EVar "gates")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "unsafeName") (ELit (LString "shard row"))) (EFieldAccess (EVar "s") "name")))) (EVar "shs"))))
(DTypeSig false "costClassOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "costClassOk" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "cheap"))) (EBinOp "==" (EVar "c") (ELit (LString "medium")))) (EBinOp "==" (EVar "c") (ELit (LString "heavy")))))
(DTypeSig false "invalidCostViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidCostViolations" ((PVar "gates")) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": cost '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString "' is not one of cheap/medium/heavy"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EVar "costClassOk") (EFieldAccess (EVar "g") "cost"))))) (EVar "gates"))))
(DTypeSig false "unselectableViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unselectableViolations" ((PVar "gates")) (EApp (EApp (EVar "map") (EVar "unselectableText")) (EApp (EApp (EVar "filterList") (EVar "neverSelected")) (EVar "gates"))))
(DTypeSig false "neverSelected" (TyFun (TyCon "Gate") (TyCon "Bool")))
(DFunDef false "neverSelected" ((PVar "g")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EApp (EVar "isEmpty") (EFieldAccess (EVar "g") "sources"))) (EApp (EVar "isEmpty") (EFieldAccess (EVar "g") "corpus"))))
(DTypeSig false "unselectableText" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "unselectableText" ((PVar "g")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `sources` and `corpus` are both empty, so no changed path selects this merge-tier gate — name what it reads"))))
(DTypeSig false "tierNameOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "tierNameOk" ((PVar "t")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString "merge"))) (EBinOp "==" (EVar "t") (ELit (LString "nightly")))) (EBinOp "==" (EVar "t") (ELit (LString "ondemand")))))
(DTypeSig false "hasModeSep" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasModeSep" ((PVar "tok")) (EBinOp ">" (EApp (EVar "stringLength") (EVar "tok")) (EApp (EVar "stringLength") (EApp (EVar "tierPartOf") (EVar "tok")))))
(DTypeSig false "tierTokenErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tierTokenErrors" ((PVar "gname") (PVar "tok")) (EIf (EApp (EVar "not") (EApp (EVar "tierNameOk") (EApp (EVar "tierPartOf") (EVar "tok")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": run token '"))) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "' — tier '"))) (EApp (EVar "$core.display") (EApp (EVar "tierPartOf") (EVar "tok")))) (ELit (LString "' is not one of merge/nightly/ondemand")))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "tierPartOf") (EVar "tok")) (ELit (LString "ondemand"))) (EApp (EVar "hasModeSep") (EVar "tok"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": run token '"))) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "' — 'ondemand' cannot carry a mode; nothing invokes the gate, so there is no invocation for a mode to differ from")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "hasOndemand" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "hasOndemand" ((PVar "tokens")) (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "tierPartOf") (EVar "t")) (ELit (LString "ondemand"))))) (EVar "tokens")))
(DTypeSig false "gateTiersErrors" (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gateTiersErrors" ((PVar "g")) (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "g") "tiers")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers is empty — every gate has at least one run; a gate nothing invokes is tiers = [\"ondemand\"]")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "g") "tiers"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EFieldAccess (EVar "g") "tiers")))) (ELit (LString " is not sorted and unique")))) (EIf (EBinOp "&&" (EApp (EVar "hasOndemand") (EFieldAccess (EVar "g") "tiers")) (EBinOp ">" (EApp (EVar "listLen") (EFieldAccess (EVar "g") "tiers")) (ELit (LInt 1)))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EFieldAccess (EVar "g") "tiers")))) (ELit (LString " mixes 'ondemand' with a real run — 'ondemand' means nothing invokes this gate, so it appears alone or not at all")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "flatMap") (EApp (EVar "tierTokenErrors") (EFieldAccess (EVar "g") "name"))) (EFieldAccess (EVar "g") "tiers")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "migrationClasses" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "migrationClasses" () (EListLit (ELit (LString "native-wrap")) (ELit (LString "native-rewrite")) (ELit (LString "shell:trust-anchor")) (ELit (LString "shell:instrumentation")) (ELit (LString "shell:external-harness")) (ELit (LString "blocked:interactive-handle")) (ELit (LString "blocked:concurrent-spawn")) (ELit (LString "blocked:detached-process")) (ELit (LString "split-first")) (ELit (LString "inverted-polarity")) (ELit (LString "done"))))
(DTypeSig false "invalidMigrationViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidMigrationViolations" ((PVar "gates")) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' is not one of "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "migrationClasses")))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "g") "migration")) (EVar "migrationClasses"))))) (EVar "gates"))))
(DTypeSig false "invalidLinkViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidLinkViolations" ((PVar "gates")) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": link '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "link"))) (ELit (LString "' is not one of production/differential"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "g") "link")) (EListLit (ELit (LString "production")) (ELit (LString "differential"))))))) (EVar "gates"))))
(DTypeSig false "invalidPrepareViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidPrepareViolations" ((PVar "gates")) (EApp (EApp (EVar "flatMap") (EVar "prepareErrors")) (EVar "gates")))
(DTypeSig false "prepareErrors" (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "prepareErrors" ((PVar "g")) (EBlock (DoLet false false (PVar "unrun") (EIf (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "g") "prepare")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `prepare` runs only for a native row (kind is `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "kind"))) (ELit (LString "`)")))) (EListLit))) (DoLet false false (PVar "noProgram") (EMatch (EFieldAccess (EVar "g") "prepare") (arm (PCons (PLit (LString "")) PWild) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": prepare has an empty first element (the program)"))))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "++" (EVar "unrun") (EVar "noProgram")))))
(DData Private "HeaderPairing" () ((variant "HeaderPairing" (ConNamed (field "prefix" (TyCon "String")) (field "tag" (TyCon "String")) (field "claim" (TyCon "String")) (field "classes" (TyCon "String"))))) ())
(DTypeSig false "shellPairing" (TyCon "HeaderPairing"))
(DFunDef false "shellPairing" () (ERecordCreate "HeaderPairing" ((fa "prefix" (ELit (LString "shell:"))) (fa "tag" (ELit (LString "shell-because:"))) (fa "claim" (ELit (LString "stays-shell exemption"))) (fa "classes" (ELit (LString "reason classes"))))))
(DTypeSig false "blockedPairing" (TyCon "HeaderPairing"))
(DFunDef false "blockedPairing" () (ERecordCreate "HeaderPairing" ((fa "prefix" (ELit (LString "blocked:"))) (fa "tag" (ELit (LString "blocked-because:"))) (fa "claim" (ELit (LString "capability blocker"))) (fa "classes" (ELit (LString "capabilities"))))))
(DTypeSig false "classAfterPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "classAfterPrefix" ((PVar "prefix") (PVar "m")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "m"))))
(DTypeSig false "stripHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripHash" ((PVar "s")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trimAscii") (EVar "s"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EVar "t")) (EApp (EVar "stripHash") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "t"))) (EVar "t"))) (EVar "t")))))
(DTypeSig false "becauseClassOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "becauseClassOf" ((PVar "tag") (PVar "line")) (EApp (EApp (EVar "map") (ELam ((PVar "rest")) (EApp (EVar "firstToken") (EApp (EVar "trimAscii") (EVar "rest"))))) (EApp (EApp (EVar "stripPrefix") (EVar "tag")) (EApp (EVar "stripHash") (EVar "line")))))
(DTypeSig false "pairedHeaderErrors" (TyFun (TyCon "HeaderPairing") (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pairedHeaderErrors" ((PVar "p") (PVar "root") (PVar "g")) (EBlock (DoLet false false (PVar "want") (EApp (EApp (EVar "classAfterPrefix") (EFieldAccess (EVar "p") "prefix")) (EFieldAccess (EVar "g") "migration"))) (DoExpr (EIf (EBinOp "==" (EVar "want") (ELit (LString ""))) (EListLit) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but its run script cannot be read to confirm the reason: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EVar "filterMap") (EApp (EVar "becauseClassOf") (EFieldAccess (EVar "p") "tag"))) (EApp (EVar "splitNl") (EVar "src"))) (arm (PList) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString " carries no '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "tag"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "want"))) (ELit (LString "' header line — a "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "claim"))) (ELit (LString " the script itself never states"))))) (arm (PCons (PVar "c") PWild) () (EIf (EBinOp "==" (EVar "c") (EVar "want")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString " states '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "tag"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "' — registry and script name different "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "classes"))) (ELit (LString "")))))))))))))
(DTypeSig false "pairedHeaderViolations" (TyFun (TyCon "HeaderPairing") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pairedHeaderViolations" ((PVar "p") (PVar "root") (PVar "gates")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "pairedHeaderErrors") (EVar "p")) (EVar "root"))) (EVar "gates")))
(DTypeSig false "verifyClasses" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "verifyClasses" ((PVar "root") (PVar "gates") (PVar "shs")) (EMatch (EApp (EVar "gateCandidates") (EVar "root")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "could not enumerate gate candidates: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "cands")) () (EBlock (DoLet false false (PVar "tools") (EApp (EVar "toolNames") (EVar "root"))) (DoLet false false (PVar "runs") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "run"))) (EVar "gates"))) (DoLet false false (PVar "known") (EApp (EVar "knownOracles") (EVar "root"))) (DoExpr (EApp (EVar "Ok") (EListLit (ETuple (ELit (LString "unenrolled gate scripts")) (EApp (EApp (EApp (EVar "unenrolledViolations") (EVar "tools")) (EVar "runs")) (EVar "cands"))) (ETuple (ELit (LString "missing run targets")) (EApp (EApp (EVar "runTargetViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "missing oracle targets")) (EApp (EApp (EVar "oracleTargetViolations") (EVar "known")) (EVar "gates"))) (ETuple (ELit (LString "missing corpus targets")) (EApp (EApp (EVar "corpusTargetViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "unreachable entries")) (EApp (EVar "reachabilityViolations") (EVar "gates"))) (ETuple (ELit (LString "duplicate entry names")) (EApp (EVar "duplicateNameViolations") (EVar "gates"))) (ETuple (ELit (LString "duplicate baselineKeys")) (EApp (EVar "duplicateBaselineKeyViolations") (EVar "gates"))) (ETuple (ELit (LString "unsafe entry names")) (EApp (EApp (EVar "unsafeNameViolations") (EVar "gates")) (EVar "shs"))) (ETuple (ELit (LString "invalid cost class")) (EApp (EVar "invalidCostViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid tiers")) (EApp (EApp (EVar "flatMap") (EVar "gateTiersErrors")) (EVar "gates"))) (ETuple (ELit (LString "unselectable merge-tier gates")) (EApp (EVar "unselectableViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid migration class")) (EApp (EVar "invalidMigrationViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid link profile")) (EApp (EVar "invalidLinkViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid prepare")) (EApp (EVar "invalidPrepareViolations") (EVar "gates"))) (ETuple (ELit (LString "unpaired shell-because")) (EApp (EApp (EApp (EVar "pairedHeaderViolations") (EVar "shellPairing")) (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "unpaired blocked-because")) (EApp (EApp (EApp (EVar "pairedHeaderViolations") (EVar "blockedPairing")) (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "native gate stdout-only grading")) (EApp (EApp (EVar "nativeGradeViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "gate inputs its row does not name")) (EApp (EApp (EVar "unnamedInputViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "probes its row names no module of")) (EApp (EApp (EVar "unnamedProbeViolations") (EVar "root")) (EVar "gates"))))))))))
(DTypeSig false "renderClass" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))
(DFunDef false "renderClass" ((PTuple (PVar "title") (PList))) (EBinOp "++" (EBinOp "++" (ELit (LString "OK    ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ": 0\n"))))
(DFunDef false "renderClass" ((PTuple (PVar "title") (PVar "vs"))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "joinNl") (EApp (EVar "indentedNames") (EVar "vs")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FAIL  ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "vs"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString "\n"))))))
(DTypeSig false "verifyOutput" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "verifyOutput" ((PVar "root") (PVar "gates") (PVar "shs")) (EMatch (EApp (EApp (EApp (EVar "verifyClasses") (EVar "root")) (EVar "gates")) (EVar "shs")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))))) (arm (PCon "Ok" (PVar "classes")) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "vs"))) (EApp (EVar "listLen") (EVar "vs")))) (EVar "classes")))) (DoLet false false (PVar "body") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "renderClass")) (EVar "classes")))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Ok") (EBinOp "++" (EVar "body") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: OK — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "gates"))))) (ELit (LString " entries, 0 violations.\n"))))) (EApp (EVar "Err") (EBinOp "++" (EVar "body") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: FAIL — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " violation(s) across "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "gates"))))) (ELit (LString " entries.\n")))))))))))
(DData Private "VerifyArgs" () ((variant "VerifyArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "verifyArgSpec" (TyCon "ArgSpec"))
(DFunDef false "verifyArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate verify"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path")))))))
(DTypeSig false "verifyMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "verifyMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate verify: --registry needs a path")))))
(DTypeSig false "parseVerifyArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VerifyArgs"))))
(DFunDef false "parseVerifyArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "verifyArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "verifyArgSpec")) (EVar "verifyMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "VerifyArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))))))) (arm (PCons (PVar "p") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "unknownFlagMessage") (EVar "verifyArgSpec")) (EVar "p"))))))))
(DTypeSig true "verifyCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "verifyCmdBody" ((PVar "argv")) (EApp (EVar "emit") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseVerifyArgs") (EVar "argv"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "verify"))) (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "verify"))) (EApp (EVar "parseRegistry") (EVar "src")))) (ELam ((PVar "gates")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "verify"))) (EApp (EVar "parseShards") (EVar "src")))) (ELam ((PVar "shs")) (EApp (EApp (EApp (EVar "verifyOutput") (EApp (EVar "installedRoot") (ELit LUnit))) (EVar "gates")) (EVar "shs"))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "missingValueOverride" false) (mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false) (mem "indentedNames" false) (mem "nonBlank" false))))
(DUse false (UseGroup ("tools" "gate_oracles") ((mem "knownOracles" false))))
(DUse false (UseGroup ("tools" "gate_grading") ((mem "nativeGradeViolations" false))))
(DUse false (UseGroup ("tools" "gate_inputs") ((mem "gitLsFiles" false) (mem "unnamedInputViolations" false) (mem "unnamedProbeViolations" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("list") ((mem "isSortedBy" false) (mem "zip" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "value" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flagValue" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "Shard" false) (mem "parseRegistry" false) (mem "parseShards" false) (mem "parseSelector" false) (mem "tierPartOf" false) (mem "selectGates" false))))
(DUse false (UseGroup ("tools" "gate_cost") ((mem "baselineKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "endsWith" false) (mem "filterList" false) (mem "joinNl" false) (mem "joinWith" false) (mem "listLen" false) (mem "sortUniqS" false) (mem "splitNl" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false) (mem "toChars" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false))))
(DTypeSig false "candidatesFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "candidatesFor" ((PVar "root") (PVar "pattern")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitLsFiles") (EVar "root")) (EListLit (EVar "pattern")))) (ELam ((PVar "tracked")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "tracked") (EVar "$sec$s")))) (EApp (EApp (EVar "gitLsFiles") (EVar "root")) (EListLit (ELit (LString "-o")) (ELit (LString "--exclude-standard")) (EVar "pattern")))))))
(DTypeSig false "directlyUnderTest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "directlyUnderTest" ((PVar "p")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p"))) (ELit (LInt 2))))
(DTypeSig false "gateCandidates" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "gateCandidates" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "candidatesFor") (EVar "root")) (ELit (LString "*.sh")))) (ELam ((PVar "shScripts")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "nativeTests")) (EApp (EVar "sortUniqS") (EBinOp "++" (EVar "shScripts") (EApp (EApp (EVar "filterList") (EVar "directlyUnderTest")) (EVar "nativeTests")))))) (EApp (EApp (EVar "candidatesFor") (EVar "root")) (ELit (LString "test/*_test.mdk")))))))
(DTypeSig false "liveLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "liveLine" ((PVar "l")) (EBinOp "&&" (EApp (EVar "nonBlank") (EVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EApp (EVar "trimAscii") (EVar "l"))))))
(DTypeSig false "firstToken" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstToken" ((PVar "l")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EDictApp "find") (EVar "nonBlank")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "l")))))
(DTypeSig false "toolNames" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "toolNames" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test/CI-COVERAGE-TOOLS.txt")))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EApp (EMethodRef "map") (EVar "firstToken")) (EApp (EApp (EVar "filterList") (EVar "liveLine")) (EApp (EVar "splitNl") (EVar "src"))))))))
(DTypeSig false "stripSh" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripSh" ((PVar "p")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".sh"))) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "p")) (ELit (LInt 3)))) (EVar "p")) (EVar "p")))
(DTypeSig false "unenrolledViolations" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unenrolledViolations" ((PVar "tools") (PVar "runs") (PVar "candidates")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (ELit (LString "unenrolled: ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "  (not a `run` in test/gates.toml, not listed in test/CI-COVERAGE-TOOLS.txt)"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (EApp (EVar "stripSh") (EVar "c"))) (EVar "tools")) (EApp (EApp (EVar "contains") (EVar "c")) (EVar "runs")))))) (EVar "candidates"))))
(DTypeSig false "runTargetViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "runTargetViolations" ((PVar "root") (PVar "gates")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": run target does not exist: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ""))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ""))))))) (EVar "gates"))))
(DTypeSig false "foreignOracles" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "foreignOracles" () (EListLit (ELit (LString "wasm_emit_typed_main")) (ELit (LString "wasm_emit_modules_main"))))
(DTypeSig false "oracleTargetViolations" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "oracleTargetViolations" ((PVar "known") (PVar "gates")) (ELetGroup ((lgb "ofGate" (clause ((PVar "g")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": oracle not known to `test/build_oracles.sh --list` (nor the wasm-foreign set): "))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (EVar "unknown")) (EFieldAccess (EVar "g") "oracles"))))) (lgb "unknown" (clause ((PVar "o")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "o")) (EVar "known")) (EApp (EApp (EVar "contains") (EVar "o")) (EVar "foreignOracles"))))))) (EApp (EApp (EDictApp "flatMap") (EVar "ofGate")) (EVar "gates"))))
(DTypeSig false "reachabilityFor" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachabilityFor" ((PVar "all") (PVar "g")) (EMatch (EApp (EVar "parseSelector") (EFieldAccess (EVar "g") "name")) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": its own name is not a valid bare selector ("))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ") — reachable only via an explicit `name:"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "`, not the bare CLI form"))))) (arm (PCon "Ok" (PVar "sel")) () (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "h")) (EBinOp "==" (EFieldAccess (EVar "h") "name") (EFieldAccess (EVar "g") "name")))) (EApp (EApp (EVar "selectGates") (EListLit (EVar "sel"))) (EDictApp "all"))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `name:"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "` does not select this entry (registry/selector bug)"))))))))
(DTypeSig false "reachabilityViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reachabilityViolations" ((PVar "gates")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "reachabilityFor") (EVar "gates"))) (EVar "gates")))
(DTypeSig false "dirExists" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "dirExists" ((PVar "p")) (EMatch (EApp (EVar "listDir") (EVar "p")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EVar "True"))))
(DTypeSig false "corpusTargetViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "corpusTargetViolations" ((PVar "root") (PVar "gates")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": corpus directory does not exist: "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ""))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EVar "dirExists") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "c")))))) (EFieldAccess (EVar "g") "corpus"))))) (EVar "gates")))
(DTypeSig false "duplicateNameViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "duplicateNameViolations" ((PVar "gates")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "k"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString " entries share this name — a gate's shard row must not be ambiguous"))))) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "k"))) (EBinOp ">" (EVar "k") (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EDictApp "count") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")))) (EVar "gates"))))) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "name"))) (EVar "gates")))))))
(DTypeSig false "namesWithKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "namesWithKey" ((PVar "k") (PVar "gates")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "name"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EBinOp "==" (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")) (EVar "k")))) (EVar "gates"))))
(DTypeSig false "findGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "Option") (TyCon "Gate")))))
(DFunDef false "findGate" ((PVar "n") (PVar "gates")) (EApp (EApp (EDictApp "find") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")))) (EVar "gates")))
(DTypeSig false "declaresLiveShare" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyCon "Bool"))))
(DFunDef false "declaresLiveShare" ((PVar "gates") (PVar "g")) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "sharesBaselineWith") (ELit (LString ""))) (EVar "False") (EIf (EBinOp "==" (EFieldAccess (EVar "g") "sharesBaselineWith") (EFieldAccess (EVar "g") "name")) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "findGate") (EFieldAccess (EVar "g") "sharesBaselineWith")) (EVar "gates")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "o")) () (EBinOp "==" (EApp (EVar "baselineKey") (EFieldAccess (EVar "o") "run")) (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "countUndeclared" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "countUndeclared" ((PVar "gates") (PVar "names")) (EApp (EApp (EDictApp "count") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "findGate") (EVar "n")) (EVar "gates")) (arm (PCon "Some" (PVar "g")) () (EApp (EVar "not") (EApp (EApp (EVar "declaresLiveShare") (EVar "gates")) (EVar "g")))) (arm (PCon "None") () (EVar "True"))))) (EVar "names")))
(DTypeSig false "sharedKeyViolation" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sharedKeyViolation" ((PVar "gates") (PVar "k")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "namesWithKey") (EVar "k")) (EVar "gates"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "countUndeclared") (EVar "gates")) (EVar "owners"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "listLen") (EVar "owners")) (ELit (LInt 2))) (EBinOp "==" (EVar "open") (ELit (LInt 1)))) (EVar "None") (EIf (EBinOp "==" (EVar "open") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ": entries "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "owners")))) (ELit (LString " all declare shares_baseline_with, so the group has no anchor row — exactly one entry must stay unhatched")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ": entries "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "owners")))) (ELit (LString " derive the same baselineKey — their cost histories would be spliced together; declare a deliberate migration with shares_baseline_with")))))))))
(DTypeSig false "staleShareViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "staleShareViolations" ((PVar "gates")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": stale shares_baseline_with '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "sharesBaselineWith"))) (ELit (LString "' — it must name another entry deriving the same baselineKey; remove it once the old entry is gone"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "g") "sharesBaselineWith") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "declaresLiveShare") (EVar "gates")) (EVar "g")))))) (EVar "gates"))))
(DTypeSig false "duplicateBaselineKeyViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "duplicateBaselineKeyViolations" ((PVar "gates")) (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "sharedKeyViolation") (EVar "gates"))) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")))) (EVar "gates")))) (EApp (EVar "staleShareViolations") (EVar "gates"))))
(DTypeSig false "nameCharOk" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "nameCharOk" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "/")))))
(DTypeSig false "nameLeadOk" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "nameLeadOk" ((PVar "c")) (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DTypeSig false "firstBadChar" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyTuple (TyCon "Char") (TyCon "Int")))))
(DFunDef false "firstBadChar" ((PVar "cs")) (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "c") PWild)) (EApp (EVar "not") (EApp (EVar "nameCharOk") (EVar "c"))))) (EApp (EApp (EVar "zip") (EVar "cs")) (ERangeList (ELit (LInt 1)) (EApp (EMethodRef "length") (EVar "cs")) true))))
(DTypeSig false "unsafeName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unsafeName" ((PVar "kind") (PVar "n")) (EMatch (EApp (EMethodRef "toList") (EApp (EVar "toChars") (EVar "n"))) (arm (PList) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(empty): a ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name is empty — it cannot be selected, quoted or generated"))))) (arm (PCons (PVar "lead") PWild) ((GBool (EApp (EVar "not") (EApp (EVar "nameLeadOk") (EVar "lead"))))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name must start with a letter, a digit or '_'"))))) (arm (PVar "cs") () (EMatch (EApp (EVar "firstBadChar") (EVar "cs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "c") (PVar "at"))) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " name contains '"))) (EApp (EVar "$core.display") (EApp (EVar "charToStr") (EVar "c")))) (ELit (LString "' at position "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "at")))) (ELit (LString " — allowed characters are letters, digits, '_', '.' and '/' (a name is emitted into ci.yml and re-read as an unquoted shell word)")))))))))
(DTypeSig false "unsafeNameViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unsafeNameViolations" ((PVar "gates") (PVar "shs")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "unsafeName") (ELit (LString "gate"))) (EFieldAccess (EVar "g") "name")))) (EVar "gates")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "unsafeName") (ELit (LString "shard row"))) (EFieldAccess (EVar "s") "name")))) (EVar "shs"))))
(DTypeSig false "costClassOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "costClassOk" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "cheap"))) (EBinOp "==" (EVar "c") (ELit (LString "medium")))) (EBinOp "==" (EVar "c") (ELit (LString "heavy")))))
(DTypeSig false "invalidCostViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidCostViolations" ((PVar "gates")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": cost '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString "' is not one of cheap/medium/heavy"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EVar "costClassOk") (EFieldAccess (EVar "g") "cost"))))) (EVar "gates"))))
(DTypeSig false "unselectableViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unselectableViolations" ((PVar "gates")) (EApp (EApp (EMethodRef "map") (EVar "unselectableText")) (EApp (EApp (EVar "filterList") (EVar "neverSelected")) (EVar "gates"))))
(DTypeSig false "neverSelected" (TyFun (TyCon "Gate") (TyCon "Bool")))
(DFunDef false "neverSelected" ((PVar "g")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "g") "sources"))) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "g") "corpus"))))
(DTypeSig false "unselectableText" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "unselectableText" ((PVar "g")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `sources` and `corpus` are both empty, so no changed path selects this merge-tier gate — name what it reads"))))
(DTypeSig false "tierNameOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "tierNameOk" ((PVar "t")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString "merge"))) (EBinOp "==" (EVar "t") (ELit (LString "nightly")))) (EBinOp "==" (EVar "t") (ELit (LString "ondemand")))))
(DTypeSig false "hasModeSep" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasModeSep" ((PVar "tok")) (EBinOp ">" (EApp (EVar "stringLength") (EVar "tok")) (EApp (EVar "stringLength") (EApp (EVar "tierPartOf") (EVar "tok")))))
(DTypeSig false "tierTokenErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tierTokenErrors" ((PVar "gname") (PVar "tok")) (EIf (EApp (EVar "not") (EApp (EVar "tierNameOk") (EApp (EVar "tierPartOf") (EVar "tok")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": run token '"))) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "' — tier '"))) (EApp (EVar "$core.display") (EApp (EVar "tierPartOf") (EVar "tok")))) (ELit (LString "' is not one of merge/nightly/ondemand")))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "tierPartOf") (EVar "tok")) (ELit (LString "ondemand"))) (EApp (EVar "hasModeSep") (EVar "tok"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString ": run token '"))) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "' — 'ondemand' cannot carry a mode; nothing invokes the gate, so there is no invocation for a mode to differ from")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "hasOndemand" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "hasOndemand" ((PVar "tokens")) (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "tierPartOf") (EVar "t")) (ELit (LString "ondemand"))))) (EVar "tokens")))
(DTypeSig false "gateTiersErrors" (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gateTiersErrors" ((PVar "g")) (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "g") "tiers")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers is empty — every gate has at least one run; a gate nothing invokes is tiers = [\"ondemand\"]")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "g") "tiers"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EFieldAccess (EVar "g") "tiers")))) (ELit (LString " is not sorted and unique")))) (EIf (EBinOp "&&" (EApp (EVar "hasOndemand") (EFieldAccess (EVar "g") "tiers")) (EBinOp ">" (EApp (EVar "listLen") (EFieldAccess (EVar "g") "tiers")) (ELit (LInt 1)))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": tiers "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EFieldAccess (EVar "g") "tiers")))) (ELit (LString " mixes 'ondemand' with a real run — 'ondemand' means nothing invokes this gate, so it appears alone or not at all")))) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "tierTokenErrors") (EFieldAccess (EVar "g") "name"))) (EFieldAccess (EVar "g") "tiers")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "migrationClasses" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "migrationClasses" () (EListLit (ELit (LString "native-wrap")) (ELit (LString "native-rewrite")) (ELit (LString "shell:trust-anchor")) (ELit (LString "shell:instrumentation")) (ELit (LString "shell:external-harness")) (ELit (LString "blocked:interactive-handle")) (ELit (LString "blocked:concurrent-spawn")) (ELit (LString "blocked:detached-process")) (ELit (LString "split-first")) (ELit (LString "inverted-polarity")) (ELit (LString "done"))))
(DTypeSig false "invalidMigrationViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidMigrationViolations" ((PVar "gates")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' is not one of "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "migrationClasses")))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "g") "migration")) (EVar "migrationClasses"))))) (EVar "gates"))))
(DTypeSig false "invalidLinkViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidLinkViolations" ((PVar "gates")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": link '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "link"))) (ELit (LString "' is not one of production/differential"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "g") "link")) (EListLit (ELit (LString "production")) (ELit (LString "differential"))))))) (EVar "gates"))))
(DTypeSig false "invalidPrepareViolations" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "invalidPrepareViolations" ((PVar "gates")) (EApp (EApp (EDictApp "flatMap") (EVar "prepareErrors")) (EVar "gates")))
(DTypeSig false "prepareErrors" (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "prepareErrors" ((PVar "g")) (EBlock (DoLet false false (PVar "unrun") (EIf (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "g") "prepare")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": `prepare` runs only for a native row (kind is `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "kind"))) (ELit (LString "`)")))) (EListLit))) (DoLet false false (PVar "noProgram") (EMatch (EFieldAccess (EVar "g") "prepare") (arm (PCons (PLit (LString "")) PWild) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": prepare has an empty first element (the program)"))))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "++" (EVar "unrun") (EVar "noProgram")))))
(DData Private "HeaderPairing" () ((variant "HeaderPairing" (ConNamed (field "prefix" (TyCon "String")) (field "tag" (TyCon "String")) (field "claim" (TyCon "String")) (field "classes" (TyCon "String"))))) ())
(DTypeSig false "shellPairing" (TyCon "HeaderPairing"))
(DFunDef false "shellPairing" () (ERecordCreate "HeaderPairing" ((fa "prefix" (ELit (LString "shell:"))) (fa "tag" (ELit (LString "shell-because:"))) (fa "claim" (ELit (LString "stays-shell exemption"))) (fa "classes" (ELit (LString "reason classes"))))))
(DTypeSig false "blockedPairing" (TyCon "HeaderPairing"))
(DFunDef false "blockedPairing" () (ERecordCreate "HeaderPairing" ((fa "prefix" (ELit (LString "blocked:"))) (fa "tag" (ELit (LString "blocked-because:"))) (fa "claim" (ELit (LString "capability blocker"))) (fa "classes" (ELit (LString "capabilities"))))))
(DTypeSig false "classAfterPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "classAfterPrefix" ((PVar "prefix") (PVar "m")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "m"))))
(DTypeSig false "stripHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripHash" ((PVar "s")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trimAscii") (EVar "s"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EVar "t")) (EApp (EVar "stripHash") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "t"))) (EVar "t"))) (EVar "t")))))
(DTypeSig false "becauseClassOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "becauseClassOf" ((PVar "tag") (PVar "line")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rest")) (EApp (EVar "firstToken") (EApp (EVar "trimAscii") (EVar "rest"))))) (EApp (EApp (EVar "stripPrefix") (EVar "tag")) (EApp (EVar "stripHash") (EVar "line")))))
(DTypeSig false "pairedHeaderErrors" (TyFun (TyCon "HeaderPairing") (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pairedHeaderErrors" ((PVar "p") (PVar "root") (PVar "g")) (EBlock (DoLet false false (PVar "want") (EApp (EApp (EVar "classAfterPrefix") (EFieldAccess (EVar "p") "prefix")) (EFieldAccess (EVar "g") "migration"))) (DoExpr (EIf (EBinOp "==" (EVar "want") (ELit (LString ""))) (EListLit) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (arm (PCon "Err" (PVar "m")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but its run script cannot be read to confirm the reason: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "becauseClassOf") (EFieldAccess (EVar "p") "tag"))) (EApp (EVar "splitNl") (EVar "src"))) (arm (PList) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString " carries no '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "tag"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "want"))) (ELit (LString "' header line — a "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "claim"))) (ELit (LString " the script itself never states"))))) (arm (PCons (PVar "c") PWild) () (EIf (EBinOp "==" (EVar "c") (EVar "want")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": migration '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "migration"))) (ELit (LString "' but "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString " states '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "tag"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "' — registry and script name different "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "classes"))) (ELit (LString "")))))))))))))
(DTypeSig false "pairedHeaderViolations" (TyFun (TyCon "HeaderPairing") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "pairedHeaderViolations" ((PVar "p") (PVar "root") (PVar "gates")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "pairedHeaderErrors") (EVar "p")) (EVar "root"))) (EVar "gates")))
(DTypeSig false "verifyClasses" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "verifyClasses" ((PVar "root") (PVar "gates") (PVar "shs")) (EMatch (EApp (EVar "gateCandidates") (EVar "root")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "could not enumerate gate candidates: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "cands")) () (EBlock (DoLet false false (PVar "tools") (EApp (EVar "toolNames") (EVar "root"))) (DoLet false false (PVar "runs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "run"))) (EVar "gates"))) (DoLet false false (PVar "known") (EApp (EVar "knownOracles") (EVar "root"))) (DoExpr (EApp (EVar "Ok") (EListLit (ETuple (ELit (LString "unenrolled gate scripts")) (EApp (EApp (EApp (EVar "unenrolledViolations") (EVar "tools")) (EVar "runs")) (EVar "cands"))) (ETuple (ELit (LString "missing run targets")) (EApp (EApp (EVar "runTargetViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "missing oracle targets")) (EApp (EApp (EVar "oracleTargetViolations") (EVar "known")) (EVar "gates"))) (ETuple (ELit (LString "missing corpus targets")) (EApp (EApp (EVar "corpusTargetViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "unreachable entries")) (EApp (EVar "reachabilityViolations") (EVar "gates"))) (ETuple (ELit (LString "duplicate entry names")) (EApp (EVar "duplicateNameViolations") (EVar "gates"))) (ETuple (ELit (LString "duplicate baselineKeys")) (EApp (EVar "duplicateBaselineKeyViolations") (EVar "gates"))) (ETuple (ELit (LString "unsafe entry names")) (EApp (EApp (EVar "unsafeNameViolations") (EVar "gates")) (EVar "shs"))) (ETuple (ELit (LString "invalid cost class")) (EApp (EVar "invalidCostViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid tiers")) (EApp (EApp (EDictApp "flatMap") (EVar "gateTiersErrors")) (EVar "gates"))) (ETuple (ELit (LString "unselectable merge-tier gates")) (EApp (EVar "unselectableViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid migration class")) (EApp (EVar "invalidMigrationViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid link profile")) (EApp (EVar "invalidLinkViolations") (EVar "gates"))) (ETuple (ELit (LString "invalid prepare")) (EApp (EVar "invalidPrepareViolations") (EVar "gates"))) (ETuple (ELit (LString "unpaired shell-because")) (EApp (EApp (EApp (EVar "pairedHeaderViolations") (EVar "shellPairing")) (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "unpaired blocked-because")) (EApp (EApp (EApp (EVar "pairedHeaderViolations") (EVar "blockedPairing")) (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "native gate stdout-only grading")) (EApp (EApp (EVar "nativeGradeViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "gate inputs its row does not name")) (EApp (EApp (EVar "unnamedInputViolations") (EVar "root")) (EVar "gates"))) (ETuple (ELit (LString "probes its row names no module of")) (EApp (EApp (EVar "unnamedProbeViolations") (EVar "root")) (EVar "gates"))))))))))
(DTypeSig false "renderClass" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))
(DFunDef false "renderClass" ((PTuple (PVar "title") (PList))) (EBinOp "++" (EBinOp "++" (ELit (LString "OK    ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ": 0\n"))))
(DFunDef false "renderClass" ((PTuple (PVar "title") (PVar "vs"))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "joinNl") (EApp (EVar "indentedNames") (EVar "vs")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FAIL  ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "vs"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString "\n"))))))
(DTypeSig false "verifyOutput" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "verifyOutput" ((PVar "root") (PVar "gates") (PVar "shs")) (EMatch (EApp (EApp (EApp (EVar "verifyClasses") (EVar "root")) (EVar "gates")) (EVar "shs")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))))) (arm (PCon "Ok" (PVar "classes")) () (EBlock (DoLet false false (PVar "n") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "vs"))) (EApp (EVar "listLen") (EVar "vs")))) (EVar "classes")))) (DoLet false false (PVar "body") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "renderClass")) (EVar "classes")))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Ok") (EBinOp "++" (EVar "body") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: OK — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "gates"))))) (ELit (LString " entries, 0 violations.\n"))))) (EApp (EVar "Err") (EBinOp "++" (EVar "body") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate verify: FAIL — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " violation(s) across "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "gates"))))) (ELit (LString " entries.\n")))))))))))
(DData Private "VerifyArgs" () ((variant "VerifyArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "verifyArgSpec" (TyCon "ArgSpec"))
(DFunDef false "verifyArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate verify"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path")))))))
(DTypeSig false "verifyMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "verifyMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate verify: --registry needs a path")))))
(DTypeSig false "parseVerifyArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VerifyArgs"))))
(DFunDef false "parseVerifyArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "verifyArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "verifyArgSpec")) (EVar "verifyMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "VerifyArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))))))) (arm (PCons (PVar "p") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "unknownFlagMessage") (EVar "verifyArgSpec")) (EVar "p"))))))))
(DTypeSig true "verifyCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "verifyCmdBody" ((PVar "argv")) (EApp (EVar "emit") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseVerifyArgs") (EVar "argv"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "verify"))) (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "verify"))) (EApp (EVar "parseRegistry") (EVar "src")))) (ELam ((PVar "gates")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "verify"))) (EApp (EVar "parseShards") (EVar "src")))) (ELam ((PVar "shs")) (EApp (EApp (EApp (EVar "verifyOutput") (EApp (EVar "installedRoot") (ELit LUnit))) (EVar "gates")) (EVar "shs"))))))))))))
