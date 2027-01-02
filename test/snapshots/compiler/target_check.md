# META
source_lines=1399
stages=DESUGAR,MARK
# SOURCE
import types.tc_drive.{DriveOutputs(..)}
import support.diag_codes.{DiagCode(..)}
import types.capability_manifest.{
  CapabilityManifest(..), ManifestRequest(..), ManifestLookup(..),
  InvocationProtocol(..), FrozenAtom(..), FrozenAuthority(..), lookupManifest
}
import types.capability_policy.{
  Permit(..), manifestAllowed, manifestAllowedBy, permitAmong, qualifiedLabel
}
import types.effect_domain.{setCardCap}
import driver.main_autoprint.{mainEntryKey}
import tools.check_policy.{
  GrantLine(..), capabilityGrants, frozenAtomText, frozenRowText, isBuiltinAtom,
  policyLabels, unplacedKey
}
import tools.run_policy.{
  RunPolicy(..), decidingEntries, entryCount, policyEntries, policyKey
}
-- compiler/tools/target_check.mdk — does a program fit a target profile?
-- Three rules.  The entry's invocation summary, cut to the labels a profile
-- gates, is judged by the same subsumption `check-policy` uses, and a refusal
-- becomes one located `T-TARGET-CAPABILITY` diagnostic.  Every user extern
-- the program reaches must be bound for the host the profile calls foreign
-- code through, else it is a `T-TARGET-NO-BINDING` diagnostic located at the
-- declaration, and must not return an `Array Int`, which no target can receive
-- (`T-FFI-NONCROSSABLE`).  And every built-in the program reaches must be provided by the
-- profile, by its column of the extern catalog and by its host, else it is a `T-TARGET-NOT-PROVIDED`
-- diagnostic located at the binding that names it.
import backend.emit_target.{Backend(..), profileColumn}
import frontend.ast.{
  Decl(..),
  EffAtomTy(..),
  EffParamTy(..),
  ExternBind(..),
  ExternDecl(..),
  LetBind(..),
  Loc(..),
  Ns(..),
  Ty(..),
  TyConOrigin(..),
  bareDecl,
  externBindings,
  letBindName,
}
import frontend.marker.{declRefs}
import frontend.name_scope.{declaredNames}
import backend.core_validate.{unprovidedOn, isUnprovidedOn}
import backend.extern_catalog.{
  GapKind(..), gapKindName, needsProcess, policyHeld, vmBound
}
import types.target_profile.{
  HostRuns(..),
  TargetProfile,
  writesLoader,
  buildable,
  lookupProfile,
  profileName,
  profileNames,
  profileGrants,
  profileBindingHost,
  profileHostRuns,
  isGatedLabel,
  ioJoinGrants,
  runProfile,
  selectedProfile,
}
import ir.core_ir.{CProgram(..), DeclFacts(..)}
import ir.extern_types.{ExternDeclFact(..), ExternUse(..)}
import ir.extern_uses.{collectExternUses}
import types.extern_source.{ExternBindingKind(..)}
import ir.dce.{
  ReachRoots(..), declaresBuiltins, reachedExternChains, reachedExternRoutes,
  runtimeUnit
}
import types.effect_rows.{Atom}
import types.effect_policy.{PolicyVerdict(..), ofLabel, refusedLike}
import types.repr.{Scheme}
import types.typecheck.{checkedFfiExternTypeNames}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey, omLookup}
import support.symbol_encoding.{encodePair}
import tools.check_policy.{TargetInputs(..), declaredText, effectRoute}
import driver.diagnostic_value.{FileDiags(..), Diag(..), Severity(..), mkDiag}
import driver.diag_text.{
  ppDiagCliLines, ppDiagCliOfFile, readFileSafe, srcLinesArr
}
import driver.diag_json.{cjFoldIntoFile}
import support.util.{
  isNonEmptyL,
  lookupAssoc,
  joinWith,
  dedup,
  dedupBy,
  contains,
  anyList,
  initList,
}
import string.{endsWith, startsWith, trim}
import list.{unique}
import driver.entry_file.{stdinEntry}
import list.{lookup, last, partition}

targetCapabilityCode : DiagCode
targetCapabilityCode = TTargetCapability

targetNoBindingCode : DiagCode
targetNoBindingCode = TTargetNoBinding

targetNotProvidedCode : DiagCode
targetNotProvidedCode = TTargetNotProvided

runPolicyCode : DiagCode
runPolicyCode = TRunPolicy

-- What a run is held to: its profile, the policy it was started under,
-- whether its engine is the VM, which starts the built-ins a policy
-- admits (`policyHeld`); the tree evaluator binds none of them; and whose run
-- it is.
public export data RunTerms = RunTerms {
  profile : TargetProfile,
  policy : Option RunPolicy,
  vm : Bool,
  asker : RunAsker,
}

-- Whose program a run evaluates: the one `medaka run` was given, or a probe
-- `medaka test` generated around a file's tests.  A probe's `main` and test
-- bindings are no code of the user's, so its refusal names neither and
-- advises what the test verb can do.
public export data RunAsker = RunVerb | TestVerb

-- A check or a build is held to its profile alone.  [asker] says whether the
-- program built is the user's or a probe of `medaka test`.
export
profileAlone : RunAsker -> TargetProfile -> RunTerms
profileAlone asker profile =
  RunTerms { profile = profile, policy = None, vm = True, asker = asker }

-- The refusals of the program whose entry file is `file`; `[]` admits it.
-- `paths` maps each module to its file, where a refused extern is located.  A
-- program with no `main` of its own has no entry to judge, and that is a
-- refusal too.  A reached extern with no binding for the profile's host is the
-- verdict, one diagnostic per declaration; the entry's capability refusal is
-- reported only when no declaration is refused.  The two meet on `FFI`, which
-- `eval/run` alone withholds, so the declaration names the cause where the
-- entry's row would only name the label.  A reached built-in the profile does
-- not provide is judged only when the capability rule admits the entry: a
-- withheld label already names why the built-in cannot run there.
export
targetRefusal : TargetProfile ->
  String ->
  List (String, String) ->
  TargetInputs ->
  List Diag
targetRefusal profile = runRefusal (profileAlone RunVerb profile)

-- `targetRefusal` for a run held to `terms`.  A policy is judged once
-- the profile's capability rule admits the entry, and a policy that refuses
-- it is the verdict: no built-in is judged for a program that will not start.
-- A policy that admits it admits the built-ins held for one (`policyHeld`),
-- on an engine that starts them.
export
runRefusal : RunTerms ->
  String ->
  List (String, String) ->
  TargetInputs ->
  List Diag
runRefusal terms file paths analysis =
  -- An interface method named `main` has a scheme and is no entry.
  let entry =
    if any (== "main") (declaredNames NsValue analysis.tiEntryDecls) then
      lookupAssoc "main" analysis.tiSchemes
    else
      None
  match entry
    None => [missingEntryDiag terms.profile file]
    Some sch =>
      let bound = bindingRefusals terms paths analysis
      match capabilityRefusal terms.profile analysis sch
        Some d => match bound
          [] => [d]
          ds => ds
        None => match policyRefusal terms analysis
          Some d => bound ++ [d]
          None => bound ++ builtinRefusals terms file paths analysis

-- The file a target refusal is located in: a refused extern's module, else
-- the entry.
export
targetDiagFile : String -> Diag -> String
targetDiagFile entry (Diag _ _ _ (Some (Loc f _ _ _ _)) _ _ _) =
  if f == "" then entry else f
targetDiagFile entry _ = entry

-- One refusal as the verbs print it, against the source of its file.  A
-- refusal with no position is about the entry, so it names the entry.
export
ppTargetDiag : String -> String -> Diag -> <IO> String
ppTargetDiag entry entrySrc d =
  if unlocated d then
    ppDiagCliOfFile entry d
  else
    let file = targetDiagFile entry d
    let src = if file == entry then entrySrc else readFileSafe file
    ppDiagCliLines (srcLinesArr src) file d

unlocated : Diag -> Bool
unlocated (Diag _ _ _ None _ _ _) = True
unlocated _ = False

-- The refusals folded into a JSON report's per-file diagnostics: each into its
-- file's, or into a new entry for a file the report has none for.
export
foldTargetDiags : String ->
  String ->
  List Diag ->
  List FileDiags ->
  <IO> List FileDiags
foldTargetDiags entry entrySrc xs0 files0 = go xs0 files0
  where
    go [] files = files
    go (d :: ds) files =
      let file = targetDiagFile entry d
      let folded =
        if anyList (other => other.path == file) files then
          cjFoldIntoFile file [d] files
        else
          let src = if file == entry then entrySrc else readFileSafe file
          files ++ [FileDiags { path = file, source = src, diags = [d] }]
      go ds folded

-- The entry's refusal, or `None` when `main` performs nothing the profile
-- withholds.  The entry judged is the one the drivers run: a value `main` they
-- print performs what the `println` applied to it performs.
capabilityRefusal : TargetProfile -> TargetInputs -> Scheme -> Option Diag
capabilityRefusal profile analysis _sch =
  let request = ManifestRequest {
    entry = mainEntryKey analysis.tiModules,
    protocol = ExecutedMain,
  }
  match (lookupManifest
    request
    analysis.tiOutputs.doManifestRequests
    analysis.tiOutputs.doManifests)
    Published manifest => manifestCapabilityRefusal profile analysis manifest
    _ =>
      Some
        (mkDiag
          SevError
          targetCapabilityCode
          "missing checked ExecutedMain manifest"
          (entryLoc analysis.tiEntryDecls))

manifestCapabilityRefusal : TargetProfile ->
  TargetInputs ->
  CapabilityManifest ->
  Option Diag
manifestCapabilityRefusal profile analysis manifest =
  let summary = manifest.atoms
  let atoms = filter isGatedAtom summary
  match (manifestAllowed
    analysis.tiOutputs.doEffectDomains
    { manifest | atoms = atoms }
    (profileGrants profile))
    PolicyAdmitted => None
    PolicyRefused labels lines =>
      Some (refusalDiag profile analysis atoms (dedup labels) lines)

-- ── the policy rule ─────────────────────────────────────────────────────────
-- Everything the entry performs, a label of the program's own included, must
-- be granted by the policy the run was started under.  The demand is the
-- entry's checked manifest, the one the capability rule read, and the
-- comparison is `check-policy`'s.
policyRefusal : RunTerms -> TargetInputs -> Option Diag
policyRefusal terms analysis = do
  policy <- terms.policy
  let request = ManifestRequest {
    entry = mainEntryKey analysis.tiModules,
    protocol = ExecutedMain,
  }
  match (lookupManifest
    request
    analysis.tiOutputs.doManifestRequests
    analysis.tiOutputs.doManifests)
    Published manifest =>
      let domains = analysis.tiOutputs.doEffectDomains
      let granted = decidingEntries domains policy
      let held = { manifest |
        atoms = filter (isHeld terms.asker policy) manifest.atoms,
      }
      let admits a = match permitAmong domains a (granted a)
        Permitted => True
        _ => False
      match manifestAllowedBy domains held granted
        PolicyAdmitted =>
          map
            (message =>
              mkDiag
                SevError
                runPolicyCode
                message
                (entryLoc analysis.tiEntryDecls))
            (unplacedKey policy analysis held.atoms)
        PolicyRefused _ lines =>
          Some
            (policyDiag
              terms.asker
              policy
              analysis
              manifest.atoms
              (filterMap (refusedPart admits) held.atoms)
              lines)
    _ =>
      Some
        (mkDiag
          SevError
          runPolicyCode
          "missing checked ExecutedMain manifest"
          (entryLoc analysis.tiEntryDecls))

-- What of [atom] the policy does not admit, if anything.  A join is admitted
-- when each of its members is, so of a refused join only the members that
-- are refused are named.
refusedPart : (FrozenAtom -> Bool) -> FrozenAtom -> Option FrozenAtom
refusedPart admits atom =
  if admits atom then
    None
  else match atom.authority
    FrozenJoin members =>
      match filter (m => not (admits { atom | authority = m })) members
        [] => Some atom
        [one] => Some ({ atom | authority = one })
        refused => Some ({ atom | authority = FrozenJoin refused })
    _ => Some atom

-- The lines a policy for a test file writes under `[agent.capabilities]`: one
-- for each effect its tests perform beyond what the verb grants, as `medaka
-- manifest` writes it.  Empty when the file's manifest is not at hand.
testPolicyLines : TargetInputs -> List String
testPolicyLines analysis =
  let request = ManifestRequest {
    entry = mainEntryKey analysis.tiModules,
    protocol = ExecutedMain,
  }
  match (lookupManifest
    request
    analysis.tiOutputs.doManifestRequests
    analysis.tiOutputs.doManifests)
    Published manifest =>
      let wanted = filter (a => not (isHarnessAtom a)) manifest.atoms
      dedup
        (map
          (g => g.line)
          (capabilityGrants (_ => False) manifest.atoms wanted))
    _ => []

-- Whether the policy judges [atom].  A probe of `medaka test` writes
-- the report to standard output, marks on standard error where each test
-- starts, and draws the cases of a property, which are the verb's doing and
-- not a test's.  A label the policy grants itself is held to that grant, and a
-- label of the program's own is no effect of the verb's.
isHeld : RunAsker -> RunPolicy -> FrozenAtom -> Bool
isHeld RunVerb _ _ = True
isHeld TestVerb policy atom =
  not (isHarnessAtom atom) || contains atom.label (map fst policy.grants)

isHarnessAtom : FrozenAtom -> Bool
isHarnessAtom a =
  isBuiltinAtom a && contains a.label ["Stdout", "Stderr", "Rand"]

policyDiag : RunAsker ->
  RunPolicy ->
  TargetInputs ->
  List FrozenAtom ->
  List FrozenAtom ->
  List String ->
  Diag
policyDiag TestVerb policy analysis atoms refused lines =
  let chain =
    ownSteps (chainTo analysis (refusedByPolicy policy analysis) refused)
  let route = match chain
    [] => ""
    _ => " via `\{joinWith " → " chain}`"
  let detail = stringConcat (map (l => "; " ++ trim l) lines)
  withHelp
    (grantHelp policy analysis atoms refused)
    (mkDiag
      SevError
      runPolicyCode
      "a test performs \{frozenRowText atoms refused}\{route}, which the policy `\{policy.file}` does not grant; \{grantedText policy refused}\{declaredText policy refused}\{detail}"
      None)
policyDiag RunVerb policy analysis atoms refused lines =
  let chain = chainTo analysis (refusedByPolicy policy analysis) refused
  let route = match chain
    _ :: _ :: _ => " via `\{joinWith " → " chain}`"
    _ => ""
  let detail = stringConcat (map (l => "; " ++ trim l) lines)
  let printed = match analysis.tiAutoPrintCall
    Some _ =>
      "; `main` is a value other than `Unit`, so it is printed with `println`"
    None => ""
  withHelp
    (grantHelp policy analysis atoms refused)
    (mkDiag
      SevError
      runPolicyCode
      "`main` performs \{frozenRowText atoms refused}\{route}, which the policy `\{policy.file}` does not grant; \{grantedText policy refused}\{declaredText policy refused}\{detail}\{printed}"
      (entryLoc analysis.tiEntryDecls))

-- The route from `main` to [refused]; [wanted] says what a callee on the way to an
-- atom performs.
chainTo : TargetInputs ->
  (FrozenAtom -> Atom -> Bool) ->
  List FrozenAtom ->
  List String
chainTo analysis wanted refused =
  map snd (effectRoute analysis "main" (map wanted refused))

refusedByPolicy : RunPolicy -> TargetInputs -> FrozenAtom -> Atom -> Bool
refusedByPolicy policy analysis =
  let domains = analysis.tiOutputs.doEffectDomains
  refusedLike domains (decidingEntries domains policy)

withHelp : Option String -> Diag -> Diag
withHelp help (Diag sev code msg loc _ fix others) =
  Diag sev code msg loc help fix others

-- What to write in the policy to grant the refused effects: for each, the line
-- `medaka manifest` prints for it.  A key the policy already has takes the new
-- value beside its own, and a line that says `true` is the narrowest there is:
-- the effect's argument is not a value the check can compare.  When that
-- argument is missing because a signature on the route names the label alone,
-- the note says so, since narrowing the signature is the other remedy.
--
-- A label the program performs only as part of a written `IO` gets no line: the
-- row says every label the target grants, and not what the program does.
--
-- The line stands under the key that reaches the effect: with its module in
-- front where the program performs two labels of one name, or where the policy
-- has such a key for it already.
grantHelp : RunPolicy ->
  TargetInputs ->
  List FrozenAtom ->
  List FrozenAtom ->
  Option String
grantHelp policy analysis atoms refused =
  let keyedApart a =
    not (isBuiltinAtom a) && policyKey policy a == Some (qualifiedLabel a)
  let grants = capabilityGrants keyedApart atoms refused
  let shorthand = ioLabels atoms
  let throughIo = filter (g => contains g.granted.label shorthand) grants
  let named = filter (g => not (contains g.granted.label shorthand)) grants
  let writers = signaturesNaming (_ => "IO") policy analysis refused
  match (grantLines
      policy
      (signaturesNaming (l => l) policy analysis refused)
      named
    ++ shorthandNote
      (isNonEmptyL throughIo)
      (unique
        (flatMap
          (g => optionOr [] (lookup g.granted.label writers))
          throughIo)))
    [] => None
    parts => Some (joinWith "; " parts)

-- The labels a written `IO` stands for, when the program performs all of them,
-- each whole, as it does wherever one is written on the way.
ioLabels : List FrozenAtom -> List String
ioLabels atoms =
  let labels = map fst (ioJoinGrants !selectedProfile)
  let performed = filter (a => isBuiltinAtom a && isWholeAtom a) atoms
  if all (l => any (a => a.label == l) performed) labels then labels else []

isWholeAtom : FrozenAtom -> Bool
isWholeAtom a = frozenAtomText a == a.label

grantLines : RunPolicy ->
  List (String, List String) ->
  List GrantLine ->
  List String
grantLines _ _ [] = []
grantLines policy wide grants =
  let which = match grants
    [_] => "it"
    _ => "them"
  let lines = joinWith ", " (map (g => "`\{g.line}`") grants)
  let notes = stringConcat (unique (map (grantNote policy wide) grants))
  ["grant \{which} under `[agent.capabilities]` with \{lines}\{notes}"]

-- [names]: the signatures of the route that write `IO`.  Another module's, an
-- alias's or a field's is not among them.
shorthandNote : Bool -> List String -> List String
shorthandNote False _ = []
shorthandNote True names =
  let writer = match names
    [] => "a type on the way"
    _ => signaturesOf names
  [
    "`IO` in \{writer} stands for every label the target grants, so write the labels performed in its place: with `<IO>` taken off, `medaka check` names them",
  ]

grantNote : RunPolicy -> List (String, List String) -> GrantLine -> String
grantNote policy wide (GrantLine { granted, key, line }) =
  let label = granted.label
  -- A key the policy does not have yet is new, whatever else grants the label.
  let keyed = if key == label then label else qualifiedLabel granted
  let held =
    policyKey policy granted == Some keyed && entryCount policy granted > 0
  let whole = endsWith " = true" line
  let writable = held && entryCount policy granted <= shownEntries
  match (whole, optionOr [] (lookup label wide))
    (True, names@(_ :: _)) if not writable =>
      "; \{signatureNote label names}; naming there only the values \{performers names} lets a narrower grant cover it, and so does naming the parameter that carries a value passed in, \{parameterForm label}"
    (True, names@(_ :: _)) =>
      "; \{signatureNote label names}; if \{performers names} no more than the policy grants, write that there, `<\{grantedEntries policy keyed granted}>`, and the policy covers it as it is; for a value passed in, name the parameter that carries it, \{parameterForm label}, and each call performs only the value it passes"
    _ if not held => ""
    (True, []) =>
      "; `\{key}` takes `true` because no narrower value covers what the program does"
    (False, _) => "; `\{key}` takes a list, so keep the values it has"

signatureNote : String -> List String -> String
signatureNote label names =
  let declare = match names
    [_] => "declares"
    _ => "declare"
  "`\{label}` takes `true` because \{signaturesOf names} \{declare} `\{label}` with no argument, which is every value of it"

signaturesOf : List String -> String
signaturesOf names =
  let quoted = joinWith ", " (map (n => "`\{n}`") names)
  match names
    [_] => "the signature of \{quoted}"
    _ => "the signatures of \{quoted}"

-- The signature that ties the label to a parameter, as the stdlib's own
-- externs do (`process.run : (program : String) -> <Exec program, …>`), for a
-- binding that performs whatever value it is passed.
parameterForm : String -> String
parameterForm label = "`(p : String) -> <\{label} p>`"

performers : List String -> String
performers [name] = "`\{name}` performs"
performers _ = "they perform"

-- For each refused label, the bindings on the route to it whose own signature
-- writes with no argument the label [written] gives for it.
signaturesNaming : (String -> String) ->
  RunPolicy ->
  TargetInputs ->
  List FrozenAtom ->
  List (String, List String)
signaturesNaming written policy analysis refused =
  let declarers atom =
    filter
      ((mid, name) =>
        not (contains mid analysis.tiStdlibOwned)
          && anyList
            (declaresWhole name (written atom.label))
            (optionOr [] (lookup mid analysis.tiModules)))
      (effectRoute analysis "main" [refusedByPolicy policy analysis atom])
  map (a => (a.label, map snd (declarers a))) refused

declaresWhole : String -> String -> Decl -> Bool
declaresWhole name label d = match bareDecl d
  DTypeSig _ n t _ =>
    n == name
      && anyList
        (a => isWhole a.eatParam && a.eatLabel == label)
        (performedAtoms t)
  _ => False

isWhole : EffParamTy -> Bool
isWhole EPTop = True
isWhole _ = False

-- The effect atoms a signature says its binding performs once applied to all
-- its arguments; an argument's own row is the caller's, not this binding's.
performedAtoms : Ty -> List EffAtomTy
performedAtoms (TyFun _ result) = performedAtoms result
performedAtoms (TyEffect atoms _ t) = atoms ++ performedAtoms t
performedAtoms (TyConstrained _ t) = performedAtoms t
performedAtoms _ = []

-- What the policy says of the refused effects: its entries for them, and the
-- labels it has none for.
grantedText : RunPolicy -> List FrozenAtom -> String
grantedText policy refused =
  let grants = match grantsUsed policy refused
    [] => []
    held => ["grants \{joinWith ", " held}"]
  let ungranted = filter (a => entryCount policy a == 0) refused
  let labelsOf atoms = dedup (map (a => a.label) atoms)
  let (emptied, absent) = partition (a => isSome (policyKey policy a)) ungranted
  let lacks = match labelsOf absent
    [] => []
    named => ["has no entry for \{joinWith ", " named}"]
  let empties = match labelsOf emptied
    [] => []
    named => ["grants no value of \{joinWith ", " named}"]
  "the policy \{joinWith " and " (grants ++ empties ++ lacks)}"

-- What the policy grants [atoms], each key's entries in the policy's order.
grantsUsed : RunPolicy -> List FrozenAtom -> List String
grantsUsed policy atoms =
  filterMap
    ((key, _) => do
      atom <- find (a => policyKey policy a == Some key) atoms
      if entryCount policy atom == 0 then
        None
      else
        Some (grantedEntries policy key atom))
    policy.grants

-- How many entries of one key are written out: as many as a signature may
-- write of one label.
shownEntries : Int
shownEntries = setCardCap

-- The entries of [policy] for [atom] under its key [key], or, past
-- `shownEntries`, their number: a product's are every combination of its axes'
-- values.
grantedEntries : RunPolicy -> String -> FrozenAtom -> String
grantedEntries policy key atom =
  let count = entryCount policy atom
  if count <= shownEntries then
    joinWith
      ", "
      (policyLabels (map (p => (key, p)) (policyEntries policy atom)))
  else
    "\{key} in \{intToString count} entries"

-- ── the binding rule ────────────────────────────────────────────────────────
-- Every user extern of every module that the program reaches (`dce`'s reach,
-- over the whole program the drive read, each reference resolved to the
-- declaration it denotes) and that has no binding for the profile's host.  The
-- module `runtime` declares the built-ins, which `builtinRefusals` judges.
-- The reach starts from what the profile's column runs (`externRootsOf`).
-- A program declaring no user extern skips the reach.
bindingRefusals : RunTerms -> List (String, String) -> TargetInputs -> List Diag
bindingRefusals terms paths analysis =
  let userExterns = userExternsOf analysis
  match userExterns
    [] => []
    _ =>
      let chains =
        reachedExternChains
          (externRootsOf (profileColumn terms.profile))
          None
          analysis.tiCore
          analysis.tiModules
      filterMap
        (unboundReached terms paths (arrayReturnsOf analysis) chains)
        userExterns

userExternsOf : TargetInputs -> List (String, ExternDecl)
userExternsOf analysis =
  flatMap
    ((mid, decls) =>
      if mid == "runtime" then
        []
      else
        map (ed => (mid, ed)) (externDecls decls))
    analysis.tiModules

arrayReturnsOf : TargetInputs -> OrdMap Unit
arrayReturnsOf analysis =
  omFromNames
    (flatMap
      arrayReturnKeys
      (filter
        ((_, decls) => isNonEmptyL (externDecls decls))
        analysis.tiModules))
    omEmpty

externDecls : List Decl -> List ExternDecl
externDecls [] = []
externDecls ((DAttrib _ d) :: rest) = externDecls (d :: rest)
externDecls ((DExtern ed) :: rest) = ed :: externDecls rest
externDecls (_ :: rest) = externDecls rest

-- The refusal of a declaration of the module `mid` that is reached and either
-- not bound for the profile's host or declared to return an `Array Int`,
-- located in the module's file.
unboundReached : RunTerms ->
  List (String, String) ->
  OrdMap Unit ->
  List ((String, String), List String) ->
  (String, ExternDecl) ->
  Option Diag
unboundReached terms paths arrayReturns chains (mid, ed) = do
  chain <- lookup (mid, ed.edName) chains
  let profile = terms.profile
  let bound = match profileBindingHost profile
    Some h => anyList (b => b.ebHost == h) (externBindings ed)
    None => False
  if bound then
    if omHasKey (encodePair mid ed.edName) arrayReturns then
      Some (arrayReturnDiag terms (lookupAssoc mid paths) (ed, chain))
    else
      None
  else
    Some (noBindingDiag terms (lookupAssoc mid paths) (ed, chain))

-- The keys of the externs of the module `mid` declared to return an
-- `Array Int`, written out or through an alias the module declares.  A foreign
-- call returns one value, so the array would come with no length and no host
-- can hand one back (compiler/FFI-ABI.md section 2.4).
arrayReturnKeys : (String, List Decl) -> List String
arrayReturnKeys (mid, decls) =
  filterMap
    ((name, (_, (_, result))) =>
      if result == "Array" then Some (encodePair mid name) else None)
    (checkedFfiExternTypeNames decls)

arrayReturnDiag : RunTerms -> Option String -> (ExternDecl, List String) -> Diag
arrayReturnDiag terms path (ed, chain) =
  mkDiag
    SevError
    TFfiNoncrossable
    "the extern `\{ed.edName}` is reached\{reachRoute terms.asker chain}, and returns an `Array Int`, which the target `\{profileName terms.profile}` cannot receive: a foreign call returns one value, so the array would come with no length; take the array as a parameter and have the foreign code fill it in place, since its elements are copied back when the call returns"
    (Some (inFile path ed.edLoc))

noBindingDiag : RunTerms -> Option String -> (ExternDecl, List String) -> Diag
noBindingDiag terms path (ed, chain) =
  let profile = terms.profile
  let hosts = joinWith ", " (map (b => "`\{b.ebHost}`") (externBindings ed))
  let target = profileName profile
  let why = match profileBindingHost profile
    Some h =>
      "has no binding for the host `\{h}`, which the target `\{target}` calls foreign code through (it binds \{hosts}); add a `bind \{h}` clause or build for a target whose host it binds"
    None =>
      "the target `\{target}` calls foreign code through no host (it binds \{hosts}); build for a target whose host it binds"
  mkDiag
    SevError
    targetNoBindingCode
    "the extern `\{ed.edName}` is reached\{reachRoute terms.asker chain}, and \{why}"
    (Some (inFile path ed.edLoc))

-- ── the built-in rule ───────────────────────────────────────────────────────
-- Every built-in the program reaches that the profile lacks (`lackedOn`), one
-- diagnostic per built-in.  A
-- built-in is an extern of `stdlib/runtime.mdk`, which every module sees
-- without an import.
-- The reach is the binding rule's, with the runtime as a module of its own,
-- so a local binder spelled like a built-in reaches nothing.  An emitter's
-- column is judged over what the emitter lowers, every impl among it; the
-- interpreter's over what it evaluates, an impl only once a reached call can
-- dispatch to it (`reachRootsOf`).  `stdlib/core.mdk` names no built-in that
-- any column leaves unprovided (`core_validate_test`), so a program none of
-- whose modules names one skips the reach.
builtinRefusals : RunTerms ->
  String ->
  List (String, String) ->
  TargetInputs ->
  List Diag
builtinRefusals terms file paths analysis =
  let column = profileColumn terms.profile
  let named =
    anyList
      ((_, decls) =>
        anyList
          (d => anyList (n => isSome (lackedOn terms.profile n)) (declRefs d))
          decls)
      analysis.tiModules
  if named then
    let routes =
      reachedExternRoutes
        (reachRootsOf column)
        (Some (runtimeUnit, analysis.tiRuntime))
        analysis.tiCore
        analysis.tiModules
    groupedRefusals
      terms
      file
      paths
      analysis
      (filter
        (r =>
          declaresBuiltins (fst (fst r))
            && not (startedOnVm terms column (routeBuiltin r)))
        (dedupBy routeBuiltin routes))
  else
    []

-- Why a profile does not provide a built-in, or `None` when it does: the
-- catalog row gives the profile's column no lowering, or the built-in belongs to
-- a process and the profile's host does not run the program as one.
lackedOn : TargetProfile -> String -> Option (GapKind, String)
lackedOn profile name = match unprovidedOn (profileColumn profile) name
  Some gap => Some gap
  None if lacksProcess profile name => Some (
    GapPermanent,
    "a program has no command line and no exit status on this host",
  )
  _ => None

lacksProcess : TargetProfile -> String -> Bool
lacksProcess profile name =
  profileHostRuns profile == AsGuest && needsProcess name

-- The built-in a reached route ends at.
routeBuiltin : ((String, String), List (String, String)) -> String
routeBuiltin ((_, name), _) = name

-- One diagnostic per refused built-in, except that the built-ins refused on
-- purpose for one reason are told once: by the first of them, which names the
-- rest.  One missing policy is one thing to fix, however many of a
-- subprocess's built-ins the program reaches.
groupedRefusals : RunTerms ->
  String ->
  List (String, String) ->
  TargetInputs ->
  List ((String, String), List (String, String)) ->
  List Diag
groupedRefusals terms file paths analysis routes = go routes
  where
    go [] = []
    go (r :: rest) =
      let column = profileColumn terms.profile
      let name = routeBuiltin r
      let (alike, others) = match heldOnPurpose column name
        Some reason =>
          partition
            (o => heldOnPurpose column (routeBuiltin o) == Some reason)
            rest
        None => ([], rest)
      let later = go others
      let told =
        refusedBuiltin
          terms
          file
          paths
          analysis
          name
          (map routeBuiltin alike)
          (snd r)
      match told
        Some d => d :: later
        None => later

-- Why [name] is refused on purpose on [column], and whether a policy would
-- admit it.  Built-ins that agree on both are refused for one reason, with one
-- way out.
heldOnPurpose : Backend -> String -> Option (String, Bool)
heldOnPurpose column name = match unprovidedOn column name
  Some (kind, why) if deliberateRefusal column kind name =>
    Some (why, contains name policyHeld)
  _ => None

-- ── a probe the emitter cannot lower ─────────────────────────────────────────
-- The refusals of a probe of `medaka test` for the externs of [lowered], the
-- program its emitter is about to lower, that the profile does not serve.  The
-- emitter keeps of a library only what a test can dispatch to, which is less than
-- the reach of the rules above, so those would refuse a file whose tests pass.
-- Here they only say where the extern is named and how a test reaches it.  An
-- extern no route leads to is left to the emitter, which stops at it.
export
probeRefusals : TargetProfile ->
  List (String, String) ->
  TargetInputs ->
  CProgram ->
  List Diag
probeRefusals profile paths analysis lowered =
  match unservedExterns profile lowered
    [] => []
    unserved =>
      let terms = profileAlone TestVerb profile
      let routes =
        reachedExternRoutes
          StartupRoots
          (Some (runtimeUnit, analysis.tiRuntime))
          analysis.tiCore
          analysis.tiModules
      let foreign =
        map
          (fact => (fact.originModule, fact.declaredName))
          (filter (fact => fact.bindingKind == ForeignBinding) unserved)
      let builtins = filterMap builtinKey unserved
      filterMap
          (unboundReached
            terms
            paths
            (arrayReturnsOf analysis)
            (map ((key, route) => (key, map snd route)) routes))
          (filter
            ((mid, ed) => any (== (mid, ed.edName)) foreign)
            (userExternsOf analysis))
        ++ unprovidedRefusals
          terms
          paths
          analysis
          (filter
            (r =>
              declaresBuiltins (fst (fst r))
                && contains (routeBuiltin r) builtins)
            (dedupBy routeBuiltin routes))

-- One diagnostic for each reason of the profile's: the built-ins it lacks for one
-- reason are told by the first of them.
unprovidedRefusals : RunTerms ->
  List (String, String) ->
  TargetInputs ->
  List ((String, String), List (String, String)) ->
  List Diag
unprovidedRefusals terms paths analysis routes = go routes
  where
    go [] = []
    go (r :: rest) =
      let reason o = map snd (lackedOn terms.profile (routeBuiltin o))
      let (alike, others) = partition (o => reason o == reason r) rest
      toList
          (refusedBuiltin
            terms
            ""
            paths
            analysis
            (routeBuiltin r)
            (map routeBuiltin alike)
            (snd r))
        ++ go others

-- The externs [lowered] refers to that the profile provides no lowering of, or no
-- binding for its host.
unservedExterns : TargetProfile -> CProgram -> List ExternDeclFact
unservedExterns profile (lowered@(CProgram _ _ _ _ _ facts)) =
  let bound fact = match profileBindingHost profile
    Some host => isSome (lookup host fact.hostBindings)
    None => False
  filter
    (fact => match fact.bindingKind
      RuntimeBinding name => isSome (lackedOn profile name)
      ForeignBinding => not (bound fact))
    (filterMap
      (use => omLookup use.useSymbol facts.factExterns)
      (collectExternUses lowered))

builtinKey : ExternDeclFact -> Option String
builtinKey fact = match fact.bindingKind
  RuntimeBinding name => Some name
  ForeignBinding => None

-- What a column's reach starts from: what its programs run.
reachRootsOf : Backend -> ReachRoots
reachRootsOf LlvmBackend = EmittedRoots
reachRootsOf WasmBackend = EmittedRoots
reachRootsOf VmBackend = EmittedRoots
reachRootsOf EvalBackend = DispatchedRoots

-- What it starts from for a user extern, which the interpreter holds no cell
-- for: a top-level value that names one fails before `main` runs.
externRootsOf : Backend -> ReachRoots
externRootsOf EvalBackend = StartupRoots
externRootsOf column = reachRootsOf column

-- What the VM starts though the interpreter's column, which judges a run,
-- leaves it unprovided.  A built-in held for a policy runs once a policy
-- admitted the entry, whose row holds the effect of every built-in it reaches;
-- one the VM alone binds (`vmBound`) runs on it under the profile's own
-- grants.  No other column is a run's.
startedOnVm : RunTerms -> Backend -> String -> Bool
startedOnVm terms EvalBackend name =
  terms.vm
    && (contains name vmBound
      || isSome terms.policy && contains name policyHeld)
startedOnVm _ _ _ = False

refusedBuiltin : RunTerms ->
  String ->
  List (String, String) ->
  TargetInputs ->
  String ->
  List String ->
  List (String, String) ->
  Option Diag
refusedBuiltin terms file paths analysis name alike route =
  let profile = terms.profile
  let column = profileColumn profile
  map
    ((kind, why) =>
      if deliberateRefusal column kind name then
        let (msg, help) =
          deliberateMessage terms file analysis name why alike route
        withHelp
          (Some help)
          (mkDiag
            SevError
            targetNotProvidedCode
            msg
            (deliberateLoc terms paths analysis route))
      else if engineRefusal terms column name then
        withHelp
          (Some engineHelp)
          (mkDiag
            SevError
            targetNotProvidedCode
            "the built-in `\{name}` is reached\{reachRoute terms.asker (map snd route)}, and \{why}\{alikeNote alike}\{nearestFrameNote analysis route}"
            (deliberateLoc terms paths analysis route))
      else
        mkDiag
          SevError
          targetNotProvidedCode
          "the built-in `\{name}` is reached\{reachRoute terms.asker (map snd route)}, and the target `\{profileName profile}` does not provide it (\{gapKindName kind}: \{why}): \{gapCause kind}\{gapAdvice terms kind name}\{alikeNote alike}"
          (match terms.asker
            RunVerb => namingBindingLoc paths analysis route
            TestVerb => userFrameLoc paths analysis route))
    (lackedOn profile name)

-- A run that asked for the tree evaluator and reaches a built-in the VM alone
-- binds (`vmBound`).  The program is right and the default engine runs it, so
-- the refusal names the engine and points at the program's own frame, as a
-- deliberate one does.
engineRefusal : RunTerms -> Backend -> String -> Bool
engineRefusal (RunTerms { asker = TestVerb }) _ _ = False
engineRefusal _ EvalBackend name = contains name vmBound
engineRefusal _ _ _ = False

engineHelp : String
engineHelp = "run it on the default engine: leave `--engine eval` out"

-- What a refusal located at the nearest frame says when no frame of the
-- program is on the route.
nearestFrameNote : TargetInputs -> List (String, String) -> String
nearestFrameNote analysis route = match lastUserStep analysis route
  Some _ => ""
  None =>
    "; no frame of your code is on the route, so this is located at the nearest frame"

-- The interpreter's refusal of a built-in the native column runs: chosen, not
-- a gap, so it is worded as a refusal with the build command to take instead.
deliberateRefusal : Backend -> GapKind -> String -> Bool
deliberateRefusal EvalBackend GapPermanent name =
  isUnprovidedOn EvalBackend name && not (isUnprovidedOn LlvmBackend name)
deliberateRefusal _ _ _ = False

deliberateMessage : RunTerms ->
  String ->
  TargetInputs ->
  String ->
  String ->
  List String ->
  List (String, String) ->
  (String, String)
deliberateMessage (RunTerms { asker = TestVerb }) _ analysis name why alike route =
  testRefusal name why alike (map snd route) (testPolicyLines analysis)
deliberateMessage terms file analysis name why alike route =
  let chain = map snd route
  let located = nearestFrameNote analysis route
  let (reason, help) =
    if not (contains name policyHeld) then
      (why, buildHelp terms.profile file ++ unheldByPolicy terms)
    else match terms.policy
      None => (why, "\{policyHelp file}, or \{buildHelp terms.profile file}")
      Some _ => ("the tree evaluator starts no subprocess", engineHelp)
  (
    "the built-in `\{name}` is reached\{reachRoute terms.asker chain}, and `medaka run` refuses it on purpose (\{reason})\{alikeNote alike}\{located}",
    help,
  )

-- The built-ins a refusal speaks for besides its own: those reached too and
-- refused for its reason.  Past two they are counted, not named: the remedy
-- the help gives covers them all.
alikeNote : List String -> String
alikeNote [] = ""
alikeNote [other] = "; the same holds for `\{other}`, which is reached too"
alikeNote [a, b] =
  "; the same holds for `\{a}` and `\{b}`, which are reached too"
alikeNote others =
  "; the same holds for \{intToString (length others)} more built-ins that are reached"

-- The refusal of a built-in that a probe of `medaka test` reaches.  The route
-- is told from the first step that is the file's own: a generated step is
-- `main` or carries the probe's `__` prefix.
testRefusal : String ->
  String ->
  List String ->
  List String ->
  List String ->
  (String, String)
testRefusal name why alike chain grants =
  let own = ownSteps chain
  let via = match own
    _ :: _ :: _ => " via `\{joinWith " → " own}`"
    _ => ""
  let quoted = joinWith ", " (map (g => "`\{g}`") grants)
  let needs = match grants
    [] => ""
    _ =>
      "; for what this file's tests perform, the policy writes under `[agent.capabilities]`: \{quoted}"
  let held =
    if contains name policyHeld then
      ", or hold the VM run to a policy that grants it: `medaka test --engines vm --policy <file>`\{needs}"
    else
      ""
  (
    "a test reaches the built-in `\{name}`\{via}, and `medaka test` refuses it on the VM on purpose (\{why})\{alikeNote alike}",
    "run the tests natively: leave `vm` out of `--engines`\{held}",
  )

-- The steps of a probe's route that are the file's own: a generated step is
-- `main` or carries the probe's `__` prefix.
ownSteps : List String -> List String
ownSteps = filter (step => step /= "main" && not (startsWith "__" step))

-- Where a deliberate refusal points: the user's frame, and nowhere for a
-- probe, whose frames are lines of generated source.
deliberateLoc : RunTerms ->
  List (String, String) ->
  TargetInputs ->
  List (String, String) ->
  Option Loc
deliberateLoc (RunTerms { asker = TestVerb }) _ _ _ = None
deliberateLoc _ paths analysis route = userFrameLoc paths analysis route

policyHelp : String -> String
policyHelp file =
  let entry = if file == stdinEntry then "-" else file
  "run it under a policy that grants it, `medaka run --policy <file> \{entry}`"

-- What the build help owes a run under a policy: the binary it points to is
-- not held to that policy.
unheldByPolicy : RunTerms -> String
unheldByPolicy terms = match terms.policy
  Some _ =>
    "; the binary takes no policy: it is held to the row of its own `main`, which `medaka manifest` prints"
  None => ""

buildHelp : TargetProfile -> String -> String
buildHelp profile file
  | file == stdinEntry =
    "save the program to a file first, then build that file with `medaka build` and run the binary it makes"
  | otherwise = match runTargetOf profile
    Some t =>
      "`medaka run` evaluates the program with the interpreter whatever its target; build it with `medaka build \{file} --target \{profileName t} -o <bin>`, then run `<bin>`"
    None => "build it with `medaka build \{file} -o <bin>`, then run `<bin>`"

-- The definition of the last binding of the program's own code on the route
-- before the built-in: the user's helper that reached the extern, or `main`
-- when `main` calls the library directly.
userFrameLoc : List (String, String) ->
  TargetInputs ->
  List (String, String) ->
  Option Loc
userFrameLoc paths analysis route = match lastUserStep analysis route
  Some (mid, n) => do
    decls <- lookup mid analysis.tiModules
    l <- definitionLoc n decls
    Some (inFile (lookupAssoc mid paths) l)
  None => namingBindingLoc paths analysis route

lastUserStep : TargetInputs -> List (String, String) -> Option (String, String)
lastUserStep analysis route =
  last (filter (isUserStep analysis) (initList route))

-- A step is the program's own code when its module is one of the program's, which
-- the prelude is not, and is not one the stdlib root owns.  The module's origin,
-- not its path: a user directory may itself be named stdlib.
isUserStep : TargetInputs -> (String, String) -> Bool
isUserStep analysis (mid, _) =
  isSome (lookup mid analysis.tiModules)
    && not (contains mid analysis.tiStdlibOwned)

-- Whether the program or the compiler is at fault, by the row's gap kind.
gapCause : GapKind -> String
gapCause GapPermanent = "the target cannot provide it, by design"
gapCause GapBug = "this is a gap in the compiler, not in the program"
gapCause GapTodo = "no backend provides it yet"
gapCause GapDead = "no backend lowers it"
gapCause GapUnported = "its lowering for this backend is not written yet"

-- What the user can do instead, when a target `medaka build` emits for
-- provides the built-in.  The interpreter judges `medaka run` whatever its
-- target, so its advice is to build.  An emitter's is to choose another
-- target, except for a gap the compiler owes (`GapBug`), which no choice of
-- target remedies.
gapAdvice : RunTerms -> GapKind -> String -> String
gapAdvice (RunTerms { asker = TestVerb, profile, ... }) _ name =
  testAdvice (profileColumn profile) name
gapAdvice (RunTerms { profile, ... }) kind name = match (
  profileColumn profile,
  kind,
)
  (EvalBackend, _) if isUnprovidedOn EvalBackend name =>
    if contains name vmBound then
      "; run it on the default engine: leave `--engine eval` out"
    else
      runAdvice profile name
  (_, GapBug) => ""
  _ => if emitterProvides name then "; choose a target that provides it" else ""

-- A test runs on the engine it is asked for, so the other remedy is to ask for
-- the native one.
testAdvice : Backend -> String -> String
testAdvice column name = match column
  _ if isUnprovidedOn LlvmBackend name => ""
  LlvmBackend => ""
  WasmBackend => leaveOut "wasm"
  _ => leaveOut "vm"
  where
    leaveOut engine =
      "; leave `\{engine}` out of `--engines`, and the native engine runs the file's tests"

runAdvice : TargetProfile -> String -> String
runAdvice profile name =
  if emitterProvides name then match runTargetOf profile
    Some t =>
      if isUnprovidedOn (profileColumn t) name then
        runBuildAdvice
      else
        "; `medaka run` evaluates the program with the interpreter whatever its target, so `medaka build --target \{profileName t}` runs it on `\{profileName t}`"
    None => runBuildAdvice
  else
    ""

runBuildAdvice : String
runBuildAdvice =
  "; `medaka run` evaluates the program with the interpreter, so build it for a target that provides it"

emitterProvides : String -> Bool
emitterProvides name =
  not (isUnprovidedOn LlvmBackend name && isUnprovidedOn WasmBackend name)

-- The target `t` of `medaka run --target t` when `profile` is the
-- interpreter's profile narrowed to it (`runProfile`).
runTargetOf : TargetProfile -> Option TargetProfile
runTargetOf profile =
  match filter (narrowsTo profile) (filterMap profileNamed profileNames)
    t :: _ => Some t
    [] => None

narrowsTo : TargetProfile -> TargetProfile -> Bool
narrowsTo profile t =
  buildable t && profileName (runProfile (Some t)) == profileName profile

profileNamed : String -> Option TargetProfile
profileNamed n = match lookupProfile n
  Ok p => Some p
  Err _ => None

-- The definition of the last binding on the route before the built-in, in
-- its module's file; the entry's when the route has no such binding.
namingBindingLoc : List (String, String) ->
  TargetInputs ->
  List (String, String) ->
  Option Loc
namingBindingLoc paths analysis route =
  match bindingDefinitionLoc paths analysis route
    Some l => Some l
    None => entryLoc analysis.tiEntryDecls

bindingDefinitionLoc : List (String, String) ->
  TargetInputs ->
  List (String, String) ->
  Option Loc
bindingDefinitionLoc paths analysis route = do
  (mid, n) <- lastBindingStep route
  decls <- lookup mid analysis.tiModules
  l <- definitionLoc n decls
  Some (inFile (lookupAssoc mid paths) l)

lastBindingStep : List (String, String) -> Option (String, String)
lastBindingStep [step, _] = Some step
lastBindingStep (_ :: rest) = lastBindingStep rest
lastBindingStep [] = None

definitionLoc : String -> List Decl -> Option Loc
definitionLoc _ [] = None
definitionLoc n ((DAttrib _ d) :: rest) = definitionLoc n (d :: rest)
definitionLoc n ((DFunDef _ m _ _ l _) :: rest) =
  if m == n then Some l else definitionLoc n rest
definitionLoc n ((DLetGroup _ binds) :: rest) =
  match filter (b => letBindName b == n) binds
    (LetBind _ _ l _) :: _ => Some l
    [] => definitionLoc n rest
definitionLoc n (_ :: rest) = definitionLoc n rest

-- How a reached name is reached: from `main`, or from a body the program
-- emits, or a value it evaluates at startup, whatever `main` calls.  The `main`
-- of a probe is no code of the user's, so a route from it is one from a test.
reachRoute : RunAsker -> List String -> String
reachRoute TestVerb ("main" :: rest) = match ownSteps rest
  own@(_ :: _ :: _) => " from a test, via `\{joinWith " → " own}`"
  _ => " from a test"
reachRoute _ [_] =
  " from a top-level value, impl method, interface default or top-level let group"
reachRoute _ ("main" :: rest) = " via `\{joinWith " → " ("main" :: rest)}`"
reachRoute _ chain =
  " from a top-level value, impl method, interface default or top-level let group, via `\{joinWith " → " chain}`"

inFile : Option String -> Loc -> Loc
inFile (Some f) (Loc _ sl sc el ec) = Loc f sl sc el ec
inFile None l = l

-- A label a user module declares is never a host capability, whatever it is
-- spelled: only a builtin host label or `FFI` is gated.
isGatedAtom : FrozenAtom -> Bool
isGatedAtom a = match a.origin
  OriginModule _ => False
  _ => isGatedLabel a.label

refusalDiag : TargetProfile ->
  TargetInputs ->
  List FrozenAtom ->
  List String ->
  List String ->
  Diag
refusalDiag profile analysis atoms labels lines =
  let refused = filter (a => isGatedAtom a && contains a.label labels) atoms
  let chain = chainTo analysis ofLabel refused
  let route = match chain
    _ :: _ :: _ => " via `\{joinWith " → " chain}`"
    _ => ""
  let notProven = stringConcat (map (l => "; " ++ trim l) lines)
  let printed = match analysis.tiAutoPrintCall
    Some _ =>
      "; `main` is a value other than `Unit`, so it is printed with `println`"
    None => ""
  mkDiag
    SevError
    targetCapabilityCode
    "`main` performs \{frozenRowText atoms refused}\{route}, and the target `\{profileName profile}` does not grant \{joinWith ", " labels}\{notProven}\{printed}"
    (entryLoc analysis.tiEntryDecls)

missingEntryDiag : TargetProfile -> String -> Diag
missingEntryDiag profile file =
  mkDiag
    SevError
    targetCapabilityCode
    "no `main` entry found, so there is nothing to check against the target `\{profileName profile}`; add `main = ...`"
    (Some (Loc file 1 0 1 0))

-- Where the entry is declared: its signature, which is where its row is
-- written, else its definition.
entryLoc : List Decl -> Option Loc
entryLoc decls = match mainSigLoc decls
  Some l => Some l
  None => mainDefLoc decls

mainSigLoc : List Decl -> Option Loc
mainSigLoc [] = None
mainSigLoc ((DAttrib _ d) :: rest) = mainSigLoc (d :: rest)
mainSigLoc ((DTypeSig _ "main" _ l) :: _) = Some l
mainSigLoc (_ :: rest) = mainSigLoc rest

mainDefLoc : List Decl -> Option Loc
mainDefLoc [] = None
mainDefLoc ((DAttrib _ d) :: rest) = mainDefLoc (d :: rest)
mainDefLoc ((DFunDef _ "main" _ _ l _) :: _) = Some l
mainDefLoc (_ :: rest) = mainDefLoc rest

-- ── the edge loader's bindings ──────────────────────────────────────────────
-- The warning that a build's program reaches foreign functions its loader does
-- not supply: an edge build writes its entry (`backend.wasm_loader`), which
-- passes the host no bindings, so the first call of one fails.  The reach is the
-- binding rule's.  It is a fact of the loader and not of the program, so only a
-- build says it, and at `main`.  [core] and [modules] are the desugared program.
export
unsuppliedBindings : TargetProfile ->
  List Decl ->
  List (String, List Decl) ->
  List Diag
unsuppliedBindings profile core modules =
  let declaring =
    filter
      ((mid, decls) => mid /= "runtime" && isNonEmptyL (externDecls decls))
      modules
  if not (writesLoader profile) || isEmpty declaring then
    []
  else
    let reached =
      reachedExternChains
        (externRootsOf (profileColumn profile))
        None
        core
        modules
    let isReached mid ed = isSome (lookup (mid, ed.edName) reached)
    let names =
      flatMap
        ((mid, decls) =>
          map (ed => ed.edName) (filter (isReached mid) (externDecls decls)))
        declaring
    match names
      [] => []
      _ => [
        withHelp
          (Some
            "write the entry by hand and have it call `run({ bindings })`: docs/ops/EDGE-DEPLOY.md, \"Limits and known gaps\"")
          (mkDiag
            SevWarning
            WBindingNotSupplied
            "the loader this build writes for the target `\{profileName profile}` passes no bindings, so the program fails when it calls \{externsNamed names}"
            (andThen (last modules) (snd >> entryLoc))),
      ]

externsNamed : List String -> String
externsNamed names =
  let quoted = joinWith ", " (map (n => "`\{n}`") names)
  match names
    [_] => "the extern \{quoted}"
    _ => "one of the externs \{quoted}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveOutputs" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "CapabilityManifest" true) (mem "ManifestRequest" true) (mem "ManifestLookup" true) (mem "InvocationProtocol" true) (mem "FrozenAtom" true) (mem "FrozenAuthority" true) (mem "lookupManifest" false))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "Permit" true) (mem "manifestAllowed" false) (mem "manifestAllowedBy" false) (mem "permitAmong" false) (mem "qualifiedLabel" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "setCardCap" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "mainEntryKey" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "GrantLine" true) (mem "capabilityGrants" false) (mem "frozenAtomText" false) (mem "frozenRowText" false) (mem "isBuiltinAtom" false) (mem "policyLabels" false) (mem "unplacedKey" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "RunPolicy" true) (mem "decidingEntries" false) (mem "entryCount" false) (mem "policyEntries" false) (mem "policyKey" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true) (mem "profileColumn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "ExternBind" true) (mem "ExternDecl" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "bareDecl" false) (mem "externBindings" false) (mem "letBindName" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "declaredNames" false))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "unprovidedOn" false) (mem "isUnprovidedOn" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "GapKind" true) (mem "gapKindName" false) (mem "needsProcess" false) (mem "policyHeld" false) (mem "vmBound" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "HostRuns" true) (mem "TargetProfile" false) (mem "writesLoader" false) (mem "buildable" false) (mem "lookupProfile" false) (mem "profileName" false) (mem "profileNames" false) (mem "profileGrants" false) (mem "profileBindingHost" false) (mem "profileHostRuns" false) (mem "isGatedLabel" false) (mem "ioJoinGrants" false) (mem "runProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "DeclFacts" true))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true) (mem "ExternUse" true))))
(DUse false (UseGroup ("ir" "extern_uses") ((mem "collectExternUses" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternBindingKind" true))))
(DUse false (UseGroup ("ir" "dce") ((mem "ReachRoots" true) (mem "declaresBuiltins" false) (mem "reachedExternChains" false) (mem "reachedExternRoutes" false) (mem "runtimeUnit" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseGroup ("types" "effect_policy") ((mem "PolicyVerdict" true) (mem "ofLabel" false) (mem "refusedLike" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkedFfiExternTypeNames" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "TargetInputs" true) (mem "declaredText" false) (mem "effectRoute" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "FileDiags" true) (mem "Diag" true) (mem "Severity" true) (mem "mkDiag" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "ppDiagCliOfFile" false) (mem "readFileSafe" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjFoldIntoFile" false))))
(DUse false (UseGroup ("support" "util") ((mem "isNonEmptyL" false) (mem "lookupAssoc" false) (mem "joinWith" false) (mem "dedup" false) (mem "dedupBy" false) (mem "contains" false) (mem "anyList" false) (mem "initList" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false) (mem "trim" false))))
(DUse false (UseGroup ("list") ((mem "unique" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "stdinEntry" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "last" false) (mem "partition" false))))
(DTypeSig false "targetCapabilityCode" (TyCon "DiagCode"))
(DFunDef false "targetCapabilityCode" () (EVar "TTargetCapability"))
(DTypeSig false "targetNoBindingCode" (TyCon "DiagCode"))
(DFunDef false "targetNoBindingCode" () (EVar "TTargetNoBinding"))
(DTypeSig false "targetNotProvidedCode" (TyCon "DiagCode"))
(DFunDef false "targetNotProvidedCode" () (EVar "TTargetNotProvided"))
(DTypeSig false "runPolicyCode" (TyCon "DiagCode"))
(DFunDef false "runPolicyCode" () (EVar "TRunPolicy"))
(DData Public "RunTerms" () ((variant "RunTerms" (ConNamed (field "profile" (TyCon "TargetProfile")) (field "policy" (TyApp (TyCon "Option") (TyCon "RunPolicy"))) (field "vm" (TyCon "Bool")) (field "asker" (TyCon "RunAsker"))))) ())
(DData Public "RunAsker" () ((variant "RunVerb" (ConPos)) (variant "TestVerb" (ConPos))) ())
(DTypeSig true "profileAlone" (TyFun (TyCon "RunAsker") (TyFun (TyCon "TargetProfile") (TyCon "RunTerms"))))
(DFunDef false "profileAlone" ((PVar "asker") (PVar "profile")) (ERecordCreate "RunTerms" ((fa "profile" (EVar "profile")) (fa "policy" (EVar "None")) (fa "vm" (EVar "True")) (fa "asker" (EVar "asker")))))
(DTypeSig true "targetRefusal" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "targetRefusal" ((PVar "profile")) (EApp (EVar "runRefusal") (EApp (EApp (EVar "profileAlone") (EVar "RunVerb")) (EVar "profile"))))
(DTypeSig true "runRefusal" (TyFun (TyCon "RunTerms") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "runRefusal" ((PVar "terms") (PVar "file") (PVar "paths") (PVar "analysis")) (EBlock (DoLet false false (PVar "entry") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "main"))))) (EApp (EApp (EVar "declaredNames") (EVar "NsValue")) (EFieldAccess (EVar "analysis") "tiEntryDecls"))) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "main"))) (EFieldAccess (EVar "analysis") "tiSchemes")) (EVar "None"))) (DoExpr (EMatch (EVar "entry") (arm (PCon "None") () (EListLit (EApp (EApp (EVar "missingEntryDiag") (EFieldAccess (EVar "terms") "profile")) (EVar "file")))) (arm (PCon "Some" (PVar "sch")) () (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EApp (EVar "bindingRefusals") (EVar "terms")) (EVar "paths")) (EVar "analysis"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "capabilityRefusal") (EFieldAccess (EVar "terms") "profile")) (EVar "analysis")) (EVar "sch")) (arm (PCon "Some" (PVar "d")) () (EMatch (EVar "bound") (arm (PList) () (EListLit (EVar "d"))) (arm (PVar "ds") () (EVar "ds")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "policyRefusal") (EVar "terms")) (EVar "analysis")) (arm (PCon "Some" (PVar "d")) () (EBinOp "++" (EVar "bound") (EListLit (EVar "d")))) (arm (PCon "None") () (EBinOp "++" (EVar "bound") (EApp (EApp (EApp (EApp (EVar "builtinRefusals") (EVar "terms")) (EVar "file")) (EVar "paths")) (EVar "analysis"))))))))))))))
(DTypeSig true "targetDiagFile" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "targetDiagFile" ((PVar "entry") (PCon "Diag" PWild PWild PWild (PCon "Some" (PCon "Loc" (PVar "f") PWild PWild PWild PWild)) PWild PWild PWild)) (EIf (EBinOp "==" (EVar "f") (ELit (LString ""))) (EVar "entry") (EVar "f")))
(DFunDef false "targetDiagFile" ((PVar "entry") PWild) (EVar "entry"))
(DTypeSig true "ppTargetDiag" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "ppTargetDiag" ((PVar "entry") (PVar "entrySrc") (PVar "d")) (EIf (EApp (EVar "unlocated") (EVar "d")) (EApp (EApp (EVar "ppDiagCliOfFile") (EVar "entry")) (EVar "d")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "targetDiagFile") (EVar "entry")) (EVar "d"))) (DoLet false false (PVar "src") (EIf (EBinOp "==" (EVar "file") (EVar "entry")) (EVar "entrySrc") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (EApp (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file")) (EVar "d"))))))
(DTypeSig false "unlocated" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "unlocated" ((PCon "Diag" PWild PWild PWild (PCon "None") PWild PWild PWild)) (EVar "True"))
(DFunDef false "unlocated" (PWild) (EVar "False"))
(DTypeSig true "foldTargetDiags" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyCon "FileDiags")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "FileDiags"))))))))
(DFunDef false "foldTargetDiags" ((PVar "entry") (PVar "entrySrc") (PVar "xs0") (PVar "files0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "files")) (EVar "files")) (clause ((PCons (PVar "d") (PVar "ds")) (PVar "files")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "targetDiagFile") (EVar "entry")) (EVar "d"))) (DoLet false false (PVar "folded") (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "other")) (EBinOp "==" (EFieldAccess (EVar "other") "path") (EVar "file")))) (EVar "files")) (EApp (EApp (EApp (EVar "cjFoldIntoFile") (EVar "file")) (EListLit (EVar "d"))) (EVar "files")) (EBlock (DoLet false false (PVar "src") (EIf (EBinOp "==" (EVar "file") (EVar "entry")) (EVar "entrySrc") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (EBinOp "++" (EVar "files") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "file")) (fa "source" (EVar "src")) (fa "diags" (EListLit (EVar "d"))))))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "ds")) (EVar "folded"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "files0"))))
(DTypeSig false "capabilityRefusal" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "TargetInputs") (TyFun (TyCon "Scheme") (TyApp (TyCon "Option") (TyCon "Diag"))))))
(DFunDef false "capabilityRefusal" ((PVar "profile") (PVar "analysis") (PVar "_sch")) (EBlock (DoLet false false (PVar "request") (ERecordCreate "ManifestRequest" ((fa "entry" (EApp (EVar "mainEntryKey") (EFieldAccess (EVar "analysis") "tiModules"))) (fa "protocol" (EVar "ExecutedMain"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifestRequests")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifests")) (arm (PCon "Published" (PVar "manifest")) () (EApp (EApp (EApp (EVar "manifestCapabilityRefusal") (EVar "profile")) (EVar "analysis")) (EVar "manifest"))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetCapabilityCode")) (ELit (LString "missing checked ExecutedMain manifest"))) (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls")))))))))
(DTypeSig false "manifestCapabilityRefusal" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "TargetInputs") (TyFun (TyCon "CapabilityManifest") (TyApp (TyCon "Option") (TyCon "Diag"))))))
(DFunDef false "manifestCapabilityRefusal" ((PVar "profile") (PVar "analysis") (PVar "manifest")) (EBlock (DoLet false false (PVar "summary") (EFieldAccess (EVar "manifest") "atoms")) (DoLet false false (PVar "atoms") (EApp (EApp (EVar "filter") (EVar "isGatedAtom")) (EVar "summary"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "manifestAllowed") (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doEffectDomains")) (ERecordUpdate (EVar "manifest") ((fa "atoms" (EVar "atoms"))))) (EApp (EVar "profileGrants") (EVar "profile"))) (arm (PCon "PolicyAdmitted") () (EVar "None")) (arm (PCon "PolicyRefused" (PVar "labels") (PVar "lines")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "refusalDiag") (EVar "profile")) (EVar "analysis")) (EVar "atoms")) (EApp (EVar "dedup") (EVar "labels"))) (EVar "lines"))))))))
(DTypeSig false "policyRefusal" (TyFun (TyCon "RunTerms") (TyFun (TyCon "TargetInputs") (TyApp (TyCon "Option") (TyCon "Diag")))))
(DFunDef false "policyRefusal" ((PVar "terms") (PVar "analysis")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "terms") "policy")) (ELam ((PVar "policy")) (ELet false (PVar "request") (ERecordCreate "ManifestRequest" ((fa "entry" (EApp (EVar "mainEntryKey") (EFieldAccess (EVar "analysis") "tiModules"))) (fa "protocol" (EVar "ExecutedMain")))) (EMatch (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifestRequests")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifests")) (arm (PCon "Published" (PVar "manifest")) () (EBlock (DoLet false false (PVar "domains") (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doEffectDomains")) (DoLet false false (PVar "granted") (EApp (EApp (EVar "decidingEntries") (EVar "domains")) (EVar "policy"))) (DoLet false false (PVar "held") (ERecordUpdate (EVar "manifest") ((fa "atoms" (EApp (EApp (EVar "filter") (EApp (EApp (EVar "isHeld") (EFieldAccess (EVar "terms") "asker")) (EVar "policy"))) (EFieldAccess (EVar "manifest") "atoms")))))) (DoLet false true (PVar "admits") (ELam ((PVar "a")) (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "a")) (EApp (EVar "granted") (EVar "a"))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "manifestAllowedBy") (EVar "domains")) (EVar "held")) (EVar "granted")) (arm (PCon "PolicyAdmitted") () (EApp (EApp (EVar "map") (ELam ((PVar "message")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "runPolicyCode")) (EVar "message")) (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls"))))) (EApp (EApp (EApp (EVar "unplacedKey") (EVar "policy")) (EVar "analysis")) (EFieldAccess (EVar "held") "atoms")))) (arm (PCon "PolicyRefused" PWild (PVar "lines")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "policyDiag") (EFieldAccess (EVar "terms") "asker")) (EVar "policy")) (EVar "analysis")) (EFieldAccess (EVar "manifest") "atoms")) (EApp (EApp (EVar "filterMap") (EApp (EVar "refusedPart") (EVar "admits"))) (EFieldAccess (EVar "held") "atoms"))) (EVar "lines")))))))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "runPolicyCode")) (ELit (LString "missing checked ExecutedMain manifest"))) (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls"))))))))))
(DTypeSig false "refusedPart" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "Bool")) (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "Option") (TyCon "FrozenAtom")))))
(DFunDef false "refusedPart" ((PVar "admits") (PVar "atom")) (EIf (EApp (EVar "admits") (EVar "atom")) (EVar "None") (EMatch (EFieldAccess (EVar "atom") "authority") (arm (PCon "FrozenJoin" (PVar "members")) () (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "admits") (ERecordUpdate (EVar "atom") ((fa "authority" (EVar "m")))))))) (EVar "members")) (arm (PList) () (EApp (EVar "Some") (EVar "atom"))) (arm (PList (PVar "one")) () (EApp (EVar "Some") (ERecordUpdate (EVar "atom") ((fa "authority" (EVar "one")))))) (arm (PVar "refused") () (EApp (EVar "Some") (ERecordUpdate (EVar "atom") ((fa "authority" (EApp (EVar "FrozenJoin") (EVar "refused"))))))))) (arm PWild () (EApp (EVar "Some") (EVar "atom"))))))
(DTypeSig false "testPolicyLines" (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testPolicyLines" ((PVar "analysis")) (EBlock (DoLet false false (PVar "request") (ERecordCreate "ManifestRequest" ((fa "entry" (EApp (EVar "mainEntryKey") (EFieldAccess (EVar "analysis") "tiModules"))) (fa "protocol" (EVar "ExecutedMain"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifestRequests")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifests")) (arm (PCon "Published" (PVar "manifest")) () (EBlock (DoLet false false (PVar "wanted") (EApp (EApp (EVar "filter") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isHarnessAtom") (EVar "a"))))) (EFieldAccess (EVar "manifest") "atoms"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "line"))) (EApp (EApp (EApp (EVar "capabilityGrants") (ELam (PWild) (EVar "False"))) (EFieldAccess (EVar "manifest") "atoms")) (EVar "wanted"))))))) (arm PWild () (EListLit))))))
(DTypeSig false "isHeld" (TyFun (TyCon "RunAsker") (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))))
(DFunDef false "isHeld" ((PCon "RunVerb") PWild PWild) (EVar "True"))
(DFunDef false "isHeld" ((PCon "TestVerb") (PVar "policy") (PVar "atom")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isHarnessAtom") (EVar "atom"))) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "atom") "label")) (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "policy") "grants")))))
(DTypeSig false "isHarnessAtom" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "isHarnessAtom" ((PVar "a")) (EBinOp "&&" (EApp (EVar "isBuiltinAtom") (EVar "a")) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "a") "label")) (EListLit (ELit (LString "Stdout")) (ELit (LString "Stderr")) (ELit (LString "Rand"))))))
(DTypeSig false "policyDiag" (TyFun (TyCon "RunAsker") (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Diag"))))))))
(DFunDef false "policyDiag" ((PCon "TestVerb") (PVar "policy") (PVar "analysis") (PVar "atoms") (PVar "refused") (PVar "lines")) (EBlock (DoLet false false (PVar "chain") (EApp (EVar "ownSteps") (EApp (EApp (EApp (EVar "chainTo") (EVar "analysis")) (EApp (EApp (EVar "refusedByPolicy") (EVar "policy")) (EVar "analysis"))) (EVar "refused")))) (DoLet false false (PVar "route") (EMatch (EVar "chain") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString " via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "chain")))) (ELit (LString "`")))))) (DoLet false false (PVar "detail") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "trim") (EVar "l"))))) (EVar "lines")))) (DoExpr (EApp (EApp (EVar "withHelp") (EApp (EApp (EApp (EApp (EVar "grantHelp") (EVar "policy")) (EVar "analysis")) (EVar "atoms")) (EVar "refused"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "runPolicyCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a test performs ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "frozenRowText") (EVar "atoms")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "route"))) (ELit (LString ", which the policy `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` does not grant; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "grantedText") (EVar "policy")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaredText") (EVar "policy")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString "")))) (EVar "None"))))))
(DFunDef false "policyDiag" ((PCon "RunVerb") (PVar "policy") (PVar "analysis") (PVar "atoms") (PVar "refused") (PVar "lines")) (EBlock (DoLet false false (PVar "chain") (EApp (EApp (EApp (EVar "chainTo") (EVar "analysis")) (EApp (EApp (EVar "refusedByPolicy") (EVar "policy")) (EVar "analysis"))) (EVar "refused"))) (DoLet false false (PVar "route") (EMatch (EVar "chain") (arm (PCons PWild (PCons PWild PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString " via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "chain")))) (ELit (LString "`")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "detail") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "trim") (EVar "l"))))) (EVar "lines")))) (DoLet false false (PVar "printed") (EMatch (EFieldAccess (EVar "analysis") "tiAutoPrintCall") (arm (PCon "Some" PWild) () (ELit (LString "; `main` is a value other than `Unit`, so it is printed with `println`"))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "withHelp") (EApp (EApp (EApp (EApp (EVar "grantHelp") (EVar "policy")) (EVar "analysis")) (EVar "atoms")) (EVar "refused"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "runPolicyCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`main` performs ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "frozenRowText") (EVar "atoms")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "route"))) (ELit (LString ", which the policy `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` does not grant; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "grantedText") (EVar "policy")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaredText") (EVar "policy")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "printed"))) (ELit (LString "")))) (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls")))))))
(DTypeSig false "chainTo" (TyFun (TyCon "TargetInputs") (TyFun (TyFun (TyCon "FrozenAtom") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "chainTo" ((PVar "analysis") (PVar "wanted") (PVar "refused")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EApp (EVar "effectRoute") (EVar "analysis")) (ELit (LString "main"))) (EApp (EApp (EVar "map") (EVar "wanted")) (EVar "refused")))))
(DTypeSig false "refusedByPolicy" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyCon "FrozenAtom") (TyFun (TyCon "Atom") (TyCon "Bool"))))))
(DFunDef false "refusedByPolicy" ((PVar "policy") (PVar "analysis")) (EBlock (DoLet false false (PVar "domains") (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doEffectDomains")) (DoExpr (EApp (EApp (EVar "refusedLike") (EVar "domains")) (EApp (EApp (EVar "decidingEntries") (EVar "domains")) (EVar "policy"))))))
(DTypeSig false "withHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Diag") (TyCon "Diag"))))
(DFunDef false "withHelp" ((PVar "help") (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") PWild (PVar "fix") (PVar "others"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "others")))
(DTypeSig false "grantHelp" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "grantHelp" ((PVar "policy") (PVar "analysis") (PVar "atoms") (PVar "refused")) (EBlock (DoLet false true (PVar "keyedApart") (ELam ((PVar "a")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isBuiltinAtom") (EVar "a"))) (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EApp (EVar "Some") (EApp (EVar "qualifiedLabel") (EVar "a"))))))) (DoLet false false (PVar "grants") (EApp (EApp (EApp (EVar "capabilityGrants") (EVar "keyedApart")) (EVar "atoms")) (EVar "refused"))) (DoLet false false (PVar "shorthand") (EApp (EVar "ioLabels") (EVar "atoms"))) (DoLet false false (PVar "throughIo") (EApp (EApp (EVar "filter") (ELam ((PVar "g")) (EApp (EApp (EVar "contains") (EFieldAccess (EFieldAccess (EVar "g") "granted") "label")) (EVar "shorthand")))) (EVar "grants"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "filter") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EFieldAccess (EVar "g") "granted") "label")) (EVar "shorthand"))))) (EVar "grants"))) (DoLet false false (PVar "writers") (EApp (EApp (EApp (EApp (EVar "signaturesNaming") (ELam (PWild) (ELit (LString "IO")))) (EVar "policy")) (EVar "analysis")) (EVar "refused"))) (DoExpr (EMatch (EBinOp "++" (EApp (EApp (EApp (EVar "grantLines") (EVar "policy")) (EApp (EApp (EApp (EApp (EVar "signaturesNaming") (ELam ((PVar "l")) (EVar "l"))) (EVar "policy")) (EVar "analysis")) (EVar "refused"))) (EVar "named")) (EApp (EApp (EVar "shorthandNote") (EApp (EVar "isNonEmptyL") (EVar "throughIo"))) (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EFieldAccess (EFieldAccess (EVar "g") "granted") "label")) (EVar "writers"))))) (EVar "throughIo"))))) (arm (PList) () (EVar "None")) (arm (PVar "parts") () (EApp (EVar "Some") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EVar "parts"))))))))
(DTypeSig false "ioLabels" (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioLabels" ((PVar "atoms")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "ioJoinGrants") (EUnOp "!" (EVar "selectedProfile"))))) (DoLet false false (PVar "performed") (EApp (EApp (EVar "filter") (ELam ((PVar "a")) (EBinOp "&&" (EApp (EVar "isBuiltinAtom") (EVar "a")) (EApp (EVar "isWholeAtom") (EVar "a"))))) (EVar "atoms"))) (DoExpr (EIf (EApp (EApp (EVar "all") (ELam ((PVar "l")) (EApp (EApp (EVar "any") (ELam ((PVar "a")) (EBinOp "==" (EFieldAccess (EVar "a") "label") (EVar "l")))) (EVar "performed")))) (EVar "labels")) (EVar "labels") (EListLit)))))
(DTypeSig false "isWholeAtom" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "isWholeAtom" ((PVar "a")) (EBinOp "==" (EApp (EVar "frozenAtomText") (EVar "a")) (EFieldAccess (EVar "a") "label")))
(DTypeSig false "grantLines" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "GrantLine")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "grantLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "grantLines" ((PVar "policy") (PVar "wide") (PVar "grants")) (EBlock (DoLet false false (PVar "which") (EMatch (EVar "grants") (arm (PList PWild) () (ELit (LString "it"))) (arm PWild () (ELit (LString "them"))))) (DoLet false false (PVar "lines") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "line"))) (ELit (LString "`"))))) (EVar "grants")))) (DoLet false false (PVar "notes") (EApp (EVar "stringConcat") (EApp (EVar "unique") (EApp (EApp (EVar "map") (EApp (EApp (EVar "grantNote") (EVar "policy")) (EVar "wide"))) (EVar "grants"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "grant ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " under `[agent.capabilities]` with "))) (EApp (EVar "$core.display") (EVar "lines"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "notes"))) (ELit (LString "")))))))
(DTypeSig false "shorthandNote" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "shorthandNote" ((PCon "False") PWild) (EListLit))
(DFunDef false "shorthandNote" ((PCon "True") (PVar "names")) (EBlock (DoLet false false (PVar "writer") (EMatch (EVar "names") (arm (PList) () (ELit (LString "a type on the way"))) (arm PWild () (EApp (EVar "signaturesOf") (EVar "names"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "`IO` in ")) (EApp (EVar "$core.display") (EVar "writer"))) (ELit (LString " stands for every label the target grants, so write the labels performed in its place: with `<IO>` taken off, `medaka check` names them")))))))
(DTypeSig false "grantNote" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "GrantLine") (TyCon "String")))))
(DFunDef false "grantNote" ((PVar "policy") (PVar "wide") (PRec "GrantLine" ((rf "granted" None) (rf "key" None) (rf "line" None)) false)) (EBlock (DoLet false false (PVar "label") (EFieldAccess (EVar "granted") "label")) (DoLet false false (PVar "keyed") (EIf (EBinOp "==" (EVar "key") (EVar "label")) (EVar "label") (EApp (EVar "qualifiedLabel") (EVar "granted")))) (DoLet false false (PVar "held") (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "granted")) (EApp (EVar "Some") (EVar "keyed"))) (EBinOp ">" (EApp (EApp (EVar "entryCount") (EVar "policy")) (EVar "granted")) (ELit (LInt 0))))) (DoLet false false (PVar "whole") (EApp (EApp (EVar "endsWith") (ELit (LString " = true"))) (EVar "line"))) (DoLet false false (PVar "writable") (EBinOp "&&" (EVar "held") (EBinOp "<=" (EApp (EApp (EVar "entryCount") (EVar "policy")) (EVar "granted")) (EVar "shownEntries")))) (DoExpr (EMatch (ETuple (EVar "whole") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "label")) (EVar "wide")))) (arm (PTuple (PCon "True") (PAs "names" (PCons PWild PWild))) ((GBool (EApp (EVar "not") (EVar "writable")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "signatureNote") (EVar "label")) (EVar "names")))) (ELit (LString "; naming there only the values "))) (EApp (EVar "$core.display") (EApp (EVar "performers") (EVar "names")))) (ELit (LString " lets a narrower grant cover it, and so does naming the parameter that carries a value passed in, "))) (EApp (EVar "$core.display") (EApp (EVar "parameterForm") (EVar "label")))) (ELit (LString "")))) (arm (PTuple (PCon "True") (PAs "names" (PCons PWild PWild))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "signatureNote") (EVar "label")) (EVar "names")))) (ELit (LString "; if "))) (EApp (EVar "$core.display") (EApp (EVar "performers") (EVar "names")))) (ELit (LString " no more than the policy grants, write that there, `<"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "grantedEntries") (EVar "policy")) (EVar "keyed")) (EVar "granted")))) (ELit (LString ">`, and the policy covers it as it is; for a value passed in, name the parameter that carries it, "))) (EApp (EVar "$core.display") (EApp (EVar "parameterForm") (EVar "label")))) (ELit (LString ", and each call performs only the value it passes")))) (arm PWild ((GBool (EApp (EVar "not") (EVar "held")))) (ELit (LString ""))) (arm (PTuple (PCon "True") (PList)) () (EBinOp "++" (EBinOp "++" (ELit (LString "; `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` takes `true` because no narrower value covers what the program does")))) (arm (PTuple (PCon "False") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "; `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` takes a list, so keep the values it has"))))))))
(DTypeSig false "signatureNote" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "signatureNote" ((PVar "label") (PVar "names")) (EBlock (DoLet false false (PVar "declare") (EMatch (EVar "names") (arm (PList PWild) () (ELit (LString "declares"))) (arm PWild () (ELit (LString "declare"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` takes `true` because "))) (EApp (EVar "$core.display") (EApp (EVar "signaturesOf") (EVar "names")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "declare"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` with no argument, which is every value of it"))))))
(DTypeSig false "signaturesOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "signaturesOf" ((PVar "names")) (EBlock (DoLet false false (PVar "quoted") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names")))) (DoExpr (EMatch (EVar "names") (arm (PList PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "the signatures of ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString ""))))))))
(DTypeSig false "parameterForm" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parameterForm" ((PVar "label")) (EBinOp "++" (EBinOp "++" (ELit (LString "`(p : String) -> <")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " p>`"))))
(DTypeSig false "performers" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "performers" ((PList (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` performs"))))
(DFunDef false "performers" (PWild) (ELit (LString "they perform")))
(DTypeSig false "signaturesNaming" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "signaturesNaming" ((PVar "written") (PVar "policy") (PVar "analysis") (PVar "refused")) (EBlock (DoLet false true (PVar "declarers") (ELam ((PVar "atom")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") (PVar "name"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiStdlibOwned"))) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "declaresWhole") (EVar "name")) (EApp (EVar "written") (EFieldAccess (EVar "atom") "label")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiModules"))))))) (EApp (EApp (EApp (EVar "effectRoute") (EVar "analysis")) (ELit (LString "main"))) (EListLit (EApp (EApp (EApp (EVar "refusedByPolicy") (EVar "policy")) (EVar "analysis")) (EVar "atom"))))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EFieldAccess (EVar "a") "label") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "declarers") (EVar "a")))))) (EVar "refused")))))
(DTypeSig false "declaresWhole" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool")))))
(DFunDef false "declaresWhole" ((PVar "name") (PVar "label") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "n") (PVar "t") PWild) () (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EBinOp "&&" (EApp (EVar "isWhole") (EFieldAccess (EVar "a") "eatParam")) (EBinOp "==" (EFieldAccess (EVar "a") "eatLabel") (EVar "label"))))) (EApp (EVar "performedAtoms") (EVar "t"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isWhole" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isWhole" ((PCon "EPTop")) (EVar "True"))
(DFunDef false "isWhole" (PWild) (EVar "False"))
(DTypeSig false "performedAtoms" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))
(DFunDef false "performedAtoms" ((PCon "TyFun" PWild (PVar "result"))) (EApp (EVar "performedAtoms") (EVar "result")))
(DFunDef false "performedAtoms" ((PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EVar "atoms") (EApp (EVar "performedAtoms") (EVar "t"))))
(DFunDef false "performedAtoms" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "performedAtoms") (EVar "t")))
(DFunDef false "performedAtoms" (PWild) (EListLit))
(DTypeSig false "grantedText" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyCon "String"))))
(DFunDef false "grantedText" ((PVar "policy") (PVar "refused")) (EBlock (DoLet false false (PVar "grants") (EMatch (EApp (EApp (EVar "grantsUsed") (EVar "policy")) (EVar "refused")) (arm (PList) () (EListLit)) (arm (PVar "held") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "grants ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "held")))) (ELit (LString ""))))))) (DoLet false false (PVar "ungranted") (EApp (EApp (EVar "filter") (ELam ((PVar "a")) (EBinOp "==" (EApp (EApp (EVar "entryCount") (EVar "policy")) (EVar "a")) (ELit (LInt 0))))) (EVar "refused"))) (DoLet false true (PVar "labelsOf") (ELam ((PVar "atoms")) (EApp (EVar "dedup") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EFieldAccess (EVar "a") "label"))) (EVar "atoms"))))) (DoLet false false (PTuple (PVar "emptied") (PVar "absent")) (EApp (EApp (EVar "partition") (ELam ((PVar "a")) (EApp (EVar "isSome") (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a"))))) (EVar "ungranted"))) (DoLet false false (PVar "lacks") (EMatch (EApp (EVar "labelsOf") (EVar "absent")) (arm (PList) () (EListLit)) (arm (PVar "named") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "has no entry for ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "named")))) (ELit (LString ""))))))) (DoLet false false (PVar "empties") (EMatch (EApp (EVar "labelsOf") (EVar "emptied")) (arm (PList) () (EListLit)) (arm (PVar "named") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "grants no value of ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "named")))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "the policy ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EBinOp "++" (EBinOp "++" (EVar "grants") (EVar "empties")) (EVar "lacks"))))) (ELit (LString ""))))))
(DTypeSig false "grantsUsed" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "grantsUsed" ((PVar "policy") (PVar "atoms")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (ELam ((PVar "a")) (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EApp (EVar "Some") (EVar "key"))))) (EVar "atoms"))) (ELam ((PVar "atom")) (EIf (EBinOp "==" (EApp (EApp (EVar "entryCount") (EVar "policy")) (EVar "atom")) (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "grantedEntries") (EVar "policy")) (EVar "key")) (EVar "atom")))))))) (EFieldAccess (EVar "policy") "grants")))
(DTypeSig false "shownEntries" (TyCon "Int"))
(DFunDef false "shownEntries" () (EVar "setCardCap"))
(DTypeSig false "grantedEntries" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "String") (TyFun (TyCon "FrozenAtom") (TyCon "String")))))
(DFunDef false "grantedEntries" ((PVar "policy") (PVar "key") (PVar "atom")) (EBlock (DoLet false false (PVar "count") (EApp (EApp (EVar "entryCount") (EVar "policy")) (EVar "atom"))) (DoExpr (EIf (EBinOp "<=" (EVar "count") (EVar "shownEntries")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "policyLabels") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "key") (EVar "p")))) (EApp (EApp (EVar "policyEntries") (EVar "policy")) (EVar "atom"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "count")))) (ELit (LString " entries")))))))
(DTypeSig false "bindingRefusals" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "bindingRefusals" ((PVar "terms") (PVar "paths") (PVar "analysis")) (EBlock (DoLet false false (PVar "userExterns") (EApp (EVar "userExternsOf") (EVar "analysis"))) (DoExpr (EMatch (EVar "userExterns") (arm (PList) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "chains") (EApp (EApp (EApp (EApp (EVar "reachedExternChains") (EApp (EVar "externRootsOf") (EApp (EVar "profileColumn") (EFieldAccess (EVar "terms") "profile")))) (EVar "None")) (EFieldAccess (EVar "analysis") "tiCore")) (EFieldAccess (EVar "analysis") "tiModules"))) (DoExpr (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EApp (EVar "unboundReached") (EVar "terms")) (EVar "paths")) (EApp (EVar "arrayReturnsOf") (EVar "analysis"))) (EVar "chains"))) (EVar "userExterns")))))))))
(DTypeSig false "userExternsOf" (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExternDecl")))))
(DFunDef false "userExternsOf" ((PVar "analysis")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "runtime"))) (EListLit) (EApp (EApp (EVar "map") (ELam ((PVar "ed")) (ETuple (EVar "mid") (EVar "ed")))) (EApp (EVar "externDecls") (EVar "decls")))))) (EFieldAccess (EVar "analysis") "tiModules")))
(DTypeSig false "arrayReturnsOf" (TyFun (TyCon "TargetInputs") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "arrayReturnsOf" ((PVar "analysis")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "arrayReturnKeys")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "decls"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "externDecls") (EVar "decls"))))) (EFieldAccess (EVar "analysis") "tiModules")))) (EVar "omEmpty")))
(DTypeSig false "externDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ExternDecl"))))
(DFunDef false "externDecls" ((PList)) (EListLit))
(DFunDef false "externDecls" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "externDecls") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "externDecls" ((PCons (PCon "DExtern" (PVar "ed")) (PVar "rest"))) (EBinOp "::" (EVar "ed") (EApp (EVar "externDecls") (EVar "rest"))))
(DFunDef false "externDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "externDecls") (EVar "rest")))
(DTypeSig false "unboundReached" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyTuple (TyCon "String") (TyCon "ExternDecl")) (TyApp (TyCon "Option") (TyCon "Diag"))))))))
(DFunDef false "unboundReached" ((PVar "terms") (PVar "paths") (PVar "arrayReturns") (PVar "chains") (PTuple (PVar "mid") (PVar "ed"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (ETuple (EVar "mid") (EFieldAccess (EVar "ed") "edName"))) (EVar "chains"))) (ELam ((PVar "chain")) (ELet false (PVar "profile") (EFieldAccess (EVar "terms") "profile") (ELet false (PVar "bound") (EMatch (EApp (EVar "profileBindingHost") (EVar "profile")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "anyList") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "ebHost") (EVar "h")))) (EApp (EVar "externBindings") (EVar "ed")))) (arm (PCon "None") () (EVar "False"))) (EIf (EVar "bound") (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "encodePair") (EVar "mid")) (EFieldAccess (EVar "ed") "edName"))) (EVar "arrayReturns")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "arrayReturnDiag") (EVar "terms")) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "paths"))) (ETuple (EVar "ed") (EVar "chain")))) (EVar "None")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "noBindingDiag") (EVar "terms")) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "paths"))) (ETuple (EVar "ed") (EVar "chain"))))))))))
(DTypeSig false "arrayReturnKeys" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "arrayReturnKeys" ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") (PTuple PWild (PTuple PWild (PVar "result"))))) (EIf (EBinOp "==" (EVar "result") (ELit (LString "Array"))) (EApp (EVar "Some") (EApp (EApp (EVar "encodePair") (EVar "mid")) (EVar "name"))) (EVar "None")))) (EApp (EVar "checkedFfiExternTypeNames") (EVar "decls"))))
(DTypeSig false "arrayReturnDiag" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyTuple (TyCon "ExternDecl") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Diag")))))
(DFunDef false "arrayReturnDiag" ((PVar "terms") (PVar "path") (PTuple (PVar "ed") (PVar "chain"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "TFfiNoncrossable")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the extern `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "ed") "edName"))) (ELit (LString "` is reached"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reachRoute") (EFieldAccess (EVar "terms") "asker")) (EVar "chain")))) (ELit (LString ", and returns an `Array Int`, which the target `"))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EFieldAccess (EVar "terms") "profile")))) (ELit (LString "` cannot receive: a foreign call returns one value, so the array would come with no length; take the array as a parameter and have the foreign code fill it in place, since its elements are copied back when the call returns")))) (EApp (EVar "Some") (EApp (EApp (EVar "inFile") (EVar "path")) (EFieldAccess (EVar "ed") "edLoc")))))
(DTypeSig false "noBindingDiag" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyTuple (TyCon "ExternDecl") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Diag")))))
(DFunDef false "noBindingDiag" ((PVar "terms") (PVar "path") (PTuple (PVar "ed") (PVar "chain"))) (EBlock (DoLet false false (PVar "profile") (EFieldAccess (EVar "terms") "profile")) (DoLet false false (PVar "hosts") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "ebHost"))) (ELit (LString "`"))))) (EApp (EVar "externBindings") (EVar "ed"))))) (DoLet false false (PVar "target") (EApp (EVar "profileName") (EVar "profile"))) (DoLet false false (PVar "why") (EMatch (EApp (EVar "profileBindingHost") (EVar "profile")) (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "has no binding for the host `")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "`, which the target `"))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "` calls foreign code through (it binds "))) (EApp (EVar "$core.display") (EVar "hosts"))) (ELit (LString "); add a `bind "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` clause or build for a target whose host it binds")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the target `")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "` calls foreign code through no host (it binds "))) (EApp (EVar "$core.display") (EVar "hosts"))) (ELit (LString "); build for a target whose host it binds")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetNoBindingCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the extern `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "ed") "edName"))) (ELit (LString "` is reached"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reachRoute") (EFieldAccess (EVar "terms") "asker")) (EVar "chain")))) (ELit (LString ", and "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (EApp (EVar "Some") (EApp (EApp (EVar "inFile") (EVar "path")) (EFieldAccess (EVar "ed") "edLoc")))))))
(DTypeSig false "builtinRefusals" (TyFun (TyCon "RunTerms") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "builtinRefusals" ((PVar "terms") (PVar "file") (PVar "paths") (PVar "analysis")) (EBlock (DoLet false false (PVar "column") (EApp (EVar "profileColumn") (EFieldAccess (EVar "terms") "profile"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "anyList") (ELam ((PTuple PWild (PVar "decls"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EVar "anyList") (ELam ((PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "lackedOn") (EFieldAccess (EVar "terms") "profile")) (EVar "n"))))) (EApp (EVar "declRefs") (EVar "d"))))) (EVar "decls")))) (EFieldAccess (EVar "analysis") "tiModules"))) (DoExpr (EIf (EVar "named") (EBlock (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EVar "reachedExternRoutes") (EApp (EVar "reachRootsOf") (EVar "column"))) (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "analysis") "tiRuntime")))) (EFieldAccess (EVar "analysis") "tiCore")) (EFieldAccess (EVar "analysis") "tiModules"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groupedRefusals") (EVar "terms")) (EVar "file")) (EVar "paths")) (EVar "analysis")) (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EVar "declaresBuiltins") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "r")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "startedOnVm") (EVar "terms")) (EVar "column")) (EApp (EVar "routeBuiltin") (EVar "r"))))))) (EApp (EApp (EVar "dedupBy") (EVar "routeBuiltin")) (EVar "routes")))))) (EListLit)))))
(DTypeSig false "lackedOn" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "GapKind") (TyCon "String"))))))
(DFunDef false "lackedOn" ((PVar "profile") (PVar "name")) (EMatch (EApp (EApp (EVar "unprovidedOn") (EApp (EVar "profileColumn") (EVar "profile"))) (EVar "name")) (arm (PCon "Some" (PVar "gap")) () (EApp (EVar "Some") (EVar "gap"))) (arm (PCon "None") ((GBool (EApp (EApp (EVar "lacksProcess") (EVar "profile")) (EVar "name")))) (EApp (EVar "Some") (ETuple (EVar "GapPermanent") (ELit (LString "a program has no command line and no exit status on this host"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "lacksProcess" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "lacksProcess" ((PVar "profile") (PVar "name")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "profileHostRuns") (EVar "profile")) (EVar "AsGuest")) (EApp (EVar "needsProcess") (EVar "name"))))
(DTypeSig false "routeBuiltin" (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyCon "String")))
(DFunDef false "routeBuiltin" ((PTuple (PTuple PWild (PVar "name")) PWild)) (EVar "name"))
(DTypeSig false "groupedRefusals" (TyFun (TyCon "RunTerms") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "groupedRefusals" ((PVar "terms") (PVar "file") (PVar "paths") (PVar "analysis") (PVar "routes")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "r") (PVar "rest"))) (EBlock (DoLet false false (PVar "column") (EApp (EVar "profileColumn") (EFieldAccess (EVar "terms") "profile"))) (DoLet false false (PVar "name") (EApp (EVar "routeBuiltin") (EVar "r"))) (DoLet false false (PTuple (PVar "alike") (PVar "others")) (EMatch (EApp (EApp (EVar "heldOnPurpose") (EVar "column")) (EVar "name")) (arm (PCon "Some" (PVar "reason")) () (EApp (EApp (EVar "partition") (ELam ((PVar "o")) (EBinOp "==" (EApp (EApp (EVar "heldOnPurpose") (EVar "column")) (EApp (EVar "routeBuiltin") (EVar "o"))) (EApp (EVar "Some") (EVar "reason"))))) (EVar "rest"))) (arm (PCon "None") () (ETuple (EListLit) (EVar "rest"))))) (DoLet false false (PVar "later") (EApp (EVar "go") (EVar "others"))) (DoLet false false (PVar "told") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refusedBuiltin") (EVar "terms")) (EVar "file")) (EVar "paths")) (EVar "analysis")) (EVar "name")) (EApp (EApp (EVar "map") (EVar "routeBuiltin")) (EVar "alike"))) (EApp (EVar "snd") (EVar "r")))) (DoExpr (EMatch (EVar "told") (arm (PCon "Some" (PVar "d")) () (EBinOp "::" (EVar "d") (EVar "later"))) (arm (PCon "None") () (EVar "later")))))))) (EApp (EVar "go") (EVar "routes"))))
(DTypeSig false "heldOnPurpose" (TyFun (TyCon "Backend") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "heldOnPurpose" ((PVar "column") (PVar "name")) (EMatch (EApp (EApp (EVar "unprovidedOn") (EVar "column")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "kind") (PVar "why"))) ((GBool (EApp (EApp (EApp (EVar "deliberateRefusal") (EVar "column")) (EVar "kind")) (EVar "name")))) (EApp (EVar "Some") (ETuple (EVar "why") (EApp (EApp (EVar "contains") (EVar "name")) (EVar "policyHeld"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "probeRefusals" (TyFun (TyCon "TargetProfile") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "probeRefusals" ((PVar "profile") (PVar "paths") (PVar "analysis") (PVar "lowered")) (EMatch (EApp (EApp (EVar "unservedExterns") (EVar "profile")) (EVar "lowered")) (arm (PList) () (EListLit)) (arm (PVar "unserved") () (EBlock (DoLet false false (PVar "terms") (EApp (EApp (EVar "profileAlone") (EVar "TestVerb")) (EVar "profile"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EVar "reachedExternRoutes") (EVar "StartupRoots")) (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "analysis") "tiRuntime")))) (EFieldAccess (EVar "analysis") "tiCore")) (EFieldAccess (EVar "analysis") "tiModules"))) (DoLet false false (PVar "foreign") (EApp (EApp (EVar "map") (ELam ((PVar "fact")) (ETuple (EFieldAccess (EVar "fact") "originModule") (EFieldAccess (EVar "fact") "declaredName")))) (EApp (EApp (EVar "filter") (ELam ((PVar "fact")) (EBinOp "==" (EFieldAccess (EVar "fact") "bindingKind") (EVar "ForeignBinding")))) (EVar "unserved")))) (DoLet false false (PVar "builtins") (EApp (EApp (EVar "filterMap") (EVar "builtinKey")) (EVar "unserved"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EApp (EVar "unboundReached") (EVar "terms")) (EVar "paths")) (EApp (EVar "arrayReturnsOf") (EVar "analysis"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "route"))) (ETuple (EVar "key") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "route"))))) (EVar "routes")))) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") (PVar "ed"))) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "mid") (EFieldAccess (EVar "ed") "edName"))))) (EVar "foreign")))) (EApp (EVar "userExternsOf") (EVar "analysis")))) (EApp (EApp (EApp (EApp (EVar "unprovidedRefusals") (EVar "terms")) (EVar "paths")) (EVar "analysis")) (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EVar "declaresBuiltins") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "r")))) (EApp (EApp (EVar "contains") (EApp (EVar "routeBuiltin") (EVar "r"))) (EVar "builtins"))))) (EApp (EApp (EVar "dedupBy") (EVar "routeBuiltin")) (EVar "routes"))))))))))
(DTypeSig false "unprovidedRefusals" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "unprovidedRefusals" ((PVar "terms") (PVar "paths") (PVar "analysis") (PVar "routes")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "r") (PVar "rest"))) (EBlock (DoLet false true (PVar "reason") (ELam ((PVar "o")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "lackedOn") (EFieldAccess (EVar "terms") "profile")) (EApp (EVar "routeBuiltin") (EVar "o")))))) (DoLet false false (PTuple (PVar "alike") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "reason") (EVar "o")) (EApp (EVar "reason") (EVar "r"))))) (EVar "rest"))) (DoExpr (EBinOp "++" (EApp (EVar "toList") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refusedBuiltin") (EVar "terms")) (ELit (LString ""))) (EVar "paths")) (EVar "analysis")) (EApp (EVar "routeBuiltin") (EVar "r"))) (EApp (EApp (EVar "map") (EVar "routeBuiltin")) (EVar "alike"))) (EApp (EVar "snd") (EVar "r")))) (EApp (EVar "go") (EVar "others")))))))) (EApp (EVar "go") (EVar "routes"))))
(DTypeSig false "unservedExterns" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "ExternDeclFact")))))
(DFunDef false "unservedExterns" ((PVar "profile") (PAs "lowered" (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts")))) (EBlock (DoLet false true (PVar "bound") (ELam ((PVar "fact")) (EMatch (EApp (EVar "profileBindingHost") (EVar "profile")) (arm (PCon "Some" (PVar "host")) () (EApp (EVar "isSome") (EApp (EApp (EVar "lookup") (EVar "host")) (EFieldAccess (EVar "fact") "hostBindings")))) (arm (PCon "None") () (EVar "False"))))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "fact")) (EMatch (EFieldAccess (EVar "fact") "bindingKind") (arm (PCon "RuntimeBinding" (PVar "name")) () (EApp (EVar "isSome") (EApp (EApp (EVar "lackedOn") (EVar "profile")) (EVar "name")))) (arm (PCon "ForeignBinding") () (EApp (EVar "not") (EApp (EVar "bound") (EVar "fact"))))))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "use")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "use") "useSymbol")) (EFieldAccess (EVar "facts") "factExterns")))) (EApp (EVar "collectExternUses") (EVar "lowered")))))))
(DTypeSig false "builtinKey" (TyFun (TyCon "ExternDeclFact") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "builtinKey" ((PVar "fact")) (EMatch (EFieldAccess (EVar "fact") "bindingKind") (arm (PCon "RuntimeBinding" (PVar "name")) () (EApp (EVar "Some") (EVar "name"))) (arm (PCon "ForeignBinding") () (EVar "None"))))
(DTypeSig false "reachRootsOf" (TyFun (TyCon "Backend") (TyCon "ReachRoots")))
(DFunDef false "reachRootsOf" ((PCon "LlvmBackend")) (EVar "EmittedRoots"))
(DFunDef false "reachRootsOf" ((PCon "WasmBackend")) (EVar "EmittedRoots"))
(DFunDef false "reachRootsOf" ((PCon "VmBackend")) (EVar "EmittedRoots"))
(DFunDef false "reachRootsOf" ((PCon "EvalBackend")) (EVar "DispatchedRoots"))
(DTypeSig false "externRootsOf" (TyFun (TyCon "Backend") (TyCon "ReachRoots")))
(DFunDef false "externRootsOf" ((PCon "EvalBackend")) (EVar "StartupRoots"))
(DFunDef false "externRootsOf" ((PVar "column")) (EApp (EVar "reachRootsOf") (EVar "column")))
(DTypeSig false "startedOnVm" (TyFun (TyCon "RunTerms") (TyFun (TyCon "Backend") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "startedOnVm" ((PVar "terms") (PCon "EvalBackend") (PVar "name")) (EBinOp "&&" (EFieldAccess (EVar "terms") "vm") (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EVar "vmBound")) (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "terms") "policy")) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "policyHeld"))))))
(DFunDef false "startedOnVm" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "refusedBuiltin" (TyFun (TyCon "RunTerms") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Diag"))))))))))
(DFunDef false "refusedBuiltin" ((PVar "terms") (PVar "file") (PVar "paths") (PVar "analysis") (PVar "name") (PVar "alike") (PVar "route")) (EBlock (DoLet false false (PVar "profile") (EFieldAccess (EVar "terms") "profile")) (DoLet false false (PVar "column") (EApp (EVar "profileColumn") (EVar "profile"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "kind") (PVar "why"))) (EIf (EApp (EApp (EApp (EVar "deliberateRefusal") (EVar "column")) (EVar "kind")) (EVar "name")) (EBlock (DoLet false false (PTuple (PVar "msg") (PVar "help")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "deliberateMessage") (EVar "terms")) (EVar "file")) (EVar "analysis")) (EVar "name")) (EVar "why")) (EVar "alike")) (EVar "route"))) (DoExpr (EApp (EApp (EVar "withHelp") (EApp (EVar "Some") (EVar "help"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetNotProvidedCode")) (EVar "msg")) (EApp (EApp (EApp (EApp (EVar "deliberateLoc") (EVar "terms")) (EVar "paths")) (EVar "analysis")) (EVar "route")))))) (EIf (EApp (EApp (EApp (EVar "engineRefusal") (EVar "terms")) (EVar "column")) (EVar "name")) (EApp (EApp (EVar "withHelp") (EApp (EVar "Some") (EVar "engineHelp"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetNotProvidedCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the built-in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is reached"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reachRoute") (EFieldAccess (EVar "terms") "asker")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "route"))))) (ELit (LString ", and "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "alikeNote") (EVar "alike")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "nearestFrameNote") (EVar "analysis")) (EVar "route")))) (ELit (LString "")))) (EApp (EApp (EApp (EApp (EVar "deliberateLoc") (EVar "terms")) (EVar "paths")) (EVar "analysis")) (EVar "route")))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetNotProvidedCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the built-in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is reached"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reachRoute") (EFieldAccess (EVar "terms") "asker")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "route"))))) (ELit (LString ", and the target `"))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "` does not provide it ("))) (EApp (EVar "$core.display") (EApp (EVar "gapKindName") (EVar "kind")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EApp (EVar "gapCause") (EVar "kind")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "gapAdvice") (EVar "terms")) (EVar "kind")) (EVar "name")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "alikeNote") (EVar "alike")))) (ELit (LString "")))) (EMatch (EFieldAccess (EVar "terms") "asker") (arm (PCon "RunVerb") () (EApp (EApp (EApp (EVar "namingBindingLoc") (EVar "paths")) (EVar "analysis")) (EVar "route"))) (arm (PCon "TestVerb") () (EApp (EApp (EApp (EVar "userFrameLoc") (EVar "paths")) (EVar "analysis")) (EVar "route"))))))))) (EApp (EApp (EVar "lackedOn") (EVar "profile")) (EVar "name"))))))
(DTypeSig false "engineRefusal" (TyFun (TyCon "RunTerms") (TyFun (TyCon "Backend") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "engineRefusal" ((PRec "RunTerms" ((rf "asker" (PCon "TestVerb"))) false) PWild PWild) (EVar "False"))
(DFunDef false "engineRefusal" (PWild (PCon "EvalBackend") (PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "vmBound")))
(DFunDef false "engineRefusal" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "engineHelp" (TyCon "String"))
(DFunDef false "engineHelp" () (ELit (LString "run it on the default engine: leave `--engine eval` out")))
(DTypeSig false "nearestFrameNote" (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "nearestFrameNote" ((PVar "analysis") (PVar "route")) (EMatch (EApp (EApp (EVar "lastUserStep") (EVar "analysis")) (EVar "route")) (arm (PCon "Some" PWild) () (ELit (LString ""))) (arm (PCon "None") () (ELit (LString "; no frame of your code is on the route, so this is located at the nearest frame")))))
(DTypeSig false "deliberateRefusal" (TyFun (TyCon "Backend") (TyFun (TyCon "GapKind") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "deliberateRefusal" ((PCon "EvalBackend") (PCon "GapPermanent") (PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "isUnprovidedOn") (EVar "EvalBackend")) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "isUnprovidedOn") (EVar "LlvmBackend")) (EVar "name")))))
(DFunDef false "deliberateRefusal" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "deliberateMessage" (TyFun (TyCon "RunTerms") (TyFun (TyCon "String") (TyFun (TyCon "TargetInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "deliberateMessage" ((PRec "RunTerms" ((rf "asker" (PCon "TestVerb"))) false) PWild (PVar "analysis") (PVar "name") (PVar "why") (PVar "alike") (PVar "route")) (EApp (EApp (EApp (EApp (EApp (EVar "testRefusal") (EVar "name")) (EVar "why")) (EVar "alike")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "route"))) (EApp (EVar "testPolicyLines") (EVar "analysis"))))
(DFunDef false "deliberateMessage" ((PVar "terms") (PVar "file") (PVar "analysis") (PVar "name") (PVar "why") (PVar "alike") (PVar "route")) (EBlock (DoLet false false (PVar "chain") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "route"))) (DoLet false false (PVar "located") (EApp (EApp (EVar "nearestFrameNote") (EVar "analysis")) (EVar "route"))) (DoLet false false (PTuple (PVar "reason") (PVar "help")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "name")) (EVar "policyHeld"))) (ETuple (EVar "why") (EBinOp "++" (EApp (EApp (EVar "buildHelp") (EFieldAccess (EVar "terms") "profile")) (EVar "file")) (EApp (EVar "unheldByPolicy") (EVar "terms")))) (EMatch (EFieldAccess (EVar "terms") "policy") (arm (PCon "None") () (ETuple (EVar "why") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "policyHelp") (EVar "file")))) (ELit (LString ", or "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "buildHelp") (EFieldAccess (EVar "terms") "profile")) (EVar "file")))) (ELit (LString ""))))) (arm (PCon "Some" PWild) () (ETuple (ELit (LString "the tree evaluator starts no subprocess")) (EVar "engineHelp")))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the built-in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is reached"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reachRoute") (EFieldAccess (EVar "terms") "asker")) (EVar "chain")))) (ELit (LString ", and `medaka run` refuses it on purpose ("))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EApp (EVar "alikeNote") (EVar "alike")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "located"))) (ELit (LString ""))) (EVar "help")))))
(DTypeSig false "alikeNote" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "alikeNote" ((PList)) (ELit (LString "")))
(DFunDef false "alikeNote" ((PList (PVar "other"))) (EBinOp "++" (EBinOp "++" (ELit (LString "; the same holds for `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`, which is reached too"))))
(DFunDef false "alikeNote" ((PList (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; the same holds for `")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`, which are reached too"))))
(DFunDef false "alikeNote" ((PVar "others")) (EBinOp "++" (EBinOp "++" (ELit (LString "; the same holds for ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "others"))))) (ELit (LString " more built-ins that are reached"))))
(DTypeSig false "testRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "testRefusal" ((PVar "name") (PVar "why") (PVar "alike") (PVar "chain") (PVar "grants")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ownSteps") (EVar "chain"))) (DoLet false false (PVar "via") (EMatch (EVar "own") (arm (PCons PWild (PCons PWild PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString " via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "own")))) (ELit (LString "`")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "quoted") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString "`"))))) (EVar "grants")))) (DoLet false false (PVar "needs") (EMatch (EVar "grants") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "; for what this file's tests perform, the policy writes under `[agent.capabilities]`: ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString "")))))) (DoLet false false (PVar "held") (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "policyHeld")) (EBinOp "++" (EBinOp "++" (ELit (LString ", or hold the VM run to a policy that grants it: `medaka test --engines vm --policy <file>`")) (EApp (EVar "$core.display") (EVar "needs"))) (ELit (LString ""))) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a test reaches the built-in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "via"))) (ELit (LString ", and `medaka test` refuses it on the VM on purpose ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EApp (EVar "alikeNote") (EVar "alike")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "run the tests natively: leave `vm` out of `--engines`")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString "")))))))
(DTypeSig false "ownSteps" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ownSteps" () (EApp (EVar "filter") (ELam ((PVar "step")) (EBinOp "&&" (EBinOp "/=" (EVar "step") (ELit (LString "main"))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "__"))) (EVar "step")))))))
(DTypeSig false "deliberateLoc" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "deliberateLoc" ((PRec "RunTerms" ((rf "asker" (PCon "TestVerb"))) false) PWild PWild PWild) (EVar "None"))
(DFunDef false "deliberateLoc" (PWild (PVar "paths") (PVar "analysis") (PVar "route")) (EApp (EApp (EApp (EVar "userFrameLoc") (EVar "paths")) (EVar "analysis")) (EVar "route")))
(DTypeSig false "policyHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "policyHelp" ((PVar "file")) (EBlock (DoLet false false (PVar "entry") (EIf (EBinOp "==" (EVar "file") (EVar "stdinEntry")) (ELit (LString "-")) (EVar "file"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "run it under a policy that grants it, `medaka run --policy <file> ")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "`"))))))
(DTypeSig false "unheldByPolicy" (TyFun (TyCon "RunTerms") (TyCon "String")))
(DFunDef false "unheldByPolicy" ((PVar "terms")) (EMatch (EFieldAccess (EVar "terms") "policy") (arm (PCon "Some" PWild) () (ELit (LString "; the binary takes no policy: it is held to the row of its own `main`, which `medaka manifest` prints"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "buildHelp" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "buildHelp" ((PVar "profile") (PVar "file")) (EIf (EBinOp "==" (EVar "file") (EVar "stdinEntry")) (ELit (LString "save the program to a file first, then build that file with `medaka build` and run the binary it makes")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "runTargetOf") (EVar "profile")) (arm (PCon "Some" (PVar "t")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`medaka run` evaluates the program with the interpreter whatever its target; build it with `medaka build ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " --target "))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "t")))) (ELit (LString " -o <bin>`, then run `<bin>`")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "build it with `medaka build ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " -o <bin>`, then run `<bin>`"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "userFrameLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "userFrameLoc" ((PVar "paths") (PVar "analysis") (PVar "route")) (EMatch (EApp (EApp (EVar "lastUserStep") (EVar "analysis")) (EVar "route")) (arm (PCon "Some" (PTuple (PVar "mid") (PVar "n"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiModules"))) (ELam ((PVar "decls")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EVar "decls"))) (ELam ((PVar "l")) (EApp (EVar "Some") (EApp (EApp (EVar "inFile") (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "paths"))) (EVar "l")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "namingBindingLoc") (EVar "paths")) (EVar "analysis")) (EVar "route")))))
(DTypeSig false "lastUserStep" (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "lastUserStep" ((PVar "analysis") (PVar "route")) (EApp (EVar "last") (EApp (EApp (EVar "filter") (EApp (EVar "isUserStep") (EVar "analysis"))) (EApp (EVar "initList") (EVar "route")))))
(DTypeSig false "isUserStep" (TyFun (TyCon "TargetInputs") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "isUserStep" ((PVar "analysis") (PTuple (PVar "mid") PWild)) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "lookup") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiModules"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiStdlibOwned")))))
(DTypeSig false "gapCause" (TyFun (TyCon "GapKind") (TyCon "String")))
(DFunDef false "gapCause" ((PCon "GapPermanent")) (ELit (LString "the target cannot provide it, by design")))
(DFunDef false "gapCause" ((PCon "GapBug")) (ELit (LString "this is a gap in the compiler, not in the program")))
(DFunDef false "gapCause" ((PCon "GapTodo")) (ELit (LString "no backend provides it yet")))
(DFunDef false "gapCause" ((PCon "GapDead")) (ELit (LString "no backend lowers it")))
(DFunDef false "gapCause" ((PCon "GapUnported")) (ELit (LString "its lowering for this backend is not written yet")))
(DTypeSig false "gapAdvice" (TyFun (TyCon "RunTerms") (TyFun (TyCon "GapKind") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "gapAdvice" ((PRec "RunTerms" ((rf "asker" (PCon "TestVerb")) (rf "profile" None)) true) PWild (PVar "name")) (EApp (EApp (EVar "testAdvice") (EApp (EVar "profileColumn") (EVar "profile"))) (EVar "name")))
(DFunDef false "gapAdvice" ((PRec "RunTerms" ((rf "profile" None)) true) (PVar "kind") (PVar "name")) (EMatch (ETuple (EApp (EVar "profileColumn") (EVar "profile")) (EVar "kind")) (arm (PTuple (PCon "EvalBackend") PWild) ((GBool (EApp (EApp (EVar "isUnprovidedOn") (EVar "EvalBackend")) (EVar "name")))) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "vmBound")) (ELit (LString "; run it on the default engine: leave `--engine eval` out")) (EApp (EApp (EVar "runAdvice") (EVar "profile")) (EVar "name")))) (arm (PTuple PWild (PCon "GapBug")) () (ELit (LString ""))) (arm PWild () (EIf (EApp (EVar "emitterProvides") (EVar "name")) (ELit (LString "; choose a target that provides it")) (ELit (LString ""))))))
(DTypeSig false "testAdvice" (TyFun (TyCon "Backend") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "testAdvice" ((PVar "column") (PVar "name")) (ELetGroup ((lgb "leaveOut" (clause ((PVar "engine")) (EBinOp "++" (EBinOp "++" (ELit (LString "; leave `")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString "` out of `--engines`, and the native engine runs the file's tests")))))) (EMatch (EVar "column") (arm PWild ((GBool (EApp (EApp (EVar "isUnprovidedOn") (EVar "LlvmBackend")) (EVar "name")))) (ELit (LString ""))) (arm (PCon "LlvmBackend") () (ELit (LString ""))) (arm (PCon "WasmBackend") () (EApp (EVar "leaveOut") (ELit (LString "wasm")))) (arm PWild () (EApp (EVar "leaveOut") (ELit (LString "vm")))))))
(DTypeSig false "runAdvice" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runAdvice" ((PVar "profile") (PVar "name")) (EIf (EApp (EVar "emitterProvides") (EVar "name")) (EMatch (EApp (EVar "runTargetOf") (EVar "profile")) (arm (PCon "Some" (PVar "t")) () (EIf (EApp (EApp (EVar "isUnprovidedOn") (EApp (EVar "profileColumn") (EVar "t"))) (EVar "name")) (EVar "runBuildAdvice") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `medaka run` evaluates the program with the interpreter whatever its target, so `medaka build --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "t")))) (ELit (LString "` runs it on `"))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "t")))) (ELit (LString "`"))))) (arm (PCon "None") () (EVar "runBuildAdvice"))) (ELit (LString ""))))
(DTypeSig false "runBuildAdvice" (TyCon "String"))
(DFunDef false "runBuildAdvice" () (ELit (LString "; `medaka run` evaluates the program with the interpreter, so build it for a target that provides it")))
(DTypeSig false "emitterProvides" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "emitterProvides" ((PVar "name")) (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "isUnprovidedOn") (EVar "LlvmBackend")) (EVar "name")) (EApp (EApp (EVar "isUnprovidedOn") (EVar "WasmBackend")) (EVar "name")))))
(DTypeSig false "runTargetOf" (TyFun (TyCon "TargetProfile") (TyApp (TyCon "Option") (TyCon "TargetProfile"))))
(DFunDef false "runTargetOf" ((PVar "profile")) (EMatch (EApp (EApp (EVar "filter") (EApp (EVar "narrowsTo") (EVar "profile"))) (EApp (EApp (EVar "filterMap") (EVar "profileNamed")) (EVar "profileNames"))) (arm (PCons (PVar "t") PWild) () (EApp (EVar "Some") (EVar "t"))) (arm (PList) () (EVar "None"))))
(DTypeSig false "narrowsTo" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "TargetProfile") (TyCon "Bool"))))
(DFunDef false "narrowsTo" ((PVar "profile") (PVar "t")) (EBinOp "&&" (EApp (EVar "buildable") (EVar "t")) (EBinOp "==" (EApp (EVar "profileName") (EApp (EVar "runProfile") (EApp (EVar "Some") (EVar "t")))) (EApp (EVar "profileName") (EVar "profile")))))
(DTypeSig false "profileNamed" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "TargetProfile"))))
(DFunDef false "profileNamed" ((PVar "n")) (EMatch (EApp (EVar "lookupProfile") (EVar "n")) (arm (PCon "Ok" (PVar "p")) () (EApp (EVar "Some") (EVar "p"))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTypeSig false "namingBindingLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "namingBindingLoc" ((PVar "paths") (PVar "analysis") (PVar "route")) (EMatch (EApp (EApp (EApp (EVar "bindingDefinitionLoc") (EVar "paths")) (EVar "analysis")) (EVar "route")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls")))))
(DTypeSig false "bindingDefinitionLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "bindingDefinitionLoc" ((PVar "paths") (PVar "analysis") (PVar "route")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lastBindingStep") (EVar "route"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "mid") (PVar "n")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiModules"))) (ELam ((PVar "decls")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EVar "decls"))) (ELam ((PVar "l")) (EApp (EVar "Some") (EApp (EApp (EVar "inFile") (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "paths"))) (EVar "l"))))))))))))
(DTypeSig false "lastBindingStep" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "lastBindingStep" ((PList (PVar "step") PWild)) (EApp (EVar "Some") (EVar "step")))
(DFunDef false "lastBindingStep" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastBindingStep") (EVar "rest")))
(DFunDef false "lastBindingStep" ((PList)) (EVar "None"))
(DTypeSig false "definitionLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "definitionLoc" (PWild (PList)) (EVar "None"))
(DFunDef false "definitionLoc" ((PVar "n") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "definitionLoc" ((PVar "n") (PCons (PCon "DFunDef" PWild (PVar "m") PWild PWild (PVar "l") PWild) (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EApp (EVar "Some") (EVar "l")) (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EVar "rest"))))
(DFunDef false "definitionLoc" ((PVar "n") (PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "letBindName") (EVar "b")) (EVar "n")))) (EVar "binds")) (arm (PCons (PCon "LetBind" PWild PWild (PVar "l") PWild) PWild) () (EApp (EVar "Some") (EVar "l"))) (arm (PList) () (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EVar "rest")))))
(DFunDef false "definitionLoc" ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EVar "rest")))
(DTypeSig false "reachRoute" (TyFun (TyCon "RunAsker") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "reachRoute" ((PCon "TestVerb") (PCons (PLit (LString "main")) (PVar "rest"))) (EMatch (EApp (EVar "ownSteps") (EVar "rest")) (arm (PAs "own" (PCons PWild (PCons PWild PWild))) () (EBinOp "++" (EBinOp "++" (ELit (LString " from a test, via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "own")))) (ELit (LString "`")))) (arm PWild () (ELit (LString " from a test")))))
(DFunDef false "reachRoute" (PWild (PList PWild)) (ELit (LString " from a top-level value, impl method, interface default or top-level let group")))
(DFunDef false "reachRoute" (PWild (PCons (PLit (LString "main")) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (ELit (LString " via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EBinOp "::" (ELit (LString "main")) (EVar "rest"))))) (ELit (LString "`"))))
(DFunDef false "reachRoute" (PWild (PVar "chain")) (EBinOp "++" (EBinOp "++" (ELit (LString " from a top-level value, impl method, interface default or top-level let group, via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "chain")))) (ELit (LString "`"))))
(DTypeSig false "inFile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "inFile" ((PCon "Some" (PVar "f")) (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))
(DFunDef false "inFile" ((PCon "None") (PVar "l")) (EVar "l"))
(DTypeSig false "isGatedAtom" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "isGatedAtom" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "origin") (arm (PCon "OriginModule" PWild) () (EVar "False")) (arm PWild () (EApp (EVar "isGatedLabel") (EFieldAccess (EVar "a") "label")))))
(DTypeSig false "refusalDiag" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Diag")))))))
(DFunDef false "refusalDiag" ((PVar "profile") (PVar "analysis") (PVar "atoms") (PVar "labels") (PVar "lines")) (EBlock (DoLet false false (PVar "refused") (EApp (EApp (EVar "filter") (ELam ((PVar "a")) (EBinOp "&&" (EApp (EVar "isGatedAtom") (EVar "a")) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "a") "label")) (EVar "labels"))))) (EVar "atoms"))) (DoLet false false (PVar "chain") (EApp (EApp (EApp (EVar "chainTo") (EVar "analysis")) (EVar "ofLabel")) (EVar "refused"))) (DoLet false false (PVar "route") (EMatch (EVar "chain") (arm (PCons PWild (PCons PWild PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString " via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "chain")))) (ELit (LString "`")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "notProven") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "trim") (EVar "l"))))) (EVar "lines")))) (DoLet false false (PVar "printed") (EMatch (EFieldAccess (EVar "analysis") "tiAutoPrintCall") (arm (PCon "Some" PWild) () (ELit (LString "; `main` is a value other than `Unit`, so it is printed with `println`"))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetCapabilityCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`main` performs ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "frozenRowText") (EVar "atoms")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "route"))) (ELit (LString ", and the target `"))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "` does not grant "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labels")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "notProven"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "printed"))) (ELit (LString "")))) (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls"))))))
(DTypeSig false "missingEntryDiag" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyCon "Diag"))))
(DFunDef false "missingEntryDiag" ((PVar "profile") (PVar "file")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetCapabilityCode")) (EBinOp "++" (EBinOp "++" (ELit (LString "no `main` entry found, so there is nothing to check against the target `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "`; add `main = ...`")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))))))
(DTypeSig false "entryLoc" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "entryLoc" ((PVar "decls")) (EMatch (EApp (EVar "mainSigLoc") (EVar "decls")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "mainDefLoc") (EVar "decls")))))
(DTypeSig false "mainSigLoc" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "mainSigLoc" ((PList)) (EVar "None"))
(DFunDef false "mainSigLoc" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "mainSigLoc") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "mainSigLoc" ((PCons (PCon "DTypeSig" PWild (PLit (LString "main")) PWild (PVar "l")) PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "mainSigLoc" ((PCons PWild (PVar "rest"))) (EApp (EVar "mainSigLoc") (EVar "rest")))
(DTypeSig false "mainDefLoc" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "mainDefLoc" ((PList)) (EVar "None"))
(DFunDef false "mainDefLoc" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "mainDefLoc") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "mainDefLoc" ((PCons (PCon "DFunDef" PWild (PLit (LString "main")) PWild PWild (PVar "l") PWild) PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "mainDefLoc" ((PCons PWild (PVar "rest"))) (EApp (EVar "mainDefLoc") (EVar "rest")))
(DTypeSig true "unsuppliedBindings" (TyFun (TyCon "TargetProfile") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "unsuppliedBindings" ((PVar "profile") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PVar "declaring") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EBinOp "&&" (EBinOp "/=" (EVar "mid") (ELit (LString "runtime"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "externDecls") (EVar "decls")))))) (EVar "modules"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "writesLoader") (EVar "profile"))) (EApp (EVar "isEmpty") (EVar "declaring"))) (EListLit) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EApp (EVar "reachedExternChains") (EApp (EVar "externRootsOf") (EApp (EVar "profileColumn") (EVar "profile")))) (EVar "None")) (EVar "core")) (EVar "modules"))) (DoLet false true (PVar "isReached") (ELam ((PVar "mid")) (ELam ((PVar "ed")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookup") (ETuple (EVar "mid") (EFieldAccess (EVar "ed") "edName"))) (EVar "reached")))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EVar "map") (ELam ((PVar "ed")) (EFieldAccess (EVar "ed") "edName"))) (EApp (EApp (EVar "filter") (EApp (EVar "isReached") (EVar "mid"))) (EApp (EVar "externDecls") (EVar "decls")))))) (EVar "declaring"))) (DoExpr (EMatch (EVar "names") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EApp (EApp (EVar "withHelp") (EApp (EVar "Some") (ELit (LString "write the entry by hand and have it call `run({ bindings })`: docs/ops/EDGE-DEPLOY.md, \"Limits and known gaps\"")))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WBindingNotSupplied")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the loader this build writes for the target `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "` passes no bindings, so the program fails when it calls "))) (EApp (EVar "$core.display") (EApp (EVar "externsNamed") (EVar "names")))) (ELit (LString "")))) (EApp (EApp (EVar "andThen") (EApp (EVar "last") (EVar "modules"))) (EBinOp ">>" (EVar "snd") (EVar "entryLoc"))))))))))))))
(DTypeSig false "externsNamed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "externsNamed" ((PVar "names")) (EBlock (DoLet false false (PVar "quoted") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names")))) (DoExpr (EMatch (EVar "names") (arm (PList PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "the extern ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "one of the externs ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString ""))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveOutputs" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "CapabilityManifest" true) (mem "ManifestRequest" true) (mem "ManifestLookup" true) (mem "InvocationProtocol" true) (mem "FrozenAtom" true) (mem "FrozenAuthority" true) (mem "lookupManifest" false))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "Permit" true) (mem "manifestAllowed" false) (mem "manifestAllowedBy" false) (mem "permitAmong" false) (mem "qualifiedLabel" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "setCardCap" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "mainEntryKey" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "GrantLine" true) (mem "capabilityGrants" false) (mem "frozenAtomText" false) (mem "frozenRowText" false) (mem "isBuiltinAtom" false) (mem "policyLabels" false) (mem "unplacedKey" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "RunPolicy" true) (mem "decidingEntries" false) (mem "entryCount" false) (mem "policyEntries" false) (mem "policyKey" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true) (mem "profileColumn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "ExternBind" true) (mem "ExternDecl" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "bareDecl" false) (mem "externBindings" false) (mem "letBindName" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "declaredNames" false))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "unprovidedOn" false) (mem "isUnprovidedOn" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "GapKind" true) (mem "gapKindName" false) (mem "needsProcess" false) (mem "policyHeld" false) (mem "vmBound" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "HostRuns" true) (mem "TargetProfile" false) (mem "writesLoader" false) (mem "buildable" false) (mem "lookupProfile" false) (mem "profileName" false) (mem "profileNames" false) (mem "profileGrants" false) (mem "profileBindingHost" false) (mem "profileHostRuns" false) (mem "isGatedLabel" false) (mem "ioJoinGrants" false) (mem "runProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "DeclFacts" true))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true) (mem "ExternUse" true))))
(DUse false (UseGroup ("ir" "extern_uses") ((mem "collectExternUses" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternBindingKind" true))))
(DUse false (UseGroup ("ir" "dce") ((mem "ReachRoots" true) (mem "declaresBuiltins" false) (mem "reachedExternChains" false) (mem "reachedExternRoutes" false) (mem "runtimeUnit" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseGroup ("types" "effect_policy") ((mem "PolicyVerdict" true) (mem "ofLabel" false) (mem "refusedLike" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkedFfiExternTypeNames" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "TargetInputs" true) (mem "declaredText" false) (mem "effectRoute" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "FileDiags" true) (mem "Diag" true) (mem "Severity" true) (mem "mkDiag" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "ppDiagCliOfFile" false) (mem "readFileSafe" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjFoldIntoFile" false))))
(DUse false (UseGroup ("support" "util") ((mem "isNonEmptyL" false) (mem "lookupAssoc" false) (mem "joinWith" false) (mem "dedup" false) (mem "dedupBy" false) (mem "contains" false) (mem "anyList" false) (mem "initList" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false) (mem "trim" false))))
(DUse false (UseGroup ("list") ((mem "unique" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "stdinEntry" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "last" false) (mem "partition" false))))
(DTypeSig false "targetCapabilityCode" (TyCon "DiagCode"))
(DFunDef false "targetCapabilityCode" () (EVar "TTargetCapability"))
(DTypeSig false "targetNoBindingCode" (TyCon "DiagCode"))
(DFunDef false "targetNoBindingCode" () (EVar "TTargetNoBinding"))
(DTypeSig false "targetNotProvidedCode" (TyCon "DiagCode"))
(DFunDef false "targetNotProvidedCode" () (EVar "TTargetNotProvided"))
(DTypeSig false "runPolicyCode" (TyCon "DiagCode"))
(DFunDef false "runPolicyCode" () (EVar "TRunPolicy"))
(DData Public "RunTerms" () ((variant "RunTerms" (ConNamed (field "profile" (TyCon "TargetProfile")) (field "policy" (TyApp (TyCon "Option") (TyCon "RunPolicy"))) (field "vm" (TyCon "Bool")) (field "asker" (TyCon "RunAsker"))))) ())
(DData Public "RunAsker" () ((variant "RunVerb" (ConPos)) (variant "TestVerb" (ConPos))) ())
(DTypeSig true "profileAlone" (TyFun (TyCon "RunAsker") (TyFun (TyCon "TargetProfile") (TyCon "RunTerms"))))
(DFunDef false "profileAlone" ((PVar "asker") (PVar "profile")) (ERecordCreate "RunTerms" ((fa "profile" (EVar "profile")) (fa "policy" (EVar "None")) (fa "vm" (EVar "True")) (fa "asker" (EVar "asker")))))
(DTypeSig true "targetRefusal" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "targetRefusal" ((PVar "profile")) (EApp (EVar "runRefusal") (EApp (EApp (EVar "profileAlone") (EVar "RunVerb")) (EVar "profile"))))
(DTypeSig true "runRefusal" (TyFun (TyCon "RunTerms") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "runRefusal" ((PVar "terms") (PVar "file") (PVar "paths") (PVar "analysis")) (EBlock (DoLet false false (PVar "entry") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "main"))))) (EApp (EApp (EVar "declaredNames") (EVar "NsValue")) (EFieldAccess (EVar "analysis") "tiEntryDecls"))) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "main"))) (EFieldAccess (EVar "analysis") "tiSchemes")) (EVar "None"))) (DoExpr (EMatch (EVar "entry") (arm (PCon "None") () (EListLit (EApp (EApp (EVar "missingEntryDiag") (EFieldAccess (EVar "terms") "profile")) (EVar "file")))) (arm (PCon "Some" (PVar "sch")) () (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EApp (EVar "bindingRefusals") (EVar "terms")) (EVar "paths")) (EVar "analysis"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "capabilityRefusal") (EFieldAccess (EVar "terms") "profile")) (EVar "analysis")) (EVar "sch")) (arm (PCon "Some" (PVar "d")) () (EMatch (EVar "bound") (arm (PList) () (EListLit (EVar "d"))) (arm (PVar "ds") () (EVar "ds")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "policyRefusal") (EVar "terms")) (EVar "analysis")) (arm (PCon "Some" (PVar "d")) () (EBinOp "++" (EVar "bound") (EListLit (EVar "d")))) (arm (PCon "None") () (EBinOp "++" (EVar "bound") (EApp (EApp (EApp (EApp (EVar "builtinRefusals") (EVar "terms")) (EVar "file")) (EVar "paths")) (EVar "analysis"))))))))))))))
(DTypeSig true "targetDiagFile" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "targetDiagFile" ((PVar "entry") (PCon "Diag" PWild PWild PWild (PCon "Some" (PCon "Loc" (PVar "f") PWild PWild PWild PWild)) PWild PWild PWild)) (EIf (EBinOp "==" (EVar "f") (ELit (LString ""))) (EVar "entry") (EVar "f")))
(DFunDef false "targetDiagFile" ((PVar "entry") PWild) (EVar "entry"))
(DTypeSig true "ppTargetDiag" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "ppTargetDiag" ((PVar "entry") (PVar "entrySrc") (PVar "d")) (EIf (EApp (EVar "unlocated") (EVar "d")) (EApp (EApp (EVar "ppDiagCliOfFile") (EVar "entry")) (EVar "d")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "targetDiagFile") (EVar "entry")) (EVar "d"))) (DoLet false false (PVar "src") (EIf (EBinOp "==" (EVar "file") (EVar "entry")) (EVar "entrySrc") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (EApp (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file")) (EVar "d"))))))
(DTypeSig false "unlocated" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "unlocated" ((PCon "Diag" PWild PWild PWild (PCon "None") PWild PWild PWild)) (EVar "True"))
(DFunDef false "unlocated" (PWild) (EVar "False"))
(DTypeSig true "foldTargetDiags" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyCon "FileDiags")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "FileDiags"))))))))
(DFunDef false "foldTargetDiags" ((PVar "entry") (PVar "entrySrc") (PVar "xs0") (PVar "files0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "files")) (EVar "files")) (clause ((PCons (PVar "d") (PVar "ds")) (PVar "files")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "targetDiagFile") (EVar "entry")) (EVar "d"))) (DoLet false false (PVar "folded") (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "other")) (EBinOp "==" (EFieldAccess (EVar "other") "path") (EVar "file")))) (EVar "files")) (EApp (EApp (EApp (EVar "cjFoldIntoFile") (EVar "file")) (EListLit (EVar "d"))) (EVar "files")) (EBlock (DoLet false false (PVar "src") (EIf (EBinOp "==" (EVar "file") (EVar "entry")) (EVar "entrySrc") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (EBinOp "++" (EVar "files") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "file")) (fa "source" (EVar "src")) (fa "diags" (EListLit (EVar "d"))))))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "ds")) (EVar "folded"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "files0"))))
(DTypeSig false "capabilityRefusal" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "TargetInputs") (TyFun (TyCon "Scheme") (TyApp (TyCon "Option") (TyCon "Diag"))))))
(DFunDef false "capabilityRefusal" ((PVar "profile") (PVar "analysis") (PVar "_sch")) (EBlock (DoLet false false (PVar "request") (ERecordCreate "ManifestRequest" ((fa "entry" (EApp (EVar "mainEntryKey") (EFieldAccess (EVar "analysis") "tiModules"))) (fa "protocol" (EVar "ExecutedMain"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifestRequests")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifests")) (arm (PCon "Published" (PVar "manifest")) () (EApp (EApp (EApp (EVar "manifestCapabilityRefusal") (EVar "profile")) (EVar "analysis")) (EVar "manifest"))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetCapabilityCode")) (ELit (LString "missing checked ExecutedMain manifest"))) (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls")))))))))
(DTypeSig false "manifestCapabilityRefusal" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "TargetInputs") (TyFun (TyCon "CapabilityManifest") (TyApp (TyCon "Option") (TyCon "Diag"))))))
(DFunDef false "manifestCapabilityRefusal" ((PVar "profile") (PVar "analysis") (PVar "manifest")) (EBlock (DoLet false false (PVar "summary") (EFieldAccess (EVar "manifest") "atoms")) (DoLet false false (PVar "atoms") (EApp (EApp (EMethodRef "filter") (EVar "isGatedAtom")) (EVar "summary"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "manifestAllowed") (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doEffectDomains")) (ERecordUpdate (EVar "manifest") ((fa "atoms" (EVar "atoms"))))) (EApp (EVar "profileGrants") (EVar "profile"))) (arm (PCon "PolicyAdmitted") () (EVar "None")) (arm (PCon "PolicyRefused" (PVar "labels") (PVar "lines")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "refusalDiag") (EVar "profile")) (EVar "analysis")) (EVar "atoms")) (EApp (EVar "dedup") (EVar "labels"))) (EVar "lines"))))))))
(DTypeSig false "policyRefusal" (TyFun (TyCon "RunTerms") (TyFun (TyCon "TargetInputs") (TyApp (TyCon "Option") (TyCon "Diag")))))
(DFunDef false "policyRefusal" ((PVar "terms") (PVar "analysis")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "terms") "policy")) (ELam ((PVar "policy")) (ELet false (PVar "request") (ERecordCreate "ManifestRequest" ((fa "entry" (EApp (EVar "mainEntryKey") (EFieldAccess (EVar "analysis") "tiModules"))) (fa "protocol" (EVar "ExecutedMain")))) (EMatch (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifestRequests")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifests")) (arm (PCon "Published" (PVar "manifest")) () (EBlock (DoLet false false (PVar "domains") (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doEffectDomains")) (DoLet false false (PVar "granted") (EApp (EApp (EVar "decidingEntries") (EVar "domains")) (EVar "policy"))) (DoLet false false (PVar "held") (ERecordUpdate (EVar "manifest") ((fa "atoms" (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "isHeld") (EFieldAccess (EVar "terms") "asker")) (EVar "policy"))) (EFieldAccess (EVar "manifest") "atoms")))))) (DoLet false true (PVar "admits") (ELam ((PVar "a")) (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "a")) (EApp (EVar "granted") (EVar "a"))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "manifestAllowedBy") (EVar "domains")) (EVar "held")) (EVar "granted")) (arm (PCon "PolicyAdmitted") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "message")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "runPolicyCode")) (EVar "message")) (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls"))))) (EApp (EApp (EApp (EVar "unplacedKey") (EVar "policy")) (EVar "analysis")) (EFieldAccess (EVar "held") "atoms")))) (arm (PCon "PolicyRefused" PWild (PVar "lines")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "policyDiag") (EFieldAccess (EVar "terms") "asker")) (EVar "policy")) (EVar "analysis")) (EFieldAccess (EVar "manifest") "atoms")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "refusedPart") (EVar "admits"))) (EFieldAccess (EVar "held") "atoms"))) (EVar "lines")))))))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "runPolicyCode")) (ELit (LString "missing checked ExecutedMain manifest"))) (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls"))))))))))
(DTypeSig false "refusedPart" (TyFun (TyFun (TyCon "FrozenAtom") (TyCon "Bool")) (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "Option") (TyCon "FrozenAtom")))))
(DFunDef false "refusedPart" ((PVar "admits") (PVar "atom")) (EIf (EApp (EVar "admits") (EVar "atom")) (EVar "None") (EMatch (EFieldAccess (EVar "atom") "authority") (arm (PCon "FrozenJoin" (PVar "members")) () (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "admits") (ERecordUpdate (EVar "atom") ((fa "authority" (EVar "m")))))))) (EVar "members")) (arm (PList) () (EApp (EVar "Some") (EVar "atom"))) (arm (PList (PVar "one")) () (EApp (EVar "Some") (ERecordUpdate (EVar "atom") ((fa "authority" (EVar "one")))))) (arm (PVar "refused") () (EApp (EVar "Some") (ERecordUpdate (EVar "atom") ((fa "authority" (EApp (EVar "FrozenJoin") (EVar "refused"))))))))) (arm PWild () (EApp (EVar "Some") (EVar "atom"))))))
(DTypeSig false "testPolicyLines" (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testPolicyLines" ((PVar "analysis")) (EBlock (DoLet false false (PVar "request") (ERecordCreate "ManifestRequest" ((fa "entry" (EApp (EVar "mainEntryKey") (EFieldAccess (EVar "analysis") "tiModules"))) (fa "protocol" (EVar "ExecutedMain"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifestRequests")) (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doManifests")) (arm (PCon "Published" (PVar "manifest")) () (EBlock (DoLet false false (PVar "wanted") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isHarnessAtom") (EVar "a"))))) (EFieldAccess (EVar "manifest") "atoms"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "line"))) (EApp (EApp (EApp (EVar "capabilityGrants") (ELam (PWild) (EVar "False"))) (EFieldAccess (EVar "manifest") "atoms")) (EVar "wanted"))))))) (arm PWild () (EListLit))))))
(DTypeSig false "isHeld" (TyFun (TyCon "RunAsker") (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))))
(DFunDef false "isHeld" ((PCon "RunVerb") PWild PWild) (EVar "True"))
(DFunDef false "isHeld" ((PCon "TestVerb") (PVar "policy") (PVar "atom")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isHarnessAtom") (EVar "atom"))) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "atom") "label")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "policy") "grants")))))
(DTypeSig false "isHarnessAtom" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "isHarnessAtom" ((PVar "a")) (EBinOp "&&" (EApp (EVar "isBuiltinAtom") (EVar "a")) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "a") "label")) (EListLit (ELit (LString "Stdout")) (ELit (LString "Stderr")) (ELit (LString "Rand"))))))
(DTypeSig false "policyDiag" (TyFun (TyCon "RunAsker") (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Diag"))))))))
(DFunDef false "policyDiag" ((PCon "TestVerb") (PVar "policy") (PVar "analysis") (PVar "atoms") (PVar "refused") (PVar "lines")) (EBlock (DoLet false false (PVar "chain") (EApp (EVar "ownSteps") (EApp (EApp (EApp (EVar "chainTo") (EVar "analysis")) (EApp (EApp (EVar "refusedByPolicy") (EVar "policy")) (EVar "analysis"))) (EVar "refused")))) (DoLet false false (PVar "route") (EMatch (EVar "chain") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString " via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "chain")))) (ELit (LString "`")))))) (DoLet false false (PVar "detail") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "trim") (EVar "l"))))) (EVar "lines")))) (DoExpr (EApp (EApp (EVar "withHelp") (EApp (EApp (EApp (EApp (EVar "grantHelp") (EVar "policy")) (EVar "analysis")) (EVar "atoms")) (EVar "refused"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "runPolicyCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a test performs ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "frozenRowText") (EVar "atoms")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "route"))) (ELit (LString ", which the policy `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` does not grant; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "grantedText") (EVar "policy")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaredText") (EVar "policy")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString "")))) (EVar "None"))))))
(DFunDef false "policyDiag" ((PCon "RunVerb") (PVar "policy") (PVar "analysis") (PVar "atoms") (PVar "refused") (PVar "lines")) (EBlock (DoLet false false (PVar "chain") (EApp (EApp (EApp (EVar "chainTo") (EVar "analysis")) (EApp (EApp (EVar "refusedByPolicy") (EVar "policy")) (EVar "analysis"))) (EVar "refused"))) (DoLet false false (PVar "route") (EMatch (EVar "chain") (arm (PCons PWild (PCons PWild PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString " via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "chain")))) (ELit (LString "`")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "detail") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "trim") (EVar "l"))))) (EVar "lines")))) (DoLet false false (PVar "printed") (EMatch (EFieldAccess (EVar "analysis") "tiAutoPrintCall") (arm (PCon "Some" PWild) () (ELit (LString "; `main` is a value other than `Unit`, so it is printed with `println`"))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "withHelp") (EApp (EApp (EApp (EApp (EVar "grantHelp") (EVar "policy")) (EVar "analysis")) (EVar "atoms")) (EVar "refused"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "runPolicyCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`main` performs ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "frozenRowText") (EVar "atoms")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "route"))) (ELit (LString ", which the policy `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "` does not grant; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "grantedText") (EVar "policy")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaredText") (EVar "policy")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "printed"))) (ELit (LString "")))) (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls")))))))
(DTypeSig false "chainTo" (TyFun (TyCon "TargetInputs") (TyFun (TyFun (TyCon "FrozenAtom") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "chainTo" ((PVar "analysis") (PVar "wanted") (PVar "refused")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EApp (EVar "effectRoute") (EVar "analysis")) (ELit (LString "main"))) (EApp (EApp (EMethodRef "map") (EVar "wanted")) (EVar "refused")))))
(DTypeSig false "refusedByPolicy" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyCon "FrozenAtom") (TyFun (TyCon "Atom") (TyCon "Bool"))))))
(DFunDef false "refusedByPolicy" ((PVar "policy") (PVar "analysis")) (EBlock (DoLet false false (PVar "domains") (EFieldAccess (EFieldAccess (EVar "analysis") "tiOutputs") "doEffectDomains")) (DoExpr (EApp (EApp (EVar "refusedLike") (EVar "domains")) (EApp (EApp (EVar "decidingEntries") (EVar "domains")) (EVar "policy"))))))
(DTypeSig false "withHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Diag") (TyCon "Diag"))))
(DFunDef false "withHelp" ((PVar "help") (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") PWild (PVar "fix") (PVar "others"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "others")))
(DTypeSig false "grantHelp" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "grantHelp" ((PVar "policy") (PVar "analysis") (PVar "atoms") (PVar "refused")) (EBlock (DoLet false true (PVar "keyedApart") (ELam ((PVar "a")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isBuiltinAtom") (EVar "a"))) (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EApp (EVar "Some") (EApp (EVar "qualifiedLabel") (EVar "a"))))))) (DoLet false false (PVar "grants") (EApp (EApp (EApp (EVar "capabilityGrants") (EVar "keyedApart")) (EVar "atoms")) (EVar "refused"))) (DoLet false false (PVar "shorthand") (EApp (EVar "ioLabels") (EVar "atoms"))) (DoLet false false (PVar "throughIo") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "g")) (EApp (EApp (EVar "contains") (EFieldAccess (EFieldAccess (EVar "g") "granted") "label")) (EVar "shorthand")))) (EVar "grants"))) (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EFieldAccess (EVar "g") "granted") "label")) (EVar "shorthand"))))) (EVar "grants"))) (DoLet false false (PVar "writers") (EApp (EApp (EApp (EApp (EVar "signaturesNaming") (ELam (PWild) (ELit (LString "IO")))) (EVar "policy")) (EVar "analysis")) (EVar "refused"))) (DoExpr (EMatch (EBinOp "++" (EApp (EApp (EApp (EVar "grantLines") (EVar "policy")) (EApp (EApp (EApp (EApp (EVar "signaturesNaming") (ELam ((PVar "l")) (EVar "l"))) (EVar "policy")) (EVar "analysis")) (EVar "refused"))) (EVar "named")) (EApp (EApp (EVar "shorthandNote") (EApp (EVar "isNonEmptyL") (EVar "throughIo"))) (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EFieldAccess (EFieldAccess (EVar "g") "granted") "label")) (EVar "writers"))))) (EVar "throughIo"))))) (arm (PList) () (EVar "None")) (arm (PVar "parts") () (EApp (EVar "Some") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EVar "parts"))))))))
(DTypeSig false "ioLabels" (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioLabels" ((PVar "atoms")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "ioJoinGrants") (EUnOp "!" (EVar "selectedProfile"))))) (DoLet false false (PVar "performed") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "a")) (EBinOp "&&" (EApp (EVar "isBuiltinAtom") (EVar "a")) (EApp (EVar "isWholeAtom") (EVar "a"))))) (EVar "atoms"))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "l")) (EApp (EApp (EDictApp "any") (ELam ((PVar "a")) (EBinOp "==" (EFieldAccess (EVar "a") "label") (EVar "l")))) (EVar "performed")))) (EVar "labels")) (EVar "labels") (EListLit)))))
(DTypeSig false "isWholeAtom" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "isWholeAtom" ((PVar "a")) (EBinOp "==" (EApp (EVar "frozenAtomText") (EVar "a")) (EFieldAccess (EVar "a") "label")))
(DTypeSig false "grantLines" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "GrantLine")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "grantLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "grantLines" ((PVar "policy") (PVar "wide") (PVar "grants")) (EBlock (DoLet false false (PVar "which") (EMatch (EVar "grants") (arm (PList PWild) () (ELit (LString "it"))) (arm PWild () (ELit (LString "them"))))) (DoLet false false (PVar "lines") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "line"))) (ELit (LString "`"))))) (EVar "grants")))) (DoLet false false (PVar "notes") (EApp (EVar "stringConcat") (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "grantNote") (EVar "policy")) (EVar "wide"))) (EVar "grants"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "grant ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " under `[agent.capabilities]` with "))) (EApp (EVar "$core.display") (EVar "lines"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "notes"))) (ELit (LString "")))))))
(DTypeSig false "shorthandNote" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "shorthandNote" ((PCon "False") PWild) (EListLit))
(DFunDef false "shorthandNote" ((PCon "True") (PVar "names")) (EBlock (DoLet false false (PVar "writer") (EMatch (EVar "names") (arm (PList) () (ELit (LString "a type on the way"))) (arm PWild () (EApp (EVar "signaturesOf") (EVar "names"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "`IO` in ")) (EApp (EVar "$core.display") (EVar "writer"))) (ELit (LString " stands for every label the target grants, so write the labels performed in its place: with `<IO>` taken off, `medaka check` names them")))))))
(DTypeSig false "grantNote" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "GrantLine") (TyCon "String")))))
(DFunDef false "grantNote" ((PVar "policy") (PVar "wide") (PRec "GrantLine" ((rf "granted" None) (rf "key" None) (rf "line" None)) false)) (EBlock (DoLet false false (PVar "label") (EFieldAccess (EVar "granted") "label")) (DoLet false false (PVar "keyed") (EIf (EBinOp "==" (EVar "key") (EVar "label")) (EVar "label") (EApp (EVar "qualifiedLabel") (EVar "granted")))) (DoLet false false (PVar "held") (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "granted")) (EApp (EVar "Some") (EVar "keyed"))) (EBinOp ">" (EApp (EApp (EVar "entryCount") (EVar "policy")) (EVar "granted")) (ELit (LInt 0))))) (DoLet false false (PVar "whole") (EApp (EApp (EVar "endsWith") (ELit (LString " = true"))) (EVar "line"))) (DoLet false false (PVar "writable") (EBinOp "&&" (EVar "held") (EBinOp "<=" (EApp (EApp (EVar "entryCount") (EVar "policy")) (EVar "granted")) (EVar "shownEntries")))) (DoExpr (EMatch (ETuple (EVar "whole") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "label")) (EVar "wide")))) (arm (PTuple (PCon "True") (PAs "names" (PCons PWild PWild))) ((GBool (EApp (EVar "not") (EVar "writable")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "signatureNote") (EVar "label")) (EVar "names")))) (ELit (LString "; naming there only the values "))) (EApp (EVar "$core.display") (EApp (EVar "performers") (EVar "names")))) (ELit (LString " lets a narrower grant cover it, and so does naming the parameter that carries a value passed in, "))) (EApp (EVar "$core.display") (EApp (EVar "parameterForm") (EVar "label")))) (ELit (LString "")))) (arm (PTuple (PCon "True") (PAs "names" (PCons PWild PWild))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "signatureNote") (EVar "label")) (EVar "names")))) (ELit (LString "; if "))) (EApp (EVar "$core.display") (EApp (EVar "performers") (EVar "names")))) (ELit (LString " no more than the policy grants, write that there, `<"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "grantedEntries") (EVar "policy")) (EVar "keyed")) (EVar "granted")))) (ELit (LString ">`, and the policy covers it as it is; for a value passed in, name the parameter that carries it, "))) (EApp (EVar "$core.display") (EApp (EVar "parameterForm") (EVar "label")))) (ELit (LString ", and each call performs only the value it passes")))) (arm PWild ((GBool (EApp (EVar "not") (EVar "held")))) (ELit (LString ""))) (arm (PTuple (PCon "True") (PList)) () (EBinOp "++" (EBinOp "++" (ELit (LString "; `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` takes `true` because no narrower value covers what the program does")))) (arm (PTuple (PCon "False") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "; `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` takes a list, so keep the values it has"))))))))
(DTypeSig false "signatureNote" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "signatureNote" ((PVar "label") (PVar "names")) (EBlock (DoLet false false (PVar "declare") (EMatch (EVar "names") (arm (PList PWild) () (ELit (LString "declares"))) (arm PWild () (ELit (LString "declare"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` takes `true` because "))) (EApp (EVar "$core.display") (EApp (EVar "signaturesOf") (EVar "names")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "declare"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` with no argument, which is every value of it"))))))
(DTypeSig false "signaturesOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "signaturesOf" ((PVar "names")) (EBlock (DoLet false false (PVar "quoted") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names")))) (DoExpr (EMatch (EVar "names") (arm (PList PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "the signatures of ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString ""))))))))
(DTypeSig false "parameterForm" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parameterForm" ((PVar "label")) (EBinOp "++" (EBinOp "++" (ELit (LString "`(p : String) -> <")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " p>`"))))
(DTypeSig false "performers" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "performers" ((PList (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` performs"))))
(DFunDef false "performers" (PWild) (ELit (LString "they perform")))
(DTypeSig false "signaturesNaming" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "signaturesNaming" ((PVar "written") (PVar "policy") (PVar "analysis") (PVar "refused")) (EBlock (DoLet false true (PVar "declarers") (ELam ((PVar "atom")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") (PVar "name"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiStdlibOwned"))) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "declaresWhole") (EVar "name")) (EApp (EVar "written") (EFieldAccess (EVar "atom") "label")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiModules"))))))) (EApp (EApp (EApp (EVar "effectRoute") (EVar "analysis")) (ELit (LString "main"))) (EListLit (EApp (EApp (EApp (EVar "refusedByPolicy") (EVar "policy")) (EVar "analysis")) (EVar "atom"))))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EFieldAccess (EVar "a") "label") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "declarers") (EVar "a")))))) (EVar "refused")))))
(DTypeSig false "declaresWhole" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool")))))
(DFunDef false "declaresWhole" ((PVar "name") (PVar "label") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "n") (PVar "t") PWild) () (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EBinOp "&&" (EApp (EVar "isWhole") (EFieldAccess (EVar "a") "eatParam")) (EBinOp "==" (EFieldAccess (EVar "a") "eatLabel") (EVar "label"))))) (EApp (EVar "performedAtoms") (EVar "t"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isWhole" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isWhole" ((PCon "EPTop")) (EVar "True"))
(DFunDef false "isWhole" (PWild) (EVar "False"))
(DTypeSig false "performedAtoms" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))
(DFunDef false "performedAtoms" ((PCon "TyFun" PWild (PVar "result"))) (EApp (EVar "performedAtoms") (EVar "result")))
(DFunDef false "performedAtoms" ((PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EVar "atoms") (EApp (EVar "performedAtoms") (EVar "t"))))
(DFunDef false "performedAtoms" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "performedAtoms") (EVar "t")))
(DFunDef false "performedAtoms" (PWild) (EListLit))
(DTypeSig false "grantedText" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyCon "String"))))
(DFunDef false "grantedText" ((PVar "policy") (PVar "refused")) (EBlock (DoLet false false (PVar "grants") (EMatch (EApp (EApp (EVar "grantsUsed") (EVar "policy")) (EVar "refused")) (arm (PList) () (EListLit)) (arm (PVar "held") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "grants ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "held")))) (ELit (LString ""))))))) (DoLet false false (PVar "ungranted") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "a")) (EBinOp "==" (EApp (EApp (EVar "entryCount") (EVar "policy")) (EVar "a")) (ELit (LInt 0))))) (EVar "refused"))) (DoLet false true (PVar "labelsOf") (ELam ((PVar "atoms")) (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EFieldAccess (EVar "a") "label"))) (EVar "atoms"))))) (DoLet false false (PTuple (PVar "emptied") (PVar "absent")) (EApp (EApp (EVar "partition") (ELam ((PVar "a")) (EApp (EVar "isSome") (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a"))))) (EVar "ungranted"))) (DoLet false false (PVar "lacks") (EMatch (EApp (EVar "labelsOf") (EVar "absent")) (arm (PList) () (EListLit)) (arm (PVar "named") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "has no entry for ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "named")))) (ELit (LString ""))))))) (DoLet false false (PVar "empties") (EMatch (EApp (EVar "labelsOf") (EVar "emptied")) (arm (PList) () (EListLit)) (arm (PVar "named") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "grants no value of ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "named")))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "the policy ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EBinOp "++" (EBinOp "++" (EVar "grants") (EVar "empties")) (EVar "lacks"))))) (ELit (LString ""))))))
(DTypeSig false "grantsUsed" (TyFun (TyCon "RunPolicy") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "grantsUsed" ((PVar "policy") (PVar "atoms")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (ELam ((PVar "a")) (EBinOp "==" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "a")) (EApp (EVar "Some") (EVar "key"))))) (EVar "atoms"))) (ELam ((PVar "atom")) (EIf (EBinOp "==" (EApp (EApp (EVar "entryCount") (EVar "policy")) (EVar "atom")) (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "grantedEntries") (EVar "policy")) (EVar "key")) (EVar "atom")))))))) (EFieldAccess (EVar "policy") "grants")))
(DTypeSig false "shownEntries" (TyCon "Int"))
(DFunDef false "shownEntries" () (EVar "setCardCap"))
(DTypeSig false "grantedEntries" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "String") (TyFun (TyCon "FrozenAtom") (TyCon "String")))))
(DFunDef false "grantedEntries" ((PVar "policy") (PVar "key") (PVar "atom")) (EBlock (DoLet false false (PVar "count") (EApp (EApp (EVar "entryCount") (EVar "policy")) (EVar "atom"))) (DoExpr (EIf (EBinOp "<=" (EDictApp "count") (EVar "shownEntries")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "policyLabels") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "key") (EVar "p")))) (EApp (EApp (EVar "policyEntries") (EVar "policy")) (EVar "atom"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EDictApp "count")))) (ELit (LString " entries")))))))
(DTypeSig false "bindingRefusals" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "bindingRefusals" ((PVar "terms") (PVar "paths") (PVar "analysis")) (EBlock (DoLet false false (PVar "userExterns") (EApp (EVar "userExternsOf") (EVar "analysis"))) (DoExpr (EMatch (EVar "userExterns") (arm (PList) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "chains") (EApp (EApp (EApp (EApp (EVar "reachedExternChains") (EApp (EVar "externRootsOf") (EApp (EVar "profileColumn") (EFieldAccess (EVar "terms") "profile")))) (EVar "None")) (EFieldAccess (EVar "analysis") "tiCore")) (EFieldAccess (EVar "analysis") "tiModules"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EApp (EVar "unboundReached") (EVar "terms")) (EVar "paths")) (EApp (EVar "arrayReturnsOf") (EVar "analysis"))) (EVar "chains"))) (EVar "userExterns")))))))))
(DTypeSig false "userExternsOf" (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExternDecl")))))
(DFunDef false "userExternsOf" ((PVar "analysis")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "runtime"))) (EListLit) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ed")) (ETuple (EVar "mid") (EVar "ed")))) (EApp (EVar "externDecls") (EVar "decls")))))) (EFieldAccess (EVar "analysis") "tiModules")))
(DTypeSig false "arrayReturnsOf" (TyFun (TyCon "TargetInputs") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "arrayReturnsOf" ((PVar "analysis")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "arrayReturnKeys")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "decls"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "externDecls") (EVar "decls"))))) (EFieldAccess (EVar "analysis") "tiModules")))) (EVar "omEmpty")))
(DTypeSig false "externDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ExternDecl"))))
(DFunDef false "externDecls" ((PList)) (EListLit))
(DFunDef false "externDecls" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "externDecls") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "externDecls" ((PCons (PCon "DExtern" (PVar "ed")) (PVar "rest"))) (EBinOp "::" (EVar "ed") (EApp (EVar "externDecls") (EVar "rest"))))
(DFunDef false "externDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "externDecls") (EVar "rest")))
(DTypeSig false "unboundReached" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyTuple (TyCon "String") (TyCon "ExternDecl")) (TyApp (TyCon "Option") (TyCon "Diag"))))))))
(DFunDef false "unboundReached" ((PVar "terms") (PVar "paths") (PVar "arrayReturns") (PVar "chains") (PTuple (PVar "mid") (PVar "ed"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (ETuple (EVar "mid") (EFieldAccess (EVar "ed") "edName"))) (EVar "chains"))) (ELam ((PVar "chain")) (ELet false (PVar "profile") (EFieldAccess (EVar "terms") "profile") (ELet false (PVar "bound") (EMatch (EApp (EVar "profileBindingHost") (EVar "profile")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "anyList") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "ebHost") (EVar "h")))) (EApp (EVar "externBindings") (EVar "ed")))) (arm (PCon "None") () (EVar "False"))) (EIf (EVar "bound") (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "encodePair") (EVar "mid")) (EFieldAccess (EVar "ed") "edName"))) (EVar "arrayReturns")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "arrayReturnDiag") (EVar "terms")) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "paths"))) (ETuple (EVar "ed") (EVar "chain")))) (EVar "None")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "noBindingDiag") (EVar "terms")) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "paths"))) (ETuple (EVar "ed") (EVar "chain"))))))))))
(DTypeSig false "arrayReturnKeys" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "arrayReturnKeys" ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") (PTuple PWild (PTuple PWild (PVar "result"))))) (EIf (EBinOp "==" (EVar "result") (ELit (LString "Array"))) (EApp (EVar "Some") (EApp (EApp (EVar "encodePair") (EVar "mid")) (EVar "name"))) (EVar "None")))) (EApp (EVar "checkedFfiExternTypeNames") (EVar "decls"))))
(DTypeSig false "arrayReturnDiag" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyTuple (TyCon "ExternDecl") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Diag")))))
(DFunDef false "arrayReturnDiag" ((PVar "terms") (PVar "path") (PTuple (PVar "ed") (PVar "chain"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "TFfiNoncrossable")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the extern `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "ed") "edName"))) (ELit (LString "` is reached"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reachRoute") (EFieldAccess (EVar "terms") "asker")) (EVar "chain")))) (ELit (LString ", and returns an `Array Int`, which the target `"))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EFieldAccess (EVar "terms") "profile")))) (ELit (LString "` cannot receive: a foreign call returns one value, so the array would come with no length; take the array as a parameter and have the foreign code fill it in place, since its elements are copied back when the call returns")))) (EApp (EVar "Some") (EApp (EApp (EVar "inFile") (EVar "path")) (EFieldAccess (EVar "ed") "edLoc")))))
(DTypeSig false "noBindingDiag" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyTuple (TyCon "ExternDecl") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Diag")))))
(DFunDef false "noBindingDiag" ((PVar "terms") (PVar "path") (PTuple (PVar "ed") (PVar "chain"))) (EBlock (DoLet false false (PVar "profile") (EFieldAccess (EVar "terms") "profile")) (DoLet false false (PVar "hosts") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "ebHost"))) (ELit (LString "`"))))) (EApp (EVar "externBindings") (EVar "ed"))))) (DoLet false false (PVar "target") (EApp (EVar "profileName") (EVar "profile"))) (DoLet false false (PVar "why") (EMatch (EApp (EVar "profileBindingHost") (EVar "profile")) (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "has no binding for the host `")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "`, which the target `"))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "` calls foreign code through (it binds "))) (EApp (EVar "$core.display") (EVar "hosts"))) (ELit (LString "); add a `bind "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` clause or build for a target whose host it binds")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the target `")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "` calls foreign code through no host (it binds "))) (EApp (EVar "$core.display") (EVar "hosts"))) (ELit (LString "); build for a target whose host it binds")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetNoBindingCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the extern `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "ed") "edName"))) (ELit (LString "` is reached"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reachRoute") (EFieldAccess (EVar "terms") "asker")) (EVar "chain")))) (ELit (LString ", and "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (EApp (EVar "Some") (EApp (EApp (EVar "inFile") (EVar "path")) (EFieldAccess (EVar "ed") "edLoc")))))))
(DTypeSig false "builtinRefusals" (TyFun (TyCon "RunTerms") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "builtinRefusals" ((PVar "terms") (PVar "file") (PVar "paths") (PVar "analysis")) (EBlock (DoLet false false (PVar "column") (EApp (EVar "profileColumn") (EFieldAccess (EVar "terms") "profile"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "anyList") (ELam ((PTuple PWild (PVar "decls"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EVar "anyList") (ELam ((PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "lackedOn") (EFieldAccess (EVar "terms") "profile")) (EVar "n"))))) (EApp (EVar "declRefs") (EVar "d"))))) (EVar "decls")))) (EFieldAccess (EVar "analysis") "tiModules"))) (DoExpr (EIf (EVar "named") (EBlock (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EVar "reachedExternRoutes") (EApp (EVar "reachRootsOf") (EVar "column"))) (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "analysis") "tiRuntime")))) (EFieldAccess (EVar "analysis") "tiCore")) (EFieldAccess (EVar "analysis") "tiModules"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groupedRefusals") (EVar "terms")) (EVar "file")) (EVar "paths")) (EVar "analysis")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EVar "declaresBuiltins") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "r")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "startedOnVm") (EVar "terms")) (EVar "column")) (EApp (EVar "routeBuiltin") (EVar "r"))))))) (EApp (EApp (EVar "dedupBy") (EVar "routeBuiltin")) (EVar "routes")))))) (EListLit)))))
(DTypeSig false "lackedOn" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "GapKind") (TyCon "String"))))))
(DFunDef false "lackedOn" ((PVar "profile") (PVar "name")) (EMatch (EApp (EApp (EVar "unprovidedOn") (EApp (EVar "profileColumn") (EVar "profile"))) (EVar "name")) (arm (PCon "Some" (PVar "gap")) () (EApp (EVar "Some") (EVar "gap"))) (arm (PCon "None") ((GBool (EApp (EApp (EVar "lacksProcess") (EVar "profile")) (EVar "name")))) (EApp (EVar "Some") (ETuple (EVar "GapPermanent") (ELit (LString "a program has no command line and no exit status on this host"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "lacksProcess" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "lacksProcess" ((PVar "profile") (PVar "name")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "profileHostRuns") (EVar "profile")) (EVar "AsGuest")) (EApp (EVar "needsProcess") (EVar "name"))))
(DTypeSig false "routeBuiltin" (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyCon "String")))
(DFunDef false "routeBuiltin" ((PTuple (PTuple PWild (PVar "name")) PWild)) (EVar "name"))
(DTypeSig false "groupedRefusals" (TyFun (TyCon "RunTerms") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "groupedRefusals" ((PVar "terms") (PVar "file") (PVar "paths") (PVar "analysis") (PVar "routes")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "r") (PVar "rest"))) (EBlock (DoLet false false (PVar "column") (EApp (EVar "profileColumn") (EFieldAccess (EVar "terms") "profile"))) (DoLet false false (PVar "name") (EApp (EVar "routeBuiltin") (EVar "r"))) (DoLet false false (PTuple (PVar "alike") (PVar "others")) (EMatch (EApp (EApp (EVar "heldOnPurpose") (EVar "column")) (EVar "name")) (arm (PCon "Some" (PVar "reason")) () (EApp (EApp (EVar "partition") (ELam ((PVar "o")) (EBinOp "==" (EApp (EApp (EVar "heldOnPurpose") (EVar "column")) (EApp (EVar "routeBuiltin") (EVar "o"))) (EApp (EVar "Some") (EVar "reason"))))) (EVar "rest"))) (arm (PCon "None") () (ETuple (EListLit) (EVar "rest"))))) (DoLet false false (PVar "later") (EApp (EVar "go") (EVar "others"))) (DoLet false false (PVar "told") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refusedBuiltin") (EVar "terms")) (EVar "file")) (EVar "paths")) (EVar "analysis")) (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "routeBuiltin")) (EVar "alike"))) (EApp (EVar "snd") (EVar "r")))) (DoExpr (EMatch (EVar "told") (arm (PCon "Some" (PVar "d")) () (EBinOp "::" (EVar "d") (EVar "later"))) (arm (PCon "None") () (EVar "later")))))))) (EApp (EVar "go") (EVar "routes"))))
(DTypeSig false "heldOnPurpose" (TyFun (TyCon "Backend") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "heldOnPurpose" ((PVar "column") (PVar "name")) (EMatch (EApp (EApp (EVar "unprovidedOn") (EVar "column")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "kind") (PVar "why"))) ((GBool (EApp (EApp (EApp (EVar "deliberateRefusal") (EVar "column")) (EVar "kind")) (EVar "name")))) (EApp (EVar "Some") (ETuple (EVar "why") (EApp (EApp (EVar "contains") (EVar "name")) (EVar "policyHeld"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "probeRefusals" (TyFun (TyCon "TargetProfile") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "probeRefusals" ((PVar "profile") (PVar "paths") (PVar "analysis") (PVar "lowered")) (EMatch (EApp (EApp (EVar "unservedExterns") (EVar "profile")) (EVar "lowered")) (arm (PList) () (EListLit)) (arm (PVar "unserved") () (EBlock (DoLet false false (PVar "terms") (EApp (EApp (EVar "profileAlone") (EVar "TestVerb")) (EVar "profile"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EVar "reachedExternRoutes") (EVar "StartupRoots")) (EApp (EVar "Some") (ETuple (EVar "runtimeUnit") (EFieldAccess (EVar "analysis") "tiRuntime")))) (EFieldAccess (EVar "analysis") "tiCore")) (EFieldAccess (EVar "analysis") "tiModules"))) (DoLet false false (PVar "foreign") (EApp (EApp (EMethodRef "map") (ELam ((PVar "fact")) (ETuple (EFieldAccess (EVar "fact") "originModule") (EFieldAccess (EVar "fact") "declaredName")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "fact")) (EBinOp "==" (EFieldAccess (EVar "fact") "bindingKind") (EVar "ForeignBinding")))) (EVar "unserved")))) (DoLet false false (PVar "builtins") (EApp (EApp (EMethodRef "filterMap") (EVar "builtinKey")) (EVar "unserved"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EApp (EVar "unboundReached") (EVar "terms")) (EVar "paths")) (EApp (EVar "arrayReturnsOf") (EVar "analysis"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "route"))) (ETuple (EVar "key") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "route"))))) (EVar "routes")))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") (PVar "ed"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "mid") (EFieldAccess (EVar "ed") "edName"))))) (EVar "foreign")))) (EApp (EVar "userExternsOf") (EVar "analysis")))) (EApp (EApp (EApp (EApp (EVar "unprovidedRefusals") (EVar "terms")) (EVar "paths")) (EVar "analysis")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EVar "declaresBuiltins") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "r")))) (EApp (EApp (EVar "contains") (EApp (EVar "routeBuiltin") (EVar "r"))) (EVar "builtins"))))) (EApp (EApp (EVar "dedupBy") (EVar "routeBuiltin")) (EVar "routes"))))))))))
(DTypeSig false "unprovidedRefusals" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "unprovidedRefusals" ((PVar "terms") (PVar "paths") (PVar "analysis") (PVar "routes")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "r") (PVar "rest"))) (EBlock (DoLet false true (PVar "reason") (ELam ((PVar "o")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "lackedOn") (EFieldAccess (EVar "terms") "profile")) (EApp (EVar "routeBuiltin") (EVar "o")))))) (DoLet false false (PTuple (PVar "alike") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "reason") (EVar "o")) (EApp (EVar "reason") (EVar "r"))))) (EVar "rest"))) (DoExpr (EBinOp "++" (EApp (EMethodRef "toList") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refusedBuiltin") (EVar "terms")) (ELit (LString ""))) (EVar "paths")) (EVar "analysis")) (EApp (EVar "routeBuiltin") (EVar "r"))) (EApp (EApp (EMethodRef "map") (EVar "routeBuiltin")) (EVar "alike"))) (EApp (EVar "snd") (EVar "r")))) (EApp (EVar "go") (EVar "others")))))))) (EApp (EVar "go") (EVar "routes"))))
(DTypeSig false "unservedExterns" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "ExternDeclFact")))))
(DFunDef false "unservedExterns" ((PVar "profile") (PAs "lowered" (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts")))) (EBlock (DoLet false true (PVar "bound") (ELam ((PVar "fact")) (EMatch (EApp (EVar "profileBindingHost") (EVar "profile")) (arm (PCon "Some" (PVar "host")) () (EApp (EVar "isSome") (EApp (EApp (EVar "lookup") (EVar "host")) (EFieldAccess (EVar "fact") "hostBindings")))) (arm (PCon "None") () (EVar "False"))))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "fact")) (EMatch (EFieldAccess (EVar "fact") "bindingKind") (arm (PCon "RuntimeBinding" (PVar "name")) () (EApp (EVar "isSome") (EApp (EApp (EVar "lackedOn") (EVar "profile")) (EVar "name")))) (arm (PCon "ForeignBinding") () (EApp (EVar "not") (EApp (EVar "bound") (EVar "fact"))))))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "use")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "use") "useSymbol")) (EFieldAccess (EVar "facts") "factExterns")))) (EApp (EVar "collectExternUses") (EVar "lowered")))))))
(DTypeSig false "builtinKey" (TyFun (TyCon "ExternDeclFact") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "builtinKey" ((PVar "fact")) (EMatch (EFieldAccess (EVar "fact") "bindingKind") (arm (PCon "RuntimeBinding" (PVar "name")) () (EApp (EVar "Some") (EVar "name"))) (arm (PCon "ForeignBinding") () (EVar "None"))))
(DTypeSig false "reachRootsOf" (TyFun (TyCon "Backend") (TyCon "ReachRoots")))
(DFunDef false "reachRootsOf" ((PCon "LlvmBackend")) (EVar "EmittedRoots"))
(DFunDef false "reachRootsOf" ((PCon "WasmBackend")) (EVar "EmittedRoots"))
(DFunDef false "reachRootsOf" ((PCon "VmBackend")) (EVar "EmittedRoots"))
(DFunDef false "reachRootsOf" ((PCon "EvalBackend")) (EVar "DispatchedRoots"))
(DTypeSig false "externRootsOf" (TyFun (TyCon "Backend") (TyCon "ReachRoots")))
(DFunDef false "externRootsOf" ((PCon "EvalBackend")) (EVar "StartupRoots"))
(DFunDef false "externRootsOf" ((PVar "column")) (EApp (EVar "reachRootsOf") (EVar "column")))
(DTypeSig false "startedOnVm" (TyFun (TyCon "RunTerms") (TyFun (TyCon "Backend") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "startedOnVm" ((PVar "terms") (PCon "EvalBackend") (PVar "name")) (EBinOp "&&" (EFieldAccess (EVar "terms") "vm") (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EVar "vmBound")) (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "terms") "policy")) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "policyHeld"))))))
(DFunDef false "startedOnVm" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "refusedBuiltin" (TyFun (TyCon "RunTerms") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Diag"))))))))))
(DFunDef false "refusedBuiltin" ((PVar "terms") (PVar "file") (PVar "paths") (PVar "analysis") (PVar "name") (PVar "alike") (PVar "route")) (EBlock (DoLet false false (PVar "profile") (EFieldAccess (EVar "terms") "profile")) (DoLet false false (PVar "column") (EApp (EVar "profileColumn") (EVar "profile"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "kind") (PVar "why"))) (EIf (EApp (EApp (EApp (EVar "deliberateRefusal") (EVar "column")) (EVar "kind")) (EVar "name")) (EBlock (DoLet false false (PTuple (PVar "msg") (PVar "help")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "deliberateMessage") (EVar "terms")) (EVar "file")) (EVar "analysis")) (EVar "name")) (EVar "why")) (EVar "alike")) (EVar "route"))) (DoExpr (EApp (EApp (EVar "withHelp") (EApp (EVar "Some") (EVar "help"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetNotProvidedCode")) (EVar "msg")) (EApp (EApp (EApp (EApp (EVar "deliberateLoc") (EVar "terms")) (EVar "paths")) (EVar "analysis")) (EVar "route")))))) (EIf (EApp (EApp (EApp (EVar "engineRefusal") (EVar "terms")) (EVar "column")) (EVar "name")) (EApp (EApp (EVar "withHelp") (EApp (EVar "Some") (EVar "engineHelp"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetNotProvidedCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the built-in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is reached"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reachRoute") (EFieldAccess (EVar "terms") "asker")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "route"))))) (ELit (LString ", and "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "alikeNote") (EVar "alike")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "nearestFrameNote") (EVar "analysis")) (EVar "route")))) (ELit (LString "")))) (EApp (EApp (EApp (EApp (EVar "deliberateLoc") (EVar "terms")) (EVar "paths")) (EVar "analysis")) (EVar "route")))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetNotProvidedCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the built-in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is reached"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reachRoute") (EFieldAccess (EVar "terms") "asker")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "route"))))) (ELit (LString ", and the target `"))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "` does not provide it ("))) (EApp (EVar "$core.display") (EApp (EVar "gapKindName") (EVar "kind")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EApp (EVar "gapCause") (EVar "kind")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "gapAdvice") (EVar "terms")) (EVar "kind")) (EVar "name")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "alikeNote") (EVar "alike")))) (ELit (LString "")))) (EMatch (EFieldAccess (EVar "terms") "asker") (arm (PCon "RunVerb") () (EApp (EApp (EApp (EVar "namingBindingLoc") (EVar "paths")) (EVar "analysis")) (EVar "route"))) (arm (PCon "TestVerb") () (EApp (EApp (EApp (EVar "userFrameLoc") (EVar "paths")) (EVar "analysis")) (EVar "route"))))))))) (EApp (EApp (EVar "lackedOn") (EVar "profile")) (EVar "name"))))))
(DTypeSig false "engineRefusal" (TyFun (TyCon "RunTerms") (TyFun (TyCon "Backend") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "engineRefusal" ((PRec "RunTerms" ((rf "asker" (PCon "TestVerb"))) false) PWild PWild) (EVar "False"))
(DFunDef false "engineRefusal" (PWild (PCon "EvalBackend") (PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "vmBound")))
(DFunDef false "engineRefusal" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "engineHelp" (TyCon "String"))
(DFunDef false "engineHelp" () (ELit (LString "run it on the default engine: leave `--engine eval` out")))
(DTypeSig false "nearestFrameNote" (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "nearestFrameNote" ((PVar "analysis") (PVar "route")) (EMatch (EApp (EApp (EVar "lastUserStep") (EVar "analysis")) (EVar "route")) (arm (PCon "Some" PWild) () (ELit (LString ""))) (arm (PCon "None") () (ELit (LString "; no frame of your code is on the route, so this is located at the nearest frame")))))
(DTypeSig false "deliberateRefusal" (TyFun (TyCon "Backend") (TyFun (TyCon "GapKind") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "deliberateRefusal" ((PCon "EvalBackend") (PCon "GapPermanent") (PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "isUnprovidedOn") (EVar "EvalBackend")) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "isUnprovidedOn") (EVar "LlvmBackend")) (EVar "name")))))
(DFunDef false "deliberateRefusal" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "deliberateMessage" (TyFun (TyCon "RunTerms") (TyFun (TyCon "String") (TyFun (TyCon "TargetInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "deliberateMessage" ((PRec "RunTerms" ((rf "asker" (PCon "TestVerb"))) false) PWild (PVar "analysis") (PVar "name") (PVar "why") (PVar "alike") (PVar "route")) (EApp (EApp (EApp (EApp (EApp (EVar "testRefusal") (EVar "name")) (EVar "why")) (EVar "alike")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "route"))) (EApp (EVar "testPolicyLines") (EVar "analysis"))))
(DFunDef false "deliberateMessage" ((PVar "terms") (PVar "file") (PVar "analysis") (PVar "name") (PVar "why") (PVar "alike") (PVar "route")) (EBlock (DoLet false false (PVar "chain") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "route"))) (DoLet false false (PVar "located") (EApp (EApp (EVar "nearestFrameNote") (EVar "analysis")) (EVar "route"))) (DoLet false false (PTuple (PVar "reason") (PVar "help")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "name")) (EVar "policyHeld"))) (ETuple (EVar "why") (EBinOp "++" (EApp (EApp (EVar "buildHelp") (EFieldAccess (EVar "terms") "profile")) (EVar "file")) (EApp (EVar "unheldByPolicy") (EVar "terms")))) (EMatch (EFieldAccess (EVar "terms") "policy") (arm (PCon "None") () (ETuple (EVar "why") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "policyHelp") (EVar "file")))) (ELit (LString ", or "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "buildHelp") (EFieldAccess (EVar "terms") "profile")) (EVar "file")))) (ELit (LString ""))))) (arm (PCon "Some" PWild) () (ETuple (ELit (LString "the tree evaluator starts no subprocess")) (EVar "engineHelp")))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the built-in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is reached"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reachRoute") (EFieldAccess (EVar "terms") "asker")) (EVar "chain")))) (ELit (LString ", and `medaka run` refuses it on purpose ("))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EApp (EVar "alikeNote") (EVar "alike")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "located"))) (ELit (LString ""))) (EVar "help")))))
(DTypeSig false "alikeNote" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "alikeNote" ((PList)) (ELit (LString "")))
(DFunDef false "alikeNote" ((PList (PVar "other"))) (EBinOp "++" (EBinOp "++" (ELit (LString "; the same holds for `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`, which is reached too"))))
(DFunDef false "alikeNote" ((PList (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; the same holds for `")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`, which are reached too"))))
(DFunDef false "alikeNote" ((PVar "others")) (EBinOp "++" (EBinOp "++" (ELit (LString "; the same holds for ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "others"))))) (ELit (LString " more built-ins that are reached"))))
(DTypeSig false "testRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "testRefusal" ((PVar "name") (PVar "why") (PVar "alike") (PVar "chain") (PVar "grants")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ownSteps") (EVar "chain"))) (DoLet false false (PVar "via") (EMatch (EVar "own") (arm (PCons PWild (PCons PWild PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString " via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "own")))) (ELit (LString "`")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "quoted") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString "`"))))) (EVar "grants")))) (DoLet false false (PVar "needs") (EMatch (EVar "grants") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "; for what this file's tests perform, the policy writes under `[agent.capabilities]`: ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString "")))))) (DoLet false false (PVar "held") (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "policyHeld")) (EBinOp "++" (EBinOp "++" (ELit (LString ", or hold the VM run to a policy that grants it: `medaka test --engines vm --policy <file>`")) (EApp (EVar "$core.display") (EVar "needs"))) (ELit (LString ""))) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a test reaches the built-in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "via"))) (ELit (LString ", and `medaka test` refuses it on the VM on purpose ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EApp (EVar "alikeNote") (EVar "alike")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "run the tests natively: leave `vm` out of `--engines`")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString "")))))))
(DTypeSig false "ownSteps" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ownSteps" () (EApp (EMethodRef "filter") (ELam ((PVar "step")) (EBinOp "&&" (EBinOp "/=" (EVar "step") (ELit (LString "main"))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "__"))) (EVar "step")))))))
(DTypeSig false "deliberateLoc" (TyFun (TyCon "RunTerms") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "deliberateLoc" ((PRec "RunTerms" ((rf "asker" (PCon "TestVerb"))) false) PWild PWild PWild) (EVar "None"))
(DFunDef false "deliberateLoc" (PWild (PVar "paths") (PVar "analysis") (PVar "route")) (EApp (EApp (EApp (EVar "userFrameLoc") (EVar "paths")) (EVar "analysis")) (EVar "route")))
(DTypeSig false "policyHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "policyHelp" ((PVar "file")) (EBlock (DoLet false false (PVar "entry") (EIf (EBinOp "==" (EVar "file") (EVar "stdinEntry")) (ELit (LString "-")) (EVar "file"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "run it under a policy that grants it, `medaka run --policy <file> ")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "`"))))))
(DTypeSig false "unheldByPolicy" (TyFun (TyCon "RunTerms") (TyCon "String")))
(DFunDef false "unheldByPolicy" ((PVar "terms")) (EMatch (EFieldAccess (EVar "terms") "policy") (arm (PCon "Some" PWild) () (ELit (LString "; the binary takes no policy: it is held to the row of its own `main`, which `medaka manifest` prints"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "buildHelp" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "buildHelp" ((PVar "profile") (PVar "file")) (EIf (EBinOp "==" (EVar "file") (EVar "stdinEntry")) (ELit (LString "save the program to a file first, then build that file with `medaka build` and run the binary it makes")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "runTargetOf") (EVar "profile")) (arm (PCon "Some" (PVar "t")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`medaka run` evaluates the program with the interpreter whatever its target; build it with `medaka build ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " --target "))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "t")))) (ELit (LString " -o <bin>`, then run `<bin>`")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "build it with `medaka build ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " -o <bin>`, then run `<bin>`"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "userFrameLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "userFrameLoc" ((PVar "paths") (PVar "analysis") (PVar "route")) (EMatch (EApp (EApp (EVar "lastUserStep") (EVar "analysis")) (EVar "route")) (arm (PCon "Some" (PTuple (PVar "mid") (PVar "n"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiModules"))) (ELam ((PVar "decls")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EVar "decls"))) (ELam ((PVar "l")) (EApp (EVar "Some") (EApp (EApp (EVar "inFile") (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "paths"))) (EVar "l")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "namingBindingLoc") (EVar "paths")) (EVar "analysis")) (EVar "route")))))
(DTypeSig false "lastUserStep" (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "lastUserStep" ((PVar "analysis") (PVar "route")) (EApp (EVar "last") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isUserStep") (EVar "analysis"))) (EApp (EVar "initList") (EVar "route")))))
(DTypeSig false "isUserStep" (TyFun (TyCon "TargetInputs") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "isUserStep" ((PVar "analysis") (PTuple (PVar "mid") PWild)) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "lookup") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiModules"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiStdlibOwned")))))
(DTypeSig false "gapCause" (TyFun (TyCon "GapKind") (TyCon "String")))
(DFunDef false "gapCause" ((PCon "GapPermanent")) (ELit (LString "the target cannot provide it, by design")))
(DFunDef false "gapCause" ((PCon "GapBug")) (ELit (LString "this is a gap in the compiler, not in the program")))
(DFunDef false "gapCause" ((PCon "GapTodo")) (ELit (LString "no backend provides it yet")))
(DFunDef false "gapCause" ((PCon "GapDead")) (ELit (LString "no backend lowers it")))
(DFunDef false "gapCause" ((PCon "GapUnported")) (ELit (LString "its lowering for this backend is not written yet")))
(DTypeSig false "gapAdvice" (TyFun (TyCon "RunTerms") (TyFun (TyCon "GapKind") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "gapAdvice" ((PRec "RunTerms" ((rf "asker" (PCon "TestVerb")) (rf "profile" None)) true) PWild (PVar "name")) (EApp (EApp (EVar "testAdvice") (EApp (EVar "profileColumn") (EVar "profile"))) (EVar "name")))
(DFunDef false "gapAdvice" ((PRec "RunTerms" ((rf "profile" None)) true) (PVar "kind") (PVar "name")) (EMatch (ETuple (EApp (EVar "profileColumn") (EVar "profile")) (EVar "kind")) (arm (PTuple (PCon "EvalBackend") PWild) ((GBool (EApp (EApp (EVar "isUnprovidedOn") (EVar "EvalBackend")) (EVar "name")))) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "vmBound")) (ELit (LString "; run it on the default engine: leave `--engine eval` out")) (EApp (EApp (EVar "runAdvice") (EVar "profile")) (EVar "name")))) (arm (PTuple PWild (PCon "GapBug")) () (ELit (LString ""))) (arm PWild () (EIf (EApp (EVar "emitterProvides") (EVar "name")) (ELit (LString "; choose a target that provides it")) (ELit (LString ""))))))
(DTypeSig false "testAdvice" (TyFun (TyCon "Backend") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "testAdvice" ((PVar "column") (PVar "name")) (ELetGroup ((lgb "leaveOut" (clause ((PVar "engine")) (EBinOp "++" (EBinOp "++" (ELit (LString "; leave `")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString "` out of `--engines`, and the native engine runs the file's tests")))))) (EMatch (EVar "column") (arm PWild ((GBool (EApp (EApp (EVar "isUnprovidedOn") (EVar "LlvmBackend")) (EVar "name")))) (ELit (LString ""))) (arm (PCon "LlvmBackend") () (ELit (LString ""))) (arm (PCon "WasmBackend") () (EApp (EVar "leaveOut") (ELit (LString "wasm")))) (arm PWild () (EApp (EVar "leaveOut") (ELit (LString "vm")))))))
(DTypeSig false "runAdvice" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runAdvice" ((PVar "profile") (PVar "name")) (EIf (EApp (EVar "emitterProvides") (EVar "name")) (EMatch (EApp (EVar "runTargetOf") (EVar "profile")) (arm (PCon "Some" (PVar "t")) () (EIf (EApp (EApp (EVar "isUnprovidedOn") (EApp (EVar "profileColumn") (EVar "t"))) (EVar "name")) (EVar "runBuildAdvice") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `medaka run` evaluates the program with the interpreter whatever its target, so `medaka build --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "t")))) (ELit (LString "` runs it on `"))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "t")))) (ELit (LString "`"))))) (arm (PCon "None") () (EVar "runBuildAdvice"))) (ELit (LString ""))))
(DTypeSig false "runBuildAdvice" (TyCon "String"))
(DFunDef false "runBuildAdvice" () (ELit (LString "; `medaka run` evaluates the program with the interpreter, so build it for a target that provides it")))
(DTypeSig false "emitterProvides" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "emitterProvides" ((PVar "name")) (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "isUnprovidedOn") (EVar "LlvmBackend")) (EVar "name")) (EApp (EApp (EVar "isUnprovidedOn") (EVar "WasmBackend")) (EVar "name")))))
(DTypeSig false "runTargetOf" (TyFun (TyCon "TargetProfile") (TyApp (TyCon "Option") (TyCon "TargetProfile"))))
(DFunDef false "runTargetOf" ((PVar "profile")) (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EVar "narrowsTo") (EVar "profile"))) (EApp (EApp (EMethodRef "filterMap") (EVar "profileNamed")) (EVar "profileNames"))) (arm (PCons (PVar "t") PWild) () (EApp (EVar "Some") (EVar "t"))) (arm (PList) () (EVar "None"))))
(DTypeSig false "narrowsTo" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "TargetProfile") (TyCon "Bool"))))
(DFunDef false "narrowsTo" ((PVar "profile") (PVar "t")) (EBinOp "&&" (EApp (EVar "buildable") (EVar "t")) (EBinOp "==" (EApp (EVar "profileName") (EApp (EVar "runProfile") (EApp (EVar "Some") (EVar "t")))) (EApp (EVar "profileName") (EVar "profile")))))
(DTypeSig false "profileNamed" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "TargetProfile"))))
(DFunDef false "profileNamed" ((PVar "n")) (EMatch (EApp (EVar "lookupProfile") (EVar "n")) (arm (PCon "Ok" (PVar "p")) () (EApp (EVar "Some") (EVar "p"))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTypeSig false "namingBindingLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "namingBindingLoc" ((PVar "paths") (PVar "analysis") (PVar "route")) (EMatch (EApp (EApp (EApp (EVar "bindingDefinitionLoc") (EVar "paths")) (EVar "analysis")) (EVar "route")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls")))))
(DTypeSig false "bindingDefinitionLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "bindingDefinitionLoc" ((PVar "paths") (PVar "analysis") (PVar "route")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lastBindingStep") (EVar "route"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "mid") (PVar "n")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "mid")) (EFieldAccess (EVar "analysis") "tiModules"))) (ELam ((PVar "decls")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EVar "decls"))) (ELam ((PVar "l")) (EApp (EVar "Some") (EApp (EApp (EVar "inFile") (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "paths"))) (EVar "l"))))))))))))
(DTypeSig false "lastBindingStep" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "lastBindingStep" ((PList (PVar "step") PWild)) (EApp (EVar "Some") (EVar "step")))
(DFunDef false "lastBindingStep" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastBindingStep") (EVar "rest")))
(DFunDef false "lastBindingStep" ((PList)) (EVar "None"))
(DTypeSig false "definitionLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "definitionLoc" (PWild (PList)) (EVar "None"))
(DFunDef false "definitionLoc" ((PVar "n") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "definitionLoc" ((PVar "n") (PCons (PCon "DFunDef" PWild (PVar "m") PWild PWild (PVar "l") PWild) (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EApp (EVar "Some") (EVar "l")) (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EVar "rest"))))
(DFunDef false "definitionLoc" ((PVar "n") (PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "letBindName") (EVar "b")) (EVar "n")))) (EVar "binds")) (arm (PCons (PCon "LetBind" PWild PWild (PVar "l") PWild) PWild) () (EApp (EVar "Some") (EVar "l"))) (arm (PList) () (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EVar "rest")))))
(DFunDef false "definitionLoc" ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "definitionLoc") (EVar "n")) (EVar "rest")))
(DTypeSig false "reachRoute" (TyFun (TyCon "RunAsker") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "reachRoute" ((PCon "TestVerb") (PCons (PLit (LString "main")) (PVar "rest"))) (EMatch (EApp (EVar "ownSteps") (EVar "rest")) (arm (PAs "own" (PCons PWild (PCons PWild PWild))) () (EBinOp "++" (EBinOp "++" (ELit (LString " from a test, via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "own")))) (ELit (LString "`")))) (arm PWild () (ELit (LString " from a test")))))
(DFunDef false "reachRoute" (PWild (PList PWild)) (ELit (LString " from a top-level value, impl method, interface default or top-level let group")))
(DFunDef false "reachRoute" (PWild (PCons (PLit (LString "main")) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (ELit (LString " via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EBinOp "::" (ELit (LString "main")) (EVar "rest"))))) (ELit (LString "`"))))
(DFunDef false "reachRoute" (PWild (PVar "chain")) (EBinOp "++" (EBinOp "++" (ELit (LString " from a top-level value, impl method, interface default or top-level let group, via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "chain")))) (ELit (LString "`"))))
(DTypeSig false "inFile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "inFile" ((PCon "Some" (PVar "f")) (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))
(DFunDef false "inFile" ((PCon "None") (PVar "l")) (EVar "l"))
(DTypeSig false "isGatedAtom" (TyFun (TyCon "FrozenAtom") (TyCon "Bool")))
(DFunDef false "isGatedAtom" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "origin") (arm (PCon "OriginModule" PWild) () (EVar "False")) (arm PWild () (EApp (EVar "isGatedLabel") (EFieldAccess (EVar "a") "label")))))
(DTypeSig false "refusalDiag" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "TargetInputs") (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Diag")))))))
(DFunDef false "refusalDiag" ((PVar "profile") (PVar "analysis") (PVar "atoms") (PVar "labels") (PVar "lines")) (EBlock (DoLet false false (PVar "refused") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "a")) (EBinOp "&&" (EApp (EVar "isGatedAtom") (EVar "a")) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "a") "label")) (EVar "labels"))))) (EVar "atoms"))) (DoLet false false (PVar "chain") (EApp (EApp (EApp (EVar "chainTo") (EVar "analysis")) (EVar "ofLabel")) (EVar "refused"))) (DoLet false false (PVar "route") (EMatch (EVar "chain") (arm (PCons PWild (PCons PWild PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString " via `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " → "))) (EVar "chain")))) (ELit (LString "`")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "notProven") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "trim") (EVar "l"))))) (EVar "lines")))) (DoLet false false (PVar "printed") (EMatch (EFieldAccess (EVar "analysis") "tiAutoPrintCall") (arm (PCon "Some" PWild) () (ELit (LString "; `main` is a value other than `Unit`, so it is printed with `println`"))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetCapabilityCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`main` performs ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "frozenRowText") (EVar "atoms")) (EVar "refused")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "route"))) (ELit (LString ", and the target `"))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "` does not grant "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labels")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "notProven"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "printed"))) (ELit (LString "")))) (EApp (EVar "entryLoc") (EFieldAccess (EVar "analysis") "tiEntryDecls"))))))
(DTypeSig false "missingEntryDiag" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyCon "Diag"))))
(DFunDef false "missingEntryDiag" ((PVar "profile") (PVar "file")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "targetCapabilityCode")) (EBinOp "++" (EBinOp "++" (ELit (LString "no `main` entry found, so there is nothing to check against the target `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "`; add `main = ...`")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))))))
(DTypeSig false "entryLoc" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "entryLoc" ((PVar "decls")) (EMatch (EApp (EVar "mainSigLoc") (EVar "decls")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "mainDefLoc") (EVar "decls")))))
(DTypeSig false "mainSigLoc" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "mainSigLoc" ((PList)) (EVar "None"))
(DFunDef false "mainSigLoc" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "mainSigLoc") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "mainSigLoc" ((PCons (PCon "DTypeSig" PWild (PLit (LString "main")) PWild (PVar "l")) PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "mainSigLoc" ((PCons PWild (PVar "rest"))) (EApp (EVar "mainSigLoc") (EVar "rest")))
(DTypeSig false "mainDefLoc" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "mainDefLoc" ((PList)) (EVar "None"))
(DFunDef false "mainDefLoc" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "mainDefLoc") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "mainDefLoc" ((PCons (PCon "DFunDef" PWild (PLit (LString "main")) PWild PWild (PVar "l") PWild) PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "mainDefLoc" ((PCons PWild (PVar "rest"))) (EApp (EVar "mainDefLoc") (EVar "rest")))
(DTypeSig true "unsuppliedBindings" (TyFun (TyCon "TargetProfile") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "unsuppliedBindings" ((PVar "profile") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PVar "declaring") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EBinOp "&&" (EBinOp "/=" (EVar "mid") (ELit (LString "runtime"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "externDecls") (EVar "decls")))))) (EVar "modules"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "writesLoader") (EVar "profile"))) (EApp (EMethodRef "isEmpty") (EVar "declaring"))) (EListLit) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EApp (EVar "reachedExternChains") (EApp (EVar "externRootsOf") (EApp (EVar "profileColumn") (EVar "profile")))) (EVar "None")) (EVar "core")) (EVar "modules"))) (DoLet false true (PVar "isReached") (ELam ((PVar "mid")) (ELam ((PVar "ed")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookup") (ETuple (EVar "mid") (EFieldAccess (EVar "ed") "edName"))) (EVar "reached")))))) (DoLet false false (PVar "names") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ed")) (EFieldAccess (EVar "ed") "edName"))) (EApp (EApp (EMethodRef "filter") (EApp (EVar "isReached") (EVar "mid"))) (EApp (EVar "externDecls") (EVar "decls")))))) (EVar "declaring"))) (DoExpr (EMatch (EVar "names") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EApp (EApp (EVar "withHelp") (EApp (EVar "Some") (ELit (LString "write the entry by hand and have it call `run({ bindings })`: docs/ops/EDGE-DEPLOY.md, \"Limits and known gaps\"")))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WBindingNotSupplied")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the loader this build writes for the target `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "` passes no bindings, so the program fails when it calls "))) (EApp (EVar "$core.display") (EApp (EVar "externsNamed") (EVar "names")))) (ELit (LString "")))) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "last") (EVar "modules"))) (EBinOp ">>" (EVar "snd") (EVar "entryLoc"))))))))))))))
(DTypeSig false "externsNamed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "externsNamed" ((PVar "names")) (EBlock (DoLet false false (PVar "quoted") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names")))) (DoExpr (EMatch (EVar "names") (arm (PList PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "the extern ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "one of the externs ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString ""))))))))
