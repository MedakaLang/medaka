# META
source_lines=1346
stages=DESUGAR,MARK
# SOURCE
import types.capability_manifest.{
  CapabilityManifest(..), ManifestRequest(..), ManifestLookup(..),
  InvocationProtocol(..), FrozenAtom(..), FrozenAuthority(..), FrozenVariable,
  lookupManifest
}
import types.capability_policy.{
  answeredWhy, manifestAllowedBy, permitAmong, qualifiedLabel, unansweredWhy
}
import map as FV
import map.{Map}
import types.target_profile.{isGatedLabel}
import types.effect_domain.{renderAxisVal}
import frontend.ast.{TyConOrigin(..), bareDecl}
import driver.loader.{moduleNameOf}
import string.{
  chars, contains as hasText, lines, split, splitOnce, trimAscii, trimLeft,
  unlines
}
import tools.run_policy.{
  AxisGrants, Grant(..), RunPolicy(..), decidingEntries, grantEntries,
  policyKey, qualifiedKeys, readGrantLines, readPolicy
}
import support.manifest.{tomlQuoted}
import types.effect_domain.{
  canonParam, dantichain, drender, dsub, isSubTop, Param(..), pathClimbs,
  pathSpelling, programSpelling
}
import types.effect_param_decode.{atomOfLabel, dtopIn}
import backend.core_validate.{externLabels}
import types.effect_policy as EP
import types.effect_policy.{
  PolicyVerdict(..), Permit(..), buildCallGraph, fnEffectsTable, refusedLike,
  topNames, viaChain, allOk
}
import types.effect_rows.{atomKey, atomLabel, labelKey, Atom(..), EffLabel(..)}
import ir.dce.{
  ReachRoots(..), declaresBuiltins, reachedExternRoutes, runtimeUnit
}
-- compiler/tools/check_policy.mdk — the native `medaka check-policy` capability
-- policy checker.  Given a
-- plugin file, a policy (`--allow L1,L2,…` or `--policy <file>`) and an entry
-- function (`--fn name`):
--   1. the CLI loads the file and its imports as `medaka check` does and refuses
--      what `check` refuses; `analyzeProgram` elaborates the loaded program once,
--      and `manifest` reads its row from the same analysis;
--   2. build a call graph (name → set of called top-level names) from the
--      DESUGARED ASTs of the program's own modules (conservative EVar collection);
--   3. the inferred schemes include prelude names -- `--fn <name>` is arbitrary
--      user input looked up DIRECTLY in the effect table (see `analyzeProgram`);
--   4. read each fn's inferred effect row → its concrete labels
--      (effrowLabels/atomLabel);
--   5. policy compare: a label is forbidden iff it is NOT in the policy set
--      or its parameter is outside every entry the policy file gives that
--      label (`Net = "host/*"`);
--   6. if any forbidden label → REJECT with the call chain that introduces the
--      forbidden effects (`effectRoute`); else ACCEPT and run the plugin on a sample
--      request with stub platform capabilities (cacheGet/cacheSet/logEvent).
--
-- The evaluator's externBindings is fixed and user-declared `extern`s get no eval
-- cell, so the platform stubs are SYNTHESIZED Medaka funDefs (parsed from a tiny source
-- string) that shadow those names, prepended to the prelude and driven by
-- evalModulesRootEnvFacts + apply.  The stubbed `logEvent` writes the `   [LOG] …`
-- line directly to the captured output buffer (eval's outputChunks), so the log
-- comes before the result.

import frontend.ast.{
  EffParamTy(..), effParamSurface, Decl(..), Expr(..), noBinderId, noDeclLoc
}
import driver.main_autoprint.{shouldAutoPrintMain}
import frontend.parser.{parse}
import frontend.desugar.{desugar}
import types.repr.{Scheme(..), Mono(..), normalize}
import types.private_mangle.{
  ScopedUnit(..), mangleCtorCollisionsPair, scopeUnitNames
}
import types.publish.{TcReport, moduleSchemes}
import types.tc_types.{
  ElabResult, DriveInputs(..), DriveOutputs(..), StepKeys, DeclEnvModule(..)
}
import frontend.resolve.{
  ResolvedProgram, resolvedRuntime, resolvedCore, resolvedModules
}
import types.typecheck.{
  elaborateModulesWithReport,
  elaborateModulesKeyed,
  entrySplit,
  pubSchemes,
  bindingGrantArity,
}
import types.program_facts.{factsOfElab}
import types.runtime_abi.{runtimeAbi}
import eval.eval.{
  Value(..), evalModulesRootEnvFacts, buildStampExterns, externBindings, apply,
  readOutput, resetOutput, ppValue
}
import support.util.{
  sortUniqS, joinWith, escStr, lookupAssoc, filterList, listLen, anyList,
  contains, dedup, isNonEmptyL, zipL
}
import list.{last, partition, replicate, unique}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omFromPairs, omHasKey, omKeys, omLookup
}

-- ── the policy asked for ─────────────────────────────────────────────────
-- What `check-policy` judges a row against: the labels `--allow` names, or
-- the text of the file `--policy` names.
public export data PolicyAsked = AllowLabels String | PolicyFile String String

-- The policy [asked] states, or why it states none.  A file is read by the
-- reader of `run --policy`, so the verdict is the run's.
export
askedPolicy : PolicyAsked -> Result String RunPolicy
askedPolicy (AllowLabels text) = allowedPolicy text
askedPolicy (PolicyFile file text) =
  mapErr (reason => "the policy \{reason}") (readPolicy file text)

-- The policy an `--allow` list states: each label it names, granted whole.
-- An entry is a label or `module.label`.  A grant with a value is a line of
-- a policy file, which `--policy` reads and nothing here does: one syntax
-- says what a key, a string and a table mean.
export
allowedPolicy : String -> Result String RunPolicy
allowedPolicy text
  | any (mark => hasText mark text) ["\n", "\"", "[", "{"] = Err valuedText
  | otherwise =
    let entries = filter (/= "") (map trimAscii (split "," text))
    if all isNamed entries then
      wholeGrants entries
    else
      andThen (allOk (map allowedEntry entries)) (asked =>
        Err (valuedLines asked))

-- The policy that grants each of [labels] whole.
wholeGrants : List String -> Result String RunPolicy
wholeGrants labels =
  readGrantLines
    (unlines (map (label => "\{tomlQuoted label} = true") (unique labels)))

-- One entry of a list that is not all names: the label it names and the
-- plain text it gives the label, or why no line of a policy file says it.
allowedEntry : String -> Result String (String, Option String)
allowedEntry entry
  | isNamed entry = Ok (entry, None)
  | otherwise = match splitOnce "=" entry
    None =>
      Err
        "`\{entry}` is no label; `--allow` takes label names with commas between them (`Cache,Log`), and `--policy <file>` reads a policy file"
    Some (rawKey, rawValue) =>
      let key = trimAscii rawKey
      let value = trimAscii rawValue
      let plain =
        value /= ""
          && not (any (mark => hasText mark value) ["=", ";", "}", "]"])
      if key == "" || not (isNamed key) || not plain then
        Err valuedText
      else if value == "true" then
        Err
          "`\{entry}`: `--allow` takes label names, each granted whole, so write `\{key}` alone; in a policy file `\{keyLine key} = true` grants the label whole, and `\{keyLine key} = \"true\"` the element named `true`"
      else if value == "false" then
        Err
          "`\{entry}`: `--allow` names the labels that are granted; leave `\{key}` out to grant none of it"
      else
        Ok (key, Some value)

-- A key as a policy file writes it: a bare key with a dot would be a table
-- and a key in it, and one with a prime is no bare key.
keyLine : String -> String
keyLine key = if hasText "." key || hasText "'" key then tomlQuoted key else key

-- Why a list that gives a label a value is refused: the policy file that
-- says what the whole list says, where the file's reader takes its keys, and
-- that reader's reason where it does not.
valuedLines : List (String, Option String) -> String
valuedLines asked =
  let valued = filterMap ((key, value) => map (v => "\{key}=\{v}") value) asked
  let line key =
    let given = filter ((k, _) => k == key) asked
    match filterMap snd given
      values if length values < length given => "\{keyLine key} = true"
      [value] => "\{keyLine key} = \{tomlQuoted value}"
      values => "\{keyLine key} = [\{joinWith ", " (map tomlQuoted values)}]"
  let lines = map line (unique (map fst asked))
  match readGrantLines (unlines lines)
    Err reason => reason
    Ok _ =>
      "`--allow` takes label names, and \{joinWith ", " (map (e => "`\{e}`") valued)} \{if length valued == 1 then "gives one" else "give them"} a value. A grant with a value is a line of a policy file: in place of `--allow`, pass `--policy <file>` with a file that holds\n\n    [agent.capabilities]\n\{joinWith "\n" (map (l => "    \{l}") lines)}"

valuedText : String
valuedText =
  "`--allow` takes label names (`Cache,Log`); a grant with a value is a line of a policy file, so write these grants under `[agent.capabilities]` in a file, as `medaka manifest` prints them, and pass it with `--policy <file>`"

labelChar : Char -> Bool
labelChar c = charIsAlpha c || c >= '0' && c <= '9' || c == '_' || c == '.'

-- Whether [text] is names joined by dots, as a label or a module key is
-- written bare.  A prime belongs to the name it follows (`Host'`): one that
-- opens the text or a segment is a quote, which a policy file reads as the
-- key inside it.
isNamed : String -> Bool
isNamed text = go False (chars text)
  where
    go _ [] = True
    go inName (c :: rest)
      | c == '\'' = inName && go True rest
      | otherwise = labelChar c && go (c /= '.') rest

-- [policy] as a reject report renders it (`{…}`): each key with what it was
-- written to grant, a table as one entry with its axes.  The domain [domainOf]
-- gives a key shapes the text only (a Set's members are shown together); a
-- verdict reads each label's own (`decidingEntries`).
export
grantLabels : (String -> Option Param) -> RunPolicy -> List String
grantLabels domainOf policy =
  flatMap
    ((key, grant) => grantTexts (optionOr PUnit (domainOf key)) key grant)
    policy.grants

grantTexts : Param -> String -> Grant -> List String
grantTexts domain key grant =
  let shown = shownKey key
  match grant
    Whole => [shown]
    Elements [] => ["\{shown} {}"]
    Elements elements =>
      policyLabels
        (map
          (entry => (shown, entry))
          (grantEntries domain (Elements elements)))
    Axes axes => [shown ++ tableText domain axes]
    Tables tables =>
      map (axes => shown ++ tableText domain axes) (FV.values tables)

-- A key as the report shows it: a label or `module.label` as it is, and any
-- other in quotes, so that a key holding a space or a comma is not read as
-- two grants.
shownKey : String -> String
shownKey key = if isNamed key then key else tomlQuoted key

-- A table as written: an axis granted whole is `Axis=*`, one value on an axis
-- that is no Set is the value, and several values are shown together.
tableText : Param -> AxisGrants -> String
tableText domain axes =
  let schema = match domain
    PProduct declared => declared
    _ => []
  let shown (axis, elements) = match (elements, lookupAssoc axis schema)
    (None, _) => (shownKey axis, EPTop)
    (Some [one], Some (PSet _)) => (shownKey axis, EPSet [one])
    (Some [one], _) => (shownKey axis, EPLit one)
    (Some several, _) => (shownKey axis, EPSet several)
  effParamSurface quoteTok (EPProduct (map shown axes))

-- Entries as the reject report renders them: a bare entry as the label, a
-- parameterized one as an atom writes it (`L "pat"`).
export
policyLabels : List (String, EffParamTy) -> List String
policyLabels [] = []
policyLabels ((l, p) :: rest) =
  l ++ effParamSurface quoteTok p :: policyLabels rest

-- ── 7. accept: run the plugin on a sample request with stub capabilities ─────
-- Synthetic stub funDefs that shadow the user-declared platform externs.  Parsed
-- from source so we don't hand-build the `stringConcat`/literal AST.  `logEvent`
-- writes a `   [LOG] <s>\n` line straight to the captured output
-- buffer (eval forces putStr → outputChunks), so the log lines land BEFORE the
-- transform-result line printed afterward.
--
-- The stdlib platform externs (getEnv/runCommand/readFile/writeFile/… — the
-- file/net/env catalog declared in stdlib/runtime.mdk) are native-only: they
-- have NO binding under the tree-walk interpreter, so a plugin that reaches one
-- during this accept-path demo run would panic `unbound identifier: getEnv`.
-- We stub them here as effectful NO-OPS returning a benign placeholder
-- (`None` / `Err ""` / `[]`), so the demo run completes cleanly.  An entry that
-- reaches an extern this list and the interpreter both lack is not run at all
-- (`unprovidedExterns`), so a missing row costs a sample and no verdict.  This ONLY
-- affects check-policy's accept demo; `medaka run` never touches these stubs and
-- keeps its native-only behaviour.  These bodies are eval'd but never
-- typechecked, so `Err ""` serves for EVERY `Result _ a`-returning extern
-- regardless of the Ok payload type.
stubSource : String
stubSource = stringConcat
  [
    "cacheGet req = \"\"\n",
    "cacheSet req result = ()\n",
    "logEvent s = putStr (stringConcat [\"   [LOG] \", s, \"\\n\"])\n",
    -- env
    "getEnv k = None\n",
    "args u = []\n",
    "executablePath u = \"\"\n",
    "currentDir u = Err \"\"\n",
    "environment u = []\n",
    "processIdRaw u = 1\n",
    "hostNameRaw u = \"localhost\"\n",
    "cpuCountRaw u = 1\n",
    -- file read: each file extern takes its path's grant last
    "readFile p g = Err \"\"\n",
    "readFileBytes p g = Err \"\"\n",
    "fileExists p g = False\n",
    "canonicalizePath p g = Err \"\"\n",
    "listDir p g = Err \"\"\n",
    "statFile p g = Err \"\"\n",
    -- file write
    "writeFile p c g = Err \"\"\n",
    "writeFileBytes p b g = Err \"\"\n",
    "appendFile p c g = Err \"\"\n",
    "makeDir p g = Err \"\"\n",
    "removeFile p g = Err \"\"\n",
    "rename o n gs gd = Err \"\"\n",
    "removeDir p g = Err \"\"\n",
    -- exec: the program's grant is last
    "runCommand cmd a g = Err \"\"\n",
    "runCommandBatch cmd j a g = []\n",
    -- net: a host's grant is last
    "netResolve h g = Err \"\"\n",
    "netTcpConnect h p g = Err \"\"\n",
    "netTcpListen h p g = Err \"\"\n",
    "netListenPort fd = Err \"\"\n",
    "netTcpAccept fd = Err \"\"\n",
    "netSend fd b = Err \"\"\n",
    "netRecv fd n = Err \"\"\n",
    "netShutdown fd how = Err \"\"\n",
    "netClose fd = Err \"\"\n",
    "netSetTimeout fd ms = Err \"\"\n",
  ]

sampleRequest : String
sampleRequest = "X-Forwarded-For: 192.168.1.1"

-- Run `fn` on the sample request with stub platform impls, returning the
-- captured stdout (LOG lines) ++ the transform line.  An entry whose type
-- quantifies authorities first takes one grant per authority
-- (EFFECTS-SEMANTICS §8); the sample run grants each the whole domain.
runPlugin : String -> Int -> ElabResult -> String
runPlugin fnName grants elab =
  let stubD = desugar (parse stubSource)
  -- The plugin runs ELABORATED, as `run` does: an interface default reaches an
  -- instance only through the elaboration's disposition table.  The stubs are
  -- plain prelude-level values the evaluator binds after the prelude.
  let (coreE, modulesE) =
    mangleCtorCollisionsPair [] (elab.erCore, elab.erModules)
  let facts = factsOfElab elab
  resetOutput ()
  let rootEnv =
    evalModulesRootEnvFacts
      facts
      (buildStampExterns ())
      (coreE ++ stubD)
      modulesE
  match lookupValue fnName rootEnv
    None => "   (no '" ++ fnName ++ "' binding in output)\n"
    Some fnVal =>
      let granted = fold (f _ => apply f (VList [])) fnVal (replicate grants ())
      let result = apply granted (VString sampleRequest)
      let logged = readOutput ()
      "\{logged}   \{fnName} \{escStr sampleRequest} = \{ppValue result}\n"

-- The externs the sample run of [fnName] reaches and has no binding for: a
-- foreign function of the plugin's own, or a primitive neither the interpreter
-- nor `stubSource` provides.  Reaching one would stop the run, so an entry
-- with any is not run.  The reach is the target check's of what the interpreter
-- evaluates, with the entry in `main`'s place.
unprovidedExterns : String -> TargetInputs -> List String
unprovidedExterns fnName target =
  let stubs = desugar (parse stubSource)
  let provided =
    omFromNames
      (map fst (externBindings ())
        ++ map fst (buildStampExterns ())
        ++ filterMap definedName stubs)
      omEmpty
  let routes =
    reachedExternRoutes
      StartupRoots
      (Some (runtimeUnit, target.tiRuntime))
      target.tiCore
      (startingAt fnName target.tiModules)
  -- A foreign function spelled like a built-in is not the built-in.
  let stubbed (mid, n) =
    omHasKey n provided && (declaresBuiltins mid || isNone (runtimeAbi n))
  unique (map snd (filter (key => not (stubbed key)) (map fst routes)))

definedName : Decl -> Option String
definedName (DFunDef _ n _ _ _ _) = Some n
definedName (DAttrib _ d) = definedName d
definedName _ = None

-- [modules] with the entry module's `main` running [fnName].
startingAt : String -> List (String, List Decl) -> List (String, List Decl)
startingAt "main" modules = modules
startingAt _ [] = []
startingAt fnName [(mid, decls)] =
  let start = DFunDef False "main" [] (EVar fnName) noDeclLoc noBinderId
  [(mid, start :: filter (d => definedName d /= Some "main") decls)]
startingAt fnName (m :: rest) = m :: startingAt fnName rest

-- The report's line when no sample is run.
noSampleRun : String -> Sample
noSampleRun why = NoSample "   no sample run: \{why}\n"

lookupValue : String -> List (String, Value e) -> Option (Value e)
lookupValue _ [] = None
lookupValue k ((n, v) :: rest) = if k == n then Some v else lookupValue k rest

-- ── the analysis `check-policy` and `manifest` share ───────────────────────
-- One elaboration of a loaded, resolve-clean program: the loader's module
-- list, each module DESUGARED, dependency-first with the entry last.  Both
-- verbs read the entry's row from it, so a manifest's claim and a policy
-- verdict over the same target come from one analysis, and the accepted
-- sample run evaluates the same elaborated trees.  The caller refuses on the
-- diagnostics `eaElab` carries before consulting anything else.
--
-- What the entry's verdicts read of a drive, taken straight off it:
-- `tiSchemes` holds the entry module's own schemes FIRST, then the prelude's:
-- `--fn <name>` is arbitrary CLI input looked up directly by bare name
-- (`lookupAssoc` is a first-match scan), so an entry redefinition of a prelude
-- name must win, and a prelude name (`--fn println`) must be present rather
-- than read as effect-free. `tiAutoPrintCall` retains only the diagnostic
-- provenance for a value main's printing wrapper. Admission reads the frozen
-- manifests in `tiOutputs`. The binding rule reads the
-- program the drive read: `tiCore` and `tiModules` are its desugared prelude and
-- module graph (the entry last), and `tiRuntime` is `stdlib/runtime.mdk`, whose
-- externs are the built-ins.  `tiOutputs` is the drive's own outputs, which
-- the effect domains and the grants flag are read from.
--
-- A verdict, a manifest and a policy speak of a label as the project names its
-- module (`driver.loader.moduleNameOf`), and a drive keys a module by its
-- file's identity, so the manifests and the domains of `tiOutputs` are named
-- here, once (`namedOutputs`).  `tiEffectModules` is the names of the modules
-- that declare a label, by key.
public export data TargetInputs = TargetInputs {
  tiSchemes : List (String, Scheme),
  tiEntryDecls : List Decl,
  tiAutoPrintCall : Option Scheme,
  tiCore : List Decl,
  tiModules : List (String, List Decl),
  tiRuntime : List Decl,
  tiOutputs : DriveOutputs,
  tiEffectModules : OrdMap String,
  tiStdlibOwned : List String,
  tiModuleSchemes : List (String, List (String, Scheme)),
}

-- The name of each module of [modules] that declares a label, by its key.
export
effectModules : List (String, List Decl) -> OrdMap String
effectModules modules =
  omFromPairs
    (map
      ((mid, _) => (mid, moduleNameOf mid))
      (filter ((_, decls) => isNonEmptyL (declaredEffects decls)) modules))
    omEmpty

-- The labels [decls] declare.
export
declaredEffects : List Decl -> List String
declaredEffects = flatMap (d => match bareDecl d
  DEffect _ name _ _ _ _ => [name]
  _ => [])

-- [outputs] with each label of a module in [names] named by the module's name.
export
namedOutputs : OrdMap String ->
  List (String, List Decl) ->
  DriveOutputs ->
  DriveOutputs
namedOutputs names modules outputs =
  let namedAtom a = { a | origin = namedOrigin names a.origin }
  let namedDomains =
    flatMap
      ((mid, decls) =>
        filterMap
          (label =>
            map
              (domain => (
                labelKey
                  (EffLabel label (namedOrigin names (OriginModule mid))),
                domain,
              ))
              (lookupAssoc
                (labelKey (EffLabel label (OriginModule mid)))
                outputs.doEffectDomains))
          (declaredEffects decls))
      (filter ((mid, _) => omLookup mid names /= Some mid) modules)
  { outputs |
    doManifests =
      map (m => { m | atoms = map namedAtom m.atoms }) outputs.doManifests,
    doEffectDomains = namedDomains ++ outputs.doEffectDomains,
  }

namedOrigin : OrdMap String -> TyConOrigin -> TyConOrigin
namedOrigin names (OriginModule mid) =
  OriginModule (optionOr mid (omLookup mid names))
namedOrigin _ origin = origin

namedLabel : OrdMap String -> Atom -> Atom
namedLabel names (Atom (EffLabel label origin) authority) =
  Atom (EffLabel label (namedOrigin names origin)) authority

-- The route from the entry module's [start] to what performs [wanted]
-- (`viaChain`), each step as (module, name).  A step into a module of the
-- standard library ends it: what a library function calls is not the program's.
export
effectRoute : TargetInputs ->
  String ->
  List (Atom -> Bool) ->
  List (String, String)
effectRoute analysis start wanted =
  let entry = option "" fst (last analysis.tiModules)
  let (_, units) =
    scopeUnitNames
      (Some (runtimeUnit, analysis.tiRuntime))
      analysis.tiCore
      analysis.tiModules
  let (builtins, modules) = partition (u => u.unitId == runtimeUnit) units
  let primitives =
    flatMap (primitiveAtoms analysis.tiOutputs.doEffectDomains) builtins
  let steps = flatMap unitSteps modules
  let named = omFromPairs (map ((step, key) => (key, step)) steps) omEmpty
  let keyOf =
    omFromPairs (map ((step, key) => (stepText step, key)) steps) omEmpty
  let own = filter (u => not (contains u.unitId analysis.tiStdlibOwned)) modules
  let graph =
    buildCallGraph
      (omFromNames (map fst primitives ++ map snd steps) omEmpty)
      (flatMap (u => map u.scopeDecl u.unitDecls) own)
  let table =
    fnEffectsTable
      (flatMap
        ((mid, schemes) =>
          filterMap
            ((name, scheme) =>
              map
                (key => (key, scheme))
                (omLookup (stepText (mid, name)) keyOf))
            schemes)
        analysis.tiModuleSchemes)
  let performs = omFromPairs primitives table
  match omLookup (stepText (entry, start)) keyOf
    None => [(entry, start)]
    Some key =>
      filterMap
        (k => omLookup k named)
        (viaChain
          (omFromNames (map fst primitives) omEmpty)
          graph
          performs
          key
          (map (namedLabel analysis.tiEffectModules >> _) wanted))

-- The built-ins of the runtime's [unit], each under the name `scopeUnitNames`
-- gives it, with what its declared type performs: every label over its whole
-- domain, since what a call passes is not read here.
primitiveAtoms : List (String, Param) -> ScopedUnit -> List (String, List Atom)
primitiveAtoms domains unit =
  map
    ((name, labels) => (name, map (atomOfLabel domains) labels))
    (externLabels (map unit.scopeDecl unit.unitDecls))

-- Each top-level name of a unit with the one `scopeUnitNames` gives it.
unitSteps : ScopedUnit -> List ((String, String), String)
unitSteps u =
  flatMap
    (d =>
      zipL (map (n => (u.unitId, n)) (topNames d)) (topNames (u.scopeDecl d)))
    u.unitDecls

stepText : (String, String) -> String
stepText (mid, name) = "\{mid}\t\{name}"

-- A C library the native link of a program carries: its name, the directory
-- it is looked for in first (`""` for none), and the manifest line that asked
-- for it, as the package graph spells that manifest.
public export data LinkedLibrary = LinkedLibrary {
  llName : String,
  llDir : String,
  llManifest : String,
  llLine : Int,
}

-- [eaLinked] are the C libraries the native link of the program's packages
-- carries, none for a caller that judges a program nothing is linked into.
public export data EntryAnalysis = EntryAnalysis {
  eaElab : ElabResult,
  eaStdlibDecls : List (String, List Decl),
  eaTarget : TargetInputs,
  eaLinked : List LinkedLibrary,
}

-- [inputs] is the drive's configuration, which the caller decided.  [valueMain]
-- is the drive's value-main candidate: a caller that reports the analysis'
-- diagnostics passes `valueMainCandidate`, so they carry a value `main`'s
-- auto-print obligation.  [executes] names the `async` driver of a caller that
-- runs or emits the elaborated program (`elaborateModulesWithReport`).  [resolved]
-- is the program the drive reads: the prelude it was resolved against and its
-- modules.
export
analyzeProgram : DriveInputs ->
  Bool ->
  Option String ->
  ResolvedProgram ->
  EntryAnalysis
analyzeProgram inputs valueMain executes resolved =
  match analyzeProgramReport inputs valueMain executes resolved
    (analysis, _, _) => analysis

-- `analyzeProgram` handing back its drive's whole report and outputs beside the
-- analysis.
export
analyzeProgramReport : DriveInputs ->
  Bool ->
  Option String ->
  ResolvedProgram ->
  (EntryAnalysis, TcReport, DriveOutputs)
analyzeProgramReport inputs valueMain executes resolved =
  analyzeKeyedReport None inputs valueMain executes resolved

-- `analyzeProgramReport` with the read-only module keys in [keyed] (`elaborateModulesKeyed`), or unkeyed.  The chain key
-- is empty: only a recording drive reads one, and `run` records nothing.
export
analyzeKeyedReport : Option StepKeys ->
  DriveInputs ->
  Bool ->
  Option String ->
  ResolvedProgram ->
  (EntryAnalysis, TcReport, DriveOutputs)
analyzeKeyedReport keyed inputs valueMain executes resolved =
  let rtD = resolvedRuntime resolved
  let coreD = resolvedCore resolved
  let modsD = resolvedModules resolved
  let ((elaborated, report, outputs), rows) = match keyed
    Some keys =>
      elaborateModulesKeyed inputs valueMain executes "" keys resolved
    None => (elaborateModulesWithReport inputs valueMain executes resolved, [])
  let (preludePub, ownPub, _, _) = entrySplit report
  let preludeSchemes = pubSchemes preludePub
  let named = effectModules modsD
  let autoPrintCall =
    if shouldAutoPrintMain outputs.doEntryOutcome coreD modsD then
      lookupAssoc "println" preludeSchemes
    else
      None
  (
    EntryAnalysis {
      eaElab = elaborated,
      eaStdlibDecls =
        if isEmpty outputs.doServed then
          []
        else
          flatMap
            (row =>
              if omHasKey row.demId inputs.diStdlibOwned then
                [(row.demId, row.demDecls)]
              else
                [])
            rows,
      eaTarget = TargetInputs {
        tiSchemes = pubSchemes ownPub ++ preludeSchemes,
        tiEntryDecls = entryModuleDecls modsD,
        tiAutoPrintCall = autoPrintCall,
        tiCore = coreD,
        tiModules = modsD,
        tiRuntime = rtD,
        tiOutputs = namedOutputs named modsD outputs,
        tiEffectModules = named,
        tiStdlibOwned = omKeys inputs.diStdlibOwned,
        tiModuleSchemes = moduleSchemes report,
      },
      eaLinked = [],
    },
    report,
    outputs,
  )

-- The entry module's decls: the last of the loader's dependency-first list.
entryModuleDecls : List (String, List Decl) -> List Decl
entryModuleDecls [] = []
entryModuleDecls [(_, decls)] = decls
entryModuleDecls (_ :: rest) = entryModuleDecls rest

-- ── driver ──────────────────────────────────────────────────────────────────
-- The outcome of a policy check.  Accept carries the verdict header and the
-- sample.  Reject carries the full report; the run never happens.
public export data PolicyOutcome =
  | PolicyAccept String Sample
  | PolicyReject String

-- The run of an accepted entry on the sample request: the report's line when
-- there is none, or the run.  The verdict is the static analysis' alone, and a
-- run-time error ends the process that meets it, so the run belongs in a
-- process whose status the verdict does not take (`sampleReport`).  An entry with
-- no sample is as accepted as one with it.
-- lint-disable-next-line rule-clone-type
public export data Sample = NoSample String | Sample (Unit -> String)

-- The variable that asks a process for the sample run alone, and the target it
-- asks it of.
export
sampleRunEnv : String
sampleRunEnv = "MEDAKA_POLICY_SAMPLE"

-- The variable that hands the sample run the text of the policy file its
-- parent judged.
export
samplePolicyEnv : String
samplePolicyEnv = "MEDAKA_POLICY_SAMPLE_TEXT"

-- The report's text for a sample run of [fnName] in [target] that ended as
-- [ended]: what the run printed, or one line that says which run failed and why.
export
sampleReport : String -> String -> Result String (Int, String, String) -> String
sampleReport _ _ (Ok (0, out, _)) = out
sampleReport target fnName ended =
  let why = match ended
    Err e => "\{target}: \{e}"
    Ok (code, _, err) =>
      optionOr
        "\{target}: it ended with status \{intToString code}"
        (find (hasText "runtime error [") (lines err))
  "   the sample run of '\{fnName}' on \{escStr sampleRequest} failed: \{why}\n"

-- The verdict for `fnName` under the policy asked for, over an analysis the
-- caller already found free of diagnostics.  The caller prints the report and
-- sets the exit code (0 accept / 1 reject).
export
runCheckPolicy : EntryAnalysis -> PolicyAsked -> String -> PolicyOutcome
runCheckPolicy analysis asked fnName = match askedPolicy asked
  Err m => PolicyReject "rejected. \{m}\n"
  Ok policy => policyVerdict policy analysis fnName

-- The declared domain of the label [key] names among [atoms]: the shape a
-- report prints the key's grant in.
labelDomain : List (String, Param) -> List FrozenAtom -> String -> Option Param
labelDomain domains atoms key =
  map
    (atom => dtopIn domains (EffLabel atom.label atom.origin))
    (find (atom => atom.label == key || qualifiedLabel atom == key) atoms)

-- Why an admitted program is refused all the same: a key names a module and a label
-- that module does not declare, while an effect of that name in [performed] is
-- granted by the bare label.  The key states a grant for some module's label,
-- so the bare one may be wider than the policy means for this one.  A label of
-- the language is no module's, and only its bare key grants it.
export
unplacedKey : RunPolicy -> TargetInputs -> List FrozenAtom -> Option String
unplacedKey policy analysis performed =
  let placed (mid, label) =
    anyList
      ((key, decls) =>
        omLookup key analysis.tiEffectModules == Some mid
          && contains label (declaredEffects decls))
      analysis.tiModules
  let covered label =
    find (a => a.label == label && policyKey policy a == Some label) performed
  let misread (key, home) =
    if placed home then None else map (a => (key, a)) (covered (snd home))
  match filterMap misread (qualifiedKeys policy)
    [] => None
    (key, atom) :: _ if isBuiltinAtom atom =>
      Some
        "the policy `\{policy.file}` has the key `\"\{key}\"`, and no module of this program declares that label; `\{atom.label}` is the language's own, which only the key `\{atom.label}` grants, so write there what the run may do and take `\"\{key}\"` out"
    (key, atom) :: _ =>
      Some
        "the policy `\{policy.file}` has the key `\"\{key}\"`, and no module of this program declares that label, so it does not say what `\"\{qualifiedLabel atom}\"` is granted; write that key, or take the other out"

export
isBuiltinAtom : FrozenAtom -> Bool
isBuiltinAtom a = match a.origin
  OriginModule _ => False
  _ => True

-- A refused label the file names under `[package.capabilities]` and grants
-- nowhere: the output of `medaka manifest` handed over as a policy.
export
declaredText : RunPolicy -> List FrozenAtom -> String
declaredText policy refused =
  let ungranted a =
    policyKey policy a == None
      && (contains a.label policy.declared
        || contains (qualifiedLabel a) policy.declared)
  match dedup (map (a => a.label) (filter ungranted refused))
    [] => ""
    named =>
      "; `[package.capabilities]` names \{joinWith ", " named}, and that table states what a program needs: a policy grants under `[agent.capabilities]`"

-- The comparison is that of `run --policy` (`policyRefusal`,
-- tools/target_check.mdk): each label of the row is judged against the grant
-- of the key that names it.
policyVerdict : RunPolicy -> EntryAnalysis -> String -> PolicyOutcome
policyVerdict policy analysis fnName =
  let schemes = analysis.eaTarget.tiSchemes
  match (lookupAssoc fnName schemes, hostManifest analysis fnName)
    (Some fnScheme, Ok manifest) =>
      let fnEffects = manifest.atoms
      let outputs = analysis.eaTarget.tiOutputs
      let domains = outputs.doEffectDomains
      let granted = decidingEntries domains policy
      let hosts =
        stringConcat
          (map (goal => "   \{answeredWhy goal}\n") manifest.answered)
      match (
        manifestAllowedBy domains manifest granted,
        unplacedKey policy analysis.eaTarget fnEffects,
      )
        (PolicyAdmitted, Some misplaced) =>
          PolicyReject "rejected. \{misplaced}\n"
        (PolicyAdmitted, None) =>
          let effStr =
            if listIsEmpty fnEffects then
              "pure"
            else
              frozenRowText fnEffects fnEffects
          let header = "accepted. \{fnName} requires only \{effStr}\n\{hosts}"
          -- The sample is a String; only an entry taking and returning one is
          -- run.
          let sample =
            if not (takesAndReturnsString fnScheme) then
              noSampleRun "'\{fnName}' is not a String -> String entry"
            else match unprovidedExterns fnName analysis.eaTarget
              [] => Sample (_ =>
                runPlugin
                  fnName
                  (bindingGrantArity outputs fnName fnScheme)
                  analysis.eaElab)
              names =>
                noSampleRun
                  "'\{fnName}' reaches \{joinWith ", " (map (n => "`\{n}`") names)}, which the sample run does not provide"
          PolicyAccept header sample
        (PolicyRefused _ lines, _) =>
          let admits a = match permitAmong domains a (granted a)
            Permitted => True
            _ => False
          let refused = filter (a => not (admits a)) fnEffects
          let unknown =
            map (goal => "what answers `\{goal}`") manifest.unanswered
          let needs =
            joinWith
              " and "
              ((if isEmpty fnEffects && isNonEmptyL unknown then
                  []
                else
                  [frozenRowText fnEffects fnEffects])
                ++ unknown)
          let chain =
            effectRoute
              analysis.eaTarget
              fnName
              (map (refusedLike domains granted) refused)
          let header =
            "rejected. \{fnName} requires \{needs}. Not permitted by policy {\{joinWith ", " (grantLabels (labelDomain domains fnEffects) policy)}}\{declaredText policy refused}\n"
          let via =
            if isEmpty refused then
              ""
            else
              "   reached via: " ++ joinWith " → " (map snd chain) ++ "\n"
          -- A library is named when its own element is what the policy
          -- does not admit, whatever else of `FFI` is refused.
          let unadmitted a lib =
            not (admits { a | authority = FrozenConst (libraryElement lib) })
          let linked =
            stringConcat
              (map
                (remark => "   \{remark}\n")
                (flatMap
                  (a =>
                    if a.label == "FFI" && isHostOrigin a.origin then
                      linkedRemarks
                        (filterList (unadmitted a) analysis.eaLinked)
                    else
                      [])
                  refused))
          PolicyReject (header ++ via ++ linked ++ stringConcat lines ++ hosts)

    (_, Err message) => PolicyReject ("rejected. " ++ message ++ "\n")
    (None, _) => PolicyReject "rejected. no '\{fnName}' entry found\n"

takesAndReturnsString : Scheme -> Bool
takesAndReturnsString (Forall _ _ _ _ _ mono) = match normalize mono
  TFun arg _ res => isStringCon (normalize arg) && isStringCon (normalize res)
  _ => False

isStringCon : Mono -> Bool
isStringCon (TCon "String" _) = True
-- A named argument's type is `String @κ`; the qualifier erases before runtime.
isStringCon (TQual t _) = isStringCon (normalize t)
isStringCon (TVar _ | TCon _ _ | TRigid _ | TApp _ _ | TFun _ _ _ | TEff _ | TAuth _) =
  False

listIsEmpty : List a -> Bool
listIsEmpty [] = True
listIsEmpty _ = False

-- ── capability manifest emission ────────────────────────────────────────────
-- Emit a module's verified capability manifest as a TOML artifact.
-- M(module) = verified-row of the entry point — §7 of EFFECTS-SEMANTICS.md.
--
-- Every effect label is a host capability, so the whole verified row goes in the
-- manifest.
--
-- TOML value rendering:
--   PPrefix (Some s) → key = "s"   (concrete prefix/param as a string value)
--   PUnit / PPrefix None → key = true  (bare ⊤ grant — host decides scope)
--
-- Output order: labels sorted ascending (stable/gateable).
-- Labels already arrive sorted from the canonical atom join.
--
-- M(module) is not embedded in a compiled .wasm binary: backend/wasm_emit.mdk
-- writes no custom section for it.

paramToml : Param -> String
paramToml p = match canonParam p
  PPrefix (Some s) => tomlQuoted s
  PPath (Some s) => tomlQuoted (pathSpelling s)
  PProgram (Some s) => tomlQuoted (programSpelling s)
  PSet (Some xs) => "[\{joinWith ", " (map tomlQuoted xs)}]"
  PProduct ax if not (isSubTop (PProduct ax)) => "{ \{productTomlInline ax} }"  -- WS-4 inline table
  _ => "true"

-- WS-4: render a product's axes as a TOML inline-table body: a Prefix axis →
-- `Host = "…"`, a Set axis → `Method = ["GET", "POST"]`, each under the name
-- the label declares it by, which is the key a policy reads.  Comma-joined.
productTomlInline : List (String, Param) -> String
productTomlInline ax =
  joinWith ", " (map axisToToml (filterList (a => not (isSubTop (snd a))) ax))

axisToToml : (String, Param) -> String
axisToToml (name, PPrefix (Some s)) = "\{name} = \{tomlQuoted s}"
axisToToml (name, PSet (Some xs)) =
  "\{name} = [\{joinWith ", " (map tomlQuoted xs)}]"
axisToToml (name, _) = name ++ " = true"

quoteTok : String -> String
quoteTok s = escStr s

-- The TOML key an atom is written under: its bare spelling, unless another
-- atom of the row spells the same label from a different declaring origin
-- (identity is `(origin, name)`), in which case every atom of that spelling
-- is keyed by its origin, `"mod.Name"` (a builtin keeps the bare name).  A row
-- with no such collision is byte-identical to the bare-keyed manifest; the
-- policy side accepts both spellings (the policy's permitted-atom check).
export
manifestKey : List Atom -> Atom -> String
manifestKey atoms a =
  if labelCollides atoms (atomLabel a) then qualifiedKey a else atomLabel a

labelCollides : List Atom -> String -> Bool
labelCollides atoms name =
  listLen
      (sortUniqS (map atomKey (filterList (b => atomLabel b == name) atoms)))
    > 1

qualifiedKey : Atom -> String
qualifiedKey a = EP.qualifiedKey a

export
unresolvedWhy : Atom -> String
unresolvedWhy a = EP.unresolvedWhy a

joinTomlLines : List String -> String
joinTomlLines [] = ""
joinTomlLines (x :: xs) = "\{x}\n\{joinTomlLines xs}"

-- The manifest for `fnName`, read from the same analysis `check-policy`
-- decides its verdict from (`analyzeProgram`), over an analysis the caller
-- already found free of diagnostics.  A name absent from the scheme list is
-- refused; a name whose scheme carries no effect row (a pure/value binding)
-- still emits the bare `[package.capabilities]` header.
export
runManifest : EntryAnalysis -> String -> Result String String
runManifest analysis fnName =
  map frozenManifestToml (hostManifest analysis fnName)

-- The manifest of what the functions [names] perform between them, each read
-- as `runManifest` reads one: the tests of a file, written as functions
-- (`tools/test_manifest.mdk`).  No function is an empty manifest.
export
runTestsManifest : EntryAnalysis -> List String -> Result String String
runTestsManifest _ [] = Ok "[package.capabilities]\n"
runTestsManifest analysis (first :: rest) = do
  held <- hostManifest analysis first
  others <- traverse (hostManifest analysis) rest
  Ok
    (frozenManifestToml { held |
      atoms = fold (atoms m => fold joinAtom atoms m.atoms) held.atoms others,
      unanswered = dedup (flatMap (m => m.unanswered) (held :: others)),
      answered = dedup (flatMap (m => m.answered) (held :: others)),
    })

-- [atoms], in the order a manifest lists its labels, holding [atom] too: joined
-- into the atom of its label, or in its place.
joinAtom : List FrozenAtom -> FrozenAtom -> List FrozenAtom
joinAtom [] atom = [atom]
joinAtom (a :: rest) atom
  | a.label == atom.label && qualifiedLabel a == qualifiedLabel atom =
    { a | authority = joinedAuthority a.authority atom.authority } :: rest
  | atom.label < a.label = atom :: a :: rest
  | otherwise = a :: joinAtom rest atom

-- Two authorities of one label as one: the elements of both in the form a
-- join of constants has in a row (`dantichain`), so the manifest reads as that
-- of one function that performs both.  With a variable in either the label is
-- written whole (`frozenAtomGrant`), so the two are kept as they are.
joinedAuthority : FrozenAuthority -> FrozenAuthority -> FrozenAuthority
joinedAuthority a b = match (frozenConsts a, frozenConsts b)
  (Some ps, Some qs) => match dantichain (ps ++ qs)
    [p] => FrozenConst p
    all => FrozenJoin (map FrozenConst all)
  _ => FrozenJoin [a, b]

-- The manifest of the entry [name].  A program's `main` is executed, not
-- called by a host: when the drive published its executed manifest, which is
-- the host one joined with what printing a value `main` performs, that is the
-- one read.
hostManifest : EntryAnalysis -> String -> Result String CapabilityManifest
hostManifest analysis name =
  let outputs = analysis.eaTarget.tiOutputs
  let named = filter (r => r.entry.binding == name) outputs.doManifestRequests
  let executed = filter (r => isExecuted r.protocol) named
  let selected =
    if name == "main" && not (isEmpty executed) then
      executed
    else
      filter (r => not (isExecuted r.protocol)) named
  match selected
    [request] =>
      match (lookupManifest
        request
        outputs.doManifestRequests
        outputs.doManifests)
        Published manifest =>
          Ok
            (withLinked
              (dtopIn outputs.doEffectDomains (EffLabel "FFI" OriginBuiltin))
              analysis.eaLinked
              manifest)
        _ => Err "missing checked manifest for '\{name}'"
    [] => Err "no '\{name}' entry requested"
    _ => Err "ambiguous checked manifest for '\{name}'"

-- [manifest] with `FFI "c/<name>"` for each library of [linked], [top]
-- being the label's whole domain.  A library the link carries is foreign code
-- that runs in the program, at load before `main`, whether or not a row of
-- the program names it: the manifest states it and a policy grants it like
-- any other `FFI` element.
withLinked : Param ->
  List LinkedLibrary ->
  CapabilityManifest ->
  CapabilityManifest
withLinked _ [] manifest = manifest
withLinked top linked manifest =
  let elements = map libraryElement linked
  let hostFfi a = a.label == "FFI" && isHostOrigin a.origin
  let atoms =
    if anyList hostFfi manifest.atoms then
      map
        (a =>
          if hostFfi a then
            { a | authority = linkedInto a.authority elements }
          else
            a)
        manifest.atoms
    else
      insertByLabel
        FrozenAtom {
          label = "FFI",
          origin = OriginBuiltin,
          domainTop = top,
          authority = FrozenJoin (map FrozenConst elements),
        }
        manifest.atoms
  { manifest | atoms = atoms }

-- For each library of [linked], where the `FFI` element that stands for it
-- comes from: no row of the program need name it.
export
linkedRemarks : List LinkedLibrary -> List String
linkedRemarks linked =
  map
    (lib =>
      let found =
        if lib.llDir == "" then "" else ", looked for in `\{lib.llDir}` first"
      "`FFI\{drender (libraryElement lib)}` is the C library `\{lib.llName}`\{found}, which \{lib.llManifest}:\{intToString lib.llLine} has the program linked with; a linked library can run code when the program is loaded, before `main` and before the kernel holds a built binary to anything")
    linked

-- The `FFI` element that stands for the linked library [lib].
libraryElement : LinkedLibrary -> Param
libraryElement lib = PPrefix (Some "c/\{lib.llName}")

isHostOrigin : TyConOrigin -> Bool
isHostOrigin OriginBuiltin = True
isHostOrigin _ = False

-- [atom] before the first atom of [atoms] whose label sorts after its own,
-- the order a manifest lists its labels in.
insertByLabel : FrozenAtom -> List FrozenAtom -> List FrozenAtom
insertByLabel atom [] = [atom]
insertByLabel atom (a :: rest) =
  if atom.label < a.label then
    atom :: a :: rest
  else
    a :: insertByLabel atom rest

-- [held] joined with each of [elements] it does not hold already.  An
-- authority with a variable is written as the whole label and holds them all.
linkedInto : FrozenAuthority -> List Param -> FrozenAuthority
linkedInto held elements = match frozenConsts held
  None => held
  Some ps => match filterList (e => not (anyList (dsub e) ps)) elements
    [] => held
    more => FrozenJoin (map FrozenConst (ps ++ more))

isExecuted : InvocationProtocol -> Bool
isExecuted ExecutedMain = True
isExecuted HostInvocation = False

frozenManifestToml : CapabilityManifest -> String
frozenManifestToml manifest =
  let labels = fold indexFrozenLabel Map.empty manifest.atoms
  let grants =
    joinTomlLines
      (map
        (frozenAtomToml (frozenKey labels (keyedByModule manifest)))
        manifest.atoms)
  let remarks =
    stringConcat
      (map unansweredRemark manifest.unanswered
        ++ map (goal => "# open: \{answeredWhy goal}\n") manifest.answered)
  "[package.capabilities]\n\{grants}\{remarks}"

-- A manifest's remark that no line of it covers what an answer to [goal] would perform.
unansweredRemark : String -> String
unansweredRemark goal = "# unresolved: \{unansweredWhy goal}\n"

-- The key a manifest writes an atom under: its label, with its module in front
-- when two atoms of the manifest share the label or [apart] says the atom is
-- keyed by itself.
frozenKey : Map String (String, Bool) ->
  (FrozenAtom -> Bool) ->
  FrozenAtom ->
  String
frozenKey labels apart a =
  let shared = snd (optionOr ("", False) (FV.get a.label labels))
  let key = if shared || apart a then qualifiedLabel a else a.label
  if key == a.label then key else tomlQuoted key

-- The atoms of [manifest] that are keyed by their module whatever else it
-- holds.  The manifest of an executed `main` is what a policy for the run is
-- written from, and there a bare key is the host's grant; a host that calls an
-- entry gives the entry's labels their meaning, and reads them bare.
keyedByModule : CapabilityManifest -> FrozenAtom -> Bool
keyedByModule manifest a =
  isExecuted manifest.request.protocol && borrowsHostName a

-- Whether [a] is a label a program declares under the name of one the host
-- grants.  Its bare key would read as the host's grant, which a policy copied
-- from the manifest would then hand to the kernel.
borrowsHostName : FrozenAtom -> Bool
borrowsHostName a = match a.origin
  OriginModule _ => isGatedLabel a.label
  _ => False

-- The line of a policy that grants an effect, as the manifest writes it, with
-- the key it stands under.
public export data GrantLine = GrantLine {
  granted : FrozenAtom,
  key : String,
  line : String,
}

-- For each of [wanted], atoms of the manifest [atoms], the line that grants it.
-- [apart] holds of an atom whose label the policy keys by its module already:
-- a bare line would not reach it.
export
capabilityGrants : (FrozenAtom -> Bool) ->
  List FrozenAtom ->
  List FrozenAtom ->
  List GrantLine
capabilityGrants apart atoms wanted =
  let labels = fold indexFrozenLabel Map.empty atoms
  let key = frozenKey labels (a => apart a || borrowsHostName a)
  map
    (a => GrantLine {
      granted = a,
      key = key a,
      line = fst (frozenAtomGrant key a),
    })
    wanted

indexFrozenLabel : Map String (String, Bool) ->
  FrozenAtom ->
  Map String (String, Bool)
indexFrozenLabel labels atom =
  let origin = frozenOrigin atom.origin
  let (first, collision) = optionOr (origin, False) (FV.get atom.label labels)
  FV.insert atom.label (first, collision || first /= origin) labels

frozenOrigin : TyConOrigin -> String
frozenOrigin (OriginModule mid) = "module:" ++ mid
frozenOrigin OriginBuiltin = "builtin"
frozenOrigin OriginUnresolved = "unresolved"

frozenAtomToml : (FrozenAtom -> String) -> FrozenAtom -> String
frozenAtomToml key a = match frozenAtomGrant key a
  (line, []) => line
  (line, vars) => "\{line}  # unresolved: \{frozenVariablesWhy vars}"

-- The line that grants [a], and the authority variables that keep its argument
-- from being written: with any, the line says `true`.
frozenAtomGrant : (FrozenAtom -> String) ->
  FrozenAtom ->
  (String, List FrozenVariable)
frozenAtomGrant key a =
  let label = key a
  match frozenConsts a.authority
    Some ps if anyList pathClimbs ps => (label ++ " = true", [])
    Some [p] => ("\{label} = \{paramToml p}", [])
    Some (ps@(_ :: _ :: _)) =>
      ("\{label} = [\{joinWith ", " (map paramToml ps)}]", [])
    _ => (label ++ " = true", FV.values (frozenVars a.authority Map.empty))

frozenConsts : FrozenAuthority -> Option (List Param)
frozenConsts (FrozenConst p) = Some [p]
frozenConsts (FrozenJoin members) =
  map (flatMap identity) (frozenConstantMembers members)
frozenConsts _ = None

frozenConstantMembers : List FrozenAuthority -> Option (List (List Param))
frozenConstantMembers [] = Some []
frozenConstantMembers (member :: rest) = do
  ps <- frozenConsts member
  more <- frozenConstantMembers rest
  Some (ps :: more)

frozenVarName : FrozenVariable -> String
frozenVarName v = optionOr ("k" ++ intToString v.localId) v.sourceName

frozenVars : FrozenAuthority -> Map Int FrozenVariable -> Map Int FrozenVariable
frozenVars (FrozenVar v) vars = FV.insert v.localId v vars
frozenVars (FrozenJoin members) vars =
  fold (acc a => frozenVars a acc) vars members
frozenVars (FrozenProduct axes) vars =
  fold (acc a => frozenVars (snd a) acc) vars axes
frozenVars (FrozenConst _) vars = vars

frozenVariablesWhy : List FrozenVariable -> String
frozenVariablesWhy vars = match map (v => "`" ++ frozenVarName v ++ "`") vars
  [one] => "authority variable \{one}"
  names => "authority variables \{joinWith ", " names}"

export
frozenAtomText : FrozenAtom -> String
frozenAtomText atom = labelledAtomText atom.label atom

labelledAtomText : String -> FrozenAtom -> String
labelledAtomText label atom = match atom.authority
  FrozenJoin [] => label ++ " {}"
  FrozenJoin members =>
    joinWith ", " (map (a => label ++ frozenAuthorityText a) members)
  authority => label ++ frozenAuthorityText authority

-- The atoms [shown] of the row [row] as a row.  A label that shares its spelling with
-- another of [row] is written as the key a manifest gives it, whether or not the other
-- one is shown.
export
frozenRowText : List FrozenAtom -> List FrozenAtom -> String
frozenRowText row shown =
  let labels = fold indexFrozenLabel Map.empty row
  let text a =
    let isShared = snd (optionOr ("", False) (FV.get a.label labels))
    labelledAtomText (if isShared then qualifiedLabel a else a.label) a
  "<\{joinWith ", " (map text shown)}>"

frozenAuthorityText : FrozenAuthority -> String
frozenAuthorityText (FrozenConst p) = drender p
frozenAuthorityText (FrozenVar v) = " " ++ frozenVarName v
frozenAuthorityText (FrozenJoin []) = " {}"
frozenAuthorityText (FrozenJoin members) =
  " ("
    ++ joinWith " | " (map (a => trimLeft (frozenAuthorityText a)) members)
    ++ ")"
frozenAuthorityText (FrozenProduct axes) =
  " "
    ++ joinWith
      " "
      (map
        (a => "\{fst a}=\{frozenAxisText (snd a)}")
        (filter
          (a => match snd a
            FrozenConst p => not (isSubTop p)
            _ => True)
          axes))

frozenAxisText : FrozenAuthority -> String
frozenAxisText (FrozenConst p) = renderAxisVal p
frozenAxisText (FrozenVar v) = frozenVarName v
frozenAxisText (FrozenJoin []) = "{}"
frozenAxisText (FrozenJoin members) =
  "(" ++ joinWith " | " (map frozenAxisText members) ++ ")"
frozenAxisText authority =
  "(" ++ trimLeft (frozenAuthorityText authority) ++ ")"

-- ── the verbs' help ────────────────────────────────────────────────────────
export
checkPolicyHelpText : String
checkPolicyHelpText = stringConcat [
  "medaka check-policy — Check a plugin's inferred effects against an allow-list\n",
  "\n", "Usage:\n",
  "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name] [--target <profile>]\n",
  "\n",
  "  --allow L1,L2,...  effect labels the plugin is permitted to use, each\n",
  "                     granted whole (default: Cache,Log)\n",
  "  --policy FILE      the policy file the plugin must fit, as `medaka run\n",
  "                     --policy` reads it; a grant with a value goes here\n",
  "  --fn name          the function whose inferred effect row is checked\n",
  "                     (default: transform)\n",
  "  --target <name>    the target profile whose labels a written `IO` stands\n",
  "                     for (default: [target] in medaka.toml, else every\n",
  "                     label)\n", "\n",
  "Prints an accept/reject header; on accept, also runs the plugin on a\n",
  "sample request, unless the plugin reaches a function the sample run does\n",
  "not provide. Exit 0 on accept, 1 on reject. A plugin that fails on the\n",
  "sample is still accepted: one line after the header gives its error.\n"
]

export
manifestHelpText : String
manifestHelpText = stringConcat [
  "medaka manifest — Emit a module's verified capability manifest as TOML\n",
  "\n",
  "Usage:\n",
  "  medaka manifest <file.mdk> [--fn name | --tests] [--target <profile>]\n",
  "\n",
  "  --fn name        the function whose inferred effect row is emitted\n",
  "                   (default: main)\n",
  "  --tests          what the file's own `test` blocks, properties and\n",
  "                   doctest examples perform between them, in place of a\n",
  "                   function: what `medaka test <file.mdk>` runs of the\n",
  "                   file's code.  Nothing is run.  An imported module's\n",
  "                   tests are not the file's\n",
  "  --target <name>  the target profile whose labels a written `IO` stands\n",
  "                   for (default: [target] in medaka.toml, else every label)\n",
  "\n",
  "Prints a [package.capabilities] TOML block: one entry per effect label\n",
  "in the function's inferred effect row (a prefix-param becomes a string\n",
  "value; a Unit/top param becomes `true`).\n",
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "CapabilityManifest" true) (mem "ManifestRequest" true) (mem "ManifestLookup" true) (mem "InvocationProtocol" true) (mem "FrozenAtom" true) (mem "FrozenAuthority" true) (mem "FrozenVariable" false) (mem "lookupManifest" false))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "answeredWhy" false) (mem "manifestAllowedBy" false) (mem "permitAmong" false) (mem "qualifiedLabel" false) (mem "unansweredWhy" false))))
(DUse false (UseAlias ("map") "FV"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("types" "target_profile") ((mem "isGatedLabel" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "renderAxisVal" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "moduleNameOf" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false "hasText") (mem "lines" false) (mem "split" false) (mem "splitOnce" false) (mem "trimAscii" false) (mem "trimLeft" false) (mem "unlines" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "AxisGrants" false) (mem "Grant" true) (mem "RunPolicy" true) (mem "decidingEntries" false) (mem "grantEntries" false) (mem "policyKey" false) (mem "qualifiedKeys" false) (mem "readGrantLines" false) (mem "readPolicy" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "tomlQuoted" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "canonParam" false) (mem "dantichain" false) (mem "drender" false) (mem "dsub" false) (mem "isSubTop" false) (mem "Param" true) (mem "pathClimbs" false) (mem "pathSpelling" false) (mem "programSpelling" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "atomOfLabel" false) (mem "dtopIn" false))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "externLabels" false))))
(DUse false (UseAlias ("types" "effect_policy") "EP"))
(DUse false (UseGroup ("types" "effect_policy") ((mem "PolicyVerdict" true) (mem "Permit" true) (mem "buildCallGraph" false) (mem "fnEffectsTable" false) (mem "refusedLike" false) (mem "topNames" false) (mem "viaChain" false) (mem "allOk" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "atomKey" false) (mem "atomLabel" false) (mem "labelKey" false) (mem "Atom" true) (mem "EffLabel" true))))
(DUse false (UseGroup ("ir" "dce") ((mem "ReachRoots" true) (mem "declaresBuiltins" false) (mem "reachedExternRoutes" false) (mem "runtimeUnit" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "effParamSurface" false) (mem "Decl" true) (mem "Expr" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "shouldAutoPrintMain" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "ScopedUnit" true) (mem "mangleCtorCollisionsPair" false) (mem "scopeUnitNames" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false) (mem "moduleSchemes" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ElabResult" false) (mem "DriveInputs" true) (mem "DriveOutputs" true) (mem "StepKeys" false) (mem "DeclEnvModule" true))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "resolvedRuntime" false) (mem "resolvedCore" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModulesWithReport" false) (mem "elaborateModulesKeyed" false) (mem "entrySplit" false) (mem "pubSchemes" false) (mem "bindingGrantArity" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("types" "runtime_abi") ((mem "runtimeAbi" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "evalModulesRootEnvFacts" false) (mem "buildStampExterns" false) (mem "externBindings" false) (mem "apply" false) (mem "readOutput" false) (mem "resetOutput" false) (mem "ppValue" false))))
(DUse false (UseGroup ("support" "util") ((mem "sortUniqS" false) (mem "joinWith" false) (mem "escStr" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "listLen" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "isNonEmptyL" false) (mem "zipL" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "partition" false) (mem "replicate" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omLookup" false))))
(DData Public "PolicyAsked" () ((variant "AllowLabels" (ConPos (TyCon "String"))) (variant "PolicyFile" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "askedPolicy" (TyFun (TyCon "PolicyAsked") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))
(DFunDef false "askedPolicy" ((PCon "AllowLabels" (PVar "text"))) (EApp (EVar "allowedPolicy") (EVar "text")))
(DFunDef false "askedPolicy" ((PCon "PolicyFile" (PVar "file") (PVar "text"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "the policy ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EApp (EVar "readPolicy") (EVar "file")) (EVar "text"))))
(DTypeSig true "allowedPolicy" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))
(DFunDef false "allowedPolicy" ((PVar "text")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "hasText") (EVar "mark")) (EVar "text")))) (EListLit (ELit (LString "\n")) (ELit (LString "\"")) (ELit (LString "[")) (ELit (LString "{")))) (EApp (EVar "Err") (EVar "valuedText")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "map") (EVar "trimAscii")) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "text"))))) (DoExpr (EIf (EApp (EApp (EVar "all") (EVar "isNamed")) (EVar "entries")) (EApp (EVar "wholeGrants") (EVar "entries")) (EApp (EApp (EVar "andThen") (EApp (EVar "allOk") (EApp (EApp (EVar "map") (EVar "allowedEntry")) (EVar "entries")))) (ELam ((PVar "asked")) (EApp (EVar "Err") (EApp (EVar "valuedLines") (EVar "asked")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "wholeGrants" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))
(DFunDef false "wholeGrants" ((PVar "labels")) (EApp (EVar "readGrantLines") (EApp (EVar "unlines") (EApp (EApp (EVar "map") (ELam ((PVar "label")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "label")))) (ELit (LString " = true"))))) (EApp (EVar "unique") (EVar "labels"))))))
(DTypeSig false "allowedEntry" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "allowedEntry" ((PVar "entry")) (EIf (EApp (EVar "isNamed") (EVar "entry")) (EApp (EVar "Ok") (ETuple (EVar "entry") (EVar "None"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "="))) (EVar "entry")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "` is no label; `--allow` takes label names with commas between them (`Cache,Log`), and `--policy <file>` reads a policy file"))))) (arm (PCon "Some" (PTuple (PVar "rawKey") (PVar "rawValue"))) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "trimAscii") (EVar "rawKey"))) (DoLet false false (PVar "value") (EApp (EVar "trimAscii") (EVar "rawValue"))) (DoLet false false (PVar "plain") (EBinOp "&&" (EBinOp "/=" (EVar "value") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "hasText") (EVar "mark")) (EVar "value")))) (EListLit (ELit (LString "=")) (ELit (LString ";")) (ELit (LString "}")) (ELit (LString "]"))))))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isNamed") (EVar "key")))) (EApp (EVar "not") (EVar "plain"))) (EApp (EVar "Err") (EVar "valuedText")) (EIf (EBinOp "==" (EVar "value") (ELit (LString "true"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "`: `--allow` takes label names, each granted whole, so write `"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` alone; in a policy file `"))) (EApp (EVar "$core.display") (EApp (EVar "keyLine") (EVar "key")))) (ELit (LString " = true` grants the label whole, and `"))) (EApp (EVar "$core.display") (EApp (EVar "keyLine") (EVar "key")))) (ELit (LString " = \"true\"` the element named `true`")))) (EIf (EBinOp "==" (EVar "value") (ELit (LString "false"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "`: `--allow` names the labels that are granted; leave `"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` out to grant none of it")))) (EApp (EVar "Ok") (ETuple (EVar "key") (EApp (EVar "Some") (EVar "value"))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "keyLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyLine" ((PVar "key")) (EIf (EBinOp "||" (EApp (EApp (EVar "hasText") (ELit (LString "."))) (EVar "key")) (EApp (EApp (EVar "hasText") (ELit (LString "'"))) (EVar "key"))) (EApp (EVar "tomlQuoted") (EVar "key")) (EVar "key")))
(DTypeSig false "valuedLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (TyCon "String")))
(DFunDef false "valuedLines" ((PVar "asked")) (EBlock (DoLet false false (PVar "valued") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "key") (PVar "value"))) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ""))))) (EVar "value")))) (EVar "asked"))) (DoLet false true (PVar "line") (ELam ((PVar "key")) (EBlock (DoLet false false (PVar "given") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "k") PWild)) (EBinOp "==" (EVar "k") (EVar "key")))) (EVar "asked"))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EVar "snd")) (EVar "given")) (arm (PVar "values") ((GBool (EBinOp "<" (EApp (EVar "length") (EVar "values")) (EApp (EVar "length") (EVar "given"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "keyLine") (EVar "key")))) (ELit (LString " = true")))) (arm (PList (PVar "value")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "keyLine") (EVar "key")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "value")))) (ELit (LString "")))) (arm (PVar "values") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "keyLine") (EVar "key")))) (ELit (LString " = ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "tomlQuoted")) (EVar "values"))))) (ELit (LString "]"))))))))) (DoLet false false (PVar "lines") (EApp (EApp (EVar "map") (EVar "line")) (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "asked"))))) (DoExpr (EMatch (EApp (EVar "readGrantLines") (EApp (EVar "unlines") (EVar "lines"))) (arm (PCon "Err" (PVar "reason")) () (EVar "reason")) (arm (PCon "Ok" PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`--allow` takes label names, and ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "`"))))) (EVar "valued"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EApp (EVar "length") (EVar "valued")) (ELit (LInt 1))) (ELit (LString "gives one")) (ELit (LString "give them"))))) (ELit (LString " a value. A grant with a value is a line of a policy file: in place of `--allow`, pass `--policy <file>` with a file that holds\n\n    [agent.capabilities]\n"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))))) (EVar "lines"))))) (ELit (LString ""))))))))
(DTypeSig false "valuedText" (TyCon "String"))
(DFunDef false "valuedText" () (ELit (LString "`--allow` takes label names (`Cache,Log`); a grant with a value is a line of a policy file, so write these grants under `[agent.capabilities]` in a file, as `medaka manifest` prints them, and pass it with `--policy <file>`")))
(DTypeSig false "labelChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "labelChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "charIsAlpha") (EVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))
(DTypeSig false "isNamed" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isNamed" ((PVar "text")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "inName") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EBinOp "&&" (EVar "inName") (EApp (EApp (EVar "go") (EVar "True")) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "labelChar") (EVar "c")) (EApp (EApp (EVar "go") (EBinOp "/=" (EVar "c") (ELit (LChar ".")))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "False")) (EApp (EVar "chars") (EVar "text")))))
(DTypeSig true "grantLabels" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "grantLabels" ((PVar "domainOf") (PVar "policy")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "key") (PVar "grant"))) (EApp (EApp (EApp (EVar "grantTexts") (EApp (EApp (EVar "optionOr") (EVar "PUnit")) (EApp (EVar "domainOf") (EVar "key")))) (EVar "key")) (EVar "grant")))) (EFieldAccess (EVar "policy") "grants")))
(DTypeSig false "grantTexts" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyFun (TyCon "Grant") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "grantTexts" ((PVar "domain") (PVar "key") (PVar "grant")) (EBlock (DoLet false false (PVar "shown") (EApp (EVar "shownKey") (EVar "key"))) (DoExpr (EMatch (EVar "grant") (arm (PCon "Whole") () (EListLit (EVar "shown"))) (arm (PCon "Elements" (PList)) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " {}"))))) (arm (PCon "Elements" (PVar "elements")) () (EApp (EVar "policyLabels") (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (ETuple (EVar "shown") (EVar "entry")))) (EApp (EApp (EVar "grantEntries") (EVar "domain")) (EApp (EVar "Elements") (EVar "elements")))))) (arm (PCon "Axes" (PVar "axes")) () (EListLit (EBinOp "++" (EVar "shown") (EApp (EApp (EVar "tableText") (EVar "domain")) (EVar "axes"))))) (arm (PCon "Tables" (PVar "tables")) () (EApp (EApp (EVar "map") (ELam ((PVar "axes")) (EBinOp "++" (EVar "shown") (EApp (EApp (EVar "tableText") (EVar "domain")) (EVar "axes"))))) (EApp (EVar "FV.values") (EVar "tables"))))))))
(DTypeSig false "shownKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shownKey" ((PVar "key")) (EIf (EApp (EVar "isNamed") (EVar "key")) (EVar "key") (EApp (EVar "tomlQuoted") (EVar "key"))))
(DTypeSig false "tableText" (TyFun (TyCon "Param") (TyFun (TyCon "AxisGrants") (TyCon "String"))))
(DFunDef false "tableText" ((PVar "domain") (PVar "axes")) (EBlock (DoLet false false (PVar "schema") (EMatch (EVar "domain") (arm (PCon "PProduct" (PVar "declared")) () (EVar "declared")) (arm PWild () (EListLit)))) (DoLet false true (PVar "shown") (ELam ((PTuple (PVar "axis") (PVar "elements"))) (EMatch (ETuple (EVar "elements") (EApp (EApp (EVar "lookupAssoc") (EVar "axis")) (EVar "schema"))) (arm (PTuple (PCon "None") PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EVar "EPTop"))) (arm (PTuple (PCon "Some" (PList (PVar "one"))) (PCon "Some" (PCon "PSet" PWild))) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPSet") (EListLit (EVar "one"))))) (arm (PTuple (PCon "Some" (PList (PVar "one"))) PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPLit") (EVar "one")))) (arm (PTuple (PCon "Some" (PVar "several")) PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPSet") (EVar "several"))))))) (DoExpr (EApp (EApp (EVar "effParamSurface") (EVar "quoteTok")) (EApp (EVar "EPProduct") (EApp (EApp (EVar "map") (EVar "shown")) (EVar "axes")))))))
(DTypeSig true "policyLabels" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "policyLabels" ((PList)) (EListLit))
(DFunDef false "policyLabels" ((PCons (PTuple (PVar "l") (PVar "p")) (PVar "rest"))) (EBinOp "::" (EBinOp "++" (EVar "l") (EApp (EApp (EVar "effParamSurface") (EVar "quoteTok")) (EVar "p"))) (EApp (EVar "policyLabels") (EVar "rest"))))
(DTypeSig false "stubSource" (TyCon "String"))
(DFunDef false "stubSource" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "cacheGet req = \"\"\n")) (ELit (LString "cacheSet req result = ()\n")) (ELit (LString "logEvent s = putStr (stringConcat [\"   [LOG] \", s, \"\\n\"])\n")) (ELit (LString "getEnv k = None\n")) (ELit (LString "args u = []\n")) (ELit (LString "executablePath u = \"\"\n")) (ELit (LString "currentDir u = Err \"\"\n")) (ELit (LString "environment u = []\n")) (ELit (LString "processIdRaw u = 1\n")) (ELit (LString "hostNameRaw u = \"localhost\"\n")) (ELit (LString "cpuCountRaw u = 1\n")) (ELit (LString "readFile p g = Err \"\"\n")) (ELit (LString "readFileBytes p g = Err \"\"\n")) (ELit (LString "fileExists p g = False\n")) (ELit (LString "canonicalizePath p g = Err \"\"\n")) (ELit (LString "listDir p g = Err \"\"\n")) (ELit (LString "statFile p g = Err \"\"\n")) (ELit (LString "writeFile p c g = Err \"\"\n")) (ELit (LString "writeFileBytes p b g = Err \"\"\n")) (ELit (LString "appendFile p c g = Err \"\"\n")) (ELit (LString "makeDir p g = Err \"\"\n")) (ELit (LString "removeFile p g = Err \"\"\n")) (ELit (LString "rename o n gs gd = Err \"\"\n")) (ELit (LString "removeDir p g = Err \"\"\n")) (ELit (LString "runCommand cmd a g = Err \"\"\n")) (ELit (LString "runCommandBatch cmd j a g = []\n")) (ELit (LString "netResolve h g = Err \"\"\n")) (ELit (LString "netTcpConnect h p g = Err \"\"\n")) (ELit (LString "netTcpListen h p g = Err \"\"\n")) (ELit (LString "netListenPort fd = Err \"\"\n")) (ELit (LString "netTcpAccept fd = Err \"\"\n")) (ELit (LString "netSend fd b = Err \"\"\n")) (ELit (LString "netRecv fd n = Err \"\"\n")) (ELit (LString "netShutdown fd how = Err \"\"\n")) (ELit (LString "netClose fd = Err \"\"\n")) (ELit (LString "netSetTimeout fd ms = Err \"\"\n")))))
(DTypeSig false "sampleRequest" (TyCon "String"))
(DFunDef false "sampleRequest" () (ELit (LString "X-Forwarded-For: 192.168.1.1")))
(DTypeSig false "runPlugin" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ElabResult") (TyCon "String")))))
(DFunDef false "runPlugin" ((PVar "fnName") (PVar "grants") (PVar "elab")) (EBlock (DoLet false false (PVar "stubD") (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "stubSource")))) (DoLet false false (PTuple (PVar "coreE") (PVar "modulesE")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EFieldAccess (EVar "elab") "erCore") (EFieldAccess (EVar "elab") "erModules")))) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "rootEnv") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EVar "facts")) (EApp (EVar "buildStampExterns") (ELit LUnit))) (EBinOp "++" (EVar "coreE") (EVar "stubD"))) (EVar "modulesE"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupValue") (EVar "fnName")) (EVar "rootEnv")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "   (no '")) (EVar "fnName")) (ELit (LString "' binding in output)\n")))) (arm (PCon "Some" (PVar "fnVal")) () (EBlock (DoLet false false (PVar "granted") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "f") PWild) (EApp (EApp (EVar "apply") (EVar "f")) (EApp (EVar "VList") (EListLit))))) (EVar "fnVal")) (EApp (EApp (EVar "replicate") (EVar "grants")) (ELit LUnit)))) (DoLet false false (PVar "result") (EApp (EApp (EVar "apply") (EVar "granted")) (EApp (EVar "VString") (EVar "sampleRequest")))) (DoLet false false (PVar "logged") (EApp (EVar "readOutput") (ELit LUnit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "logged"))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "sampleRequest")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "ppValue") (EVar "result")))) (ELit (LString "\n"))))))))))
(DTypeSig false "unprovidedExterns" (TyFun (TyCon "String") (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unprovidedExterns" ((PVar "fnName") (PVar "target")) (EBlock (DoLet false false (PVar "stubs") (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "stubSource")))) (DoLet false false (PVar "provided") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "externBindings") (ELit LUnit))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "buildStampExterns") (ELit LUnit)))) (EApp (EApp (EVar "filterMap") (EVar "definedName")) (EVar "stubs")))) (EVar "omEmpty"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EVar "reachedExternRoutes") (EVar "StartupRoots")) (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "target") "tiRuntime")))) (EFieldAccess (EVar "target") "tiCore")) (EApp (EApp (EVar "startingAt") (EVar "fnName")) (EFieldAccess (EVar "target") "tiModules")))) (DoLet false true (PVar "stubbed") (ELam ((PTuple (PVar "mid") (PVar "n"))) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "provided")) (EBinOp "||" (EApp (EVar "declaresBuiltins") (EVar "mid")) (EApp (EVar "isNone") (EApp (EVar "runtimeAbi") (EVar "n"))))))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EApp (EVar "not") (EApp (EVar "stubbed") (EVar "key"))))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "routes"))))))))
(DTypeSig false "definedName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "definedName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "definedName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "definedName") (EVar "d")))
(DFunDef false "definedName" (PWild) (EVar "None"))
(DTypeSig false "startingAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "startingAt" ((PLit (LString "main")) (PVar "modules")) (EVar "modules"))
(DFunDef false "startingAt" (PWild (PList)) (EListLit))
(DFunDef false "startingAt" ((PVar "fnName") (PList (PTuple (PVar "mid") (PVar "decls")))) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "EVar") (EVar "fnName"))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (DoExpr (EListLit (ETuple (EVar "mid") (EBinOp "::" (EVar "start") (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EBinOp "/=" (EApp (EVar "definedName") (EVar "d")) (EApp (EVar "Some") (ELit (LString "main")))))) (EVar "decls"))))))))
(DFunDef false "startingAt" ((PVar "fnName") (PCons (PVar "m") (PVar "rest"))) (EBinOp "::" (EVar "m") (EApp (EApp (EVar "startingAt") (EVar "fnName")) (EVar "rest"))))
(DTypeSig false "noSampleRun" (TyFun (TyCon "String") (TyCon "Sample")))
(DFunDef false "noSampleRun" ((PVar "why")) (EApp (EVar "NoSample") (EBinOp "++" (EBinOp "++" (ELit (LString "   no sample run: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\n")))))
(DTypeSig false "lookupValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupValue" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupValue" ((PVar "k") (PCons (PTuple (PVar "n") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "lookupValue") (EVar "k")) (EVar "rest"))))
(DData Public "TargetInputs" () ((variant "TargetInputs" (ConNamed (field "tiSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "tiEntryDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiAutoPrintCall" (TyApp (TyCon "Option") (TyCon "Scheme"))) (field "tiCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "tiRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiOutputs" (TyCon "DriveOutputs")) (field "tiEffectModules" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tiStdlibOwned" (TyApp (TyCon "List") (TyCon "String"))) (field "tiModuleSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))) ())
(DTypeSig true "effectModules" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "effectModules" ((PVar "modules")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EVar "mid") (EApp (EVar "moduleNameOf") (EVar "mid"))))) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "decls"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "declaredEffects") (EVar "decls"))))) (EVar "modules")))) (EVar "omEmpty")))
(DTypeSig true "declaredEffects" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredEffects" () (EApp (EVar "flatMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))))
(DTypeSig true "namedOutputs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "DriveOutputs") (TyCon "DriveOutputs")))))
(DFunDef false "namedOutputs" ((PVar "names") (PVar "modules") (PVar "outputs")) (EBlock (DoLet false true (PVar "namedAtom") (ELam ((PVar "a")) (ERecordUpdate (EVar "a") ((fa "origin" (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EFieldAccess (EVar "a") "origin"))))))) (DoLet false false (PVar "namedDomains") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "label")) (EApp (EApp (EVar "map") (ELam ((PVar "domain")) (ETuple (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EApp (EVar "OriginModule") (EVar "mid"))))) (EVar "domain")))) (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EVar "OriginModule") (EVar "mid"))))) (EFieldAccess (EVar "outputs") "doEffectDomains"))))) (EApp (EVar "declaredEffects") (EVar "decls"))))) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "names")) (EApp (EVar "Some") (EVar "mid"))))) (EVar "modules")))) (DoExpr (ERecordUpdate (EVar "outputs") ((fa "doManifests" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ERecordUpdate (EVar "m") ((fa "atoms" (EApp (EApp (EVar "map") (EVar "namedAtom")) (EFieldAccess (EVar "m") "atoms"))))))) (EFieldAccess (EVar "outputs") "doManifests"))) (fa "doEffectDomains" (EBinOp "++" (EVar "namedDomains") (EFieldAccess (EVar "outputs") "doEffectDomains"))))))))
(DTypeSig false "namedOrigin" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))))
(DFunDef false "namedOrigin" ((PVar "names") (PCon "OriginModule" (PVar "mid"))) (EApp (EVar "OriginModule") (EApp (EApp (EVar "optionOr") (EVar "mid")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "names")))))
(DFunDef false "namedOrigin" (PWild (PVar "origin")) (EVar "origin"))
(DTypeSig false "namedLabel" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Atom") (TyCon "Atom"))))
(DFunDef false "namedLabel" ((PVar "names") (PCon "Atom" (PCon "EffLabel" (PVar "label") (PVar "origin")) (PVar "authority"))) (EApp (EApp (EVar "Atom") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EVar "origin")))) (EVar "authority")))
(DTypeSig true "effectRoute" (TyFun (TyCon "TargetInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "effectRoute" ((PVar "analysis") (PVar "start") (PVar "wanted")) (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "fst")) (EApp (EVar "last") (EFieldAccess (EVar "analysis") "tiModules")))) (DoLet false false (PTuple PWild (PVar "units")) (EApp (EApp (EApp (EVar "scopeUnitNames") (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "analysis") "tiRuntime")))) (EFieldAccess (EVar "analysis") "tiCore")) (EFieldAccess (EVar "analysis") "tiModules"))) (DoLet false false (PTuple (PVar "builtins") (PVar "modules")) (EApp (EApp (EVar "partition") (ELam ((PVar "u")) (EBinOp "==" (EFieldAccess (EVar "u") "unitId") (EVar "runtimeUnit")))) (EVar "units"))) (DoLet false false (PVar "primitives") (EApp (EApp (EVar "flatMap") (EApp (EVar "primitiveAtoms") (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doEffectDomains"))) (EVar "builtins"))) (DoLet false false (PVar "steps") (EApp (EApp (EVar "flatMap") (EVar "unitSteps")) (EVar "modules"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "step") (PVar "key"))) (ETuple (EVar "key") (EVar "step")))) (EVar "steps"))) (EVar "omEmpty"))) (DoLet false false (PVar "keyOf") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "step") (PVar "key"))) (ETuple (EApp (EVar "stepText") (EVar "step")) (EVar "key")))) (EVar "steps"))) (EVar "omEmpty"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "u") "unitId")) (EFieldAccess (EVar "analysis") "tiStdlibOwned"))))) (EVar "modules"))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "buildCallGraph") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "primitives")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "steps")))) (EVar "omEmpty"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EApp (EApp (EVar "map") (EFieldAccess (EVar "u") "scopeDecl")) (EFieldAccess (EVar "u") "unitDecls")))) (EVar "own")))) (DoLet false false (PVar "table") (EApp (EVar "fnEffectsTable") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "schemes"))) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EApp (EApp (EVar "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EVar "scheme")))) (EApp (EApp (EVar "omLookup") (EApp (EVar "stepText") (ETuple (EVar "mid") (EVar "name")))) (EVar "keyOf"))))) (EVar "schemes")))) (EFieldAccess (EVar "analysis") "tiModuleSchemes")))) (DoLet false false (PVar "performs") (EApp (EApp (EVar "omFromPairs") (EVar "primitives")) (EVar "table"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "stepText") (ETuple (EVar "entry") (EVar "start")))) (EVar "keyOf")) (arm (PCon "None") () (EListLit (ETuple (EVar "entry") (EVar "start")))) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "named")))) (EApp (EApp (EApp (EApp (EApp (EVar "viaChain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "primitives"))) (EVar "omEmpty"))) (EVar "graph")) (EVar "performs")) (EVar "key")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp ">>" (EApp (EVar "namedLabel") (EFieldAccess (EVar "analysis") "tiEffectModules")) (EVar "$sec$s")))) (EVar "wanted")))))))))
(DTypeSig false "primitiveAtoms" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "ScopedUnit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "primitiveAtoms" ((PVar "domains") (PVar "unit")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "labels"))) (ETuple (EVar "name") (EApp (EApp (EVar "map") (EApp (EVar "atomOfLabel") (EVar "domains"))) (EVar "labels"))))) (EApp (EVar "externLabels") (EApp (EApp (EVar "map") (EFieldAccess (EVar "unit") "scopeDecl")) (EFieldAccess (EVar "unit") "unitDecls")))))
(DTypeSig false "unitSteps" (TyFun (TyCon "ScopedUnit") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "unitSteps" ((PVar "u")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "zipL") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "u") "unitId") (EVar "n")))) (EApp (EVar "topNames") (EVar "d")))) (EApp (EVar "topNames") (EApp (EFieldAccess (EVar "u") "scopeDecl") (EVar "d")))))) (EFieldAccess (EVar "u") "unitDecls")))
(DTypeSig false "stepText" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "stepText" ((PTuple (PVar "mid") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DData Public "LinkedLibrary" () ((variant "LinkedLibrary" (ConNamed (field "llName" (TyCon "String")) (field "llDir" (TyCon "String")) (field "llManifest" (TyCon "String")) (field "llLine" (TyCon "Int"))))) ())
(DData Public "EntryAnalysis" () ((variant "EntryAnalysis" (ConNamed (field "eaElab" (TyCon "ElabResult")) (field "eaStdlibDecls" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "eaTarget" (TyCon "TargetInputs")) (field "eaLinked" (TyApp (TyCon "List") (TyCon "LinkedLibrary")))))) ())
(DTypeSig true "analyzeProgram" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyCon "EntryAnalysis"))))))
(DFunDef false "analyzeProgram" ((PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EMatch (EApp (EApp (EApp (EApp (EVar "analyzeProgramReport") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")) (arm (PTuple (PVar "analysis") PWild PWild) () (EVar "analysis"))))
(DTypeSig true "analyzeProgramReport" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "EntryAnalysis") (TyCon "TcReport") (TyCon "DriveOutputs")))))))
(DFunDef false "analyzeProgramReport" ((PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EApp (EApp (EApp (EApp (EApp (EVar "analyzeKeyedReport") (EVar "None")) (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")))
(DTypeSig true "analyzeKeyedReport" (TyFun (TyApp (TyCon "Option") (TyCon "StepKeys")) (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "EntryAnalysis") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))
(DFunDef false "analyzeKeyedReport" ((PVar "keyed") (PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EBlock (DoLet false false (PVar "rtD") (EApp (EVar "resolvedRuntime") (EVar "resolved"))) (DoLet false false (PVar "coreD") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "modsD") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PTuple (PTuple (PVar "elaborated") (PVar "report") (PVar "outputs")) (PVar "rows")) (EMatch (EVar "keyed") (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesKeyed") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (ELit (LString ""))) (EVar "keys")) (EVar "resolved"))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")) (EListLit))))) (DoLet false false (PTuple (PVar "preludePub") (PVar "ownPub") PWild PWild) (EApp (EVar "entrySplit") (EVar "report"))) (DoLet false false (PVar "preludeSchemes") (EApp (EVar "pubSchemes") (EVar "preludePub"))) (DoLet false false (PVar "named") (EApp (EVar "effectModules") (EVar "modsD"))) (DoLet false false (PVar "autoPrintCall") (EIf (EApp (EApp (EApp (EVar "shouldAutoPrintMain") (EFieldAccess (EVar "outputs") "doEntryOutcome")) (EVar "coreD")) (EVar "modsD")) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "println"))) (EVar "preludeSchemes")) (EVar "None"))) (DoExpr (ETuple (ERecordCreate "EntryAnalysis" ((fa "eaElab" (EVar "elaborated")) (fa "eaStdlibDecls" (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "outputs") "doServed")) (EListLit) (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "demId")) (EFieldAccess (EVar "inputs") "diStdlibOwned")) (EListLit (ETuple (EFieldAccess (EVar "row") "demId") (EFieldAccess (EVar "row") "demDecls"))) (EListLit)))) (EVar "rows")))) (fa "eaTarget" (ERecordCreate "TargetInputs" ((fa "tiSchemes" (EBinOp "++" (EApp (EVar "pubSchemes") (EVar "ownPub")) (EVar "preludeSchemes"))) (fa "tiEntryDecls" (EApp (EVar "entryModuleDecls") (EVar "modsD"))) (fa "tiAutoPrintCall" (EVar "autoPrintCall")) (fa "tiCore" (EVar "coreD")) (fa "tiModules" (EVar "modsD")) (fa "tiRuntime" (EVar "rtD")) (fa "tiOutputs" (EApp (EApp (EApp (EVar "namedOutputs") (EVar "named")) (EVar "modsD")) (EVar "outputs"))) (fa "tiEffectModules" (EVar "named")) (fa "tiStdlibOwned" (EApp (EVar "omKeys") (EFieldAccess (EVar "inputs") "diStdlibOwned"))) (fa "tiModuleSchemes" (EApp (EVar "moduleSchemes") (EVar "report")))))) (fa "eaLinked" (EListLit)))) (EVar "report") (EVar "outputs")))))
(DTypeSig false "entryModuleDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "entryModuleDecls" ((PList)) (EListLit))
(DFunDef false "entryModuleDecls" ((PList (PTuple PWild (PVar "decls")))) (EVar "decls"))
(DFunDef false "entryModuleDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "entryModuleDecls") (EVar "rest")))
(DData Public "PolicyOutcome" () ((variant "PolicyAccept" (ConPos (TyCon "String") (TyCon "Sample"))) (variant "PolicyReject" (ConPos (TyCon "String")))) ())
(DData Public "Sample" () ((variant "NoSample" (ConPos (TyCon "String"))) (variant "Sample" (ConPos (TyFun (TyCon "Unit") (TyCon "String"))))) ())
(DTypeSig true "sampleRunEnv" (TyCon "String"))
(DFunDef false "sampleRunEnv" () (ELit (LString "MEDAKA_POLICY_SAMPLE")))
(DTypeSig true "samplePolicyEnv" (TyCon "String"))
(DFunDef false "samplePolicyEnv" () (ELit (LString "MEDAKA_POLICY_SAMPLE_TEXT")))
(DTypeSig true "sampleReport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "sampleReport" (PWild PWild (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild))) (EVar "out"))
(DFunDef false "sampleReport" ((PVar "target") (PVar "fnName") (PVar "ended")) (EBlock (DoLet false false (PVar "why") (EMatch (EVar "ended") (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": it ended with status "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString "")))) (EApp (EApp (EVar "find") (EApp (EVar "hasText") (ELit (LString "runtime error [")))) (EApp (EVar "lines") (EVar "err"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "   the sample run of '")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' on "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "sampleRequest")))) (ELit (LString " failed: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\n"))))))
(DTypeSig true "runCheckPolicy" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "PolicyAsked") (TyFun (TyCon "String") (TyCon "PolicyOutcome")))))
(DFunDef false "runCheckPolicy" ((PVar "analysis") (PVar "asked") (PVar "fnName")) (EMatch (EApp (EVar "askedPolicy") (EVar "asked")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))))) (arm (PCon "Ok" (PVar "policy")) () (EApp (EApp (EApp (EVar "policyVerdict") (EVar "policy")) (EVar "analysis")) (EVar "fnName")))))
(DTypeSig false "labelDomain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))))))
(DFunDef false "labelDomain" ((PVar "domains") (PVar "atoms") (PVar "key")) (EApp (EApp (EVar "map") (ELam ((PVar "atom")) (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "atom") "label")) (EFieldAccess (EVar "atom") "origin"))))) (EApp (EApp (EVar "find") (ELam ((PVar "atom")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "atom") "label") (EVar "key")) (EBinOp "==" (EApp (EVar "qualifiedLabel") (EVar "atom")) (EVar "key"))))) (EVar "atoms"))))
(DTypeSig true "unplacedKey" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "unplacedKey" ((PVar "policy") (PVar "analysis") (PVar "performed")) (EBlock (DoLet false true (PVar "placed") (ELam ((PTuple (PVar "mid") (PVar "label"))) (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "key") (PVar "decls"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "analysis") "tiEffectModules")) (EApp (EVar "Some") (EVar "mid"))) (EApp (EApp (EVar "contains") (EVar "label")) (EApp (EVar "declaredEffects") (EVar "decls")))))) (EFieldAccess (EVar "analysis") "tiModules")))) (DoLet false true (PVar "covered") (ELam ((PVar "label")) (EApp (EApp (EVar "find") (ELam ((PVar "a")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "label") (EVar "label")) (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EApp (EVar "Some") (EVar "label")))))) (EVar "performed")))) (DoLet false true (PVar "misread") (ELam ((PTuple (PVar "key") (PVar "home"))) (EIf (EApp (EVar "placed") (EVar "home")) (EVar "None") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EVar "key") (EVar "a")))) (EApp (EVar "covered") (EApp (EVar "snd") (EVar "home"))))))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EVar "misread")) (EApp (EVar "qualifiedKeys") (EVar "policy"))) (arm (PList) () (EVar "None")) (arm (PCons (PTuple (PVar "key") (PVar "atom")) PWild) ((GBool (EApp (EVar "isBuiltinAtom") (EVar "atom")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the policy `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` has the key `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"`, and no module of this program declares that label; `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "atom") "label"))) (ELit (LString "` is the language's own, which only the key `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "atom") "label"))) (ELit (LString "` grants, so write there what the run may do and take `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"` out"))))) (arm (PCons (PTuple (PVar "key") (PVar "atom")) PWild) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the policy `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` has the key `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"`, and no module of this program declares that label, so it does not say what `\""))) (EApp (EVar "$core.display") (EApp (EVar "qualifiedLabel") (EVar "atom")))) (ELit (LString "\"` is granted; write that key, or take the other out")))))))))
(DTypeSig true "isBuiltinAtom" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "isBuiltinAtom" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "origin") (arm (PCon "OriginModule" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig true "declaredText" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyCon "String"))))
(DFunDef false "declaredText" ((PVar "policy") (PVar "refused")) (EBlock (DoLet false true (PVar "ungranted") (ELam ((PVar "a")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EVar "None")) (EBinOp "||" (EApp (EApp (EVar "contains") (EFieldAccess (EVar "a") "label")) (EFieldAccess (EVar "policy") "declared")) (EApp (EApp (EVar "contains") (EApp (EVar "qualifiedLabel") (EVar "a"))) (EFieldAccess (EVar "policy") "declared")))))) (DoExpr (EMatch (EApp (EVar "dedup") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EFieldAccess (EVar "a") "label"))) (EApp (EApp (EVar "filter") (EVar "ungranted")) (EVar "refused")))) (arm (PList) () (ELit (LString ""))) (arm (PVar "named") () (EBinOp "++" (EBinOp "++" (ELit (LString "; `[package.capabilities]` names ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "named")))) (ELit (LString ", and that table states what a program needs: a policy grants under `[agent.capabilities]`"))))))))
(DTypeSig false "policyVerdict" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyCon "PolicyOutcome")))))
(DFunDef false "policyVerdict" ((PVar "policy") (PVar "analysis") (PVar "fnName")) (EBlock (DoLet false false (PVar "schemes") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiSchemes")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "fnName")) (EVar "schemes")) (EApp (EApp (EVar "hostManifest") (EVar "analysis")) (EVar "fnName"))) (arm (PTuple (PCon "Some" (PVar "fnScheme")) (PCon "Ok" (PVar "manifest"))) () (EBlock (DoLet false false (PVar "fnEffects") (EFieldAccess (EVar "manifest") "atoms")) (DoLet false false (PVar "outputs") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiOutputs")) (DoLet false false (PVar "domains") (EFieldAccess (EVar "outputs") "doEffectDomains")) (DoLet false false (PVar "granted") (EApp (EApp (EVar "decidingEntries") (EVar "domains")) (EVar "policy"))) (DoLet false false (PVar "hosts") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "goal")) (EBinOp "++" (EBinOp "++" (ELit (LString "   ")) (EApp (EVar "$core.display") (EApp (EVar "answeredWhy") (EVar "goal")))) (ELit (LString "\n"))))) (EFieldAccess (EVar "manifest") "answered")))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "manifestAllowedBy") (EVar "domains")) (EVar "manifest")) (EVar "granted")) (EApp (EApp (EApp (EVar "unplacedKey") (EVar "policy")) (EFieldAccess (EVar "analysis") "eaTarget")) (EVar "fnEffects"))) (arm (PTuple (PCon "PolicyAdmitted") (PCon "Some" (PVar "misplaced"))) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "misplaced"))) (ELit (LString "\n"))))) (arm (PTuple (PCon "PolicyAdmitted") (PCon "None")) () (EBlock (DoLet false false (PVar "effStr") (EIf (EApp (EVar "listIsEmpty") (EVar "fnEffects")) (ELit (LString "pure")) (EApp (EApp (EVar "frozenRowText") (EVar "fnEffects")) (EVar "fnEffects")))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "accepted. ")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " requires only "))) (EApp (EVar "$core.display") (EVar "effStr"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "hosts"))) (ELit (LString "")))) (DoLet false false (PVar "sample") (EIf (EApp (EVar "not") (EApp (EVar "takesAndReturnsString") (EVar "fnScheme"))) (EApp (EVar "noSampleRun") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' is not a String -> String entry")))) (EMatch (EApp (EApp (EVar "unprovidedExterns") (EVar "fnName")) (EFieldAccess (EVar "analysis") "eaTarget")) (arm (PList) () (EApp (EVar "Sample") (ELam (PWild) (EApp (EApp (EApp (EVar "runPlugin") (EVar "fnName")) (EApp (EApp (EApp (EVar "bindingGrantArity") (EVar "outputs")) (EVar "fnName")) (EVar "fnScheme"))) (EFieldAccess (EVar "analysis") "eaElab"))))) (arm (PVar "names") () (EApp (EVar "noSampleRun") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' reaches "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names"))))) (ELit (LString ", which the sample run does not provide")))))))) (DoExpr (EApp (EApp (EVar "PolicyAccept") (EVar "header")) (EVar "sample"))))) (arm (PTuple (PCon "PolicyRefused" PWild (PVar "lines")) PWild) () (EBlock (DoLet false true (PVar "admits") (ELam ((PVar "a")) (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "a")) (EApp (EVar "granted") (EVar "a"))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "refused") (EApp (EApp (EVar "filter") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "admits") (EVar "a"))))) (EVar "fnEffects"))) (DoLet false false (PVar "unknown") (EApp (EApp (EVar "map") (ELam ((PVar "goal")) (EBinOp "++" (EBinOp "++" (ELit (LString "what answers `")) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`"))))) (EFieldAccess (EVar "manifest") "unanswered"))) (DoLet false false (PVar "needs") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EBinOp "++" (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "fnEffects")) (EApp (EVar "isNonEmptyL") (EVar "unknown"))) (EListLit) (EListLit (EApp (EApp (EVar "frozenRowText") (EVar "fnEffects")) (EVar "fnEffects")))) (EVar "unknown")))) (DoLet false false (PVar "chain") (EApp (EApp (EApp (EVar "effectRoute") (EFieldAccess (EVar "analysis") "eaTarget")) (EVar "fnName")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "refusedLike") (EVar "domains")) (EVar "granted"))) (EVar "refused")))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " requires "))) (EApp (EVar "$core.display") (EVar "needs"))) (ELit (LString ". Not permitted by policy {"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "grantLabels") (EApp (EApp (EVar "labelDomain") (EVar "domains")) (EVar "fnEffects"))) (EVar "policy"))))) (ELit (LString "}"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaredText") (EVar "policy")) (EVar "refused")))) (ELit (LString "\n")))) (DoLet false false (PVar "via") (EIf (EApp (EVar "isEmpty") (EVar "refused")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "   reached via: ")) (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "chain")))) (ELit (LString "\n"))))) (DoLet false true (PVar "unadmitted") (ELam ((PVar "a")) (ELam ((PVar "lib")) (EApp (EVar "not") (EApp (EVar "admits") (ERecordUpdate (EVar "a") ((fa "authority" (EApp (EVar "FrozenConst") (EApp (EVar "libraryElement") (EVar "lib"))))))))))) (DoLet false false (PVar "linked") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "remark")) (EBinOp "++" (EBinOp "++" (ELit (LString "   ")) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "\n"))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "label") (ELit (LString "FFI"))) (EApp (EVar "isHostOrigin") (EFieldAccess (EVar "a") "origin"))) (EApp (EVar "linkedRemarks") (EApp (EApp (EVar "filterList") (EApp (EVar "unadmitted") (EVar "a"))) (EFieldAccess (EVar "analysis") "eaLinked"))) (EListLit)))) (EVar "refused"))))) (DoExpr (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "header") (EVar "via")) (EVar "linked")) (EApp (EVar "stringConcat") (EVar "lines"))) (EVar "hosts")))))))))) (arm (PTuple PWild (PCon "Err" (PVar "message"))) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EVar "message")) (ELit (LString "\n"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. no '")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' entry found\n")))))))))
(DTypeSig false "takesAndReturnsString" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "takesAndReturnsString" ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "mono"))) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TFun" (PVar "arg") PWild (PVar "res")) () (EBinOp "&&" (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "arg"))) (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "res"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isStringCon" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isStringCon" ((PCon "TCon" (PLit (LString "String")) PWild)) (EVar "True"))
(DFunDef false "isStringCon" ((PCon "TQual" (PVar "t") PWild)) (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "t"))))
(DFunDef false "isStringCon" ((POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TApp" PWild PWild) (PCon "TFun" PWild PWild PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild))) (EVar "False"))
(DTypeSig false "listIsEmpty" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "listIsEmpty" ((PList)) (EVar "True"))
(DFunDef false "listIsEmpty" (PWild) (EVar "False"))
(DTypeSig false "paramToml" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "paramToml" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EVar "s"))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EApp (EVar "pathSpelling") (EVar "s")))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EApp (EVar "programSpelling") (EVar "s")))) (arm (PCon "PSet" (PCon "Some" (PVar "xs"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "tomlQuoted")) (EVar "xs"))))) (ELit (LString "]")))) (arm (PCon "PProduct" (PVar "ax")) ((GBool (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "PProduct") (EVar "ax")))))) (EBinOp "++" (EBinOp "++" (ELit (LString "{ ")) (EApp (EVar "$core.display") (EApp (EVar "productTomlInline") (EVar "ax")))) (ELit (LString " }")))) (arm PWild () (ELit (LString "true")))))
(DTypeSig false "productTomlInline" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "String")))
(DFunDef false "productTomlInline" ((PVar "ax")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "axisToToml")) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "snd") (EVar "a")))))) (EVar "ax")))))
(DTypeSig false "axisToToml" (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyCon "String")))
(DFunDef false "axisToToml" ((PTuple (PVar "name") (PCon "PPrefix" (PCon "Some" (PVar "s"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "s")))) (ELit (LString ""))))
(DFunDef false "axisToToml" ((PTuple (PVar "name") (PCon "PSet" (PCon "Some" (PVar "xs"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "tomlQuoted")) (EVar "xs"))))) (ELit (LString "]"))))
(DFunDef false "axisToToml" ((PTuple (PVar "name") PWild)) (EBinOp "++" (EVar "name") (ELit (LString " = true"))))
(DTypeSig false "quoteTok" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quoteTok" ((PVar "s")) (EApp (EVar "escStr") (EVar "s")))
(DTypeSig true "manifestKey" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyCon "String"))))
(DFunDef false "manifestKey" ((PVar "atoms") (PVar "a")) (EIf (EApp (EApp (EVar "labelCollides") (EVar "atoms")) (EApp (EVar "atomLabel") (EVar "a"))) (EApp (EVar "qualifiedKey") (EVar "a")) (EApp (EVar "atomLabel") (EVar "a"))))
(DTypeSig false "labelCollides" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "labelCollides" ((PVar "atoms") (PVar "name")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (EVar "atomKey")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "atomLabel") (EVar "b")) (EVar "name")))) (EVar "atoms"))))) (ELit (LInt 1))))
(DTypeSig false "qualifiedKey" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "qualifiedKey" ((PVar "a")) (EApp (EVar "EP.qualifiedKey") (EVar "a")))
(DTypeSig true "unresolvedWhy" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "unresolvedWhy" ((PVar "a")) (EApp (EVar "EP.unresolvedWhy") (EVar "a")))
(DTypeSig false "joinTomlLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinTomlLines" ((PList)) (ELit (LString "")))
(DFunDef false "joinTomlLines" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "joinTomlLines") (EVar "xs")))) (ELit (LString ""))))
(DTypeSig true "runManifest" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "runManifest" ((PVar "analysis") (PVar "fnName")) (EApp (EApp (EVar "map") (EVar "frozenManifestToml")) (EApp (EApp (EVar "hostManifest") (EVar "analysis")) (EVar "fnName"))))
(DTypeSig true "runTestsManifest" (TyFun (TyCon "EntryAnalysis") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "runTestsManifest" (PWild (PList)) (EApp (EVar "Ok") (ELit (LString "[package.capabilities]\n"))))
(DFunDef false "runTestsManifest" ((PVar "analysis") (PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hostManifest") (EVar "analysis")) (EVar "first"))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EApp (EVar "hostManifest") (EVar "analysis"))) (EVar "rest"))) (ELam ((PVar "others")) (EApp (EVar "Ok") (EApp (EVar "frozenManifestToml") (ERecordUpdate (EVar "held") ((fa "atoms" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "atoms") (PVar "m")) (EApp (EApp (EApp (EVar "fold") (EVar "joinAtom")) (EVar "atoms")) (EFieldAccess (EVar "m") "atoms")))) (EFieldAccess (EVar "held") "atoms")) (EVar "others"))) (fa "unanswered" (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "unanswered"))) (EBinOp "::" (EVar "held") (EVar "others"))))) (fa "answered" (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "answered"))) (EBinOp "::" (EVar "held") (EVar "others"))))))))))))))
(DTypeSig false "joinAtom" (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "FrozenAtom")))))
(DFunDef false "joinAtom" ((PList) (PVar "atom")) (EListLit (EVar "atom")))
(DFunDef false "joinAtom" ((PCons (PVar "a") (PVar "rest")) (PVar "atom")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "label") (EFieldAccess (EVar "atom") "label")) (EBinOp "==" (EApp (EVar "qualifiedLabel") (EVar "a")) (EApp (EVar "qualifiedLabel") (EVar "atom")))) (EBinOp "::" (ERecordUpdate (EVar "a") ((fa "authority" (EApp (EApp (EVar "joinedAuthority") (EFieldAccess (EVar "a") "authority")) (EFieldAccess (EVar "atom") "authority"))))) (EVar "rest")) (EIf (EBinOp "<" (EFieldAccess (EVar "atom") "label") (EFieldAccess (EVar "a") "label")) (EBinOp "::" (EVar "atom") (EBinOp "::" (EVar "a") (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "a") (EApp (EApp (EVar "joinAtom") (EVar "rest")) (EVar "atom"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "joinedAuthority" (TyFun (TyCon "FrozenAuthority") (TyFun (TyCon "FrozenAuthority") (TyCon "FrozenAuthority"))))
(DFunDef false "joinedAuthority" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "frozenConsts") (EVar "a")) (EApp (EVar "frozenConsts") (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "ps")) (PCon "Some" (PVar "qs"))) () (EMatch (EApp (EVar "dantichain") (EBinOp "++" (EVar "ps") (EVar "qs"))) (arm (PList (PVar "p")) () (EApp (EVar "FrozenConst") (EVar "p"))) (arm (PVar "all") () (EApp (EVar "FrozenJoin") (EApp (EApp (EVar "map") (EVar "FrozenConst")) (EVar "all")))))) (arm PWild () (EApp (EVar "FrozenJoin") (EListLit (EVar "a") (EVar "b"))))))
(DTypeSig false "hostManifest" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "CapabilityManifest")))))
(DFunDef false "hostManifest" ((PVar "analysis") (PVar "name")) (EBlock (DoLet false false (PVar "outputs") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiOutputs")) (DoLet false false (PVar "named") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "r") "entry") "binding") (EVar "name")))) (EFieldAccess (EVar "outputs") "doManifestRequests"))) (DoLet false false (PVar "executed") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EApp (EVar "isExecuted") (EFieldAccess (EVar "r") "protocol")))) (EVar "named"))) (DoLet false false (PVar "selected") (EIf (EBinOp "&&" (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "executed")))) (EVar "executed") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "isExecuted") (EFieldAccess (EVar "r") "protocol"))))) (EVar "named")))) (DoExpr (EMatch (EVar "selected") (arm (PList (PVar "request")) () (EMatch (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EVar "outputs") "doManifestRequests")) (EFieldAccess (EVar "outputs") "doManifests")) (arm (PCon "Published" (PVar "manifest")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "withLinked") (EApp (EApp (EVar "dtopIn") (EFieldAccess (EVar "outputs") "doEffectDomains")) (EApp (EApp (EVar "EffLabel") (ELit (LString "FFI"))) (EVar "OriginBuiltin")))) (EFieldAccess (EVar "analysis") "eaLinked")) (EVar "manifest")))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "missing checked manifest for '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'"))))))) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' entry requested"))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous checked manifest for '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))))
(DTypeSig false "withLinked" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "LinkedLibrary")) (TyFun (TyCon "CapabilityManifest") (TyCon "CapabilityManifest")))))
(DFunDef false "withLinked" (PWild (PList) (PVar "manifest")) (EVar "manifest"))
(DFunDef false "withLinked" ((PVar "top") (PVar "linked") (PVar "manifest")) (EBlock (DoLet false false (PVar "elements") (EApp (EApp (EVar "map") (EVar "libraryElement")) (EVar "linked"))) (DoLet false true (PVar "hostFfi") (ELam ((PVar "a")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "label") (ELit (LString "FFI"))) (EApp (EVar "isHostOrigin") (EFieldAccess (EVar "a") "origin"))))) (DoLet false false (PVar "atoms") (EIf (EApp (EApp (EVar "anyList") (EVar "hostFfi")) (EFieldAccess (EVar "manifest") "atoms")) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EIf (EApp (EVar "hostFfi") (EVar "a")) (ERecordUpdate (EVar "a") ((fa "authority" (EApp (EApp (EVar "linkedInto") (EFieldAccess (EVar "a") "authority")) (EVar "elements"))))) (EVar "a")))) (EFieldAccess (EVar "manifest") "atoms")) (EApp (EApp (EVar "insertByLabel") (ERecordCreate "FrozenAtom" ((fa "label" (ELit (LString "FFI"))) (fa "origin" (EVar "OriginBuiltin")) (fa "domainTop" (EVar "top")) (fa "authority" (EApp (EVar "FrozenJoin") (EApp (EApp (EVar "map") (EVar "FrozenConst")) (EVar "elements"))))))) (EFieldAccess (EVar "manifest") "atoms")))) (DoExpr (ERecordUpdate (EVar "manifest") ((fa "atoms" (EVar "atoms")))))))
(DTypeSig true "linkedRemarks" (TyFun (TyApp (TyCon "List") (TyCon "LinkedLibrary")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "linkedRemarks" ((PVar "linked")) (EApp (EApp (EVar "map") (ELam ((PVar "lib")) (EBlock (DoLet false false (PVar "found") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "llDir") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ", looked for in `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llDir"))) (ELit (LString "` first"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`FFI")) (EApp (EVar "$core.display") (EApp (EVar "drender") (EApp (EVar "libraryElement") (EVar "lib"))))) (ELit (LString "` is the C library `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llName"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ", which "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "llLine")))) (ELit (LString " has the program linked with; a linked library can run code when the program is loaded, before `main` and before the kernel holds a built binary to anything"))))))) (EVar "linked")))
(DTypeSig false "libraryElement" (TyFun (TyCon "LinkedLibrary") (TyCon "Param")))
(DFunDef false "libraryElement" ((PVar "lib")) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "c/")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llName"))) (ELit (LString ""))))))
(DTypeSig false "isHostOrigin" (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))
(DFunDef false "isHostOrigin" ((PCon "OriginBuiltin")) (EVar "True"))
(DFunDef false "isHostOrigin" (PWild) (EVar "False"))
(DTypeSig false "insertByLabel" (TyFun (TyCon "FrozenAtom") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "FrozenAtom")))))
(DFunDef false "insertByLabel" ((PVar "atom") (PList)) (EListLit (EVar "atom")))
(DFunDef false "insertByLabel" ((PVar "atom") (PCons (PVar "a") (PVar "rest"))) (EIf (EBinOp "<" (EFieldAccess (EVar "atom") "label") (EFieldAccess (EVar "a") "label")) (EBinOp "::" (EVar "atom") (EBinOp "::" (EVar "a") (EVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EApp (EVar "insertByLabel") (EVar "atom")) (EVar "rest")))))
(DTypeSig false "linkedInto" (TyFun (TyCon "FrozenAuthority") (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "FrozenAuthority"))))
(DFunDef false "linkedInto" ((PVar "held") (PVar "elements")) (EMatch (EApp (EVar "frozenConsts") (EVar "held")) (arm (PCon "None") () (EVar "held")) (arm (PCon "Some" (PVar "ps")) () (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "dsub") (EVar "e"))) (EVar "ps"))))) (EVar "elements")) (arm (PList) () (EVar "held")) (arm (PVar "more") () (EApp (EVar "FrozenJoin") (EApp (EApp (EVar "map") (EVar "FrozenConst")) (EBinOp "++" (EVar "ps") (EVar "more")))))))))
(DTypeSig false "isExecuted" (TyFun (TyCon "InvocationProtocol") (TyCon "Bool")))
(DFunDef false "isExecuted" ((PCon "ExecutedMain")) (EVar "True"))
(DFunDef false "isExecuted" ((PCon "HostInvocation")) (EVar "False"))
(DTypeSig false "frozenManifestToml" (TyFun (TyCon "CapabilityManifest") (TyCon "String")))
(DFunDef false "frozenManifestToml" ((PVar "manifest")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EVar "fold") (EVar "indexFrozenLabel")) (EVar "Map.empty")) (EFieldAccess (EVar "manifest") "atoms"))) (DoLet false false (PVar "grants") (EApp (EVar "joinTomlLines") (EApp (EApp (EVar "map") (EApp (EVar "frozenAtomToml") (EApp (EApp (EVar "frozenKey") (EVar "labels")) (EApp (EVar "keyedByModule") (EVar "manifest"))))) (EFieldAccess (EVar "manifest") "atoms")))) (DoLet false false (PVar "remarks") (EApp (EVar "stringConcat") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "unansweredRemark")) (EFieldAccess (EVar "manifest") "unanswered")) (EApp (EApp (EVar "map") (ELam ((PVar "goal")) (EBinOp "++" (EBinOp "++" (ELit (LString "# open: ")) (EApp (EVar "$core.display") (EApp (EVar "answeredWhy") (EVar "goal")))) (ELit (LString "\n"))))) (EFieldAccess (EVar "manifest") "answered"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[package.capabilities]\n")) (EApp (EVar "$core.display") (EVar "grants"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "remarks"))) (ELit (LString ""))))))
(DTypeSig false "unansweredRemark" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unansweredRemark" ((PVar "goal")) (EBinOp "++" (EBinOp "++" (ELit (LString "# unresolved: ")) (EApp (EVar "$core.display") (EApp (EVar "unansweredWhy") (EVar "goal")))) (ELit (LString "\n"))))
(DTypeSig false "frozenKey" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "Bool")) (TyFun (TyCon "FrozenAtom") (TyCon "String")))))
(DFunDef false "frozenKey" ((PVar "labels") (PVar "apart") (PVar "a")) (EBlock (DoLet false false (PVar "shared") (EApp (EVar "snd") (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "")) (EVar "False"))) (EApp (EApp (EVar "FV.get") (EFieldAccess (EVar "a") "label")) (EVar "labels"))))) (DoLet false false (PVar "key") (EIf (EBinOp "||" (EVar "shared") (EApp (EVar "apart") (EVar "a"))) (EApp (EVar "qualifiedLabel") (EVar "a")) (EFieldAccess (EVar "a") "label"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (EFieldAccess (EVar "a") "label")) (EVar "key") (EApp (EVar "tomlQuoted") (EVar "key"))))))
(DTypeSig false "keyedByModule" (TyFun (TyCon "CapabilityManifest") (TyFun (TyCon "FrozenAtom") (TyCon "Bool"))))
(DFunDef false "keyedByModule" ((PVar "manifest") (PVar "a")) (EBinOp "&&" (EApp (EVar "isExecuted") (EFieldAccess (EFieldAccess (EVar "manifest") "request") "protocol")) (EApp (EVar "borrowsHostName") (EVar "a"))))
(DTypeSig false "borrowsHostName" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "borrowsHostName" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "origin") (arm (PCon "OriginModule" PWild) () (EApp (EVar "isGatedLabel") (EFieldAccess (EVar "a") "label"))) (arm PWild () (EVar "False"))))
(DData Public "GrantLine" () ((variant "GrantLine" (ConNamed (field "granted" (TyCon "FrozenAtom")) (field "key" (TyCon "String")) (field "line" (TyCon "String"))))) ())
(DTypeSig true "capabilityGrants" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "GrantLine"))))))
(DFunDef false "capabilityGrants" ((PVar "apart") (PVar "atoms") (PVar "wanted")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EVar "fold") (EVar "indexFrozenLabel")) (EVar "Map.empty")) (EVar "atoms"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "frozenKey") (EVar "labels")) (ELam ((PVar "a")) (EBinOp "||" (EApp (EVar "apart") (EVar "a")) (EApp (EVar "borrowsHostName") (EVar "a")))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ERecordCreate "GrantLine" ((fa "granted" (EVar "a")) (fa "key" (EApp (EVar "key") (EVar "a"))) (fa "line" (EApp (EVar "fst") (EApp (EApp (EVar "frozenAtomGrant") (EVar "key")) (EVar "a")))))))) (EVar "wanted")))))
(DTypeSig false "indexFrozenLabel" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyCon "FrozenAtom") (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "indexFrozenLabel" ((PVar "labels") (PVar "atom")) (EBlock (DoLet false false (PVar "origin") (EApp (EVar "frozenOrigin") (EFieldAccess (EVar "atom") "origin"))) (DoLet false false (PTuple (PVar "first") (PVar "collision")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "origin") (EVar "False"))) (EApp (EApp (EVar "FV.get") (EFieldAccess (EVar "atom") "label")) (EVar "labels")))) (DoExpr (EApp (EApp (EApp (EVar "FV.insert") (EFieldAccess (EVar "atom") "label")) (ETuple (EVar "first") (EBinOp "||" (EVar "collision") (EBinOp "/=" (EVar "first") (EVar "origin"))))) (EVar "labels")))))
(DTypeSig false "frozenOrigin" (TyFun (TyCon "TyConOrigin") (TyCon "String")))
(DFunDef false "frozenOrigin" ((PCon "OriginModule" (PVar "mid"))) (EBinOp "++" (ELit (LString "module:")) (EVar "mid")))
(DFunDef false "frozenOrigin" ((PCon "OriginBuiltin")) (ELit (LString "builtin")))
(DFunDef false "frozenOrigin" ((PCon "OriginUnresolved")) (ELit (LString "unresolved")))
(DTypeSig false "frozenAtomToml" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "String")) (TyFun (TyCon "FrozenAtom") (TyCon "String"))))
(DFunDef false "frozenAtomToml" ((PVar "key") (PVar "a")) (EMatch (EApp (EApp (EVar "frozenAtomGrant") (EVar "key")) (EVar "a")) (arm (PTuple (PVar "line") (PList)) () (EVar "line")) (arm (PTuple (PVar "line") (PVar "vars")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "  # unresolved: "))) (EApp (EVar "$core.display") (EApp (EVar "frozenVariablesWhy") (EVar "vars")))) (ELit (LString ""))))))
(DTypeSig false "frozenAtomGrant" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "String")) (TyFun (TyCon "FrozenAtom") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "FrozenVariable"))))))
(DFunDef false "frozenAtomGrant" ((PVar "key") (PVar "a")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "key") (EVar "a"))) (DoExpr (EMatch (EApp (EVar "frozenConsts") (EFieldAccess (EVar "a") "authority")) (arm (PCon "Some" (PVar "ps")) ((GBool (EApp (EApp (EVar "anyList") (EVar "pathClimbs")) (EVar "ps")))) (ETuple (EBinOp "++" (EVar "label") (ELit (LString " = true"))) (EListLit))) (arm (PCon "Some" (PList (PVar "p"))) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "paramToml") (EVar "p")))) (ELit (LString ""))) (EListLit))) (arm (PCon "Some" (PAs "ps" (PCons PWild (PCons PWild PWild)))) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "paramToml")) (EVar "ps"))))) (ELit (LString "]"))) (EListLit))) (arm PWild () (ETuple (EBinOp "++" (EVar "label") (ELit (LString " = true"))) (EApp (EVar "FV.values") (EApp (EApp (EVar "frozenVars") (EFieldAccess (EVar "a") "authority")) (EVar "Map.empty")))))))))
(DTypeSig false "frozenConsts" (TyFun (TyCon "FrozenAuthority") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "frozenConsts" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "Some") (EListLit (EVar "p"))))
(DFunDef false "frozenConsts" ((PCon "FrozenJoin" (PVar "members"))) (EApp (EApp (EVar "map") (EApp (EVar "flatMap") (EVar "identity"))) (EApp (EVar "frozenConstantMembers") (EVar "members"))))
(DFunDef false "frozenConsts" (PWild) (EVar "None"))
(DTypeSig false "frozenConstantMembers" (TyFun (TyApp (TyCon "List") (TyCon "FrozenAuthority")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Param"))))))
(DFunDef false "frozenConstantMembers" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "frozenConstantMembers" ((PCons (PVar "member") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "frozenConsts") (EVar "member"))) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "frozenConstantMembers") (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Some") (EBinOp "::" (EVar "ps") (EVar "more"))))))))
(DTypeSig false "frozenVarName" (TyFun (TyCon "FrozenVariable") (TyCon "String")))
(DFunDef false "frozenVarName" ((PVar "v")) (EApp (EApp (EVar "optionOr") (EBinOp "++" (ELit (LString "k")) (EApp (EVar "intToString") (EFieldAccess (EVar "v") "localId")))) (EFieldAccess (EVar "v") "sourceName")))
(DTypeSig false "frozenVars" (TyFun (TyCon "FrozenAuthority") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "FrozenVariable")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "FrozenVariable")))))
(DFunDef false "frozenVars" ((PCon "FrozenVar" (PVar "v")) (PVar "vars")) (EApp (EApp (EApp (EVar "FV.insert") (EFieldAccess (EVar "v") "localId")) (EVar "v")) (EVar "vars")))
(DFunDef false "frozenVars" ((PCon "FrozenJoin" (PVar "members")) (PVar "vars")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "frozenVars") (EVar "a")) (EVar "acc")))) (EVar "vars")) (EVar "members")))
(DFunDef false "frozenVars" ((PCon "FrozenProduct" (PVar "axes")) (PVar "vars")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "frozenVars") (EApp (EVar "snd") (EVar "a"))) (EVar "acc")))) (EVar "vars")) (EVar "axes")))
(DFunDef false "frozenVars" ((PCon "FrozenConst" PWild) (PVar "vars")) (EVar "vars"))
(DTypeSig false "frozenVariablesWhy" (TyFun (TyApp (TyCon "List") (TyCon "FrozenVariable")) (TyCon "String")))
(DFunDef false "frozenVariablesWhy" ((PVar "vars")) (EMatch (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "frozenVarName") (EVar "v"))) (ELit (LString "`"))))) (EVar "vars")) (arm (PList (PVar "one")) () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variable ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "")))) (arm (PVar "names") () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variables ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))))
(DTypeSig true "frozenAtomText" (TyFun (TyCon "FrozenAtom") (TyCon "String")))
(DFunDef false "frozenAtomText" ((PVar "atom")) (EApp (EApp (EVar "labelledAtomText") (EFieldAccess (EVar "atom") "label")) (EVar "atom")))
(DTypeSig false "labelledAtomText" (TyFun (TyCon "String") (TyFun (TyCon "FrozenAtom") (TyCon "String"))))
(DFunDef false "labelledAtomText" ((PVar "label") (PVar "atom")) (EMatch (EFieldAccess (EVar "atom") "authority") (arm (PCon "FrozenJoin" (PList)) () (EBinOp "++" (EVar "label") (ELit (LString " {}")))) (arm (PCon "FrozenJoin" (PVar "members")) () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EVar "label") (EApp (EVar "frozenAuthorityText") (EVar "a"))))) (EVar "members")))) (arm (PVar "authority") () (EBinOp "++" (EVar "label") (EApp (EVar "frozenAuthorityText") (EVar "authority"))))))
(DTypeSig true "frozenRowText" (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyCon "String"))))
(DFunDef false "frozenRowText" ((PVar "row") (PVar "shown")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EVar "fold") (EVar "indexFrozenLabel")) (EVar "Map.empty")) (EVar "row"))) (DoLet false true (PVar "text") (ELam ((PVar "a")) (EBlock (DoLet false false (PVar "isShared") (EApp (EVar "snd") (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "")) (EVar "False"))) (EApp (EApp (EVar "FV.get") (EFieldAccess (EVar "a") "label")) (EVar "labels"))))) (DoExpr (EApp (EApp (EVar "labelledAtomText") (EIf (EVar "isShared") (EApp (EVar "qualifiedLabel") (EVar "a")) (EFieldAccess (EVar "a") "label"))) (EVar "a")))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "text")) (EVar "shown"))))) (ELit (LString ">"))))))
(DTypeSig false "frozenAuthorityText" (TyFun (TyCon "FrozenAuthority") (TyCon "String")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "drender") (EVar "p")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenVar" (PVar "v"))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "frozenVarName") (EVar "v"))))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenJoin" (PList))) (ELit (LString " {}")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenJoin" (PVar "members"))) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EApp (EVar "trimLeft") (EApp (EVar "frozenAuthorityText") (EVar "a"))))) (EVar "members")))) (ELit (LString ")"))))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenProduct" (PVar "axes"))) (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "frozenAxisText") (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EApp (EApp (EVar "filter") (ELam ((PVar "a")) (EMatch (EApp (EVar "snd") (EVar "a")) (arm (PCon "FrozenConst" (PVar "p")) () (EApp (EVar "not") (EApp (EVar "isSubTop") (EVar "p")))) (arm PWild () (EVar "True"))))) (EVar "axes"))))))
(DTypeSig false "frozenAxisText" (TyFun (TyCon "FrozenAuthority") (TyCon "String")))
(DFunDef false "frozenAxisText" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "renderAxisVal") (EVar "p")))
(DFunDef false "frozenAxisText" ((PCon "FrozenVar" (PVar "v"))) (EApp (EVar "frozenVarName") (EVar "v")))
(DFunDef false "frozenAxisText" ((PCon "FrozenJoin" (PList))) (ELit (LString "{}")))
(DFunDef false "frozenAxisText" ((PCon "FrozenJoin" (PVar "members"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EVar "map") (EVar "frozenAxisText")) (EVar "members")))) (ELit (LString ")"))))
(DFunDef false "frozenAxisText" ((PVar "authority")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "trimLeft") (EApp (EVar "frozenAuthorityText") (EVar "authority")))) (ELit (LString ")"))))
(DTypeSig true "checkPolicyHelpText" (TyCon "String"))
(DFunDef false "checkPolicyHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka check-policy — Check a plugin's inferred effects against an allow-list\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name] [--target <profile>]\n")) (ELit (LString "\n")) (ELit (LString "  --allow L1,L2,...  effect labels the plugin is permitted to use, each\n")) (ELit (LString "                     granted whole (default: Cache,Log)\n")) (ELit (LString "  --policy FILE      the policy file the plugin must fit, as `medaka run\n")) (ELit (LString "                     --policy` reads it; a grant with a value goes here\n")) (ELit (LString "  --fn name          the function whose inferred effect row is checked\n")) (ELit (LString "                     (default: transform)\n")) (ELit (LString "  --target <name>    the target profile whose labels a written `IO` stands\n")) (ELit (LString "                     for (default: [target] in medaka.toml, else every\n")) (ELit (LString "                     label)\n")) (ELit (LString "\n")) (ELit (LString "Prints an accept/reject header; on accept, also runs the plugin on a\n")) (ELit (LString "sample request, unless the plugin reaches a function the sample run does\n")) (ELit (LString "not provide. Exit 0 on accept, 1 on reject. A plugin that fails on the\n")) (ELit (LString "sample is still accepted: one line after the header gives its error.\n")))))
(DTypeSig true "manifestHelpText" (TyCon "String"))
(DFunDef false "manifestHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka manifest — Emit a module's verified capability manifest as TOML\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka manifest <file.mdk> [--fn name | --tests] [--target <profile>]\n")) (ELit (LString "\n")) (ELit (LString "  --fn name        the function whose inferred effect row is emitted\n")) (ELit (LString "                   (default: main)\n")) (ELit (LString "  --tests          what the file's own `test` blocks, properties and\n")) (ELit (LString "                   doctest examples perform between them, in place of a\n")) (ELit (LString "                   function: what `medaka test <file.mdk>` runs of the\n")) (ELit (LString "                   file's code.  Nothing is run.  An imported module's\n")) (ELit (LString "                   tests are not the file's\n")) (ELit (LString "  --target <name>  the target profile whose labels a written `IO` stands\n")) (ELit (LString "                   for (default: [target] in medaka.toml, else every label)\n")) (ELit (LString "\n")) (ELit (LString "Prints a [package.capabilities] TOML block: one entry per effect label\n")) (ELit (LString "in the function's inferred effect row (a prefix-param becomes a string\n")) (ELit (LString "value; a Unit/top param becomes `true`).\n")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "CapabilityManifest" true) (mem "ManifestRequest" true) (mem "ManifestLookup" true) (mem "InvocationProtocol" true) (mem "FrozenAtom" true) (mem "FrozenAuthority" true) (mem "FrozenVariable" false) (mem "lookupManifest" false))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "answeredWhy" false) (mem "manifestAllowedBy" false) (mem "permitAmong" false) (mem "qualifiedLabel" false) (mem "unansweredWhy" false))))
(DUse false (UseAlias ("map") "FV"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("types" "target_profile") ((mem "isGatedLabel" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "renderAxisVal" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "moduleNameOf" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false "hasText") (mem "lines" false) (mem "split" false) (mem "splitOnce" false) (mem "trimAscii" false) (mem "trimLeft" false) (mem "unlines" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "AxisGrants" false) (mem "Grant" true) (mem "RunPolicy" true) (mem "decidingEntries" false) (mem "grantEntries" false) (mem "policyKey" false) (mem "qualifiedKeys" false) (mem "readGrantLines" false) (mem "readPolicy" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "tomlQuoted" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "canonParam" false) (mem "dantichain" false) (mem "drender" false) (mem "dsub" false) (mem "isSubTop" false) (mem "Param" true) (mem "pathClimbs" false) (mem "pathSpelling" false) (mem "programSpelling" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "atomOfLabel" false) (mem "dtopIn" false))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "externLabels" false))))
(DUse false (UseAlias ("types" "effect_policy") "EP"))
(DUse false (UseGroup ("types" "effect_policy") ((mem "PolicyVerdict" true) (mem "Permit" true) (mem "buildCallGraph" false) (mem "fnEffectsTable" false) (mem "refusedLike" false) (mem "topNames" false) (mem "viaChain" false) (mem "allOk" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "atomKey" false) (mem "atomLabel" false) (mem "labelKey" false) (mem "Atom" true) (mem "EffLabel" true))))
(DUse false (UseGroup ("ir" "dce") ((mem "ReachRoots" true) (mem "declaresBuiltins" false) (mem "reachedExternRoutes" false) (mem "runtimeUnit" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "effParamSurface" false) (mem "Decl" true) (mem "Expr" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "shouldAutoPrintMain" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "ScopedUnit" true) (mem "mangleCtorCollisionsPair" false) (mem "scopeUnitNames" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false) (mem "moduleSchemes" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ElabResult" false) (mem "DriveInputs" true) (mem "DriveOutputs" true) (mem "StepKeys" false) (mem "DeclEnvModule" true))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "resolvedRuntime" false) (mem "resolvedCore" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModulesWithReport" false) (mem "elaborateModulesKeyed" false) (mem "entrySplit" false) (mem "pubSchemes" false) (mem "bindingGrantArity" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("types" "runtime_abi") ((mem "runtimeAbi" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "evalModulesRootEnvFacts" false) (mem "buildStampExterns" false) (mem "externBindings" false) (mem "apply" false) (mem "readOutput" false) (mem "resetOutput" false) (mem "ppValue" false))))
(DUse false (UseGroup ("support" "util") ((mem "sortUniqS" false) (mem "joinWith" false) (mem "escStr" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "listLen" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "isNonEmptyL" false) (mem "zipL" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "partition" false) (mem "replicate" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omLookup" false))))
(DData Public "PolicyAsked" () ((variant "AllowLabels" (ConPos (TyCon "String"))) (variant "PolicyFile" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "askedPolicy" (TyFun (TyCon "PolicyAsked") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))
(DFunDef false "askedPolicy" ((PCon "AllowLabels" (PVar "text"))) (EApp (EVar "allowedPolicy") (EVar "text")))
(DFunDef false "askedPolicy" ((PCon "PolicyFile" (PVar "file") (PVar "text"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "the policy ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EApp (EVar "readPolicy") (EVar "file")) (EVar "text"))))
(DTypeSig true "allowedPolicy" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))
(DFunDef false "allowedPolicy" ((PVar "text")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "hasText") (EVar "mark")) (EVar "text")))) (EListLit (ELit (LString "\n")) (ELit (LString "\"")) (ELit (LString "[")) (ELit (LString "{")))) (EApp (EVar "Err") (EVar "valuedText")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EMethodRef "map") (EVar "trimAscii")) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "text"))))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (EVar "isNamed")) (EVar "entries")) (EApp (EVar "wholeGrants") (EVar "entries")) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "allOk") (EApp (EApp (EMethodRef "map") (EVar "allowedEntry")) (EVar "entries")))) (ELam ((PVar "asked")) (EApp (EVar "Err") (EApp (EVar "valuedLines") (EVar "asked")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "wholeGrants" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))
(DFunDef false "wholeGrants" ((PVar "labels")) (EApp (EVar "readGrantLines") (EApp (EVar "unlines") (EApp (EApp (EMethodRef "map") (ELam ((PVar "label")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "label")))) (ELit (LString " = true"))))) (EApp (EVar "unique") (EVar "labels"))))))
(DTypeSig false "allowedEntry" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "allowedEntry" ((PVar "entry")) (EIf (EApp (EVar "isNamed") (EVar "entry")) (EApp (EVar "Ok") (ETuple (EVar "entry") (EVar "None"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "="))) (EVar "entry")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "` is no label; `--allow` takes label names with commas between them (`Cache,Log`), and `--policy <file>` reads a policy file"))))) (arm (PCon "Some" (PTuple (PVar "rawKey") (PVar "rawValue"))) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "trimAscii") (EVar "rawKey"))) (DoLet false false (PVar "value") (EApp (EVar "trimAscii") (EVar "rawValue"))) (DoLet false false (PVar "plain") (EBinOp "&&" (EBinOp "/=" (EVar "value") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "hasText") (EVar "mark")) (EVar "value")))) (EListLit (ELit (LString "=")) (ELit (LString ";")) (ELit (LString "}")) (ELit (LString "]"))))))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isNamed") (EVar "key")))) (EApp (EVar "not") (EVar "plain"))) (EApp (EVar "Err") (EVar "valuedText")) (EIf (EBinOp "==" (EVar "value") (ELit (LString "true"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "`: `--allow` takes label names, each granted whole, so write `"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` alone; in a policy file `"))) (EApp (EVar "$core.display") (EApp (EVar "keyLine") (EVar "key")))) (ELit (LString " = true` grants the label whole, and `"))) (EApp (EVar "$core.display") (EApp (EVar "keyLine") (EVar "key")))) (ELit (LString " = \"true\"` the element named `true`")))) (EIf (EBinOp "==" (EVar "value") (ELit (LString "false"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "`: `--allow` names the labels that are granted; leave `"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` out to grant none of it")))) (EApp (EVar "Ok") (ETuple (EVar "key") (EApp (EVar "Some") (EVar "value"))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "keyLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyLine" ((PVar "key")) (EIf (EBinOp "||" (EApp (EApp (EVar "hasText") (ELit (LString "."))) (EVar "key")) (EApp (EApp (EVar "hasText") (ELit (LString "'"))) (EVar "key"))) (EApp (EVar "tomlQuoted") (EVar "key")) (EVar "key")))
(DTypeSig false "valuedLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (TyCon "String")))
(DFunDef false "valuedLines" ((PVar "asked")) (EBlock (DoLet false false (PVar "valued") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "key") (PVar "value"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ""))))) (EVar "value")))) (EVar "asked"))) (DoLet false true (PVar "line") (ELam ((PVar "key")) (EBlock (DoLet false false (PVar "given") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "k") PWild)) (EBinOp "==" (EVar "k") (EVar "key")))) (EVar "asked"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "snd")) (EVar "given")) (arm (PVar "values") ((GBool (EBinOp "<" (EApp (EMethodRef "length") (EVar "values")) (EApp (EMethodRef "length") (EVar "given"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "keyLine") (EVar "key")))) (ELit (LString " = true")))) (arm (PList (PVar "value")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "keyLine") (EVar "key")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "value")))) (ELit (LString "")))) (arm (PVar "values") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "keyLine") (EVar "key")))) (ELit (LString " = ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "tomlQuoted")) (EVar "values"))))) (ELit (LString "]"))))))))) (DoLet false false (PVar "lines") (EApp (EApp (EMethodRef "map") (EVar "line")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "asked"))))) (DoExpr (EMatch (EApp (EVar "readGrantLines") (EApp (EVar "unlines") (EVar "lines"))) (arm (PCon "Err" (PVar "reason")) () (EVar "reason")) (arm (PCon "Ok" PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`--allow` takes label names, and ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "`"))))) (EVar "valued"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "valued")) (ELit (LInt 1))) (ELit (LString "gives one")) (ELit (LString "give them"))))) (ELit (LString " a value. A grant with a value is a line of a policy file: in place of `--allow`, pass `--policy <file>` with a file that holds\n\n    [agent.capabilities]\n"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))))) (EVar "lines"))))) (ELit (LString ""))))))))
(DTypeSig false "valuedText" (TyCon "String"))
(DFunDef false "valuedText" () (ELit (LString "`--allow` takes label names (`Cache,Log`); a grant with a value is a line of a policy file, so write these grants under `[agent.capabilities]` in a file, as `medaka manifest` prints them, and pass it with `--policy <file>`")))
(DTypeSig false "labelChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "labelChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "charIsAlpha") (EVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))
(DTypeSig false "isNamed" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isNamed" ((PVar "text")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "inName") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EBinOp "&&" (EVar "inName") (EApp (EApp (EVar "go") (EVar "True")) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "labelChar") (EVar "c")) (EApp (EApp (EVar "go") (EBinOp "/=" (EVar "c") (ELit (LChar ".")))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "False")) (EApp (EVar "chars") (EVar "text")))))
(DTypeSig true "grantLabels" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "grantLabels" ((PVar "domainOf") (PVar "policy")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "key") (PVar "grant"))) (EApp (EApp (EApp (EVar "grantTexts") (EApp (EApp (EVar "optionOr") (EVar "PUnit")) (EApp (EVar "domainOf") (EVar "key")))) (EVar "key")) (EVar "grant")))) (EFieldAccess (EVar "policy") "grants")))
(DTypeSig false "grantTexts" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyFun (TyCon "Grant") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "grantTexts" ((PVar "domain") (PVar "key") (PVar "grant")) (EBlock (DoLet false false (PVar "shown") (EApp (EVar "shownKey") (EVar "key"))) (DoExpr (EMatch (EVar "grant") (arm (PCon "Whole") () (EListLit (EVar "shown"))) (arm (PCon "Elements" (PList)) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " {}"))))) (arm (PCon "Elements" (PVar "elements")) () (EApp (EVar "policyLabels") (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (ETuple (EVar "shown") (EVar "entry")))) (EApp (EApp (EVar "grantEntries") (EVar "domain")) (EApp (EVar "Elements") (EVar "elements")))))) (arm (PCon "Axes" (PVar "axes")) () (EListLit (EBinOp "++" (EVar "shown") (EApp (EApp (EVar "tableText") (EVar "domain")) (EVar "axes"))))) (arm (PCon "Tables" (PVar "tables")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "axes")) (EBinOp "++" (EVar "shown") (EApp (EApp (EVar "tableText") (EVar "domain")) (EVar "axes"))))) (EApp (EVar "FV.values") (EVar "tables"))))))))
(DTypeSig false "shownKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shownKey" ((PVar "key")) (EIf (EApp (EVar "isNamed") (EVar "key")) (EVar "key") (EApp (EVar "tomlQuoted") (EVar "key"))))
(DTypeSig false "tableText" (TyFun (TyCon "Param") (TyFun (TyCon "AxisGrants") (TyCon "String"))))
(DFunDef false "tableText" ((PVar "domain") (PVar "axes")) (EBlock (DoLet false false (PVar "schema") (EMatch (EVar "domain") (arm (PCon "PProduct" (PVar "declared")) () (EVar "declared")) (arm PWild () (EListLit)))) (DoLet false true (PVar "shown") (ELam ((PTuple (PVar "axis") (PVar "elements"))) (EMatch (ETuple (EVar "elements") (EApp (EApp (EVar "lookupAssoc") (EVar "axis")) (EVar "schema"))) (arm (PTuple (PCon "None") PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EVar "EPTop"))) (arm (PTuple (PCon "Some" (PList (PVar "one"))) (PCon "Some" (PCon "PSet" PWild))) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPSet") (EListLit (EVar "one"))))) (arm (PTuple (PCon "Some" (PList (PVar "one"))) PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPLit") (EVar "one")))) (arm (PTuple (PCon "Some" (PVar "several")) PWild) () (ETuple (EApp (EVar "shownKey") (EVar "axis")) (EApp (EVar "EPSet") (EVar "several"))))))) (DoExpr (EApp (EApp (EVar "effParamSurface") (EVar "quoteTok")) (EApp (EVar "EPProduct") (EApp (EApp (EMethodRef "map") (EVar "shown")) (EVar "axes")))))))
(DTypeSig true "policyLabels" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "policyLabels" ((PList)) (EListLit))
(DFunDef false "policyLabels" ((PCons (PTuple (PVar "l") (PVar "p")) (PVar "rest"))) (EBinOp "::" (EBinOp "++" (EVar "l") (EApp (EApp (EVar "effParamSurface") (EVar "quoteTok")) (EVar "p"))) (EApp (EVar "policyLabels") (EVar "rest"))))
(DTypeSig false "stubSource" (TyCon "String"))
(DFunDef false "stubSource" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "cacheGet req = \"\"\n")) (ELit (LString "cacheSet req result = ()\n")) (ELit (LString "logEvent s = putStr (stringConcat [\"   [LOG] \", s, \"\\n\"])\n")) (ELit (LString "getEnv k = None\n")) (ELit (LString "args u = []\n")) (ELit (LString "executablePath u = \"\"\n")) (ELit (LString "currentDir u = Err \"\"\n")) (ELit (LString "environment u = []\n")) (ELit (LString "processIdRaw u = 1\n")) (ELit (LString "hostNameRaw u = \"localhost\"\n")) (ELit (LString "cpuCountRaw u = 1\n")) (ELit (LString "readFile p g = Err \"\"\n")) (ELit (LString "readFileBytes p g = Err \"\"\n")) (ELit (LString "fileExists p g = False\n")) (ELit (LString "canonicalizePath p g = Err \"\"\n")) (ELit (LString "listDir p g = Err \"\"\n")) (ELit (LString "statFile p g = Err \"\"\n")) (ELit (LString "writeFile p c g = Err \"\"\n")) (ELit (LString "writeFileBytes p b g = Err \"\"\n")) (ELit (LString "appendFile p c g = Err \"\"\n")) (ELit (LString "makeDir p g = Err \"\"\n")) (ELit (LString "removeFile p g = Err \"\"\n")) (ELit (LString "rename o n gs gd = Err \"\"\n")) (ELit (LString "removeDir p g = Err \"\"\n")) (ELit (LString "runCommand cmd a g = Err \"\"\n")) (ELit (LString "runCommandBatch cmd j a g = []\n")) (ELit (LString "netResolve h g = Err \"\"\n")) (ELit (LString "netTcpConnect h p g = Err \"\"\n")) (ELit (LString "netTcpListen h p g = Err \"\"\n")) (ELit (LString "netListenPort fd = Err \"\"\n")) (ELit (LString "netTcpAccept fd = Err \"\"\n")) (ELit (LString "netSend fd b = Err \"\"\n")) (ELit (LString "netRecv fd n = Err \"\"\n")) (ELit (LString "netShutdown fd how = Err \"\"\n")) (ELit (LString "netClose fd = Err \"\"\n")) (ELit (LString "netSetTimeout fd ms = Err \"\"\n")))))
(DTypeSig false "sampleRequest" (TyCon "String"))
(DFunDef false "sampleRequest" () (ELit (LString "X-Forwarded-For: 192.168.1.1")))
(DTypeSig false "runPlugin" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ElabResult") (TyCon "String")))))
(DFunDef false "runPlugin" ((PVar "fnName") (PVar "grants") (PVar "elab")) (EBlock (DoLet false false (PVar "stubD") (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "stubSource")))) (DoLet false false (PTuple (PVar "coreE") (PVar "modulesE")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EFieldAccess (EVar "elab") "erCore") (EFieldAccess (EVar "elab") "erModules")))) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "rootEnv") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EVar "facts")) (EApp (EVar "buildStampExterns") (ELit LUnit))) (EBinOp "++" (EVar "coreE") (EVar "stubD"))) (EVar "modulesE"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupValue") (EVar "fnName")) (EVar "rootEnv")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "   (no '")) (EVar "fnName")) (ELit (LString "' binding in output)\n")))) (arm (PCon "Some" (PVar "fnVal")) () (EBlock (DoLet false false (PVar "granted") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "f") PWild) (EApp (EApp (EVar "apply") (EVar "f")) (EApp (EVar "VList") (EListLit))))) (EVar "fnVal")) (EApp (EApp (EVar "replicate") (EVar "grants")) (ELit LUnit)))) (DoLet false false (PVar "result") (EApp (EApp (EVar "apply") (EVar "granted")) (EApp (EVar "VString") (EVar "sampleRequest")))) (DoLet false false (PVar "logged") (EApp (EVar "readOutput") (ELit LUnit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "logged"))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "sampleRequest")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "ppValue") (EVar "result")))) (ELit (LString "\n"))))))))))
(DTypeSig false "unprovidedExterns" (TyFun (TyCon "String") (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unprovidedExterns" ((PVar "fnName") (PVar "target")) (EBlock (DoLet false false (PVar "stubs") (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "stubSource")))) (DoLet false false (PVar "provided") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "externBindings") (ELit LUnit))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "buildStampExterns") (ELit LUnit)))) (EApp (EApp (EMethodRef "filterMap") (EVar "definedName")) (EVar "stubs")))) (EVar "omEmpty"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EVar "reachedExternRoutes") (EVar "StartupRoots")) (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "target") "tiRuntime")))) (EFieldAccess (EVar "target") "tiCore")) (EApp (EApp (EVar "startingAt") (EVar "fnName")) (EFieldAccess (EVar "target") "tiModules")))) (DoLet false true (PVar "stubbed") (ELam ((PTuple (PVar "mid") (PVar "n"))) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "provided")) (EBinOp "||" (EApp (EVar "declaresBuiltins") (EVar "mid")) (EApp (EVar "isNone") (EApp (EVar "runtimeAbi") (EVar "n"))))))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EApp (EVar "not") (EApp (EVar "stubbed") (EVar "key"))))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "routes"))))))))
(DTypeSig false "definedName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "definedName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "definedName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "definedName") (EVar "d")))
(DFunDef false "definedName" (PWild) (EVar "None"))
(DTypeSig false "startingAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "startingAt" ((PLit (LString "main")) (PVar "modules")) (EVar "modules"))
(DFunDef false "startingAt" (PWild (PList)) (EListLit))
(DFunDef false "startingAt" ((PVar "fnName") (PList (PTuple (PVar "mid") (PVar "decls")))) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "EVar") (EVar "fnName"))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (DoExpr (EListLit (ETuple (EVar "mid") (EBinOp "::" (EVar "start") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EBinOp "/=" (EApp (EVar "definedName") (EVar "d")) (EApp (EVar "Some") (ELit (LString "main")))))) (EVar "decls"))))))))
(DFunDef false "startingAt" ((PVar "fnName") (PCons (PVar "m") (PVar "rest"))) (EBinOp "::" (EVar "m") (EApp (EApp (EVar "startingAt") (EVar "fnName")) (EVar "rest"))))
(DTypeSig false "noSampleRun" (TyFun (TyCon "String") (TyCon "Sample")))
(DFunDef false "noSampleRun" ((PVar "why")) (EApp (EVar "NoSample") (EBinOp "++" (EBinOp "++" (ELit (LString "   no sample run: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\n")))))
(DTypeSig false "lookupValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupValue" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupValue" ((PVar "k") (PCons (PTuple (PVar "n") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "lookupValue") (EVar "k")) (EVar "rest"))))
(DData Public "TargetInputs" () ((variant "TargetInputs" (ConNamed (field "tiSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "tiEntryDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiAutoPrintCall" (TyApp (TyCon "Option") (TyCon "Scheme"))) (field "tiCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "tiRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "tiOutputs" (TyCon "DriveOutputs")) (field "tiEffectModules" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tiStdlibOwned" (TyApp (TyCon "List") (TyCon "String"))) (field "tiModuleSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))) ())
(DTypeSig true "effectModules" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "effectModules" ((PVar "modules")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EVar "mid") (EApp (EVar "moduleNameOf") (EVar "mid"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "decls"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "declaredEffects") (EVar "decls"))))) (EVar "modules")))) (EVar "omEmpty")))
(DTypeSig true "declaredEffects" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredEffects" () (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))))
(DTypeSig true "namedOutputs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "DriveOutputs") (TyCon "DriveOutputs")))))
(DFunDef false "namedOutputs" ((PVar "names") (PVar "modules") (PVar "outputs")) (EBlock (DoLet false true (PVar "namedAtom") (ELam ((PVar "a")) (ERecordUpdate (EVar "a") ((fa "origin" (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EFieldAccess (EVar "a") "origin"))))))) (DoLet false false (PVar "namedDomains") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "label")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "domain")) (ETuple (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EApp (EVar "OriginModule") (EVar "mid"))))) (EVar "domain")))) (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EVar "OriginModule") (EVar "mid"))))) (EFieldAccess (EVar "outputs") "doEffectDomains"))))) (EApp (EVar "declaredEffects") (EVar "decls"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "names")) (EApp (EVar "Some") (EVar "mid"))))) (EVar "modules")))) (DoExpr (ERecordUpdate (EVar "outputs") ((fa "doManifests" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ERecordUpdate (EVar "m") ((fa "atoms" (EApp (EApp (EMethodRef "map") (EVar "namedAtom")) (EFieldAccess (EVar "m") "atoms"))))))) (EFieldAccess (EVar "outputs") "doManifests"))) (fa "doEffectDomains" (EBinOp "++" (EVar "namedDomains") (EFieldAccess (EVar "outputs") "doEffectDomains"))))))))
(DTypeSig false "namedOrigin" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))))
(DFunDef false "namedOrigin" ((PVar "names") (PCon "OriginModule" (PVar "mid"))) (EApp (EVar "OriginModule") (EApp (EApp (EVar "optionOr") (EVar "mid")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "names")))))
(DFunDef false "namedOrigin" (PWild (PVar "origin")) (EVar "origin"))
(DTypeSig false "namedLabel" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Atom") (TyCon "Atom"))))
(DFunDef false "namedLabel" ((PVar "names") (PCon "Atom" (PCon "EffLabel" (PVar "label") (PVar "origin")) (PVar "authority"))) (EApp (EApp (EVar "Atom") (EApp (EApp (EVar "EffLabel") (EVar "label")) (EApp (EApp (EVar "namedOrigin") (EVar "names")) (EVar "origin")))) (EVar "authority")))
(DTypeSig true "effectRoute" (TyFun (TyCon "TargetInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "effectRoute" ((PVar "analysis") (PVar "start") (PVar "wanted")) (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "fst")) (EApp (EVar "last") (EFieldAccess (EVar "analysis") "tiModules")))) (DoLet false false (PTuple PWild (PVar "units")) (EApp (EApp (EApp (EVar "scopeUnitNames") (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "analysis") "tiRuntime")))) (EFieldAccess (EVar "analysis") "tiCore")) (EFieldAccess (EVar "analysis") "tiModules"))) (DoLet false false (PTuple (PVar "builtins") (PVar "modules")) (EApp (EApp (EVar "partition") (ELam ((PVar "u")) (EBinOp "==" (EFieldAccess (EVar "u") "unitId") (EVar "runtimeUnit")))) (EVar "units"))) (DoLet false false (PVar "primitives") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "primitiveAtoms") (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doEffectDomains"))) (EVar "builtins"))) (DoLet false false (PVar "steps") (EApp (EApp (EDictApp "flatMap") (EVar "unitSteps")) (EVar "modules"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "step") (PVar "key"))) (ETuple (EVar "key") (EVar "step")))) (EVar "steps"))) (EVar "omEmpty"))) (DoLet false false (PVar "keyOf") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "step") (PVar "key"))) (ETuple (EApp (EVar "stepText") (EVar "step")) (EVar "key")))) (EVar "steps"))) (EVar "omEmpty"))) (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "u") "unitId")) (EFieldAccess (EVar "analysis") "tiStdlibOwned"))))) (EVar "modules"))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "buildCallGraph") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "primitives")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "steps")))) (EVar "omEmpty"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EApp (EApp (EMethodRef "map") (EFieldAccess (EVar "u") "scopeDecl")) (EFieldAccess (EVar "u") "unitDecls")))) (EVar "own")))) (DoLet false false (PVar "table") (EApp (EVar "fnEffectsTable") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "schemes"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EVar "scheme")))) (EApp (EApp (EVar "omLookup") (EApp (EVar "stepText") (ETuple (EVar "mid") (EVar "name")))) (EVar "keyOf"))))) (EVar "schemes")))) (EFieldAccess (EVar "analysis") "tiModuleSchemes")))) (DoLet false false (PVar "performs") (EApp (EApp (EVar "omFromPairs") (EVar "primitives")) (EVar "table"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "stepText") (ETuple (EVar "entry") (EVar "start")))) (EVar "keyOf")) (arm (PCon "None") () (EListLit (ETuple (EVar "entry") (EVar "start")))) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "named")))) (EApp (EApp (EApp (EApp (EApp (EVar "viaChain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "primitives"))) (EVar "omEmpty"))) (EVar "graph")) (EVar "performs")) (EVar "key")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp ">>" (EApp (EVar "namedLabel") (EFieldAccess (EVar "analysis") "tiEffectModules")) (EVar "$sec$s")))) (EVar "wanted")))))))))
(DTypeSig false "primitiveAtoms" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "ScopedUnit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "primitiveAtoms" ((PVar "domains") (PVar "unit")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "labels"))) (ETuple (EVar "name") (EApp (EApp (EMethodRef "map") (EApp (EVar "atomOfLabel") (EVar "domains"))) (EVar "labels"))))) (EApp (EVar "externLabels") (EApp (EApp (EMethodRef "map") (EFieldAccess (EVar "unit") "scopeDecl")) (EFieldAccess (EVar "unit") "unitDecls")))))
(DTypeSig false "unitSteps" (TyFun (TyCon "ScopedUnit") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "unitSteps" ((PVar "u")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "zipL") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "u") "unitId") (EVar "n")))) (EApp (EVar "topNames") (EVar "d")))) (EApp (EVar "topNames") (EApp (EFieldAccess (EVar "u") "scopeDecl") (EVar "d")))))) (EFieldAccess (EVar "u") "unitDecls")))
(DTypeSig false "stepText" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "stepText" ((PTuple (PVar "mid") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DData Public "LinkedLibrary" () ((variant "LinkedLibrary" (ConNamed (field "llName" (TyCon "String")) (field "llDir" (TyCon "String")) (field "llManifest" (TyCon "String")) (field "llLine" (TyCon "Int"))))) ())
(DData Public "EntryAnalysis" () ((variant "EntryAnalysis" (ConNamed (field "eaElab" (TyCon "ElabResult")) (field "eaStdlibDecls" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "eaTarget" (TyCon "TargetInputs")) (field "eaLinked" (TyApp (TyCon "List") (TyCon "LinkedLibrary")))))) ())
(DTypeSig true "analyzeProgram" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyCon "EntryAnalysis"))))))
(DFunDef false "analyzeProgram" ((PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EMatch (EApp (EApp (EApp (EApp (EVar "analyzeProgramReport") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")) (arm (PTuple (PVar "analysis") PWild PWild) () (EVar "analysis"))))
(DTypeSig true "analyzeProgramReport" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "EntryAnalysis") (TyCon "TcReport") (TyCon "DriveOutputs")))))))
(DFunDef false "analyzeProgramReport" ((PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EApp (EApp (EApp (EApp (EApp (EVar "analyzeKeyedReport") (EVar "None")) (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")))
(DTypeSig true "analyzeKeyedReport" (TyFun (TyApp (TyCon "Option") (TyCon "StepKeys")) (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "EntryAnalysis") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))
(DFunDef false "analyzeKeyedReport" ((PVar "keyed") (PVar "inputs") (PVar "valueMain") (PVar "executes") (PVar "resolved")) (EBlock (DoLet false false (PVar "rtD") (EApp (EVar "resolvedRuntime") (EVar "resolved"))) (DoLet false false (PVar "coreD") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "modsD") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PTuple (PTuple (PVar "elaborated") (PVar "report") (PVar "outputs")) (PVar "rows")) (EMatch (EVar "keyed") (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesKeyed") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (ELit (LString ""))) (EVar "keys")) (EVar "resolved"))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "valueMain")) (EVar "executes")) (EVar "resolved")) (EListLit))))) (DoLet false false (PTuple (PVar "preludePub") (PVar "ownPub") PWild PWild) (EApp (EVar "entrySplit") (EVar "report"))) (DoLet false false (PVar "preludeSchemes") (EApp (EVar "pubSchemes") (EVar "preludePub"))) (DoLet false false (PVar "named") (EApp (EVar "effectModules") (EVar "modsD"))) (DoLet false false (PVar "autoPrintCall") (EIf (EApp (EApp (EApp (EVar "shouldAutoPrintMain") (EFieldAccess (EVar "outputs") "doEntryOutcome")) (EVar "coreD")) (EVar "modsD")) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "println"))) (EVar "preludeSchemes")) (EVar "None"))) (DoExpr (ETuple (ERecordCreate "EntryAnalysis" ((fa "eaElab" (EVar "elaborated")) (fa "eaStdlibDecls" (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "outputs") "doServed")) (EListLit) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "demId")) (EFieldAccess (EVar "inputs") "diStdlibOwned")) (EListLit (ETuple (EFieldAccess (EVar "row") "demId") (EFieldAccess (EVar "row") "demDecls"))) (EListLit)))) (EVar "rows")))) (fa "eaTarget" (ERecordCreate "TargetInputs" ((fa "tiSchemes" (EBinOp "++" (EApp (EVar "pubSchemes") (EVar "ownPub")) (EVar "preludeSchemes"))) (fa "tiEntryDecls" (EApp (EVar "entryModuleDecls") (EVar "modsD"))) (fa "tiAutoPrintCall" (EVar "autoPrintCall")) (fa "tiCore" (EVar "coreD")) (fa "tiModules" (EVar "modsD")) (fa "tiRuntime" (EVar "rtD")) (fa "tiOutputs" (EApp (EApp (EApp (EVar "namedOutputs") (EVar "named")) (EVar "modsD")) (EVar "outputs"))) (fa "tiEffectModules" (EVar "named")) (fa "tiStdlibOwned" (EApp (EVar "omKeys") (EFieldAccess (EVar "inputs") "diStdlibOwned"))) (fa "tiModuleSchemes" (EApp (EVar "moduleSchemes") (EVar "report")))))) (fa "eaLinked" (EListLit)))) (EVar "report") (EVar "outputs")))))
(DTypeSig false "entryModuleDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "entryModuleDecls" ((PList)) (EListLit))
(DFunDef false "entryModuleDecls" ((PList (PTuple PWild (PVar "decls")))) (EVar "decls"))
(DFunDef false "entryModuleDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "entryModuleDecls") (EVar "rest")))
(DData Public "PolicyOutcome" () ((variant "PolicyAccept" (ConPos (TyCon "String") (TyCon "Sample"))) (variant "PolicyReject" (ConPos (TyCon "String")))) ())
(DData Public "Sample" () ((variant "NoSample" (ConPos (TyCon "String"))) (variant "Sample" (ConPos (TyFun (TyCon "Unit") (TyCon "String"))))) ())
(DTypeSig true "sampleRunEnv" (TyCon "String"))
(DFunDef false "sampleRunEnv" () (ELit (LString "MEDAKA_POLICY_SAMPLE")))
(DTypeSig true "samplePolicyEnv" (TyCon "String"))
(DFunDef false "samplePolicyEnv" () (ELit (LString "MEDAKA_POLICY_SAMPLE_TEXT")))
(DTypeSig true "sampleReport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "sampleReport" (PWild PWild (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild))) (EVar "out"))
(DFunDef false "sampleReport" ((PVar "target") (PVar "fnName") (PVar "ended")) (EBlock (DoLet false false (PVar "why") (EMatch (EVar "ended") (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": it ended with status "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString "")))) (EApp (EApp (EDictApp "find") (EApp (EVar "hasText") (ELit (LString "runtime error [")))) (EApp (EVar "lines") (EVar "err"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "   the sample run of '")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' on "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "sampleRequest")))) (ELit (LString " failed: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\n"))))))
(DTypeSig true "runCheckPolicy" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "PolicyAsked") (TyFun (TyCon "String") (TyCon "PolicyOutcome")))))
(DFunDef false "runCheckPolicy" ((PVar "analysis") (PVar "asked") (PVar "fnName")) (EMatch (EApp (EVar "askedPolicy") (EVar "asked")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))))) (arm (PCon "Ok" (PVar "policy")) () (EApp (EApp (EApp (EVar "policyVerdict") (EVar "policy")) (EVar "analysis")) (EVar "fnName")))))
(DTypeSig false "labelDomain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))))))
(DFunDef false "labelDomain" ((PVar "domains") (PVar "atoms") (PVar "key")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "atom")) (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "atom") "label")) (EFieldAccess (EVar "atom") "origin"))))) (EApp (EApp (EDictApp "find") (ELam ((PVar "atom")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "atom") "label") (EVar "key")) (EBinOp "==" (EApp (EVar "qualifiedLabel") (EVar "atom")) (EVar "key"))))) (EVar "atoms"))))
(DTypeSig true "unplacedKey" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "unplacedKey" ((PVar "policy") (PVar "analysis") (PVar "performed")) (EBlock (DoLet false true (PVar "placed") (ELam ((PTuple (PVar "mid") (PVar "label"))) (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "key") (PVar "decls"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "analysis") "tiEffectModules")) (EApp (EVar "Some") (EVar "mid"))) (EApp (EApp (EVar "contains") (EVar "label")) (EApp (EVar "declaredEffects") (EVar "decls")))))) (EFieldAccess (EVar "analysis") "tiModules")))) (DoLet false true (PVar "covered") (ELam ((PVar "label")) (EApp (EApp (EDictApp "find") (ELam ((PVar "a")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "label") (EVar "label")) (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EApp (EVar "Some") (EVar "label")))))) (EVar "performed")))) (DoLet false true (PVar "misread") (ELam ((PTuple (PVar "key") (PVar "home"))) (EIf (EApp (EVar "placed") (EVar "home")) (EVar "None") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EVar "key") (EVar "a")))) (EApp (EVar "covered") (EApp (EVar "snd") (EVar "home"))))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "misread")) (EApp (EVar "qualifiedKeys") (EVar "policy"))) (arm (PList) () (EVar "None")) (arm (PCons (PTuple (PVar "key") (PVar "atom")) PWild) ((GBool (EApp (EVar "isBuiltinAtom") (EVar "atom")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the policy `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` has the key `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"`, and no module of this program declares that label; `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "atom") "label"))) (ELit (LString "` is the language's own, which only the key `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "atom") "label"))) (ELit (LString "` grants, so write there what the run may do and take `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"` out"))))) (arm (PCons (PTuple (PVar "key") (PVar "atom")) PWild) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the policy `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` has the key `\""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\"`, and no module of this program declares that label, so it does not say what `\""))) (EApp (EVar "$core.display") (EApp (EVar "qualifiedLabel") (EVar "atom")))) (ELit (LString "\"` is granted; write that key, or take the other out")))))))))
(DTypeSig true "isBuiltinAtom" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "isBuiltinAtom" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "origin") (arm (PCon "OriginModule" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig true "declaredText" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyCon "String"))))
(DFunDef false "declaredText" ((PVar "policy") (PVar "refused")) (EBlock (DoLet false true (PVar "ungranted") (ELam ((PVar "a")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EVar "None")) (EBinOp "||" (EApp (EApp (EVar "contains") (EFieldAccess (EVar "a") "label")) (EFieldAccess (EVar "policy") "declared")) (EApp (EApp (EVar "contains") (EApp (EVar "qualifiedLabel") (EVar "a"))) (EFieldAccess (EVar "policy") "declared")))))) (DoExpr (EMatch (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EFieldAccess (EVar "a") "label"))) (EApp (EApp (EMethodRef "filter") (EVar "ungranted")) (EVar "refused")))) (arm (PList) () (ELit (LString ""))) (arm (PVar "named") () (EBinOp "++" (EBinOp "++" (ELit (LString "; `[package.capabilities]` names ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "named")))) (ELit (LString ", and that table states what a program needs: a policy grants under `[agent.capabilities]`"))))))))
(DTypeSig false "policyVerdict" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyCon "PolicyOutcome")))))
(DFunDef false "policyVerdict" ((PVar "policy") (PVar "analysis") (PVar "fnName")) (EBlock (DoLet false false (PVar "schemes") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiSchemes")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "fnName")) (EVar "schemes")) (EApp (EApp (EVar "hostManifest") (EVar "analysis")) (EVar "fnName"))) (arm (PTuple (PCon "Some" (PVar "fnScheme")) (PCon "Ok" (PVar "manifest"))) () (EBlock (DoLet false false (PVar "fnEffects") (EFieldAccess (EVar "manifest") "atoms")) (DoLet false false (PVar "outputs") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiOutputs")) (DoLet false false (PVar "domains") (EFieldAccess (EVar "outputs") "doEffectDomains")) (DoLet false false (PVar "granted") (EApp (EApp (EVar "decidingEntries") (EVar "domains")) (EVar "policy"))) (DoLet false false (PVar "hosts") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "goal")) (EBinOp "++" (EBinOp "++" (ELit (LString "   ")) (EApp (EVar "$core.display") (EApp (EVar "answeredWhy") (EVar "goal")))) (ELit (LString "\n"))))) (EFieldAccess (EVar "manifest") "answered")))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "manifestAllowedBy") (EVar "domains")) (EVar "manifest")) (EVar "granted")) (EApp (EApp (EApp (EVar "unplacedKey") (EVar "policy")) (EFieldAccess (EVar "analysis") "eaTarget")) (EVar "fnEffects"))) (arm (PTuple (PCon "PolicyAdmitted") (PCon "Some" (PVar "misplaced"))) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "misplaced"))) (ELit (LString "\n"))))) (arm (PTuple (PCon "PolicyAdmitted") (PCon "None")) () (EBlock (DoLet false false (PVar "effStr") (EIf (EApp (EVar "listIsEmpty") (EVar "fnEffects")) (ELit (LString "pure")) (EApp (EApp (EVar "frozenRowText") (EVar "fnEffects")) (EVar "fnEffects")))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "accepted. ")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " requires only "))) (EApp (EVar "$core.display") (EVar "effStr"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "hosts"))) (ELit (LString "")))) (DoLet false false (PVar "sample") (EIf (EApp (EVar "not") (EApp (EVar "takesAndReturnsString") (EVar "fnScheme"))) (EApp (EVar "noSampleRun") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' is not a String -> String entry")))) (EMatch (EApp (EApp (EVar "unprovidedExterns") (EVar "fnName")) (EFieldAccess (EVar "analysis") "eaTarget")) (arm (PList) () (EApp (EVar "Sample") (ELam (PWild) (EApp (EApp (EApp (EVar "runPlugin") (EVar "fnName")) (EApp (EApp (EApp (EVar "bindingGrantArity") (EVar "outputs")) (EVar "fnName")) (EVar "fnScheme"))) (EFieldAccess (EVar "analysis") "eaElab"))))) (arm (PVar "names") () (EApp (EVar "noSampleRun") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' reaches "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names"))))) (ELit (LString ", which the sample run does not provide")))))))) (DoExpr (EApp (EApp (EVar "PolicyAccept") (EVar "header")) (EVar "sample"))))) (arm (PTuple (PCon "PolicyRefused" PWild (PVar "lines")) PWild) () (EBlock (DoLet false true (PVar "admits") (ELam ((PVar "a")) (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "a")) (EApp (EVar "granted") (EVar "a"))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "refused") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "admits") (EVar "a"))))) (EVar "fnEffects"))) (DoLet false false (PVar "unknown") (EApp (EApp (EMethodRef "map") (ELam ((PVar "goal")) (EBinOp "++" (EBinOp "++" (ELit (LString "what answers `")) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`"))))) (EFieldAccess (EVar "manifest") "unanswered"))) (DoLet false false (PVar "needs") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EBinOp "++" (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "fnEffects")) (EApp (EVar "isNonEmptyL") (EVar "unknown"))) (EListLit) (EListLit (EApp (EApp (EVar "frozenRowText") (EVar "fnEffects")) (EVar "fnEffects")))) (EVar "unknown")))) (DoLet false false (PVar "chain") (EApp (EApp (EApp (EVar "effectRoute") (EFieldAccess (EVar "analysis") "eaTarget")) (EVar "fnName")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "refusedLike") (EVar "domains")) (EVar "granted"))) (EVar "refused")))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString " requires "))) (EApp (EVar "$core.display") (EVar "needs"))) (ELit (LString ". Not permitted by policy {"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "grantLabels") (EApp (EApp (EVar "labelDomain") (EVar "domains")) (EVar "fnEffects"))) (EVar "policy"))))) (ELit (LString "}"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaredText") (EVar "policy")) (EVar "refused")))) (ELit (LString "\n")))) (DoLet false false (PVar "via") (EIf (EApp (EMethodRef "isEmpty") (EVar "refused")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "   reached via: ")) (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "chain")))) (ELit (LString "\n"))))) (DoLet false true (PVar "unadmitted") (ELam ((PVar "a")) (ELam ((PVar "lib")) (EApp (EVar "not") (EApp (EVar "admits") (ERecordUpdate (EVar "a") ((fa "authority" (EApp (EVar "FrozenConst") (EApp (EVar "libraryElement") (EVar "lib"))))))))))) (DoLet false false (PVar "linked") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "remark")) (EBinOp "++" (EBinOp "++" (ELit (LString "   ")) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "\n"))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "label") (ELit (LString "FFI"))) (EApp (EVar "isHostOrigin") (EFieldAccess (EVar "a") "origin"))) (EApp (EVar "linkedRemarks") (EApp (EApp (EVar "filterList") (EApp (EVar "unadmitted") (EVar "a"))) (EFieldAccess (EVar "analysis") "eaLinked"))) (EListLit)))) (EVar "refused"))))) (DoExpr (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "header") (EVar "via")) (EVar "linked")) (EApp (EVar "stringConcat") (EVar "lines"))) (EVar "hosts")))))))))) (arm (PTuple PWild (PCon "Err" (PVar "message"))) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EVar "message")) (ELit (LString "\n"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "PolicyReject") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. no '")) (EApp (EVar "$core.display") (EVar "fnName"))) (ELit (LString "' entry found\n")))))))))
(DTypeSig false "takesAndReturnsString" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "takesAndReturnsString" ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "mono"))) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TFun" (PVar "arg") PWild (PVar "res")) () (EBinOp "&&" (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "arg"))) (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "res"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isStringCon" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isStringCon" ((PCon "TCon" (PLit (LString "String")) PWild)) (EVar "True"))
(DFunDef false "isStringCon" ((PCon "TQual" (PVar "t") PWild)) (EApp (EVar "isStringCon") (EApp (EVar "normalize") (EVar "t"))))
(DFunDef false "isStringCon" ((POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TApp" PWild PWild) (PCon "TFun" PWild PWild PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild))) (EVar "False"))
(DTypeSig false "listIsEmpty" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "listIsEmpty" ((PList)) (EVar "True"))
(DFunDef false "listIsEmpty" (PWild) (EVar "False"))
(DTypeSig false "paramToml" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "paramToml" ((PVar "p")) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EVar "s"))) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EApp (EVar "pathSpelling") (EVar "s")))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EApp (EVar "tomlQuoted") (EApp (EVar "programSpelling") (EVar "s")))) (arm (PCon "PSet" (PCon "Some" (PVar "xs"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "tomlQuoted")) (EVar "xs"))))) (ELit (LString "]")))) (arm (PCon "PProduct" (PVar "ax")) ((GBool (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "PProduct") (EVar "ax")))))) (EBinOp "++" (EBinOp "++" (ELit (LString "{ ")) (EApp (EVar "$core.display") (EApp (EVar "productTomlInline") (EVar "ax")))) (ELit (LString " }")))) (arm PWild () (ELit (LString "true")))))
(DTypeSig false "productTomlInline" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "String")))
(DFunDef false "productTomlInline" ((PVar "ax")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "axisToToml")) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isSubTop") (EApp (EVar "snd") (EVar "a")))))) (EVar "ax")))))
(DTypeSig false "axisToToml" (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyCon "String")))
(DFunDef false "axisToToml" ((PTuple (PVar "name") (PCon "PPrefix" (PCon "Some" (PVar "s"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "s")))) (ELit (LString ""))))
(DFunDef false "axisToToml" ((PTuple (PVar "name") (PCon "PSet" (PCon "Some" (PVar "xs"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "tomlQuoted")) (EVar "xs"))))) (ELit (LString "]"))))
(DFunDef false "axisToToml" ((PTuple (PVar "name") PWild)) (EBinOp "++" (EVar "name") (ELit (LString " = true"))))
(DTypeSig false "quoteTok" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quoteTok" ((PVar "s")) (EApp (EVar "escStr") (EVar "s")))
(DTypeSig true "manifestKey" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyCon "String"))))
(DFunDef false "manifestKey" ((PVar "atoms") (PVar "a")) (EIf (EApp (EApp (EVar "labelCollides") (EVar "atoms")) (EApp (EVar "atomLabel") (EVar "a"))) (EApp (EVar "qualifiedKey") (EVar "a")) (EApp (EVar "atomLabel") (EVar "a"))))
(DTypeSig false "labelCollides" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "labelCollides" ((PVar "atoms") (PVar "name")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (EVar "atomKey")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "atomLabel") (EVar "b")) (EVar "name")))) (EVar "atoms"))))) (ELit (LInt 1))))
(DTypeSig false "qualifiedKey" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "qualifiedKey" ((PVar "a")) (EApp (EVar "EP.qualifiedKey") (EVar "a")))
(DTypeSig true "unresolvedWhy" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "unresolvedWhy" ((PVar "a")) (EApp (EVar "EP.unresolvedWhy") (EVar "a")))
(DTypeSig false "joinTomlLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinTomlLines" ((PList)) (ELit (LString "")))
(DFunDef false "joinTomlLines" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "joinTomlLines") (EVar "xs")))) (ELit (LString ""))))
(DTypeSig true "runManifest" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "runManifest" ((PVar "analysis") (PVar "fnName")) (EApp (EApp (EMethodRef "map") (EVar "frozenManifestToml")) (EApp (EApp (EVar "hostManifest") (EVar "analysis")) (EVar "fnName"))))
(DTypeSig true "runTestsManifest" (TyFun (TyCon "EntryAnalysis") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "runTestsManifest" (PWild (PList)) (EApp (EVar "Ok") (ELit (LString "[package.capabilities]\n"))))
(DFunDef false "runTestsManifest" ((PVar "analysis") (PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hostManifest") (EVar "analysis")) (EVar "first"))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EApp (EVar "hostManifest") (EVar "analysis"))) (EVar "rest"))) (ELam ((PVar "others")) (EApp (EVar "Ok") (EApp (EVar "frozenManifestToml") (ERecordUpdate (EVar "held") ((fa "atoms" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "atoms") (PVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "joinAtom")) (EVar "atoms")) (EFieldAccess (EVar "m") "atoms")))) (EFieldAccess (EVar "held") "atoms")) (EVar "others"))) (fa "unanswered" (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "unanswered"))) (EBinOp "::" (EVar "held") (EVar "others"))))) (fa "answered" (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "answered"))) (EBinOp "::" (EVar "held") (EVar "others"))))))))))))))
(DTypeSig false "joinAtom" (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "FrozenAtom")))))
(DFunDef false "joinAtom" ((PList) (PVar "atom")) (EListLit (EVar "atom")))
(DFunDef false "joinAtom" ((PCons (PVar "a") (PVar "rest")) (PVar "atom")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "label") (EFieldAccess (EVar "atom") "label")) (EBinOp "==" (EApp (EVar "qualifiedLabel") (EVar "a")) (EApp (EVar "qualifiedLabel") (EVar "atom")))) (EBinOp "::" (ERecordUpdate (EVar "a") ((fa "authority" (EApp (EApp (EVar "joinedAuthority") (EFieldAccess (EVar "a") "authority")) (EFieldAccess (EVar "atom") "authority"))))) (EVar "rest")) (EIf (EBinOp "<" (EFieldAccess (EVar "atom") "label") (EFieldAccess (EVar "a") "label")) (EBinOp "::" (EVar "atom") (EBinOp "::" (EVar "a") (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "a") (EApp (EApp (EVar "joinAtom") (EVar "rest")) (EVar "atom"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "joinedAuthority" (TyFun (TyCon "FrozenAuthority") (TyFun (TyCon "FrozenAuthority") (TyCon "FrozenAuthority"))))
(DFunDef false "joinedAuthority" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "frozenConsts") (EVar "a")) (EApp (EVar "frozenConsts") (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "ps")) (PCon "Some" (PVar "qs"))) () (EMatch (EApp (EVar "dantichain") (EBinOp "++" (EVar "ps") (EVar "qs"))) (arm (PList (PVar "p")) () (EApp (EVar "FrozenConst") (EVar "p"))) (arm (PVar "all") () (EApp (EVar "FrozenJoin") (EApp (EApp (EMethodRef "map") (EVar "FrozenConst")) (EDictApp "all")))))) (arm PWild () (EApp (EVar "FrozenJoin") (EListLit (EVar "a") (EVar "b"))))))
(DTypeSig false "hostManifest" (TyFun (TyCon "EntryAnalysis") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "CapabilityManifest")))))
(DFunDef false "hostManifest" ((PVar "analysis") (PVar "name")) (EBlock (DoLet false false (PVar "outputs") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiOutputs")) (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "r") "entry") "binding") (EVar "name")))) (EFieldAccess (EVar "outputs") "doManifestRequests"))) (DoLet false false (PVar "executed") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EApp (EVar "isExecuted") (EFieldAccess (EVar "r") "protocol")))) (EVar "named"))) (DoLet false false (PVar "selected") (EIf (EBinOp "&&" (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "executed")))) (EVar "executed") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "isExecuted") (EFieldAccess (EVar "r") "protocol"))))) (EVar "named")))) (DoExpr (EMatch (EVar "selected") (arm (PList (PVar "request")) () (EMatch (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EVar "outputs") "doManifestRequests")) (EFieldAccess (EVar "outputs") "doManifests")) (arm (PCon "Published" (PVar "manifest")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "withLinked") (EApp (EApp (EVar "dtopIn") (EFieldAccess (EVar "outputs") "doEffectDomains")) (EApp (EApp (EVar "EffLabel") (ELit (LString "FFI"))) (EVar "OriginBuiltin")))) (EFieldAccess (EVar "analysis") "eaLinked")) (EVar "manifest")))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "missing checked manifest for '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'"))))))) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' entry requested"))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous checked manifest for '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))))
(DTypeSig false "withLinked" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "LinkedLibrary")) (TyFun (TyCon "CapabilityManifest") (TyCon "CapabilityManifest")))))
(DFunDef false "withLinked" (PWild (PList) (PVar "manifest")) (EVar "manifest"))
(DFunDef false "withLinked" ((PVar "top") (PVar "linked") (PVar "manifest")) (EBlock (DoLet false false (PVar "elements") (EApp (EApp (EMethodRef "map") (EVar "libraryElement")) (EVar "linked"))) (DoLet false true (PVar "hostFfi") (ELam ((PVar "a")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "label") (ELit (LString "FFI"))) (EApp (EVar "isHostOrigin") (EFieldAccess (EVar "a") "origin"))))) (DoLet false false (PVar "atoms") (EIf (EApp (EApp (EVar "anyList") (EVar "hostFfi")) (EFieldAccess (EVar "manifest") "atoms")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EIf (EApp (EVar "hostFfi") (EVar "a")) (ERecordUpdate (EVar "a") ((fa "authority" (EApp (EApp (EVar "linkedInto") (EFieldAccess (EVar "a") "authority")) (EVar "elements"))))) (EVar "a")))) (EFieldAccess (EVar "manifest") "atoms")) (EApp (EApp (EVar "insertByLabel") (ERecordCreate "FrozenAtom" ((fa "label" (ELit (LString "FFI"))) (fa "origin" (EVar "OriginBuiltin")) (fa "domainTop" (EVar "top")) (fa "authority" (EApp (EVar "FrozenJoin") (EApp (EApp (EMethodRef "map") (EVar "FrozenConst")) (EVar "elements"))))))) (EFieldAccess (EVar "manifest") "atoms")))) (DoExpr (ERecordUpdate (EVar "manifest") ((fa "atoms" (EVar "atoms")))))))
(DTypeSig true "linkedRemarks" (TyFun (TyApp (TyCon "List") (TyCon "LinkedLibrary")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "linkedRemarks" ((PVar "linked")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "lib")) (EBlock (DoLet false false (PVar "found") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "llDir") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ", looked for in `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llDir"))) (ELit (LString "` first"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`FFI")) (EApp (EVar "$core.display") (EApp (EVar "drender") (EApp (EVar "libraryElement") (EVar "lib"))))) (ELit (LString "` is the C library `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llName"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ", which "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "llLine")))) (ELit (LString " has the program linked with; a linked library can run code when the program is loaded, before `main` and before the kernel holds a built binary to anything"))))))) (EVar "linked")))
(DTypeSig false "libraryElement" (TyFun (TyCon "LinkedLibrary") (TyCon "Param")))
(DFunDef false "libraryElement" ((PVar "lib")) (EApp (EVar "PPrefix") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "c/")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llName"))) (ELit (LString ""))))))
(DTypeSig false "isHostOrigin" (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))
(DFunDef false "isHostOrigin" ((PCon "OriginBuiltin")) (EVar "True"))
(DFunDef false "isHostOrigin" (PWild) (EVar "False"))
(DTypeSig false "insertByLabel" (TyFun (TyCon "FrozenAtom") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "FrozenAtom")))))
(DFunDef false "insertByLabel" ((PVar "atom") (PList)) (EListLit (EVar "atom")))
(DFunDef false "insertByLabel" ((PVar "atom") (PCons (PVar "a") (PVar "rest"))) (EIf (EBinOp "<" (EFieldAccess (EVar "atom") "label") (EFieldAccess (EVar "a") "label")) (EBinOp "::" (EVar "atom") (EBinOp "::" (EVar "a") (EVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EApp (EVar "insertByLabel") (EVar "atom")) (EVar "rest")))))
(DTypeSig false "linkedInto" (TyFun (TyCon "FrozenAuthority") (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyCon "FrozenAuthority"))))
(DFunDef false "linkedInto" ((PVar "held") (PVar "elements")) (EMatch (EApp (EVar "frozenConsts") (EVar "held")) (arm (PCon "None") () (EVar "held")) (arm (PCon "Some" (PVar "ps")) () (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "dsub") (EVar "e"))) (EVar "ps"))))) (EVar "elements")) (arm (PList) () (EVar "held")) (arm (PVar "more") () (EApp (EVar "FrozenJoin") (EApp (EApp (EMethodRef "map") (EVar "FrozenConst")) (EBinOp "++" (EVar "ps") (EVar "more")))))))))
(DTypeSig false "isExecuted" (TyFun (TyCon "InvocationProtocol") (TyCon "Bool")))
(DFunDef false "isExecuted" ((PCon "ExecutedMain")) (EVar "True"))
(DFunDef false "isExecuted" ((PCon "HostInvocation")) (EVar "False"))
(DTypeSig false "frozenManifestToml" (TyFun (TyCon "CapabilityManifest") (TyCon "String")))
(DFunDef false "frozenManifestToml" ((PVar "manifest")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EMethodRef "fold") (EVar "indexFrozenLabel")) (EVar "Map.empty")) (EFieldAccess (EVar "manifest") "atoms"))) (DoLet false false (PVar "grants") (EApp (EVar "joinTomlLines") (EApp (EApp (EMethodRef "map") (EApp (EVar "frozenAtomToml") (EApp (EApp (EVar "frozenKey") (EVar "labels")) (EApp (EVar "keyedByModule") (EVar "manifest"))))) (EFieldAccess (EVar "manifest") "atoms")))) (DoLet false false (PVar "remarks") (EApp (EVar "stringConcat") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "unansweredRemark")) (EFieldAccess (EVar "manifest") "unanswered")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "goal")) (EBinOp "++" (EBinOp "++" (ELit (LString "# open: ")) (EApp (EVar "$core.display") (EApp (EVar "answeredWhy") (EVar "goal")))) (ELit (LString "\n"))))) (EFieldAccess (EVar "manifest") "answered"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[package.capabilities]\n")) (EApp (EVar "$core.display") (EVar "grants"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "remarks"))) (ELit (LString ""))))))
(DTypeSig false "unansweredRemark" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unansweredRemark" ((PVar "goal")) (EBinOp "++" (EBinOp "++" (ELit (LString "# unresolved: ")) (EApp (EVar "$core.display") (EApp (EVar "unansweredWhy") (EVar "goal")))) (ELit (LString "\n"))))
(DTypeSig false "frozenKey" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "Bool")) (TyFun (TyCon "FrozenAtom") (TyCon "String")))))
(DFunDef false "frozenKey" ((PVar "labels") (PVar "apart") (PVar "a")) (EBlock (DoLet false false (PVar "shared") (EApp (EVar "snd") (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "")) (EVar "False"))) (EApp (EApp (EVar "FV.get") (EFieldAccess (EVar "a") "label")) (EVar "labels"))))) (DoLet false false (PVar "key") (EIf (EBinOp "||" (EVar "shared") (EApp (EVar "apart") (EVar "a"))) (EApp (EVar "qualifiedLabel") (EVar "a")) (EFieldAccess (EVar "a") "label"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (EFieldAccess (EVar "a") "label")) (EVar "key") (EApp (EVar "tomlQuoted") (EVar "key"))))))
(DTypeSig false "keyedByModule" (TyFun (TyCon "CapabilityManifest") (TyFun (TyCon "FrozenAtom") (TyCon "Bool"))))
(DFunDef false "keyedByModule" ((PVar "manifest") (PVar "a")) (EBinOp "&&" (EApp (EVar "isExecuted") (EFieldAccess (EFieldAccess (EVar "manifest") "request") "protocol")) (EApp (EVar "borrowsHostName") (EVar "a"))))
(DTypeSig false "borrowsHostName" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "borrowsHostName" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "origin") (arm (PCon "OriginModule" PWild) () (EApp (EVar "isGatedLabel") (EFieldAccess (EVar "a") "label"))) (arm PWild () (EVar "False"))))
(DData Public "GrantLine" () ((variant "GrantLine" (ConNamed (field "granted" (TyCon "FrozenAtom")) (field "key" (TyCon "String")) (field "line" (TyCon "String"))))) ())
(DTypeSig true "capabilityGrants" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "GrantLine"))))))
(DFunDef false "capabilityGrants" ((PVar "apart") (PVar "atoms") (PVar "wanted")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EMethodRef "fold") (EVar "indexFrozenLabel")) (EVar "Map.empty")) (EVar "atoms"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "frozenKey") (EVar "labels")) (ELam ((PVar "a")) (EBinOp "||" (EApp (EVar "apart") (EVar "a")) (EApp (EVar "borrowsHostName") (EVar "a")))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ERecordCreate "GrantLine" ((fa "granted" (EVar "a")) (fa "key" (EApp (EVar "key") (EVar "a"))) (fa "line" (EApp (EVar "fst") (EApp (EApp (EVar "frozenAtomGrant") (EVar "key")) (EVar "a")))))))) (EVar "wanted")))))
(DTypeSig false "indexFrozenLabel" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyCon "FrozenAtom") (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "indexFrozenLabel" ((PVar "labels") (PVar "atom")) (EBlock (DoLet false false (PVar "origin") (EApp (EVar "frozenOrigin") (EFieldAccess (EVar "atom") "origin"))) (DoLet false false (PTuple (PVar "first") (PVar "collision")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "origin") (EVar "False"))) (EApp (EApp (EVar "FV.get") (EFieldAccess (EVar "atom") "label")) (EVar "labels")))) (DoExpr (EApp (EApp (EApp (EVar "FV.insert") (EFieldAccess (EVar "atom") "label")) (ETuple (EVar "first") (EBinOp "||" (EVar "collision") (EBinOp "/=" (EVar "first") (EVar "origin"))))) (EVar "labels")))))
(DTypeSig false "frozenOrigin" (TyFun (TyCon "TyConOrigin") (TyCon "String")))
(DFunDef false "frozenOrigin" ((PCon "OriginModule" (PVar "mid"))) (EBinOp "++" (ELit (LString "module:")) (EVar "mid")))
(DFunDef false "frozenOrigin" ((PCon "OriginBuiltin")) (ELit (LString "builtin")))
(DFunDef false "frozenOrigin" ((PCon "OriginUnresolved")) (ELit (LString "unresolved")))
(DTypeSig false "frozenAtomToml" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "String")) (TyFun (TyCon "FrozenAtom") (TyCon "String"))))
(DFunDef false "frozenAtomToml" ((PVar "key") (PVar "a")) (EMatch (EApp (EApp (EVar "frozenAtomGrant") (EVar "key")) (EVar "a")) (arm (PTuple (PVar "line") (PList)) () (EVar "line")) (arm (PTuple (PVar "line") (PVar "vars")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "  # unresolved: "))) (EApp (EVar "$core.display") (EApp (EVar "frozenVariablesWhy") (EVar "vars")))) (ELit (LString ""))))))
(DTypeSig false "frozenAtomGrant" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "String")) (TyFun (TyCon "FrozenAtom") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "FrozenVariable"))))))
(DFunDef false "frozenAtomGrant" ((PVar "key") (PVar "a")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "key") (EVar "a"))) (DoExpr (EMatch (EApp (EVar "frozenConsts") (EFieldAccess (EVar "a") "authority")) (arm (PCon "Some" (PVar "ps")) ((GBool (EApp (EApp (EVar "anyList") (EVar "pathClimbs")) (EVar "ps")))) (ETuple (EBinOp "++" (EVar "label") (ELit (LString " = true"))) (EListLit))) (arm (PCon "Some" (PList (PVar "p"))) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "paramToml") (EVar "p")))) (ELit (LString ""))) (EListLit))) (arm (PCon "Some" (PAs "ps" (PCons PWild (PCons PWild PWild)))) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "paramToml")) (EVar "ps"))))) (ELit (LString "]"))) (EListLit))) (arm PWild () (ETuple (EBinOp "++" (EVar "label") (ELit (LString " = true"))) (EApp (EVar "FV.values") (EApp (EApp (EVar "frozenVars") (EFieldAccess (EVar "a") "authority")) (EVar "Map.empty")))))))))
(DTypeSig false "frozenConsts" (TyFun (TyCon "FrozenAuthority") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "frozenConsts" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "Some") (EListLit (EVar "p"))))
(DFunDef false "frozenConsts" ((PCon "FrozenJoin" (PVar "members"))) (EApp (EApp (EMethodRef "map") (EApp (EDictApp "flatMap") (EVar "identity"))) (EApp (EVar "frozenConstantMembers") (EVar "members"))))
(DFunDef false "frozenConsts" (PWild) (EVar "None"))
(DTypeSig false "frozenConstantMembers" (TyFun (TyApp (TyCon "List") (TyCon "FrozenAuthority")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Param"))))))
(DFunDef false "frozenConstantMembers" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "frozenConstantMembers" ((PCons (PVar "member") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "frozenConsts") (EVar "member"))) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "frozenConstantMembers") (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Some") (EBinOp "::" (EVar "ps") (EVar "more"))))))))
(DTypeSig false "frozenVarName" (TyFun (TyCon "FrozenVariable") (TyCon "String")))
(DFunDef false "frozenVarName" ((PVar "v")) (EApp (EApp (EVar "optionOr") (EBinOp "++" (ELit (LString "k")) (EApp (EVar "intToString") (EFieldAccess (EVar "v") "localId")))) (EFieldAccess (EVar "v") "sourceName")))
(DTypeSig false "frozenVars" (TyFun (TyCon "FrozenAuthority") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "FrozenVariable")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "FrozenVariable")))))
(DFunDef false "frozenVars" ((PCon "FrozenVar" (PVar "v")) (PVar "vars")) (EApp (EApp (EApp (EVar "FV.insert") (EFieldAccess (EVar "v") "localId")) (EVar "v")) (EVar "vars")))
(DFunDef false "frozenVars" ((PCon "FrozenJoin" (PVar "members")) (PVar "vars")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "frozenVars") (EVar "a")) (EVar "acc")))) (EVar "vars")) (EVar "members")))
(DFunDef false "frozenVars" ((PCon "FrozenProduct" (PVar "axes")) (PVar "vars")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "frozenVars") (EApp (EVar "snd") (EVar "a"))) (EVar "acc")))) (EVar "vars")) (EVar "axes")))
(DFunDef false "frozenVars" ((PCon "FrozenConst" PWild) (PVar "vars")) (EVar "vars"))
(DTypeSig false "frozenVariablesWhy" (TyFun (TyApp (TyCon "List") (TyCon "FrozenVariable")) (TyCon "String")))
(DFunDef false "frozenVariablesWhy" ((PVar "vars")) (EMatch (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "frozenVarName") (EVar "v"))) (ELit (LString "`"))))) (EVar "vars")) (arm (PList (PVar "one")) () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variable ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "")))) (arm (PVar "names") () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variables ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))))
(DTypeSig true "frozenAtomText" (TyFun (TyCon "FrozenAtom") (TyCon "String")))
(DFunDef false "frozenAtomText" ((PVar "atom")) (EApp (EApp (EVar "labelledAtomText") (EFieldAccess (EVar "atom") "label")) (EVar "atom")))
(DTypeSig false "labelledAtomText" (TyFun (TyCon "String") (TyFun (TyCon "FrozenAtom") (TyCon "String"))))
(DFunDef false "labelledAtomText" ((PVar "label") (PVar "atom")) (EMatch (EFieldAccess (EVar "atom") "authority") (arm (PCon "FrozenJoin" (PList)) () (EBinOp "++" (EVar "label") (ELit (LString " {}")))) (arm (PCon "FrozenJoin" (PVar "members")) () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EVar "label") (EApp (EVar "frozenAuthorityText") (EVar "a"))))) (EVar "members")))) (arm (PVar "authority") () (EBinOp "++" (EVar "label") (EApp (EVar "frozenAuthorityText") (EVar "authority"))))))
(DTypeSig true "frozenRowText" (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyCon "String"))))
(DFunDef false "frozenRowText" ((PVar "row") (PVar "shown")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EApp (EMethodRef "fold") (EVar "indexFrozenLabel")) (EVar "Map.empty")) (EVar "row"))) (DoLet false true (PVar "text") (ELam ((PVar "a")) (EBlock (DoLet false false (PVar "isShared") (EApp (EVar "snd") (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "")) (EVar "False"))) (EApp (EApp (EVar "FV.get") (EFieldAccess (EVar "a") "label")) (EVar "labels"))))) (DoExpr (EApp (EApp (EVar "labelledAtomText") (EIf (EVar "isShared") (EApp (EVar "qualifiedLabel") (EVar "a")) (EFieldAccess (EVar "a") "label"))) (EVar "a")))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "text")) (EVar "shown"))))) (ELit (LString ">"))))))
(DTypeSig false "frozenAuthorityText" (TyFun (TyCon "FrozenAuthority") (TyCon "String")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "drender") (EVar "p")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenVar" (PVar "v"))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "frozenVarName") (EVar "v"))))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenJoin" (PList))) (ELit (LString " {}")))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenJoin" (PVar "members"))) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EApp (EVar "trimLeft") (EApp (EVar "frozenAuthorityText") (EVar "a"))))) (EVar "members")))) (ELit (LString ")"))))
(DFunDef false "frozenAuthorityText" ((PCon "FrozenProduct" (PVar "axes"))) (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "frozenAxisText") (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "a")) (EMatch (EApp (EVar "snd") (EVar "a")) (arm (PCon "FrozenConst" (PVar "p")) () (EApp (EVar "not") (EApp (EVar "isSubTop") (EVar "p")))) (arm PWild () (EVar "True"))))) (EVar "axes"))))))
(DTypeSig false "frozenAxisText" (TyFun (TyCon "FrozenAuthority") (TyCon "String")))
(DFunDef false "frozenAxisText" ((PCon "FrozenConst" (PVar "p"))) (EApp (EVar "renderAxisVal") (EVar "p")))
(DFunDef false "frozenAxisText" ((PCon "FrozenVar" (PVar "v"))) (EApp (EVar "frozenVarName") (EVar "v")))
(DFunDef false "frozenAxisText" ((PCon "FrozenJoin" (PList))) (ELit (LString "{}")))
(DFunDef false "frozenAxisText" ((PCon "FrozenJoin" (PVar "members"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EMethodRef "map") (EVar "frozenAxisText")) (EVar "members")))) (ELit (LString ")"))))
(DFunDef false "frozenAxisText" ((PVar "authority")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "trimLeft") (EApp (EVar "frozenAuthorityText") (EVar "authority")))) (ELit (LString ")"))))
(DTypeSig true "checkPolicyHelpText" (TyCon "String"))
(DFunDef false "checkPolicyHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka check-policy — Check a plugin's inferred effects against an allow-list\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name] [--target <profile>]\n")) (ELit (LString "\n")) (ELit (LString "  --allow L1,L2,...  effect labels the plugin is permitted to use, each\n")) (ELit (LString "                     granted whole (default: Cache,Log)\n")) (ELit (LString "  --policy FILE      the policy file the plugin must fit, as `medaka run\n")) (ELit (LString "                     --policy` reads it; a grant with a value goes here\n")) (ELit (LString "  --fn name          the function whose inferred effect row is checked\n")) (ELit (LString "                     (default: transform)\n")) (ELit (LString "  --target <name>    the target profile whose labels a written `IO` stands\n")) (ELit (LString "                     for (default: [target] in medaka.toml, else every\n")) (ELit (LString "                     label)\n")) (ELit (LString "\n")) (ELit (LString "Prints an accept/reject header; on accept, also runs the plugin on a\n")) (ELit (LString "sample request, unless the plugin reaches a function the sample run does\n")) (ELit (LString "not provide. Exit 0 on accept, 1 on reject. A plugin that fails on the\n")) (ELit (LString "sample is still accepted: one line after the header gives its error.\n")))))
(DTypeSig true "manifestHelpText" (TyCon "String"))
(DFunDef false "manifestHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka manifest — Emit a module's verified capability manifest as TOML\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka manifest <file.mdk> [--fn name | --tests] [--target <profile>]\n")) (ELit (LString "\n")) (ELit (LString "  --fn name        the function whose inferred effect row is emitted\n")) (ELit (LString "                   (default: main)\n")) (ELit (LString "  --tests          what the file's own `test` blocks, properties and\n")) (ELit (LString "                   doctest examples perform between them, in place of a\n")) (ELit (LString "                   function: what `medaka test <file.mdk>` runs of the\n")) (ELit (LString "                   file's code.  Nothing is run.  An imported module's\n")) (ELit (LString "                   tests are not the file's\n")) (ELit (LString "  --target <name>  the target profile whose labels a written `IO` stands\n")) (ELit (LString "                   for (default: [target] in medaka.toml, else every label)\n")) (ELit (LString "\n")) (ELit (LString "Prints a [package.capabilities] TOML block: one entry per effect label\n")) (ELit (LString "in the function's inferred effect row (a prefix-param becomes a string\n")) (ELit (LString "value; a Unit/top param becomes `true`).\n")))))
