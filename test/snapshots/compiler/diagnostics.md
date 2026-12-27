# META
source_lines=4579
stages=DESUGAR,MARK
# SOURCE
import array.{sliceClamped}
import support.diag_codes.{DiagCode(..)}
import driver.parse_diag_adapter.{parseDiagnosticToDiag}
import driver.errors_beside.{errorsBeside}
import driver.parse_failures.{parseFailureDiags}
import driver.main_autoprint.{executedMainInputs}
import support.source_index.{
  SourceIndex, indexSource, sourcePositionToOffset, offsetToUtf16Position
}
import types.capability_manifest.{EntryKey(..)}
import types.serve_policy.{ServedLibraries(..), noServedLibraries}
-- compiler/driver/diagnostics.mdk — structured error pipeline (Phase A.4)
--
-- Runs all pipeline stages accumulating diagnostics
-- WITHOUT exit-on-first-error, returning a structured List Diag.
--
-- B.10.2b: the compiler AST carries expr-level spans via the transparent
-- `ELoc` wrapper, and typecheck pairs each error with the span of the innermost
-- enclosing construct at the push site (each error is a `(msg, Option Loc)` pair).  So
-- `Diag` carries an `Option Loc` — `Some` for type errors (expr-level span),
-- `None` for resolve / guard / match-exhaustiveness diagnostics, which the
-- compiler pipeline does not yet attribute to a span (they fall back to the
-- whole-document range in the LSP).
--
-- Output format for the diff gate (diagdump --analyze):
--   "error: <message>"   or   "warning: <message>"
-- one per line, sorted by the harness.

import frontend.ast.{
  Decl(..),
  Expr(..),
  Lit(..),
  Loc(..),
  Pat,
  UsePath(..),
  UseMember(..),
  useMemberLocal,
}
import frontend.parser.{
  parse,
  parseLocated,
  parseLocatedResult,
  parseResult,
  ParseError,
  parseErrorDiagnostic,
}
import frontend.desugar_cache.{desugaredPrelude, preludeGeneration}
import frontend.desugar.{desugarStamped, checkDerives}
import frontend.resolve_repeats.{foldRepeats}
import frontend.resolve.{
  ResError(..),
  ResolvedModule,
  ResolvedProgram,
  TrustClass(..),
  TrustClasses,
  assembleResolved,
  moduleClass,
  moduleTrusted,
  noClasses,
  ownClasses,
  ppResError,
  resErrorLoc,
  resErrorCode,
  resErrorDidYouMean,
  resErrorAroundName,
  otherPlaces,
  repeatsOf,
  resErrorHelp,
  resErrorText,
  resErrorIsPrivateName,
  resolvedModuleErrors,
  resolveFile,
  resolveGraph,
  resolveGraphWithCheckedLibraries,
  resolveGraphModule,
  resolvedCore,
  resolvedErrorsByFile,
  resolvedErrors,
  resolvedErrorsByModule,
  resolvedExports,
  resolvedExportTable,
  resolvedModules,
  resolvedPreludeKey,
  resolvedRuntime,
  restrictResolved,
  ResolveWalk(..),
  keyedWalk,
  fileDriveName,
  importedCtorDeclsStep,
  importerSubject,
  spellImports,
  withStdlibExports,
  hintableUnboundNames,
  exportedValueNames,
  exportedTypeNames,
}
import frontend.ast.{SiblingPair(..), bareDecl}
import frontend.import_qualifier.{moduleQualifier}
import frontend.visibility.{
  useModId,
  ModuleExports,
  coreExports,
  useModuleIds,
}
import list.{last, partition}
import support.char.{isIdentChar, containsAnyWord, containsWord, wordSetOf}
import support.display_text.{displaySource, displayText}
import string.{split}
import support.ordmap.{
  omFromNames,
  OrdMap,
  omEmpty,
  omInsert,
  omHasKey,
  omLookup,
  omFromPairs,
  omKeys,
  omSize,
  omRestrict,
  restrictedPairs,
}
import frontend.exhaust.{
  checkGuardExhaustivenessWith,
  exhaustToLinesWith,
  topFunDefClauses,
}
import frontend.marker.{
  bindsLocalName,
  preludeStandaloneShadows,
  preludeStandaloneSet,
  preludeStandaloneShadowsWith,
}
import types.repr.{Scheme}
import types.type_spelling.{scopeOfFile}
import types.publish.{
  Behind(..), PubScheme(..), pubSchemes, TcReport(..), PartialAnalysis(..),
  partialAnalysis, noEntryTables, publishedEntrySchemes, pubSchemeIn,
  schemeLines, moduleSchemes
}
import types.typecheck.{
  TcDiag(..),
  chainFullKey,
  checkModulesChainReportFor,
  checkModulesEntryFullReportK,
  checkModulesPartialK,
  driveInputsFor,
  dropModSchemes,
  entrySplit,
  ModDiags,
  tcMsg,
}
import types.tc_types.{
  DriveInputs(..), DriveOutputs(..), StepKeys(..), TraceSink, emptyDriveOutputs
}
import types.target_profile.{TargetProfile, selectedProfile}
import types.chain_key.{interfaceRows, moduleRows}
import types.module_interface.{retainModuleInterfaces, moduleSourceKey}
import driver.loader.{
  sourceNotUtf8Message,
  GraphJudged,
  JudgedLoad(..),
  LoadError(..),
  LoadedDecls,
  ModuleParser,
  OverrideNote(..),
  loadErrorSite,
  moduleNameOf,
  readsStdlib,
  loadErrorMessage,
  loadProgramFilesLocatedCachedNotesE,
  loadProgramFilesLocatedCachedSourcesJudgedE,
  loadedSourceOf,
  stdinEntry,
  textEntry,
  parseCachedLocated,
  loadProgramFilesUsing,
  dropPathTriple,
  projectTrust,
  stdlibOwnership,
  targetSearchRoots,
  nestedImportNote,
  availableModulesText,
  availableModulesHint,
  entryDirectory,
  importWritten,
  missingModuleHelp,
  availableModuleIds,
  moduleFileOf,
  modIdToPath,
  findProjectRootOrSelf,
  siblingPairFor,
}
import support.path.{dirOf, canonicalOrSelf}
export import driver.loader.{siblingPairsOf}
import driver.main_autoprint.{valueMainCandidate}
import support.util.{
  joinNl,
  splitNl,
  listLen,
  lookupAssoc,
  startsWith,
  anyList,
  allList,
  filterList,
  contains,
  joinDot,
  lenKey,
  reverseL,
}
import support.timer.{takePerfSink, peekPerfSink}
import backend.wasm_symbols.{
  SymbolDefect,
  defectCode,
  defectMessage,
  defectOrigin,
}
import backend.llvm_symbols as LlvmSymbols
import support.symbol_origin.{SymbolOrigin, originPosition}
import json.{Json(..), jObject, render}

-- ── types ──────────────────────────────────────────────────────────────────

export import driver.diagnostic_value.{
  Severity(..), Fix(..), Diag(..), Places(..), DiagId(..), mkDiag, diagIdText,
  diagIdKind, diagIdIsSyntax, eachPlace, messageText, repeatOf, shownDiag
}

-- The edit for a did-you-mean at [loc].  A PrivateNameAccess carries the
-- statement's span when the dotted import form (`import m.name`) has no member
-- location, and an edit anchored there would overwrite the wrong text; it gets
-- a fix only when its span is exactly the misspelled name.  An error placed on
-- the construct around its name (`resErrorAroundName`) gets none.
didYouMeanFix : ResError -> String -> String -> Loc -> Option Fix
didYouMeanFix e bad sug (Loc f sl sc el ec) =
  if resErrorAroundName e
    || resErrorIsPrivateName e
      && not (el == sl && ec == sc + stringLength bad) then
    None
  else
    Some (Fix (Loc f sl sc sl (sc + stringLength bad)) sug)

-- Build the (help, fix) pair for a resolve error's structured suggestion.  Only
-- did-you-mean yields both; an import suggestion is help alone.  `help` is prose
-- (`resErrorHelp`, the one place the suggestion is written); `fix` replaces the misspelled identifier's OWN
-- span (its loc start, end = start + name length) with the suggested name — an
-- exact, single-span, agent-applicable edit.
export
resErrorHelpFix : ResError -> (Option String, Option Fix)
resErrorHelpFix e = match resErrorDidYouMean e
  Some (bad, sug) =>
    let fix = do
      l <- resErrorLoc e
      didYouMeanFix e bad sug l
    (resErrorHelp e, fix)
  None => (resErrorHelp e, None)

-- A resolve error as one text for a verb that prints no caret block: the
-- message, then its help on a `help:` line of its own, as `ppDiagCliLines` puts it.
export
resDiagText : ResError -> String
resDiagText e = resErrorText (spellImports moduleNameOf e)

-- Convert a resolve error to a Diag, attaching structured help/fix (did-you-mean).
export
diagOfResError : ResError -> Diag
diagOfResError err =
  let e = spellImports moduleNameOf err
  let (help, fix) = resErrorHelpFix e
  let (reported, places) = match e
    Repeated first others => (
      first,
      AlsoAt (otherPlaces e) (map diagOfRepeat (repeatsOf e)),
    )
    _ => (e, Alone)
  Diag
    SevError
    (Coded (resErrorCode e))
    (ppResError reported)
    (resErrorLoc e)
    help
    fix
    places

-- [e] at a place that repeats a mistake, with the help of the report.
diagOfRepeat : (ResError, Option String) -> Diag
diagOfRepeat (e, help) =
  let (_, fix) = resErrorHelpFix e
  Diag
    SevError
    (Coded (resErrorCode e))
    (ppResError e)
    (resErrorLoc e)
    help
    fix
    Alone

-- ── the stdlib import hint ──────────────────────────────────────────────────
--
-- An unbound name or an unknown type that a stdlib module exports gets "did
-- you forget to import …", even when the file imports nothing.  Resolve only knows the
-- modules a program loads, so the names the rest of the stdlib exports come in
-- through `exportsFor`, an explicit argument of every analysis below: given the
-- unbound names, it returns (module id, which of them that module exports).
-- `hintResErrors` calls it only when resolve reported an unbound name, so a
-- program that resolves reads no extra module.  The CLI passes
-- `stdlibExportsReader` over the program's search roots, the playground a reader over
-- the modules it ships, and a caller with no stdlib to offer `noStdlibExports`.
export
hintResErrors : (List String -> <e> List (String, List String)) ->
  List ResError ->
  <e> List ResError
hintResErrors exportsFor errs = foldRepeats (match hintableUnboundNames errs
  [] => errs
  names => withStdlibExports (exportsFor names) errs)

export
noStdlibExports : List String -> List (String, List String)
noStdlibExports _ = []

-- The stdlib modules that export any of `names` and that an import can reach in a
-- load over the search [roots], whose last is the stdlib directory.
export
stdlibExportsReader : List String ->
  List String ->
  <IO> List (String, List String)
stdlibExportsReader roots names = match last roots
  None => []
  Some stdlibDir =>
    sourcesMentioning stdlibDir (availableModuleIds stdlibDir) names
      |> flatMap ((mid, src) =>
        exportsNamed names mid (keptExports "\{stdlibDir}/\{mid}" src))
      |> filter ((mid, _) => readsStdlib roots mid)

-- What each stdlib file was last found to export, by root and module id, beside
-- the text that was parsed.  The language server and `medaka mcp` ask for an
-- import hint at every analysis that reports an unbound name, and parsing the
-- modules that spell the name is all the answer costs.  An entry answers only
-- for the text it holds, so a file that changed is parsed again.
stdlibExportsRef : Ref (OrdMap (String, Option (List String)))
stdlibExportsRef = Ref omEmpty

keptExports : String -> String -> Option (List String)
keptExports key src =
  let parse _ =
    let exported = moduleExports src
    stdlibExportsRef := omInsert key (src, exported) !stdlibExportsRef
    exported
  match omLookup key !stdlibExportsRef
    Some (parsed, exported) => if parsed == src then exported else parse ()
    None => parse ()

-- The source of each module of `ids` under `root` whose text mentions one of
-- `names`, keyed by module id.  This is how an unbound name's import hint reads
-- the stdlib, so it runs only after resolve has reported an unbound name: a
-- program that resolves reads none of these files.  A module exports a name
-- only if its text spells the name as a word of its own, so a module that does
-- not is spared the parser; an unreadable file contributes nothing.
export
sourcesMentioning : String ->
  List String ->
  List String ->
  <IO> List (String, String)
sourcesMentioning _ _ [] = []
sourcesMentioning root ids names =
  flatMap (sourceMentioning root names (spellsOneOf names)) ids

-- Whether a text spells one of [names].  A search for one name costs far less than a walk
-- over the text's words, which costs the same for any number of them.
spellsOneOf : List String -> String -> Bool
spellsOneOf names =
  if listLen names < 16 then
    src => any (n => spellsName n src) names
  else
    let (words, others) = partition isWord names
    let sought = wordSetOf words
    src => containsAnyWord sought src || any (n => spellsName n src) others

sourceMentioning : String ->
  List String ->
  (String -> Bool) ->
  String ->
  <IO> List (String, String)
sourceMentioning root names spelled mid = match moduleFileOf [] [root] mid
  None => []
  Some file => match readFile file
    Ok src => if namesModule names mid || spelled src then [(mid, src)] else []
    Err _ => []

-- Whether one of [names] is the module [mid]'s id or the qualifier its import binds.
namesModule : List String -> String -> Bool
namesModule names mid =
  contains mid names || contains (moduleQualifier mid) names

-- Whether `src` can hold a declaration of `n`.  The substring search answers
-- for most modules without reading them twice; a name that is not written as
-- one identifier (an operator) has no word boundary to look for.
spellsName : String -> String -> Bool
spellsName n src =
  isSome (stringIndexOf n src) && (not (isWord n) || containsWord n src)

isWord : String -> Bool
isWord n = all isIdentChar (stringToChars n)

-- (module id, which of `names` it exports) for each module source given, with
-- modules that export none of them, or fail to parse, left out.  A module that
-- one of `names` names (`namesModule`) is kept with what it exports of them, none
-- included: an unbound `list` in `list.get`, or `List` in `List.get`, is answered
-- with the module (`hintFromExports`).
export
exportsAmong : List String ->
  List (String, String) ->
  List (String, List String)
exportsAmong names srcs = flatMap (moduleExportsAmong names) srcs

moduleExportsAmong : List String ->
  (String, String) ->
  List (String, List String)
moduleExportsAmong names (mid, src) = exportsNamed names mid (moduleExports src)

-- The value and type names a module's source exports, or `None` when it does
-- not parse.
moduleExports : String -> Option (List String)
moduleExports src = match parseResult src
  Err _ => None
  Ok decls => Some (exportedValueNames decls ++ exportedTypeNames decls)

exportsNamed : List String ->
  String ->
  Option (List String) ->
  List (String, List String)
exportsNamed _ _ None = []
exportsNamed names mid (Some exported) =
  match filterList (n => contains n names) exported
    [] => if namesModule names mid then [(mid, [])] else []
    found => [(mid, found)]

-- Convert a typecheck error `TcDiag` to a Diag.  #159: the code, span, and any
-- structured help/fix (e.g. the record-field did-you-mean that
-- `pushTypeErrorHelpFixAt` attaches) now ride INSIDE the TcDiag — no message-keyed
-- side-channel lookup.
--
-- ⚠️ `SevError` is HARDCODED here ON PURPOSE, and the TcDiag's own `severity` field
-- is deliberately NOT consulted — do not "fix" this to read that field.  The
-- `typeErrors` channel this converts is not a pure report: every push funnels
-- through `recordTypeError` (`compiler/types/typecheck.mdk`), which also arms
-- `typeErrorsSticky` — the gate `hadTypeErrors` uses to ABORT `build`/`run` — and
-- bumps `errorsDetected`, the occurrence counter `erredDuring` polls to decide
-- whether gated `unify` calls run (issue 1146).  `recordTypeError` does both
-- UNCONDITIONALLY, without reading severity at all — so a severity-2 `TcDiag`
-- pushed here still ABORTS the build and still STEERS inference.  The side effects
-- are the reason this hardcode stands; the rendering is not.
--
-- ⚠️ Be precise about the rendering, because the imprecise version invites the wrong
-- fix.  Such a diagnostic does NOT print as severity 2 today — this arm binds the
-- severity field to `_`, so it prints severity 1, i.e. it does not even LOOK like the
-- warning its author intended.  And removing the hardcode would not rescue the idea:
-- it would only trade one wrong answer for another, printing severity 2 while
-- continuing to abort the build and steer inference.  Neither variant is a warning.
--
-- A typecheck-stage diagnostic that really is a WARNING belongs on the
-- `matchWarnings` channel instead — see `diagOfTypeWarning` below, which is
-- control-flow-free and carries the author's own `W-*` code end to end.
export
diagOfTypeError : TcDiag -> Diag
diagOfTypeError (TcDiag code _ loc msg help fix behind) =
  Diag
    SevError
    (Coded code)
    msg
    loc
    help
    (map fixOfLocRepl fix)
    (placesOf diagOfTypeError behind)

placesOf : (TcDiag -> Diag) -> Behind -> Places
placesOf toDiag (TcAlsoAt clause others) = AlsoAt clause (map toDiag others)
placesOf _ (TcClash _) = Alone
placesOf _ TcAlone = Alone

fixOfLocRepl : (Loc, String) -> Fix
fixOfLocRepl (l, r) = Fix l r

-- THE typecheck-stage WARNING channel.  Converts a `TcDiag` off `matchWarnings`
-- (whose `msg` is the full "Warning: …" string, carrying its captured loc and any
-- actionable-fix hint as `help`) to a `SevWarning` Diag.  #159: the hint rides in
-- the TcDiag's `help` field — no separate help lookup.  The `W-*` code is the
-- one the TcDiag ALREADY CARRIES, authored at the push site.  Only the "Warning: "
-- prefix strip is computed from the message — that is presentation, not identity.
-- No machine `fix`: the hint has no single mechanical edit.
--
-- Never re-derive the code from the message text here.  Binding the code field to
-- `_` and recomputing one via a `startsWith` prefix match on the rendered message,
-- with an `otherwise` arm returning "W-NONEXHAUSTIVE", is diagnostic IDENTITY
-- keyed on SPELLING — design law L2 (`compiler/TYPECHECK-TARGET-ARCHITECTURE.md`
-- §1: identity is resolved, never re-derived from spelling).  It is correct only
-- by coincidence while the channel carries two warnings whose messages differ in
-- their first 30 characters; a THIRD warning falls into the `otherwise` arm and is
-- silently relabelled a non-exhaustive-match warning: the "a new constructor is
-- swallowed by a `_` arm" shape, in the diagnostics layer.  The right design is
-- the one `DIAGNOSTIC-CODES-DESIGN.md` prescribes ("The two `setRef matchWarnings`
-- sites similarly gain `W-NONEXHAUSTIVE`.  *No chokepoint can infer these*").
--
-- This channel is also the ONLY correct home for a new typecheck warning: unlike
-- `typeErrors` (see `diagOfTypeError` above) `matchWarnings` has no sticky
-- build-abort gate and no occurrence counter behind it, so pushing to it reports
-- without steering `build`/`run` exit status or inference control flow.
--
-- ⚠️ "No control coupling" is NOT "no consumer" — `matchWarnings` has one, and a new
-- warning inherits it.  `hadMatchWarnings` (`compiler/types/typecheck.mdk`) reports
-- whether the last pass pushed ANY warning, and `compiler/tools/snapshot.mdk` reads
-- it to decide whether a rendered `# TYPES` section is `--bless`-able.  So adding a
-- warning that fires on existing corpus code can make snapshots that bless today
-- stop blessing.
--
-- ⚠️ THE FIRST DEMOTION HAS LANDED: F-3d (#614/#311) pushes `W-INCOMPARABLE-IMPLS`
-- here, so the sentence that stood here — "Nothing here pushes a new warning, so
-- nothing changes now" — is retired.  Measured over all 2395 in-tree `.mdk`: it
-- fires on 5 fixture files, none of them in a snapshot corpus, and every compiler
-- module already had `hadMatchWarnings` True, so no snapshot's blessability moved.
-- ⚠️ AND THE SECOND HALF OF THE HAZARD IS NOT THE SNAPSHOT ONE.  A warning here is
-- rendered by whatever surface each CLI verb happens to have, and they were NOT
-- equal: `medaka run` passed only its own main-shape warnings to
-- `emitLocatedWarnings` and `medaka build` had no warning surface at all, so a
-- diagnostic demoted onto this channel became INVISIBLE on both — turning a
-- loud reject into a silent accept on exactly the two verbs that execute
-- code. The checked warnings reach compiler/tools/run_finish.mdk through the
-- typecheck result. A future demotion must preserve reporting in all three verbs.
diagOfTypeWarning : TcDiag -> Diag
diagOfTypeWarning (TcDiag code _ loc w help _ _) =
  Diag SevWarning (Coded code) (stripWarnPrefix w) loc help None Alone

-- THE JSON `kind`, from the code AND the severity together.  Use this, not bare
-- `diagIdKind`, wherever the severity is not already a literal.
--
-- `diagIdKind` reads only the code, so a demoted error that kept its `T-*` code
-- (a warning authored on the `matchWarnings` channel, see `diagOfTypeWarning`)
-- would render `"kind":"type"` beside `"severity":2`, and a consumer filtering
-- the per-stage taxonomy would read it as a type error.  So a `SevWarning`
-- diagnostic never renders a per-stage kind: it is `warning`.
--
-- That is not "severity 2 implies kind `warning`": `lint` is a real severity-2
-- kind (`medaka lint --json` ships `{"kind":"lint","severity":2}` through this
-- envelope), so lint stays `lint`.  The code text itself is passed through
-- unchanged.
export
diagKind : Severity -> DiagId -> String
diagKind SevError code = diagIdKind code
diagKind SevWarning code
  | diagIdKind code == "lint" = "lint"
  | otherwise = "warning"

export
ppSeverity : Severity -> String
ppSeverity SevError = "error"
ppSeverity SevWarning = "warning"

-- Render a diagnostic as "severity: message", without its loc.
export
ppDiag : Diag -> String
ppDiag (d@(Diag sev _ _ _ _ _ _)) =
  "\{ppSeverity sev}: \{displayText (messageText d)}"

-- Plain-text CLI renderer (Stage-A positioned output, Stage-C carat block).
-- line is 1-based; col is 0-based.
-- With a loc the source line and a caret follow:
--
--     file:line:col: message
--       |
--     N | <source line>
--       | <col spaces>^
--
-- None loc → loc-free "severity: message" (resolve errors with no node span,
-- whole-doc range).  `src` is the target file's source text (to echo the
-- offending line); when the source line can't be read the carat block is
-- omitted (mirrors the oracle's `None -> ()` arm), leaving just the header.
export
ppDiagCli : String -> Diag -> String
ppDiagCli file diag = ppDiagCliSrc "" file diag

-- Stage-C: carat-aware renderer.  `src` carries the file's source text.
-- #1500: the header now leads with "<severity>: " so a human reading stderr
-- (or an agent grepping it as text, not `--json`) can tell a fatal error from
-- an advisory warning without tracking the exit code.
export
ppDiagCliSrc : String -> String -> Diag -> String
ppDiagCliSrc src file diag = ppDiagCliLines (srcLinesArr src) file diag

-- #2044: the same renderer, taking the file's lines ALREADY SPLIT.  Rendering
-- one file's N diagnostics through `ppDiagCliSrc` re-walked the whole source
-- from byte 0 (a fresh `stringToChars src`) once per diagnostic — Θ(N·|src|),
-- quadratic for a file whose size scales with its diagnostic count.  Callers
-- that map a renderer over one file's diagnostics hoist `srcLinesArr` OUT of
-- the map and call this; `ppDiagCliSrc` stays as the thin single-diagnostic
-- wrapper.  Output is byte-identical by construction — this IS the old body,
-- with `nthLine src sl` replaced by an index into the pre-split array.
--
-- THIS is the one place a human-channel path becomes display text,
-- so `displayPath` is applied HERE and nowhere else.  Normalising at the four
-- individual multi-module call sites (as F2b first did) fixed only the arms that
-- happened to be listed: `medaka check main.mdk` agreed afterwards, but `medaka
-- check ./main.mdk` then diverged the OTHER way — the module-graph arm stripped
-- the prefix while the single-file arm, which echoes `target` exactly as typed,
-- kept it.  One renderer, one normalisation, and no call site can be missed.
export
ppDiagCliLines : SrcLines -> String -> Diag -> String
ppDiagCliLines srcLines file diag = ppShownDiag srcLines file (shownDiag diag)

ppShownDiag : SrcLines -> String -> Diag -> String
ppShownDiag srcLines file (d@(Diag sev _ _ (Some (Loc _ sl sc _ _)) help _ _)) =
  let header =
    "\{ppSeverity sev}: \{displayPath file}:\{intToString sl}:\{intToString sc}: \{messageText d}"
  match nthLineChars srcLines sl
    None => header ++ helpLine help
    Some line =>
      let (shown, caret) = echoWindow line sc
      "\{header}\n  |\n\{intToString sl} | \{shown}\n  | \{spaces caret}^\{helpLine help}"
-- An unlocated diagnostic keeps `<unknown location>` in the POSITION
-- a `file:L:C:` would occupy, but takes the severity prefix like every other
-- human diagnostic — so `grep -E '^(error|warning):'` over stderr finds ALL of
-- them, not just the located ones.  This does NOT invent a location: a resolve
-- duplicate-definition error genuinely has none (`resolve.dupErr` hard-codes
-- `None` because `dataRecordNames`/`ctorNames` return bare `List String` and the
-- `Decl` carries no `Loc` at all), and `--json` still reports `"range":null`.
ppShownDiag _ _ (d@(Diag sev _ _ None help _ _)) =
  "\{ppSeverity sev}: <unknown location>: \{messageText d}\{helpLine help}"

-- The part of a source line to echo with the caret under column [col], and the
-- caret's column in it: the whole line, or for a very long one the text around
-- the caret, `...` standing for what is left out on either side.  A character
-- echoed as its escape moves the caret with the text after it.
echoWindow : Array Char -> Int -> (String, Int)
echoWindow line col
  | len <= echoLimit =
    (displaySource (part 0 len), stringLength (displaySource (part 0 col)))
  | otherwise =
    let from = max 0 (min (col - echoWidth / 2) (len - echoWidth))
    let to = from + echoWidth
    let before = if from > 0 then "..." else ""
    let after = if to < len then "..." else ""
    (
      "\{before}\{displaySource (part from to)}\{after}",
      stringLength (displaySource (part from (max from col)))
        + stringLength before,
    )
  where
    len = arrayLength line
    part from to = stringFromChars (sliceClamped from to line)

-- The longest line echoed whole, and the length echoed of a longer one.
echoLimit : Int
echoLimit = 200

echoWidth : Int
echoWidth = 160

-- A diagnostic with no position that is about `file` as a whole, for a caller
-- that knows which file that is: the file stands where the position would.
export
ppDiagCliOfFile : String -> Diag -> String
ppDiagCliOfFile file diag = match shownDiag diag
  d@(Diag sev _ _ _ help _ _) =>
    "\{ppSeverity sev}: \{displayPath file}: \{messageText d}\{helpLine help}"

-- The structured `help` as a trailing line of the plain output, as `--json`
-- carries it in its `help` field; absent when the diagnostic has none.
helpLine : Option String -> String
helpLine None = ""
helpLine (Some h) = "\n  help: \{h}"

-- #2544 (M4): render the residual an elaboration returned — the `run`/`build`
-- verbs and the emit driver's #2089 gate print these where they would otherwise print a
-- deflection or nothing.  Same face `check` renders through (`ppDiagCliLines`).  A
-- `Loc` carries no file on the elaborate path, so each entry arrives tagged with its
-- MODULE id and `pathMap` (the loader's modId → path map) names the file; a module
-- the map does not know (the emit driver has no paths) renders under its id with no
-- source snippet, and a diagnostic with no location renders as the `<unknown
-- location>` line that renderer already has.
export
renderTcDiags : List (String, String) ->
  List (String, TcDiag) ->
  <IO> List String
renderTcDiags pathMap ds = renderTcDiagsGo pathMap ds []

renderTcDiagsGo : List (String, String) ->
  List (String, TcDiag) ->
  List (String, SrcLines) ->
  <IO> List String
renderTcDiagsGo _ [] _ = []
renderTcDiagsGo pathMap ((mid, d) :: rest) cache = match lookupAssoc mid pathMap
  Some file =>
    let (lines, cache2) = srcLinesCached file cache
    ppDiagCliLines lines file (diagOfTypeError d)
      :: renderTcDiagsGo pathMap rest cache2
  -- no path for this module id (the prelude, or a caller that passed no map):
  -- the id stands in for the file, marked so it is not read as one
  None =>
    ppDiagCliLines noSrcLines "(module \{mid})" (diagOfTypeError d)
      :: renderTcDiagsGo pathMap rest cache

-- one read per file, however many diagnostics land in it
srcLinesCached : String ->
  List (String, SrcLines) ->
  <IO> (SrcLines, List (String, SrcLines))
srcLinesCached file cache = match lookupAssoc file cache
  Some ls => (ls, cache)
  None =>
    let ls = srcLinesArr (readFileSafe file)
    (ls, (file, ls) :: cache)

-- ── ONE FACE for the module-graph resolve channel ────────────────
--
-- `frontend.resolve` must not render its own multi-module human output by hand
-- (a bare `file:L:C: msg`, no `error: ` prefix, no
-- caret — that makes the SAME resolve error print one way single-file and another
-- way through an import.  Every located resolve error lands here and goes
-- through `ppDiagCliLines`, the renderer the single-file arm has always used.
--
-- Rendering could not stay in `resolve.mdk`: a caret block needs the module's
-- SOURCE TEXT, resolve is pure, and the loader drops module source after
-- parsing.  This module already imports `frontend.resolve` (the dependency only
-- runs one way), so the render boundary is the right place to acquire it.
--
-- ⚠️ THE SOURCE READ IS GUARDED BY THE EMPTY-ERROR ARM ON PURPOSE.  Every module
-- in the graph appears in `pairs`, errors or not; without the `[]` arm a clean
-- multi-module `check` would `readFile` the whole graph on the success path, for
-- output nobody ever prints.  `srcLinesArr` is hoisted out of the per-error
-- `map` for the #2044 reason: one file's N errors split its source ONCE.
--
-- `readFileSafe` degrades to `""`, which `ppDiagCliLines` already renders as
-- header-only (no caret) — the same graceful arm it takes for an out-of-range
-- line, not a new failure mode.
-- `hintResErrors` over the per-file resolve errors of a module graph, with one
-- `exportsFor` call for the names unbound anywhere in it.
export
hintResErrorPairs : (List String -> <e> List (String, List String)) ->
  List (String, List ResError) ->
  <e> List (String, List ResError)
hintResErrorPairs exportsFor pairs =
  match hintableUnboundNames (flatMap snd pairs)
    [] => map ((file, errs) => (file, foldRepeats errs)) pairs
    names =>
      let exports = exportsFor names
      map
        ((file, errs) => (file, foldRepeats (withStdlibExports exports errs)))
        pairs

export
ppResolveErrorsByFile : List (String, List ResError) -> <IO> String
ppResolveErrorsByFile pairs = ppDiagBuckets (map resolveBucket pairs)

-- Each file's diagnostics rendered located against that file as it is on disk,
-- the files in bucket order; a file with none is not read.
export
ppDiagBuckets : List (String, List Diag) -> <IO> String
ppDiagBuckets buckets = joinNl (ppDiagBucketLines buckets)

ppDiagBucketLines : List (String, List Diag) -> <IO> List String
ppDiagBucketLines [] = []
ppDiagBucketLines ((_, []) :: rest) = ppDiagBucketLines rest
ppDiagBucketLines ((file, diags) :: rest) =
  let srcLines = srcLinesArr (readFileSafe file)
  map (ppDiagCliLines srcLines file) diags ++ ppDiagBucketLines rest

-- One file, two spellings, in one tool.  The loader records a module it found
-- under the search root `"."` as `./<file>`, while the single-file arm echoes
-- the target as typed, so one file could be named two ways in one run.  The
-- `./` is stripped here, at the render boundary, and from both arms: a user who
-- types `./main.mdk` gets that spelling back from the single-file arm, so
-- stripping only the module-graph arm would move the divergence, not remove
-- it.  Called from `ppDiagCliLines` and `ppMainEntryError`.
--
-- Not in the loader: the path it records is the one it reads.
--
-- Residual: `--json` still emits `"file":"./main.mdk"` (its paths come straight
-- off the loader's own list, not through any renderer), as does eval's
-- runtime-panic attribution (MedakaLang/medaka#2400).
export
displayPath : String -> String
displayPath path
  | startsWith "./" path = displayText (stringSlice 2 (stringLength path) path)
  | otherwise = displayText path

-- `spaces n` = a string of n space characters (the oracle's `String.make col ' '`).
-- One allocation, not n of them (the old `" " ++ spaces (n-1)` was O(col²) per
-- rendered diagnostic — #2044's second rider).
spaces : Int -> String
spaces n
  | n <= 0 = ""
  | otherwise = stringFromChars (arrayMake n ' ')

-- A source text's lines, split on `\n` only (a `\r` stays on its line): the
-- text and the byte offset where each line starts.  A line is cut out of the
-- text only when a diagnostic asks for it, so indexing a file costs one byte
-- scan, however few of its lines are shown.
--
-- Line/index contract, preserved EXACTLY from the retired `nthLine`: lines are
-- 1-based, and the trailing fragment after the last `\n` always counts as a
-- line (so `""` has one line, `"a\n"` has two: "a" and ""), which is what makes
-- `ppDiagCli`'s empty-`src` path render as it always did.
--
-- The last line cut out is kept by its characters: a file's diagnostics come in the
-- order of their lines, and one very long line can hold thousands.
export data SrcLines = SrcLines String (Array Int) (Ref (Int, Array Char))

export
srcLinesArr : String -> SrcLines
srcLinesArr src =
  let bytes = byteBlockFromString src
  SrcLines
    src
    (arrayFromList (0 :: lineStartsFrom bytes (byteBlockLength bytes) 0))
    (Ref (0, arrayFromList []))

-- No lines at all: every line number is out of range.
noSrcLines : SrcLines
noSrcLines = SrcLines "" (arrayFromList []) (Ref (0, arrayFromList []))

-- The offsets just past each `\n` byte at or after `i`.  A `\n` byte is never
-- part of a multi-byte character, so each offset is a character boundary.
lineStartsFrom : ByteBlock -> Int -> Int -> List Int
lineStartsFrom bytes n i0 = go i0
  where
    go i
      | i >= n = []
      | byteBlockGetUnsafe i bytes == 10 = i + 1 :: go (i + 1)
      | otherwise = go (i + 1)

-- 1-based Nth line, or None if out of range.
nthLineChars : SrcLines -> Int -> Option (Array Char)
nthLineChars (SrcLines src starts kept) n
  | n < 1 || n > arrayLength starts = None
  | fst !kept == n = Some (snd !kept)
  | otherwise =
    let end =
      if n < arrayLength starts then
        arrayGetUnsafe n starts - 1
      else
        stringByteLength src
    let line =
      stringToChars (stringSliceBytes (arrayGetUnsafe (n - 1) starts) end src)
    kept := (n, line)
    Some line

-- ── single-file analysis ───────────────────────────────────────────────────
--
-- `analyze`: runs parse → desugar → resolve →
-- guard-exhaustiveness → typecheck, accumulating all stages' diagnostics.
-- Does NOT stop on the first error (errors accumulate).
--
-- Arguments: runtimeSrc (runtime.mdk source), coreSrc (core.mdk source),
-- progSrc (target source).

export
analyze : String -> String -> String -> List Diag
analyze runtimeSrc coreSrc progSrc =
  analyzeFrom noStdlibExports "" runtimeSrc coreSrc (parse progSrc)

-- The raw-tree half of a single file's front end, plus the derived trees its
-- drive consumes.  `surfaceDiags` holds the first groups of the file's fixed
-- result order (derives, guard exhaustiveness, prelude-standalone shadows,
-- import shadows, resolve); the drive's half follows them (a value `main`'s
-- auto-print obligation is already inside it).  `resolveClean` is False when
-- resolve reported, and no caller may typecheck a program resolve rejected.
-- `surfaceResolved` is the file as resolve read it, named for the drive.
data SurfaceAnalysis = SurfaceAnalysis {
  surfaceDiags : List Diag,
  resolveClean : Bool,
  surfaceResolved : ResolvedProgram,
}

-- One file's diagnostics, unguarded, parameterised over the already-parsed
-- target program (so `analyze` can pass placeholder-loc `parse` decls and
-- the project drive real-loc `parseLocated` decls).  `modName` names THIS module
-- in module-scoped diagnostic text (#1499's `W-PRELUDE-METHOD-SHADOW`).
-- "" = the caller has no module id in hand (the LSP live buffer, the
-- playground, an inline `source`), and the text falls back to "this module".
export
analyzeFrom : (List String -> <e> List (String, List String)) ->
  String ->
  String ->
  String ->
  List Decl ->
  <e> List Diag
analyzeFrom exportsFor modName runtimeSrc coreSrc raw =
  flatMap
    snd
    (fileFront
      exportsFor
      modName
      False
      True
      TrustNoProject
      runtimeSrc
      coreSrc
      raw).foDiags

-- One file through `frontEnd` and the check drive, with nothing kept beside the
-- drive's report: the faces that render only diagnostics (the LSP's
-- single-document path, the playground, `check --json`'s inline source).
-- `allowInternal` lifts the internal-extern guard; where it does not, [cls] is
-- the file's class for the guard's remedy.  No loader saw the file, so
-- [ofStdlib] is the caller's word that it is a stdlib module's text; the profile
-- is the one the process selected.
export
fileFront : (List String -> <e> List (String, List String)) ->
  String ->
  Bool ->
  Bool ->
  TrustClass ->
  String ->
  String ->
  List Decl ->
  <e> FrontOutput CheckDrive
fileFront exportsFor modName ofStdlib allowInternal cls runtimeSrc coreSrc raw = frontEnd
  exportsFor
  (checkDriveReport "")
  FrontInput {
    fiInputs = driveInputsFor !selectedProfile ofStdlib [],
    fiAllowInternal = allowInternal,
    fiTrusted = [],
    fiClasses = ownClasses cls,
    fiRuntimeSrc = runtimeSrc,
    fiCoreSrc = coreSrc,
    fiPolicy = NeverDriveRejected,
    fiProgram = FrontFile (modName, "", raw),
  }

-- What a check drive leaves for the target verdict, taken straight off it so no
-- second elaboration is needed: the entry's own schemes and the prelude's
-- (separate, so the caller picks the lookup order), the outputs of THAT drive
-- (its invocation view, its `main` shape), the desugared graph it read
-- (the entry last), and each module's file as the loader named it (`[]` for a
-- single-file drive, whose one module is the entry file), every module's own
-- schemes, and the modules the standard library owns.
public export data CheckDrive = CheckDrive {
  cdEntrySchemes : List (String, Scheme),
  cdCoreSchemes : List (String, Scheme),
  cdOutputs : DriveOutputs,
  cdMods : List (String, List Decl),
  cdPaths : List (String, String),
  cdModuleSchemes : List (String, List (String, Scheme)),
  cdStdlibOwned : List String,
}

-- The single-file drive's report lines and its `CheckDrive`.
public export data CheckDump = CheckDump {
  cdLines : List String,
  cdDrive : CheckDrive,
}

-- The drive of a multi-module check, taken from the report that drive returned:
-- `modPairs` is the desugared graph it read and `paths` the loader's
-- module-to-file map.
graphCheckDrive : TcReport ->
  DriveOutputs ->
  List (String, List Decl) ->
  List (String, String) ->
  CheckDrive
graphCheckDrive r outputs modPairs paths = CheckDrive {
  cdEntrySchemes =
    pubSchemes (publishedEntrySchemes (map modOwnSchemes r.trDiagnostics)),
  cdCoreSchemes = pubSchemes r.trPartial.paCore,
  cdOutputs = outputs,
  cdMods = modPairs,
  cdPaths = paths,
  cdModuleSchemes = moduleSchemes r,
  cdStdlibOwned = [],
}

modOwnSchemes : ModDiags -> (String, List (String, PubScheme))
modOwnSchemes (mid, (schemes, _, _)) = (mid, schemes)

-- [inputs] for a drive over [modules] whose outputs the selected profile judges:
-- they ask for the manifest of the entry's `main`, which `targetRefusal` reads.
-- Under no profile nothing reads it.
export
judgedInputs : DriveInputs -> List (String, List Decl) -> DriveInputs
judgedInputs inputs modules =
  if inputs.diProfileName == "" then
    inputs
  else
    executedMainInputs
      inputs
      EntryKey { moduleId = "async", binding = "runMain" }
      modules

-- The check drive's report beside its outputs: a single file's entry drive, or a
-- graph's keyed drive under `chainKey` (`checkChainReport`).
export
checkReportOf : ChainSteps -> String -> FrontDriveIn -> (TcReport, DriveOutputs)
checkReportOf steps chainKey original =
  let d = { original |
    fdInputs =
      judgedInputs original.fdInputs (resolvedModules original.fdResolved),
  }
  let r = d.fdResolved
  let core = resolvedCore r
  match (d.fdMods, resolvedModules r)
    ([], [up]) =>
      checkModulesEntryFullReportK d.fdInputs (valueMainCandidate core [up]) r
    (mods, pairs) =>
      checkChainReport
        steps
        d.fdInputs
        (valueMainCandidate core pairs)
        chainKey
        mods
        r

-- The check drive with its `CheckDrive`, taken off the report before anything
-- else can drive.
export
checkDriveReport : String ->
  FrontDriveIn ->
  (CheckDrive, TcReport, DriveOutputs)
checkDriveReport chainKey d = checkDriveReportWith NoSteps chainKey d

-- `checkDriveReport` whose drive serves and records as [steps] says.
export
checkDriveReportWith : ChainSteps ->
  String ->
  FrontDriveIn ->
  (CheckDrive, TcReport, DriveOutputs)
checkDriveReportWith steps chainKey d =
  let (r, outputs) = checkReportOf steps chainKey d
  (
    checkDriveOf
      (omKeys d.fdInputs.diStdlibOwned)
      d.fdMods
      d.fdResolved
      r
      outputs,
    r,
    outputs,
  )

-- The `CheckDrive` of a drive over [resolved] that returned [r] and [outputs];
-- [mods] is the loaded graph, `[]` for a single file no loader read, and [owned]
-- the modules of it that are the standard library's.
export
checkDriveOf : List String ->
  List LoadedDecls ->
  ResolvedProgram ->
  TcReport ->
  DriveOutputs ->
  CheckDrive
checkDriveOf owned mods resolved r outputs = match (
  mods,
  resolvedModules resolved,
)
  ([], [up]) =>
    let (coreSchemes, schemes, _, _) = entrySplit r
    CheckDrive {
      cdEntrySchemes = pubSchemes schemes,
      cdCoreSchemes = pubSchemes coreSchemes,
      cdOutputs = outputs,
      cdMods = [up],
      cdPaths = [],
      cdModuleSchemes = moduleSchemes r,
      cdStdlibOwned = owned,
    }
  (_, pairs) => { graphCheckDrive r outputs pairs (map modIdToPath mods) |
    cdStdlibOwned = owned,
  }

-- `check`'s drive, the arm `frontEnd` runs for it.  A single file's renders the
-- entry's `name : scheme` lines inside the drive, before any later elaboration:
-- a scheme rendered after another drive can name its type variables differently
-- (#4053).  A graph's report is rendered later from its `trDiagnostics`, so its
-- `cdLines` are empty.  `target` and `roots` make the drive's chain key.
export
checkFrontDrive : String ->
  List String ->
  FrontDriveIn ->
  (CheckDump, TcReport, DriveOutputs)
checkFrontDrive target roots d = checkFrontDriveWith NoSteps target roots d

-- `checkFrontDrive` whose drive serves and records as [steps] says.
export
checkFrontDriveWith : ChainSteps ->
  String ->
  List String ->
  FrontDriveIn ->
  (CheckDump, TcReport, DriveOutputs)
checkFrontDriveWith steps target roots d =
  let (drive, r, outputs) =
    checkDriveReportWith steps (chainKeyOf target roots) d
  let lines = match (d.fdMods, resolvedModules d.fdResolved)
    ([], [_]) =>
      let (_, schemes, _, tcWarns) = entrySplit r
      let scope =
        option identity scopeOfFile d.fdFileModule r.trPartial.paTypeScope
      schemeLines scope schemes ++ map tcMsg tcWarns
    _ => []
  (CheckDump { cdLines = lines, cdDrive = drive }, r, outputs)

-- Whether the checked decls bind `otherwise` anywhere: as a top-level function,
-- a parameter, a let/where binder (value or function), a lambda or pattern
-- variable.  The raw guard pass has no scope, so it reads a guard spelled
-- `otherwise` as the prelude's `True` only when this is False.  Over-conservative
-- by design: a module that binds the name loses the reading for every guard in
-- it, even when the binder is an unrelated parameter.  A top-level
-- `otherwise = True` is the prelude's own binding (the same value) and does not
-- count.  An import of the name (shadow ladder rung 3/4) is not seen.
moduleBindsOtherwise : List Decl -> Bool
moduleBindsOtherwise decls =
  anyList topBindsOtherwise (topFunDefClauses decls)
    || bindsLocalName "otherwise" decls

topBindsOtherwise : (String, (List Pat, Expr)) -> Bool
topBindsOtherwise (name, (pats, body)) =
  isOtherwise name && not (isEmpty pats && exprIsTrue body)

exprIsTrue : Expr -> Bool
exprIsTrue (ELoc _ e) = exprIsTrue e
exprIsTrue (EDoOrigin _ e) = exprIsTrue e
exprIsTrue (EVar "True") = True
exprIsTrue (ELit (LBool True)) = True
exprIsTrue _ = False

-- The guard pass's question "does `decls` bind `otherwise`".  The walks behind
-- `moduleBindsOtherwise` run on the first guard spelled `otherwise` and the
-- answer is kept, so a module with no such guard pays for none of them.
otherwiseBoundIn : List Decl -> Unit -> Bool
otherwiseBoundIn decls =
  let memo = Ref None
  _ => memoBindsOtherwise memo decls

memoBindsOtherwise : Ref (Option Bool) -> List Decl -> Bool
memoBindsOtherwise memo decls = match !memo
  Some bound => bound
  None =>
    let bound = moduleBindsOtherwise decls
    memo := Some bound
    bound

-- The guard-exhaustiveness warnings of `checked`, with the module's own answer
-- to whether it binds `otherwise`, and its resolve errors [resErrs]: a clause
-- group holding a constructor head resolve rejected gets that error alone, no
-- coverage warning.  Every caller that checks a module's guards goes through
-- this pair, so none can forget the answer.
export
checkedGuardWarnings : List ResError ->
  List Decl ->
  List Decl ->
  List (DiagCode, String, Option Loc)
checkedGuardWarnings resErrs oracleDecls checked =
  let rejected = omFromNames (flatMap rejectedCtorSpelling resErrs) omEmpty
  checkGuardExhaustivenessWith
    (otherwiseBoundIn checked)
    (n => omHasKey n rejected)
    oracleDecls
    checked

-- The spelling of the constructor occurrence [e] rejects.
rejectedCtorSpelling : ResError -> List String
rejectedCtorSpelling (UnknownConstructor n _ _ _) = [n]
rejectedCtorSpelling (TypeOnlyCtor n _ _ _) = [n]
rejectedCtorSpelling (NewtypeCtorUnbound n _) = [n]
rejectedCtorSpelling (AbstractCtorUnbound n _ _) = [n]
rejectedCtorSpelling (AbstractCtorImport n _ _ _) = [n]
rejectedCtorSpelling (CtorTypeNotImported n _ _) = [n]
rejectedCtorSpelling (AmbiguousConstructor n _ _) = [n]
rejectedCtorSpelling _ = []

export
checkedGuardLines : List Decl -> List Decl -> String
checkedGuardLines oracleDecls checked =
  exhaustToLinesWith (otherwiseBoundIn checked) oracleDecls checked

isOtherwise : String -> Bool
isOtherwise n = n == "otherwise"

-- `frontEnd`'s raw-tree passes over a single file: everything but the drive.
-- `desugared` is `raw` desugared.  [walk]'s prelude key is the identity of its
-- two prelude trees, for the typechecker's prelude interface cache
-- (`checkCoreMemoized`, types/typecheck.mdk): the prelude is typechecked once
-- per process, not once per call.
analyzeSurface : (List String -> <e> List (String, List String)) ->
  String ->
  String ->
  ResolveWalk ->
  List Decl ->
  List Decl ->
  <e> SurfaceAnalysis
analyzeSurface exportsFor modName driveName walk raw desugared =
  let runtimeP = walk.rwRuntime
  let coreP = walk.rwPrelude
  let resolved = resolveFile walk driveName desugared
  -- Oracle superset = target + prelude (runtime + core) so exhaustiveness of a
  -- multi-clause function over a prelude ADT (Result/Option/…) isn't false-flagged.
  let guardWarns =
    checkedGuardWarnings
      (resolvedErrors resolved)
      (raw ++ runtimeP ++ coreP)
      raw
  -- #1375 clause (b) / #1499: an interface method of THIS module whose name is a
  -- prelude standalone.  Unlike the guard-exhaustiveness pass above, this predicate
  -- has no surface-sugar dependency, so it reads the DESUGARED decls — a defaulted
  -- `IfaceMethod` is two RAW nodes (signature + default body) that `mergeIfaceDefaults`
  -- (desugar.mdk) folds into one; reading `raw` here double-fires the warning (F2).
  -- This is the FLAT half; `foldModuleTc` carries the per-module half.
  let shadowWarns = preludeStandaloneShadows (runtimeP ++ coreP) desugared
  -- Derives live only on the RAW tree (`desugar` clears the field), so this reads
  -- `raw`, not `desugared`.
  let deriveDiags = map deriveErrToDiag (checkDerives raw)
  let resErrs = hintResErrors exportsFor (resolvedErrors resolved)
  let resDiags = map diagOfResError resErrs
  let guardDiags = map guardWarnToDiag guardWarns
  let shadowDiags = map (preludeShadowWarnToDiag modName) shadowWarns
  let clean = match resErrs
    [] => True
    _ => False
  SurfaceAnalysis {
    surfaceDiags = deriveDiags ++ guardDiags ++ shadowDiags ++ resDiags,
    resolveClean = clean,
    surfaceResolved = resolved,
  }

-- The errors among `analyzeSurface`'s diagnostics, in its order, without its
-- warning passes (guard exhaustiveness and the prelude shadow check), which a
-- caller that renders warnings from a later typecheck would otherwise run twice.
-- `resErrs` are resolve's errors over the tree `raw` desugars to.
export
surfaceErrors : (List String -> <e> List (String, List String)) ->
  List Decl ->
  List ResError ->
  <e> List Diag
surfaceErrors exportsFor raw resErrs =
  map deriveErrToDiag (checkDerives raw)
    ++ map diagOfResError (hintResErrors exportsFor resErrs)

-- A drive's per-module `(errs, warns)` as a single file's typecheck half: the
-- `diagOfTypeError`/`diagOfTypeWarning` conversion, errors before warnings,
-- which is the order the entry driver's half is built in.  A value `main`'s
-- auto-print `Display` obligation is already in it: the drive poses it
-- (`autoPrintWanted`, types/typecheck.mdk).  A graph buckets the same payload
-- per file through `typecheckDiagsFold` instead.
tcHalfOfPerModule : List (String, (List TcDiag, List TcDiag)) -> List Diag
tcHalfOfPerModule perMod =
  map diagOfTypeError (flatMap perModuleErrs perMod)
    ++ map diagOfTypeWarning (flatMap perModuleWarns perMod)

perModuleErrs : (String, (List TcDiag, List TcDiag)) -> List TcDiag
perModuleErrs (_, (errs, _)) = errs

perModuleWarns : (String, (List TcDiag, List TcDiag)) -> List TcDiag
perModuleWarns (_, (_, warns)) = warns

-- ── the front end ──────────────────────────────────────────────────────────
--
-- `frontEnd` runs a loaded program's raw-tree passes (derives, guard
-- exhaustiveness, the two prelude-shadow checks, resolve under the
-- internal-extern guard) and its one typecheck drive, which the verb supplies:
-- `check` passes `checkFrontDrive`, `run`, `check-policy` and `build`'s
-- emitter child their elaboration of the trees they go on to use, the LSP and
-- `check --json` the check drive (`checkReportOf`).  A program resolve rejects
-- is not driven by the verb's drive.

-- The program as the loader returned it, `(modId, path, decls)` per module.  A
-- single module is analysed from its raw, real-span decls and driven under its
-- `fileDriveName`, its binders stamped under no module; `FrontNamedFile naming`
-- drives it under the `FrontNaming` instead (a verb that reads the elaborated
-- trees back under the loader's id).  A graph comes with its desugared pairs,
-- in the same dependency order, the entry last.
public export data FrontProgram =
  | FrontFile (String, String, List Decl)
  | FrontNamedFile FrontNaming (String, String, List Decl)
  | FrontGraph (List (String, String, List Decl)) (List (String, List Decl))

-- The module a single file is driven as, and the module its binders are
-- stamped under; `""` stamps under no module, as `desugar` does.
public export data FrontNaming = FrontNaming {
  fnDriveName : String,
  fnStampedUnder : String,
}

-- The program a verb that reads the elaborated trees back drives (`run`,
-- `build --json`): a lone module driven and stamped under the id the loader named
-- it, else the graph with its desugared [pairs].  `frontProgramOf` is the
-- selection of a verb that only checks.
export
frontNamedProgram : List (String, String, List Decl) ->
  List (String, List Decl) ->
  FrontProgram
frontNamedProgram [(mid, path, raw)] _ =
  FrontNamedFile
    FrontNaming { fnDriveName = mid, fnStampedUnder = mid }
    (mid, path, raw)
frontNamedProgram mods pairs = FrontGraph mods pairs

-- How a graph's resolve verdict is reached and what a rejection drives; a
-- single file resolve rejects is never driven, under any policy.
-- `NeverDriveRejected`: one unmemoised resolve of the whole graph, and a graph
-- it rejects is not driven (`run` outside a serving drive, `test`, `check-policy`,
-- `manifest`).
-- `CheckServedLibraries served stored`: `NeverDriveRejected`'s complete warnings,
-- and the graph's served modules resolved as checked libraries and replayed from
-- their files in place of the raw-tree passes (`check`, `run` in a serving drive).
-- `stored` is what the check's store adds (`StoredModules`).
-- `DriveUnblocked chainKey`: per-module resolve through the pass caches keyed by
-- `chainKey` (`passCacheRef`), and a rejected graph's modules the rejection does not
-- block (`resolveBlockedMods`) get a check drive of their own, whose report the
-- LSP's hover reads (the LSP, `build --json`, `interface write`).
-- `DriveUnblockedServed chainKey steps served`: `DriveUnblocked`, the graph's
-- served modules resolved as checked libraries and replayed from their files in
-- place of the raw-tree passes, as `CheckServedLibraries` does (`check --json`,
-- MCP).  A graph resolve rejects is driven as `sfFull` gives it: the drive checks
-- the last module it does not block without its serve policy, so a module handed
-- on as its heads must not reach it.
-- `DriveUnblockedOf chainKey steps resolved`: `DriveUnblocked`'s verdict and
-- drives over `resolved`, the graph as its caller already resolved it once for
-- every reader of the tree (`medaka test`); no resolve here and no pass cache.
-- `ResolvedByGate resolved`: no resolve here; the graph was resolved before it
-- was handed over, by `build`'s gate (`driver/front_gate.frontGate`) or by an
-- ungated emitter run, which refused a rejected program before this policy was
-- built (`entries/entry_support.refuseResolved`), and `resolved` is driven as it is.
-- What a check's store adds to a served graph: [smRows] holds, for each module
-- a file of the store was read for, the raw-tree rows that file carries, which
-- stand for the module when the drive serves it; [smHeaded] names the modules
-- the store handed on as their heads, whose files stand for the checks of
-- their bodies.
public export data StoredModules = StoredModules {
  smRows : OrdMap (List TcDiag),
  smHeaded : List String,
}

export
noStoredModules : StoredModules
noStoredModules = StoredModules { smRows = omEmpty, smHeaded = [] }

public export data FrontPolicy =
  | NeverDriveRejected
  | CheckServedLibraries ServedLibraries StoredModules
  | DriveUnblocked String ChainSteps
  | DriveUnblockedServed String ChainSteps ServedFront
  | DriveUnblockedOf String ChainSteps ResolvedProgram
  | ResolvedByGate ResolvedProgram

-- What `DriveUnblockedServed` serves: the modules a file stands for, whether the
-- program holds them as their heads, and the program as a load that served
-- nothing reads it.
public export data ServedFront = ServedFront {
  sfServed : ServedLibraries,
  sfHeaded : Bool,
  sfFull : Unit -> FrontProgram,
}

-- Whether a check drive of a graph passes its modules' source keys, so it serves
-- unchanged modules from their recorded interfaces and records the ones it checks
-- (`types/module_interface.mdk`).  A session (the LSP, the playground) analyzes the
-- graph again and serves from them; a process that checks a graph once would only
-- pay a drain and a frozen interface per module for interfaces nothing reads.
-- `StoreSteps seeded content expected`: a `check` with a store
-- (`driver/module_store.seedCheckStore`): it serves the modules [seeded] names by
-- the identity given there, checks and records the rest, each under the digest
-- [content] gives of what importers read of it.  [expected] gives the identity
-- the store's files were recorded against for a module that has none of its own
-- (`types.tc_types.StepKeys`).
public export data ChainSteps =
  | RecordSteps
  | RecordFiles (OrdMap String)
  | StoreSteps (OrdMap String) (OrdMap String) (OrdMap String)
  | NoSteps

-- `fiInputs` is what every drive of the run is given: the verb's profile and the
-- stdlib ownership its loader computed.  `fiAllowInternal`/`fiTrusted` lift the
-- internal-extern guard: off for every module under `--allow-internal`, else off
-- for the modules named; `fiClasses` is each module's class for the remedy a
-- guarded module's error gives.
public export data FrontInput = FrontInput {
  fiInputs : DriveInputs,
  fiAllowInternal : Bool,
  fiTrusted : List String,
  fiClasses : TrustClasses,
  fiRuntimeSrc : String,
  fiCoreSrc : String,
  fiPolicy : FrontPolicy,
  fiProgram : FrontProgram,
}

-- What the verb's drive is handed: the run's drive inputs and the program as
-- resolve read it (its preludes, their memo key and the desugared modules).
-- `fdMods` is `[]` for a single file, whose one module is named `__user__` (or as
-- `FrontNamedFile` names it) and has no file; `fdFileModule` is the id the loader
-- gave that file.
public export data FrontDriveIn = FrontDriveIn {
  fdInputs : DriveInputs,
  fdResolved : ResolvedProgram,
  fdMods : List (String, String, List Decl),
  fdFileModule : Option String,
}

-- `foDiags` holds one bucket per loaded file, keyed by the loader's path, each
-- in rendered order: a single file's surface half then its typecheck half, a
-- graph's as `typecheckDiagsFold` buckets it, a rejected graph's resolve errors
-- alone, or under `DriveUnblocked` followed by what the unblocked modules'
-- check drive reported.  `foDriven` is what the verb's drive kept beside its
-- report, `None` exactly when resolve rejected the program; `foReport` is then
-- the unblocked modules' check drive's report, or a report of nothing.
-- `foReport.trChecked` is `None` whenever any diagnostic in `foDiags` is an
-- error, including the ones the raw-tree passes add outside the drive
-- (`R-CANNOT-DERIVE`).  `foOutputs` are the outputs of the drive that produced
-- `foReport` (`emptyDriveOutputs` where none ran).
public export data FrontOutput a = FrontOutput {
  foDiags : List (String, List Diag),
  foReport : TcReport,
  foOutputs : DriveOutputs,
  foDriven : Option a,
}

-- A drive that keeps the resolved program it ran over beside its report and
-- outputs.
keptResolved : ChainSteps ->
  String ->
  FrontDriveIn ->
  (ResolvedProgram, TcReport, DriveOutputs)
keptResolved steps chainKey d =
  let (r, o) = checkReportOf steps chainKey d
  (d.fdResolved, r, o)

export
frontEnd : (List String -> <e> List (String, List String)) ->
  (FrontDriveIn -> <e> (a, TcReport, DriveOutputs)) ->
  FrontInput ->
  <e> FrontOutput a
frontEnd exportsFor drive = go
  where
    go fi = match fi.fiProgram
      FrontFile file =>
        let (mid, _, _) = file
        frontSingle
          exportsFor
          drive
          fi
          FrontNaming { fnDriveName = fileDriveName mid, fnStampedUnder = "" }
          file
      FrontNamedFile naming file => frontSingle exportsFor drive fi naming file
      FrontGraph mods pairs =>
        let walk =
          guardedFrontWalk
            fi.fiAllowInternal
            fi.fiTrusted
            fi.fiClasses
            fi.fiInputs.diSibling
            fi.fiRuntimeSrc
            fi.fiCoreSrc
        let driveIn =
          resolved => FrontDriveIn {
            fdInputs = fi.fiInputs,
            fdResolved = resolved,
            fdMods = mods,
            fdFileModule = None,
          }
        let driveWith warnings resolved =
          drivenGraph
            drive
            warnings
            (driveIn resolved)
            (seedAll (map midPath mods) [])
        let unblocked =
          chainKey steps served (buckets, resolved) =>
            match bucketsResolveRejected buckets
              True =>
                let (r, outputs, results) =
                  typecheckPassReport
                    steps
                    fi.fiInputs
                    served.slDiags
                    chainKey
                    mods
                    resolved
                    buckets
                FrontOutput {
                  foDiags = results,
                  foReport = r,
                  foOutputs = outputs,
                  foDriven = None,
                }
              False =>
                drivenGraph
                  drive
                  (ServedWarnings
                    (option
                      CompleteWarnings
                      CachedWarnings
                      (foldServeKey
                        steps
                        (resolvedPreludeKey resolved)
                        chainKey))
                    served.slDiags
                    omEmpty)
                  (driveIn resolved)
                  buckets
        let accepted warnings resolved =
          let byFile =
            hintResErrorPairs
              exportsFor
              (resolvedErrorsByFile (map modIdToPath mods) resolved)
          match anyList (p => not (isEmpty (snd p))) byFile
            True => undrivenOutput (map resolveBucket byFile)
            False => driveWith warnings resolved
        match fi.fiPolicy
          NeverDriveRejected =>
            accepted CompleteWarnings (resolveGraph walk pairs)
          CheckServedLibraries served stored =>
            accepted
              (ServedWarnings CompleteWarnings served.slDiags stored.smRows)
              (resolveGraphWithCheckedLibraries
                served.slIds
                stored.smHeaded
                walk
                pairs)
          DriveUnblocked chainKey steps =>
            unblocked
              chainKey
              steps
              noServedLibraries
              (resolvedBuckets
                exportsFor
                walk
                chainKey
                noLibraryTrees
                mods
                pairs)
          DriveUnblockedServed chainKey steps front =>
            let served = front.sfServed
            let resolvedPair =
              resolvedBuckets
                exportsFor
                walk
                chainKey
                LibraryTrees {
                  ltChecked = omFromNames served.slIds omEmpty,
                  ltHeaded = front.sfHeaded,
                }
                mods
                pairs
            if bucketsResolveRejected (fst resolvedPair)
              && not (isEmpty served.slIds) then
              go { fi |
                fiPolicy = DriveUnblocked chainKey steps,
                fiProgram = front.sfFull (),
              }
            else
              unblocked chainKey steps served resolvedPair
          DriveUnblockedOf chainKey steps resolved => unblocked
            chainKey
            steps
            noServedLibraries
            (
              resolvedBucketsOf exportsFor mods resolved,
              resolved,
            )
          ResolvedByGate resolved => driveWith CompleteWarnings resolved

-- A single file's front end: the raw-tree passes, resolve, then [drive] over the
-- file as the module [naming] gives when resolve accepted it.
frontSingle : (List String -> <e> List (String, List String)) ->
  (FrontDriveIn -> <e> (a, TcReport, DriveOutputs)) ->
  FrontInput ->
  FrontNaming ->
  (String, String, List Decl) ->
  <e> FrontOutput a
frontSingle exportsFor drive fi naming (mid, path, raw) =
  -- Desugared before the preludes are looked up: binder ordinals are minted
  -- in that order.  The file's guard is decided by its own module id.
  let desugared = desugarStamped naming.fnDriveName naming.fnStampedUnder raw
  let walk =
    guardedFrontWalk
      (moduleTrusted fi.fiAllowInternal fi.fiTrusted mid)
      []
      (ownClasses (moduleClass fi.fiClasses mid))
      []
      fi.fiRuntimeSrc
      fi.fiCoreSrc
  let s = analyzeSurface exportsFor mid naming.fnDriveName walk raw desugared
  match s.resolveClean
    False => undrivenOutput [(path, s.surfaceDiags)]
    True =>
      let (kept, r, outputs) = drive FrontDriveIn {
        fdInputs = fi.fiInputs,
        fdResolved = s.surfaceResolved,
        fdMods = [],
        fdFileModule = Some mid,
      }
      let tcHalf = tcHalfOfPerModule (map dropModSchemes r.trDiagnostics)
      drivenOutput [(path, s.surfaceDiags ++ tcHalf)] r outputs kept

-- The resolve walk of a front end over the prelude sources [rsrc] and [csrc]
-- (their desugared trees, keyed by their generation) and [sibling], the graph's
-- test sibling pairs: the internal-extern guard is lifted for every module.
export
internalFrontWalk : List SiblingPair -> String -> String -> ResolveWalk
internalFrontWalk sibling rsrc csrc =
  let runtimeP = desugaredPrelude rsrc
  let coreP = desugaredPrelude csrc
  { keyedWalk runtimeP coreP (preludeGeneration rsrc csrc) |
    rwSibling = sibling,
  }

-- `internalFrontWalk` with the guard lifted for every module under
-- [allowInternal], else for the modules [trusted] names.
export
guardedFrontWalk : Bool ->
  List String ->
  TrustClasses ->
  List SiblingPair ->
  String ->
  String ->
  ResolveWalk
guardedFrontWalk allowInternal trusted classes sibling rsrc csrc = { internalFrontWalk sibling rsrc csrc |
  rwAllowInternal = allowInternal,
  rwTrusted = trusted,
  rwClasses = classes,
}

-- The verb's drive of a graph resolve admitted, its per-module diagnostics
-- folded into `buckets`, which hold every loaded file.
drivenGraph : (FrontDriveIn -> <e> (a, TcReport, DriveOutputs)) ->
  GraphWarnings ->
  FrontDriveIn ->
  List (String, List Diag) ->
  <e> FrontOutput a
drivenGraph drive warnings d buckets =
  let (kept, r, outputs) = drive d
  let folded =
    typecheckDiagsFold
      outputs
      d.fdInputs.diSibling
      warnings
      d.fdResolved
      d.fdMods
      (resolvedModules d.fdResolved)
      (map dropModSchemes r.trDiagnostics)
      buckets
  drivenOutput folded r outputs kept

resolveBucket : (String, List ResError) -> (String, List Diag)
resolveBucket (file, errs) = (file, map diagOfResError errs)

undrivenOutput : List (String, List Diag) -> FrontOutput a
undrivenOutput buckets = FrontOutput {
  foDiags = buckets,
  foReport = undrivenReport,
  foOutputs = emptyDriveOutputs (),
  foDriven = None,
}

drivenOutput : List (String, List Diag) ->
  TcReport ->
  DriveOutputs ->
  a ->
  FrontOutput a
drivenOutput buckets r outputs kept = FrontOutput {
  foDiags = buckets,
  foReport = if anyList cjHasErrD buckets then { r | trChecked = None } else r,
  foOutputs = outputs,
  foDriven = Some kept,
}
-- The report of a program no drive checked.
undrivenReport : TcReport
undrivenReport = TcReport {
  trPartial = partialAnalysis [] [] noEntryTables,
  trDiagnostics = [],
  trResidual = [],
  trChecked = None,
  trEvidenceFaults = [],
}

-- resolve over runtime + core (prelude) + target

-- resolve has no per-error loc in the compiler pipeline → None.

-- Only run typecheck when resolve found no errors (same gate as diagnostics.ml).

-- each tcErr is (msg, Option Loc): carry the captured span (B.10.2b).

-- Strip the leading "Warning: " prefix that exhaust/typecheck include in their
-- warning strings, so ppDiag emits "warning: <msg>" not "warning: Warning: <msg>".
-- Convert an exhaustiveness warning (message + optional per-group loc) to a Diag,
-- keying the stable code off the message shape: a constructor-coverage warning on
-- a multi-clause function is `W-NONEXHAUSTIVE-CLAUSES`; a guard gap stays
-- `W-GUARD-INEXHAUSTIVE`.
-- #421: an unknown `deriving (…)` name.  An ERROR, not a warning: the clause
-- silently generated NOTHING, so the program is already broken — it just fails
-- later and elsewhere ("No impl of Banana for X" at the first use site), or never,
-- if that impl is only needed on a rare path.  Naming it where it is written is
-- the whole point.
deriveErrToDiag : (String, Option Loc) -> Diag
deriveErrToDiag (msg, loc) = mkDiag SevError RCannotDerive msg loc

guardWarnToDiag : (DiagCode, String, Option Loc) -> Diag
guardWarnToDiag (code, msg, loc) =
  mkDiag SevWarning code (stripWarnPrefix msg) loc

-- #1375 clause (b) / #1499.  An interface method whose name equals a PRELUDE
-- standalone shadows it: under the adopted clause (a) the bare name denotes the
-- INTERFACE METHOD, so the prelude function is no longer reachable by its bare
-- name anywhere in this module.  Located on the method NAME's own span
-- (`IfaceMethod`'s 4th field, ast.mdk).
--
-- NO machine-applicable `fix`, deliberately: a `Fix` is a SINGLE-SPAN
-- replacement, and the repair (renaming the method) is a multi-site edit — a
-- one-span fix would rewrite the declaration and leave every call site broken.
--
-- The help text names the shim recovery only.  `import core as C` and
-- `import core.{n as pn}` are measured BROKEN today, so naming them would bake a
-- fact that rots the moment prelude aliasing lands; the negative list lives in
-- docs/spec/SHADOW-SEMANTICS.md.
preludeShadowWarnToDiag : String -> (String, String, Option Loc) -> Diag
preludeShadowWarnToDiag modName (_, mname, loc) =
  Diag
    SevWarning
    (Coded WPreludeMethodShadow)
    (stringConcat [
      "interface method `",
      mname,
      "` shadows the prelude function `",
      mname,
      "`, which is no longer reachable by its bare name in ",
      moduleScopeText modName,
    ])
    loc
    (Some (stringConcat ["rename the interface method `", mname, "`"]))
    None
    Alone

-- "module 'main'" when the caller knows the module id; "this module" when it
-- does not (an inline source, the LSP live buffer) — never "module ''".
moduleScopeText : String -> String
moduleScopeText "" = "this module"
moduleScopeText m = stringConcat ["module `", m, "`"]

stripWarnPrefix : String -> String
stripWarnPrefix s =
  if stringSlice 0 9 s == "Warning: " then
    stringSlice 9 (stringLength s) s
  else
    s

-- ── text entry point (for diff gate) ──────────────────────────────────────

export
analyzeToLines : String -> String -> String -> String
analyzeToLines runtimeSrc coreSrc progSrc =
  joinNl (map ppDiag (analyze runtimeSrc coreSrc progSrc))

-- ── helpers ────────────────────────────────────────────────────────────────

-- ── multi-file / project-wide analysis (B.10.5) ─────────────────────────────
--
-- `analyzeProject`: load a root file's
-- transitive import graph with an unsaved-buffer override, then run desugar /
-- resolve / typecheck per module, BUCKETING every diagnostic by its file so the
-- LSP can publish one set of squiggles per file.  Clean files publish `[]` (their
-- bucket is seeded empty), and a bad file does NOT sink the batch — the
-- Result-returning loader + the per-module resolve/typecheck threading make
-- "continue past a broken file" natural (no try/catch needed).
--
-- Two choices of the implementation:
--   * Buckets / the last-good cache are ASSOCIATION LISTS (`List (file, …)`), not
--     a Hashtbl/Map — the established compiler idiom (cf. lsp.mdk's `Docs`); a
--     project opens a handful of files so linear scan is fine, and `Map` is not in
--     the implicit prelude (it lives in stdlib/map.mdk, unreachable from the
--     single-root compiler tree).
--   * Per-module TYPECHECK threads the shared prelude (core) + runtime externs
--     through the exported multi-module `checkModulesDiagsChain`, which runs each
--     module ISOLATED via `checkModuleFull` (only earlier modules' PUBLIC
--     schemes/data are seeded) and harvests that module's own diagnostics by
--     snapshotting the typeErrors/matchWarnings refs after its check (each module
--     starts with a fresh `ModuleCtx`).  This keeps a private same-named helper in one
--     module from colliding with a different-typed one in another.  Resolve uses
--     the exported per-module `resolveModule` directly (it threads exports).

-- A per-file bucket of diagnostics, in dependency order.  Newest pushed last.
-- file → reversed-or-forward diag list; we keep forward order by appending.

-- Look a file's bucket up in the assoc list (None = not seeded yet).
lookupBucket : String -> List (String, List Diag) -> Option (List Diag)
lookupBucket _ [] = None
lookupBucket f ((k, v) :: rest)
  | k == f = Some v
  | otherwise = lookupBucket f rest

-- Replace (or insert) a file's bucket.  Preserves order: an existing key keeps
-- its position; a new key is appended at the end (so files appear in load order).
putBucket : String ->
  List Diag ->
  List (String, List Diag) ->
  List (String, List Diag)
putBucket f v xs0 = go xs0
  where
    go [] = [(f, v)]
    go ((k, old) :: rest)
      | k == f = (f, v) :: rest
      | otherwise = (k, old) :: go rest

-- Append one diagnostic to a file's bucket (seeding the bucket if absent).
pushDiag : String ->
  Diag ->
  List (String, List Diag) ->
  List (String, List Diag)
pushDiag f d buckets = match lookupBucket f buckets
  None => putBucket f [d] buckets
  Some ds => putBucket f (ds ++ [d]) buckets

-- Seed an empty bucket for a file (no-op if already present) so a clean file
-- still appears in the result with `[]` (mirror the empty-bucket seeding).
seedBucket : String -> List (String, List Diag) -> List (String, List Diag)
seedBucket f buckets = match lookupBucket f buckets
  None => putBucket f [] buckets
  Some _ => buckets

-- Append a whole list of diagnostics to one file's bucket.
-- #1019: folding `pushDiag` once per element re-did `existing ++ [d]` for
-- EVERY diag (each `++` O(len existing so far)) — O(n^2) over an n-diag
-- batch. One bulk `existing ++ ds` is a single O(len existing) traversal,
-- same resulting order (existing diags, then the batch, in original order).
export
pushDiags : String ->
  List Diag ->
  List (String, List Diag) ->
  List (String, List Diag)
pushDiags _ [] buckets = buckets
pushDiags f ds buckets = match lookupBucket f buckets
  None => putBucket f ds buckets
  Some existing => putBucket f (existing ++ ds) buckets

-- ── last-good-source cache + wrapped read (mirror wrapped_read) ─────────────
--
-- The cache is a `Ref (List (file, lastSourceThatParsed))`.  `wrappedRead` is the
-- callback handed to the loader: it consults the user's `read` (open buffers),
-- and when the current buffer FAILS to parse it (a) records the real parse-error
-- diagnostic in `staleRef` (so the user still sees the squiggle) and (b) returns
-- the last source that parsed (so one broken file doesn't blank the whole
-- project's downstream analysis).  A buffer that parses updates the cache.

cachePut : String -> String -> List (String, String) -> List (String, String)
cachePut f v xs = (f, v) :: cacheRemove f xs

cacheRemove : String -> List (String, String) -> List (String, String)
cacheRemove _ [] = []
cacheRemove f ((k, v) :: rest)
  | k == f = cacheRemove f rest
  | otherwise = (k, v) :: cacheRemove f rest

-- The wrapped read callback.  `cacheRef` persists last-good sources across
-- analyses (threaded by the caller); `staleRef` collects this round's parse
-- errors (file → Diag) to append after the graph analysis.
wrappedRead : Ref (List (String, String)) ->
  Ref (List (String, Diag)) ->
  Ref (OrdMap (List Decl)) ->
  (String -> <FileRead> Option String) ->
  String ->
  <FileRead> Option String
wrappedRead cacheRef staleRef parseCacheRef read path = do
  src <- read path
  match parseCachedLocated parseCacheRef src
    Ok _ =>
      cacheRef := cachePut path src !cacheRef
      Some src
    Err e =>
      staleRef := (path, parseErrDiag path e) :: !staleRef
      match lookupAssoc path !cacheRef
        Some good => Some good
        None => Some src  -- no cached version → use the broken one
-- fall back to the last source that parsed

-- `wrappedRead` over a load's own caches and reader, collecting into `staleRef`.
wrappedReadFor : ProjectLoad ->
  Ref (List (String, Diag)) ->
  String ->
  <FileRead> Option String
wrappedReadFor load staleRef path =
  wrappedRead load.plCache staleRef load.plParseCache load.plRead path

export
parseErrDiag : String -> ParseError -> Diag
parseErrDiag path e = parseDiagnosticToDiag path (parseErrorDiagnostic e)

-- A load failure as the diagnostic every surface reads, with the file it
-- belongs to and that file's source.  [tsrc] is the entry's source.  An unknown
-- module carries the available-modules hint of the stdlib at [stdlibDir]; `None`
-- lists none.  A parse failure in an imported module is that module's own error
-- against its own source; a package fault belongs to [target] with no location.
export
loadErrorDiag : Option String ->
  String ->
  String ->
  LoadError ->
  <IO> (String, String, Diag)
loadErrorDiag _ _ _ (LoadParseFailed mpath msrc pe) =
  (mpath, msrc, parseErrDiag mpath pe)
loadErrorDiag stdlibDir tsrc target (err@(LoadUnknownModule mid importer site)) =
  let (file, src, loc) = match site
    Some (isrc, iloc) => (importer, isrc, Some iloc)
    None => (target, tsrc, None)
  let projectRoot = map findProjectRootOrSelf (entryDirectory file)
  let roots = toList projectRoot ++ toList stdlibDir
  let decls = parseLocated src
  let note = nestedImportNote roots mid decls
  let help = missingModuleHelp projectRoot stdlibDir (importWritten mid decls)
  let hint = match help
    Some text => "; \{text}"
    None => option "" availableModulesHint stdlibDir
  (
    file,
    src,
    mkDiag SevError RModuleLoad "\{loadErrorMessage err}\{note}\{hint}" loc,
  )
loadErrorDiag _ tsrc target le = match loadErrorSite target le
  Some (code, e, file, fsrc, loc) =>
    (file, optionOr tsrc fsrc, mkDiag SevError code e loc)
  None => (target, tsrc, mkDiag SevError RModuleLoad (loadErrorMessage le) None)

-- [judge] for the modules of the project [target] is in, each checked as it would be
-- on its own.  A module of another project is loaded from this one with what this
-- one's manifest says of its packages, which a check of its own does not read.
export
judgeInProject : TextJudge -> String -> TextJudge
judgeInProject judge target path text =
  let project file = map findProjectRootOrSelf (entryDirectory file)
  if project path == project target then judge path text else []

-- `loadErrorDiag` for a surface that lists every error of a file: a module that
-- does not parse has the errors of its syntax, and beside them what [judge] says of
-- its other declarations.
export
loadErrorDiags : TextJudge ->
  Option String ->
  String ->
  String ->
  LoadError ->
  <IO> (String, String, List Diag)
loadErrorDiags judge _ _ target (LoadParseFailed mpath msrc pe) =
  let own = judgeInProject judge target
  (mpath, msrc, errorsBeside (own mpath) mpath msrc pe)
loadErrorDiags _ stdlibDir tsrc target le =
  let (file, src, d) = loadErrorDiag stdlibDir tsrc target le
  (file, src, [d])

-- A target the entry read refused, as `readTargetE` gives the reason:
-- `R-FILE-NOT-UTF8` for a file that exists but is not UTF-8 text, else
-- `R-FILE-NOT-FOUND`.
export
sourceReadDiag : String -> Option String -> Diag
sourceReadDiag target (Some why) =
  mkDiag SevError RFileNotFound "cannot read file `\{target}`: \{why}" None
sourceReadDiag target None =
  mkDiag SevError RFileNotUtf8 (sourceNotUtf8Message target) None

-- A load fault with no location prints as its message alone, as `medaka check`
-- prints it; every other diagnostic takes [render]'s located envelope.
export
ppDiagOrBare : (Diag -> String) -> Diag -> String
ppDiagOrBare _ (Diag _ (Coded RModuleLoad) msg None _ _ _) = msg
ppDiagOrBare _ (Diag _ (Coded RPackageManifest) msg None _ _ _) = msg
ppDiagOrBare _ (Diag _ (Coded RTestModuleImport) msg None _ _ _) = msg
ppDiagOrBare render d = render d

-- The text `medaka check` prints for a failed load.
export
loadErrorText : TextJudge ->
  Option String ->
  String ->
  String ->
  LoadError ->
  <IO> String
loadErrorText judge stdlibDir tsrc target le =
  let (file, src, ds) = loadErrorDiags judge stdlibDir tsrc target le
  ppDiagsOrBare src file ds

-- The errors [ds] of one file as the command line prints them.
export
ppDiagsOrBare : String -> String -> List Diag -> String
ppDiagsOrBare src file ds =
  joinNl (map (ppDiagOrBare (ppDiagCliLines (srcLinesArr src) file)) ds)

-- ── project analysis ────────────────────────────────────────────────────────
--
-- runtimeSrc / coreSrc seed the extern + prelude scope (as in `analyze`); `read`
-- supplies open-buffer overrides; entry + roots drive the loader.  Returns one
-- (file, List Diag) per file in the graph (clean files → []).
--
-- LSP latency (parse-cache): the LSP runs this on EVERY didChange.  `parseCacheRef`
-- is a session-lived source→decls memo threaded by the caller; the import graph is
-- loaded via loadProgramFilesLocatedCached so an UNCHANGED dependency module skips
-- re-parsing (only the edited entry buffer's new source misses).  The runtime/core
-- prelude desugar goes through the process-wide content-keyed `desugaredPrelude`
-- memo (frontend/desugar_cache.mdk) — the SAME memo a single file's front end
-- fills — so the two arms share one prelude artifact, and a caller that passes a
-- fresh `Ref []` per call (the playground's multi-module arm) still pays the
-- prelude parse+desugar once per process, not once per call.

-- One project-analysis load: the caches and reader it goes through, the entry and
-- search roots it walks from, and the runtime/core prelude sources it checks
-- against.  `plCache` persists last-good sources across calls; `plParseCache` lets
-- an unchanged module skip re-parsing.  `plOwnership` is the stdlib ownership of
-- the graph the load reads.
public export data ProjectLoad = ProjectLoad {
  plCache : Ref (List (String, String)),
  plParseCache : Ref (OrdMap (List Decl)),
  plParse : ModuleParser,
  plFacts : Option (List LoadedDecls -> <IO> (DriveInputs, OrdMap String)),
  plOwnership : List LoadedDecls -> <IO> (Bool, List String),
  plRead : String -> <FileRead> Option String,
  plEntry : String,
  plRoots : List String,
  plRuntimeSrc : String,
  plCoreSrc : String,
}

-- A `ProjectLoad` plus the internal-extern trust the resolve pass applies.
public export data ProjectQuery = ProjectQuery {
  pqLoad : ProjectLoad,
  pqTrust : QueryTrust,
}

-- The modules that may name an internal extern: every one, those `projectTrust`
-- derives from the loaded graph as judged against the stdlib's directory, or the
-- named ones, every other being of the class given.
public export data QueryTrust =
  | TrustEvery
  | TrustJudged String
  | TrustNamed (List String) TrustClass

-- A load with fresh, call-private caches.  A caller whose caches must outlive the
-- call (the LSP's session caches) builds its own `ProjectLoad`.
export
freshLoad : (String -> <FileRead> Option String) ->
  String ->
  List String ->
  String ->
  String ->
  ProjectLoad
freshLoad read entry roots runtimeSrc coreSrc = ProjectLoad {
  plCache = Ref [],
  plParseCache = Ref omEmpty,
  plParse = sourceCheckFiles.cfParse,
  plFacts = None,
  plOwnership = rootsOwnership entry roots,
  plRead = read,
  plEntry = entry,
  plRoots = roots,
  plRuntimeSrc = runtimeSrc,
  plCoreSrc = coreSrc,
}

-- The stdlib ownership of a graph loaded from [entry] over [roots], whose last
-- is the stdlib's directory.
export
rootsOwnership : String ->
  List String ->
  List LoadedDecls ->
  <IO> (Bool, List String)
rootsOwnership entry roots mods = match last roots
  Some stdlibDir =>
    stdlibOwnership entry roots stdlibDir (map dropPathTriple mods)
  None => (False, [])

-- The query that trusts every module: `allowInternal` set, no trusted-module list.
export
openQuery : ProjectLoad -> ProjectQuery
openQuery load = ProjectQuery { pqLoad = load, pqTrust = TrustEvery }

-- The query that trusts what `check` trusts without `--allow-internal`: the
-- modules `projectTrust` derives from the loaded graph, judged against
-- [stdlibDir].
export
checkQuery : ProjectLoad -> String -> ProjectQuery
checkQuery load stdlibDir =
  ProjectQuery { pqLoad = load, pqTrust = TrustJudged stdlibDir }

-- The `allowInternal` flag and trusted-module list the query's trust
-- stands for over the graph [mods] a load read.  They gate the internal-extern
-- guard on the RESOLVE pass as `resolveModulesErrorsPairsG` (the human
-- `check`/`run`/`build` multi-module gate) does: a module is trusted (no
-- internalExterns restriction) when `allowInternal` is set OR its modId is in
-- the trusted set.
queryTrust : QueryTrust ->
  ProjectLoad ->
  List (String, String, List Decl) ->
  <IO> (Bool, List String, TrustClasses)
queryTrust TrustEvery _ _ = (True, [], noClasses)
queryTrust (TrustNamed trusted cls) _ _ = (False, trusted, ownClasses cls)
queryTrust (TrustJudged stdlibDir) load mods =
  let (trusted, classes) =
    projectTrust load.plEntry load.plRoots stdlibDir (map dropPathTriple mods)
  (False, trusted, classes)

export
analyzeProject : (List String -> <e> List (String, List String)) ->
  ProjectQuery ->
  <IO | e> List (String, List Diag)
analyzeProject exportsFor query =
  let (_, results) = analyzeProjectFull exportsFor query
  results

-- `analyzeProject` also handing back the per-module `(schemes, errs, warns)` the
-- graph driver produced — see `typecheckPassReport`.  A load failure never reaches a
-- typecheck, so its per-module list is empty and only the diagnostics it attributes
-- to the entry file carry any verdict.
analyzeProjectFull : (List String -> <e> List (String, List String)) ->
  ProjectQuery ->
  <IO | e> (List ModDiags, List (String, List Diag))
analyzeProjectFull exportsFor query =
  let (report, results) = analyzeProjectReport exportsFor query
  match report
    Some r => (r.trDiagnostics, results)
    None => ([], results)

-- `analyzeProjectFull` handing back the typecheck drive's whole report (`None`
-- on a load failure, which reaches no typecheck).
export
analyzeProjectReport : (List String -> <e> List (String, List String)) ->
  ProjectQuery ->
  <IO | e> (Option TcReport, List (String, List Diag))
analyzeProjectReport exportsFor query =
  let (keyed, results) = analyzeProjectKeyed exportsFor query
  (map (k => fst (fst k)) keyed, results)

-- A loaded graph's identity: the entry's module id, and `moduleStepKey` of every
-- module in load order.  Two loads with equal ids read the same modules from
-- the same paths with the same sources.  A `None` step means the loader kept no
-- source record for that module, so the graph cannot be identified.
public export data GraphId = GraphId {
  giEntry : String,
  giSteps : List (Option String),
}

export
graphIdOf : List (String, String, List Decl) -> GraphId
graphIdOf mods = GraphId {
  giEntry = lastModId mods,
  giSteps = map moduleStepKey mods,
}

lastModId : List (String, String, List Decl) -> String
lastModId mods = match last mods
  Some (mid, _, _) => mid
  None => ""

export
graphIdSame : GraphId -> GraphId -> Bool
graphIdSame a b =
  a.giEntry == b.giEntry && allList isSome a.giSteps && a.giSteps == b.giSteps

-- `analyzeProjectReport` handing back, beside the report, the outputs of its
-- drive and the identity of the graph its load read.
export
analyzeProjectKeyed : (List String -> <e> List (String, List String)) ->
  ProjectQuery ->
  <IO | e> (Option ((TcReport, DriveOutputs), GraphId), List (String, List Diag))
analyzeProjectKeyed exportsFor query =
  let analysis = analyzeProjectResolved exportsFor query
  (analysis.paKeyed, analysis.paDiags)

-- What the project analysis hands back: the check of the graph with the identity
-- of what it read, the graph as its resolve read it (the one tree the check
-- drive ran over; `None` when the load failed or resolve rejected the program),
-- what that drive leaves for the target verdict, and the diagnostics by file.
public export data ProjectAnalysis = ProjectAnalysis {
  paKeyed : Option ((TcReport, DriveOutputs), GraphId),
  paResolved : Option ResolvedProgram,
  paDrive : Option CheckDrive,
  paDiags : List (String, List Diag),
}

-- `analyzeProjectKeyed` handing back too the graph as its resolve read it.
export
analyzeProjectResolved : (List String -> <e> List (String, List String)) ->
  ProjectQuery ->
  <IO | e> ProjectAnalysis
analyzeProjectResolved exportsFor query =
  let load = query.pqLoad
  let staleRef = newStale ()
  let wread = wrappedReadFor load staleRef
  projectKeyedFromLoad
    exportsFor
    query
    staleRef
    (loadProgramFilesLocatedCachedNotesE
      load.plParse
      load.plParseCache
      wread
      load.plEntry
      load.plRoots)

-- `analyzeProjectKeyed` beside the text of every file the load read, by the
-- path it named the file at, and the judgement of the load's package graph.
public export data SourcesAnalysis = SourcesAnalysis {
  saKeyed : Option ((TcReport, DriveOutputs), GraphId),
  saDrive : Option CheckDrive,
  saDiags : List (String, List Diag),
  saSources : OrdMap String,
  saJudged : GraphJudged,
}

export
analyzeProjectKeyedSources : (List String -> <e> List (String, List String)) ->
  ProjectQuery ->
  <IO | e> SourcesAnalysis
analyzeProjectKeyedSources exportsFor query =
  let (loaded, analysis) = keyedLoad exportsFor query
  SourcesAnalysis {
    saKeyed = analysis.paKeyed,
    saDrive = analysis.paDrive,
    saDiags = analysis.paDiags,
    saSources = loaded.jlSources,
    saJudged = loaded.jlJudged,
  }

-- The load of [query] beside the analysis of what it read.
keyedLoad : (List String -> <e> List (String, List String)) ->
  ProjectQuery ->
  <IO | e> (JudgedLoad, ProjectAnalysis)
keyedLoad exportsFor query =
  let load = query.pqLoad
  let staleRef = newStale ()
  let wread = wrappedReadFor load staleRef
  let loaded =
    loadProgramFilesLocatedCachedSourcesJudgedE
      load.plParse
      load.plParseCache
      wread
      load.plEntry
      load.plRoots
  (loaded, projectKeyedFromLoad exportsFor query staleRef loaded.jlResult)

projectKeyedFromLoad : (List String -> <e> List (String, List String)) ->
  ProjectQuery ->
  Ref (List (String, Diag)) ->
  Result LoadError (List (String, String, List Decl), List OverrideNote) ->
  <IO | e> ProjectAnalysis
-- Dependency errors keep the destination file and the exact located parser error.
projectKeyedFromLoad _exportsFor _query staleRef (Err (LoadParseFailed mpath msrc pe)) =
  failedAnalysis
    (appendStale staleRef [(mpath, parseFailureDiags mpath msrc pe)])
-- Every other fault is `check`'s reading of it: a cycle or test-module import
-- belongs to the importing module, as an unknown module does.
-- The entry's source is the last one that parsed, which is what the loader read.
projectKeyedFromLoad _exportsFor query staleRef (Err le) =
  let load = query.pqLoad
  let entrySrc = optionOr "" (lookupAssoc load.plEntry !load.plCache)
  let (file, _, d) = loadErrorDiag (last load.plRoots) entrySrc load.plEntry le
  failedAnalysis (appendStale staleRef [(file, [d])])
projectKeyedFromLoad exportsFor query staleRef (Ok (mods, notes)) =
  let load = query.pqLoad
  let roots = load.plRoots
  let (allowInternal, trusted, classes) = queryTrust query.pqTrust load mods
  let chainKey = chainKeyOf load.plEntry roots
  let (inputs, steps) = match load.plFacts
    None => (ownedInputs load mods, RecordSteps)
    Some prepare =>
      let (config, files) = prepare mods
      (config, RecordFiles files)
  let front = frontEnd exportsFor (keptResolved steps chainKey) FrontInput {
    fiInputs = { inputs |
      diSibling = siblingPairsOf roots mods,
    },
    fiAllowInternal = allowInternal,
    fiTrusted = trusted,
    fiClasses = classes,
    fiRuntimeSrc = load.plRuntimeSrc,
    fiCoreSrc = load.plCoreSrc,
    fiPolicy = DriveUnblocked chainKey steps,
    fiProgram = FrontGraph mods (desugaredModPairs mods),
  }
  ProjectAnalysis {
    paKeyed = Some ((front.foReport, front.foOutputs), graphIdOf mods),
    paResolved = front.foDriven,
    paDrive =
      map
        (resolved =>
          checkDriveOf
            (omKeys inputs.diStdlibOwned)
            mods
            resolved
            front.foReport
            front.foOutputs)
        front.foDriven,
    paDiags = appendStale staleRef (withOverrideNotes notes front.foDiags),
  }

-- The inputs of a drive over the graph [mods] that [load] read.
ownedInputs : ProjectLoad -> List LoadedDecls -> <IO> DriveInputs
ownedInputs load mods =
  let (flat, owned) = load.plOwnership mods
  driveInputsFor !selectedProfile flat owned

-- A load that failed: no check, no graph, the diagnostics it left.
failedAnalysis : List (String, List Diag) -> ProjectAnalysis
failedAnalysis diags = ProjectAnalysis {
  paKeyed = None,
  paResolved = None,
  paDrive = None,
  paDiags = diags,
}

-- A requirement the root manifest replaced, as the warning of the manifest that
-- holds it, at the line of the requirement.
overrideDiag : OverrideNote -> Diag
overrideDiag n =
  mkDiag
    SevWarning
    WPackageOverride
    n.onText
    (Some (Loc n.onFile n.onLine 0 n.onLine 0))

-- [buckets] with the notes of the replaced requirements added, each to the
-- bucket of its manifest.
export
withOverrideNotes : List OverrideNote ->
  List (String, List Diag) ->
  List (String, List Diag)
withOverrideNotes notes buckets =
  fold (acc n => pushDiags n.onFile [overrideDiag n] acc) buckets notes

-- [cj] with the notes of the replaced requirements added, each to the entry of
-- its manifest.  A rendered envelope is a load failure, which has no notes.
export
cjWithOverrideNotes : List OverrideNote -> CheckJson -> CheckJson
cjWithOverrideNotes notes (CjParts key triples) =
  CjParts key (fold (acc n => addNoteTriple n acc) triples notes)
cjWithOverrideNotes _ cj = cj

addNoteTriple : OverrideNote ->
  List (String, String, List Diag) ->
  List (String, String, List Diag)
addNoteTriple n triples =
  if anyList ((f, _, _) => f == n.onFile) triples then
    cjFoldIntoFile n.onFile [overrideDiag n] triples
  else
    triples ++ [(n.onFile, "", [overrideDiag n])]

-- The notes on stderr, each as the line it is.
export
emitOverrideNotes : List OverrideNote -> <IO> Unit
emitOverrideNotes notes = each (n => ePutStrLn n.onText) notes

-- Whether resolve rejected any module of a bucketed graph.
bucketsResolveRejected : List (String, List Diag) -> Bool
bucketsResolveRejected buckets = anyList (b => resolveRejected (snd b)) buckets

-- A load error (cycle / unknown module / unreadable file) is attributed to the
-- entry file (the compiler loader returns a single Err string without a per-file
-- split).

-- Load the graph rooted at `entry` (the same loader + cache + read disk-fallback
-- analyzeProject uses) and return the ENTRY module's own top-level schemes, as that
-- module reads their type names, taken
-- from `projectEntryAnalysis`'s `PartialAnalysis`; the rest of that analysis (the
-- prelude's schemes, the entry's locals and seed) is dropped.  None on a load
-- error (a buffer with an unresolved import).
export
projectEntrySchemes : ProjectLoad -> <IO> Option (List (String, PubScheme))
projectEntrySchemes load =
  map
    (pa =>
      map
        ((n, p) => (n, pubSchemeIn pa.paTypeScope p))
        (publishedEntrySchemes pa.paSchemes))
    (projectEntryAnalysis load)

-- `projectEntrySchemes` handing back its drive's `PartialAnalysis`: every
-- module's schemes, the prelude's, and the last-checked module's locals and seed.
projectEntryAnalysis : ProjectLoad -> <IO> Option PartialAnalysis
projectEntryAnalysis load =
  projectEntryAnalysisOr noStdlibExports (_ => None) load

-- `projectEntryAnalysis` that first asks `kept` for an analysis of the graph it
-- loaded, and drives only when `kept` has none.  The drive is handed the graph
-- resolved through the pass cache a publish over the same load fills, as the
-- publish resolves it (`openQuery`'s walk), so a module it served is served here
-- and one this computes is the verdict, hints included, the publish would record
-- ([exportsFor] is the publish's).
export
projectEntryAnalysisOr : (List String -> <IO> List (String, List String)) ->
  (GraphId -> Option PartialAnalysis) ->
  ProjectLoad ->
  <IO> Option PartialAnalysis
projectEntryAnalysisOr exportsFor kept load =
  let roots = load.plRoots
  let staleRef = newStale ()
  let wread = wrappedReadFor load staleRef
  match (loadProgramFilesLocatedCachedNotesE
    load.plParse
    load.plParseCache
    wread
    load.plEntry
    roots)
    Err _ => None
    Ok (mods, _) => match kept (graphIdOf mods)
      Some pa => Some pa
      None =>
        let sibling = siblingPairsOf roots mods
        -- The walk's prelude key is the SAME one `analyzeProject` mints, so
        -- hover/completion shares the process-wide prelude interface instead of
        -- re-typechecking and re-solving runtime + core per request.
        let walk = internalFrontWalk sibling load.plRuntimeSrc load.plCoreSrc
        let (_, resolved) =
          servedResolve
            exportsFor
            walk
            (chainKeyOf load.plEntry roots)
            noLibraryTrees
            mods
            (desugarGraph mods)
        let (inputs, files) = match load.plFacts
          None => (ownedInputs load mods, omEmpty)
          Some prepare => prepare mods
        let config = { inputs | diSibling = sibling }
        if omSize files == 0 then
          Some (checkModulesPartialK config resolved)
        else
          let (report, _) =
            checkChainReport
              (RecordFiles files)
              config
              False
              (chainKeyOf load.plEntry roots)
              mods
              resolved
          Some report.trPartial

-- resolve per module (threading exports), bucketing by file.

-- typecheck per module via prefix-diff, bucketing by file.

-- finally fold in the stale parse-error diagnostics (and seed their files).

-- newStale: a fresh per-call stale-collection Ref.
newStale : Unit -> Ref (List (String, Diag))
newStale _ = Ref []

-- (modId, path, decls) → path (the bucket key) and the desugared decls helper.
export
midPath : (String, String, List Decl) -> String
midPath (_, p, _) = p

export
seedAll : List String -> List (String, List Diag) -> List (String, List Diag)
seedAll [] buckets = buckets
seedAll (f :: fs) buckets = seedAll fs (seedBucket f buckets)

-- Append the collected stale parse-error diagnostics into their files' buckets
-- (seeding the bucket first so the file appears even if it produced nothing else).
appendStale : Ref (List (String, Diag)) ->
  List (String, List Diag) ->
  List (String, List Diag)
appendStale staleRef buckets = foldStale !staleRef buckets

foldStale : List (String, Diag) ->
  List (String, List Diag) ->
  List (String, List Diag)
foldStale [] buckets = buckets
foldStale ((path, d) :: rest) buckets =
  foldStale rest (pushDiag path d (seedBucket path buckets))

-- ── resolve pass (per module, threading exports) ────────────────────────────
-- Mirror analyze_project's resolve loop: resolveModuleIn per module in dependency
-- order, accumulating ModuleExports, bucketing each module's errors by its file.
-- Guarded via `rwAllowInternal`/`rwTrusted` exactly like
-- `resolveModulesErrorsPairsG` (the human check/run/build multi-module gate), so
-- this pass rejects an internal-extern violation the way that gate does (#1362).
-- Resolve errors have no per-error loc in the compiler pipeline → None.
-- `known` is a Map keyed by module id (as in resolve.mdk's driver): each module's
-- imports resolve via an O(log n) `findExports` lookup, and `omInsert exp.modId
-- exp known` threads each module's exports to the next.
--
-- `mods`' decls are already DESUGARED (the caller shares one `desugarModule` per
-- module with the typecheck half).  [served] is the chain key of an analyze that
-- serves each module's verdict from `passCacheRef`, `None` for one that resolves
-- every module afresh; [ids] holds the resolve identities of the modules before
-- and [done] their resolved values, last first.  A served module's value is the
-- one its entry recorded.  [trees] says which modules a file stands for, which a
-- module's entry is keyed by: an entry recorded for a module resolved as a checked
-- library, or as its heads, is never served to a pass that resolves it in full.
resolvePass : (List String -> <e> List (String, List String)) ->
  ResolveWalk ->
  (String -> Option (String, List Decl)) ->
  LibraryTrees ->
  Option String ->
  OrdMap ModuleExports ->
  OrdMap Int ->
  List (String, String, List Decl) ->
  List (String, List Diag) ->
  List ResolvedModule ->
  <e> (List (String, List Diag), List ResolvedModule)
resolvePass exportsFor walk subjectOf trees served = go
  where
    go _ _ [] buckets done = (buckets, reverseL done)
    go known ids ((m@(mid, path, desugared)) :: rest) buckets done =
      let trusted = moduleTrusted walk.rwAllowInternal walk.rwTrusted mid
      -- A module's verdict reads, beside its own decls and its imports' exports, its
      -- trust (#1362), whether any module came before it (a missing import is
      -- `UnknownModule` after the first module and a stub in the first), and whether
      -- it judges its imports as its subject's test sibling.
      let subject = subjectOf mid
      let checked = omHasKey mid trees.ltChecked && not (isEmpty rest)
      let graph =
        map
          (k => joinNl [
            k,
            boolKey trusted,
            classKey (moduleClass walk.rwClasses mid),
            boolKey (omSize known == 0),
            boolKey (isSome subject),
            treeKey trees checked,
          ])
          served
      let (diags, resolved, ident) = servedPass resolveSlot graph ids m (_ =>
        let r = resolveGraphModule checked walk subject known mid desugared
        (resolveErrorDiags exportsFor (resolvedModuleErrors r), r))
      go
        (option
          known
          (exp => omInsert exp.modId exp known)
          (resolvedExports resolved))
        (withIdentity mid ident ids)
        rest
        (pushDiags path diags buckets)
        (resolved :: done)

-- The modules a pass resolves as checked libraries (a fresh interface file stands
-- for their body checks; the last module of a graph never is one), and whether
-- the decls it was given for them are their heads.
data LibraryTrees = LibraryTrees { ltChecked : OrdMap Unit, ltHeaded : Bool }

noLibraryTrees : LibraryTrees
noLibraryTrees = LibraryTrees { ltChecked = omEmpty, ltHeaded = False }

-- The part of a module's pass key that says how its tree was resolved.
treeKey : LibraryTrees -> Bool -> String
treeKey trees checked
  | not checked = "full"
  | trees.ltHeaded = "heads"
  | otherwise = "file"

-- One module's resolve errors as its bucket's diagnostics, an unbound name with
-- the import remedy [exportsFor] offers.
resolveErrorDiags : (List String -> <e> List (String, List String)) ->
  List ResError ->
  <e> List Diag
resolveErrorDiags exportsFor errs =
  map diagOfResError (hintResErrors exportsFor errs)

-- The buckets `resolvePass` gives a graph whose modules [resolved] already
-- holds, each module's diagnostics against its own file.
resolvedBucketsOf : (List String -> <e> List (String, List String)) ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  <e> List (String, List Diag)
resolvedBucketsOf exportsFor mods resolved =
  fold
    (buckets (path, errs) =>
      pushDiags path (resolveErrorDiags exportsFor errs) buckets)
    (seedAll (map midPath mods) [])
    (resolvedErrorsByFile (map modIdToPath mods) resolved)

-- [ids] with [mid]'s identity, when its pass handed one out.
withIdentity : String -> Option Int -> OrdMap Int -> OrdMap Int
withIdentity mid ident ids = option ids (i => omInsert mid i ids) ident

boolKey : Bool -> String
boolKey True = "T"
boolKey False = "F"

-- The cache key of a module's class: it picks the remedy its internal-extern
-- error prints, which a served verdict carries.
classKey : TrustClass -> String
classKey TrustOwnProject = "own"
classKey TrustDependency = "dep"
classKey TrustNoProject = "none"
classKey TrustWorkingDirectory = "cwd"
classKey TrustNoFile = "text"
classKey TrustHeld = "held"

-- ── typecheck pass (per module, ISOLATED) ───────────────────────────────────
-- Run the shared multi-module typecheck (`checkModulesDiagsChain`): core + runtime are
-- seeded ONCE and each module is checked in its OWN frame via `checkModuleFull`
-- (only earlier modules' PUBLIC schemes/data carry forward), harvesting that
-- module's own diagnostics from the typeErrors/matchWarnings refs.  This gives the
-- per-module isolation, so a private helper named
-- the same across two modules but with different types never collides.
-- Guard-exhaustiveness warnings still come from the RAW (pre-desugar) module decls
-- (checkGuardExhaustiveness needs the surface `EGuards` shape, gone after desugar),
-- bucketed per file alongside the module's type diagnostics.
-- It hands back the drive's whole report and outputs, whose `trDiagnostics` is
-- the per-module `(schemes, errs, warns)` list, beside the bucketed diagnostics.
-- `typecheckDiagsFold` keeps consuming exactly `(errs, warns)`: the schemes are
-- a projection beside the fold, never an input to it.  `resolved` is the graph
-- as the caller's resolve read it, so the graph is desugared once per analyze.
-- `frontEnd` runs it over a graph resolve rejected under `DriveUnblocked`.
typecheckPassReport : ChainSteps ->
  DriveInputs ->
  OrdMap (List TcDiag) ->
  String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  List (String, List Diag) ->
  (TcReport, DriveOutputs, List (String, List Diag))
typecheckPassReport steps inputs carried chainKey mods resolved buckets =
  let coreP = resolvedCore resolved
  let preludeKey = resolvedPreludeKey resolved
  let modPairs = resolvedModules resolved
  -- The graph analogue of a single file's `resolveClean` gate, per module: a
  -- module resolve rejected, or one importing such a module, is not typechecked
  -- (its resolve errors already are the verdict, so a drive adds nothing).
  -- The blocked set is closed under importers, so what remains is closed under
  -- imports and still checks in dependency order.
  -- A rejected graph still records the interfaces and pass entries of the modules
  -- it checks, and a later accepted graph serves them, when the blocked modules
  -- declare no impl and no interface: the key of a module the drive checks then
  -- holds what the whole graph's would.  When they declare one, a module's key holds
  -- rows this drive does not read, so the drive serves what a drive of the whole
  -- graph recorded and records nothing (`ServingWithin`), and the interfaces of the
  -- blocked modules are kept for the graph that is accepted again.
  let blocked = resolveBlockedMods buckets omEmpty mods
  let checkedMods = filterList ((mid, _, _) => not (omHasKey mid blocked)) mods
  let checkedResolved = restrictResolved (map modIdOf checkedMods) resolved
  -- A value `main`'s auto-print obligation is posed by this drive, unless some
  -- module is resolve-rejected: the entry is then not the graph's last checked
  -- module.
  let rejected = bucketsResolveRejected buckets
  let valueMain = not rejected && valueMainCandidate coreP modPairs
  let seeded = match steps
    RecordSteps => Some omEmpty
    RecordFiles files => Some files
    StoreSteps _ _ _ => None
    NoSteps => None
  let keyedApart =
    anyList
      (m =>
        omHasKey (fst m) blocked
          && not
            (isEmpty (moduleRows m) && isEmpty (interfaceRows (fst m) (snd m))))
      modPairs
  let (driven, outputs) = match seeded
    Some files if keyedApart =>
      narrowInterfaces steps mods
      checkModulesChainReportFor
        inputs
        valueMain
        chainKey
        (ServingWithin (map moduleStepKey checkedMods) files (map modIdOf mods))
        checkedResolved
    _ =>
      checkChainReport
        steps
        inputs
        valueMain
        chainKey
        checkedMods
        checkedResolved
  -- The drive covers only the modules resolve let through, so on a rejected graph
  -- its report checks a program that is not the one loaded.
  let report = if rejected then { driven | trChecked = None } else driven
  (
    report,
    outputs,
    typecheckDiagsFold
      outputs
      inputs.diSibling
      (ServedWarnings
        (option
          CompleteWarnings
          CachedWarnings
          (foldServeKey steps preludeKey chainKey))
        carried
        omEmpty)
      resolved
      mods
      modPairs
      (map dropModSchemes report.trDiagnostics)
      buckets,
  )

-- `check`'s drive of a graph, keyed under `chainKey`: with `RecordSteps` a module
-- whose source and import closure are unchanged since its interface was recorded is
-- served from it, so only the modules an edit reaches are re-checked
-- (types/typecheck.mdk, `diagsServe`).  `mods` are the loaded triples `pairs`
-- desugars.
checkChainReport : ChainSteps ->
  DriveInputs ->
  Bool ->
  String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  (TcReport, DriveOutputs)
checkChainReport steps inputs valueMain chainKey mods resolved =
  narrowInterfaces steps mods
  checkModulesChainReportFor
    inputs
    valueMain
    chainKey
    (stepKeysFor steps inputs.diStdlibOwned mods)
    resolved

-- A recording drive keeps the interfaces of its own graph's modules and no others.
narrowInterfaces : ChainSteps -> List (String, String, List Decl) -> Unit
narrowInterfaces NoSteps _ = ()
narrowInterfaces _ mods = retainModuleInterfaces (map modIdOf mods)

modIdOf : (String, String, List Decl) -> String
modIdOf (mid, _, _) = mid

-- The drive's step keys.  A drive that records keys every module; one that does
-- not keys only the stdlib-owned modules of [owned], which a `check` may have
-- seeded from their interface files, and records nothing.
stepKeysFor : ChainSteps ->
  OrdMap Unit ->
  List (String, String, List Decl) ->
  StepKeys
stepKeysFor RecordSteps _ mods = Recording (map moduleStepKey mods)
stepKeysFor (RecordFiles files) _ mods =
  RecordingWithFiles (map moduleStepKey mods) files
stepKeysFor (StoreSteps seeded content expected) _ mods =
  RecordingForFiles (map moduleStepKey mods) seeded content expected
stepKeysFor NoSteps owned mods = ReadOnly (fileStepKeys owned mods)

fileStepKeys : OrdMap Unit ->
  List (String, String, List Decl) ->
  List (Option String)
fileStepKeys owned =
  map (m => if omHasKey (modIdOf m) owned then moduleStepKey m else None)

-- The keys of a drive of [d]'s graph that serves the stdlib modules a seed read
-- (`interface_files.seedCheckedLibraries`) and records nothing, as `run`'s serving
-- drive does (`tools/run_drive`); None for a single file, which loads no stdlib
-- module.
export
servingKeys : FrontDriveIn -> Option StepKeys
servingKeys d = match d.fdMods
  [] => None
  mods =>
    map
      (_ => stepKeysFor NoSteps d.fdInputs.diStdlibOwned mods)
      (resolvedPreludeKey d.fdResolved)

-- Only tree files loaded for this drive have binders in its desugared graph.
export
servingTreeKeys : List String -> FrontDriveIn -> Option StepKeys
servingTreeKeys seeded d = savedTreeKeys seeded d.fdMods d.fdResolved

export
savedTreeKeys : List String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  Option StepKeys
savedTreeKeys [] _ _ = None
savedTreeKeys seeded mods resolved =
  map
    (_ => ReadOnlyTrees (fileStepKeys (omFromNames seeded omEmpty) mods))
    (resolvedPreludeKey resolved)

-- Only complete diagnostic folds can be reused by an editor or JSON request.
-- `ServedWarnings base carried stored` is `base` for every module but those
-- `carried` holds, and those of `stored` the drive served: a fresh interface file
-- served them, and its rows stand for their raw-tree diagnostics.  A module of
-- `stored` the drive checked has its rows computed: the file was written by a
-- check of it under other imports.
data GraphWarnings =
  | CompleteWarnings
  | CachedWarnings String
  | ServedWarnings GraphWarnings (OrdMap (List TcDiag)) (OrdMap (List TcDiag))

-- The non-typecheck half of `typecheckPassReport`, over per-module `(errs, warns)` a
-- driver already produced: fold in each module's guard-exhaustiveness, `deriving`
-- and prelude-standalone-shadow diagnostics and bucket the lot by file path.
-- `frontEnd` reaches it with whatever the verb's drive returned (for `run`,
-- `check-policy`, `build` and `medaka test`'s gate, the elaboration), so the
-- graph is rendered from ONE typecheck rather than from a second, check-only one.
-- Both drivers' diagnostics must bucket, filter and order identically, which is
-- why there is one fold.
-- CachedWarnings carries the chain key for the editor's complete diagnostic fold.
typecheckDiagsFold : DriveOutputs ->
  List SiblingPair ->
  GraphWarnings ->
  ResolvedProgram ->
  List (String, String, List Decl) ->
  List (String, List Decl) ->
  List (String, (List TcDiag, List TcDiag)) ->
  List (String, List Diag) ->
  List (String, List Diag)
typecheckDiagsFold outputs sibling allWarnings resolved mods modPairs tcByMid buckets =
  -- The rows the drive's caller read of a module it seeded from a file stand
  -- for that module's raw-tree diagnostics when the drive served it.
  let seeded = restrictedPairs outputs.doServed outputs.doCarried
  let (warnings, carried) = match allWarnings
    ServedWarnings base rows stored => (
      base,
      omFromPairs (restrictedPairs outputs.doServed stored ++ seeded) rows,
    )
    _ => (allWarnings, omFromPairs seeded omEmpty)
  let served = match warnings
    CachedWarnings key => Some key
    _ => None
  let coreP = resolvedCore resolved
  let preludeDecls = resolvedRuntime resolved ++ coreP
  let desugaredPool = omFromPairs (reverseL modPairs) omEmpty
  let passes = RawPasses {
    rpCarried = carried,
    rpCoreExports = coreExports coreP,
    rpExports = resolvedExportTable resolved,
    rpSubjectOf = importerSubject sibling modPairs,
    rpPool = omFromPairs (map rawPairOf mods) omEmpty,
    rpPrelude = preludeDecls,
    -- #1499: the prelude-standalone operand is the prelude alone, not the
    -- oracle's decls, which fold in other modules' declarations and would turn
    -- this into a different (cross-module standalone) rule.
    rpShadowPool = preludeStandaloneSet preludeDecls,
    -- #2738's operand: every module whose decls this compile has, keyed the way a
    -- `DUse`'s `useModId` spells it, with the prelude under the same
    -- `"core"` key `meIfaceExports` (`DeclEnvs.deMethods`) uses.  The detector
    -- reads a DEPENDENCY's decls (the displaced function's own signature lives
    -- there, not here), which is exactly the operand the flat path cannot have.
    rpShadowGraph = ("core", preludeDecls) :: modPairs,
    rpOutputs = outputs,
    rpDesugared = desugaredPool,
    rpTc = omFromPairs (reverseL tcByMid) omEmpty,
    rpResErrors = omFromPairs (resolvedErrorsByModule resolved) omEmpty,
  }
  foldModuleTc
    passes
    (option
      None
      (k => foldGraphPart k outputs mods (listLen modPairs) desugaredPool)
      served)
    omEmpty
    omEmpty
    mods
    buckets

-- What every module's raw-tree passes share: the prelude's exports and decls, the
-- test subject of each module (`importerSubject`), the graph's raw decls by module
-- id (the constructor declarations a module's imports bind are found there), the
-- prelude-standalone set, the desugared graph the import-shadow detector reads, the
-- desugared decls by module id, the drive's outputs, and the typechecker's (errs,
-- warns) by module id.
data RawPasses = RawPasses {
  rpCarried : OrdMap (List TcDiag),
  rpCoreExports : ModuleExports,
  rpExports : OrdMap ModuleExports,
  rpSubjectOf : String -> Option (String, List Decl),
  rpPool : OrdMap (List Decl),
  rpPrelude : List Decl,
  rpShadowPool : OrdMap Unit,
  rpShadowGraph : List (String, List Decl),
  rpOutputs : DriveOutputs,
  rpDesugared : OrdMap (List Decl),
  rpTc : OrdMap (List TcDiag, List TcDiag),
  rpResErrors : OrdMap (List ResError),
}

-- The chain key under which a caller's analyze serves the bucketing fold's
-- per-module diagnostics: a session's (`RecordSteps`) with a keyed prelude.
foldServeKey : ChainSteps -> Option (Int, Int) -> String -> Option String
foldServeKey NoSteps _ _ = None
foldServeKey (StoreSteps _ _ _) _ _ = None
foldServeKey _ (Some (rk, ck)) chainKey = Some (chainFullKey rk ck chainKey)
foldServeKey _ _ _ = None

-- Resolve a graph the caller has already loaded, bucketing each module's errors
-- by its file, beside the graph as resolve read it.  `frontEnd`'s
-- `DriveUnblocked` arm resolves through it, so the verdicts on a channel that has
-- nothing to do with typing agree with the `NeverDriveRejected` arm's
-- `resolveGraph`.
resolvedBuckets : (List String -> <e> List (String, List String)) ->
  ResolveWalk ->
  String ->
  LibraryTrees ->
  List (String, String, List Decl) ->
  List (String, List Decl) ->
  <e> (List (String, List Diag), ResolvedProgram)
resolvedBuckets exportsFor walk chainKey trees mods modPairs =
  -- A keyed prelude serves each module's verdict from `passCacheRef`; unkeyed,
  -- nothing is served or recorded, and no key is built.  The caches keep this
  -- graph's modules and no others.
  if isSome walk.rwPreludeKey then retainPassEntries (map modIdOf mods)
  servedResolve exportsFor walk chainKey trees mods modPairs

-- `resolvedBuckets` without the retention: the graph's modules resolved through
-- the pass cache, a module served when its entry is current.
servedResolve : (List String -> <e> List (String, List String)) ->
  ResolveWalk ->
  String ->
  LibraryTrees ->
  List (String, String, List Decl) ->
  List (String, List Decl) ->
  <e> (List (String, List Diag), ResolvedProgram)
servedResolve exportsFor walk chainKey trees mods modPairs =
  let (buckets, resolved) =
    resolvePass
      exportsFor
      walk
      (importerSubject walk.rwSibling modPairs)
      trees
      (map ((rk, ck) => chainFullKey rk ck chainKey) walk.rwPreludeKey)
      omEmpty
      omEmpty
      (desugaredTriples mods modPairs)
      (seedAll (map midPath mods) [])
      []
  (buckets, assembleResolved walk resolved)

-- (modId, path, DESUGARED decls), pairing each module with the tree
-- `desugarModule` already memoized for the typecheck half.  `resolvePass` must not
-- run its own raw `desugar prog` over the whole graph and throw the trees away,
-- which desugars twice per analyze; resolve reads no route cell, so sharing
-- the one tree is byte-identical.
desugaredTriples : List (String, String, List Decl) ->
  List (String, List Decl) ->
  List (String, String, List Decl)
desugaredTriples ((mid, path, _) :: ms) ((_, decls) :: ps) =
  (mid, path, decls) :: desugaredTriples ms ps
desugaredTriples _ _ = []

-- The desugared `(modId, decls)` pairs a graph's analyze buckets against, for a
-- caller that must hand the SAME trees to a graph driver.  Shares
-- `desugarModule`'s path-and-source-keyed memo with the check path.
export
desugaredModPairs : List (String, String, List Decl) -> List (String, List Decl)
desugaredModPairs mods = desugarGraph mods

rawPairOf : (String, String, List Decl) -> (String, List Decl)
rawPairOf (mid, _, prog) = (mid, prog)

-- (mid, path, rawDecls) → (mid, desugared decls) for checkModulesDiagsChain.
export
midToDesugaredPair : (String, String, List Decl) -> (String, List Decl)
midToDesugaredPair (mid, path, prog) = (mid, desugarModule mid path prog)

-- The chain-level memo key: the entry and its roots fix how the loader resolves
-- and rewrites every module in the graph.
export
chainKeyOf : String -> List String -> String
chainKeyOf entry roots = joinNl (entry :: roots)

-- One step key per module: id + path + the EXACT source the loader parsed for
-- that path (`loadedSourceOf`); None when the loader has no record, which
-- simply keeps that module (and those after it) out of the memo.
moduleStepKey : (String, String, List Decl) -> Option String
moduleStepKey (mid, path, _) =
  map (src => moduleSourceKey mid path src) (loadedSourceOf path)

-- The module [mid]'s tree, its binders stamped under no module, memoized by the
-- module's PATH, loaded source and imports: the desugared
-- tree is what the typechecker stamps and checks (and what the resolve half reads),
-- and re-deriving it per call was the other per-import cost besides the check
-- itself.  The key carries the path because `prog` is not a function of the source
-- alone: the loader rewrites each `import` target for the package that OWNS the
-- path (`rewriteDecls`), so two byte-identical sources in two packages are two
-- different trees, and a source-only key hands the second module the first one's
-- imports.  It carries the rewritten targets because the entry's directory is searched
-- first: one file read under two entries can import two different modules.  Falls back
-- to a plain desugar when the loader has no source record for the path.
desugarModule : String -> String -> List Decl -> List Decl
desugarModule mid path prog = match loadedSourceOf path
  None => desugarStamped mid "" prog
  Some src =>
    let key = desugarKey path src prog
    match omLookup key !moduleDesugarCacheRef
      Some decls => decls
      None =>
        let decls = desugarStamped mid "" prog
        moduleDesugarCacheRef := omInsert key decls !moduleDesugarCacheRef
        decls

desugarKey : String -> String -> List Decl -> String
desugarKey path src prog = joinNl (path :: importTargets prog ++ [src])

importTargets : List Decl -> List String
importTargets prog =
  filterMap
    (d => match bareDecl d
      DUse _ target _ => Some (useModId target)
      _ => None)
    prog

desugaredPairUnless : List String ->
  (String, String, List Decl) ->
  (String, List Decl)
desugaredPairUnless unmemoed (m@(mid, _, prog))
  | elem mid unmemoed = (mid, desugarStamped mid "" prog)
  | otherwise = midToDesugaredPair m

-- `midToDesugaredPair` over a whole loaded graph, then the memo narrows to the
-- graph's entries: it is bounded by the graph, and no graph size evicts a
-- module another module of the same graph still needs.
desugarGraph : List (String, String, List Decl) -> List (String, List Decl)
desugarGraph = desugarGraphSkipping []

-- `desugarGraph`, the modules named by [unmemoed] desugared afresh and never
-- recorded: the memo is keyed by path and source, and a module handed on as its
-- heads shares both with the module in full.
desugarGraphSkipping : List String ->
  List (String, String, List Decl) ->
  List (String, List Decl)
desugarGraphSkipping unmemoed mods =
  let pairs = map (desugaredPairUnless unmemoed) mods
  let old = !moduleDesugarCacheRef
  moduleDesugarCacheRef := omFromPairs (keptDesugared old mods) omEmpty
  pairs

keptDesugared : OrdMap (List Decl) ->
  List (String, String, List Decl) ->
  List (String, List Decl)
keptDesugared _ [] = []
keptDesugared old ((_, path, prog) :: rest) = match loadedSourceOf path
  None => keptDesugared old rest
  Some src =>
    let key = desugarKey path src prog
    match omLookup key old
      Some decls => (key, decls) :: keptDesugared old rest
      None => keptDesugared old rest

moduleDesugarCacheRef : Ref (OrdMap (List Decl))
moduleDesugarCacheRef = Ref omEmpty

diagCode : Diag -> DiagId
diagCode (Diag _ code _ _ _ _ _) = code

-- The multi-module twin of `SurfaceAnalysis.resolveClean`: a module whose own
-- bucket holds a resolve error gets no typecheck diagnostics.  Whatever
-- typecheck reports about such a module follows from a name resolve could not
-- bind (`T-UNBOUND` beside `R-UNBOUND`, `T-NO-IMPL` beside
-- `R-UNKNOWN-INTERFACE`), and only the resolve diagnostic names the fault.
-- On the analyze path such a module is not typechecked at all
-- (`resolveBlockedMods`); a caller that already typechecked has its report gated.
resolveRejected : List Diag -> Bool
resolveRejected =
  anyList (d => diagIsError d && diagIdKind (diagCode d) == "resolve")

-- The modules a resolve rejection withholds from typecheck: each module whose
-- own bucket is `resolveRejected`, and each module importing a blocked one,
-- transitively, since the schemes it would check against were never built.
-- `mods` is dependency-first, so one forward pass sees every import's verdict
-- before its importer.
resolveBlockedMods : List (String, List Diag) ->
  OrdMap Unit ->
  List (String, String, List Decl) ->
  OrdMap Unit
resolveBlockedMods _ blocked [] = blocked
resolveBlockedMods buckets blocked ((mid, path, prog) :: rest) =
  let rejected = match lookupBucket path buckets
    Some ds => resolveRejected ds
    None => False
  let blocks = rejected || anyList (m => omHasKey m blocked) (useModuleIds prog)
  resolveBlockedMods
    buckets
    (if blocks then omInsert mid () blocked else blocked)
    rest

-- For each (mid, path, rawProg): its raw-tree diagnostics (`rawTreeDiags`, or the
-- served ones), then its harvested (errs, warns) as Diags (preserving each type
-- error's Option Loc) unless resolve rejected it, bucketed by path.  [known] is
-- the exports of the modules before it, [ids] their fold identities.
foldModuleTc : RawPasses ->
  Option String ->
  OrdMap ModuleExports ->
  OrdMap Int ->
  List (String, String, List Decl) ->
  List (String, List Diag) ->
  List (String, List Diag)
foldModuleTc passes graph k0 i0 ms0 b0 = go k0 i0 ms0 b0
  where
    go _ _ [] buckets = buckets
    go known ids ((mid, path, prog) :: rest) buckets =
      -- A test sibling's guard oracle binds its subject's private constructors.
      let sibling = isSome (passes.rpSubjectOf mid)
      let (rawDiags, exp, ident) =
        servedPass
          foldSlot
          (map (k => joinNl [k, boolKey sibling]) graph)
          ids
          (mid, path, prog)
          (_ => servedOrRawDiags passes known (mid, path, prog))
      let (tcErrs, tcWarns) = optionOr ([], []) (omLookup mid passes.rpTc)
      let tcReported = match lookupBucket path buckets
        Some existing => not (resolveRejected existing)
        None => True
      let errDiags = if tcReported then map diagOfTypeError tcErrs else []
      let warnDiags = if tcReported then map diagOfTypeWarning tcWarns else []
      go
        (omInsert exp.modId exp known)
        (withIdentity mid ident ids)
        rest
        (pushDiags path (rawDiags ++ errDiags ++ warnDiags) buckets)

-- A served module's raw-tree diagnostics are the rows its file carries and its
-- exports are resolve's, which no pass reads the body for; any other module's,
-- and a served one resolve gave no exports, are computed by `rawTreeDiags`.
servedOrRawDiags : RawPasses ->
  OrdMap ModuleExports ->
  (String, String, List Decl) ->
  (List Diag, ModuleExports)
servedOrRawDiags passes known (mid, path, prog) = match (
  omLookup mid passes.rpCarried,
  omLookup mid passes.rpExports,
)
  (Some rows, Some exp) => (map diagOfCarried rows, exp)
  _ => rawTreeDiags passes known (mid, path, prog)

-- The codes only `rawTreeDiags` gives a bucket: the typecheck's own rows never
-- carry them.
isRawPassCode : DiagCode -> Bool
isRawPassCode RCannotDerive = True
isRawPassCode WGuardInexhaustive = True
isRawPassCode WNonexhaustiveClauses = True
isRawPassCode WPreludeMethodShadow = True
isRawPassCode WUnreachableClause = True
isRawPassCode _ = False

-- The rows of [diags] that `rawTreeDiags` gave, in the form a file carries.
export
rawPassRows : List Diag -> List TcDiag
rawPassRows = filterMap rawPassRow

rawPassRow : Diag -> Option TcDiag
rawPassRow (Diag sev (Coded code) msg loc help fix _)
  | isRawPassCode code =
    Some
      (TcDiag code (carriedSeverity sev) loc msg help (carriedFix fix) TcAlone)
rawPassRow _ = None

carriedSeverity : Severity -> Int
carriedSeverity SevError = 1
carriedSeverity SevWarning = 2

-- The inverse of `carriedSeverity`: `TcDiag`'s encoding, 1 for an error.
severityOfCarried : Int -> Severity
severityOfCarried 1 = SevError
severityOfCarried _ = SevWarning

carriedFix : Option Fix -> Option (Loc, String)
carriedFix (Some (Fix l r)) = Some (l, r)
carriedFix _ = None

-- The `Diag` a carried row stands for.  Unlike `diagOfTypeError`, which always
-- gives an error, it keeps the row's severity.
diagOfCarried : TcDiag -> Diag
diagOfCarried (TcDiag code severity loc msg help fix behind) =
  Diag
    (severityOfCarried severity)
    (Coded code)
    msg
    loc
    help
    (map fixOfLocRepl fix)
    (placesOf diagOfCarried behind)

-- The errors a report holds of a module whose raw-tree rows are [carried] and
-- whose typecheck gave the error rows [errs], in the report's order
-- (`foldModuleTc`).
export
errorsOfRows : List TcDiag -> List TcDiag -> List Diag
errorsOfRows carried errs =
  filter diagIsError (map diagOfCarried carried) ++ map diagOfTypeError errs

-- One module's derive, guard-exhaustiveness and prelude-shadow diagnostics, and its
-- exports for the modules after it.
rawTreeDiags : RawPasses ->
  OrdMap ModuleExports ->
  (String, String, List Decl) ->
  (List Diag, ModuleExports)
rawTreeDiags passes known (mid, _, prog) =
  let desugared = optionOr [] (omLookup mid passes.rpDesugared)
  -- The clause-exhaustiveness oracle is the module's own decls, the decls
  -- declaring a constructor its imports bind, and the prelude: never every
  -- loaded module, where an unrelated module's same-spelled constructor
  -- answers for a pattern that names another (#1185).
  let surface = omLookup mid passes.rpExports
  let subject = passes.rpSubjectOf mid
  let (imported, exp) = importedCtorDeclsStep
    surface
    passes.rpCoreExports
    passes.rpPool
    subject
    known
    (mid, desugared)
  let guardWarns =
    checkedGuardWarnings
      (optionOr [] (omLookup mid passes.rpResErrors))
      (imported ++ passes.rpPrelude)
      prog
  -- #1375 clause (b) / #1499, per module: this module's own interface methods
  -- against the prelude standalones, named by its own module id.  Reads the
  -- DESUGARED decls, not raw — see the FLAT-half comment in `analyzeSurface`
  -- for why a defaulted `IfaceMethod` double-fires over the raw tree (F2).
  let shadowDiags =
    map
      (preludeShadowWarnToDiag mid)
      (preludeStandaloneShadowsWith passes.rpShadowPool desugared)
  (
    map deriveErrToDiag (checkDerives prog)
      ++ map guardWarnToDiag guardWarns
      ++ shadowDiags,
    exp,
  )

-- ── the per-module pass caches ──────────────────────────────────────────────
-- An analyze under a keyed prelude serves a module's resolve verdict from the
-- analyze that last computed it, and records on a miss, whichever verb drives it
-- (the LSP, the playground, `check --json`, `build --json`, `medaka test`, MCP).
-- The raw-tree diagnostics' entries are served and recorded only by a drive that
-- records steps (`RecordSteps`: the LSP and the playground).  Each entry carries
-- the exports the modules after it read, and is served when nothing it read has
-- changed: the module's own
-- decls (its path and the exact source the loader parsed), its imports' exports
-- and constructor declarations through re-export chains, and what the pass reads of
-- the whole graph (the key's graph part: `resolvePass`, `foldGraphPart`).  A key's
-- imports are the identities of the modules its decls import, and a module's
-- identity is new whenever its pass computes it afresh, so a change anywhere in the
-- import closure reaches the module.  Each pass keeps one entry per module id, the
-- newest, for the modules of the graph last resolved: a keyed resolve drops the
-- entries of every other module.  A fold entry holds strings, string lists and maps
-- of them (`ModuleExports`, `Diag`).  A resolve entry holds the module's
-- `ResolvedModule`, whose decls are the tree its verdict was given for, desugared
-- (`desugarModule`) from the key's path and source, so a served module is driven
-- from the tree resolve read.  Neither is a module interface, so neither is under
-- the admissibility rule of `types/module_interface.mdk`.
data PassKey = PassKey {
  pkGraph : String,
  pkPath : String,
  pkSource : String,
  pkImports : List (Option Int),
} deriving (Eq)

-- [peValue] is what the pass hands the modules after it: the resolved module, or
-- the fold's exports.
data PassEntry a = PassEntry {
  peKey : PassKey,
  peIdentity : Int,
  peDiags : List Diag,
  peValue : a,
}

-- [pcSerial] is the last identity handed out.
data PassCaches = PassCaches {
  pcResolve : OrdMap (PassEntry ResolvedModule),
  pcFold : OrdMap (PassEntry ModuleExports),
  pcSerial : Int,
}

passCacheRef : Ref PassCaches
passCacheRef = Ref (emptyPassCaches ())

emptyPassCaches : Unit -> PassCaches
emptyPassCaches _ =
  PassCaches { pcResolve = omEmpty, pcFold = omEmpty, pcSerial = 0 }

-- One pass's entries in the caches: how to read them, and how to keep one.
data PassSlot a = PassSlot {
  slotEntries : PassCaches -> OrdMap (PassEntry a),
  slotKeep : String -> PassEntry a -> PassCaches -> PassCaches,
}

resolveSlot : PassSlot ResolvedModule
resolveSlot = PassSlot {
  slotEntries = c => c.pcResolve,
  slotKeep = mid entry c => { c | pcResolve = omInsert mid entry c.pcResolve },
}

foldSlot : PassSlot ModuleExports
foldSlot = PassSlot {
  slotEntries = c => c.pcFold,
  slotKeep = mid entry c => { c | pcFold = omInsert mid entry c.pcFold },
}

retainPassEntries : List String -> Unit
retainPassEntries mids =
  let c = passCacheRef.value
  passCacheRef := { c |
    pcResolve = omRestrict mids c.pcResolve,
    pcFold = omRestrict mids c.pcFold,
  }

export
clearProjectPassEntries : Unit -> Unit
clearProjectPassEntries () = retainPassEntries []

keepPassEntry : PassSlot a -> String -> PassEntry a -> Unit
keepPassEntry slot mid entry =
  passCacheRef := slot.slotKeep mid entry passCacheRef.value

-- An identity no earlier call returned.
freshPassIdentity : Unit -> Int
freshPassIdentity _ =
  let c = passCacheRef.value
  let next = c.pcSerial + 1
  passCacheRef := { c | pcSerial = next }
  next

-- [compute] of one module with its identity in [slot]'s pass: served when [graph]
-- is `Some` and the module's entry was recorded under the same graph part, path,
-- source and import identities; otherwise computed, and under `Some` recorded with
-- a fresh identity.
servedPass : PassSlot a ->
  Option String ->
  OrdMap Int ->
  (String, String, List Decl) ->
  (Unit -> <e> (List Diag, a)) ->
  <e> (List Diag, a, Option Int)
servedPass _ None _ _ compute =
  let (diags, value) = compute ()
  (diags, value, None)
servedPass slot (Some g) ids (mid, path, prog) compute =
  match loadedSourceOf path
    None =>
      let (diags, value) = compute ()
      (diags, value, Some (freshPassIdentity ()))
    Some src =>
      let key = PassKey {
        pkGraph = g,
        pkPath = path,
        pkSource = src,
        pkImports = map (i => omLookup i ids) (useModuleIds prog),
      }
      let hit = do
        e <- omLookup mid (slot.slotEntries passCacheRef.value)
        if e.peKey == key then Some e else None
      match hit
        Some e => (e.peDiags, e.peValue, Some e.peIdentity)
        None =>
          let (diags, value) = compute ()
          let ident = freshPassIdentity ()
          keepPassEntry slot mid PassEntry {
            peKey = key,
            peIdentity = ident,
            peDiags = diags,
            peValue = value,
          }
          (diags, value, Some ident)

-- What every module's raw-tree diagnostics read of the whole graph, beside the
-- chain key [chainFull] (the prelude generation, the entry and the roots the
-- loader rewrote each module's imports under): the module count (the import-shadow
-- detector's bound on a re-export chain), the drive's interface-row index, and
-- the path and source of every module that declares an interface, since the
-- import-shadow detector takes an interface's method signature from the first
-- loaded module declaring an interface of that bare name, imported or not.  `None`
-- when a module declaring an interface has no source record: nothing is served.
-- [count] is the number of modules and [pool] their desugared decls by id.
foldGraphPart : String ->
  DriveOutputs ->
  List (String, String, List Decl) ->
  Int ->
  OrdMap (List Decl) ->
  Option String
foldGraphPart chainFull outputs mods count pool =
  let declarers =
    filterList
      ((mid, _, _) =>
        anyList declaresInterface (optionOr [] (omLookup mid pool)))
      mods
  let rows =
    map
      ((_, path, _) =>
        map (src => "\{lenKey path}\{lenKey src}") (loadedSourceOf path))
      declarers
  if allList isSome rows then
    Some
      (joinNl
        ([
            lenKey chainFull,
            lenKey (intToString count),
            lenKey (ifaceIndexText outputs.doIfaceExports),
          ]
          ++ map (optionOr "") rows))
  else
    None

declaresInterface : Decl -> Bool
declaresInterface (DInterface {}) = True
declaresInterface (DAttrib _ d) = declaresInterface d
declaresInterface _ = False

ifaceIndexText : OrdMap (List (String, List String)) -> String
ifaceIndexText idx =
  joinNl (map (mid => ifaceRowsText mid (omLookup mid idx)) (omKeys idx))

ifaceRowsText : String -> Option (List (String, List String)) -> String
ifaceRowsText mid rows =
  stringConcat
    (lenKey mid
      :: map
        (row => "\{lenKey (fst row)}\{lenKey (joinNl (snd row))}")
        (optionOr [] rows))

-- ── project text entry point (diff gate) ────────────────────────────────────
-- Render the per-file buckets as one block per file:
--   "## FILE <path>"  followed by each diag's "severity: message" line.
-- The harness splits on the marker and sorts each file's lines.
-- #1362: this diff-gate probe has no `--allow-internal`/trusted-root concept of
-- its own (it is a raw multi-file diagnostics dump, not a `check` route) — kept
-- unguarded (`allowInternal = True`, `trustedMods = []`) to preserve its prior
-- byte-identical behavior; it is not exercising the internal-extern boundary.
export
analyzeProjectToLines : Ref (List (String, String)) ->
  (String -> Option String) ->
  String ->
  List String ->
  String ->
  String ->
  <IO> String
analyzeProjectToLines cacheRef read entry roots runtimeSrc coreSrc =
  let load =
    { freshLoad read entry roots runtimeSrc coreSrc | plCache = cacheRef }
  analyzeProject noStdlibExports (openQuery load) |> projectLines |> joinNl

projectLines : List (String, List Diag) -> List String
projectLines [] = []
projectLines ((file, ds) :: rest) =
  "## FILE " ++ file :: map ppDiagLoc ds ++ projectLines rest

-- Render a diagnostic for the project gate WITH its start position, so the diff
-- can assert positions (the loc is otherwise consumed only by the LSP JSON).
--   "<severity>@<line>:<col>: <message>"   (0-based LSP line/col, mirror
--   range_of_loc: line = startLine-1, character = startCol)
--   "<severity>: <message>"                when the diag carries no loc (None →
--   whole-document range in the LSP; positionless here).
ppDiagLoc : Diag -> String
ppDiagLoc (d@(Diag sev _ _ None _ _ _)) = "\{ppSeverity sev}: \{messageText d}"
ppDiagLoc (d@(Diag sev _ _ (Some (Loc _ sl sc _ _)) _ _ _)) =
  "\{ppSeverity sev}@\{intToString (sl - 1)}:\{intToString sc}: \{messageText d}"

-- ── check --json JSON shaping ────────────────────────────────────────────────
-- Shared by medaka_cli.mdk (`medaka check --json`) and playground_main.mdk
-- (wasm playground), so the two print the same bytes. Keys are in alphabetical
-- order:
--   file entry:   file, diagnostics
--   diagnostic:   message, range, severity, source
--   range:        end, start
--   position:     character, line

-- Build a 0-based LSP Position JSON: { "character": ch, "line": line }
-- (alphabetical: character < line)
export
cjPosition : Int -> Int -> Json
cjPosition line ch = jObject [("character", JInt ch), ("line", JInt line)]

-- Build an LSP Range JSON: { "end": ..., "start": ... }
-- (alphabetical: end < start)
export
cjRange : Int -> Int -> Int -> Int -> Json
cjRange sl sc el ec =
  jObject [("end", cjPosition el ec), ("start", cjPosition sl sc)]

-- Map an Option Loc to a range JSON (mirror of rangeOfLoc in lsp.mdk).
-- A `None` loc (a genuinely unlocated diagnostic — e.g. R-MODULE-LOAD, or any
-- span-less resolve / build-phase error) renders `null`, NOT a fabricated {0,0}
-- range: {0,0} is a real position on source line 1 that a reader/editor would
-- trust, so consumers must be able to tell "unlocated" from a diagnostic that
-- genuinely sits at 0,0. This mirrors the human path's `<unknown location>`.
-- The key is present with a null value (not omitted) so consumers distinguish
-- "unlocated" from "field missing". See the Diag JSON contract in
-- compiler/DIAGNOSTIC-CODES-DESIGN.md.
export
cjRangeOfLoc : String -> Option Loc -> Json
cjRangeOfLoc src loc = cjRangeOfLocIn (sourceIndexOf src) loc

-- The line index of [src], `None` for the empty source a caller passes when it
-- has none.  A file's diagnostics share one index: building it is a scan of the
-- whole source.
sourceIndexOf : String -> Option SourceIndex
sourceIndexOf "" = None
sourceIndexOf src = Some (indexSource src)

cjRangeOfLocIn : Option SourceIndex -> Option Loc -> Json
cjRangeOfLocIn None (Some (Loc _ sl sc el ec)) = cjRange (sl - 1) sc (el - 1) ec
cjRangeOfLocIn (Some index) (Some (Loc _ sl sc el ec)) =
  let positions = do
    start <- sourcePositionToOffset index sl sc
    end <- sourcePositionToOffset index el ec
    (a, b) <- offsetToUtf16Position index start
    (c, d) <- offsetToUtf16Position index end
    Some (cjRange a b c d)
  optionOr JNull positions
cjRangeOfLocIn _ None = JNull

-- Severity code: Error=1, Warning=2.
cjSevCode : Severity -> Int
cjSevCode SevError = 1
cjSevCode _ = 2

-- Build one diagnostic JSON object with alphabetical field order:
-- { "code": ..., "kind": ..., "message": ..., "range": ..., "severity": ...,
--   "source": "medaka" }.  Stage 1 (DIAGNOSTIC-CODES-DESIGN): every diagnostic
-- (error OR warning) now carries its stable `code` + derived `kind`, a bare
-- `message`, and its REAL loc-derived range.  Warnings are rendered exactly like
-- errors — the old oracle-compat special arm (which baked "path:L:C: Warning:"
-- into the message and emitted a {0,0} dummy range) is gone, so a non-exhaustive
-- match warning now reports a real span.  `path` is unused (kept for the caller's
-- uniform call shape).
-- Stage 2: a single optional JSON field — `[]` when absent so the key is omitted
-- entirely (keeps every non-suggestion diagnostic's JSON byte-identical to Stage 1).
export
optField : String -> Option Json -> List (String, Json)
optField k (Some v) = [(k, v)]
optField _ None = []

-- Render a machine-applicable Fix as { "range": {...}, "replacement": "..." },
-- the range covering exactly the span to overwrite (mirrors the LSP text edit).
export
cjFixJson : Fix -> Json
cjFixJson = cjFixJsonWithSource ""

cjFixJsonWithSource : String -> Fix -> Json
cjFixJsonWithSource src = cjFixJsonIn (sourceIndexOf src)

cjFixJsonIn : Option SourceIndex -> Fix -> Json
cjFixJsonIn index (Fix loc repl) = jObject [
  ("range", cjRangeOfLocIn index (Some loc)),
  ("replacement", JString repl),
]
cjFixJsonIn index (FixEdits applicability edits) =
  fixEditsJson (loc => cjRangeOfLocIn index (Some loc)) applicability edits

-- The `{applicability, edits}` object of a span-edit fix, each edit's range
-- rendered by `rangeOf`: the CLI and the language server differ only there.
export
fixEditsJson : (Loc -> Json) -> String -> List (Loc, String) -> Json
fixEditsJson rangeOf applicability edits = jObject [
  ("applicability", JString applicability),
  (
    "edits",
    JArray
      (arrayFromList
        (map
          ((loc, repl) => jObject [
            ("range", rangeOf loc),
            ("replacement", JString repl),
          ])
          edits)),
  ),
]

export
cjDiagnostic : String -> String -> Diag -> Json
cjDiagnostic _ src diag = cjDiagnosticIn (indexFor src [diag]) diag

-- The index [src] needs for [diags]: only a located range or a fix is
-- rendered through it, so a diagnostic with neither costs no scan.
indexFor : String -> List Diag -> Option SourceIndex
indexFor src diags =
  if any needsSourceIndex diags then sourceIndexOf src else None

needsSourceIndex : Diag -> Bool
needsSourceIndex (Diag _ _ _ loc _ fix _) = isSome loc || isSome fix

-- Every place of the mistake [diag] reports.
cjDiagnosticsIn : Option SourceIndex -> Diag -> List Json
cjDiagnosticsIn index diag = map (cjDiagnosticIn index) (eachPlace diag)

cjDiagnosticIn : Option SourceIndex -> Diag -> Json
cjDiagnosticIn index diag = match shownDiag diag
  d@(Diag sev code msg loc help fix _) =>
    jObject
      ([("code", JString (diagIdText code))]
        ++ optField "fix" (map (cjFixJsonIn index) fix)
        ++ optField "help" (map JString help)
        ++ [
          ("kind", JString (diagKind sev code)),
          ("message", JString msg),
          ("range", cjRangeOfLocIn index loc),
        ]
        ++ optField "repeatOf" (map (cjRangeOfLocIn index << Some) (repeatOf d))
        ++ [
          ("severity", JInt (cjSevCode sev)),
          ("source", JString "medaka"),
        ])

-- Build the per-file entry: { "file": path, "diagnostics": [...] }.
-- `diags` is the List Diag from analyzeProject.  A mistake that shows at several places
-- has an entry for each, so that a reader can mark or edit them all; every entry but the
-- first has a `repeatOf`, the range of the first, and is no further mistake.
export
cjFileEntry : String -> String -> List Diag -> Json
cjFileEntry path src diags =
  let index = indexFor src diags
  jObject [
    ("file", JString path),
    (
      "diagnostics",
      JArray (arrayFromList (flatMap (cjDiagnosticsIn index) diags)),
    ),
  ]

cjTriple : (String, String, List Diag) -> Json
cjTriple (path, src, diags) = cjFileEntry path src diags

-- Serialize the analyzeProject result as the top-level JSON object:
-- { "files": [ { "file": ..., "diagnostics": [...] }, ... ] }
export
cjAllToJson : List (String, String, List Diag) -> String
cjAllToJson triples = cjAllToJsonWith [] triples

-- `cjAllToJson` plus caller-supplied top-level fields, appended AFTER "files"
-- so the schema every existing consumer reads is unchanged and the extras are
-- purely additive.  C4 (docs/ops/CLI-CONFORMANCE.md §4): `medaka run --json`'s
-- machine channel is STDERR (its stdout belongs to the user program), which it
-- shares with two human-readable writers — `MEDAKA_PERF=1`'s `[perf]` lines and
-- the `[B-STDERR]` staleness warning.  Those writers are ROUTED INTO this
-- envelope, never silenced: suppressing the staleness warning under `--json`
-- would make a stale binary invisible to every machine consumer, which is a
-- severity INCREASE ([W-QUIETER]), not a fix.  Same shape as `noticedResult`
-- (compiler/tools/mcp.mdk), which already splices a `staleBinary` field onto an
-- MCP tool result rather than inventing a second channel.
export
cjAllToJsonWith : List (String, Json) ->
  List (String, String, List Diag) ->
  String
cjAllToJsonWith extra triples =
  render
    (jObject
      ([("files", JArray (arrayFromList (map cjTriple triples)))] ++ extra))

-- ── run --json envelope notices ─────────────────────────────────────────────
-- The run command and the evaluator's panic and exit paths share these
-- notices so any of them can flush the JSON envelope. Only `run --json`
-- stages notices.

-- The `[B-STALENESS]` verdict, deferred so it lands INSIDE the envelope instead
-- of ahead of it as prose.  `None` = fresh binary (or not `run --json`).
export
pendingStaleNotice : Ref (Option String)
pendingStaleNotice = Ref None

-- The stale lines `run` prints for the prelude's shipped files (`core.mdke`,
-- `core.mdkd`), deferred the same way: each is the envelope field it lands in
-- and the line, in the order they were staged.
export
pendingPreludeNotices : Ref (List (String, String))
pendingPreludeNotices = Ref []

-- Extra top-level members a verb stages for its own aborted-run envelope
-- (`medaka test --json` stages "seed"); appended after the notices above.
export
pendingEnvelopeExtras : Ref (List (String, Json))
pendingEnvelopeExtras = Ref []

-- The extra top-level envelope fields the deferred notices amount to: the
-- staleness verdicts staged above, plus whatever `MEDAKA_PERF=1` buffered into
-- `support.timer`'s sink (verbatim `[perf]` lines — the identical strings the
-- consumer would have seen on stderr, just inside the document).  Empty when
-- neither fired ⇒ the envelope is byte-identical to today's.
export
runEnvelopeFields : Unit -> <e> List (String, Json)
runEnvelopeFields _ = envelopeFieldsFor (takePerfSink ())

export
peekRunEnvelopeFields : Unit -> <e> List (String, Json)
peekRunEnvelopeFields _ = envelopeFieldsFor (peekPerfSink ())

envelopeFieldsFor : List String -> <e> List (String, Json)
envelopeFieldsFor lines =
  let perfF = match lines
    [] => []
    ls => [("perf", JArray (arrayFromList (map (l => JString l) ls)))]
  staleNoticeFields () ++ perfF ++ !pendingEnvelopeExtras

-- `runEnvelopeFields` without the `perf` member, for an envelope rendered ahead
-- of an abort that may never happen: reading the perf sink drains it, and the
-- lines it holds belong to whichever channel reports the run that follows.
export
abortEnvelopeFields : Unit -> <e> List (String, Json)
abortEnvelopeFields _ = staleNoticeFields () ++ !pendingEnvelopeExtras

staleNoticeFields : Unit -> <e> List (String, Json)
staleNoticeFields _ =
  let staleF = match !pendingStaleNotice
    None => []
    Some msg => [("staleBinary", JString msg)]
  staleF ++ map ((field, msg) => (field, JString msg)) !pendingPreludeNotices

-- Emit the ONE `run --json` envelope on stderr — or nothing at all when there
-- is nothing to say (no diagnostics AND no notices), which keeps a clean run on
-- a fresh binary byte-identical to before this convention landed.
export
flushRunEnvelope : List (String, String, List Diag) -> <Stderr | e> Unit
flushRunEnvelope triples = match (triples, runEnvelopeFields ())
  ([], []) => ()
  (ts, extra) => ePutStrLn (cjAllToJsonWith extra ts)

-- Read each file's source for rendering.  A file with no diagnostics renders
-- nothing, so it costs no read (its source is `""`; the JSON envelope ignores
-- `src`, so a diagnostic folded in later by `cjFoldIntoFile` still serializes).
-- Otherwise the loader's own copy of the source is preferred (the bytes it
-- parsed), and the disk is read when the loader's bounded table has evicted the
-- entry or never noted the path.  On read error, use "" so diagnostics still
-- serialize (the error itself is in the diag list).
export
readDiagSrc : (String, List Diag) -> <IO> (String, String, List Diag)
readDiagSrc (path, []) = (path, "", [])
readDiagSrc (path, diags) = match loadedSourceOf path
  Some src => (path, src, diags)
  None => match readFile path
    Ok src => (path, src, diags)
    Err _ => (path, "", diags)

-- What a project's report shows of its files' warnings, and how many it leaves out.
-- A module the project owns reports every warning.  One it does not own ([foreignOf],
-- by file path: a library's module, which the reader cannot edit) reports only the
-- `compositionWarnCodes`.  [foreignOf] reads the disk, so it is asked only when some
-- warning's place depends on it.
export
projectWarnings : (Unit -> <IO> OrdMap Unit) ->
  List (String, String, List Diag) ->
  <IO> (List (String, String, List Diag), Int)
projectWarnings foreignOf triples =
  let warns =
    map ((path, src, diags) => (path, src, filter diagIsWarn diags)) triples
  if isEmpty (flatMap ownerOnlyWarns warns) then
    (warns, 0)
  else
    let foreign = foreignOf ()
    let (theirs, _) = partition ((path, _, _) => omHasKey path foreign) warns
    (
      map (shownWarns foreign) warns,
      length (flatMap ownerOnlyWarns theirs),
    )

shownWarns : OrdMap Unit ->
  (String, String, List Diag) ->
  (String, String, List Diag)
shownWarns foreign (triple@(path, src, warns))
  | omHasKey path foreign = (path, src, filter isCompositionWarn warns)
  | otherwise = triple

ownerOnlyWarns : (String, String, List Diag) -> List Diag
ownerOnlyWarns (_, _, warns) = filter (d => not (isCompositionWarn d)) warns

export
joinedOrNone : List String -> Option String
joinedOrNone [] = None
joinedOrNone ls = Some (joinNl ls)

-- #2044: split the source ONCE, not once per diagnostic — and, per the strictness
-- trap the strictness note on `locatedProjectDiags` (medaka_cli.mdk) spells out, not at all
-- when there is nothing to render.  `map f xs` with `f = ppDiagCliLines
-- (srcLinesArr src) path` builds that partial application from ALREADY-EVALUATED
-- arguments, so a strict language splits the whole file before `map` ever looks at
-- whether `xs` is empty — which made a clean multi-module project pay a full
-- per-file `Array String` split on EVERY file for output that does not exist.
-- The `[]` arm is what keeps the split off the zero-diagnostic path; keep it.
--
-- `path` here is the LOADER-NORMALISED form (`./main.mdk` for an
-- entry named with no directory part), where the single-file arm passes the
-- CLI's `target` verbatim — the same tool printed `./main.mdk` for a
-- multi-module TYPE error and `main.mdk` for a single-file one.  `displayPath`
-- reconciles the two INSIDE `ppDiagCliLines`, for DISPLAY only, so the triples
-- reaching here keep the loader's spelling and `locatedProjectDiags` can go on
-- identifying the entry triple positionally (it works BECAUSE these paths do
-- not compare equal to `target`).
export
renderTripleErrors : (String, String, List Diag) -> List String
renderTripleErrors (path, src, diags) =
  let errs = filter diagIsError diags
  match errs
    [] => []
    _ => map (ppDiagCliLines (srcLinesArr src) path) errs

export
renderTripleWarnings : (String, String, List Diag) -> List String
renderTripleWarnings (path, src, diags) =
  let ws = filter diagIsWarn diags
  match ws
    [] => []
    _ => map (ppDiagCliLines (srcLinesArr src) path) ws

-- For the run/build multi-module gates, whose SOUNDNESS predicate stays the
-- looser `hadTypeErrors`: once that gate has already fired, render the residual —
-- the graph-end drain's own diagnostics, which the per-module lists do not carry
-- (they close before the drain runs) — falling back to the generic deflection only
-- if the residual carries nothing (never leaves the user with exit 1 and no text).
--
-- #1813: the None arm must NOT send the user to `medaka check`.  It fires EXACTLY
-- when the per-module diagnostics this elaboration produced were empty while the
-- same elaboration armed `hadTypeErrors` — i.e. precisely the #1812 divergence,
-- where `medaka check` on this program exits 0 and reports success.  Text reading
-- "Run `medaka check` for details" names the one command guaranteed to
-- confirm the wrong thing.  #2544 (M4): the residual IS reachable — `elaborateModules`
-- returns every diagnostic the elaboration left standing, each with its own `Loc` —
-- so this renders it located, through the same face `check` uses.
--
-- No second typecheck is consulted: the per-module errors the caller already
-- rendered are that pass's output, and they are empty on every path that
-- reaches here.
export
residualOrGeneric : List (String, String) ->
  String ->
  List (String, TcDiag) ->
  <IO> String
residualOrGeneric pathMap target residual = match renderTcDiags pathMap residual
  [] =>
    "error: type error in "
      ++ target
      ++ " detected during elaboration; no located diagnostic is available for it"
  rendered => joinNl rendered

export
diagIsWarn : Diag -> Bool
diagIsWarn d = not (diagIsError d)

-- The warnings about how a program's modules compose, which the program's author can
-- act on even when the module named is a library's: two instances neither of which
-- outranks the other, and a method that hides a prelude function.
export
compositionWarnCodes : List DiagCode
compositionWarnCodes = [WIncomparableImpls, WPreludeMethodShadow]

isCompositionWarn : Diag -> Bool
isCompositionWarn (Diag SevWarning (Coded c) _ _ _ _ _) =
  elem c compositionWarnCodes
isCompositionWarn _ = False

-- The exit code the emit driver uses when what it wrote to stderr is a LOCATED
-- DIAGNOSTIC rather than a backend failure.  `medaka build`'s parent forwards
-- that stderr verbatim instead of wrapping it in "emitter failed compiling …",
-- so a type error reads exactly as `medaka check` prints it; every other
-- non-zero code keeps the preamble, which is what names the emitter for a real
-- backend crash.  Never reaches a user: the parent reports 1 either way, per
-- docs/ops/CLI-CONFORMANCE.md's two-code rule.
export
emitDiagExitCode : Int
emitDiagExitCode = 3

-- `MEDAKA_EMIT_WARNED=1` tells an emitter that the process that started it has
-- written the warnings of this program's front end: an emission that is run
-- again with every body (`tools.emit_units.againWithBodies`) says them once.
-- Errors are written all the same.
export
emitWarnedEnv : String
emitWarnedEnv = "MEDAKA_EMIT_WARNED"

-- The Wasm emitter's physical-symbol defects (backend/wasm_symbols.mdk) as
-- diagnostics, each at the binding whose emission found it.  The code leads the
-- message because the text renderers print none.  [file] names the program for
-- an origin parsed without a file name.
export
renderSymbolDefects : String -> List SymbolDefect -> List String
renderSymbolDefects file ds =
  map
    (d =>
      let (at, diag) = symbolDefectDiag file d
      ppDiagCliLines noSrcLines at diag)
    ds

-- the file a defect is reported in, and its diagnostic
symbolDefectDiag : String -> SymbolDefect -> (String, Diag)
symbolDefectDiag file d =
  physicalDiag file (defectOrigin d) (defectCode d) (defectMessage d)

-- [code] and [message] at [origin], in [file] when the origin names no file:
-- the file reported in, and the diagnostic
physicalDiag : String -> SymbolOrigin -> DiagCode -> String -> (String, Diag)
physicalDiag file origin code message =
  let (f, line, col) = originPosition origin
  let at = if f == "" then file else f
  let loc =
    if line > 0 && at /= "" then Some (Loc at line col line col) else None
  (at, mkDiag SevError code "[\{code}] \{message}" loc)

export
symbolDefectDiags : String -> List SymbolDefect -> List (String, Diag)
symbolDefectDiags file ds = map (symbolDefectDiag file) ds

export
llvmSymbolDefectDiags : String ->
  List LlvmSymbols.SymbolDefect ->
  List (String, Diag)
llvmSymbolDefectDiags file ds = map (llvmSymbolDefectDiag file) ds

llvmSymbolDefectDiag : String -> LlvmSymbols.SymbolDefect -> (String, Diag)
llvmSymbolDefectDiag file d =
  physicalDiag
    file
    (LlvmSymbols.defectOrigin d)
    (LlvmSymbols.defectCode d)
    (LlvmSymbols.defectMessage d)

-- The emit driver's whole diagnostic face (ARCH §E), over the per-file buckets
-- `frontEnd` folded from ONE elaboration: the located per-file error lines and
-- the warning lines `build` prints, rendered exactly as `check` renders them.
-- `medaka build`'s parent process runs no typecheck of its own, so this is where
-- every post-resolve diagnostic of a build comes from.
--
-- [foreignOf] names the files whose modules are not the program's own
-- (`projectWarnings`).  The main-shape warning rides last, as in `check`.
export
emitGateDiags : (Unit -> <IO> OrdMap Unit) ->
  List (String, String, List Decl) ->
  List (String, List Diag) ->
  <IO> (List String, List String)
emitGateDiags foreignOf modsWithPath buckets =
  let triples = map readDiagSrc buckets
  let (warns, _) = projectWarnings foreignOf triples
  (
    flatMap renderTripleErrors triples,
    flatMap renderTripleWarnings (warns ++ mainShapeTriple modsWithPath),
  )

-- `main`'s shape warning as a renderable triple against the ENTRY module's own
-- file.  `mainShapeWarnings` reads `mainSchemeRef`, so the caller's elaboration
-- must already have run over this graph.
mainShapeTriple : List (String, String, List Decl) ->
  <IO> List (String, String, List Diag)
mainShapeTriple mods = match lastModTriple mods
  None => []
  Some (_, path, decls) => match mainShapeWarnings [] [] [] decls
    [] => []
    ws => [readDiagSrc (path, ws)]

lastModTriple : List (String, String, List Decl) ->
  Option (String, String, List Decl)
lastModTriple [] = None
lastModTriple [m] = Some m
lastModTriple (_ :: rest) = lastModTriple rest

-- Normalize an emitted diagnostic `file` path to project-root-relative (#298).
-- Target + project imports resolve relative to cwd and stay relative, but a
-- stdlib dependency resolves through the absolute stdlibDir root and would
-- otherwise be echoed verbatim — leaking the private worktree layout and making
-- the response internally inconsistent + goldens non-portable.  Stripping the
-- project-root prefix turns `<root>/stdlib/list.mdk` into `stdlib/list.mdk`,
-- matching the already-relative target + project imports (we run from the root,
-- so root == cwd).  A path without the prefix (already relative) passes through.
export
relDiagPath : String -> String -> String
relDiagPath root path =
  let pre = root ++ "/"
  if startsWith pre path then
    stringSlice (stringLength pre) (stringLength path) path
  else
    path

export
relDiagTriple : String ->
  (String, String, List Diag) ->
  (String, String, List Diag)
relDiagTriple root (path, src, diags) = (relDiagPath root path, src, diags)

-- Fold [extra] into the ONE (path, src, diags) triple whose path matches
-- [path] (the entry always has a bucket, even a clean one — `seedAll`), so an
-- extra diagnostic lands INSIDE the entry file's existing `diagnostics`
-- array instead of manufacturing a second, duplicate `{"file": ...}` entry for
-- the same path.  A no-match ([] extra, or a path `analyzeProject` never
-- bucketed) leaves the list untouched.  It folds the main-shape warning below
-- and the target refusal; `build --json`'s build-stage notes (#2243) are
-- folded the same way into the envelope the emitter child wrote
-- (`driver/front_gate.envelopeWithNotes`).
export
cjFoldIntoFile : String ->
  List Diag ->
  List (String, String, List Diag) ->
  List (String, String, List Diag)
cjFoldIntoFile _ [] triples0 = triples0
cjFoldIntoFile path extra triples0 = go triples0
  where
    go [] = []
    go ((p, s, ds) :: rest)
      | p == path = (p, s, ds ++ extra) :: rest
      | otherwise = (p, s, ds) :: go rest

-- ── main shape (0.1.0 audit #3; #1236; #2413) ──────────────────────────────
-- Every verb forces a zero-arg `main`; none applies one.  A zero-arg VALUE
-- `main` of a non-Unit type is printed through its `Display` impl
-- (driver/main_autoprint.mdk), so the only shape left to diagnose is a
-- FUNCTION `main` (`main () = …` / `main x = …`), visible on the raw
-- (pre-desugar) Decl as a non-empty param list with no type info needed:
--   * `check` reports it as a `W-MAIN-SHAPE` warning (`mainShapeWarnings`);
--   * `run` and `build` refuse it, and a program with no `main` at all, with
--     one error before anything is forced (`mainEntryError`).  `check` says
--     nothing about a missing `main`: a library module has none.
-- All of these are ordinary LOCATED Diags, so every caller (human CLI,
-- `check --json`, `run --json`, `medaka mcp`) renders/serializes them through
-- the same pipeline as every other diagnostic.

-- Find a top-level `main` DFunDef among a module's raw decls (skipping @attr
-- wrappers).  Returns its param list + body so callers can inspect arity and
-- locate the body's first ELoc span.
export
findMainFunDef : List Decl -> Option (List Pat, Expr, Loc)
-- This is the canonical copy; the twin is entries/playground_main.mdk's, which
-- keeps its own so the playground entry's module graph stays small enough to
-- compile to wasm (that file's header states the constraint and suppresses the
-- rule file-wide). Removing this one is not the fix — the entry's copy is.
-- lint-disable-next-line rule-duplicate-body
findMainFunDef [] = None
findMainFunDef ((DAttrib _ d) :: rest) = findMainFunDef (d :: rest)
findMainFunDef ((DFunDef _ "main" ps body site _) :: _) = Some (ps, body, site)
findMainFunDef (_ :: rest) = findMainFunDef rest

-- Best-effort location: the first ELoc span walking the outermost expr spine
-- (mirrors frontend/desugar.mdk's private `exprLoc`, duplicated here so this
-- stays self-contained).  #1236: `exprLoc`/the old copy of this function only
-- descended through `EApp`, so a binop/unary/postfix-headed body (`main = 1 +
-- 2`, `main = -x`, `main = r.field`) fell through to `<unknown location>` even
-- though the wrapped leaf operand carries a real span two hops down — descend
-- through the same "binop/app/unary/postfix levels stay unwrapped" shapes the
-- parser documents (`parseAtom`'s comment, compiler/frontend/parser.mdk).
export
mainBodyLoc : Expr -> Option Loc
mainBodyLoc (ELoc l _) = Some l
mainBodyLoc (EApp f _) = mainBodyLoc f
mainBodyLoc (EBinOp _ a _ _) = mainBodyLoc a
mainBodyLoc (EUnOp _ a _) = mainBodyLoc a
mainBodyLoc (EFieldAccess a _ _) = mainBodyLoc a
mainBodyLoc (EIndex a _) = mainBodyLoc a
mainBodyLoc (ESlice a _ _ _) = mainBodyLoc a
mainBodyLoc _ = None

-- Where `main` is reported: at its body, or at its name when the body has no span of
-- its own, as a block or a `match` has none.
mainLoc : Expr -> Loc -> Loc
mainLoc body site = optionOr site (mainBodyLoc body)

export
mainArityMsg : String
mainArityMsg =
  "`main` must be a value, not a function; write `main = ...`, not `main () = ...`"

export
mainMissingMsg : String
mainMissingMsg = "no `main` in this file; add `main = ...`"

-- The function shape (`main () = …` / `main x = …`) needs no type info, so it
-- is safe to call before (or without) any typecheck.
export
mainArityWarning : List Decl -> Option Diag
mainArityWarning decls = match findMainFunDef decls
  Some (_ :: _, body, site) =>
    Some (mkDiag SevWarning WMainShape mainArityMsg (Some (mainLoc body site)))
  _ => None

-- `check`'s main-shape report for the entry module.  The three leading
-- arguments are ignored: the check reads the raw entry decls alone.
export
mainShapeWarnings : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List Decl ->
  List Diag
mainShapeWarnings _ _ _ entryDecls = match mainArityWarning entryDecls
  Some d => [d]
  None => []

-- What `run` and `build` refuse before forcing anything: a function-shaped
-- `main` (forcing it would only build a closure) or no `main` at all.  The
-- codes are the ones the playground's pre-emit guard reports for the same two
-- programs (entries/playground_main.mdk, `mainShapeError`).
export
mainEntryError : List Decl -> Option Diag
mainEntryError decls = match findMainFunDef decls
  Some (_ :: _, body, site) =>
    Some (mkDiag SevError WMainShape mainArityMsg (Some (mainLoc body site)))
  Some ([], _, _) => None
  None => Some (missingMainDiag decls)

-- The program's `main` is the entry file's own top-level binding, so a `main`
-- the entry only imports is refused with a message that says so, located at the
-- import member.  Only the explicit member form (`import m.{main}`,
-- `import m.{f as main}`) is visible in the entry's decls; a wildcard import
-- that happens to bring a `main` gets the generic `mainMissingMsg`.
export
missingMainDiag : List Decl -> Diag
missingMainDiag decls = match importedMainMember decls
  Some (modName, m) =>
    mkDiag
      SevError
      WMainMissing
      (mainImportedMsg modName m)
      (Some (useMemberLoc m))
  None => mkDiag SevError WMainMissing mainMissingMsg None

mainImportedMsg : String -> UseMember -> String
mainImportedMsg modName (UseMember origin _ _ alias) =
  let written = match alias
    Some a => "\{origin} as \{a}"
    None => origin
  "`main` must be defined in the entry file, not imported by `import \{modName}.{\{written}}`; add `main = ...` to this file"

importedMainMember : List Decl -> Option (String, UseMember)
importedMainMember [] = None
importedMainMember ((DAttrib _ d) :: rest) = importedMainMember (d :: rest)
importedMainMember ((DUse _ (UseGroup ns members) _) :: rest) =
  match filterList (m => useMemberLocal m == "main") members
    m :: _ => Some (joinDot ns, m)
    [] => importedMainMember rest
importedMainMember (_ :: rest) = importedMainMember rest

useMemberLoc : UseMember -> Loc
useMemberLoc (UseMember _ _ l _) = l

-- The human face of `mainEntryError` for [file] with source [src].  A missing
-- `main` has no position to point at, so the file itself fills the slot a
-- `file:L:C:` would occupy rather than `<unknown location>`.
export
ppMainEntryError : String -> String -> Diag -> String
ppMainEntryError _ file (d@(Diag sev _ _ None _ _ _)) =
  "\{ppSeverity sev}: \{displayPath file}: \{messageText d}"
ppMainEntryError src file d = ppDiagCliSrc src file d

-- ── check → structured-diagnostics JSON ─────────────────────────────────────
--
-- Shared by `medaka check --json` (runCheckJsonCmd in medaka_cli) and the
-- `medaka mcp` medaka_check tool.  Both return (jsonString, hasError): the
-- {"files":[...]} JSON `medaka check --json` emits, plus whether any diagnostic
-- is a hard error (severity 1).  The caller decides what to do — the CLI prints +
-- `exit 1`; MCP wraps the string in a tool result and sets its isError flag — so the
-- serializer + routing live in ONE place, byte-for-byte.

-- True iff the diagnostic is a hard error (severity 1), not a warning.
export
diagIsError : Diag -> Bool
diagIsError (Diag SevError _ _ _ _ _ _) = True
diagIsError _ = False

cjHasErrD : (String, List Diag) -> Bool
cjHasErrD (_, diags) = anyList diagIsError diags

-- readFile that yields "" on error (any real read failure surfaces as a diag).
-- Shared with medaka_cli's driver code (which imports it) so the two don't
-- diverge — the one canonical "read a target, tolerate a missing file" helper.
-- The stdin entry has no file: its text is the one the loader parsed.
export
readFileSafe : String -> <IO> String
readFileSafe path =
  match if path == stdinEntry then loadedSourceOf path else None
    Some src => src
    None => resultOr "" (readFile path)

-- What a check says of a text in the place of the file at a path: its diagnostics of
-- that file alone, `[]` for a text it cannot load.
export type TextJudge = String -> String -> <IO> List Diag

-- The errors of a file that does not parse, as the {"files":[...]} JSON string.
-- Uses the same serializer as other diagnostics, including typed edits.
cjParseErrJson : TextJudge -> String -> String -> ParseError -> <IO> String
cjParseErrJson judge target src e =
  cjAllToJson [(target, src, errorsBeside (judge target) target src e)]

-- A `check --json` envelope, before it is serialized.  Nearly every shape is
-- the ordinary (file, source, diagnostics) triples `cjAllToJson` renders, and
-- `CjParts` also carries the ENTRY's path key — the value a caller needs to
-- fold diagnostics of its own into the right file's bucket, since the
-- multi-module arm relativizes paths.  The located parse-error envelope is
-- rendered as a complete envelope and always travels with
-- `hasErr = True`, which is why no caller has to fold into it.
public export data CheckJson =
  | CjRendered String
  | CjParts String (List (String, String, List Diag))

export
ppCheckJson : CheckJson -> String
ppCheckJson (CjRendered json) = json
ppCheckJson (CjParts _ triples) = cjAllToJson triples

-- The single-module envelope over a module's whole diagnostic list: the
-- main-shape warning joins it only on a clean program.  `decls` are the
-- entry's located decls, read after the drive that judged `main`.
export
cjSingleParts : String -> String -> List Decl -> List Diag -> (CheckJson, Bool)
cjSingleParts target src decls diags =
  let hasErr = anyList diagIsError diags
  let mainWarns = if hasErr then [] else mainShapeWarnings [] [] [] decls
  (CjParts target [(target, src, diags ++ mainWarns)], hasErr)

-- File check → JSON.  Reads `target`, loads its graph once, then routes exactly
-- like runCheckJsonCmd: load failure → the entry's parse error if it has one, else
-- the loader's diag (bad import → R-MODULE-LOAD with the import span +
-- available-modules hint); otherwise one `frontEnd` run over the loaded program
-- (honouring the owning-root trust signal), enveloped per module count.
-- `stdlibDir` is the <root>/stdlib dir; roots are derived from the target's
-- directory + stdlibDir.
export
checkJsonFile : CheckFiles ->
  Bool ->
  String ->
  String ->
  String ->
  String ->
  <IO> (String, Bool)
checkJsonFile files allowInternal rsrc csrc target stdlibDir =
  let (cj, hasErr, _) =
    checkJsonFileParts files allowInternal rsrc csrc target stdlibDir
  (ppCheckJson cj, hasErr)

-- The parser receives each module's path and exact source. Only a successful
-- load hands the graph and its stdlib ownership to the interface reader.
-- [cfSeed] answers which modules a fresh interface file serves; [cfHeads] hands
-- those on as their declaration heads, or `None` where the door reads their bodies.
-- [cfTrace] observes the drive; a trace sees only the modules the drive checks.
-- [cfRead] is the load's `read` override: a caller that has read the target
-- serves that text for it, and the check renders from it too.
public export data CheckFiles = CheckFiles {
  cfParse : ModuleParser,
  cfRead : String -> <FileRead> Option String,
  cfSeed : List String -> List LoadedDecls -> <IO> ServedLibraries,
  cfHeads : DriveInputs -> ServedLibraries -> List LoadedDecls -> Option (List LoadedDecls),
  cfTrace : Option TraceSink,
}

export
sourceCheckFiles : CheckFiles
sourceCheckFiles = CheckFiles {
  cfParse = _ src => parseLocatedResult src,
  cfRead = _ => None,
  cfSeed = _ _ => noServedLibraries,
  cfHeads = _ _ _ => None,
  cfTrace = None,
}

-- The same check, one step before serialization — see `CheckJson`.  `medaka
-- check --json` runs this rather than `checkJsonFile` so it can fold the
-- target refusal into the SAME `{"files":[…]}` envelope, judged from the drive
-- it hands back. The caller selects its stdlib readers through [files].
export
checkJsonFileParts : CheckFiles ->
  Bool ->
  String ->
  String ->
  String ->
  String ->
  <IO> (CheckJson, Bool, Option CheckDrive)
checkJsonFileParts files allowInternal rsrc csrc target stdlibDir =
  let src = match files.cfRead target
    Some held => held
    None => readFileSafe target
  let roots = targetSearchRoots stdlibDir target
  match loadProgramFilesUsing files.cfParse files.cfRead target roots
    Err le =>
      let judge = judgeFile files allowInternal (rsrc, csrc) stdlibDir
      (cjLoadFailure judge target src stdlibDir le, True, None)
    Ok (modsWithPath, notes) =>
      let front = checkedFront
        files
        allowInternal
        rsrc
        csrc
        target
        stdlibDir
        modsWithPath
        (served headed => DriveUnblockedServed (chainKeyOf
          target
          roots) NoSteps ServedFront {
          sfServed = served,
          sfHeaded = headed,
          sfFull = _ => frontProgramOf modsWithPath [],
        })
      let (cj, hasErr) = match modsWithPath
        [(_, _, decls)] =>
          cjSingleParts target src decls (flatMap snd front.foDiags)
        _ =>
          cjGraphParts
            target
            stdlibDir
            (map dropPathTriple modsWithPath)
            front.foDiags
      (cjWithOverrideNotes notes cj, hasErr, front.foDriven)

-- What the check of [files] says of a text in the place of a file (`TextJudge`).  A
-- text whose names do not all resolve is not driven.  The sources are those of the
-- `runtime` and `core` modules.
export
judgeFile : CheckFiles -> Bool -> (String, String) -> String -> TextJudge
judgeFile files allowInternal (runtimeSrc, coreSrc) stdlibDir target text =
  let read path = if path == target then Some text else files.cfRead path
  match (loadProgramFilesUsing
    files.cfParse
    read
    target
    (targetSearchRoots stdlibDir target))
    Err le => loadJudgement stdlibDir text target le
    Ok (modsWithPath, _) =>
      let front = checkedFront
        files
        allowInternal
        runtimeSrc
        coreSrc
        target
        stdlibDir
        modsWithPath
        (served _ => CheckServedLibraries served noStoredModules)
      option [] (entry => entryBucket entry front.foDiags) (last modsWithPath)

-- What the failed load [le] of [text] as [target] says of that file: nothing when it is
-- the text of a module that does not parse, or the fault is another file's.
export
loadJudgement : String -> String -> String -> LoadError -> <IO> List Diag
loadJudgement _ _ _ (LoadParseFailed _ _ _) = []
loadJudgement stdlibDir text target le =
  let (file, _, d) = loadErrorDiag (Some stdlibDir) text target le
  if file == target then [d] else []

-- The diagnostics [buckets] hold of the module [entry].
export
entryBucket : (String, String, List Decl) ->
  List (String, List Diag) ->
  List Diag
entryBucket (_, path, _) buckets = optionOr [] (lookupAssoc path buckets)

-- The front end of `check --json` over the loaded program [modsWithPath], under the
-- policy [policyOf] makes of the modules served from files and whether they are held
-- as their heads.
checkedFront : CheckFiles ->
  Bool ->
  String ->
  String ->
  String ->
  String ->
  List LoadedDecls ->
  (ServedLibraries -> Bool -> FrontPolicy) ->
  <IO> FrontOutput CheckDrive
checkedFront files allowInternal rsrc csrc target stdlibDir modsWithPath policyOf =
  let roots = targetSearchRoots stdlibDir target
  let mods = map dropPathTriple modsWithPath
  -- #1362: one trust set guards every module count, as on human `check`.
  let (trusted, classes) = projectTrust target roots stdlibDir mods
  -- #2072: the FFI-stamp discriminator (stdlib-root ownership, NO
  -- `allow-internal` opt-out) — see `stdlibOwnedMods` in loader.mdk for
  -- why it is not `trusted` above.
  let (flatStdlib, ownedStdlib) = stdlibOwnership target roots stdlibDir mods
  let served = files.cfSeed ownedStdlib modsWithPath
  let chainKey = chainKeyOf target roots
  let inputs = { driveInputsFor !selectedProfile flatStdlib ownedStdlib |
    diSibling = siblingPairsOf roots modsWithPath,
    diTrace = files.cfTrace,
  }
  let headed = files.cfHeads inputs served modsWithPath
  let loaded = optionOr modsWithPath headed
  let unmemoed = if isSome headed then served.slIds else []
  frontEnd (stdlibExportsReader roots) (checkDriveReport chainKey) FrontInput {
    fiInputs = inputs,
    fiAllowInternal = allowInternal,
    fiTrusted = trusted,
    fiClasses = classes,
    fiRuntimeSrc = rsrc,
    fiCoreSrc = csrc,
    fiPolicy = policyOf served (isSome headed),
    fiProgram = frontProgramOf loaded unmemoed,
  }

-- The program [mods] a verb that only checks drives (`check`, `check --json`): a
-- lone module under no name, else the graph, the modules named by [unmemoed]
-- desugared outside the memo.
export
frontProgramOf : List (String, String, List Decl) -> List String -> FrontProgram
frontProgramOf [m] _ = FrontFile m
frontProgramOf mods unmemoed =
  FrontGraph mods (desugarGraphSkipping unmemoed mods)

-- A text with no file checked as `check` checks a file whose imports resolve
-- over the stdlib alone: the load has no directory (`textEntry`), so a module of
-- the working directory is unknown and no manifest is read.  The answer keeps
-- `textEntry` as its `file`.
export
checkJsonText : String -> String -> String -> String -> <IO> (CheckJson, Bool)
checkJsonText stdlibDir rsrc csrc src =
  let load =
    freshLoad
      (path => if path == textEntry then Some src else None)
      textEntry
      -- Never `[]`: a load with no root would read `./medaka.toml`.
      [stdlibDir]
      rsrc
      csrc
  let (loaded, analysis) =
    keyedLoad (stdlibExportsReader [stdlibDir]) (checkQuery load stdlibDir)
  match loaded.jlResult
    Err le =>
      let judge path text =
        judgeQuery
          (stdlibExportsReader [stdlibDir])
          (checkQuery
            { load |
              plRead = asked => if asked == path then Some text else None,
              plCache = Ref [],
            }
            stdlibDir)
      (cjLoadFailure judge textEntry src stdlibDir le, True)
    Ok (modsWithPath, _) => match modsWithPath
      [(_, _, decls)] =>
        cjSingleParts textEntry src decls (flatMap snd analysis.paDiags)
      _ =>
        cjGraphParts
          textEntry
          stdlibDir
          (map dropPathTriple modsWithPath)
          analysis.paDiags

-- The inputs of a drive under [profile] when the graph's stdlib ownership is
-- known ([flatEntry], [owned]) and its prelude decls were desugared from the
-- sources [rsrc] and [csrc]; [sibling] is the graph's test sibling pairs.
export
preludeDriveInputs : Option TargetProfile ->
  String ->
  String ->
  Bool ->
  List String ->
  List SiblingPair ->
  DriveInputs
preludeDriveInputs profile rsrc csrc flatEntry owned sibling = { driveInputsFor profile flatEntry owned |
  diPreludeKey = Some (preludeGeneration rsrc csrc),
  diSibling = sibling,
}

-- A type error as one text for a verb that prints no caret block: the message,
-- then its help on a `help:` line of its own, as `ppDiagCliLines` puts it.
export
tcDiagText : TcDiag -> String
tcDiagText d =
  let (Diag _ _ _ _ help _ _) = diagOfTypeError d
  "\{messageText (diagOfTypeError d)}\{helpLine help}"

-- The text of every type error in [report], module by module.
export
reportErrorMessages : TcReport -> List String
reportErrorMessages report =
  flatMap ((_, (_, errors, _)) => map tcDiagText errors) report.trDiagnostics

-- `siblingPairsOf` with the entry's sibling relation read off `path` rather than
-- off the entry's own file: a scratch build (`medaka test`'s native runners) names
-- the real target there, and the entry's pair keeps the scratch entry's module id.
-- Location stays the one grant: a `path` that is no test sibling adds no pair.
export
siblingPairsAt : String ->
  List String ->
  List (String, String, List Decl) ->
  <IO> List SiblingPair
siblingPairsAt path roots mods = match last mods
  None => []
  Some (entry, _, _) =>
    flatMap
      ((mid, own, _) =>
        siblingPairFor roots mods mid (if mid == entry then path else own))
      mods

-- The environment variable that hands an emitter child the real target path of a
-- scratch build (see `siblingPairsAt`).
export
siblingTargetEnv : String
siblingTargetEnv = "MEDAKA_SIBLING_TARGET"

-- `siblingPairsOf` with the sibling relation of each module [standIns] names
-- read off the file it stands for: a group build (`tools/probe_group.mdk`)
-- holds one scratch copy per test file, none of them the entry.  [standIns] is
-- keyed by a copy's canonical path.  Location stays the one grant, as in
-- `siblingPairsAt`.
export
siblingPairsStanding : OrdMap String ->
  List String ->
  List (String, String, List Decl) ->
  <IO> List SiblingPair
siblingPairsStanding standIns roots mods =
  flatMap
    ((mid, own, _) => siblingPairFor roots mods mid (standsForOr own standIns))
    mods

standsForOr : String -> OrdMap String -> <IO> String
standsForOr own standIns =
  optionOr own (omLookup (canonicalOrSelf own) standIns)

-- The environment variable that hands an emitter child the file of stand-in
-- rows of a group build (see `siblingPairsStanding`, `standInRows`).
export
siblingStandInsEnv : String
siblingStandInsEnv = "MEDAKA_SIBLING_STANDINS"

-- The text of a stand-in file: one `<copy>\t<real>` line per copy, both paths
-- canonical.  A path holding a tab or a newline has no line.
export
standInText : List (String, String) -> Option String
standInText rows = if anyList ((copy, real) => unlined copy || unlined real) rows then None else Some (joinNl (map ((copy, real) => "\{copy}\t\{real}") rows) ++ "\n")
  where
    unlined path =
      isSome (stringIndexOf "\t" path) || isSome (stringIndexOf "\n" path)

-- The rows of a stand-in file's [text], keyed by copy; an error names the first
-- line that is not a row.
export
standInRows : String -> Result String (OrdMap String)
standInRows text = go (filterList (/= "") (splitNl text)) omEmpty
  where
    go [] acc = Ok acc
    go (line :: rest) acc = match split "\t" line
      [copy, real] => go rest (omInsert copy real acc)
      _ => Err "stand-in rows: not a `<copy>\\t<real>` line: \{line}"

-- An entry the loader could not load: its own parse error if it has one, else
-- the loader's error.  An unparsable entry is reported against the spelling the
-- caller gave, not the path the loader minted, so the entry's own parse is
-- checked first.
export
cjLoadFailure : TextJudge ->
  String ->
  String ->
  String ->
  LoadError ->
  <IO> CheckJson
cjLoadFailure judge target src stdlibDir le = match parseResult src
  Err e => CjRendered (cjParseErrJson judge target src e)
  Ok _ => fst (checkJsonLoadErr judge target src stdlibDir le)

-- What the analysis of [query] says of its entry, `[]` when it does not load.
export
judgeQuery : (List String -> <IO> List (String, List String)) ->
  ProjectQuery ->
  <IO> List Diag
judgeQuery exportsFor query =
  let analysis = analyzeProjectResolved exportsFor query
  match analysis.paDiags
    [] => []
    buckets => option [] identity (lookupAssoc query.pqLoad.plEntry buckets)

-- The multi-module envelope over the per-file diagnostic buckets of a loaded
-- graph, its paths relative to the install root.  #1236: the main-shape warning
-- joins it only on a clean project, read off the entry (the last loaded
-- module), whose located decls give it the `Loc` every other diagnostic on that
-- file carries; the drive that produced `results` must have run.
export
cjGraphParts : String ->
  String ->
  List (String, List Decl) ->
  List (String, List Diag) ->
  <IO> (CheckJson, Bool)
cjGraphParts target stdlibDir mods results =
  let hasErr = anyList cjHasErrD results
  let mainWarns = match (hasErr, lastDecls mods)
    (False, Some edecls) => mainShapeWarnings [] [] [] edecls
    _ => []
  let triples = map readDiagSrc results
  let root = dirOf stdlibDir
  let relTriples = map (relDiagTriple root) triples
  let entryKey = relDiagPath root target
  (CjParts entryKey (cjFoldIntoFile entryKey mainWarns relTriples), hasErr)

-- The entry of a loaded graph is its last module.
lastDecls : List (String, List Decl) -> Option (List Decl)
lastDecls [] = None
lastDecls [(_, ds)] = Some ds
lastDecls (_ :: rest) = lastDecls rest

-- The loader's `Err` rendered as a `check --json` envelope, for an entry whose
-- own parse was already found clean.  #100: a parse/lex error in an IMPORTED
-- module serializes exactly like one in the entry — same `P-*`/`L-*` code, same
-- real range — only attributed to the MODULE's file and rendered against the
-- module's OWN source.
export
checkJsonLoadErr : TextJudge ->
  String ->
  String ->
  String ->
  LoadError ->
  <IO> (CheckJson, Bool)
checkJsonLoadErr judge target _ _ (LoadParseFailed mpath msrc pe) =
  let own = judgeInProject judge target
  (CjRendered (cjParseErrJson own mpath msrc pe), True)
checkJsonLoadErr _ target src stdlibDir le =
  let (file, fsrc, d) = loadErrorDiag (Some stdlibDir) src target le
  (CjParts target [(file, fsrc, [withModulesHelp stdlibDir le d])], True)

-- [d], the diagnostic of the load fault [le], as a `--json` envelope carries it:
-- an unknown module's has the available modules as its `help`.
export
withModulesHelp : String -> LoadError -> Diag -> <IO> Diag
withModulesHelp stdlibDir (LoadUnknownModule mid importer site) (Diag sev (Coded RModuleLoad) msg loc None fix others) =
  let projectRoot = map findProjectRootOrSelf (entryDirectory importer)
  let written =
    option mid ((src, _) => importWritten mid (parseLocated src)) site
  let help = match missingModuleHelp projectRoot (Some stdlibDir) written
    Some help => Some help
    None => match availableModulesText stdlibDir
      "" => None
      txt => Some txt
  Diag sev (Coded RModuleLoad) msg loc help fix others
withModulesHelp _ _ d = d
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailureDiags" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "executedMainInputs" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" true) (mem "noServedLibraries" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" false) (mem "UsePath" true) (mem "UseMember" true) (mem "useMemberLocal" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false) (mem "parseLocated" false) (mem "parseLocatedResult" false) (mem "parseResult" false) (mem "ParseError" false) (mem "parseErrorDiagnostic" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false) (mem "checkDerives" false))))
(DUse false (UseGroup ("frontend" "resolve_repeats") ((mem "foldRepeats" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResError" true) (mem "ResolvedModule" false) (mem "ResolvedProgram" false) (mem "TrustClass" true) (mem "TrustClasses" false) (mem "assembleResolved" false) (mem "moduleClass" false) (mem "moduleTrusted" false) (mem "noClasses" false) (mem "ownClasses" false) (mem "ppResError" false) (mem "resErrorLoc" false) (mem "resErrorCode" false) (mem "resErrorDidYouMean" false) (mem "resErrorAroundName" false) (mem "otherPlaces" false) (mem "repeatsOf" false) (mem "resErrorHelp" false) (mem "resErrorText" false) (mem "resErrorIsPrivateName" false) (mem "resolvedModuleErrors" false) (mem "resolveFile" false) (mem "resolveGraph" false) (mem "resolveGraphWithCheckedLibraries" false) (mem "resolveGraphModule" false) (mem "resolvedCore" false) (mem "resolvedErrorsByFile" false) (mem "resolvedErrors" false) (mem "resolvedErrorsByModule" false) (mem "resolvedExports" false) (mem "resolvedExportTable" false) (mem "resolvedModules" false) (mem "resolvedPreludeKey" false) (mem "resolvedRuntime" false) (mem "restrictResolved" false) (mem "ResolveWalk" true) (mem "keyedWalk" false) (mem "fileDriveName" false) (mem "importedCtorDeclsStep" false) (mem "importerSubject" false) (mem "spellImports" false) (mem "withStdlibExports" false) (mem "hintableUnboundNames" false) (mem "exportedValueNames" false) (mem "exportedTypeNames" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false) (mem "ModuleExports" false) (mem "coreExports" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "partition" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false) (mem "containsAnyWord" false) (mem "containsWord" false) (mem "wordSetOf" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displaySource" false) (mem "displayText" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omFromNames" false) (mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromPairs" false) (mem "omKeys" false) (mem "omSize" false) (mem "omRestrict" false) (mem "restrictedPairs" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "checkGuardExhaustivenessWith" false) (mem "exhaustToLinesWith" false) (mem "topFunDefClauses" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "bindsLocalName" false) (mem "preludeStandaloneShadows" false) (mem "preludeStandaloneSet" false) (mem "preludeStandaloneShadowsWith" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "scopeOfFile" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "PubScheme" true) (mem "pubSchemes" false) (mem "TcReport" true) (mem "PartialAnalysis" true) (mem "partialAnalysis" false) (mem "noEntryTables" false) (mem "publishedEntrySchemes" false) (mem "pubSchemeIn" false) (mem "schemeLines" false) (mem "moduleSchemes" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true) (mem "chainFullKey" false) (mem "checkModulesChainReportFor" false) (mem "checkModulesEntryFullReportK" false) (mem "checkModulesPartialK" false) (mem "driveInputsFor" false) (mem "dropModSchemes" false) (mem "entrySplit" false) (mem "ModDiags" false) (mem "tcMsg" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" true) (mem "StepKeys" true) (mem "TraceSink" false) (mem "emptyDriveOutputs" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "chain_key") ((mem "interfaceRows" false) (mem "moduleRows" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "retainModuleInterfaces" false) (mem "moduleSourceKey" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "sourceNotUtf8Message" false) (mem "GraphJudged" false) (mem "JudgedLoad" true) (mem "LoadError" true) (mem "LoadedDecls" false) (mem "ModuleParser" false) (mem "OverrideNote" true) (mem "loadErrorSite" false) (mem "moduleNameOf" false) (mem "readsStdlib" false) (mem "loadErrorMessage" false) (mem "loadProgramFilesLocatedCachedNotesE" false) (mem "loadProgramFilesLocatedCachedSourcesJudgedE" false) (mem "loadedSourceOf" false) (mem "stdinEntry" false) (mem "textEntry" false) (mem "parseCachedLocated" false) (mem "loadProgramFilesUsing" false) (mem "dropPathTriple" false) (mem "projectTrust" false) (mem "stdlibOwnership" false) (mem "targetSearchRoots" false) (mem "nestedImportNote" false) (mem "availableModulesText" false) (mem "availableModulesHint" false) (mem "entryDirectory" false) (mem "importWritten" false) (mem "missingModuleHelp" false) (mem "availableModuleIds" false) (mem "moduleFileOf" false) (mem "modIdToPath" false) (mem "findProjectRootOrSelf" false) (mem "siblingPairFor" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "canonicalOrSelf" false))))
(DUse true (UseGroup ("driver" "loader") ((mem "siblingPairsOf" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "valueMainCandidate" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitNl" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "startsWith" false) (mem "anyList" false) (mem "allList" false) (mem "filterList" false) (mem "contains" false) (mem "joinDot" false) (mem "lenKey" false) (mem "reverseL" false))))
(DUse false (UseGroup ("support" "timer") ((mem "takePerfSink" false) (mem "peekPerfSink" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "defectCode" false) (mem "defectMessage" false) (mem "defectOrigin" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" false) (mem "originPosition" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "render" false))))
(DUse true (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Fix" true) (mem "Diag" true) (mem "Places" true) (mem "DiagId" true) (mem "mkDiag" false) (mem "diagIdText" false) (mem "diagIdKind" false) (mem "diagIdIsSyntax" false) (mem "eachPlace" false) (mem "messageText" false) (mem "repeatOf" false) (mem "shownDiag" false))))
(DTypeSig false "didYouMeanFix" (TyFun (TyCon "ResError") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "didYouMeanFix" ((PVar "e") (PVar "bad") (PVar "sug") (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EIf (EBinOp "||" (EApp (EVar "resErrorAroundName") (EVar "e")) (EBinOp "&&" (EApp (EVar "resErrorIsPrivateName") (EVar "e")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "sl")) (EBinOp "==" (EVar "ec") (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "bad")))))))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "Fix") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "sl")) (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "bad"))))) (EVar "sug")))))
(DTypeSig true "resErrorHelpFix" (TyFun (TyCon "ResError") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix")))))
(DFunDef false "resErrorHelpFix" ((PVar "e")) (EMatch (EApp (EVar "resErrorDidYouMean") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "bad") (PVar "sug"))) () (EBlock (DoLet false false (PVar "fix") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "resErrorLoc") (EVar "e"))) (ELam ((PVar "l")) (EApp (EApp (EApp (EApp (EVar "didYouMeanFix") (EVar "e")) (EVar "bad")) (EVar "sug")) (EVar "l"))))) (DoExpr (ETuple (EApp (EVar "resErrorHelp") (EVar "e")) (EVar "fix"))))) (arm (PCon "None") () (ETuple (EApp (EVar "resErrorHelp") (EVar "e")) (EVar "None")))))
(DTypeSig true "resDiagText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resDiagText" ((PVar "e")) (EApp (EVar "resErrorText") (EApp (EApp (EVar "spellImports") (EVar "moduleNameOf")) (EVar "e"))))
(DTypeSig true "diagOfResError" (TyFun (TyCon "ResError") (TyCon "Diag")))
(DFunDef false "diagOfResError" ((PVar "err")) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "spellImports") (EVar "moduleNameOf")) (EVar "err"))) (DoLet false false (PTuple (PVar "help") (PVar "fix")) (EApp (EVar "resErrorHelpFix") (EVar "e"))) (DoLet false false (PTuple (PVar "reported") (PVar "places")) (EMatch (EVar "e") (arm (PCon "Repeated" (PVar "first") (PVar "others")) () (ETuple (EVar "first") (EApp (EApp (EVar "AlsoAt") (EApp (EVar "otherPlaces") (EVar "e"))) (EApp (EApp (EVar "map") (EVar "diagOfRepeat")) (EApp (EVar "repeatsOf") (EVar "e")))))) (arm PWild () (ETuple (EVar "e") (EVar "Alone"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EApp (EVar "resErrorCode") (EVar "e")))) (EApp (EVar "ppResError") (EVar "reported"))) (EApp (EVar "resErrorLoc") (EVar "e"))) (EVar "help")) (EVar "fix")) (EVar "places")))))
(DTypeSig false "diagOfRepeat" (TyFun (TyTuple (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "Diag")))
(DFunDef false "diagOfRepeat" ((PTuple (PVar "e") (PVar "help"))) (EBlock (DoLet false false (PTuple PWild (PVar "fix")) (EApp (EVar "resErrorHelpFix") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EApp (EVar "resErrorCode") (EVar "e")))) (EApp (EVar "ppResError") (EVar "e"))) (EApp (EVar "resErrorLoc") (EVar "e"))) (EVar "help")) (EVar "fix")) (EVar "Alone")))))
(DTypeSig true "hintResErrors" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "hintResErrors" ((PVar "exportsFor") (PVar "errs")) (EApp (EVar "foldRepeats") (EMatch (EApp (EVar "hintableUnboundNames") (EVar "errs")) (arm (PList) () (EVar "errs")) (arm (PVar "names") () (EApp (EApp (EVar "withStdlibExports") (EApp (EVar "exportsFor") (EVar "names"))) (EVar "errs"))))))
(DTypeSig true "noStdlibExports" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "noStdlibExports" (PWild) (EListLit))
(DTypeSig true "stdlibExportsReader" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibExportsReader" ((PVar "roots") (PVar "names")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "stdlibDir")) () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "sourcesMentioning") (EVar "stdlibDir")) (EApp (EVar "availableModuleIds") (EVar "stdlibDir"))) (EVar "names")) (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "src"))) (EApp (EApp (EApp (EVar "exportsNamed") (EVar "names")) (EVar "mid")) (EApp (EApp (EVar "keptExports") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "")))) (EVar "src")))))) (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EVar "readsStdlib") (EVar "roots")) (EVar "mid"))))))))
(DTypeSig false "stdlibExportsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "stdlibExportsRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "keptExports" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "keptExports" ((PVar "key") (PVar "src")) (EBlock (DoLet false true (PVar "parse") (ELam (PWild) (EBlock (DoLet false false (PVar "exported") (EApp (EVar "moduleExports") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "stdlibExportsRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "src") (EVar "exported"))) (EUnOp "!" (EVar "stdlibExportsRef"))))) (DoExpr (EVar "exported"))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EVar "stdlibExportsRef"))) (arm (PCon "Some" (PTuple (PVar "parsed") (PVar "exported"))) () (EIf (EBinOp "==" (EVar "parsed") (EVar "src")) (EVar "exported") (EApp (EVar "parse") (ELit LUnit)))) (arm (PCon "None") () (EApp (EVar "parse") (ELit LUnit)))))))
(DTypeSig true "sourcesMentioning" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "sourcesMentioning" (PWild PWild (PList)) (EListLit))
(DFunDef false "sourcesMentioning" ((PVar "root") (PVar "ids") (PVar "names")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "sourceMentioning") (EVar "root")) (EVar "names")) (EApp (EVar "spellsOneOf") (EVar "names")))) (EVar "ids")))
(DTypeSig false "spellsOneOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "spellsOneOf" ((PVar "names")) (EIf (EBinOp "<" (EApp (EVar "listLen") (EVar "names")) (ELit (LInt 16))) (ELam ((PVar "src")) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "spellsName") (EVar "n")) (EVar "src")))) (EVar "names"))) (EBlock (DoLet false false (PTuple (PVar "words") (PVar "others")) (EApp (EApp (EVar "partition") (EVar "isWord")) (EVar "names"))) (DoLet false false (PVar "sought") (EApp (EVar "wordSetOf") (EVar "words"))) (DoExpr (ELam ((PVar "src")) (EBinOp "||" (EApp (EApp (EVar "containsAnyWord") (EVar "sought")) (EVar "src")) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "spellsName") (EVar "n")) (EVar "src")))) (EVar "others"))))))))
(DTypeSig false "sourceMentioning" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "sourceMentioning" ((PVar "root") (PVar "names") (PVar "spelled") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EListLit (EVar "root"))) (EVar "mid")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "file")) () (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Ok" (PVar "src")) () (EIf (EBinOp "||" (EApp (EApp (EVar "namesModule") (EVar "names")) (EVar "mid")) (EApp (EVar "spelled") (EVar "src"))) (EListLit (ETuple (EVar "mid") (EVar "src"))) (EListLit))) (arm (PCon "Err" PWild) () (EListLit))))))
(DTypeSig false "namesModule" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "namesModule" ((PVar "names") (PVar "mid")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "mid")) (EVar "names")) (EApp (EApp (EVar "contains") (EApp (EVar "moduleQualifier") (EVar "mid"))) (EVar "names"))))
(DTypeSig false "spellsName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "spellsName" ((PVar "n") (PVar "src")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "n")) (EVar "src"))) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isWord") (EVar "n"))) (EApp (EApp (EVar "containsWord") (EVar "n")) (EVar "src")))))
(DTypeSig false "isWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWord" ((PVar "n")) (EApp (EApp (EVar "all") (EVar "isIdentChar")) (EApp (EVar "stringToChars") (EVar "n"))))
(DTypeSig true "exportsAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "exportsAmong" ((PVar "names") (PVar "srcs")) (EApp (EApp (EVar "flatMap") (EApp (EVar "moduleExportsAmong") (EVar "names"))) (EVar "srcs")))
(DTypeSig false "moduleExportsAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "moduleExportsAmong" ((PVar "names") (PTuple (PVar "mid") (PVar "src"))) (EApp (EApp (EApp (EVar "exportsNamed") (EVar "names")) (EVar "mid")) (EApp (EVar "moduleExports") (EVar "src"))))
(DTypeSig false "moduleExports" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "moduleExports" ((PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "exportedValueNames") (EVar "decls")) (EApp (EVar "exportedTypeNames") (EVar "decls")))))))
(DTypeSig false "exportsNamed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "exportsNamed" (PWild PWild (PCon "None")) (EListLit))
(DFunDef false "exportsNamed" ((PVar "names") (PVar "mid") (PCon "Some" (PVar "exported"))) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "names")))) (EVar "exported")) (arm (PList) () (EIf (EApp (EApp (EVar "namesModule") (EVar "names")) (EVar "mid")) (EListLit (ETuple (EVar "mid") (EListLit))) (EListLit))) (arm (PVar "found") () (EListLit (ETuple (EVar "mid") (EVar "found"))))))
(DTypeSig true "diagOfTypeError" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfTypeError" ((PCon "TcDiag" (PVar "code") PWild (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EApp (EApp (EVar "map") (EVar "fixOfLocRepl")) (EVar "fix"))) (EApp (EApp (EVar "placesOf") (EVar "diagOfTypeError")) (EVar "behind"))))
(DTypeSig false "placesOf" (TyFun (TyFun (TyCon "TcDiag") (TyCon "Diag")) (TyFun (TyCon "Behind") (TyCon "Places"))))
(DFunDef false "placesOf" ((PVar "toDiag") (PCon "TcAlsoAt" (PVar "clause") (PVar "others"))) (EApp (EApp (EVar "AlsoAt") (EVar "clause")) (EApp (EApp (EVar "map") (EVar "toDiag")) (EVar "others"))))
(DFunDef false "placesOf" (PWild (PCon "TcClash" PWild)) (EVar "Alone"))
(DFunDef false "placesOf" (PWild (PCon "TcAlone")) (EVar "Alone"))
(DTypeSig false "fixOfLocRepl" (TyFun (TyTuple (TyCon "Loc") (TyCon "String")) (TyCon "Fix")))
(DFunDef false "fixOfLocRepl" ((PTuple (PVar "l") (PVar "r"))) (EApp (EApp (EVar "Fix") (EVar "l")) (EVar "r")))
(DTypeSig false "diagOfTypeWarning" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfTypeWarning" ((PCon "TcDiag" (PVar "code") PWild (PVar "loc") (PVar "w") (PVar "help") PWild PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevWarning")) (EApp (EVar "Coded") (EVar "code"))) (EApp (EVar "stripWarnPrefix") (EVar "w"))) (EVar "loc")) (EVar "help")) (EVar "None")) (EVar "Alone")))
(DTypeSig true "diagKind" (TyFun (TyCon "Severity") (TyFun (TyCon "DiagId") (TyCon "String"))))
(DFunDef false "diagKind" ((PCon "SevError") (PVar "code")) (EApp (EVar "diagIdKind") (EVar "code")))
(DFunDef false "diagKind" ((PCon "SevWarning") (PVar "code")) (EIf (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "code")) (ELit (LString "lint"))) (ELit (LString "lint")) (EIf (EVar "otherwise") (ELit (LString "warning")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ppSeverity" (TyFun (TyCon "Severity") (TyCon "String")))
(DFunDef false "ppSeverity" ((PCon "SevError")) (ELit (LString "error")))
(DFunDef false "ppSeverity" ((PCon "SevWarning")) (ELit (LString "warning")))
(DTypeSig true "ppDiag" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "ppDiag" ((PAs "d" (PCon "Diag" (PVar "sev") PWild PWild PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayText") (EApp (EVar "messageText") (EVar "d"))))) (ELit (LString ""))))
(DTypeSig true "ppDiagCli" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagCli" ((PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppDiagCliSrc") (ELit (LString ""))) (EVar "file")) (EVar "diag")))
(DTypeSig true "ppDiagCliSrc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppDiagCliSrc" ((PVar "src") (PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file")) (EVar "diag")))
(DTypeSig true "ppDiagCliLines" (TyFun (TyCon "SrcLines") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppDiagCliLines" ((PVar "srcLines") (PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppShownDiag") (EVar "srcLines")) (EVar "file")) (EApp (EVar "shownDiag") (EVar "diag"))))
(DTypeSig false "ppShownDiag" (TyFun (TyCon "SrcLines") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppShownDiag" ((PVar "srcLines") (PVar "file") (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild PWild)) (PVar "help") PWild PWild))) (EBlock (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "nthLineChars") (EVar "srcLines")) (EVar "sl")) (arm (PCon "None") () (EBinOp "++" (EVar "header") (EApp (EVar "helpLine") (EVar "help")))) (arm (PCon "Some" (PVar "line")) () (EBlock (DoLet false false (PTuple (PVar "shown") (PVar "caret")) (EApp (EApp (EVar "echoWindow") (EVar "line")) (EVar "sc"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "header"))) (ELit (LString "\n  |\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "\n  | "))) (EApp (EVar "$core.display") (EApp (EVar "spaces") (EVar "caret")))) (ELit (LString "^"))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))))))
(DFunDef false "ppShownDiag" (PWild PWild (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "None") (PVar "help") PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": <unknown location>: "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))
(DTypeSig false "echoWindow" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "echoWindow" ((PVar "line") (PVar "col")) (ELetGroup ((lgb "len" (clause () (EApp (EVar "arrayLength") (EVar "line")))) (lgb "part" (clause ((PVar "from") (PVar "to")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "from")) (EVar "to")) (EVar "line")))))) (EIf (EBinOp "<=" (EVar "len") (EVar "echoLimit")) (ETuple (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (ELit (LInt 0))) (EVar "len"))) (EApp (EVar "stringLength") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (ELit (LInt 0))) (EVar "col"))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "from") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EApp (EApp (EVar "min") (EBinOp "-" (EVar "col") (EBinOp "/" (EVar "echoWidth") (ELit (LInt 2))))) (EBinOp "-" (EVar "len") (EVar "echoWidth"))))) (DoLet false false (PVar "to") (EBinOp "+" (EVar "from") (EVar "echoWidth"))) (DoLet false false (PVar "before") (EIf (EBinOp ">" (EVar "from") (ELit (LInt 0))) (ELit (LString "...")) (ELit (LString "")))) (DoLet false false (PVar "after") (EIf (EBinOp "<" (EVar "to") (EVar "len")) (ELit (LString "...")) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (EVar "from")) (EVar "to"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "after"))) (ELit (LString ""))) (EBinOp "+" (EApp (EVar "stringLength") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (EVar "from")) (EApp (EApp (EVar "max") (EVar "from")) (EVar "col"))))) (EApp (EVar "stringLength") (EVar "before")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "echoLimit" (TyCon "Int"))
(DFunDef false "echoLimit" () (ELit (LInt 200)))
(DTypeSig false "echoWidth" (TyCon "Int"))
(DFunDef false "echoWidth" () (ELit (LInt 160)))
(DTypeSig true "ppDiagCliOfFile" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagCliOfFile" ((PVar "file") (PVar "diag")) (EMatch (EApp (EVar "shownDiag") (EVar "diag")) (arm (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild PWild (PVar "help") PWild PWild)) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))
(DTypeSig false "helpLine" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "helpLine" ((PCon "None")) (ELit (LString "")))
(DFunDef false "helpLine" ((PCon "Some" (PVar "h"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\n  help: ")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString ""))))
(DTypeSig true "renderTcDiags" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "renderTcDiags" ((PVar "pathMap") (PVar "ds")) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "ds")) (EListLit)))
(DTypeSig false "renderTcDiagsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "renderTcDiagsGo" (PWild (PList) PWild) (EListLit))
(DFunDef false "renderTcDiagsGo" ((PVar "pathMap") (PCons (PTuple (PVar "mid") (PVar "d")) (PVar "rest")) (PVar "cache")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "pathMap")) (arm (PCon "Some" (PVar "file")) () (EBlock (DoLet false false (PTuple (PVar "lines") (PVar "cache2")) (EApp (EApp (EVar "srcLinesCached") (EVar "file")) (EVar "cache"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "lines")) (EVar "file")) (EApp (EVar "diagOfTypeError") (EVar "d"))) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "rest")) (EVar "cache2")))))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "noSrcLines")) (EBinOp "++" (EBinOp "++" (ELit (LString "(module ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ")")))) (EApp (EVar "diagOfTypeError") (EVar "d"))) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "rest")) (EVar "cache"))))))
(DTypeSig false "srcLinesCached" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))) (TyEffect ("IO") None (TyTuple (TyCon "SrcLines") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))))))))
(DFunDef false "srcLinesCached" ((PVar "file") (PVar "cache")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "file")) (EVar "cache")) (arm (PCon "Some" (PVar "ls")) () (ETuple (EVar "ls") (EVar "cache"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ls") (EApp (EVar "srcLinesArr") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (ETuple (EVar "ls") (EBinOp "::" (ETuple (EVar "file") (EVar "ls")) (EVar "cache"))))))))
(DTypeSig true "hintResErrorPairs" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "hintResErrorPairs" ((PVar "exportsFor") (PVar "pairs")) (EMatch (EApp (EVar "hintableUnboundNames") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "pairs"))) (arm (PList) () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EVar "foldRepeats") (EVar "errs"))))) (EVar "pairs"))) (arm (PVar "names") () (EBlock (DoLet false false (PVar "exports") (EApp (EVar "exportsFor") (EVar "names"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EVar "foldRepeats") (EApp (EApp (EVar "withStdlibExports") (EVar "exports")) (EVar "errs")))))) (EVar "pairs")))))))
(DTypeSig true "ppResolveErrorsByFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "ppResolveErrorsByFile" ((PVar "pairs")) (EApp (EVar "ppDiagBuckets") (EApp (EApp (EVar "map") (EVar "resolveBucket")) (EVar "pairs"))))
(DTypeSig true "ppDiagBuckets" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "ppDiagBuckets" ((PVar "buckets")) (EApp (EVar "joinNl") (EApp (EVar "ppDiagBucketLines") (EVar "buckets"))))
(DTypeSig false "ppDiagBucketLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ppDiagBucketLines" ((PList)) (EListLit))
(DFunDef false "ppDiagBucketLines" ((PCons (PTuple PWild (PList)) (PVar "rest"))) (EApp (EVar "ppDiagBucketLines") (EVar "rest")))
(DFunDef false "ppDiagBucketLines" ((PCons (PTuple (PVar "file") (PVar "diags")) (PVar "rest"))) (EBlock (DoLet false false (PVar "srcLines") (EApp (EVar "srcLinesArr") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EVar "srcLines")) (EVar "file"))) (EVar "diags")) (EApp (EVar "ppDiagBucketLines") (EVar "rest"))))))
(DTypeSig true "displayPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "displayPath" ((PVar "path")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "path")) (EApp (EVar "displayText") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path"))) (EIf (EVar "otherwise") (EApp (EVar "displayText") (EVar "path")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "spaces" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "spaces" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EIf (EVar "otherwise") (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LChar " ")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Abstract "SrcLines" () ((variant "SrcLines" (ConPos (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char"))))))) ())
(DTypeSig true "srcLinesArr" (TyFun (TyCon "String") (TyCon "SrcLines")))
(DFunDef false "srcLinesArr" ((PVar "src")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EVar "SrcLines") (EVar "src")) (EApp (EVar "arrayFromList") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EApp (EVar "lineStartsFrom") (EVar "bytes")) (EApp (EVar "byteBlockLength") (EVar "bytes"))) (ELit (LInt 0)))))) (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EApp (EVar "arrayFromList") (EListLit))))))))
(DTypeSig false "noSrcLines" (TyCon "SrcLines"))
(DFunDef false "noSrcLines" () (EApp (EApp (EApp (EVar "SrcLines") (ELit (LString ""))) (EApp (EVar "arrayFromList") (EListLit))) (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EApp (EVar "arrayFromList") (EListLit))))))
(DTypeSig false "lineStartsFrom" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "lineStartsFrom" ((PVar "bytes") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EBinOp "==" (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bytes")) (ELit (LInt 10))) (EBinOp "::" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "nthLineChars" (TyFun (TyCon "SrcLines") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Char"))))))
(DFunDef false "nthLineChars" ((PCon "SrcLines" (PVar "src") (PVar "starts") (PVar "kept")) (PVar "n")) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 1))) (EBinOp ">" (EVar "n") (EApp (EVar "arrayLength") (EVar "starts")))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "fst") (EUnOp "!" (EVar "kept"))) (EVar "n")) (EApp (EVar "Some") (EApp (EVar "snd") (EUnOp "!" (EVar "kept")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "end") (EIf (EBinOp "<" (EVar "n") (EApp (EVar "arrayLength") (EVar "starts"))) (EBinOp "-" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "n")) (EVar "starts")) (ELit (LInt 1))) (EApp (EVar "stringByteLength") (EVar "src")))) (DoLet false false (PVar "line") (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "starts"))) (EVar "end")) (EVar "src")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (ETuple (EVar "n") (EVar "line")))) (DoExpr (EApp (EVar "Some") (EVar "line")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "analyze" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "analyze" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "progSrc")) (EApp (EApp (EApp (EApp (EApp (EVar "analyzeFrom") (EVar "noStdlibExports")) (ELit (LString ""))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EVar "parse") (EVar "progSrc"))))
(DData Private "SurfaceAnalysis" () ((variant "SurfaceAnalysis" (ConNamed (field "surfaceDiags" (TyApp (TyCon "List") (TyCon "Diag"))) (field "resolveClean" (TyCon "Bool")) (field "surfaceResolved" (TyCon "ResolvedProgram"))))) ())
(DTypeSig true "analyzeFrom" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "analyzeFrom" ((PVar "exportsFor") (PVar "modName") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "raw")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileFront") (EVar "exportsFor")) (EVar "modName")) (EVar "False")) (EVar "True")) (EVar "TrustNoProject")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "raw")) "foDiags")))
(DTypeSig true "fileFront" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "TrustClass") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "FrontOutput") (TyCon "CheckDrive"))))))))))))
(DFunDef false "fileFront" ((PVar "exportsFor") (PVar "modName") (PVar "ofStdlib") (PVar "allowInternal") (PVar "cls") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "raw")) (EApp (EApp (EApp (EVar "frontEnd") (EVar "exportsFor")) (EApp (EVar "checkDriveReport") (ELit (LString "")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "ofStdlib")) (EListLit))) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EListLit)) (fa "fiClasses" (EApp (EVar "ownClasses") (EVar "cls"))) (fa "fiRuntimeSrc" (EVar "runtimeSrc")) (fa "fiCoreSrc" (EVar "coreSrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EVar "FrontFile") (ETuple (EVar "modName") (ELit (LString "")) (EVar "raw"))))))))
(DData Public "CheckDrive" () ((variant "CheckDrive" (ConNamed (field "cdEntrySchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "cdCoreSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "cdOutputs" (TyCon "DriveOutputs")) (field "cdMods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "cdPaths" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "cdModuleSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))) (field "cdStdlibOwned" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "CheckDump" () ((variant "CheckDump" (ConNamed (field "cdLines" (TyApp (TyCon "List") (TyCon "String"))) (field "cdDrive" (TyCon "CheckDrive"))))) ())
(DTypeSig false "graphCheckDrive" (TyFun (TyCon "TcReport") (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "CheckDrive"))))))
(DFunDef false "graphCheckDrive" ((PVar "r") (PVar "outputs") (PVar "modPairs") (PVar "paths")) (ERecordCreate "CheckDrive" ((fa "cdEntrySchemes" (EApp (EVar "pubSchemes") (EApp (EVar "publishedEntrySchemes") (EApp (EApp (EVar "map") (EVar "modOwnSchemes")) (EFieldAccess (EVar "r") "trDiagnostics"))))) (fa "cdCoreSchemes" (EApp (EVar "pubSchemes") (EFieldAccess (EFieldAccess (EVar "r") "trPartial") "paCore"))) (fa "cdOutputs" (EVar "outputs")) (fa "cdMods" (EVar "modPairs")) (fa "cdPaths" (EVar "paths")) (fa "cdModuleSchemes" (EApp (EVar "moduleSchemes") (EVar "r"))) (fa "cdStdlibOwned" (EListLit)))))
(DTypeSig false "modOwnSchemes" (TyFun (TyCon "ModDiags") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))))
(DFunDef false "modOwnSchemes" ((PTuple (PVar "mid") (PTuple (PVar "schemes") PWild PWild))) (ETuple (EVar "mid") (EVar "schemes")))
(DTypeSig true "judgedInputs" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "DriveInputs"))))
(DFunDef false "judgedInputs" ((PVar "inputs") (PVar "modules")) (EIf (EBinOp "==" (EFieldAccess (EVar "inputs") "diProfileName") (ELit (LString ""))) (EVar "inputs") (EApp (EApp (EApp (EVar "executedMainInputs") (EVar "inputs")) (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (ELit (LString "runMain")))))) (EVar "modules"))))
(DTypeSig true "checkReportOf" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "String") (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DFunDef false "checkReportOf" ((PVar "steps") (PVar "chainKey") (PVar "original")) (EBlock (DoLet false false (PVar "d") (ERecordUpdate (EVar "original") ((fa "fdInputs" (EApp (EApp (EVar "judgedInputs") (EFieldAccess (EVar "original") "fdInputs")) (EApp (EVar "resolvedModules") (EFieldAccess (EVar "original") "fdResolved"))))))) (DoLet false false (PVar "r") (EFieldAccess (EVar "d") "fdResolved")) (DoLet false false (PVar "core") (EApp (EVar "resolvedCore") (EVar "r"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "d") "fdMods") (EApp (EVar "resolvedModules") (EVar "r"))) (arm (PTuple (PList) (PList (PVar "up"))) () (EApp (EApp (EApp (EVar "checkModulesEntryFullReportK") (EFieldAccess (EVar "d") "fdInputs")) (EApp (EApp (EVar "valueMainCandidate") (EVar "core")) (EListLit (EVar "up")))) (EVar "r"))) (arm (PTuple (PVar "mods") (PVar "pairs")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChainReport") (EVar "steps")) (EFieldAccess (EVar "d") "fdInputs")) (EApp (EApp (EVar "valueMainCandidate") (EVar "core")) (EVar "pairs"))) (EVar "chainKey")) (EVar "mods")) (EVar "r")))))))
(DTypeSig true "checkDriveReport" (TyFun (TyCon "String") (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "CheckDrive") (TyCon "TcReport") (TyCon "DriveOutputs")))))
(DFunDef false "checkDriveReport" ((PVar "chainKey") (PVar "d")) (EApp (EApp (EApp (EVar "checkDriveReportWith") (EVar "NoSteps")) (EVar "chainKey")) (EVar "d")))
(DTypeSig true "checkDriveReportWith" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "String") (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "CheckDrive") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DFunDef false "checkDriveReportWith" ((PVar "steps") (PVar "chainKey") (PVar "d")) (EBlock (DoLet false false (PTuple (PVar "r") (PVar "outputs")) (EApp (EApp (EApp (EVar "checkReportOf") (EVar "steps")) (EVar "chainKey")) (EVar "d"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "checkDriveOf") (EApp (EVar "omKeys") (EFieldAccess (EFieldAccess (EVar "d") "fdInputs") "diStdlibOwned"))) (EFieldAccess (EVar "d") "fdMods")) (EFieldAccess (EVar "d") "fdResolved")) (EVar "r")) (EVar "outputs")) (EVar "r") (EVar "outputs")))))
(DTypeSig true "checkDriveOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "TcReport") (TyFun (TyCon "DriveOutputs") (TyCon "CheckDrive")))))))
(DFunDef false "checkDriveOf" ((PVar "owned") (PVar "mods") (PVar "resolved") (PVar "r") (PVar "outputs")) (EMatch (ETuple (EVar "mods") (EApp (EVar "resolvedModules") (EVar "resolved"))) (arm (PTuple (PList) (PList (PVar "up"))) () (EBlock (DoLet false false (PTuple (PVar "coreSchemes") (PVar "schemes") PWild PWild) (EApp (EVar "entrySplit") (EVar "r"))) (DoExpr (ERecordCreate "CheckDrive" ((fa "cdEntrySchemes" (EApp (EVar "pubSchemes") (EVar "schemes"))) (fa "cdCoreSchemes" (EApp (EVar "pubSchemes") (EVar "coreSchemes"))) (fa "cdOutputs" (EVar "outputs")) (fa "cdMods" (EListLit (EVar "up"))) (fa "cdPaths" (EListLit)) (fa "cdModuleSchemes" (EApp (EVar "moduleSchemes") (EVar "r"))) (fa "cdStdlibOwned" (EVar "owned"))))))) (arm (PTuple PWild (PVar "pairs")) () (ERecordUpdate (EApp (EApp (EApp (EApp (EVar "graphCheckDrive") (EVar "r")) (EVar "outputs")) (EVar "pairs")) (EApp (EApp (EVar "map") (EVar "modIdToPath")) (EVar "mods"))) ((fa "cdStdlibOwned" (EVar "owned")))))))
(DTypeSig true "checkFrontDrive" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "CheckDump") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DFunDef false "checkFrontDrive" ((PVar "target") (PVar "roots") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "checkFrontDriveWith") (EVar "NoSteps")) (EVar "target")) (EVar "roots")) (EVar "d")))
(DTypeSig true "checkFrontDriveWith" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "CheckDump") (TyCon "TcReport") (TyCon "DriveOutputs")))))))
(DFunDef false "checkFrontDriveWith" ((PVar "steps") (PVar "target") (PVar "roots") (PVar "d")) (EBlock (DoLet false false (PTuple (PVar "drive") (PVar "r") (PVar "outputs")) (EApp (EApp (EApp (EVar "checkDriveReportWith") (EVar "steps")) (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (EVar "d"))) (DoLet false false (PVar "lines") (EMatch (ETuple (EFieldAccess (EVar "d") "fdMods") (EApp (EVar "resolvedModules") (EFieldAccess (EVar "d") "fdResolved"))) (arm (PTuple (PList) (PList PWild)) () (EBlock (DoLet false false (PTuple PWild (PVar "schemes") PWild (PVar "tcWarns")) (EApp (EVar "entrySplit") (EVar "r"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EVar "option") (EVar "identity")) (EVar "scopeOfFile")) (EFieldAccess (EVar "d") "fdFileModule")) (EFieldAccess (EFieldAccess (EVar "r") "trPartial") "paTypeScope"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "schemeLines") (EVar "scope")) (EVar "schemes")) (EApp (EApp (EVar "map") (EVar "tcMsg")) (EVar "tcWarns")))))) (arm PWild () (EListLit)))) (DoExpr (ETuple (ERecordCreate "CheckDump" ((fa "cdLines" (EVar "lines")) (fa "cdDrive" (EVar "drive")))) (EVar "r") (EVar "outputs")))))
(DTypeSig false "moduleBindsOtherwise" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "moduleBindsOtherwise" ((PVar "decls")) (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "topBindsOtherwise")) (EApp (EVar "topFunDefClauses") (EVar "decls"))) (EApp (EApp (EVar "bindsLocalName") (ELit (LString "otherwise"))) (EVar "decls"))))
(DTypeSig false "topBindsOtherwise" (TyFun (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyCon "Bool")))
(DFunDef false "topBindsOtherwise" ((PTuple (PVar "name") (PTuple (PVar "pats") (PVar "body")))) (EBinOp "&&" (EApp (EVar "isOtherwise") (EVar "name")) (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "pats")) (EApp (EVar "exprIsTrue") (EVar "body"))))))
(DTypeSig false "exprIsTrue" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "exprIsTrue" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "exprIsTrue") (EVar "e")))
(DFunDef false "exprIsTrue" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "exprIsTrue") (EVar "e")))
(DFunDef false "exprIsTrue" ((PCon "EVar" (PLit (LString "True")))) (EVar "True"))
(DFunDef false "exprIsTrue" ((PCon "ELit" (PCon "LBool" (PCon "True")))) (EVar "True"))
(DFunDef false "exprIsTrue" (PWild) (EVar "False"))
(DTypeSig false "otherwiseBoundIn" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "otherwiseBoundIn" ((PVar "decls")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam (PWild) (EApp (EApp (EVar "memoBindsOtherwise") (EVar "memo")) (EVar "decls"))))))
(DTypeSig false "memoBindsOtherwise" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "memoBindsOtherwise" ((PVar "memo") (PVar "decls")) (EMatch (EUnOp "!" (EVar "memo")) (arm (PCon "Some" (PVar "bound")) () (EVar "bound")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "bound") (EApp (EVar "moduleBindsOtherwise") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "memo")) (EApp (EVar "Some") (EVar "bound")))) (DoExpr (EVar "bound"))))))
(DTypeSig true "checkedGuardWarnings" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "checkedGuardWarnings" ((PVar "resErrs") (PVar "oracleDecls") (PVar "checked")) (EBlock (DoLet false false (PVar "rejected") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "rejectedCtorSpelling")) (EVar "resErrs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkGuardExhaustivenessWith") (EApp (EVar "otherwiseBoundIn") (EVar "checked"))) (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "rejected")))) (EVar "oracleDecls")) (EVar "checked")))))
(DTypeSig false "rejectedCtorSpelling" (TyFun (TyCon "ResError") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rejectedCtorSpelling" ((PCon "UnknownConstructor" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "TypeOnlyCtor" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "NewtypeCtorUnbound" (PVar "n") PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "AbstractCtorUnbound" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "AbstractCtorImport" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "CtorTypeNotImported" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "AmbiguousConstructor" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" (PWild) (EListLit))
(DTypeSig true "checkedGuardLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "checkedGuardLines" ((PVar "oracleDecls") (PVar "checked")) (EApp (EApp (EApp (EVar "exhaustToLinesWith") (EApp (EVar "otherwiseBoundIn") (EVar "checked"))) (EVar "oracleDecls")) (EVar "checked")))
(DTypeSig false "isOtherwise" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isOtherwise" ((PVar "n")) (EBinOp "==" (EVar "n") (ELit (LString "otherwise"))))
(DTypeSig false "analyzeSurface" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyCon "SurfaceAnalysis")))))))))
(DFunDef false "analyzeSurface" ((PVar "exportsFor") (PVar "modName") (PVar "driveName") (PVar "walk") (PVar "raw") (PVar "desugared")) (EBlock (DoLet false false (PVar "runtimeP") (EFieldAccess (EVar "walk") "rwRuntime")) (DoLet false false (PVar "coreP") (EFieldAccess (EVar "walk") "rwPrelude")) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EVar "driveName")) (EVar "desugared"))) (DoLet false false (PVar "guardWarns") (EApp (EApp (EApp (EVar "checkedGuardWarnings") (EApp (EVar "resolvedErrors") (EVar "resolved"))) (EBinOp "++" (EBinOp "++" (EVar "raw") (EVar "runtimeP")) (EVar "coreP"))) (EVar "raw"))) (DoLet false false (PVar "shadowWarns") (EApp (EApp (EVar "preludeStandaloneShadows") (EBinOp "++" (EVar "runtimeP") (EVar "coreP"))) (EVar "desugared"))) (DoLet false false (PVar "deriveDiags") (EApp (EApp (EVar "map") (EVar "deriveErrToDiag")) (EApp (EVar "checkDerives") (EVar "raw")))) (DoLet false false (PVar "resErrs") (EApp (EApp (EVar "hintResErrors") (EVar "exportsFor")) (EApp (EVar "resolvedErrors") (EVar "resolved")))) (DoLet false false (PVar "resDiags") (EApp (EApp (EVar "map") (EVar "diagOfResError")) (EVar "resErrs"))) (DoLet false false (PVar "guardDiags") (EApp (EApp (EVar "map") (EVar "guardWarnToDiag")) (EVar "guardWarns"))) (DoLet false false (PVar "shadowDiags") (EApp (EApp (EVar "map") (EApp (EVar "preludeShadowWarnToDiag") (EVar "modName"))) (EVar "shadowWarns"))) (DoLet false false (PVar "clean") (EMatch (EVar "resErrs") (arm (PList) () (EVar "True")) (arm PWild () (EVar "False")))) (DoExpr (ERecordCreate "SurfaceAnalysis" ((fa "surfaceDiags" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "deriveDiags") (EVar "guardDiags")) (EVar "shadowDiags")) (EVar "resDiags"))) (fa "resolveClean" (EVar "clean")) (fa "surfaceResolved" (EVar "resolved")))))))
(DTypeSig true "surfaceErrors" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "surfaceErrors" ((PVar "exportsFor") (PVar "raw") (PVar "resErrs")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "deriveErrToDiag")) (EApp (EVar "checkDerives") (EVar "raw"))) (EApp (EApp (EVar "map") (EVar "diagOfResError")) (EApp (EApp (EVar "hintResErrors") (EVar "exportsFor")) (EVar "resErrs")))))
(DTypeSig false "tcHalfOfPerModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "tcHalfOfPerModule" ((PVar "perMod")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "diagOfTypeError")) (EApp (EApp (EVar "flatMap") (EVar "perModuleErrs")) (EVar "perMod"))) (EApp (EApp (EVar "map") (EVar "diagOfTypeWarning")) (EApp (EApp (EVar "flatMap") (EVar "perModuleWarns")) (EVar "perMod")))))
(DTypeSig false "perModuleErrs" (TyFun (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))) (TyApp (TyCon "List") (TyCon "TcDiag"))))
(DFunDef false "perModuleErrs" ((PTuple PWild (PTuple (PVar "errs") PWild))) (EVar "errs"))
(DTypeSig false "perModuleWarns" (TyFun (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))) (TyApp (TyCon "List") (TyCon "TcDiag"))))
(DFunDef false "perModuleWarns" ((PTuple PWild (PTuple PWild (PVar "warns")))) (EVar "warns"))
(DData Public "FrontProgram" () ((variant "FrontFile" (ConPos (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (variant "FrontNamedFile" (ConPos (TyCon "FrontNaming") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (variant "FrontGraph" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))) ())
(DData Public "FrontNaming" () ((variant "FrontNaming" (ConNamed (field "fnDriveName" (TyCon "String")) (field "fnStampedUnder" (TyCon "String"))))) ())
(DTypeSig true "frontNamedProgram" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "FrontProgram"))))
(DFunDef false "frontNamedProgram" ((PList (PTuple (PVar "mid") (PVar "path") (PVar "raw"))) PWild) (EApp (EApp (EVar "FrontNamedFile") (ERecordCreate "FrontNaming" ((fa "fnDriveName" (EVar "mid")) (fa "fnStampedUnder" (EVar "mid"))))) (ETuple (EVar "mid") (EVar "path") (EVar "raw"))))
(DFunDef false "frontNamedProgram" ((PVar "mods") (PVar "pairs")) (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EVar "pairs")))
(DData Public "StoredModules" () ((variant "StoredModules" (ConNamed (field "smRows" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "smHeaded" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "noStoredModules" (TyCon "StoredModules"))
(DFunDef false "noStoredModules" () (ERecordCreate "StoredModules" ((fa "smRows" (EVar "omEmpty")) (fa "smHeaded" (EListLit)))))
(DData Public "FrontPolicy" () ((variant "NeverDriveRejected" (ConPos)) (variant "CheckServedLibraries" (ConPos (TyCon "ServedLibraries") (TyCon "StoredModules"))) (variant "DriveUnblocked" (ConPos (TyCon "String") (TyCon "ChainSteps"))) (variant "DriveUnblockedServed" (ConPos (TyCon "String") (TyCon "ChainSteps") (TyCon "ServedFront"))) (variant "DriveUnblockedOf" (ConPos (TyCon "String") (TyCon "ChainSteps") (TyCon "ResolvedProgram"))) (variant "ResolvedByGate" (ConPos (TyCon "ResolvedProgram")))) ())
(DData Public "ServedFront" () ((variant "ServedFront" (ConNamed (field "sfServed" (TyCon "ServedLibraries")) (field "sfHeaded" (TyCon "Bool")) (field "sfFull" (TyFun (TyCon "Unit") (TyCon "FrontProgram")))))) ())
(DData Public "ChainSteps" () ((variant "RecordSteps" (ConPos)) (variant "RecordFiles" (ConPos (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "StoreSteps" (ConPos (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "NoSteps" (ConPos))) ())
(DData Public "FrontInput" () ((variant "FrontInput" (ConNamed (field "fiInputs" (TyCon "DriveInputs")) (field "fiAllowInternal" (TyCon "Bool")) (field "fiTrusted" (TyApp (TyCon "List") (TyCon "String"))) (field "fiClasses" (TyCon "TrustClasses")) (field "fiRuntimeSrc" (TyCon "String")) (field "fiCoreSrc" (TyCon "String")) (field "fiPolicy" (TyCon "FrontPolicy")) (field "fiProgram" (TyCon "FrontProgram"))))) ())
(DData Public "FrontDriveIn" () ((variant "FrontDriveIn" (ConNamed (field "fdInputs" (TyCon "DriveInputs")) (field "fdResolved" (TyCon "ResolvedProgram")) (field "fdMods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "fdFileModule" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "FrontOutput" ("a") ((variant "FrontOutput" (ConNamed (field "foDiags" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "foReport" (TyCon "TcReport")) (field "foOutputs" (TyCon "DriveOutputs")) (field "foDriven" (TyApp (TyCon "Option") (TyVar "a")))))) ())
(DTypeSig false "keptResolved" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "String") (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "ResolvedProgram") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DFunDef false "keptResolved" ((PVar "steps") (PVar "chainKey") (PVar "d")) (EBlock (DoLet false false (PTuple (PVar "r") (PVar "o")) (EApp (EApp (EApp (EVar "checkReportOf") (EVar "steps")) (EVar "chainKey")) (EVar "d"))) (DoExpr (ETuple (EFieldAccess (EVar "d") "fdResolved") (EVar "r") (EVar "o")))))
(DTypeSig true "frontEnd" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyFun (TyCon "FrontDriveIn") (TyEffect () (Some "e") (TyTuple (TyVar "a") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyFun (TyCon "FrontInput") (TyEffect () (Some "e") (TyApp (TyCon "FrontOutput") (TyVar "a")))))))
(DFunDef false "frontEnd" ((PVar "exportsFor") (PVar "drive")) (ELetGroup ((lgb "go" (clause ((PVar "fi")) (EMatch (EFieldAccess (EVar "fi") "fiProgram") (arm (PCon "FrontFile" (PVar "file")) () (EBlock (DoLet false false (PTuple (PVar "mid") PWild PWild) (EVar "file")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "frontSingle") (EVar "exportsFor")) (EVar "drive")) (EVar "fi")) (ERecordCreate "FrontNaming" ((fa "fnDriveName" (EApp (EVar "fileDriveName") (EVar "mid"))) (fa "fnStampedUnder" (ELit (LString "")))))) (EVar "file"))))) (arm (PCon "FrontNamedFile" (PVar "naming") (PVar "file")) () (EApp (EApp (EApp (EApp (EApp (EVar "frontSingle") (EVar "exportsFor")) (EVar "drive")) (EVar "fi")) (EVar "naming")) (EVar "file"))) (arm (PCon "FrontGraph" (PVar "mods") (PVar "pairs")) () (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EFieldAccess (EVar "fi") "fiAllowInternal")) (EFieldAccess (EVar "fi") "fiTrusted")) (EFieldAccess (EVar "fi") "fiClasses")) (EFieldAccess (EFieldAccess (EVar "fi") "fiInputs") "diSibling")) (EFieldAccess (EVar "fi") "fiRuntimeSrc")) (EFieldAccess (EVar "fi") "fiCoreSrc"))) (DoLet false false (PVar "driveIn") (ELam ((PVar "resolved")) (ERecordCreate "FrontDriveIn" ((fa "fdInputs" (EFieldAccess (EVar "fi") "fiInputs")) (fa "fdResolved" (EVar "resolved")) (fa "fdMods" (EVar "mods")) (fa "fdFileModule" (EVar "None")))))) (DoLet false true (PVar "driveWith") (ELam ((PVar "warnings")) (ELam ((PVar "resolved")) (EApp (EApp (EApp (EApp (EVar "drivenGraph") (EVar "drive")) (EVar "warnings")) (EApp (EVar "driveIn") (EVar "resolved"))) (EApp (EApp (EVar "seedAll") (EApp (EApp (EVar "map") (EVar "midPath")) (EVar "mods"))) (EListLit)))))) (DoLet false false (PVar "unblocked") (ELam ((PVar "chainKey") (PVar "steps") (PVar "served") (PTuple (PVar "buckets") (PVar "resolved"))) (EMatch (EApp (EVar "bucketsResolveRejected") (EVar "buckets")) (arm (PCon "True") () (EBlock (DoLet false false (PTuple (PVar "r") (PVar "outputs") (PVar "results")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typecheckPassReport") (EVar "steps")) (EFieldAccess (EVar "fi") "fiInputs")) (EFieldAccess (EVar "served") "slDiags")) (EVar "chainKey")) (EVar "mods")) (EVar "resolved")) (EVar "buckets"))) (DoExpr (ERecordCreate "FrontOutput" ((fa "foDiags" (EVar "results")) (fa "foReport" (EVar "r")) (fa "foOutputs" (EVar "outputs")) (fa "foDriven" (EVar "None"))))))) (arm (PCon "False") () (EApp (EApp (EApp (EApp (EVar "drivenGraph") (EVar "drive")) (EApp (EApp (EApp (EVar "ServedWarnings") (EApp (EApp (EApp (EVar "option") (EVar "CompleteWarnings")) (EVar "CachedWarnings")) (EApp (EApp (EApp (EVar "foldServeKey") (EVar "steps")) (EApp (EVar "resolvedPreludeKey") (EVar "resolved"))) (EVar "chainKey")))) (EFieldAccess (EVar "served") "slDiags")) (EVar "omEmpty"))) (EApp (EVar "driveIn") (EVar "resolved"))) (EVar "buckets")))))) (DoLet false true (PVar "accepted") (ELam ((PVar "warnings")) (ELam ((PVar "resolved")) (EBlock (DoLet false false (PVar "byFile") (EApp (EApp (EVar "hintResErrorPairs") (EVar "exportsFor")) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EVar "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "resolved")))) (DoExpr (EMatch (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "snd") (EVar "p")))))) (EVar "byFile")) (arm (PCon "True") () (EApp (EVar "undrivenOutput") (EApp (EApp (EVar "map") (EVar "resolveBucket")) (EVar "byFile")))) (arm (PCon "False") () (EApp (EApp (EVar "driveWith") (EVar "warnings")) (EVar "resolved"))))))))) (DoExpr (EMatch (EFieldAccess (EVar "fi") "fiPolicy") (arm (PCon "NeverDriveRejected") () (EApp (EApp (EVar "accepted") (EVar "CompleteWarnings")) (EApp (EApp (EVar "resolveGraph") (EVar "walk")) (EVar "pairs")))) (arm (PCon "CheckServedLibraries" (PVar "served") (PVar "stored")) () (EApp (EApp (EVar "accepted") (EApp (EApp (EApp (EVar "ServedWarnings") (EVar "CompleteWarnings")) (EFieldAccess (EVar "served") "slDiags")) (EFieldAccess (EVar "stored") "smRows"))) (EApp (EApp (EApp (EApp (EVar "resolveGraphWithCheckedLibraries") (EFieldAccess (EVar "served") "slIds")) (EFieldAccess (EVar "stored") "smHeaded")) (EVar "walk")) (EVar "pairs")))) (arm (PCon "DriveUnblocked" (PVar "chainKey") (PVar "steps")) () (EApp (EApp (EApp (EApp (EVar "unblocked") (EVar "chainKey")) (EVar "steps")) (EVar "noServedLibraries")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolvedBuckets") (EVar "exportsFor")) (EVar "walk")) (EVar "chainKey")) (EVar "noLibraryTrees")) (EVar "mods")) (EVar "pairs")))) (arm (PCon "DriveUnblockedServed" (PVar "chainKey") (PVar "steps") (PVar "front")) () (EBlock (DoLet false false (PVar "served") (EFieldAccess (EVar "front") "sfServed")) (DoLet false false (PVar "resolvedPair") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolvedBuckets") (EVar "exportsFor")) (EVar "walk")) (EVar "chainKey")) (ERecordCreate "LibraryTrees" ((fa "ltChecked" (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "served") "slIds")) (EVar "omEmpty"))) (fa "ltHeaded" (EFieldAccess (EVar "front") "sfHeaded"))))) (EVar "mods")) (EVar "pairs"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "bucketsResolveRejected") (EApp (EVar "fst") (EVar "resolvedPair"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "served") "slIds")))) (EApp (EVar "go") (ERecordUpdate (EVar "fi") ((fa "fiPolicy" (EApp (EApp (EVar "DriveUnblocked") (EVar "chainKey")) (EVar "steps"))) (fa "fiProgram" (EApp (EFieldAccess (EVar "front") "sfFull") (ELit LUnit)))))) (EApp (EApp (EApp (EApp (EVar "unblocked") (EVar "chainKey")) (EVar "steps")) (EVar "served")) (EVar "resolvedPair")))))) (arm (PCon "DriveUnblockedOf" (PVar "chainKey") (PVar "steps") (PVar "resolved")) () (EApp (EApp (EApp (EApp (EVar "unblocked") (EVar "chainKey")) (EVar "steps")) (EVar "noServedLibraries")) (ETuple (EApp (EApp (EApp (EVar "resolvedBucketsOf") (EVar "exportsFor")) (EVar "mods")) (EVar "resolved")) (EVar "resolved")))) (arm (PCon "ResolvedByGate" (PVar "resolved")) () (EApp (EApp (EVar "driveWith") (EVar "CompleteWarnings")) (EVar "resolved"))))))))))) (EVar "go")))
(DTypeSig false "frontSingle" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyFun (TyCon "FrontDriveIn") (TyEffect () (Some "e") (TyTuple (TyVar "a") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyFun (TyCon "FrontInput") (TyFun (TyCon "FrontNaming") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect () (Some "e") (TyApp (TyCon "FrontOutput") (TyVar "a")))))))))
(DFunDef false "frontSingle" ((PVar "exportsFor") (PVar "drive") (PVar "fi") (PVar "naming") (PTuple (PVar "mid") (PVar "path") (PVar "raw"))) (EBlock (DoLet false false (PVar "desugared") (EApp (EApp (EApp (EVar "desugarStamped") (EFieldAccess (EVar "naming") "fnDriveName")) (EFieldAccess (EVar "naming") "fnStampedUnder")) (EVar "raw"))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EApp (EApp (EApp (EVar "moduleTrusted") (EFieldAccess (EVar "fi") "fiAllowInternal")) (EFieldAccess (EVar "fi") "fiTrusted")) (EVar "mid"))) (EListLit)) (EApp (EVar "ownClasses") (EApp (EApp (EVar "moduleClass") (EFieldAccess (EVar "fi") "fiClasses")) (EVar "mid")))) (EListLit)) (EFieldAccess (EVar "fi") "fiRuntimeSrc")) (EFieldAccess (EVar "fi") "fiCoreSrc"))) (DoLet false false (PVar "s") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyzeSurface") (EVar "exportsFor")) (EVar "mid")) (EFieldAccess (EVar "naming") "fnDriveName")) (EVar "walk")) (EVar "raw")) (EVar "desugared"))) (DoExpr (EMatch (EFieldAccess (EVar "s") "resolveClean") (arm (PCon "False") () (EApp (EVar "undrivenOutput") (EListLit (ETuple (EVar "path") (EFieldAccess (EVar "s") "surfaceDiags"))))) (arm (PCon "True") () (EBlock (DoLet false false (PTuple (PVar "kept") (PVar "r") (PVar "outputs")) (EApp (EVar "drive") (ERecordCreate "FrontDriveIn" ((fa "fdInputs" (EFieldAccess (EVar "fi") "fiInputs")) (fa "fdResolved" (EFieldAccess (EVar "s") "surfaceResolved")) (fa "fdMods" (EListLit)) (fa "fdFileModule" (EApp (EVar "Some") (EVar "mid"))))))) (DoLet false false (PVar "tcHalf") (EApp (EVar "tcHalfOfPerModule") (EApp (EApp (EVar "map") (EVar "dropModSchemes")) (EFieldAccess (EVar "r") "trDiagnostics")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "drivenOutput") (EListLit (ETuple (EVar "path") (EBinOp "++" (EFieldAccess (EVar "s") "surfaceDiags") (EVar "tcHalf"))))) (EVar "r")) (EVar "outputs")) (EVar "kept")))))))))
(DTypeSig true "internalFrontWalk" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ResolveWalk")))))
(DFunDef false "internalFrontWalk" ((PVar "sibling") (PVar "rsrc") (PVar "csrc")) (EBlock (DoLet false false (PVar "runtimeP") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreP") (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (DoExpr (ERecordUpdate (EApp (EApp (EApp (EVar "keyedWalk") (EVar "runtimeP")) (EVar "coreP")) (EApp (EApp (EVar "preludeGeneration") (EVar "rsrc")) (EVar "csrc"))) ((fa "rwSibling" (EVar "sibling")))))))
(DTypeSig true "guardedFrontWalk" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TrustClasses") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ResolveWalk"))))))))
(DFunDef false "guardedFrontWalk" ((PVar "allowInternal") (PVar "trusted") (PVar "classes") (PVar "sibling") (PVar "rsrc") (PVar "csrc")) (ERecordUpdate (EApp (EApp (EApp (EVar "internalFrontWalk") (EVar "sibling")) (EVar "rsrc")) (EVar "csrc")) ((fa "rwAllowInternal" (EVar "allowInternal")) (fa "rwTrusted" (EVar "trusted")) (fa "rwClasses" (EVar "classes")))))
(DTypeSig false "drivenGraph" (TyFun (TyFun (TyCon "FrontDriveIn") (TyEffect () (Some "e") (TyTuple (TyVar "a") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyFun (TyCon "GraphWarnings") (TyFun (TyCon "FrontDriveIn") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect () (Some "e") (TyApp (TyCon "FrontOutput") (TyVar "a"))))))))
(DFunDef false "drivenGraph" ((PVar "drive") (PVar "warnings") (PVar "d") (PVar "buckets")) (EBlock (DoLet false false (PTuple (PVar "kept") (PVar "r") (PVar "outputs")) (EApp (EVar "drive") (EVar "d"))) (DoLet false false (PVar "folded") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typecheckDiagsFold") (EVar "outputs")) (EFieldAccess (EFieldAccess (EVar "d") "fdInputs") "diSibling")) (EVar "warnings")) (EFieldAccess (EVar "d") "fdResolved")) (EFieldAccess (EVar "d") "fdMods")) (EApp (EVar "resolvedModules") (EFieldAccess (EVar "d") "fdResolved"))) (EApp (EApp (EVar "map") (EVar "dropModSchemes")) (EFieldAccess (EVar "r") "trDiagnostics"))) (EVar "buckets"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "drivenOutput") (EVar "folded")) (EVar "r")) (EVar "outputs")) (EVar "kept")))))
(DTypeSig false "resolveBucket" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "resolveBucket" ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EApp (EVar "map") (EVar "diagOfResError")) (EVar "errs"))))
(DTypeSig false "undrivenOutput" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "FrontOutput") (TyVar "a"))))
(DFunDef false "undrivenOutput" ((PVar "buckets")) (ERecordCreate "FrontOutput" ((fa "foDiags" (EVar "buckets")) (fa "foReport" (EVar "undrivenReport")) (fa "foOutputs" (EApp (EVar "emptyDriveOutputs") (ELit LUnit))) (fa "foDriven" (EVar "None")))))
(DTypeSig false "drivenOutput" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "TcReport") (TyFun (TyCon "DriveOutputs") (TyFun (TyVar "a") (TyApp (TyCon "FrontOutput") (TyVar "a")))))))
(DFunDef false "drivenOutput" ((PVar "buckets") (PVar "r") (PVar "outputs") (PVar "kept")) (ERecordCreate "FrontOutput" ((fa "foDiags" (EVar "buckets")) (fa "foReport" (EIf (EApp (EApp (EVar "anyList") (EVar "cjHasErrD")) (EVar "buckets")) (ERecordUpdate (EVar "r") ((fa "trChecked" (EVar "None")))) (EVar "r"))) (fa "foOutputs" (EVar "outputs")) (fa "foDriven" (EApp (EVar "Some") (EVar "kept"))))))
(DTypeSig false "undrivenReport" (TyCon "TcReport"))
(DFunDef false "undrivenReport" () (ERecordCreate "TcReport" ((fa "trPartial" (EApp (EApp (EApp (EVar "partialAnalysis") (EListLit)) (EListLit)) (EVar "noEntryTables"))) (fa "trDiagnostics" (EListLit)) (fa "trResidual" (EListLit)) (fa "trChecked" (EVar "None")) (fa "trEvidenceFaults" (EListLit)))))
(DTypeSig false "deriveErrToDiag" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Diag")))
(DFunDef false "deriveErrToDiag" ((PTuple (PVar "msg") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RCannotDerive")) (EVar "msg")) (EVar "loc")))
(DTypeSig false "guardWarnToDiag" (TyFun (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Diag")))
(DFunDef false "guardWarnToDiag" ((PTuple (PVar "code") (PVar "msg") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "code")) (EApp (EVar "stripWarnPrefix") (EVar "msg"))) (EVar "loc")))
(DTypeSig false "preludeShadowWarnToDiag" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Diag"))))
(DFunDef false "preludeShadowWarnToDiag" ((PVar "modName") (PTuple PWild (PVar "mname") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevWarning")) (EApp (EVar "Coded") (EVar "WPreludeMethodShadow"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "interface method `")) (EVar "mname") (ELit (LString "` shadows the prelude function `")) (EVar "mname") (ELit (LString "`, which is no longer reachable by its bare name in ")) (EApp (EVar "moduleScopeText") (EVar "modName"))))) (EVar "loc")) (EApp (EVar "Some") (EApp (EVar "stringConcat") (EListLit (ELit (LString "rename the interface method `")) (EVar "mname") (ELit (LString "`")))))) (EVar "None")) (EVar "Alone")))
(DTypeSig false "moduleScopeText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleScopeText" ((PLit (LString ""))) (ELit (LString "this module")))
(DFunDef false "moduleScopeText" ((PVar "m")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "module `")) (EVar "m") (ELit (LString "`")))))
(DTypeSig false "stripWarnPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripWarnPrefix" ((PVar "s")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 9))) (EVar "s")) (ELit (LString "Warning: "))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 9))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "s")))
(DTypeSig true "analyzeToLines" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "analyzeToLines" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "progSrc")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "ppDiag")) (EApp (EApp (EApp (EVar "analyze") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "progSrc")))))
(DTypeSig false "lookupBucket" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "lookupBucket" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupBucket" ((PVar "f") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "f")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupBucket") (EVar "f")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "putBucket" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "putBucket" ((PVar "f") (PVar "v") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (ETuple (EVar "f") (EVar "v")))) (clause ((PCons (PTuple (PVar "k") (PVar "old")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "f")) (EBinOp "::" (ETuple (EVar "f") (EVar "v")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k") (EVar "old")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "pushDiag" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "pushDiag" ((PVar "f") (PVar "d") (PVar "buckets")) (EMatch (EApp (EApp (EVar "lookupBucket") (EVar "f")) (EVar "buckets")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "putBucket") (EVar "f")) (EListLit (EVar "d"))) (EVar "buckets"))) (arm (PCon "Some" (PVar "ds")) () (EApp (EApp (EApp (EVar "putBucket") (EVar "f")) (EBinOp "++" (EVar "ds") (EListLit (EVar "d")))) (EVar "buckets")))))
(DTypeSig false "seedBucket" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "seedBucket" ((PVar "f") (PVar "buckets")) (EMatch (EApp (EApp (EVar "lookupBucket") (EVar "f")) (EVar "buckets")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "putBucket") (EVar "f")) (EListLit)) (EVar "buckets"))) (arm (PCon "Some" PWild) () (EVar "buckets"))))
(DTypeSig true "pushDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "pushDiags" (PWild (PList) (PVar "buckets")) (EVar "buckets"))
(DFunDef false "pushDiags" ((PVar "f") (PVar "ds") (PVar "buckets")) (EMatch (EApp (EApp (EVar "lookupBucket") (EVar "f")) (EVar "buckets")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "putBucket") (EVar "f")) (EVar "ds")) (EVar "buckets"))) (arm (PCon "Some" (PVar "existing")) () (EApp (EApp (EApp (EVar "putBucket") (EVar "f")) (EBinOp "++" (EVar "existing") (EVar "ds"))) (EVar "buckets")))))
(DTypeSig false "cachePut" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "cachePut" ((PVar "f") (PVar "v") (PVar "xs")) (EBinOp "::" (ETuple (EVar "f") (EVar "v")) (EApp (EApp (EVar "cacheRemove") (EVar "f")) (EVar "xs"))))
(DTypeSig false "cacheRemove" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "cacheRemove" (PWild (PList)) (EListLit))
(DFunDef false "cacheRemove" ((PVar "f") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "f")) (EApp (EApp (EVar "cacheRemove") (EVar "f")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "cacheRemove") (EVar "f")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "wrappedRead" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "wrappedRead" ((PVar "cacheRef") (PVar "staleRef") (PVar "parseCacheRef") (PVar "read") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "read") (EVar "path"))) (ELam ((PVar "src")) (EMatch (EApp (EApp (EVar "parseCachedLocated") (EVar "parseCacheRef")) (EVar "src")) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cacheRef")) (EApp (EApp (EApp (EVar "cachePut") (EVar "path")) (EVar "src")) (EUnOp "!" (EVar "cacheRef"))))) (DoExpr (EApp (EVar "Some") (EVar "src"))))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "staleRef")) (EBinOp "::" (ETuple (EVar "path") (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "e"))) (EUnOp "!" (EVar "staleRef"))))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "path")) (EUnOp "!" (EVar "cacheRef"))) (arm (PCon "Some" (PVar "good")) () (EApp (EVar "Some") (EVar "good"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "src")))))))))))
(DTypeSig false "wrappedReadFor" (TyFun (TyCon "ProjectLoad") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag")))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "wrappedReadFor" ((PVar "load") (PVar "staleRef") (PVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "wrappedRead") (EFieldAccess (EVar "load") "plCache")) (EVar "staleRef")) (EFieldAccess (EVar "load") "plParseCache")) (EFieldAccess (EVar "load") "plRead")) (EVar "path")))
(DTypeSig true "parseErrDiag" (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyCon "Diag"))))
(DFunDef false "parseErrDiag" ((PVar "path") (PVar "e")) (EApp (EApp (EVar "parseDiagnosticToDiag") (EVar "path")) (EApp (EVar "parseErrorDiagnostic") (EVar "e"))))
(DTypeSig true "loadErrorDiag" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String") (TyCon "Diag"))))))))
(DFunDef false "loadErrorDiag" (PWild PWild PWild (PCon "LoadParseFailed" (PVar "mpath") (PVar "msrc") (PVar "pe"))) (ETuple (EVar "mpath") (EVar "msrc") (EApp (EApp (EVar "parseErrDiag") (EVar "mpath")) (EVar "pe"))))
(DFunDef false "loadErrorDiag" ((PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PAs "err" (PCon "LoadUnknownModule" (PVar "mid") (PVar "importer") (PVar "site")))) (EBlock (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "loc")) (EMatch (EVar "site") (arm (PCon "Some" (PTuple (PVar "isrc") (PVar "iloc"))) () (ETuple (EVar "importer") (EVar "isrc") (EApp (EVar "Some") (EVar "iloc")))) (arm (PCon "None") () (ETuple (EVar "target") (EVar "tsrc") (EVar "None"))))) (DoLet false false (PVar "projectRoot") (EApp (EApp (EVar "map") (EVar "findProjectRootOrSelf")) (EApp (EVar "entryDirectory") (EVar "file")))) (DoLet false false (PVar "roots") (EBinOp "++" (EApp (EVar "toList") (EVar "projectRoot")) (EApp (EVar "toList") (EVar "stdlibDir")))) (DoLet false false (PVar "decls") (EApp (EVar "parseLocated") (EVar "src"))) (DoLet false false (PVar "note") (EApp (EApp (EApp (EVar "nestedImportNote") (EVar "roots")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "help") (EApp (EApp (EApp (EVar "missingModuleHelp") (EVar "projectRoot")) (EVar "stdlibDir")) (EApp (EApp (EVar "importWritten") (EVar "mid")) (EVar "decls")))) (DoLet false false (PVar "hint") (EMatch (EVar "help") (arm (PCon "Some" (PVar "text")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "availableModulesHint")) (EVar "stdlibDir"))))) (DoExpr (ETuple (EVar "file") (EVar "src") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RModuleLoad")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "loadErrorMessage") (EVar "err")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString "")))) (EVar "loc"))))))
(DFunDef false "loadErrorDiag" (PWild (PVar "tsrc") (PVar "target") (PVar "le")) (EMatch (EApp (EApp (EVar "loadErrorSite") (EVar "target")) (EVar "le")) (arm (PCon "Some" (PTuple (PVar "code") (PVar "e") (PVar "file") (PVar "fsrc") (PVar "loc"))) () (ETuple (EVar "file") (EApp (EApp (EVar "optionOr") (EVar "tsrc")) (EVar "fsrc")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "code")) (EVar "e")) (EVar "loc")))) (arm (PCon "None") () (ETuple (EVar "target") (EVar "tsrc") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RModuleLoad")) (EApp (EVar "loadErrorMessage") (EVar "le"))) (EVar "None"))))))
(DTypeSig true "judgeInProject" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyCon "TextJudge"))))
(DFunDef false "judgeInProject" ((PVar "judge") (PVar "target") (PVar "path") (PVar "text")) (EBlock (DoLet false true (PVar "project") (ELam ((PVar "file")) (EApp (EApp (EVar "map") (EVar "findProjectRootOrSelf")) (EApp (EVar "entryDirectory") (EVar "file"))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "project") (EVar "path")) (EApp (EVar "project") (EVar "target"))) (EApp (EApp (EVar "judge") (EVar "path")) (EVar "text")) (EListLit)))))
(DTypeSig true "loadErrorDiags" (TyFun (TyCon "TextJudge") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))))
(DFunDef false "loadErrorDiags" ((PVar "judge") PWild PWild (PVar "target") (PCon "LoadParseFailed" (PVar "mpath") (PVar "msrc") (PVar "pe"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "judgeInProject") (EVar "judge")) (EVar "target"))) (DoExpr (ETuple (EVar "mpath") (EVar "msrc") (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EApp (EVar "own") (EVar "mpath"))) (EVar "mpath")) (EVar "msrc")) (EVar "pe"))))))
(DFunDef false "loadErrorDiags" (PWild (PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "le"))) (DoExpr (ETuple (EVar "file") (EVar "src") (EListLit (EVar "d"))))))
(DTypeSig true "sourceReadDiag" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Diag"))))
(DFunDef false "sourceReadDiag" ((PVar "target") (PCon "Some" (PVar "why"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RFileNotFound")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read file `")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (EVar "None")))
(DFunDef false "sourceReadDiag" ((PVar "target") (PCon "None")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RFileNotUtf8")) (EApp (EVar "sourceNotUtf8Message") (EVar "target"))) (EVar "None")))
(DTypeSig true "ppDiagOrBare" (TyFun (TyFun (TyCon "Diag") (TyCon "String")) (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RPackageManifest")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RTestModuleImport")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" ((PVar "render") (PVar "d")) (EApp (EVar "render") (EVar "d")))
(DTypeSig true "loadErrorText" (TyFun (TyCon "TextJudge") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "loadErrorText" ((PVar "judge") (PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "ds")) (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorDiags") (EVar "judge")) (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "le"))) (DoExpr (EApp (EApp (EApp (EVar "ppDiagsOrBare") (EVar "src")) (EVar "file")) (EVar "ds")))))
(DTypeSig true "ppDiagsOrBare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "String")))))
(DFunDef false "ppDiagsOrBare" ((PVar "src") (PVar "file") (PVar "ds")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file")))) (EVar "ds"))))
(DData Public "ProjectLoad" () ((variant "ProjectLoad" (ConNamed (field "plCache" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "plParseCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "plParse" (TyCon "ModuleParser")) (field "plFacts" (TyApp (TyCon "Option") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyTuple (TyCon "DriveInputs") (TyApp (TyCon "OrdMap") (TyCon "String"))))))) (field "plOwnership" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))) (field "plRead" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "plEntry" (TyCon "String")) (field "plRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "plRuntimeSrc" (TyCon "String")) (field "plCoreSrc" (TyCon "String"))))) ())
(DData Public "ProjectQuery" () ((variant "ProjectQuery" (ConNamed (field "pqLoad" (TyCon "ProjectLoad")) (field "pqTrust" (TyCon "QueryTrust"))))) ())
(DData Public "QueryTrust" () ((variant "TrustEvery" (ConPos)) (variant "TrustJudged" (ConPos (TyCon "String"))) (variant "TrustNamed" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClass")))) ())
(DTypeSig true "freshLoad" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ProjectLoad")))))))
(DFunDef false "freshLoad" ((PVar "read") (PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (ERecordCreate "ProjectLoad" ((fa "plCache" (EApp (EVar "Ref") (EListLit))) (fa "plParseCache" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "plParse" (EFieldAccess (EVar "sourceCheckFiles") "cfParse")) (fa "plFacts" (EVar "None")) (fa "plOwnership" (EApp (EApp (EVar "rootsOwnership") (EVar "entry")) (EVar "roots"))) (fa "plRead" (EVar "read")) (fa "plEntry" (EVar "entry")) (fa "plRoots" (EVar "roots")) (fa "plRuntimeSrc" (EVar "runtimeSrc")) (fa "plCoreSrc" (EVar "coreSrc")))))
(DTypeSig true "rootsOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "rootsOwnership" ((PVar "entry") (PVar "roots") (PVar "mods")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "Some" (PVar "stdlibDir")) () (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entry")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods")))) (arm (PCon "None") () (ETuple (EVar "False") (EListLit)))))
(DTypeSig true "openQuery" (TyFun (TyCon "ProjectLoad") (TyCon "ProjectQuery")))
(DFunDef false "openQuery" ((PVar "load")) (ERecordCreate "ProjectQuery" ((fa "pqLoad" (EVar "load")) (fa "pqTrust" (EVar "TrustEvery")))))
(DTypeSig true "checkQuery" (TyFun (TyCon "ProjectLoad") (TyFun (TyCon "String") (TyCon "ProjectQuery"))))
(DFunDef false "checkQuery" ((PVar "load") (PVar "stdlibDir")) (ERecordCreate "ProjectQuery" ((fa "pqLoad" (EVar "load")) (fa "pqTrust" (EApp (EVar "TrustJudged") (EVar "stdlibDir"))))))
(DTypeSig false "queryTrust" (TyFun (TyCon "QueryTrust") (TyFun (TyCon "ProjectLoad") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses")))))))
(DFunDef false "queryTrust" ((PCon "TrustEvery") PWild PWild) (ETuple (EVar "True") (EListLit) (EVar "noClasses")))
(DFunDef false "queryTrust" ((PCon "TrustNamed" (PVar "trusted") (PVar "cls")) PWild PWild) (ETuple (EVar "False") (EVar "trusted") (EApp (EVar "ownClasses") (EVar "cls"))))
(DFunDef false "queryTrust" ((PCon "TrustJudged" (PVar "stdlibDir")) (PVar "load") (PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EFieldAccess (EVar "load") "plEntry")) (EFieldAccess (EVar "load") "plRoots")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoExpr (ETuple (EVar "False") (EVar "trusted") (EVar "classes")))))
(DTypeSig true "analyzeProject" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "analyzeProject" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PTuple PWild (PVar "results")) (EApp (EApp (EVar "analyzeProjectFull") (EVar "exportsFor")) (EVar "query"))) (DoExpr (EVar "results"))))
(DTypeSig false "analyzeProjectFull" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "ModDiags")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "analyzeProjectFull" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PTuple (PVar "report") (PVar "results")) (EApp (EApp (EVar "analyzeProjectReport") (EVar "exportsFor")) (EVar "query"))) (DoExpr (EMatch (EVar "report") (arm (PCon "Some" (PVar "r")) () (ETuple (EFieldAccess (EVar "r") "trDiagnostics") (EVar "results"))) (arm (PCon "None") () (ETuple (EListLit) (EVar "results")))))))
(DTypeSig true "analyzeProjectReport" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyTuple (TyApp (TyCon "Option") (TyCon "TcReport")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "analyzeProjectReport" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PTuple (PVar "keyed") (PVar "results")) (EApp (EApp (EVar "analyzeProjectKeyed") (EVar "exportsFor")) (EVar "query"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EVar "fst") (EApp (EVar "fst") (EVar "k"))))) (EVar "keyed")) (EVar "results")))))
(DData Public "GraphId" () ((variant "GraphId" (ConNamed (field "giEntry" (TyCon "String")) (field "giSteps" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
(DTypeSig true "graphIdOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "GraphId")))
(DFunDef false "graphIdOf" ((PVar "mods")) (ERecordCreate "GraphId" ((fa "giEntry" (EApp (EVar "lastModId") (EVar "mods"))) (fa "giSteps" (EApp (EApp (EVar "map") (EVar "moduleStepKey")) (EVar "mods"))))))
(DTypeSig false "lastModId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))
(DFunDef false "lastModId" ((PVar "mods")) (EMatch (EApp (EVar "last") (EVar "mods")) (arm (PCon "Some" (PTuple (PVar "mid") PWild PWild)) () (EVar "mid")) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "graphIdSame" (TyFun (TyCon "GraphId") (TyFun (TyCon "GraphId") (TyCon "Bool"))))
(DFunDef false "graphIdSame" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "giEntry") (EFieldAccess (EVar "b") "giEntry")) (EApp (EApp (EVar "allList") (EVar "isSome")) (EFieldAccess (EVar "a") "giSteps"))) (EBinOp "==" (EFieldAccess (EVar "a") "giSteps") (EFieldAccess (EVar "b") "giSteps"))))
(DTypeSig true "analyzeProjectKeyed" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyTuple (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")) (TyCon "GraphId"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "analyzeProjectKeyed" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PVar "analysis") (EApp (EApp (EVar "analyzeProjectResolved") (EVar "exportsFor")) (EVar "query"))) (DoExpr (ETuple (EFieldAccess (EVar "analysis") "paKeyed") (EFieldAccess (EVar "analysis") "paDiags")))))
(DData Public "ProjectAnalysis" () ((variant "ProjectAnalysis" (ConNamed (field "paKeyed" (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")) (TyCon "GraphId")))) (field "paResolved" (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))) (field "paDrive" (TyApp (TyCon "Option") (TyCon "CheckDrive"))) (field "paDiags" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))) ())
(DTypeSig true "analyzeProjectResolved" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyCon "ProjectAnalysis")))))
(DFunDef false "analyzeProjectResolved" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PVar "load") (EFieldAccess (EVar "query") "pqLoad")) (DoLet false false (PVar "staleRef") (EApp (EVar "newStale") (ELit LUnit))) (DoLet false false (PVar "wread") (EApp (EApp (EVar "wrappedReadFor") (EVar "load")) (EVar "staleRef"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "projectKeyedFromLoad") (EVar "exportsFor")) (EVar "query")) (EVar "staleRef")) (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedNotesE") (EFieldAccess (EVar "load") "plParse")) (EFieldAccess (EVar "load") "plParseCache")) (EVar "wread")) (EFieldAccess (EVar "load") "plEntry")) (EFieldAccess (EVar "load") "plRoots"))))))
(DData Public "SourcesAnalysis" () ((variant "SourcesAnalysis" (ConNamed (field "saKeyed" (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")) (TyCon "GraphId")))) (field "saDrive" (TyApp (TyCon "Option") (TyCon "CheckDrive"))) (field "saDiags" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "saSources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "saJudged" (TyCon "GraphJudged"))))) ())
(DTypeSig true "analyzeProjectKeyedSources" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyCon "SourcesAnalysis")))))
(DFunDef false "analyzeProjectKeyedSources" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PTuple (PVar "loaded") (PVar "analysis")) (EApp (EApp (EVar "keyedLoad") (EVar "exportsFor")) (EVar "query"))) (DoExpr (ERecordCreate "SourcesAnalysis" ((fa "saKeyed" (EFieldAccess (EVar "analysis") "paKeyed")) (fa "saDrive" (EFieldAccess (EVar "analysis") "paDrive")) (fa "saDiags" (EFieldAccess (EVar "analysis") "paDiags")) (fa "saSources" (EFieldAccess (EVar "loaded") "jlSources")) (fa "saJudged" (EFieldAccess (EVar "loaded") "jlJudged")))))))
(DTypeSig false "keyedLoad" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyTuple (TyCon "JudgedLoad") (TyCon "ProjectAnalysis"))))))
(DFunDef false "keyedLoad" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PVar "load") (EFieldAccess (EVar "query") "pqLoad")) (DoLet false false (PVar "staleRef") (EApp (EVar "newStale") (ELit LUnit))) (DoLet false false (PVar "wread") (EApp (EApp (EVar "wrappedReadFor") (EVar "load")) (EVar "staleRef"))) (DoLet false false (PVar "loaded") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesJudgedE") (EFieldAccess (EVar "load") "plParse")) (EFieldAccess (EVar "load") "plParseCache")) (EVar "wread")) (EFieldAccess (EVar "load") "plEntry")) (EFieldAccess (EVar "load") "plRoots"))) (DoExpr (ETuple (EVar "loaded") (EApp (EApp (EApp (EApp (EVar "projectKeyedFromLoad") (EVar "exportsFor")) (EVar "query")) (EVar "staleRef")) (EFieldAccess (EVar "loaded") "jlResult"))))))
(DTypeSig false "projectKeyedFromLoad" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyEffect ("IO") (Some "e") (TyCon "ProjectAnalysis")))))))
(DFunDef false "projectKeyedFromLoad" ((PVar "_exportsFor") (PVar "_query") (PVar "staleRef") (PCon "Err" (PCon "LoadParseFailed" (PVar "mpath") (PVar "msrc") (PVar "pe")))) (EApp (EVar "failedAnalysis") (EApp (EApp (EVar "appendStale") (EVar "staleRef")) (EListLit (ETuple (EVar "mpath") (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "mpath")) (EVar "msrc")) (EVar "pe")))))))
(DFunDef false "projectKeyedFromLoad" ((PVar "_exportsFor") (PVar "query") (PVar "staleRef") (PCon "Err" (PVar "le"))) (EBlock (DoLet false false (PVar "load") (EFieldAccess (EVar "query") "pqLoad")) (DoLet false false (PVar "entrySrc") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "load") "plEntry")) (EUnOp "!" (EFieldAccess (EVar "load") "plCache"))))) (DoLet false false (PTuple (PVar "file") PWild (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "last") (EFieldAccess (EVar "load") "plRoots"))) (EVar "entrySrc")) (EFieldAccess (EVar "load") "plEntry")) (EVar "le"))) (DoExpr (EApp (EVar "failedAnalysis") (EApp (EApp (EVar "appendStale") (EVar "staleRef")) (EListLit (ETuple (EVar "file") (EListLit (EVar "d")))))))))
(DFunDef false "projectKeyedFromLoad" ((PVar "exportsFor") (PVar "query") (PVar "staleRef") (PCon "Ok" (PTuple (PVar "mods") (PVar "notes")))) (EBlock (DoLet false false (PVar "load") (EFieldAccess (EVar "query") "pqLoad")) (DoLet false false (PVar "roots") (EFieldAccess (EVar "load") "plRoots")) (DoLet false false (PTuple (PVar "allowInternal") (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EVar "queryTrust") (EFieldAccess (EVar "query") "pqTrust")) (EVar "load")) (EVar "mods"))) (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EFieldAccess (EVar "load") "plEntry")) (EVar "roots"))) (DoLet false false (PTuple (PVar "inputs") (PVar "steps")) (EMatch (EFieldAccess (EVar "load") "plFacts") (arm (PCon "None") () (ETuple (EApp (EApp (EVar "ownedInputs") (EVar "load")) (EVar "mods")) (EVar "RecordSteps"))) (arm (PCon "Some" (PVar "prepare")) () (EBlock (DoLet false false (PTuple (PVar "config") (PVar "files")) (EApp (EVar "prepare") (EVar "mods"))) (DoExpr (ETuple (EVar "config") (EApp (EVar "RecordFiles") (EVar "files")))))))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EVar "exportsFor")) (EApp (EApp (EVar "keptResolved") (EVar "steps")) (EVar "chainKey"))) (ERecordCreate "FrontInput" ((fa "fiInputs" (ERecordUpdate (EVar "inputs") ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods")))))) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EFieldAccess (EVar "load") "plRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EVar "load") "plCoreSrc")) (fa "fiPolicy" (EApp (EApp (EVar "DriveUnblocked") (EVar "chainKey")) (EVar "steps"))) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoExpr (ERecordCreate "ProjectAnalysis" ((fa "paKeyed" (EApp (EVar "Some") (ETuple (ETuple (EFieldAccess (EVar "front") "foReport") (EFieldAccess (EVar "front") "foOutputs")) (EApp (EVar "graphIdOf") (EVar "mods"))))) (fa "paResolved" (EFieldAccess (EVar "front") "foDriven")) (fa "paDrive" (EApp (EApp (EVar "map") (ELam ((PVar "resolved")) (EApp (EApp (EApp (EApp (EApp (EVar "checkDriveOf") (EApp (EVar "omKeys") (EFieldAccess (EVar "inputs") "diStdlibOwned"))) (EVar "mods")) (EVar "resolved")) (EFieldAccess (EVar "front") "foReport")) (EFieldAccess (EVar "front") "foOutputs")))) (EFieldAccess (EVar "front") "foDriven"))) (fa "paDiags" (EApp (EApp (EVar "appendStale") (EVar "staleRef")) (EApp (EApp (EVar "withOverrideNotes") (EVar "notes")) (EFieldAccess (EVar "front") "foDiags")))))))))
(DTypeSig false "ownedInputs" (TyFun (TyCon "ProjectLoad") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "DriveInputs")))))
(DFunDef false "ownedInputs" ((PVar "load") (PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "owned")) (EApp (EFieldAccess (EVar "load") "plOwnership") (EVar "mods"))) (DoExpr (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flat")) (EVar "owned")))))
(DTypeSig false "failedAnalysis" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "ProjectAnalysis")))
(DFunDef false "failedAnalysis" ((PVar "diags")) (ERecordCreate "ProjectAnalysis" ((fa "paKeyed" (EVar "None")) (fa "paResolved" (EVar "None")) (fa "paDrive" (EVar "None")) (fa "paDiags" (EVar "diags")))))
(DTypeSig false "overrideDiag" (TyFun (TyCon "OverrideNote") (TyCon "Diag")))
(DFunDef false "overrideDiag" ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WPackageOverride")) (EFieldAccess (EVar "n") "onText")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EFieldAccess (EVar "n") "onFile")) (EFieldAccess (EVar "n") "onLine")) (ELit (LInt 0))) (EFieldAccess (EVar "n") "onLine")) (ELit (LInt 0))))))
(DTypeSig true "withOverrideNotes" (TyFun (TyApp (TyCon "List") (TyCon "OverrideNote")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "withOverrideNotes" ((PVar "notes") (PVar "buckets")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "pushDiags") (EFieldAccess (EVar "n") "onFile")) (EListLit (EApp (EVar "overrideDiag") (EVar "n")))) (EVar "acc")))) (EVar "buckets")) (EVar "notes")))
(DTypeSig true "cjWithOverrideNotes" (TyFun (TyApp (TyCon "List") (TyCon "OverrideNote")) (TyFun (TyCon "CheckJson") (TyCon "CheckJson"))))
(DFunDef false "cjWithOverrideNotes" ((PVar "notes") (PCon "CjParts" (PVar "key") (PVar "triples"))) (EApp (EApp (EVar "CjParts") (EVar "key")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EVar "addNoteTriple") (EVar "n")) (EVar "acc")))) (EVar "triples")) (EVar "notes"))))
(DFunDef false "cjWithOverrideNotes" (PWild (PVar "cj")) (EVar "cj"))
(DTypeSig false "addNoteTriple" (TyFun (TyCon "OverrideNote") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "addNoteTriple" ((PVar "n") (PVar "triples")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "f") PWild PWild)) (EBinOp "==" (EVar "f") (EFieldAccess (EVar "n") "onFile")))) (EVar "triples")) (EApp (EApp (EApp (EVar "cjFoldIntoFile") (EFieldAccess (EVar "n") "onFile")) (EListLit (EApp (EVar "overrideDiag") (EVar "n")))) (EVar "triples")) (EBinOp "++" (EVar "triples") (EListLit (ETuple (EFieldAccess (EVar "n") "onFile") (ELit (LString "")) (EListLit (EApp (EVar "overrideDiag") (EVar "n"))))))))
(DTypeSig true "emitOverrideNotes" (TyFun (TyApp (TyCon "List") (TyCon "OverrideNote")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitOverrideNotes" ((PVar "notes")) (EApp (EApp (EVar "each") (ELam ((PVar "n")) (EApp (EVar "ePutStrLn") (EFieldAccess (EVar "n") "onText")))) (EVar "notes")))
(DTypeSig false "bucketsResolveRejected" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Bool")))
(DFunDef false "bucketsResolveRejected" ((PVar "buckets")) (EApp (EApp (EVar "anyList") (ELam ((PVar "b")) (EApp (EVar "resolveRejected") (EApp (EVar "snd") (EVar "b"))))) (EVar "buckets")))
(DTypeSig true "projectEntrySchemes" (TyFun (TyCon "ProjectLoad") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))
(DFunDef false "projectEntrySchemes" ((PVar "load")) (EApp (EApp (EVar "map") (ELam ((PVar "pa")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "p"))) (ETuple (EVar "n") (EApp (EApp (EVar "pubSchemeIn") (EFieldAccess (EVar "pa") "paTypeScope")) (EVar "p"))))) (EApp (EVar "publishedEntrySchemes") (EFieldAccess (EVar "pa") "paSchemes"))))) (EApp (EVar "projectEntryAnalysis") (EVar "load"))))
(DTypeSig false "projectEntryAnalysis" (TyFun (TyCon "ProjectLoad") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartialAnalysis")))))
(DFunDef false "projectEntryAnalysis" ((PVar "load")) (EApp (EApp (EApp (EVar "projectEntryAnalysisOr") (EVar "noStdlibExports")) (ELam (PWild) (EVar "None"))) (EVar "load")))
(DTypeSig true "projectEntryAnalysisOr" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyFun (TyCon "GraphId") (TyApp (TyCon "Option") (TyCon "PartialAnalysis"))) (TyFun (TyCon "ProjectLoad") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartialAnalysis")))))))
(DFunDef false "projectEntryAnalysisOr" ((PVar "exportsFor") (PVar "kept") (PVar "load")) (EBlock (DoLet false false (PVar "roots") (EFieldAccess (EVar "load") "plRoots")) (DoLet false false (PVar "staleRef") (EApp (EVar "newStale") (ELit LUnit))) (DoLet false false (PVar "wread") (EApp (EApp (EVar "wrappedReadFor") (EVar "load")) (EVar "staleRef"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedNotesE") (EFieldAccess (EVar "load") "plParse")) (EFieldAccess (EVar "load") "plParseCache")) (EVar "wread")) (EFieldAccess (EVar "load") "plEntry")) (EVar "roots")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EMatch (EApp (EVar "kept") (EApp (EVar "graphIdOf") (EVar "mods"))) (arm (PCon "Some" (PVar "pa")) () (EApp (EVar "Some") (EVar "pa"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "sibling") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "internalFrontWalk") (EVar "sibling")) (EFieldAccess (EVar "load") "plRuntimeSrc")) (EFieldAccess (EVar "load") "plCoreSrc"))) (DoLet false false (PTuple PWild (PVar "resolved")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "servedResolve") (EVar "exportsFor")) (EVar "walk")) (EApp (EApp (EVar "chainKeyOf") (EFieldAccess (EVar "load") "plEntry")) (EVar "roots"))) (EVar "noLibraryTrees")) (EVar "mods")) (EApp (EVar "desugarGraph") (EVar "mods")))) (DoLet false false (PTuple (PVar "inputs") (PVar "files")) (EMatch (EFieldAccess (EVar "load") "plFacts") (arm (PCon "None") () (ETuple (EApp (EApp (EVar "ownedInputs") (EVar "load")) (EVar "mods")) (EVar "omEmpty"))) (arm (PCon "Some" (PVar "prepare")) () (EApp (EVar "prepare") (EVar "mods"))))) (DoLet false false (PVar "config") (ERecordUpdate (EVar "inputs") ((fa "diSibling" (EVar "sibling"))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "files")) (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EVar "checkModulesPartialK") (EVar "config")) (EVar "resolved"))) (EBlock (DoLet false false (PTuple (PVar "report") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChainReport") (EApp (EVar "RecordFiles") (EVar "files"))) (EVar "config")) (EVar "False")) (EApp (EApp (EVar "chainKeyOf") (EFieldAccess (EVar "load") "plEntry")) (EVar "roots"))) (EVar "mods")) (EVar "resolved"))) (DoExpr (EApp (EVar "Some") (EFieldAccess (EVar "report") "trPartial"))))))))))))))
(DTypeSig false "newStale" (TyFun (TyCon "Unit") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "newStale" (PWild) (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "midPath" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyCon "String")))
(DFunDef false "midPath" ((PTuple PWild (PVar "p") PWild)) (EVar "p"))
(DTypeSig true "seedAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "seedAll" ((PList) (PVar "buckets")) (EVar "buckets"))
(DFunDef false "seedAll" ((PCons (PVar "f") (PVar "fs")) (PVar "buckets")) (EApp (EApp (EVar "seedAll") (EVar "fs")) (EApp (EApp (EVar "seedBucket") (EVar "f")) (EVar "buckets"))))
(DTypeSig false "appendStale" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "appendStale" ((PVar "staleRef") (PVar "buckets")) (EApp (EApp (EVar "foldStale") (EUnOp "!" (EVar "staleRef"))) (EVar "buckets")))
(DTypeSig false "foldStale" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "foldStale" ((PList) (PVar "buckets")) (EVar "buckets"))
(DFunDef false "foldStale" ((PCons (PTuple (PVar "path") (PVar "d")) (PVar "rest")) (PVar "buckets")) (EApp (EApp (EVar "foldStale") (EVar "rest")) (EApp (EApp (EApp (EVar "pushDiag") (EVar "path")) (EVar "d")) (EApp (EApp (EVar "seedBucket") (EVar "path")) (EVar "buckets")))))
(DTypeSig false "resolvePass" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ResolveWalk") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyCon "LibraryTrees") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyApp (TyCon "List") (TyCon "ResolvedModule")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "ResolvedModule")))))))))))))))
(DFunDef false "resolvePass" ((PVar "exportsFor") (PVar "walk") (PVar "subjectOf") (PVar "trees") (PVar "served")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList) (PVar "buckets") (PVar "done")) (ETuple (EVar "buckets") (EApp (EVar "reverseL") (EVar "done")))) (clause ((PVar "known") (PVar "ids") (PCons (PAs "m" (PTuple (PVar "mid") (PVar "path") (PVar "desugared"))) (PVar "rest")) (PVar "buckets") (PVar "done")) (EBlock (DoLet false false (PVar "trusted") (EApp (EApp (EApp (EVar "moduleTrusted") (EFieldAccess (EVar "walk") "rwAllowInternal")) (EFieldAccess (EVar "walk") "rwTrusted")) (EVar "mid"))) (DoLet false false (PVar "subject") (EApp (EVar "subjectOf") (EVar "mid"))) (DoLet false false (PVar "checked") (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "trees") "ltChecked")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "rest"))))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EVar "joinNl") (EListLit (EVar "k") (EApp (EVar "boolKey") (EVar "trusted")) (EApp (EVar "classKey") (EApp (EApp (EVar "moduleClass") (EFieldAccess (EVar "walk") "rwClasses")) (EVar "mid"))) (EApp (EVar "boolKey") (EBinOp "==" (EApp (EVar "omSize") (EVar "known")) (ELit (LInt 0)))) (EApp (EVar "boolKey") (EApp (EVar "isSome") (EVar "subject"))) (EApp (EApp (EVar "treeKey") (EVar "trees")) (EVar "checked")))))) (EVar "served"))) (DoLet false false (PTuple (PVar "diags") (PVar "resolved") (PVar "ident")) (EApp (EApp (EApp (EApp (EApp (EVar "servedPass") (EVar "resolveSlot")) (EVar "graph")) (EVar "ids")) (EVar "m")) (ELam (PWild) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolveGraphModule") (EVar "checked")) (EVar "walk")) (EVar "subject")) (EVar "known")) (EVar "mid")) (EVar "desugared"))) (DoExpr (ETuple (EApp (EApp (EVar "resolveErrorDiags") (EVar "exportsFor")) (EApp (EVar "resolvedModuleErrors") (EVar "r"))) (EVar "r"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "option") (EVar "known")) (ELam ((PVar "exp")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "exp") "modId")) (EVar "exp")) (EVar "known")))) (EApp (EVar "resolvedExports") (EVar "resolved")))) (EApp (EApp (EApp (EVar "withIdentity") (EVar "mid")) (EVar "ident")) (EVar "ids"))) (EVar "rest")) (EApp (EApp (EApp (EVar "pushDiags") (EVar "path")) (EVar "diags")) (EVar "buckets"))) (EBinOp "::" (EVar "resolved") (EVar "done")))))))) (EVar "go")))
(DData Private "LibraryTrees" () ((variant "LibraryTrees" (ConNamed (field "ltChecked" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ltHeaded" (TyCon "Bool"))))) ())
(DTypeSig false "noLibraryTrees" (TyCon "LibraryTrees"))
(DFunDef false "noLibraryTrees" () (ERecordCreate "LibraryTrees" ((fa "ltChecked" (EVar "omEmpty")) (fa "ltHeaded" (EVar "False")))))
(DTypeSig false "treeKey" (TyFun (TyCon "LibraryTrees") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "treeKey" ((PVar "trees") (PVar "checked")) (EIf (EApp (EVar "not") (EVar "checked")) (ELit (LString "full")) (EIf (EFieldAccess (EVar "trees") "ltHeaded") (ELit (LString "heads")) (EIf (EVar "otherwise") (ELit (LString "file")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "resolveErrorDiags" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "resolveErrorDiags" ((PVar "exportsFor") (PVar "errs")) (EApp (EApp (EVar "map") (EVar "diagOfResError")) (EApp (EApp (EVar "hintResErrors") (EVar "exportsFor")) (EVar "errs"))))
(DTypeSig false "resolvedBucketsOf" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "resolvedBucketsOf" ((PVar "exportsFor") (PVar "mods") (PVar "resolved")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "buckets") (PTuple (PVar "path") (PVar "errs"))) (EApp (EApp (EApp (EVar "pushDiags") (EVar "path")) (EApp (EApp (EVar "resolveErrorDiags") (EVar "exportsFor")) (EVar "errs"))) (EVar "buckets")))) (EApp (EApp (EVar "seedAll") (EApp (EApp (EVar "map") (EVar "midPath")) (EVar "mods"))) (EListLit))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EVar "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "resolved"))))
(DTypeSig false "withIdentity" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "withIdentity" ((PVar "mid") (PVar "ident") (PVar "ids")) (EApp (EApp (EApp (EVar "option") (EVar "ids")) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "i")) (EVar "ids")))) (EVar "ident")))
(DTypeSig false "boolKey" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "boolKey" ((PCon "True")) (ELit (LString "T")))
(DFunDef false "boolKey" ((PCon "False")) (ELit (LString "F")))
(DTypeSig false "classKey" (TyFun (TyCon "TrustClass") (TyCon "String")))
(DFunDef false "classKey" ((PCon "TrustOwnProject")) (ELit (LString "own")))
(DFunDef false "classKey" ((PCon "TrustDependency")) (ELit (LString "dep")))
(DFunDef false "classKey" ((PCon "TrustNoProject")) (ELit (LString "none")))
(DFunDef false "classKey" ((PCon "TrustWorkingDirectory")) (ELit (LString "cwd")))
(DFunDef false "classKey" ((PCon "TrustNoFile")) (ELit (LString "text")))
(DFunDef false "classKey" ((PCon "TrustHeld")) (ELit (LString "held")))
(DTypeSig false "typecheckPassReport" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))))))
(DFunDef false "typecheckPassReport" ((PVar "steps") (PVar "inputs") (PVar "carried") (PVar "chainKey") (PVar "mods") (PVar "resolved") (PVar "buckets")) (EBlock (DoLet false false (PVar "coreP") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "preludeKey") (EApp (EVar "resolvedPreludeKey") (EVar "resolved"))) (DoLet false false (PVar "modPairs") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PVar "blocked") (EApp (EApp (EApp (EVar "resolveBlockedMods") (EVar "buckets")) (EVar "omEmpty")) (EVar "mods"))) (DoLet false false (PVar "checkedMods") (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "mid") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "blocked"))))) (EVar "mods"))) (DoLet false false (PVar "checkedResolved") (EApp (EApp (EVar "restrictResolved") (EApp (EApp (EVar "map") (EVar "modIdOf")) (EVar "checkedMods"))) (EVar "resolved"))) (DoLet false false (PVar "rejected") (EApp (EVar "bucketsResolveRejected") (EVar "buckets"))) (DoLet false false (PVar "valueMain") (EBinOp "&&" (EApp (EVar "not") (EVar "rejected")) (EApp (EApp (EVar "valueMainCandidate") (EVar "coreP")) (EVar "modPairs")))) (DoLet false false (PVar "seeded") (EMatch (EVar "steps") (arm (PCon "RecordSteps") () (EApp (EVar "Some") (EVar "omEmpty"))) (arm (PCon "RecordFiles" (PVar "files")) () (EApp (EVar "Some") (EVar "files"))) (arm (PCon "StoreSteps" PWild PWild PWild) () (EVar "None")) (arm (PCon "NoSteps") () (EVar "None")))) (DoLet false false (PVar "keyedApart") (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "m"))) (EVar "blocked")) (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmpty") (EApp (EVar "moduleRows") (EVar "m"))) (EApp (EVar "isEmpty") (EApp (EApp (EVar "interfaceRows") (EApp (EVar "fst") (EVar "m"))) (EApp (EVar "snd") (EVar "m"))))))))) (EVar "modPairs"))) (DoLet false false (PTuple (PVar "driven") (PVar "outputs")) (EMatch (EVar "seeded") (arm (PCon "Some" (PVar "files")) ((GBool (EVar "keyedApart"))) (EBlock (DoExpr (EApp (EApp (EVar "narrowInterfaces") (EVar "steps")) (EVar "mods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkModulesChainReportFor") (EVar "inputs")) (EVar "valueMain")) (EVar "chainKey")) (EApp (EApp (EApp (EVar "ServingWithin") (EApp (EApp (EVar "map") (EVar "moduleStepKey")) (EVar "checkedMods"))) (EVar "files")) (EApp (EApp (EVar "map") (EVar "modIdOf")) (EVar "mods")))) (EVar "checkedResolved"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChainReport") (EVar "steps")) (EVar "inputs")) (EVar "valueMain")) (EVar "chainKey")) (EVar "checkedMods")) (EVar "checkedResolved"))))) (DoLet false false (PVar "report") (EIf (EVar "rejected") (ERecordUpdate (EVar "driven") ((fa "trChecked" (EVar "None")))) (EVar "driven"))) (DoExpr (ETuple (EVar "report") (EVar "outputs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typecheckDiagsFold") (EVar "outputs")) (EFieldAccess (EVar "inputs") "diSibling")) (EApp (EApp (EApp (EVar "ServedWarnings") (EApp (EApp (EApp (EVar "option") (EVar "CompleteWarnings")) (EVar "CachedWarnings")) (EApp (EApp (EApp (EVar "foldServeKey") (EVar "steps")) (EVar "preludeKey")) (EVar "chainKey")))) (EVar "carried")) (EVar "omEmpty"))) (EVar "resolved")) (EVar "mods")) (EVar "modPairs")) (EApp (EApp (EVar "map") (EVar "dropModSchemes")) (EFieldAccess (EVar "report") "trDiagnostics"))) (EVar "buckets"))))))
(DTypeSig false "checkChainReport" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")))))))))
(DFunDef false "checkChainReport" ((PVar "steps") (PVar "inputs") (PVar "valueMain") (PVar "chainKey") (PVar "mods") (PVar "resolved")) (EBlock (DoExpr (EApp (EApp (EVar "narrowInterfaces") (EVar "steps")) (EVar "mods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkModulesChainReportFor") (EVar "inputs")) (EVar "valueMain")) (EVar "chainKey")) (EApp (EApp (EApp (EVar "stepKeysFor") (EVar "steps")) (EFieldAccess (EVar "inputs") "diStdlibOwned")) (EVar "mods"))) (EVar "resolved")))))
(DTypeSig false "narrowInterfaces" (TyFun (TyCon "ChainSteps") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "Unit"))))
(DFunDef false "narrowInterfaces" ((PCon "NoSteps") PWild) (ELit LUnit))
(DFunDef false "narrowInterfaces" (PWild (PVar "mods")) (EApp (EVar "retainModuleInterfaces") (EApp (EApp (EVar "map") (EVar "modIdOf")) (EVar "mods"))))
(DTypeSig false "modIdOf" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyCon "String")))
(DFunDef false "modIdOf" ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))
(DTypeSig false "stepKeysFor" (TyFun (TyCon "ChainSteps") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "StepKeys")))))
(DFunDef false "stepKeysFor" ((PCon "RecordSteps") PWild (PVar "mods")) (EApp (EVar "Recording") (EApp (EApp (EVar "map") (EVar "moduleStepKey")) (EVar "mods"))))
(DFunDef false "stepKeysFor" ((PCon "RecordFiles" (PVar "files")) PWild (PVar "mods")) (EApp (EApp (EVar "RecordingWithFiles") (EApp (EApp (EVar "map") (EVar "moduleStepKey")) (EVar "mods"))) (EVar "files")))
(DFunDef false "stepKeysFor" ((PCon "StoreSteps" (PVar "seeded") (PVar "content") (PVar "expected")) PWild (PVar "mods")) (EApp (EApp (EApp (EApp (EVar "RecordingForFiles") (EApp (EApp (EVar "map") (EVar "moduleStepKey")) (EVar "mods"))) (EVar "seeded")) (EVar "content")) (EVar "expected")))
(DFunDef false "stepKeysFor" ((PCon "NoSteps") (PVar "owned") (PVar "mods")) (EApp (EVar "ReadOnly") (EApp (EApp (EVar "fileStepKeys") (EVar "owned")) (EVar "mods"))))
(DTypeSig false "fileStepKeys" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "fileStepKeys" ((PVar "owned")) (EApp (EVar "map") (ELam ((PVar "m")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "modIdOf") (EVar "m"))) (EVar "owned")) (EApp (EVar "moduleStepKey") (EVar "m")) (EVar "None")))))
(DTypeSig true "servingKeys" (TyFun (TyCon "FrontDriveIn") (TyApp (TyCon "Option") (TyCon "StepKeys"))))
(DFunDef false "servingKeys" ((PVar "d")) (EMatch (EFieldAccess (EVar "d") "fdMods") (arm (PList) () (EVar "None")) (arm (PVar "mods") () (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EApp (EApp (EVar "stepKeysFor") (EVar "NoSteps")) (EFieldAccess (EFieldAccess (EVar "d") "fdInputs") "diStdlibOwned")) (EVar "mods")))) (EApp (EVar "resolvedPreludeKey") (EFieldAccess (EVar "d") "fdResolved"))))))
(DTypeSig true "servingTreeKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FrontDriveIn") (TyApp (TyCon "Option") (TyCon "StepKeys")))))
(DFunDef false "servingTreeKeys" ((PVar "seeded") (PVar "d")) (EApp (EApp (EApp (EVar "savedTreeKeys") (EVar "seeded")) (EFieldAccess (EVar "d") "fdMods")) (EFieldAccess (EVar "d") "fdResolved")))
(DTypeSig true "savedTreeKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "Option") (TyCon "StepKeys"))))))
(DFunDef false "savedTreeKeys" ((PList) PWild PWild) (EVar "None"))
(DFunDef false "savedTreeKeys" ((PVar "seeded") (PVar "mods") (PVar "resolved")) (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "ReadOnlyTrees") (EApp (EApp (EVar "fileStepKeys") (EApp (EApp (EVar "omFromNames") (EVar "seeded")) (EVar "omEmpty"))) (EVar "mods"))))) (EApp (EVar "resolvedPreludeKey") (EVar "resolved"))))
(DData Private "GraphWarnings" () ((variant "CompleteWarnings" (ConPos)) (variant "CachedWarnings" (ConPos (TyCon "String"))) (variant "ServedWarnings" (ConPos (TyCon "GraphWarnings") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))))) ())
(DTypeSig false "typecheckDiagsFold" (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "GraphWarnings") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))))))
(DFunDef false "typecheckDiagsFold" ((PVar "outputs") (PVar "sibling") (PVar "allWarnings") (PVar "resolved") (PVar "mods") (PVar "modPairs") (PVar "tcByMid") (PVar "buckets")) (EBlock (DoLet false false (PVar "seeded") (EApp (EApp (EVar "restrictedPairs") (EFieldAccess (EVar "outputs") "doServed")) (EFieldAccess (EVar "outputs") "doCarried"))) (DoLet false false (PTuple (PVar "warnings") (PVar "carried")) (EMatch (EVar "allWarnings") (arm (PCon "ServedWarnings" (PVar "base") (PVar "rows") (PVar "stored")) () (ETuple (EVar "base") (EApp (EApp (EVar "omFromPairs") (EBinOp "++" (EApp (EApp (EVar "restrictedPairs") (EFieldAccess (EVar "outputs") "doServed")) (EVar "stored")) (EVar "seeded"))) (EVar "rows")))) (arm PWild () (ETuple (EVar "allWarnings") (EApp (EApp (EVar "omFromPairs") (EVar "seeded")) (EVar "omEmpty")))))) (DoLet false false (PVar "served") (EMatch (EVar "warnings") (arm (PCon "CachedWarnings" (PVar "key")) () (EApp (EVar "Some") (EVar "key"))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "coreP") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "preludeDecls") (EBinOp "++" (EApp (EVar "resolvedRuntime") (EVar "resolved")) (EVar "coreP"))) (DoLet false false (PVar "desugaredPool") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "modPairs"))) (EVar "omEmpty"))) (DoLet false false (PVar "passes") (ERecordCreate "RawPasses" ((fa "rpCarried" (EVar "carried")) (fa "rpCoreExports" (EApp (EVar "coreExports") (EVar "coreP"))) (fa "rpExports" (EApp (EVar "resolvedExportTable") (EVar "resolved"))) (fa "rpSubjectOf" (EApp (EApp (EVar "importerSubject") (EVar "sibling")) (EVar "modPairs"))) (fa "rpPool" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "rawPairOf")) (EVar "mods"))) (EVar "omEmpty"))) (fa "rpPrelude" (EVar "preludeDecls")) (fa "rpShadowPool" (EApp (EVar "preludeStandaloneSet") (EVar "preludeDecls"))) (fa "rpShadowGraph" (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "preludeDecls")) (EVar "modPairs"))) (fa "rpOutputs" (EVar "outputs")) (fa "rpDesugared" (EVar "desugaredPool")) (fa "rpTc" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "tcByMid"))) (EVar "omEmpty"))) (fa "rpResErrors" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "resolvedErrorsByModule") (EVar "resolved"))) (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "foldModuleTc") (EVar "passes")) (EApp (EApp (EApp (EVar "option") (EVar "None")) (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "foldGraphPart") (EVar "k")) (EVar "outputs")) (EVar "mods")) (EApp (EVar "listLen") (EVar "modPairs"))) (EVar "desugaredPool")))) (EVar "served"))) (EVar "omEmpty")) (EVar "omEmpty")) (EVar "mods")) (EVar "buckets")))))
(DData Private "RawPasses" () ((variant "RawPasses" (ConNamed (field "rpCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "rpCoreExports" (TyCon "ModuleExports")) (field "rpExports" (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))) (field "rpSubjectOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))) (field "rpPool" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (field "rpPrelude" (TyApp (TyCon "List") (TyCon "Decl"))) (field "rpShadowPool" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rpShadowGraph" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "rpOutputs" (TyCon "DriveOutputs")) (field "rpDesugared" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (field "rpTc" (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (field "rpResErrors" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ResError"))))))) ())
(DTypeSig false "foldServeKey" (TyFun (TyCon "ChainSteps") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "foldServeKey" ((PCon "NoSteps") PWild PWild) (EVar "None"))
(DFunDef false "foldServeKey" ((PCon "StoreSteps" PWild PWild PWild) PWild PWild) (EVar "None"))
(DFunDef false "foldServeKey" (PWild (PCon "Some" (PTuple (PVar "rk") (PVar "ck"))) (PVar "chainKey")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "chainFullKey") (EVar "rk")) (EVar "ck")) (EVar "chainKey"))))
(DFunDef false "foldServeKey" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "resolvedBuckets" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "String") (TyFun (TyCon "LibraryTrees") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "ResolvedProgram"))))))))))
(DFunDef false "resolvedBuckets" ((PVar "exportsFor") (PVar "walk") (PVar "chainKey") (PVar "trees") (PVar "mods") (PVar "modPairs")) (EBlock (DoExpr (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "walk") "rwPreludeKey")) (EApp (EVar "retainPassEntries") (EApp (EApp (EVar "map") (EVar "modIdOf")) (EVar "mods"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "servedResolve") (EVar "exportsFor")) (EVar "walk")) (EVar "chainKey")) (EVar "trees")) (EVar "mods")) (EVar "modPairs")))))
(DTypeSig false "servedResolve" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "String") (TyFun (TyCon "LibraryTrees") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "ResolvedProgram"))))))))))
(DFunDef false "servedResolve" ((PVar "exportsFor") (PVar "walk") (PVar "chainKey") (PVar "trees") (PVar "mods") (PVar "modPairs")) (EBlock (DoLet false false (PTuple (PVar "buckets") (PVar "resolved")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolvePass") (EVar "exportsFor")) (EVar "walk")) (EApp (EApp (EVar "importerSubject") (EFieldAccess (EVar "walk") "rwSibling")) (EVar "modPairs"))) (EVar "trees")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "rk") (PVar "ck"))) (EApp (EApp (EApp (EVar "chainFullKey") (EVar "rk")) (EVar "ck")) (EVar "chainKey")))) (EFieldAccess (EVar "walk") "rwPreludeKey"))) (EVar "omEmpty")) (EVar "omEmpty")) (EApp (EApp (EVar "desugaredTriples") (EVar "mods")) (EVar "modPairs"))) (EApp (EApp (EVar "seedAll") (EApp (EApp (EVar "map") (EVar "midPath")) (EVar "mods"))) (EListLit))) (EListLit))) (DoExpr (ETuple (EVar "buckets") (EApp (EApp (EVar "assembleResolved") (EVar "walk")) (EVar "resolved"))))))
(DTypeSig false "desugaredTriples" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "desugaredTriples" ((PCons (PTuple (PVar "mid") (PVar "path") PWild) (PVar "ms")) (PCons (PTuple PWild (PVar "decls")) (PVar "ps"))) (EBinOp "::" (ETuple (EVar "mid") (EVar "path") (EVar "decls")) (EApp (EApp (EVar "desugaredTriples") (EVar "ms")) (EVar "ps"))))
(DFunDef false "desugaredTriples" (PWild PWild) (EListLit))
(DTypeSig true "desugaredModPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "desugaredModPairs" ((PVar "mods")) (EApp (EVar "desugarGraph") (EVar "mods")))
(DTypeSig false "rawPairOf" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rawPairOf" ((PTuple (PVar "mid") PWild (PVar "prog"))) (ETuple (EVar "mid") (EVar "prog")))
(DTypeSig true "midToDesugaredPair" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "midToDesugaredPair" ((PTuple (PVar "mid") (PVar "path") (PVar "prog"))) (ETuple (EVar "mid") (EApp (EApp (EApp (EVar "desugarModule") (EVar "mid")) (EVar "path")) (EVar "prog"))))
(DTypeSig true "chainKeyOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "chainKeyOf" ((PVar "entry") (PVar "roots")) (EApp (EVar "joinNl") (EBinOp "::" (EVar "entry") (EVar "roots"))))
(DTypeSig false "moduleStepKey" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "moduleStepKey" ((PTuple (PVar "mid") (PVar "path") PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (EApp (EApp (EApp (EVar "moduleSourceKey") (EVar "mid")) (EVar "path")) (EVar "src")))) (EApp (EVar "loadedSourceOf") (EVar "path"))))
(DTypeSig false "desugarModule" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "desugarModule" ((PVar "mid") (PVar "path") (PVar "prog")) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "desugarStamped") (EVar "mid")) (ELit (LString ""))) (EVar "prog"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "desugarKey") (EVar "path")) (EVar "src")) (EVar "prog"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EVar "moduleDesugarCacheRef"))) (arm (PCon "Some" (PVar "decls")) () (EVar "decls")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "decls") (EApp (EApp (EApp (EVar "desugarStamped") (EVar "mid")) (ELit (LString ""))) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleDesugarCacheRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "decls")) (EUnOp "!" (EVar "moduleDesugarCacheRef"))))) (DoExpr (EVar "decls"))))))))))
(DTypeSig false "desugarKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "desugarKey" ((PVar "path") (PVar "src") (PVar "prog")) (EApp (EVar "joinNl") (EBinOp "::" (EVar "path") (EBinOp "++" (EApp (EVar "importTargets") (EVar "prog")) (EListLit (EVar "src"))))))
(DTypeSig false "importTargets" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importTargets" ((PVar "prog")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" PWild (PVar "target") PWild) () (EApp (EVar "Some") (EApp (EVar "useModId") (EVar "target")))) (arm PWild () (EVar "None"))))) (EVar "prog")))
(DTypeSig false "desugaredPairUnless" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "desugaredPairUnless" ((PVar "unmemoed") (PAs "m" (PTuple (PVar "mid") PWild (PVar "prog")))) (EIf (EApp (EApp (EVar "elem") (EVar "mid")) (EVar "unmemoed")) (ETuple (EVar "mid") (EApp (EApp (EApp (EVar "desugarStamped") (EVar "mid")) (ELit (LString ""))) (EVar "prog"))) (EIf (EVar "otherwise") (EApp (EVar "midToDesugaredPair") (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "desugarGraph" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "desugarGraph" () (EApp (EVar "desugarGraphSkipping") (EListLit)))
(DTypeSig false "desugarGraphSkipping" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "desugarGraphSkipping" ((PVar "unmemoed") (PVar "mods")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (EApp (EVar "desugaredPairUnless") (EVar "unmemoed"))) (EVar "mods"))) (DoLet false false (PVar "old") (EUnOp "!" (EVar "moduleDesugarCacheRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleDesugarCacheRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "keptDesugared") (EVar "old")) (EVar "mods"))) (EVar "omEmpty")))) (DoExpr (EVar "pairs"))))
(DTypeSig false "keptDesugared" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "keptDesugared" (PWild (PList)) (EListLit))
(DFunDef false "keptDesugared" ((PVar "old") (PCons (PTuple PWild (PVar "path") (PVar "prog")) (PVar "rest"))) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "None") () (EApp (EApp (EVar "keptDesugared") (EVar "old")) (EVar "rest"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "desugarKey") (EVar "path")) (EVar "src")) (EVar "prog"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "old")) (arm (PCon "Some" (PVar "decls")) () (EBinOp "::" (ETuple (EVar "key") (EVar "decls")) (EApp (EApp (EVar "keptDesugared") (EVar "old")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "keptDesugared") (EVar "old")) (EVar "rest")))))))))
(DTypeSig false "moduleDesugarCacheRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "moduleDesugarCacheRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "diagCode" (TyFun (TyCon "Diag") (TyCon "DiagId")))
(DFunDef false "diagCode" ((PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild)) (EVar "code"))
(DTypeSig false "resolveRejected" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Bool")))
(DFunDef false "resolveRejected" () (EApp (EVar "anyList") (ELam ((PVar "d")) (EBinOp "&&" (EApp (EVar "diagIsError") (EVar "d")) (EBinOp "==" (EApp (EVar "diagIdKind") (EApp (EVar "diagCode") (EVar "d"))) (ELit (LString "resolve")))))))
(DTypeSig false "resolveBlockedMods" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "resolveBlockedMods" (PWild (PVar "blocked") (PList)) (EVar "blocked"))
(DFunDef false "resolveBlockedMods" ((PVar "buckets") (PVar "blocked") (PCons (PTuple (PVar "mid") (PVar "path") (PVar "prog")) (PVar "rest"))) (EBlock (DoLet false false (PVar "rejected") (EMatch (EApp (EApp (EVar "lookupBucket") (EVar "path")) (EVar "buckets")) (arm (PCon "Some" (PVar "ds")) () (EApp (EVar "resolveRejected") (EVar "ds"))) (arm (PCon "None") () (EVar "False")))) (DoLet false false (PVar "blocks") (EBinOp "||" (EVar "rejected") (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "blocked")))) (EApp (EVar "useModuleIds") (EVar "prog"))))) (DoExpr (EApp (EApp (EApp (EVar "resolveBlockedMods") (EVar "buckets")) (EIf (EVar "blocks") (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "blocked")) (EVar "blocked"))) (EVar "rest")))))
(DTypeSig false "foldModuleTc" (TyFun (TyCon "RawPasses") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))))
(DFunDef false "foldModuleTc" ((PVar "passes") (PVar "graph") (PVar "k0") (PVar "i0") (PVar "ms0") (PVar "b0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList) (PVar "buckets")) (EVar "buckets")) (clause ((PVar "known") (PVar "ids") (PCons (PTuple (PVar "mid") (PVar "path") (PVar "prog")) (PVar "rest")) (PVar "buckets")) (EBlock (DoLet false false (PVar "sibling") (EApp (EVar "isSome") (EApp (EFieldAccess (EVar "passes") "rpSubjectOf") (EVar "mid")))) (DoLet false false (PTuple (PVar "rawDiags") (PVar "exp") (PVar "ident")) (EApp (EApp (EApp (EApp (EApp (EVar "servedPass") (EVar "foldSlot")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EVar "joinNl") (EListLit (EVar "k") (EApp (EVar "boolKey") (EVar "sibling")))))) (EVar "graph"))) (EVar "ids")) (ETuple (EVar "mid") (EVar "path") (EVar "prog"))) (ELam (PWild) (EApp (EApp (EApp (EVar "servedOrRawDiags") (EVar "passes")) (EVar "known")) (ETuple (EVar "mid") (EVar "path") (EVar "prog")))))) (DoLet false false (PTuple (PVar "tcErrs") (PVar "tcWarns")) (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EListLit))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpTc")))) (DoLet false false (PVar "tcReported") (EMatch (EApp (EApp (EVar "lookupBucket") (EVar "path")) (EVar "buckets")) (arm (PCon "Some" (PVar "existing")) () (EApp (EVar "not") (EApp (EVar "resolveRejected") (EVar "existing")))) (arm (PCon "None") () (EVar "True")))) (DoLet false false (PVar "errDiags") (EIf (EVar "tcReported") (EApp (EApp (EVar "map") (EVar "diagOfTypeError")) (EVar "tcErrs")) (EListLit))) (DoLet false false (PVar "warnDiags") (EIf (EVar "tcReported") (EApp (EApp (EVar "map") (EVar "diagOfTypeWarning")) (EVar "tcWarns")) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "exp") "modId")) (EVar "exp")) (EVar "known"))) (EApp (EApp (EApp (EVar "withIdentity") (EVar "mid")) (EVar "ident")) (EVar "ids"))) (EVar "rest")) (EApp (EApp (EApp (EVar "pushDiags") (EVar "path")) (EBinOp "++" (EBinOp "++" (EVar "rawDiags") (EVar "errDiags")) (EVar "warnDiags"))) (EVar "buckets")))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "k0")) (EVar "i0")) (EVar "ms0")) (EVar "b0"))))
(DTypeSig false "servedOrRawDiags" (TyFun (TyCon "RawPasses") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "ModuleExports"))))))
(DFunDef false "servedOrRawDiags" ((PVar "passes") (PVar "known") (PTuple (PVar "mid") (PVar "path") (PVar "prog"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpCarried")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpExports"))) (arm (PTuple (PCon "Some" (PVar "rows")) (PCon "Some" (PVar "exp"))) () (ETuple (EApp (EApp (EVar "map") (EVar "diagOfCarried")) (EVar "rows")) (EVar "exp"))) (arm PWild () (EApp (EApp (EApp (EVar "rawTreeDiags") (EVar "passes")) (EVar "known")) (ETuple (EVar "mid") (EVar "path") (EVar "prog"))))))
(DTypeSig false "isRawPassCode" (TyFun (TyCon "DiagCode") (TyCon "Bool")))
(DFunDef false "isRawPassCode" ((PCon "RCannotDerive")) (EVar "True"))
(DFunDef false "isRawPassCode" ((PCon "WGuardInexhaustive")) (EVar "True"))
(DFunDef false "isRawPassCode" ((PCon "WNonexhaustiveClauses")) (EVar "True"))
(DFunDef false "isRawPassCode" ((PCon "WPreludeMethodShadow")) (EVar "True"))
(DFunDef false "isRawPassCode" ((PCon "WUnreachableClause")) (EVar "True"))
(DFunDef false "isRawPassCode" (PWild) (EVar "False"))
(DTypeSig true "rawPassRows" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))
(DFunDef false "rawPassRows" () (EApp (EVar "filterMap") (EVar "rawPassRow")))
(DTypeSig false "rawPassRow" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "TcDiag"))))
(DFunDef false "rawPassRow" ((PCon "Diag" (PVar "sev") (PCon "Coded" (PVar "code")) (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") PWild)) (EIf (EApp (EVar "isRawPassCode") (EVar "code")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EApp (EVar "carriedSeverity") (EVar "sev"))) (EVar "loc")) (EVar "msg")) (EVar "help")) (EApp (EVar "carriedFix") (EVar "fix"))) (EVar "TcAlone"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "rawPassRow" (PWild) (EVar "None"))
(DTypeSig false "carriedSeverity" (TyFun (TyCon "Severity") (TyCon "Int")))
(DFunDef false "carriedSeverity" ((PCon "SevError")) (ELit (LInt 1)))
(DFunDef false "carriedSeverity" ((PCon "SevWarning")) (ELit (LInt 2)))
(DTypeSig false "severityOfCarried" (TyFun (TyCon "Int") (TyCon "Severity")))
(DFunDef false "severityOfCarried" ((PLit (LInt 1))) (EVar "SevError"))
(DFunDef false "severityOfCarried" (PWild) (EVar "SevWarning"))
(DTypeSig false "carriedFix" (TyFun (TyApp (TyCon "Option") (TyCon "Fix")) (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))
(DFunDef false "carriedFix" ((PCon "Some" (PCon "Fix" (PVar "l") (PVar "r")))) (EApp (EVar "Some") (ETuple (EVar "l") (EVar "r"))))
(DFunDef false "carriedFix" (PWild) (EVar "None"))
(DTypeSig false "diagOfCarried" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfCarried" ((PCon "TcDiag" (PVar "code") (PVar "severity") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EApp (EVar "severityOfCarried") (EVar "severity"))) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EApp (EApp (EVar "map") (EVar "fixOfLocRepl")) (EVar "fix"))) (EApp (EApp (EVar "placesOf") (EVar "diagOfCarried")) (EVar "behind"))))
(DTypeSig true "errorsOfRows" (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "errorsOfRows" ((PVar "carried") (PVar "errs")) (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EApp (EApp (EVar "map") (EVar "diagOfCarried")) (EVar "carried"))) (EApp (EApp (EVar "map") (EVar "diagOfTypeError")) (EVar "errs"))))
(DTypeSig false "rawTreeDiags" (TyFun (TyCon "RawPasses") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "ModuleExports"))))))
(DFunDef false "rawTreeDiags" ((PVar "passes") (PVar "known") (PTuple (PVar "mid") PWild (PVar "prog"))) (EBlock (DoLet false false (PVar "desugared") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpDesugared")))) (DoLet false false (PVar "surface") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpExports"))) (DoLet false false (PVar "subject") (EApp (EFieldAccess (EVar "passes") "rpSubjectOf") (EVar "mid"))) (DoLet false false (PTuple (PVar "imported") (PVar "exp")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "importedCtorDeclsStep") (EVar "surface")) (EFieldAccess (EVar "passes") "rpCoreExports")) (EFieldAccess (EVar "passes") "rpPool")) (EVar "subject")) (EVar "known")) (ETuple (EVar "mid") (EVar "desugared")))) (DoLet false false (PVar "guardWarns") (EApp (EApp (EApp (EVar "checkedGuardWarnings") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpResErrors")))) (EBinOp "++" (EVar "imported") (EFieldAccess (EVar "passes") "rpPrelude"))) (EVar "prog"))) (DoLet false false (PVar "shadowDiags") (EApp (EApp (EVar "map") (EApp (EVar "preludeShadowWarnToDiag") (EVar "mid"))) (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EFieldAccess (EVar "passes") "rpShadowPool")) (EVar "desugared")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "deriveErrToDiag")) (EApp (EVar "checkDerives") (EVar "prog"))) (EApp (EApp (EVar "map") (EVar "guardWarnToDiag")) (EVar "guardWarns"))) (EVar "shadowDiags")) (EVar "exp")))))
(DData Private "PassKey" () ((variant "PassKey" (ConNamed (field "pkGraph" (TyCon "String")) (field "pkPath" (TyCon "String")) (field "pkSource" (TyCon "String")) (field "pkImports" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))) ())
(DImpl true "Eq" ((TyCon "PassKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PassKey" ((rf "pkGraph" (PVar "$der$a0")) (rf "pkPath" (PVar "$der$a1")) (rf "pkSource" (PVar "$der$a2")) (rf "pkImports" (PVar "$der$a3"))) false) (PRec "PassKey" ((rf "pkGraph" (PVar "$der$b0")) (rf "pkPath" (PVar "$der$b1")) (rf "pkSource" (PVar "$der$b2")) (rf "pkImports" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DData Private "PassEntry" ("a") ((variant "PassEntry" (ConNamed (field "peKey" (TyCon "PassKey")) (field "peIdentity" (TyCon "Int")) (field "peDiags" (TyApp (TyCon "List") (TyCon "Diag"))) (field "peValue" (TyVar "a"))))) ())
(DData Private "PassCaches" () ((variant "PassCaches" (ConNamed (field "pcResolve" (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyCon "ResolvedModule")))) (field "pcFold" (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyCon "ModuleExports")))) (field "pcSerial" (TyCon "Int"))))) ())
(DTypeSig false "passCacheRef" (TyApp (TyCon "Ref") (TyCon "PassCaches")))
(DFunDef false "passCacheRef" () (EApp (EVar "Ref") (EApp (EVar "emptyPassCaches") (ELit LUnit))))
(DTypeSig false "emptyPassCaches" (TyFun (TyCon "Unit") (TyCon "PassCaches")))
(DFunDef false "emptyPassCaches" (PWild) (ERecordCreate "PassCaches" ((fa "pcResolve" (EVar "omEmpty")) (fa "pcFold" (EVar "omEmpty")) (fa "pcSerial" (ELit (LInt 0))))))
(DData Private "PassSlot" ("a") ((variant "PassSlot" (ConNamed (field "slotEntries" (TyFun (TyCon "PassCaches") (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyVar "a"))))) (field "slotKeep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "PassEntry") (TyVar "a")) (TyFun (TyCon "PassCaches") (TyCon "PassCaches")))))))) ())
(DTypeSig false "resolveSlot" (TyApp (TyCon "PassSlot") (TyCon "ResolvedModule")))
(DFunDef false "resolveSlot" () (ERecordCreate "PassSlot" ((fa "slotEntries" (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcResolve"))) (fa "slotKeep" (ELam ((PVar "mid") (PVar "entry") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "pcResolve" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "c") "pcResolve"))))))))))
(DTypeSig false "foldSlot" (TyApp (TyCon "PassSlot") (TyCon "ModuleExports")))
(DFunDef false "foldSlot" () (ERecordCreate "PassSlot" ((fa "slotEntries" (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcFold"))) (fa "slotKeep" (ELam ((PVar "mid") (PVar "entry") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "pcFold" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "c") "pcFold"))))))))))
(DTypeSig false "retainPassEntries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))
(DFunDef false "retainPassEntries" ((PVar "mids")) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "passCacheRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (ERecordUpdate (EVar "c") ((fa "pcResolve" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "c") "pcResolve"))) (fa "pcFold" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "c") "pcFold")))))))))
(DTypeSig true "clearProjectPassEntries" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearProjectPassEntries" ((PLit LUnit)) (EApp (EVar "retainPassEntries") (EListLit)))
(DTypeSig false "keepPassEntry" (TyFun (TyApp (TyCon "PassSlot") (TyVar "a")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "PassEntry") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "keepPassEntry" ((PVar "slot") (PVar "mid") (PVar "entry")) (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (EApp (EApp (EApp (EFieldAccess (EVar "slot") "slotKeep") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "passCacheRef") "value"))))
(DTypeSig false "freshPassIdentity" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "freshPassIdentity" (PWild) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "passCacheRef") "value")) (DoLet false false (PVar "next") (EBinOp "+" (EFieldAccess (EVar "c") "pcSerial") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (ERecordUpdate (EVar "c") ((fa "pcSerial" (EVar "next")))))) (DoExpr (EVar "next"))))
(DTypeSig false "servedPass" (TyFun (TyApp (TyCon "PassSlot") (TyVar "a")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyVar "a")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyVar "a") (TyApp (TyCon "Option") (TyCon "Int"))))))))))
(DFunDef false "servedPass" (PWild (PCon "None") PWild PWild (PVar "compute")) (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EVar "None")))))
(DFunDef false "servedPass" ((PVar "slot") (PCon "Some" (PVar "g")) (PVar "ids") (PTuple (PVar "mid") (PVar "path") (PVar "prog")) (PVar "compute")) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EApp (EVar "Some") (EApp (EVar "freshPassIdentity") (ELit LUnit))))))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoLet false false (PVar "key") (ERecordCreate "PassKey" ((fa "pkGraph" (EVar "g")) (fa "pkPath" (EVar "path")) (fa "pkSource" (EVar "src")) (fa "pkImports" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "ids")))) (EApp (EVar "useModuleIds") (EVar "prog"))))))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EApp (EFieldAccess (EVar "slot") "slotEntries") (EFieldAccess (EVar "passCacheRef") "value")))) (ELam ((PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EVar "e") "peKey") (EVar "key")) (EApp (EVar "Some") (EVar "e")) (EVar "None"))))) (DoExpr (EMatch (EVar "hit") (arm (PCon "Some" (PVar "e")) () (ETuple (EFieldAccess (EVar "e") "peDiags") (EFieldAccess (EVar "e") "peValue") (EApp (EVar "Some") (EFieldAccess (EVar "e") "peIdentity")))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoLet false false (PVar "ident") (EApp (EVar "freshPassIdentity") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "keepPassEntry") (EVar "slot")) (EVar "mid")) (ERecordCreate "PassEntry" ((fa "peKey" (EVar "key")) (fa "peIdentity" (EVar "ident")) (fa "peDiags" (EVar "diags")) (fa "peValue" (EVar "value")))))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EApp (EVar "Some") (EVar "ident"))))))))))))
(DTypeSig false "foldGraphPart" (TyFun (TyCon "String") (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "foldGraphPart" ((PVar "chainFull") (PVar "outputs") (PVar "mods") (PVar "count") (PVar "pool")) (EBlock (DoLet false false (PVar "declarers") (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "mid") PWild PWild)) (EApp (EApp (EVar "anyList") (EVar "declaresInterface")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "pool")))))) (EVar "mods"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "path") PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "path")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "src")))) (ELit (LString ""))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))) (EVar "declarers"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isSome")) (EVar "rows")) (EApp (EVar "Some") (EApp (EVar "joinNl") (EBinOp "++" (EListLit (EApp (EVar "lenKey") (EVar "chainFull")) (EApp (EVar "lenKey") (EApp (EVar "intToString") (EVar "count"))) (EApp (EVar "lenKey") (EApp (EVar "ifaceIndexText") (EFieldAccess (EVar "outputs") "doIfaceExports")))) (EApp (EApp (EVar "map") (EApp (EVar "optionOr") (ELit (LString "")))) (EVar "rows"))))) (EVar "None")))))
(DTypeSig false "declaresInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresInterface" ((PRec "DInterface" () false)) (EVar "True"))
(DFunDef false "declaresInterface" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declaresInterface") (EVar "d")))
(DFunDef false "declaresInterface" (PWild) (EVar "False"))
(DTypeSig false "ifaceIndexText" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyCon "String")))
(DFunDef false "ifaceIndexText" ((PVar "idx")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (EApp (EApp (EVar "ifaceRowsText") (EVar "mid")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "idx"))))) (EApp (EVar "omKeys") (EVar "idx")))))
(DTypeSig false "ifaceRowsText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyCon "String"))))
(DFunDef false "ifaceRowsText" ((PVar "mid") (PVar "rows")) (EApp (EVar "stringConcat") (EBinOp "::" (EApp (EVar "lenKey") (EVar "mid")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "fst") (EVar "row"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "joinNl") (EApp (EVar "snd") (EVar "row")))))) (ELit (LString ""))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "rows"))))))
(DTypeSig true "analyzeProjectToLines" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))))
(DFunDef false "analyzeProjectToLines" ((PVar "cacheRef") (PVar "read") (PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PVar "load") (ERecordUpdate (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (EVar "read")) (EVar "entry")) (EVar "roots")) (EVar "runtimeSrc")) (EVar "coreSrc")) ((fa "plCache" (EVar "cacheRef"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "analyzeProject") (EVar "noStdlibExports")) (EApp (EVar "openQuery") (EVar "load"))) (EVar "projectLines")) (EVar "joinNl")))))
(DTypeSig false "projectLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "projectLines" ((PList)) (EListLit))
(DFunDef false "projectLines" ((PCons (PTuple (PVar "file") (PVar "ds")) (PVar "rest"))) (EBinOp "::" (EBinOp "++" (ELit (LString "## FILE ")) (EVar "file")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "ppDiagLoc")) (EVar "ds")) (EApp (EVar "projectLines") (EVar "rest")))))
(DTypeSig false "ppDiagLoc" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "ppDiagLoc" ((PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "None") PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))))
(DFunDef false "ppDiagLoc" ((PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild PWild)) PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString "@"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "sl") (ELit (LInt 1)))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))))
(DTypeSig true "cjPosition" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "cjPosition" ((PVar "line") (PVar "ch")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "ch"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))))))
(DTypeSig true "cjRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))))
(DFunDef false "cjRange" ((PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "end")) (EApp (EApp (EVar "cjPosition") (EVar "el")) (EVar "ec"))) (ETuple (ELit (LString "start")) (EApp (EApp (EVar "cjPosition") (EVar "sl")) (EVar "sc"))))))
(DTypeSig true "cjRangeOfLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Json"))))
(DFunDef false "cjRangeOfLoc" ((PVar "src") (PVar "loc")) (EApp (EApp (EVar "cjRangeOfLocIn") (EApp (EVar "sourceIndexOf") (EVar "src"))) (EVar "loc")))
(DTypeSig false "sourceIndexOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SourceIndex"))))
(DFunDef false "sourceIndexOf" ((PLit (LString ""))) (EVar "None"))
(DFunDef false "sourceIndexOf" ((PVar "src")) (EApp (EVar "Some") (EApp (EVar "indexSource") (EVar "src"))))
(DTypeSig false "cjRangeOfLocIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Json"))))
(DFunDef false "cjRangeOfLocIn" ((PCon "None") (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EApp (EApp (EApp (EApp (EVar "cjRange") (EBinOp "-" (EVar "sl") (ELit (LInt 1)))) (EVar "sc")) (EBinOp "-" (EVar "el") (ELit (LInt 1)))) (EVar "ec")))
(DFunDef false "cjRangeOfLocIn" ((PCon "Some" (PVar "index")) (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "start"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "a") (PVar "b")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "end"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "c") (PVar "d")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "cjRange") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))))))))))))))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EVar "positions")))))
(DFunDef false "cjRangeOfLocIn" (PWild (PCon "None")) (EVar "JNull"))
(DTypeSig false "cjSevCode" (TyFun (TyCon "Severity") (TyCon "Int")))
(DFunDef false "cjSevCode" ((PCon "SevError")) (ELit (LInt 1)))
(DFunDef false "cjSevCode" (PWild) (ELit (LInt 2)))
(DTypeSig true "optField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Json")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "optField" ((PVar "k") (PCon "Some" (PVar "v"))) (EListLit (ETuple (EVar "k") (EVar "v"))))
(DFunDef false "optField" (PWild (PCon "None")) (EListLit))
(DTypeSig true "cjFixJson" (TyFun (TyCon "Fix") (TyCon "Json")))
(DFunDef false "cjFixJson" () (EApp (EVar "cjFixJsonWithSource") (ELit (LString ""))))
(DTypeSig false "cjFixJsonWithSource" (TyFun (TyCon "String") (TyFun (TyCon "Fix") (TyCon "Json"))))
(DFunDef false "cjFixJsonWithSource" ((PVar "src")) (EApp (EVar "cjFixJsonIn") (EApp (EVar "sourceIndexOf") (EVar "src"))))
(DTypeSig false "cjFixJsonIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Fix") (TyCon "Json"))))
(DFunDef false "cjFixJsonIn" ((PVar "index") (PCon "Fix" (PVar "loc") (PVar "repl"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "cjRangeOfLocIn") (EVar "index")) (EApp (EVar "Some") (EVar "loc")))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EVar "repl"))))))
(DFunDef false "cjFixJsonIn" ((PVar "index") (PCon "FixEdits" (PVar "applicability") (PVar "edits"))) (EApp (EApp (EApp (EVar "fixEditsJson") (ELam ((PVar "loc")) (EApp (EApp (EVar "cjRangeOfLocIn") (EVar "index")) (EApp (EVar "Some") (EVar "loc"))))) (EVar "applicability")) (EVar "edits")))
(DTypeSig true "fixEditsJson" (TyFun (TyFun (TyCon "Loc") (TyCon "Json")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "Json")))))
(DFunDef false "fixEditsJson" ((PVar "rangeOf") (PVar "applicability") (PVar "edits")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "applicability")) (EApp (EVar "JString") (EVar "applicability"))) (ETuple (ELit (LString "edits")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "loc") (PVar "repl"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "rangeOf") (EVar "loc"))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EVar "repl"))))))) (EVar "edits"))))))))
(DTypeSig true "cjDiagnostic" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "Json")))))
(DFunDef false "cjDiagnostic" (PWild (PVar "src") (PVar "diag")) (EApp (EApp (EVar "cjDiagnosticIn") (EApp (EApp (EVar "indexFor") (EVar "src")) (EListLit (EVar "diag")))) (EVar "diag")))
(DTypeSig false "indexFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "Option") (TyCon "SourceIndex")))))
(DFunDef false "indexFor" ((PVar "src") (PVar "diags")) (EIf (EApp (EApp (EVar "any") (EVar "needsSourceIndex")) (EVar "diags")) (EApp (EVar "sourceIndexOf") (EVar "src")) (EVar "None")))
(DTypeSig false "needsSourceIndex" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "needsSourceIndex" ((PCon "Diag" PWild PWild PWild (PVar "loc") PWild (PVar "fix") PWild)) (EBinOp "||" (EApp (EVar "isSome") (EVar "loc")) (EApp (EVar "isSome") (EVar "fix"))))
(DTypeSig false "cjDiagnosticsIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "cjDiagnosticsIn" ((PVar "index") (PVar "diag")) (EApp (EApp (EVar "map") (EApp (EVar "cjDiagnosticIn") (EVar "index"))) (EApp (EVar "eachPlace") (EVar "diag"))))
(DTypeSig false "cjDiagnosticIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Diag") (TyCon "Json"))))
(DFunDef false "cjDiagnosticIn" ((PVar "index") (PVar "diag")) (EMatch (EApp (EVar "shownDiag") (EVar "diag")) (arm (PAs "d" (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") PWild)) () (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JString") (EApp (EVar "diagIdText") (EVar "code"))))) (EApp (EApp (EVar "optField") (ELit (LString "fix"))) (EApp (EApp (EVar "map") (EApp (EVar "cjFixJsonIn") (EVar "index"))) (EVar "fix")))) (EApp (EApp (EVar "optField") (ELit (LString "help"))) (EApp (EApp (EVar "map") (EVar "JString")) (EVar "help")))) (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EApp (EVar "diagKind") (EVar "sev")) (EVar "code")))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "msg"))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "cjRangeOfLocIn") (EVar "index")) (EVar "loc"))))) (EApp (EApp (EVar "optField") (ELit (LString "repeatOf"))) (EApp (EApp (EVar "map") (EBinOp "<<" (EApp (EVar "cjRangeOfLocIn") (EVar "index")) (EVar "Some"))) (EApp (EVar "repeatOf") (EVar "d"))))) (EListLit (ETuple (ELit (LString "severity")) (EApp (EVar "JInt") (EApp (EVar "cjSevCode") (EVar "sev")))) (ETuple (ELit (LString "source")) (EApp (EVar "JString") (ELit (LString "medaka"))))))))))
(DTypeSig true "cjFileEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Json")))))
(DFunDef false "cjFileEntry" ((PVar "path") (PVar "src") (PVar "diags")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "indexFor") (EVar "src")) (EVar "diags"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "flatMap") (EApp (EVar "cjDiagnosticsIn") (EVar "index"))) (EVar "diags"))))))))))
(DTypeSig false "cjTriple" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyCon "Json")))
(DFunDef false "cjTriple" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "path")) (EVar "src")) (EVar "diags")))
(DTypeSig true "cjAllToJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "String")))
(DFunDef false "cjAllToJson" ((PVar "triples")) (EApp (EApp (EVar "cjAllToJsonWith") (EListLit)) (EVar "triples")))
(DTypeSig true "cjAllToJsonWith" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "String"))))
(DFunDef false "cjAllToJsonWith" ((PVar "extra") (PVar "triples")) (EApp (EVar "render") (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "cjTriple")) (EVar "triples")))))) (EVar "extra")))))
(DTypeSig true "pendingStaleNotice" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "pendingStaleNotice" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "pendingPreludeNotices" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "pendingPreludeNotices" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "pendingEnvelopeExtras" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "pendingEnvelopeExtras" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "runEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "runEnvelopeFields" (PWild) (EApp (EVar "envelopeFieldsFor") (EApp (EVar "takePerfSink") (ELit LUnit))))
(DTypeSig true "peekRunEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "peekRunEnvelopeFields" (PWild) (EApp (EVar "envelopeFieldsFor") (EApp (EVar "peekPerfSink") (ELit LUnit))))
(DTypeSig false "envelopeFieldsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "envelopeFieldsFor" ((PVar "lines")) (EBlock (DoLet false false (PVar "perfF") (EMatch (EVar "lines") (arm (PList) () (EListLit)) (arm (PVar "ls") () (EListLit (ETuple (ELit (LString "perf")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EApp (EVar "JString") (EVar "l")))) (EVar "ls"))))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EVar "staleNoticeFields") (ELit LUnit)) (EVar "perfF")) (EUnOp "!" (EVar "pendingEnvelopeExtras"))))))
(DTypeSig true "abortEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "abortEnvelopeFields" (PWild) (EBinOp "++" (EApp (EVar "staleNoticeFields") (ELit LUnit)) (EUnOp "!" (EVar "pendingEnvelopeExtras"))))
(DTypeSig false "staleNoticeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "staleNoticeFields" (PWild) (EBlock (DoLet false false (PVar "staleF") (EMatch (EUnOp "!" (EVar "pendingStaleNotice")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "msg")) () (EListLit (ETuple (ELit (LString "staleBinary")) (EApp (EVar "JString") (EVar "msg"))))))) (DoExpr (EBinOp "++" (EVar "staleF") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "field") (PVar "msg"))) (ETuple (EVar "field") (EApp (EVar "JString") (EVar "msg"))))) (EUnOp "!" (EVar "pendingPreludeNotices")))))))
(DTypeSig true "flushRunEnvelope" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("Stderr") (Some "e") (TyCon "Unit"))))
(DFunDef false "flushRunEnvelope" ((PVar "triples")) (EMatch (ETuple (EVar "triples") (EApp (EVar "runEnvelopeFields") (ELit LUnit))) (arm (PTuple (PList) (PList)) () (ELit LUnit)) (arm (PTuple (PVar "ts") (PVar "extra")) () (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "cjAllToJsonWith") (EVar "extra")) (EVar "ts"))))))
(DTypeSig true "readDiagSrc" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PList))) (ETuple (EVar "path") (ELit (LString "")) (EListLit)))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PVar "diags"))) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (ETuple (EVar "path") (EVar "src") (EVar "diags"))) (arm (PCon "None") () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (ETuple (EVar "path") (EVar "src") (EVar "diags"))) (arm (PCon "Err" PWild) () (ETuple (EVar "path") (ELit (LString "")) (EVar "diags")))))))
(DTypeSig true "projectWarnings" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Int"))))))
(DFunDef false "projectWarnings" ((PVar "foreignOf") (PVar "triples")) (EBlock (DoLet false false (PVar "warns") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (ETuple (EVar "path") (EVar "src") (EApp (EApp (EVar "filter") (EVar "diagIsWarn")) (EVar "diags"))))) (EVar "triples"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EApp (EApp (EVar "flatMap") (EVar "ownerOnlyWarns")) (EVar "warns"))) (ETuple (EVar "warns") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "foreign") (EApp (EVar "foreignOf") (ELit LUnit))) (DoLet false false (PTuple (PVar "theirs") PWild) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "path") PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "foreign")))) (EVar "warns"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EApp (EVar "shownWarns") (EVar "foreign"))) (EVar "warns")) (EApp (EVar "length") (EApp (EApp (EVar "flatMap") (EVar "ownerOnlyWarns")) (EVar "theirs"))))))))))
(DTypeSig false "shownWarns" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "shownWarns" ((PVar "foreign") (PAs "triple" (PTuple (PVar "path") (PVar "src") (PVar "warns")))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "foreign")) (ETuple (EVar "path") (EVar "src") (EApp (EApp (EVar "filter") (EVar "isCompositionWarn")) (EVar "warns"))) (EIf (EVar "otherwise") (EVar "triple") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ownerOnlyWarns" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "ownerOnlyWarns" ((PTuple PWild PWild (PVar "warns"))) (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isCompositionWarn") (EVar "d"))))) (EVar "warns")))
(DTypeSig true "joinedOrNone" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "joinedOrNone" ((PList)) (EVar "None"))
(DFunDef false "joinedOrNone" ((PVar "ls")) (EApp (EVar "Some") (EApp (EVar "joinNl") (EVar "ls"))))
(DTypeSig true "renderTripleErrors" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderTripleErrors" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EBlock (DoLet false false (PVar "errs") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path"))) (EVar "errs")))))))
(DTypeSig true "renderTripleWarnings" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderTripleWarnings" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EBlock (DoLet false false (PVar "ws") (EApp (EApp (EVar "filter") (EVar "diagIsWarn")) (EVar "diags"))) (DoExpr (EMatch (EVar "ws") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path"))) (EVar "ws")))))))
(DTypeSig true "residualOrGeneric" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "residualOrGeneric" ((PVar "pathMap") (PVar "target") (PVar "residual")) (EMatch (EApp (EApp (EVar "renderTcDiags") (EVar "pathMap")) (EVar "residual")) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "error: type error in ")) (EVar "target")) (ELit (LString " detected during elaboration; no located diagnostic is available for it")))) (arm (PVar "rendered") () (EApp (EVar "joinNl") (EVar "rendered")))))
(DTypeSig true "diagIsWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "diagIsWarn" ((PVar "d")) (EApp (EVar "not") (EApp (EVar "diagIsError") (EVar "d"))))
(DTypeSig true "compositionWarnCodes" (TyApp (TyCon "List") (TyCon "DiagCode")))
(DFunDef false "compositionWarnCodes" () (EListLit (EVar "WIncomparableImpls") (EVar "WPreludeMethodShadow")))
(DTypeSig false "isCompositionWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isCompositionWarn" ((PCon "Diag" (PCon "SevWarning") (PCon "Coded" (PVar "c")) PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "elem") (EVar "c")) (EVar "compositionWarnCodes")))
(DFunDef false "isCompositionWarn" (PWild) (EVar "False"))
(DTypeSig true "emitDiagExitCode" (TyCon "Int"))
(DFunDef false "emitDiagExitCode" () (ELit (LInt 3)))
(DTypeSig true "emitWarnedEnv" (TyCon "String"))
(DFunDef false "emitWarnedEnv" () (ELit (LString "MEDAKA_EMIT_WARNED")))
(DTypeSig true "renderSymbolDefects" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "renderSymbolDefects" ((PVar "file") (PVar "ds")) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBlock (DoLet false false (PTuple (PVar "at") (PVar "diag")) (EApp (EApp (EVar "symbolDefectDiag") (EVar "file")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "noSrcLines")) (EVar "at")) (EVar "diag")))))) (EVar "ds")))
(DTypeSig false "symbolDefectDiag" (TyFun (TyCon "String") (TyFun (TyCon "SymbolDefect") (TyTuple (TyCon "String") (TyCon "Diag")))))
(DFunDef false "symbolDefectDiag" ((PVar "file") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "physicalDiag") (EVar "file")) (EApp (EVar "defectOrigin") (EVar "d"))) (EApp (EVar "defectCode") (EVar "d"))) (EApp (EVar "defectMessage") (EVar "d"))))
(DTypeSig false "physicalDiag" (TyFun (TyCon "String") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Diag")))))))
(DFunDef false "physicalDiag" ((PVar "file") (PVar "origin") (PVar "code") (PVar "message")) (EBlock (DoLet false false (PTuple (PVar "f") (PVar "line") (PVar "col")) (EApp (EVar "originPosition") (EVar "origin"))) (DoLet false false (PVar "at") (EIf (EBinOp "==" (EVar "f") (ELit (LString ""))) (EVar "file") (EVar "f"))) (DoLet false false (PVar "loc") (EIf (EBinOp "&&" (EBinOp ">" (EVar "line") (ELit (LInt 0))) (EBinOp "/=" (EVar "at") (ELit (LString "")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "at")) (EVar "line")) (EVar "col")) (EVar "line")) (EVar "col"))) (EVar "None"))) (DoExpr (ETuple (EVar "at") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "] "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EVar "loc"))))))
(DTypeSig true "symbolDefectDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "symbolDefectDiags" ((PVar "file") (PVar "ds")) (EApp (EApp (EVar "map") (EApp (EVar "symbolDefectDiag") (EVar "file"))) (EVar "ds")))
(DTypeSig true "llvmSymbolDefectDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LlvmSymbols.SymbolDefect")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "llvmSymbolDefectDiags" ((PVar "file") (PVar "ds")) (EApp (EApp (EVar "map") (EApp (EVar "llvmSymbolDefectDiag") (EVar "file"))) (EVar "ds")))
(DTypeSig false "llvmSymbolDefectDiag" (TyFun (TyCon "String") (TyFun (TyCon "LlvmSymbols.SymbolDefect") (TyTuple (TyCon "String") (TyCon "Diag")))))
(DFunDef false "llvmSymbolDefectDiag" ((PVar "file") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "physicalDiag") (EVar "file")) (EApp (EVar "LlvmSymbols.defectOrigin") (EVar "d"))) (EApp (EVar "LlvmSymbols.defectCode") (EVar "d"))) (EApp (EVar "LlvmSymbols.defectMessage") (EVar "d"))))
(DTypeSig true "emitGateDiags" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitGateDiags" ((PVar "foreignOf") (PVar "modsWithPath") (PVar "buckets")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EVar "map") (EVar "readDiagSrc")) (EVar "buckets"))) (DoLet false false (PTuple (PVar "warns") PWild) (EApp (EApp (EVar "projectWarnings") (EVar "foreignOf")) (EVar "triples"))) (DoExpr (ETuple (EApp (EApp (EVar "flatMap") (EVar "renderTripleErrors")) (EVar "triples")) (EApp (EApp (EVar "flatMap") (EVar "renderTripleWarnings")) (EBinOp "++" (EVar "warns") (EApp (EVar "mainShapeTriple") (EVar "modsWithPath"))))))))
(DTypeSig false "mainShapeTriple" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "mainShapeTriple" ((PVar "mods")) (EMatch (EApp (EVar "lastModTriple") (EVar "mods")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple PWild (PVar "path") (PVar "decls"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls")) (arm (PList) () (EListLit)) (arm (PVar "ws") () (EListLit (EApp (EVar "readDiagSrc") (ETuple (EVar "path") (EVar "ws")))))))))
(DTypeSig false "lastModTriple" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "lastModTriple" ((PList)) (EVar "None"))
(DFunDef false "lastModTriple" ((PList (PVar "m"))) (EApp (EVar "Some") (EVar "m")))
(DFunDef false "lastModTriple" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastModTriple") (EVar "rest")))
(DTypeSig true "relDiagPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relDiagPath" ((PVar "root") (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path")) (EVar "path")))))
(DTypeSig true "relDiagTriple" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "relDiagTriple" ((PVar "root") (PTuple (PVar "path") (PVar "src") (PVar "diags"))) (ETuple (EApp (EApp (EVar "relDiagPath") (EVar "root")) (EVar "path")) (EVar "src") (EVar "diags")))
(DTypeSig true "cjFoldIntoFile" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "cjFoldIntoFile" (PWild (PList) (PVar "triples0")) (EVar "triples0"))
(DFunDef false "cjFoldIntoFile" ((PVar "path") (PVar "extra") (PVar "triples0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "p") (PVar "s") (PVar "ds")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "p") (EVar "path")) (EBinOp "::" (ETuple (EVar "p") (EVar "s") (EBinOp "++" (EVar "ds") (EVar "extra"))) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "p") (EVar "s") (EVar "ds")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "triples0"))))
(DTypeSig true "findMainFunDef" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "findMainFunDef" ((PList)) (EVar "None"))
(DFunDef false "findMainFunDef" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "findMainFunDef") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "findMainFunDef" ((PCons (PCon "DFunDef" PWild (PLit (LString "main")) (PVar "ps") (PVar "body") (PVar "site") PWild) PWild)) (EApp (EVar "Some") (ETuple (EVar "ps") (EVar "body") (EVar "site"))))
(DFunDef false "findMainFunDef" ((PCons PWild (PVar "rest"))) (EApp (EVar "findMainFunDef") (EVar "rest")))
(DTypeSig true "mainBodyLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "mainBodyLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "mainBodyLoc" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "mainBodyLoc") (EVar "f")))
(DFunDef false "mainBodyLoc" ((PCon "EBinOp" PWild (PVar "a") PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EFieldAccess" (PVar "a") PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EIndex" (PVar "a") PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "ESlice" (PVar "a") PWild PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" (PWild) (EVar "None"))
(DTypeSig false "mainLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "mainLoc" ((PVar "body") (PVar "site")) (EApp (EApp (EVar "optionOr") (EVar "site")) (EApp (EVar "mainBodyLoc") (EVar "body"))))
(DTypeSig true "mainArityMsg" (TyCon "String"))
(DFunDef false "mainArityMsg" () (ELit (LString "`main` must be a value, not a function; write `main = ...`, not `main () = ...`")))
(DTypeSig true "mainMissingMsg" (TyCon "String"))
(DFunDef false "mainMissingMsg" () (ELit (LString "no `main` in this file; add `main = ...`")))
(DTypeSig true "mainArityWarning" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Diag"))))
(DFunDef false "mainArityWarning" ((PVar "decls")) (EMatch (EApp (EVar "findMainFunDef") (EVar "decls")) (arm (PCon "Some" (PTuple (PCons PWild PWild) (PVar "body") (PVar "site"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WMainShape")) (EVar "mainArityMsg")) (EApp (EVar "Some") (EApp (EApp (EVar "mainLoc") (EVar "body")) (EVar "site")))))) (arm PWild () (EVar "None"))))
(DTypeSig true "mainShapeWarnings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "mainShapeWarnings" (PWild PWild PWild (PVar "entryDecls")) (EMatch (EApp (EVar "mainArityWarning") (EVar "entryDecls")) (arm (PCon "Some" (PVar "d")) () (EListLit (EVar "d"))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "mainEntryError" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Diag"))))
(DFunDef false "mainEntryError" ((PVar "decls")) (EMatch (EApp (EVar "findMainFunDef") (EVar "decls")) (arm (PCon "Some" (PTuple (PCons PWild PWild) (PVar "body") (PVar "site"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainShape")) (EVar "mainArityMsg")) (EApp (EVar "Some") (EApp (EApp (EVar "mainLoc") (EVar "body")) (EVar "site")))))) (arm (PCon "Some" (PTuple (PList) PWild PWild)) () (EVar "None")) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "missingMainDiag") (EVar "decls"))))))
(DTypeSig true "missingMainDiag" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Diag")))
(DFunDef false "missingMainDiag" ((PVar "decls")) (EMatch (EApp (EVar "importedMainMember") (EVar "decls")) (arm (PCon "Some" (PTuple (PVar "modName") (PVar "m"))) () (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainMissing")) (EApp (EApp (EVar "mainImportedMsg") (EVar "modName")) (EVar "m"))) (EApp (EVar "Some") (EApp (EVar "useMemberLoc") (EVar "m"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainMissing")) (EVar "mainMissingMsg")) (EVar "None")))))
(DTypeSig false "mainImportedMsg" (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyCon "String"))))
(DFunDef false "mainImportedMsg" ((PVar "modName") (PCon "UseMember" (PVar "origin") PWild PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "written") (EMatch (EVar "alias") (arm (PCon "Some" (PVar "a")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "origin")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`main` must be defined in the entry file, not imported by `import ")) (EApp (EVar "$core.display") (EVar "modName"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "}`; add `main = ...` to this file"))))))
(DTypeSig false "importedMainMember" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "UseMember")))))
(DFunDef false "importedMainMember" ((PList)) (EVar "None"))
(DFunDef false "importedMainMember" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "importedMainMember") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "importedMainMember" ((PCons (PCon "DUse" PWild (PCon "UseGroup" (PVar "ns") (PVar "members")) PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (ELit (LString "main"))))) (EVar "members")) (arm (PCons (PVar "m") PWild) () (EApp (EVar "Some") (ETuple (EApp (EVar "joinDot") (EVar "ns")) (EVar "m")))) (arm (PList) () (EApp (EVar "importedMainMember") (EVar "rest")))))
(DFunDef false "importedMainMember" ((PCons PWild (PVar "rest"))) (EApp (EVar "importedMainMember") (EVar "rest")))
(DTypeSig false "useMemberLoc" (TyFun (TyCon "UseMember") (TyCon "Loc")))
(DFunDef false "useMemberLoc" ((PCon "UseMember" PWild PWild (PVar "l") PWild)) (EVar "l"))
(DTypeSig true "ppMainEntryError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppMainEntryError" (PWild (PVar "file") (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "None") PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))))
(DFunDef false "ppMainEntryError" ((PVar "src") (PVar "file") (PVar "d")) (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "file")) (EVar "d")))
(DTypeSig true "diagIsError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "diagIsError" ((PCon "Diag" (PCon "SevError") PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "diagIsError" (PWild) (EVar "False"))
(DTypeSig false "cjHasErrD" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyCon "Bool")))
(DFunDef false "cjHasErrD" ((PTuple PWild (PVar "diags"))) (EApp (EApp (EVar "anyList") (EVar "diagIsError")) (EVar "diags")))
(DTypeSig true "readFileSafe" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "readFileSafe" ((PVar "path")) (EMatch (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "loadedSourceOf") (EVar "path")) (EVar "None")) (arm (PCon "Some" (PVar "src")) () (EVar "src")) (arm (PCon "None") () (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "path"))))))
(DTypeAlias true "TextJudge" () (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))
(DTypeSig false "cjParseErrJson" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "cjParseErrJson" ((PVar "judge") (PVar "target") (PVar "src") (PVar "e")) (EApp (EVar "cjAllToJson") (EListLit (ETuple (EVar "target") (EVar "src") (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EApp (EVar "judge") (EVar "target"))) (EVar "target")) (EVar "src")) (EVar "e"))))))
(DData Public "CheckJson" () ((variant "CjRendered" (ConPos (TyCon "String"))) (variant "CjParts" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) ())
(DTypeSig true "ppCheckJson" (TyFun (TyCon "CheckJson") (TyCon "String")))
(DFunDef false "ppCheckJson" ((PCon "CjRendered" (PVar "json"))) (EVar "json"))
(DFunDef false "ppCheckJson" ((PCon "CjParts" PWild (PVar "triples"))) (EApp (EVar "cjAllToJson") (EVar "triples")))
(DTypeSig true "cjSingleParts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyTuple (TyCon "CheckJson") (TyCon "Bool")))))))
(DFunDef false "cjSingleParts" ((PVar "target") (PVar "src") (PVar "decls") (PVar "diags")) (EBlock (DoLet false false (PVar "hasErr") (EApp (EApp (EVar "anyList") (EVar "diagIsError")) (EVar "diags"))) (DoLet false false (PVar "mainWarns") (EIf (EVar "hasErr") (EListLit) (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls")))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "target")) (EListLit (ETuple (EVar "target") (EVar "src") (EBinOp "++" (EVar "diags") (EVar "mainWarns"))))) (EVar "hasErr")))))
(DTypeSig true "checkJsonFile" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool"))))))))))
(DFunDef false "checkJsonFile" ((PVar "files") (PVar "allowInternal") (PVar "rsrc") (PVar "csrc") (PVar "target") (PVar "stdlibDir")) (EBlock (DoLet false false (PTuple (PVar "cj") (PVar "hasErr") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "files")) (EVar "allowInternal")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "stdlibDir"))) (DoExpr (ETuple (EApp (EVar "ppCheckJson") (EVar "cj")) (EVar "hasErr")))))
(DData Public "CheckFiles" () ((variant "CheckFiles" (ConNamed (field "cfParse" (TyCon "ModuleParser")) (field "cfRead" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "cfSeed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "ServedLibraries"))))) (field "cfHeads" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))) (field "cfTrace" (TyApp (TyCon "Option") (TyCon "TraceSink")))))) ())
(DTypeSig true "sourceCheckFiles" (TyCon "CheckFiles"))
(DFunDef false "sourceCheckFiles" () (ERecordCreate "CheckFiles" ((fa "cfParse" (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (ELam (PWild PWild) (EVar "noServedLibraries"))) (fa "cfHeads" (ELam (PWild PWild PWild) (EVar "None"))) (fa "cfTrace" (EVar "None")))))
(DTypeSig true "checkJsonFileParts" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "CheckDrive")))))))))))
(DFunDef false "checkJsonFileParts" ((PVar "files") (PVar "allowInternal") (PVar "rsrc") (PVar "csrc") (PVar "target") (PVar "stdlibDir")) (EBlock (DoLet false false (PVar "src") (EMatch (EApp (EFieldAccess (EVar "files") "cfRead") (EVar "target")) (arm (PCon "Some" (PVar "held")) () (EVar "held")) (arm (PCon "None") () (EApp (EVar "readFileSafe") (EVar "target"))))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EFieldAccess (EVar "files") "cfParse")) (EFieldAccess (EVar "files") "cfRead")) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "le")) () (EBlock (DoLet false false (PVar "judge") (EApp (EApp (EApp (EApp (EVar "judgeFile") (EVar "files")) (EVar "allowInternal")) (ETuple (EVar "rsrc") (EVar "csrc"))) (EVar "stdlibDir"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cjLoadFailure") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "stdlibDir")) (EVar "le")) (EVar "True") (EVar "None"))))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") (PVar "notes"))) () (EBlock (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedFront") (EVar "files")) (EVar "allowInternal")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "stdlibDir")) (EVar "modsWithPath")) (ELam ((PVar "served") (PVar "headed")) (EApp (EApp (EApp (EVar "DriveUnblockedServed") (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (EVar "NoSteps")) (ERecordCreate "ServedFront" ((fa "sfServed" (EVar "served")) (fa "sfHeaded" (EVar "headed")) (fa "sfFull" (ELam (PWild) (EApp (EApp (EVar "frontProgramOf") (EVar "modsWithPath")) (EListLit)))))))))) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EMatch (EVar "modsWithPath") (arm (PList (PTuple PWild PWild (PVar "decls"))) () (EApp (EApp (EApp (EApp (EVar "cjSingleParts") (EVar "target")) (EVar "src")) (EVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "cjGraphParts") (EVar "target")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "modsWithPath"))) (EFieldAccess (EVar "front") "foDiags"))))) (DoExpr (ETuple (EApp (EApp (EVar "cjWithOverrideNotes") (EVar "notes")) (EVar "cj")) (EVar "hasErr") (EFieldAccess (EVar "front") "foDriven")))))))))
(DTypeSig true "judgeFile" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyCon "TextJudge"))))))
(DFunDef false "judgeFile" ((PVar "files") (PVar "allowInternal") (PTuple (PVar "runtimeSrc") (PVar "coreSrc")) (PVar "stdlibDir") (PVar "target") (PVar "text")) (EBlock (DoLet false true (PVar "read") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "target")) (EApp (EVar "Some") (EVar "text")) (EApp (EFieldAccess (EVar "files") "cfRead") (EVar "path"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EFieldAccess (EVar "files") "cfParse")) (EVar "read")) (EVar "target")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (arm (PCon "Err" (PVar "le")) () (EApp (EApp (EApp (EApp (EVar "loadJudgement") (EVar "stdlibDir")) (EVar "text")) (EVar "target")) (EVar "le"))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") PWild)) () (EBlock (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedFront") (EVar "files")) (EVar "allowInternal")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "stdlibDir")) (EVar "modsWithPath")) (ELam ((PVar "served") PWild) (EApp (EApp (EVar "CheckServedLibraries") (EVar "served")) (EVar "noStoredModules"))))) (DoExpr (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "entry")) (EApp (EApp (EVar "entryBucket") (EVar "entry")) (EFieldAccess (EVar "front") "foDiags")))) (EApp (EVar "last") (EVar "modsWithPath"))))))))))
(DTypeSig true "loadJudgement" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "loadJudgement" (PWild PWild PWild (PCon "LoadParseFailed" PWild PWild PWild)) (EListLit))
(DFunDef false "loadJudgement" ((PVar "stdlibDir") (PVar "text") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") PWild (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "text")) (EVar "target")) (EVar "le"))) (DoExpr (EIf (EBinOp "==" (EVar "file") (EVar "target")) (EListLit (EVar "d")) (EListLit)))))
(DTypeSig true "entryBucket" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "entryBucket" ((PTuple PWild (PVar "path") PWild) (PVar "buckets")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupAssoc") (EVar "path")) (EVar "buckets"))))
(DTypeSig false "checkedFront" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyFun (TyCon "ServedLibraries") (TyFun (TyCon "Bool") (TyCon "FrontPolicy"))) (TyEffect ("IO") None (TyApp (TyCon "FrontOutput") (TyCon "CheckDrive"))))))))))))
(DFunDef false "checkedFront" ((PVar "files") (PVar "allowInternal") (PVar "rsrc") (PVar "csrc") (PVar "target") (PVar "stdlibDir") (PVar "modsWithPath") (PVar "policyOf")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "mods") (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "modsWithPath"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PVar "served") (EApp (EApp (EFieldAccess (EVar "files") "cfSeed") (EVar "ownedStdlib")) (EVar "modsWithPath"))) (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "modsWithPath"))) (fa "diTrace" (EFieldAccess (EVar "files") "cfTrace"))))) (DoLet false false (PVar "headed") (EApp (EApp (EApp (EFieldAccess (EVar "files") "cfHeads") (EVar "inputs")) (EVar "served")) (EVar "modsWithPath"))) (DoLet false false (PVar "loaded") (EApp (EApp (EVar "optionOr") (EVar "modsWithPath")) (EVar "headed"))) (DoLet false false (PVar "unmemoed") (EIf (EApp (EVar "isSome") (EVar "headed")) (EFieldAccess (EVar "served") "slIds") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EVar "checkDriveReport") (EVar "chainKey"))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EVar "inputs")) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EApp (EApp (EVar "policyOf") (EVar "served")) (EApp (EVar "isSome") (EVar "headed")))) (fa "fiProgram" (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EVar "unmemoed")))))))))
(DTypeSig true "frontProgramOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "FrontProgram"))))
(DFunDef false "frontProgramOf" ((PList (PVar "m")) PWild) (EApp (EVar "FrontFile") (EVar "m")))
(DFunDef false "frontProgramOf" ((PVar "mods") (PVar "unmemoed")) (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EApp (EVar "desugarGraphSkipping") (EVar "unmemoed")) (EVar "mods"))))
(DTypeSig true "checkJsonText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool"))))))))
(DFunDef false "checkJsonText" ((PVar "stdlibDir") (PVar "rsrc") (PVar "csrc") (PVar "src")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EApp (EVar "Some") (EVar "src")) (EVar "None")))) (EVar "textEntry")) (EListLit (EVar "stdlibDir"))) (EVar "rsrc")) (EVar "csrc"))) (DoLet false false (PTuple (PVar "loaded") (PVar "analysis")) (EApp (EApp (EVar "keyedLoad") (EApp (EVar "stdlibExportsReader") (EListLit (EVar "stdlibDir")))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EVar "stdlibDir")))) (DoExpr (EMatch (EFieldAccess (EVar "loaded") "jlResult") (arm (PCon "Err" (PVar "le")) () (EBlock (DoLet false true (PVar "judge") (ELam ((PVar "path")) (ELam ((PVar "text")) (EApp (EApp (EVar "judgeQuery") (EApp (EVar "stdlibExportsReader") (EListLit (EVar "stdlibDir")))) (EApp (EApp (EVar "checkQuery") (ERecordUpdate (EVar "load") ((fa "plRead" (ELam ((PVar "asked")) (EIf (EBinOp "==" (EVar "asked") (EVar "path")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))) (fa "plCache" (EApp (EVar "Ref") (EListLit)))))) (EVar "stdlibDir")))))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cjLoadFailure") (EVar "judge")) (EVar "textEntry")) (EVar "src")) (EVar "stdlibDir")) (EVar "le")) (EVar "True"))))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") PWild)) () (EMatch (EVar "modsWithPath") (arm (PList (PTuple PWild PWild (PVar "decls"))) () (EApp (EApp (EApp (EApp (EVar "cjSingleParts") (EVar "textEntry")) (EVar "src")) (EVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "analysis") "paDiags")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "cjGraphParts") (EVar "textEntry")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "modsWithPath"))) (EFieldAccess (EVar "analysis") "paDiags")))))))))
(DTypeSig true "preludeDriveInputs" (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyCon "DriveInputs"))))))))
(DFunDef false "preludeDriveInputs" ((PVar "profile") (PVar "rsrc") (PVar "csrc") (PVar "flatEntry") (PVar "owned") (PVar "sibling")) (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EVar "profile")) (EVar "flatEntry")) (EVar "owned")) ((fa "diPreludeKey" (EApp (EVar "Some") (EApp (EApp (EVar "preludeGeneration") (EVar "rsrc")) (EVar "csrc")))) (fa "diSibling" (EVar "sibling")))))
(DTypeSig true "tcDiagText" (TyFun (TyCon "TcDiag") (TyCon "String")))
(DFunDef false "tcDiagText" ((PVar "d")) (EBlock (DoLet false false (PCon "Diag" PWild PWild PWild PWild (PVar "help") PWild PWild) (EApp (EVar "diagOfTypeError") (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EApp (EVar "diagOfTypeError") (EVar "d"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))
(DTypeSig true "reportErrorMessages" (TyFun (TyCon "TcReport") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reportErrorMessages" ((PVar "report")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PTuple PWild (PVar "errors") PWild))) (EApp (EApp (EVar "map") (EVar "tcDiagText")) (EVar "errors")))) (EFieldAccess (EVar "report") "trDiagnostics")))
(DTypeSig true "siblingPairsAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair")))))))
(DFunDef false "siblingPairsAt" ((PVar "path") (PVar "roots") (PVar "mods")) (EMatch (EApp (EVar "last") (EVar "mods")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "entry") PWild PWild)) () (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "own") PWild)) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "mods")) (EVar "mid")) (EIf (EBinOp "==" (EVar "mid") (EVar "entry")) (EVar "path") (EVar "own"))))) (EVar "mods")))))
(DTypeSig true "siblingTargetEnv" (TyCon "String"))
(DFunDef false "siblingTargetEnv" () (ELit (LString "MEDAKA_SIBLING_TARGET")))
(DTypeSig true "siblingPairsStanding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair")))))))
(DFunDef false "siblingPairsStanding" ((PVar "standIns") (PVar "roots") (PVar "mods")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "own") PWild)) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "mods")) (EVar "mid")) (EApp (EApp (EVar "standsForOr") (EVar "own")) (EVar "standIns"))))) (EVar "mods")))
(DTypeSig false "standsForOr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "standsForOr" ((PVar "own") (PVar "standIns")) (EApp (EApp (EVar "optionOr") (EVar "own")) (EApp (EApp (EVar "omLookup") (EApp (EVar "canonicalOrSelf") (EVar "own"))) (EVar "standIns"))))
(DTypeSig true "siblingStandInsEnv" (TyCon "String"))
(DFunDef false "siblingStandInsEnv" () (ELit (LString "MEDAKA_SIBLING_STANDINS")))
(DTypeSig true "standInText" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "standInText" ((PVar "rows")) (ELetGroup ((lgb "unlined" (clause ((PVar "path")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\t"))) (EVar "path"))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "path"))))))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "copy") (PVar "real"))) (EBinOp "||" (EApp (EVar "unlined") (EVar "copy")) (EApp (EVar "unlined") (EVar "real"))))) (EVar "rows")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "copy") (PVar "real"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "copy"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (EVar "rows"))) (ELit (LString "\n")))))))
(DTypeSig true "standInRows" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "standInRows" ((PVar "text")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc"))) (clause ((PCons (PVar "line") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "copy") (PVar "real")) () (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "copy")) (EVar "real")) (EVar "acc")))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "stand-in rows: not a `<copy>\\t<real>` line: ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))))))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "text")))) (EVar "omEmpty"))))
(DTypeSig true "cjLoadFailure" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "CheckJson"))))))))
(DFunDef false "cjLoadFailure" ((PVar "judge") (PVar "target") (PVar "src") (PVar "stdlibDir") (PVar "le")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "CjRendered") (EApp (EApp (EApp (EApp (EVar "cjParseErrJson") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonLoadErr") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "stdlibDir")) (EVar "le"))))))
(DTypeSig true "judgeQuery" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "judgeQuery" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PVar "analysis") (EApp (EApp (EVar "analyzeProjectResolved") (EVar "exportsFor")) (EVar "query"))) (DoExpr (EMatch (EFieldAccess (EVar "analysis") "paDiags") (arm (PList) () (EListLit)) (arm (PVar "buckets") () (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EFieldAccess (EVar "query") "pqLoad") "plEntry")) (EVar "buckets"))))))))
(DTypeSig true "cjGraphParts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool"))))))))
(DFunDef false "cjGraphParts" ((PVar "target") (PVar "stdlibDir") (PVar "mods") (PVar "results")) (EBlock (DoLet false false (PVar "hasErr") (EApp (EApp (EVar "anyList") (EVar "cjHasErrD")) (EVar "results"))) (DoLet false false (PVar "mainWarns") (EMatch (ETuple (EVar "hasErr") (EApp (EVar "lastDecls") (EVar "mods"))) (arm (PTuple (PCon "False") (PCon "Some" (PVar "edecls"))) () (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "edecls"))) (arm PWild () (EListLit)))) (DoLet false false (PVar "triples") (EApp (EApp (EVar "map") (EVar "readDiagSrc")) (EVar "results"))) (DoLet false false (PVar "root") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (DoLet false false (PVar "relTriples") (EApp (EApp (EVar "map") (EApp (EVar "relDiagTriple") (EVar "root"))) (EVar "triples"))) (DoLet false false (PVar "entryKey") (EApp (EApp (EVar "relDiagPath") (EVar "root")) (EVar "target"))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "entryKey")) (EApp (EApp (EApp (EVar "cjFoldIntoFile") (EVar "entryKey")) (EVar "mainWarns")) (EVar "relTriples"))) (EVar "hasErr")))))
(DTypeSig false "lastDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "lastDecls" ((PList)) (EVar "None"))
(DFunDef false "lastDecls" ((PList (PTuple PWild (PVar "ds")))) (EApp (EVar "Some") (EVar "ds")))
(DFunDef false "lastDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastDecls") (EVar "rest")))
(DTypeSig true "checkJsonLoadErr" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool")))))))))
(DFunDef false "checkJsonLoadErr" ((PVar "judge") (PVar "target") PWild PWild (PCon "LoadParseFailed" (PVar "mpath") (PVar "msrc") (PVar "pe"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "judgeInProject") (EVar "judge")) (EVar "target"))) (DoExpr (ETuple (EApp (EVar "CjRendered") (EApp (EApp (EApp (EApp (EVar "cjParseErrJson") (EVar "own")) (EVar "mpath")) (EVar "msrc")) (EVar "pe"))) (EVar "True")))))
(DFunDef false "checkJsonLoadErr" (PWild (PVar "target") (PVar "src") (PVar "stdlibDir") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") (PVar "fsrc") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "src")) (EVar "target")) (EVar "le"))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "target")) (EListLit (ETuple (EVar "file") (EVar "fsrc") (EListLit (EApp (EApp (EApp (EVar "withModulesHelp") (EVar "stdlibDir")) (EVar "le")) (EVar "d")))))) (EVar "True")))))
(DTypeSig true "withModulesHelp" (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyFun (TyCon "Diag") (TyEffect ("IO") None (TyCon "Diag"))))))
(DFunDef false "withModulesHelp" ((PVar "stdlibDir") (PCon "LoadUnknownModule" (PVar "mid") (PVar "importer") (PVar "site")) (PCon "Diag" (PVar "sev") (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") (PVar "loc") (PCon "None") (PVar "fix") (PVar "others"))) (EBlock (DoLet false false (PVar "projectRoot") (EApp (EApp (EVar "map") (EVar "findProjectRootOrSelf")) (EApp (EVar "entryDirectory") (EVar "importer")))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "option") (EVar "mid")) (ELam ((PTuple (PVar "src") PWild)) (EApp (EApp (EVar "importWritten") (EVar "mid")) (EApp (EVar "parseLocated") (EVar "src"))))) (EVar "site"))) (DoLet false false (PVar "help") (EMatch (EApp (EApp (EApp (EVar "missingModuleHelp") (EVar "projectRoot")) (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "written")) (arm (PCon "Some" (PVar "help")) () (EApp (EVar "Some") (EVar "help"))) (arm (PCon "None") () (EMatch (EApp (EVar "availableModulesText") (EVar "stdlibDir")) (arm (PLit (LString "")) () (EVar "None")) (arm (PVar "txt") () (EApp (EVar "Some") (EVar "txt"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EApp (EVar "Coded") (EVar "RModuleLoad"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "others")))))
(DFunDef false "withModulesHelp" (PWild PWild (PVar "d")) (EVar "d"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailureDiags" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "executedMainInputs" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" true) (mem "noServedLibraries" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" false) (mem "UsePath" true) (mem "UseMember" true) (mem "useMemberLocal" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false) (mem "parseLocated" false) (mem "parseLocatedResult" false) (mem "parseResult" false) (mem "ParseError" false) (mem "parseErrorDiagnostic" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false) (mem "checkDerives" false))))
(DUse false (UseGroup ("frontend" "resolve_repeats") ((mem "foldRepeats" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResError" true) (mem "ResolvedModule" false) (mem "ResolvedProgram" false) (mem "TrustClass" true) (mem "TrustClasses" false) (mem "assembleResolved" false) (mem "moduleClass" false) (mem "moduleTrusted" false) (mem "noClasses" false) (mem "ownClasses" false) (mem "ppResError" false) (mem "resErrorLoc" false) (mem "resErrorCode" false) (mem "resErrorDidYouMean" false) (mem "resErrorAroundName" false) (mem "otherPlaces" false) (mem "repeatsOf" false) (mem "resErrorHelp" false) (mem "resErrorText" false) (mem "resErrorIsPrivateName" false) (mem "resolvedModuleErrors" false) (mem "resolveFile" false) (mem "resolveGraph" false) (mem "resolveGraphWithCheckedLibraries" false) (mem "resolveGraphModule" false) (mem "resolvedCore" false) (mem "resolvedErrorsByFile" false) (mem "resolvedErrors" false) (mem "resolvedErrorsByModule" false) (mem "resolvedExports" false) (mem "resolvedExportTable" false) (mem "resolvedModules" false) (mem "resolvedPreludeKey" false) (mem "resolvedRuntime" false) (mem "restrictResolved" false) (mem "ResolveWalk" true) (mem "keyedWalk" false) (mem "fileDriveName" false) (mem "importedCtorDeclsStep" false) (mem "importerSubject" false) (mem "spellImports" false) (mem "withStdlibExports" false) (mem "hintableUnboundNames" false) (mem "exportedValueNames" false) (mem "exportedTypeNames" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false) (mem "ModuleExports" false) (mem "coreExports" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "partition" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false) (mem "containsAnyWord" false) (mem "containsWord" false) (mem "wordSetOf" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displaySource" false) (mem "displayText" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omFromNames" false) (mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromPairs" false) (mem "omKeys" false) (mem "omSize" false) (mem "omRestrict" false) (mem "restrictedPairs" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "checkGuardExhaustivenessWith" false) (mem "exhaustToLinesWith" false) (mem "topFunDefClauses" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "bindsLocalName" false) (mem "preludeStandaloneShadows" false) (mem "preludeStandaloneSet" false) (mem "preludeStandaloneShadowsWith" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "scopeOfFile" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "PubScheme" true) (mem "pubSchemes" false) (mem "TcReport" true) (mem "PartialAnalysis" true) (mem "partialAnalysis" false) (mem "noEntryTables" false) (mem "publishedEntrySchemes" false) (mem "pubSchemeIn" false) (mem "schemeLines" false) (mem "moduleSchemes" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true) (mem "chainFullKey" false) (mem "checkModulesChainReportFor" false) (mem "checkModulesEntryFullReportK" false) (mem "checkModulesPartialK" false) (mem "driveInputsFor" false) (mem "dropModSchemes" false) (mem "entrySplit" false) (mem "ModDiags" false) (mem "tcMsg" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" true) (mem "StepKeys" true) (mem "TraceSink" false) (mem "emptyDriveOutputs" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "chain_key") ((mem "interfaceRows" false) (mem "moduleRows" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "retainModuleInterfaces" false) (mem "moduleSourceKey" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "sourceNotUtf8Message" false) (mem "GraphJudged" false) (mem "JudgedLoad" true) (mem "LoadError" true) (mem "LoadedDecls" false) (mem "ModuleParser" false) (mem "OverrideNote" true) (mem "loadErrorSite" false) (mem "moduleNameOf" false) (mem "readsStdlib" false) (mem "loadErrorMessage" false) (mem "loadProgramFilesLocatedCachedNotesE" false) (mem "loadProgramFilesLocatedCachedSourcesJudgedE" false) (mem "loadedSourceOf" false) (mem "stdinEntry" false) (mem "textEntry" false) (mem "parseCachedLocated" false) (mem "loadProgramFilesUsing" false) (mem "dropPathTriple" false) (mem "projectTrust" false) (mem "stdlibOwnership" false) (mem "targetSearchRoots" false) (mem "nestedImportNote" false) (mem "availableModulesText" false) (mem "availableModulesHint" false) (mem "entryDirectory" false) (mem "importWritten" false) (mem "missingModuleHelp" false) (mem "availableModuleIds" false) (mem "moduleFileOf" false) (mem "modIdToPath" false) (mem "findProjectRootOrSelf" false) (mem "siblingPairFor" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "canonicalOrSelf" false))))
(DUse true (UseGroup ("driver" "loader") ((mem "siblingPairsOf" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "valueMainCandidate" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitNl" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "startsWith" false) (mem "anyList" false) (mem "allList" false) (mem "filterList" false) (mem "contains" false) (mem "joinDot" false) (mem "lenKey" false) (mem "reverseL" false))))
(DUse false (UseGroup ("support" "timer") ((mem "takePerfSink" false) (mem "peekPerfSink" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "defectCode" false) (mem "defectMessage" false) (mem "defectOrigin" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" false) (mem "originPosition" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "render" false))))
(DUse true (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Fix" true) (mem "Diag" true) (mem "Places" true) (mem "DiagId" true) (mem "mkDiag" false) (mem "diagIdText" false) (mem "diagIdKind" false) (mem "diagIdIsSyntax" false) (mem "eachPlace" false) (mem "messageText" false) (mem "repeatOf" false) (mem "shownDiag" false))))
(DTypeSig false "didYouMeanFix" (TyFun (TyCon "ResError") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "didYouMeanFix" ((PVar "e") (PVar "bad") (PVar "sug") (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EIf (EBinOp "||" (EApp (EVar "resErrorAroundName") (EVar "e")) (EBinOp "&&" (EApp (EVar "resErrorIsPrivateName") (EVar "e")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "sl")) (EBinOp "==" (EVar "ec") (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "bad")))))))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "Fix") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "sl")) (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "bad"))))) (EVar "sug")))))
(DTypeSig true "resErrorHelpFix" (TyFun (TyCon "ResError") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix")))))
(DFunDef false "resErrorHelpFix" ((PVar "e")) (EMatch (EApp (EVar "resErrorDidYouMean") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "bad") (PVar "sug"))) () (EBlock (DoLet false false (PVar "fix") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "resErrorLoc") (EVar "e"))) (ELam ((PVar "l")) (EApp (EApp (EApp (EApp (EVar "didYouMeanFix") (EVar "e")) (EVar "bad")) (EVar "sug")) (EVar "l"))))) (DoExpr (ETuple (EApp (EVar "resErrorHelp") (EVar "e")) (EVar "fix"))))) (arm (PCon "None") () (ETuple (EApp (EVar "resErrorHelp") (EVar "e")) (EVar "None")))))
(DTypeSig true "resDiagText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resDiagText" ((PVar "e")) (EApp (EVar "resErrorText") (EApp (EApp (EVar "spellImports") (EVar "moduleNameOf")) (EVar "e"))))
(DTypeSig true "diagOfResError" (TyFun (TyCon "ResError") (TyCon "Diag")))
(DFunDef false "diagOfResError" ((PVar "err")) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "spellImports") (EVar "moduleNameOf")) (EVar "err"))) (DoLet false false (PTuple (PVar "help") (PVar "fix")) (EApp (EVar "resErrorHelpFix") (EVar "e"))) (DoLet false false (PTuple (PVar "reported") (PVar "places")) (EMatch (EVar "e") (arm (PCon "Repeated" (PVar "first") (PVar "others")) () (ETuple (EVar "first") (EApp (EApp (EVar "AlsoAt") (EApp (EVar "otherPlaces") (EVar "e"))) (EApp (EApp (EMethodRef "map") (EVar "diagOfRepeat")) (EApp (EVar "repeatsOf") (EVar "e")))))) (arm PWild () (ETuple (EVar "e") (EVar "Alone"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EApp (EVar "resErrorCode") (EVar "e")))) (EApp (EVar "ppResError") (EVar "reported"))) (EApp (EVar "resErrorLoc") (EVar "e"))) (EVar "help")) (EVar "fix")) (EVar "places")))))
(DTypeSig false "diagOfRepeat" (TyFun (TyTuple (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "Diag")))
(DFunDef false "diagOfRepeat" ((PTuple (PVar "e") (PVar "help"))) (EBlock (DoLet false false (PTuple PWild (PVar "fix")) (EApp (EVar "resErrorHelpFix") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EApp (EVar "resErrorCode") (EVar "e")))) (EApp (EVar "ppResError") (EVar "e"))) (EApp (EVar "resErrorLoc") (EVar "e"))) (EVar "help")) (EVar "fix")) (EVar "Alone")))))
(DTypeSig true "hintResErrors" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "hintResErrors" ((PVar "exportsFor") (PVar "errs")) (EApp (EVar "foldRepeats") (EMatch (EApp (EVar "hintableUnboundNames") (EVar "errs")) (arm (PList) () (EVar "errs")) (arm (PVar "names") () (EApp (EApp (EVar "withStdlibExports") (EApp (EVar "exportsFor") (EVar "names"))) (EVar "errs"))))))
(DTypeSig true "noStdlibExports" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "noStdlibExports" (PWild) (EListLit))
(DTypeSig true "stdlibExportsReader" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibExportsReader" ((PVar "roots") (PVar "names")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "stdlibDir")) () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "sourcesMentioning") (EVar "stdlibDir")) (EApp (EVar "availableModuleIds") (EVar "stdlibDir"))) (EVar "names")) (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "src"))) (EApp (EApp (EApp (EVar "exportsNamed") (EVar "names")) (EVar "mid")) (EApp (EApp (EVar "keptExports") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "")))) (EVar "src")))))) (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EVar "readsStdlib") (EVar "roots")) (EVar "mid"))))))))
(DTypeSig false "stdlibExportsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "stdlibExportsRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "keptExports" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "keptExports" ((PVar "key") (PVar "src")) (EBlock (DoLet false true (PVar "parse") (ELam (PWild) (EBlock (DoLet false false (PVar "exported") (EApp (EVar "moduleExports") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "stdlibExportsRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "src") (EVar "exported"))) (EUnOp "!" (EVar "stdlibExportsRef"))))) (DoExpr (EVar "exported"))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EVar "stdlibExportsRef"))) (arm (PCon "Some" (PTuple (PVar "parsed") (PVar "exported"))) () (EIf (EBinOp "==" (EVar "parsed") (EVar "src")) (EVar "exported") (EApp (EVar "parse") (ELit LUnit)))) (arm (PCon "None") () (EApp (EVar "parse") (ELit LUnit)))))))
(DTypeSig true "sourcesMentioning" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "sourcesMentioning" (PWild PWild (PList)) (EListLit))
(DFunDef false "sourcesMentioning" ((PVar "root") (PVar "ids") (PVar "names")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "sourceMentioning") (EVar "root")) (EVar "names")) (EApp (EVar "spellsOneOf") (EVar "names")))) (EVar "ids")))
(DTypeSig false "spellsOneOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "spellsOneOf" ((PVar "names")) (EIf (EBinOp "<" (EApp (EVar "listLen") (EVar "names")) (ELit (LInt 16))) (ELam ((PVar "src")) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "spellsName") (EVar "n")) (EVar "src")))) (EVar "names"))) (EBlock (DoLet false false (PTuple (PVar "words") (PVar "others")) (EApp (EApp (EVar "partition") (EVar "isWord")) (EVar "names"))) (DoLet false false (PVar "sought") (EApp (EVar "wordSetOf") (EVar "words"))) (DoExpr (ELam ((PVar "src")) (EBinOp "||" (EApp (EApp (EVar "containsAnyWord") (EVar "sought")) (EVar "src")) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "spellsName") (EVar "n")) (EVar "src")))) (EVar "others"))))))))
(DTypeSig false "sourceMentioning" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "sourceMentioning" ((PVar "root") (PVar "names") (PVar "spelled") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EListLit (EVar "root"))) (EVar "mid")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "file")) () (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Ok" (PVar "src")) () (EIf (EBinOp "||" (EApp (EApp (EVar "namesModule") (EVar "names")) (EVar "mid")) (EApp (EVar "spelled") (EVar "src"))) (EListLit (ETuple (EVar "mid") (EVar "src"))) (EListLit))) (arm (PCon "Err" PWild) () (EListLit))))))
(DTypeSig false "namesModule" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "namesModule" ((PVar "names") (PVar "mid")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "mid")) (EVar "names")) (EApp (EApp (EVar "contains") (EApp (EVar "moduleQualifier") (EVar "mid"))) (EVar "names"))))
(DTypeSig false "spellsName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "spellsName" ((PVar "n") (PVar "src")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "n")) (EVar "src"))) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isWord") (EVar "n"))) (EApp (EApp (EVar "containsWord") (EVar "n")) (EVar "src")))))
(DTypeSig false "isWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWord" ((PVar "n")) (EApp (EApp (EDictApp "all") (EVar "isIdentChar")) (EApp (EVar "stringToChars") (EVar "n"))))
(DTypeSig true "exportsAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "exportsAmong" ((PVar "names") (PVar "srcs")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "moduleExportsAmong") (EVar "names"))) (EVar "srcs")))
(DTypeSig false "moduleExportsAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "moduleExportsAmong" ((PVar "names") (PTuple (PVar "mid") (PVar "src"))) (EApp (EApp (EApp (EVar "exportsNamed") (EVar "names")) (EVar "mid")) (EApp (EVar "moduleExports") (EVar "src"))))
(DTypeSig false "moduleExports" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "moduleExports" ((PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "exportedValueNames") (EVar "decls")) (EApp (EVar "exportedTypeNames") (EVar "decls")))))))
(DTypeSig false "exportsNamed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "exportsNamed" (PWild PWild (PCon "None")) (EListLit))
(DFunDef false "exportsNamed" ((PVar "names") (PVar "mid") (PCon "Some" (PVar "exported"))) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "names")))) (EVar "exported")) (arm (PList) () (EIf (EApp (EApp (EVar "namesModule") (EVar "names")) (EVar "mid")) (EListLit (ETuple (EVar "mid") (EListLit))) (EListLit))) (arm (PVar "found") () (EListLit (ETuple (EVar "mid") (EVar "found"))))))
(DTypeSig true "diagOfTypeError" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfTypeError" ((PCon "TcDiag" (PVar "code") PWild (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EApp (EApp (EMethodRef "map") (EVar "fixOfLocRepl")) (EVar "fix"))) (EApp (EApp (EVar "placesOf") (EVar "diagOfTypeError")) (EVar "behind"))))
(DTypeSig false "placesOf" (TyFun (TyFun (TyCon "TcDiag") (TyCon "Diag")) (TyFun (TyCon "Behind") (TyCon "Places"))))
(DFunDef false "placesOf" ((PVar "toDiag") (PCon "TcAlsoAt" (PVar "clause") (PVar "others"))) (EApp (EApp (EVar "AlsoAt") (EVar "clause")) (EApp (EApp (EMethodRef "map") (EVar "toDiag")) (EVar "others"))))
(DFunDef false "placesOf" (PWild (PCon "TcClash" PWild)) (EVar "Alone"))
(DFunDef false "placesOf" (PWild (PCon "TcAlone")) (EVar "Alone"))
(DTypeSig false "fixOfLocRepl" (TyFun (TyTuple (TyCon "Loc") (TyCon "String")) (TyCon "Fix")))
(DFunDef false "fixOfLocRepl" ((PTuple (PVar "l") (PVar "r"))) (EApp (EApp (EVar "Fix") (EVar "l")) (EVar "r")))
(DTypeSig false "diagOfTypeWarning" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfTypeWarning" ((PCon "TcDiag" (PVar "code") PWild (PVar "loc") (PVar "w") (PVar "help") PWild PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevWarning")) (EApp (EVar "Coded") (EVar "code"))) (EApp (EVar "stripWarnPrefix") (EVar "w"))) (EVar "loc")) (EVar "help")) (EVar "None")) (EVar "Alone")))
(DTypeSig true "diagKind" (TyFun (TyCon "Severity") (TyFun (TyCon "DiagId") (TyCon "String"))))
(DFunDef false "diagKind" ((PCon "SevError") (PVar "code")) (EApp (EVar "diagIdKind") (EVar "code")))
(DFunDef false "diagKind" ((PCon "SevWarning") (PVar "code")) (EIf (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "code")) (ELit (LString "lint"))) (ELit (LString "lint")) (EIf (EVar "otherwise") (ELit (LString "warning")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ppSeverity" (TyFun (TyCon "Severity") (TyCon "String")))
(DFunDef false "ppSeverity" ((PCon "SevError")) (ELit (LString "error")))
(DFunDef false "ppSeverity" ((PCon "SevWarning")) (ELit (LString "warning")))
(DTypeSig true "ppDiag" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "ppDiag" ((PAs "d" (PCon "Diag" (PVar "sev") PWild PWild PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayText") (EApp (EVar "messageText") (EVar "d"))))) (ELit (LString ""))))
(DTypeSig true "ppDiagCli" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagCli" ((PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppDiagCliSrc") (ELit (LString ""))) (EVar "file")) (EVar "diag")))
(DTypeSig true "ppDiagCliSrc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppDiagCliSrc" ((PVar "src") (PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file")) (EVar "diag")))
(DTypeSig true "ppDiagCliLines" (TyFun (TyCon "SrcLines") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppDiagCliLines" ((PVar "srcLines") (PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppShownDiag") (EVar "srcLines")) (EVar "file")) (EApp (EVar "shownDiag") (EVar "diag"))))
(DTypeSig false "ppShownDiag" (TyFun (TyCon "SrcLines") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppShownDiag" ((PVar "srcLines") (PVar "file") (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild PWild)) (PVar "help") PWild PWild))) (EBlock (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "nthLineChars") (EVar "srcLines")) (EVar "sl")) (arm (PCon "None") () (EBinOp "++" (EVar "header") (EApp (EVar "helpLine") (EVar "help")))) (arm (PCon "Some" (PVar "line")) () (EBlock (DoLet false false (PTuple (PVar "shown") (PVar "caret")) (EApp (EApp (EVar "echoWindow") (EVar "line")) (EVar "sc"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "header"))) (ELit (LString "\n  |\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "\n  | "))) (EApp (EVar "$core.display") (EApp (EVar "spaces") (EVar "caret")))) (ELit (LString "^"))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))))))
(DFunDef false "ppShownDiag" (PWild PWild (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "None") (PVar "help") PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": <unknown location>: "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))
(DTypeSig false "echoWindow" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "echoWindow" ((PVar "line") (PVar "col")) (ELetGroup ((lgb "len" (clause () (EApp (EVar "arrayLength") (EVar "line")))) (lgb "part" (clause ((PVar "from") (PVar "to")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "from")) (EVar "to")) (EVar "line")))))) (EIf (EBinOp "<=" (EVar "len") (EVar "echoLimit")) (ETuple (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (ELit (LInt 0))) (EVar "len"))) (EApp (EVar "stringLength") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (ELit (LInt 0))) (EVar "col"))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "from") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EApp (EApp (EMethodRef "min") (EBinOp "-" (EVar "col") (EBinOp "/" (EVar "echoWidth") (ELit (LInt 2))))) (EBinOp "-" (EVar "len") (EVar "echoWidth"))))) (DoLet false false (PVar "to") (EBinOp "+" (EVar "from") (EVar "echoWidth"))) (DoLet false false (PVar "before") (EIf (EBinOp ">" (EVar "from") (ELit (LInt 0))) (ELit (LString "...")) (ELit (LString "")))) (DoLet false false (PVar "after") (EIf (EBinOp "<" (EVar "to") (EVar "len")) (ELit (LString "...")) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (EVar "from")) (EVar "to"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "after"))) (ELit (LString ""))) (EBinOp "+" (EApp (EVar "stringLength") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (EVar "from")) (EApp (EApp (EMethodRef "max") (EVar "from")) (EVar "col"))))) (EApp (EVar "stringLength") (EVar "before")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "echoLimit" (TyCon "Int"))
(DFunDef false "echoLimit" () (ELit (LInt 200)))
(DTypeSig false "echoWidth" (TyCon "Int"))
(DFunDef false "echoWidth" () (ELit (LInt 160)))
(DTypeSig true "ppDiagCliOfFile" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagCliOfFile" ((PVar "file") (PVar "diag")) (EMatch (EApp (EVar "shownDiag") (EVar "diag")) (arm (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild PWild (PVar "help") PWild PWild)) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))
(DTypeSig false "helpLine" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "helpLine" ((PCon "None")) (ELit (LString "")))
(DFunDef false "helpLine" ((PCon "Some" (PVar "h"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\n  help: ")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString ""))))
(DTypeSig true "renderTcDiags" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "renderTcDiags" ((PVar "pathMap") (PVar "ds")) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "ds")) (EListLit)))
(DTypeSig false "renderTcDiagsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "renderTcDiagsGo" (PWild (PList) PWild) (EListLit))
(DFunDef false "renderTcDiagsGo" ((PVar "pathMap") (PCons (PTuple (PVar "mid") (PVar "d")) (PVar "rest")) (PVar "cache")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "pathMap")) (arm (PCon "Some" (PVar "file")) () (EBlock (DoLet false false (PTuple (PVar "lines") (PVar "cache2")) (EApp (EApp (EVar "srcLinesCached") (EVar "file")) (EVar "cache"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "lines")) (EVar "file")) (EApp (EVar "diagOfTypeError") (EVar "d"))) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "rest")) (EVar "cache2")))))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "noSrcLines")) (EBinOp "++" (EBinOp "++" (ELit (LString "(module ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ")")))) (EApp (EVar "diagOfTypeError") (EVar "d"))) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "rest")) (EVar "cache"))))))
(DTypeSig false "srcLinesCached" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))) (TyEffect ("IO") None (TyTuple (TyCon "SrcLines") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))))))))
(DFunDef false "srcLinesCached" ((PVar "file") (PVar "cache")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "file")) (EVar "cache")) (arm (PCon "Some" (PVar "ls")) () (ETuple (EVar "ls") (EVar "cache"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ls") (EApp (EVar "srcLinesArr") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (ETuple (EVar "ls") (EBinOp "::" (ETuple (EVar "file") (EVar "ls")) (EVar "cache"))))))))
(DTypeSig true "hintResErrorPairs" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "hintResErrorPairs" ((PVar "exportsFor") (PVar "pairs")) (EMatch (EApp (EVar "hintableUnboundNames") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "pairs"))) (arm (PList) () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EVar "foldRepeats") (EVar "errs"))))) (EVar "pairs"))) (arm (PVar "names") () (EBlock (DoLet false false (PVar "exports") (EApp (EVar "exportsFor") (EVar "names"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EVar "foldRepeats") (EApp (EApp (EVar "withStdlibExports") (EVar "exports")) (EVar "errs")))))) (EVar "pairs")))))))
(DTypeSig true "ppResolveErrorsByFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "ppResolveErrorsByFile" ((PVar "pairs")) (EApp (EVar "ppDiagBuckets") (EApp (EApp (EMethodRef "map") (EVar "resolveBucket")) (EVar "pairs"))))
(DTypeSig true "ppDiagBuckets" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "ppDiagBuckets" ((PVar "buckets")) (EApp (EVar "joinNl") (EApp (EVar "ppDiagBucketLines") (EVar "buckets"))))
(DTypeSig false "ppDiagBucketLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ppDiagBucketLines" ((PList)) (EListLit))
(DFunDef false "ppDiagBucketLines" ((PCons (PTuple PWild (PList)) (PVar "rest"))) (EApp (EVar "ppDiagBucketLines") (EVar "rest")))
(DFunDef false "ppDiagBucketLines" ((PCons (PTuple (PVar "file") (PVar "diags")) (PVar "rest"))) (EBlock (DoLet false false (PVar "srcLines") (EApp (EVar "srcLinesArr") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EVar "srcLines")) (EVar "file"))) (EVar "diags")) (EApp (EVar "ppDiagBucketLines") (EVar "rest"))))))
(DTypeSig true "displayPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "displayPath" ((PVar "path")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "path")) (EApp (EVar "displayText") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path"))) (EIf (EVar "otherwise") (EApp (EVar "displayText") (EVar "path")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "spaces" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "spaces" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EIf (EVar "otherwise") (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LChar " ")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Abstract "SrcLines" () ((variant "SrcLines" (ConPos (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char"))))))) ())
(DTypeSig true "srcLinesArr" (TyFun (TyCon "String") (TyCon "SrcLines")))
(DFunDef false "srcLinesArr" ((PVar "src")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EVar "SrcLines") (EVar "src")) (EApp (EVar "arrayFromList") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EApp (EVar "lineStartsFrom") (EVar "bytes")) (EApp (EVar "byteBlockLength") (EVar "bytes"))) (ELit (LInt 0)))))) (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EApp (EVar "arrayFromList") (EListLit))))))))
(DTypeSig false "noSrcLines" (TyCon "SrcLines"))
(DFunDef false "noSrcLines" () (EApp (EApp (EApp (EVar "SrcLines") (ELit (LString ""))) (EApp (EVar "arrayFromList") (EListLit))) (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EApp (EVar "arrayFromList") (EListLit))))))
(DTypeSig false "lineStartsFrom" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "lineStartsFrom" ((PVar "bytes") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EBinOp "==" (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bytes")) (ELit (LInt 10))) (EBinOp "::" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "nthLineChars" (TyFun (TyCon "SrcLines") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Char"))))))
(DFunDef false "nthLineChars" ((PCon "SrcLines" (PVar "src") (PVar "starts") (PVar "kept")) (PVar "n")) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 1))) (EBinOp ">" (EVar "n") (EApp (EVar "arrayLength") (EVar "starts")))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "fst") (EUnOp "!" (EVar "kept"))) (EVar "n")) (EApp (EVar "Some") (EApp (EVar "snd") (EUnOp "!" (EVar "kept")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "end") (EIf (EBinOp "<" (EVar "n") (EApp (EVar "arrayLength") (EVar "starts"))) (EBinOp "-" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "n")) (EVar "starts")) (ELit (LInt 1))) (EApp (EVar "stringByteLength") (EVar "src")))) (DoLet false false (PVar "line") (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "starts"))) (EVar "end")) (EVar "src")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (ETuple (EVar "n") (EVar "line")))) (DoExpr (EApp (EVar "Some") (EVar "line")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "analyze" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "analyze" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "progSrc")) (EApp (EApp (EApp (EApp (EApp (EVar "analyzeFrom") (EVar "noStdlibExports")) (ELit (LString ""))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EVar "parse") (EVar "progSrc"))))
(DData Private "SurfaceAnalysis" () ((variant "SurfaceAnalysis" (ConNamed (field "surfaceDiags" (TyApp (TyCon "List") (TyCon "Diag"))) (field "resolveClean" (TyCon "Bool")) (field "surfaceResolved" (TyCon "ResolvedProgram"))))) ())
(DTypeSig true "analyzeFrom" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "analyzeFrom" ((PVar "exportsFor") (PVar "modName") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "raw")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileFront") (EVar "exportsFor")) (EVar "modName")) (EVar "False")) (EVar "True")) (EVar "TrustNoProject")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "raw")) "foDiags")))
(DTypeSig true "fileFront" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "TrustClass") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "FrontOutput") (TyCon "CheckDrive"))))))))))))
(DFunDef false "fileFront" ((PVar "exportsFor") (PVar "modName") (PVar "ofStdlib") (PVar "allowInternal") (PVar "cls") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "raw")) (EApp (EApp (EApp (EVar "frontEnd") (EVar "exportsFor")) (EApp (EVar "checkDriveReport") (ELit (LString "")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "ofStdlib")) (EListLit))) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EListLit)) (fa "fiClasses" (EApp (EVar "ownClasses") (EVar "cls"))) (fa "fiRuntimeSrc" (EVar "runtimeSrc")) (fa "fiCoreSrc" (EVar "coreSrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EVar "FrontFile") (ETuple (EVar "modName") (ELit (LString "")) (EVar "raw"))))))))
(DData Public "CheckDrive" () ((variant "CheckDrive" (ConNamed (field "cdEntrySchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "cdCoreSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "cdOutputs" (TyCon "DriveOutputs")) (field "cdMods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "cdPaths" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "cdModuleSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))) (field "cdStdlibOwned" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "CheckDump" () ((variant "CheckDump" (ConNamed (field "cdLines" (TyApp (TyCon "List") (TyCon "String"))) (field "cdDrive" (TyCon "CheckDrive"))))) ())
(DTypeSig false "graphCheckDrive" (TyFun (TyCon "TcReport") (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "CheckDrive"))))))
(DFunDef false "graphCheckDrive" ((PVar "r") (PVar "outputs") (PVar "modPairs") (PVar "paths")) (ERecordCreate "CheckDrive" ((fa "cdEntrySchemes" (EApp (EVar "pubSchemes") (EApp (EVar "publishedEntrySchemes") (EApp (EApp (EMethodRef "map") (EVar "modOwnSchemes")) (EFieldAccess (EVar "r") "trDiagnostics"))))) (fa "cdCoreSchemes" (EApp (EVar "pubSchemes") (EFieldAccess (EFieldAccess (EVar "r") "trPartial") "paCore"))) (fa "cdOutputs" (EVar "outputs")) (fa "cdMods" (EVar "modPairs")) (fa "cdPaths" (EVar "paths")) (fa "cdModuleSchemes" (EApp (EVar "moduleSchemes") (EVar "r"))) (fa "cdStdlibOwned" (EListLit)))))
(DTypeSig false "modOwnSchemes" (TyFun (TyCon "ModDiags") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))))
(DFunDef false "modOwnSchemes" ((PTuple (PVar "mid") (PTuple (PVar "schemes") PWild PWild))) (ETuple (EVar "mid") (EVar "schemes")))
(DTypeSig true "judgedInputs" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "DriveInputs"))))
(DFunDef false "judgedInputs" ((PVar "inputs") (PVar "modules")) (EIf (EBinOp "==" (EFieldAccess (EVar "inputs") "diProfileName") (ELit (LString ""))) (EVar "inputs") (EApp (EApp (EApp (EVar "executedMainInputs") (EVar "inputs")) (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (ELit (LString "runMain")))))) (EVar "modules"))))
(DTypeSig true "checkReportOf" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "String") (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DFunDef false "checkReportOf" ((PVar "steps") (PVar "chainKey") (PVar "original")) (EBlock (DoLet false false (PVar "d") (ERecordUpdate (EVar "original") ((fa "fdInputs" (EApp (EApp (EVar "judgedInputs") (EFieldAccess (EVar "original") "fdInputs")) (EApp (EVar "resolvedModules") (EFieldAccess (EVar "original") "fdResolved"))))))) (DoLet false false (PVar "r") (EFieldAccess (EVar "d") "fdResolved")) (DoLet false false (PVar "core") (EApp (EVar "resolvedCore") (EVar "r"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "d") "fdMods") (EApp (EVar "resolvedModules") (EVar "r"))) (arm (PTuple (PList) (PList (PVar "up"))) () (EApp (EApp (EApp (EVar "checkModulesEntryFullReportK") (EFieldAccess (EVar "d") "fdInputs")) (EApp (EApp (EVar "valueMainCandidate") (EVar "core")) (EListLit (EVar "up")))) (EVar "r"))) (arm (PTuple (PVar "mods") (PVar "pairs")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChainReport") (EVar "steps")) (EFieldAccess (EVar "d") "fdInputs")) (EApp (EApp (EVar "valueMainCandidate") (EVar "core")) (EVar "pairs"))) (EVar "chainKey")) (EVar "mods")) (EVar "r")))))))
(DTypeSig true "checkDriveReport" (TyFun (TyCon "String") (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "CheckDrive") (TyCon "TcReport") (TyCon "DriveOutputs")))))
(DFunDef false "checkDriveReport" ((PVar "chainKey") (PVar "d")) (EApp (EApp (EApp (EVar "checkDriveReportWith") (EVar "NoSteps")) (EVar "chainKey")) (EVar "d")))
(DTypeSig true "checkDriveReportWith" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "String") (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "CheckDrive") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DFunDef false "checkDriveReportWith" ((PVar "steps") (PVar "chainKey") (PVar "d")) (EBlock (DoLet false false (PTuple (PVar "r") (PVar "outputs")) (EApp (EApp (EApp (EVar "checkReportOf") (EVar "steps")) (EVar "chainKey")) (EVar "d"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "checkDriveOf") (EApp (EVar "omKeys") (EFieldAccess (EFieldAccess (EVar "d") "fdInputs") "diStdlibOwned"))) (EFieldAccess (EVar "d") "fdMods")) (EFieldAccess (EVar "d") "fdResolved")) (EVar "r")) (EVar "outputs")) (EVar "r") (EVar "outputs")))))
(DTypeSig true "checkDriveOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "TcReport") (TyFun (TyCon "DriveOutputs") (TyCon "CheckDrive")))))))
(DFunDef false "checkDriveOf" ((PVar "owned") (PVar "mods") (PVar "resolved") (PVar "r") (PVar "outputs")) (EMatch (ETuple (EVar "mods") (EApp (EVar "resolvedModules") (EVar "resolved"))) (arm (PTuple (PList) (PList (PVar "up"))) () (EBlock (DoLet false false (PTuple (PVar "coreSchemes") (PVar "schemes") PWild PWild) (EApp (EVar "entrySplit") (EVar "r"))) (DoExpr (ERecordCreate "CheckDrive" ((fa "cdEntrySchemes" (EApp (EVar "pubSchemes") (EVar "schemes"))) (fa "cdCoreSchemes" (EApp (EVar "pubSchemes") (EVar "coreSchemes"))) (fa "cdOutputs" (EVar "outputs")) (fa "cdMods" (EListLit (EVar "up"))) (fa "cdPaths" (EListLit)) (fa "cdModuleSchemes" (EApp (EVar "moduleSchemes") (EVar "r"))) (fa "cdStdlibOwned" (EVar "owned"))))))) (arm (PTuple PWild (PVar "pairs")) () (ERecordUpdate (EApp (EApp (EApp (EApp (EVar "graphCheckDrive") (EVar "r")) (EVar "outputs")) (EVar "pairs")) (EApp (EApp (EMethodRef "map") (EVar "modIdToPath")) (EVar "mods"))) ((fa "cdStdlibOwned" (EVar "owned")))))))
(DTypeSig true "checkFrontDrive" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "CheckDump") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DFunDef false "checkFrontDrive" ((PVar "target") (PVar "roots") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "checkFrontDriveWith") (EVar "NoSteps")) (EVar "target")) (EVar "roots")) (EVar "d")))
(DTypeSig true "checkFrontDriveWith" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "CheckDump") (TyCon "TcReport") (TyCon "DriveOutputs")))))))
(DFunDef false "checkFrontDriveWith" ((PVar "steps") (PVar "target") (PVar "roots") (PVar "d")) (EBlock (DoLet false false (PTuple (PVar "drive") (PVar "r") (PVar "outputs")) (EApp (EApp (EApp (EVar "checkDriveReportWith") (EVar "steps")) (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (EVar "d"))) (DoLet false false (PVar "lines") (EMatch (ETuple (EFieldAccess (EVar "d") "fdMods") (EApp (EVar "resolvedModules") (EFieldAccess (EVar "d") "fdResolved"))) (arm (PTuple (PList) (PList PWild)) () (EBlock (DoLet false false (PTuple PWild (PVar "schemes") PWild (PVar "tcWarns")) (EApp (EVar "entrySplit") (EVar "r"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EVar "option") (EVar "identity")) (EVar "scopeOfFile")) (EFieldAccess (EVar "d") "fdFileModule")) (EFieldAccess (EFieldAccess (EVar "r") "trPartial") "paTypeScope"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "schemeLines") (EVar "scope")) (EVar "schemes")) (EApp (EApp (EMethodRef "map") (EVar "tcMsg")) (EVar "tcWarns")))))) (arm PWild () (EListLit)))) (DoExpr (ETuple (ERecordCreate "CheckDump" ((fa "cdLines" (EVar "lines")) (fa "cdDrive" (EVar "drive")))) (EVar "r") (EVar "outputs")))))
(DTypeSig false "moduleBindsOtherwise" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "moduleBindsOtherwise" ((PVar "decls")) (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "topBindsOtherwise")) (EApp (EVar "topFunDefClauses") (EVar "decls"))) (EApp (EApp (EVar "bindsLocalName") (ELit (LString "otherwise"))) (EVar "decls"))))
(DTypeSig false "topBindsOtherwise" (TyFun (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyCon "Bool")))
(DFunDef false "topBindsOtherwise" ((PTuple (PVar "name") (PTuple (PVar "pats") (PVar "body")))) (EBinOp "&&" (EApp (EVar "isOtherwise") (EVar "name")) (EApp (EVar "not") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "pats")) (EApp (EVar "exprIsTrue") (EVar "body"))))))
(DTypeSig false "exprIsTrue" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "exprIsTrue" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "exprIsTrue") (EVar "e")))
(DFunDef false "exprIsTrue" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "exprIsTrue") (EVar "e")))
(DFunDef false "exprIsTrue" ((PCon "EVar" (PLit (LString "True")))) (EVar "True"))
(DFunDef false "exprIsTrue" ((PCon "ELit" (PCon "LBool" (PCon "True")))) (EVar "True"))
(DFunDef false "exprIsTrue" (PWild) (EVar "False"))
(DTypeSig false "otherwiseBoundIn" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "otherwiseBoundIn" ((PVar "decls")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam (PWild) (EApp (EApp (EVar "memoBindsOtherwise") (EVar "memo")) (EVar "decls"))))))
(DTypeSig false "memoBindsOtherwise" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "memoBindsOtherwise" ((PVar "memo") (PVar "decls")) (EMatch (EUnOp "!" (EVar "memo")) (arm (PCon "Some" (PVar "bound")) () (EVar "bound")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "bound") (EApp (EVar "moduleBindsOtherwise") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "memo")) (EApp (EVar "Some") (EVar "bound")))) (DoExpr (EVar "bound"))))))
(DTypeSig true "checkedGuardWarnings" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "checkedGuardWarnings" ((PVar "resErrs") (PVar "oracleDecls") (PVar "checked")) (EBlock (DoLet false false (PVar "rejected") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "rejectedCtorSpelling")) (EVar "resErrs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkGuardExhaustivenessWith") (EApp (EVar "otherwiseBoundIn") (EVar "checked"))) (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "rejected")))) (EVar "oracleDecls")) (EVar "checked")))))
(DTypeSig false "rejectedCtorSpelling" (TyFun (TyCon "ResError") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rejectedCtorSpelling" ((PCon "UnknownConstructor" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "TypeOnlyCtor" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "NewtypeCtorUnbound" (PVar "n") PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "AbstractCtorUnbound" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "AbstractCtorImport" (PVar "n") PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "CtorTypeNotImported" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" ((PCon "AmbiguousConstructor" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "rejectedCtorSpelling" (PWild) (EListLit))
(DTypeSig true "checkedGuardLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "checkedGuardLines" ((PVar "oracleDecls") (PVar "checked")) (EApp (EApp (EApp (EVar "exhaustToLinesWith") (EApp (EVar "otherwiseBoundIn") (EVar "checked"))) (EVar "oracleDecls")) (EVar "checked")))
(DTypeSig false "isOtherwise" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isOtherwise" ((PVar "n")) (EBinOp "==" (EVar "n") (ELit (LString "otherwise"))))
(DTypeSig false "analyzeSurface" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyCon "SurfaceAnalysis")))))))))
(DFunDef false "analyzeSurface" ((PVar "exportsFor") (PVar "modName") (PVar "driveName") (PVar "walk") (PVar "raw") (PVar "desugared")) (EBlock (DoLet false false (PVar "runtimeP") (EFieldAccess (EVar "walk") "rwRuntime")) (DoLet false false (PVar "coreP") (EFieldAccess (EVar "walk") "rwPrelude")) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EVar "driveName")) (EVar "desugared"))) (DoLet false false (PVar "guardWarns") (EApp (EApp (EApp (EVar "checkedGuardWarnings") (EApp (EVar "resolvedErrors") (EVar "resolved"))) (EBinOp "++" (EBinOp "++" (EVar "raw") (EVar "runtimeP")) (EVar "coreP"))) (EVar "raw"))) (DoLet false false (PVar "shadowWarns") (EApp (EApp (EVar "preludeStandaloneShadows") (EBinOp "++" (EVar "runtimeP") (EVar "coreP"))) (EVar "desugared"))) (DoLet false false (PVar "deriveDiags") (EApp (EApp (EMethodRef "map") (EVar "deriveErrToDiag")) (EApp (EVar "checkDerives") (EVar "raw")))) (DoLet false false (PVar "resErrs") (EApp (EApp (EVar "hintResErrors") (EVar "exportsFor")) (EApp (EVar "resolvedErrors") (EVar "resolved")))) (DoLet false false (PVar "resDiags") (EApp (EApp (EMethodRef "map") (EVar "diagOfResError")) (EVar "resErrs"))) (DoLet false false (PVar "guardDiags") (EApp (EApp (EMethodRef "map") (EVar "guardWarnToDiag")) (EVar "guardWarns"))) (DoLet false false (PVar "shadowDiags") (EApp (EApp (EMethodRef "map") (EApp (EVar "preludeShadowWarnToDiag") (EVar "modName"))) (EVar "shadowWarns"))) (DoLet false false (PVar "clean") (EMatch (EVar "resErrs") (arm (PList) () (EVar "True")) (arm PWild () (EVar "False")))) (DoExpr (ERecordCreate "SurfaceAnalysis" ((fa "surfaceDiags" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "deriveDiags") (EVar "guardDiags")) (EVar "shadowDiags")) (EVar "resDiags"))) (fa "resolveClean" (EVar "clean")) (fa "surfaceResolved" (EVar "resolved")))))))
(DTypeSig true "surfaceErrors" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "surfaceErrors" ((PVar "exportsFor") (PVar "raw") (PVar "resErrs")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "deriveErrToDiag")) (EApp (EVar "checkDerives") (EVar "raw"))) (EApp (EApp (EMethodRef "map") (EVar "diagOfResError")) (EApp (EApp (EVar "hintResErrors") (EVar "exportsFor")) (EVar "resErrs")))))
(DTypeSig false "tcHalfOfPerModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "tcHalfOfPerModule" ((PVar "perMod")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "diagOfTypeError")) (EApp (EApp (EDictApp "flatMap") (EVar "perModuleErrs")) (EVar "perMod"))) (EApp (EApp (EMethodRef "map") (EVar "diagOfTypeWarning")) (EApp (EApp (EDictApp "flatMap") (EVar "perModuleWarns")) (EVar "perMod")))))
(DTypeSig false "perModuleErrs" (TyFun (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))) (TyApp (TyCon "List") (TyCon "TcDiag"))))
(DFunDef false "perModuleErrs" ((PTuple PWild (PTuple (PVar "errs") PWild))) (EVar "errs"))
(DTypeSig false "perModuleWarns" (TyFun (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))) (TyApp (TyCon "List") (TyCon "TcDiag"))))
(DFunDef false "perModuleWarns" ((PTuple PWild (PTuple PWild (PVar "warns")))) (EVar "warns"))
(DData Public "FrontProgram" () ((variant "FrontFile" (ConPos (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (variant "FrontNamedFile" (ConPos (TyCon "FrontNaming") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (variant "FrontGraph" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))) ())
(DData Public "FrontNaming" () ((variant "FrontNaming" (ConNamed (field "fnDriveName" (TyCon "String")) (field "fnStampedUnder" (TyCon "String"))))) ())
(DTypeSig true "frontNamedProgram" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "FrontProgram"))))
(DFunDef false "frontNamedProgram" ((PList (PTuple (PVar "mid") (PVar "path") (PVar "raw"))) PWild) (EApp (EApp (EVar "FrontNamedFile") (ERecordCreate "FrontNaming" ((fa "fnDriveName" (EVar "mid")) (fa "fnStampedUnder" (EVar "mid"))))) (ETuple (EVar "mid") (EVar "path") (EVar "raw"))))
(DFunDef false "frontNamedProgram" ((PVar "mods") (PVar "pairs")) (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EVar "pairs")))
(DData Public "StoredModules" () ((variant "StoredModules" (ConNamed (field "smRows" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "smHeaded" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "noStoredModules" (TyCon "StoredModules"))
(DFunDef false "noStoredModules" () (ERecordCreate "StoredModules" ((fa "smRows" (EVar "omEmpty")) (fa "smHeaded" (EListLit)))))
(DData Public "FrontPolicy" () ((variant "NeverDriveRejected" (ConPos)) (variant "CheckServedLibraries" (ConPos (TyCon "ServedLibraries") (TyCon "StoredModules"))) (variant "DriveUnblocked" (ConPos (TyCon "String") (TyCon "ChainSteps"))) (variant "DriveUnblockedServed" (ConPos (TyCon "String") (TyCon "ChainSteps") (TyCon "ServedFront"))) (variant "DriveUnblockedOf" (ConPos (TyCon "String") (TyCon "ChainSteps") (TyCon "ResolvedProgram"))) (variant "ResolvedByGate" (ConPos (TyCon "ResolvedProgram")))) ())
(DData Public "ServedFront" () ((variant "ServedFront" (ConNamed (field "sfServed" (TyCon "ServedLibraries")) (field "sfHeaded" (TyCon "Bool")) (field "sfFull" (TyFun (TyCon "Unit") (TyCon "FrontProgram")))))) ())
(DData Public "ChainSteps" () ((variant "RecordSteps" (ConPos)) (variant "RecordFiles" (ConPos (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "StoreSteps" (ConPos (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "NoSteps" (ConPos))) ())
(DData Public "FrontInput" () ((variant "FrontInput" (ConNamed (field "fiInputs" (TyCon "DriveInputs")) (field "fiAllowInternal" (TyCon "Bool")) (field "fiTrusted" (TyApp (TyCon "List") (TyCon "String"))) (field "fiClasses" (TyCon "TrustClasses")) (field "fiRuntimeSrc" (TyCon "String")) (field "fiCoreSrc" (TyCon "String")) (field "fiPolicy" (TyCon "FrontPolicy")) (field "fiProgram" (TyCon "FrontProgram"))))) ())
(DData Public "FrontDriveIn" () ((variant "FrontDriveIn" (ConNamed (field "fdInputs" (TyCon "DriveInputs")) (field "fdResolved" (TyCon "ResolvedProgram")) (field "fdMods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "fdFileModule" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "FrontOutput" ("a") ((variant "FrontOutput" (ConNamed (field "foDiags" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "foReport" (TyCon "TcReport")) (field "foOutputs" (TyCon "DriveOutputs")) (field "foDriven" (TyApp (TyCon "Option") (TyVar "a")))))) ())
(DTypeSig false "keptResolved" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "String") (TyFun (TyCon "FrontDriveIn") (TyTuple (TyCon "ResolvedProgram") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DFunDef false "keptResolved" ((PVar "steps") (PVar "chainKey") (PVar "d")) (EBlock (DoLet false false (PTuple (PVar "r") (PVar "o")) (EApp (EApp (EApp (EVar "checkReportOf") (EVar "steps")) (EVar "chainKey")) (EVar "d"))) (DoExpr (ETuple (EFieldAccess (EVar "d") "fdResolved") (EVar "r") (EVar "o")))))
(DTypeSig true "frontEnd" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyFun (TyCon "FrontDriveIn") (TyEffect () (Some "e") (TyTuple (TyVar "a") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyFun (TyCon "FrontInput") (TyEffect () (Some "e") (TyApp (TyCon "FrontOutput") (TyVar "a")))))))
(DFunDef false "frontEnd" ((PVar "exportsFor") (PVar "drive")) (ELetGroup ((lgb "go" (clause ((PVar "fi")) (EMatch (EFieldAccess (EVar "fi") "fiProgram") (arm (PCon "FrontFile" (PVar "file")) () (EBlock (DoLet false false (PTuple (PVar "mid") PWild PWild) (EVar "file")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "frontSingle") (EVar "exportsFor")) (EVar "drive")) (EVar "fi")) (ERecordCreate "FrontNaming" ((fa "fnDriveName" (EApp (EVar "fileDriveName") (EVar "mid"))) (fa "fnStampedUnder" (ELit (LString "")))))) (EVar "file"))))) (arm (PCon "FrontNamedFile" (PVar "naming") (PVar "file")) () (EApp (EApp (EApp (EApp (EApp (EVar "frontSingle") (EVar "exportsFor")) (EVar "drive")) (EVar "fi")) (EVar "naming")) (EVar "file"))) (arm (PCon "FrontGraph" (PVar "mods") (PVar "pairs")) () (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EFieldAccess (EVar "fi") "fiAllowInternal")) (EFieldAccess (EVar "fi") "fiTrusted")) (EFieldAccess (EVar "fi") "fiClasses")) (EFieldAccess (EFieldAccess (EVar "fi") "fiInputs") "diSibling")) (EFieldAccess (EVar "fi") "fiRuntimeSrc")) (EFieldAccess (EVar "fi") "fiCoreSrc"))) (DoLet false false (PVar "driveIn") (ELam ((PVar "resolved")) (ERecordCreate "FrontDriveIn" ((fa "fdInputs" (EFieldAccess (EVar "fi") "fiInputs")) (fa "fdResolved" (EVar "resolved")) (fa "fdMods" (EVar "mods")) (fa "fdFileModule" (EVar "None")))))) (DoLet false true (PVar "driveWith") (ELam ((PVar "warnings")) (ELam ((PVar "resolved")) (EApp (EApp (EApp (EApp (EVar "drivenGraph") (EVar "drive")) (EVar "warnings")) (EApp (EVar "driveIn") (EVar "resolved"))) (EApp (EApp (EVar "seedAll") (EApp (EApp (EMethodRef "map") (EVar "midPath")) (EVar "mods"))) (EListLit)))))) (DoLet false false (PVar "unblocked") (ELam ((PVar "chainKey") (PVar "steps") (PVar "served") (PTuple (PVar "buckets") (PVar "resolved"))) (EMatch (EApp (EVar "bucketsResolveRejected") (EVar "buckets")) (arm (PCon "True") () (EBlock (DoLet false false (PTuple (PVar "r") (PVar "outputs") (PVar "results")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typecheckPassReport") (EVar "steps")) (EFieldAccess (EVar "fi") "fiInputs")) (EFieldAccess (EVar "served") "slDiags")) (EVar "chainKey")) (EVar "mods")) (EVar "resolved")) (EVar "buckets"))) (DoExpr (ERecordCreate "FrontOutput" ((fa "foDiags" (EVar "results")) (fa "foReport" (EVar "r")) (fa "foOutputs" (EVar "outputs")) (fa "foDriven" (EVar "None"))))))) (arm (PCon "False") () (EApp (EApp (EApp (EApp (EVar "drivenGraph") (EVar "drive")) (EApp (EApp (EApp (EVar "ServedWarnings") (EApp (EApp (EApp (EVar "option") (EVar "CompleteWarnings")) (EVar "CachedWarnings")) (EApp (EApp (EApp (EVar "foldServeKey") (EVar "steps")) (EApp (EVar "resolvedPreludeKey") (EVar "resolved"))) (EVar "chainKey")))) (EFieldAccess (EVar "served") "slDiags")) (EVar "omEmpty"))) (EApp (EVar "driveIn") (EVar "resolved"))) (EVar "buckets")))))) (DoLet false true (PVar "accepted") (ELam ((PVar "warnings")) (ELam ((PVar "resolved")) (EBlock (DoLet false false (PVar "byFile") (EApp (EApp (EVar "hintResErrorPairs") (EVar "exportsFor")) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EMethodRef "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "resolved")))) (DoExpr (EMatch (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "snd") (EVar "p")))))) (EVar "byFile")) (arm (PCon "True") () (EApp (EVar "undrivenOutput") (EApp (EApp (EMethodRef "map") (EVar "resolveBucket")) (EVar "byFile")))) (arm (PCon "False") () (EApp (EApp (EVar "driveWith") (EVar "warnings")) (EVar "resolved"))))))))) (DoExpr (EMatch (EFieldAccess (EVar "fi") "fiPolicy") (arm (PCon "NeverDriveRejected") () (EApp (EApp (EVar "accepted") (EVar "CompleteWarnings")) (EApp (EApp (EVar "resolveGraph") (EVar "walk")) (EVar "pairs")))) (arm (PCon "CheckServedLibraries" (PVar "served") (PVar "stored")) () (EApp (EApp (EVar "accepted") (EApp (EApp (EApp (EVar "ServedWarnings") (EVar "CompleteWarnings")) (EFieldAccess (EVar "served") "slDiags")) (EFieldAccess (EVar "stored") "smRows"))) (EApp (EApp (EApp (EApp (EVar "resolveGraphWithCheckedLibraries") (EFieldAccess (EVar "served") "slIds")) (EFieldAccess (EVar "stored") "smHeaded")) (EVar "walk")) (EVar "pairs")))) (arm (PCon "DriveUnblocked" (PVar "chainKey") (PVar "steps")) () (EApp (EApp (EApp (EApp (EVar "unblocked") (EVar "chainKey")) (EVar "steps")) (EVar "noServedLibraries")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolvedBuckets") (EVar "exportsFor")) (EVar "walk")) (EVar "chainKey")) (EVar "noLibraryTrees")) (EVar "mods")) (EVar "pairs")))) (arm (PCon "DriveUnblockedServed" (PVar "chainKey") (PVar "steps") (PVar "front")) () (EBlock (DoLet false false (PVar "served") (EFieldAccess (EVar "front") "sfServed")) (DoLet false false (PVar "resolvedPair") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolvedBuckets") (EVar "exportsFor")) (EVar "walk")) (EVar "chainKey")) (ERecordCreate "LibraryTrees" ((fa "ltChecked" (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "served") "slIds")) (EVar "omEmpty"))) (fa "ltHeaded" (EFieldAccess (EVar "front") "sfHeaded"))))) (EVar "mods")) (EVar "pairs"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "bucketsResolveRejected") (EApp (EVar "fst") (EVar "resolvedPair"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "served") "slIds")))) (EApp (EVar "go") (ERecordUpdate (EVar "fi") ((fa "fiPolicy" (EApp (EApp (EVar "DriveUnblocked") (EVar "chainKey")) (EVar "steps"))) (fa "fiProgram" (EApp (EFieldAccess (EVar "front") "sfFull") (ELit LUnit)))))) (EApp (EApp (EApp (EApp (EVar "unblocked") (EVar "chainKey")) (EVar "steps")) (EVar "served")) (EVar "resolvedPair")))))) (arm (PCon "DriveUnblockedOf" (PVar "chainKey") (PVar "steps") (PVar "resolved")) () (EApp (EApp (EApp (EApp (EVar "unblocked") (EVar "chainKey")) (EVar "steps")) (EVar "noServedLibraries")) (ETuple (EApp (EApp (EApp (EVar "resolvedBucketsOf") (EVar "exportsFor")) (EVar "mods")) (EVar "resolved")) (EVar "resolved")))) (arm (PCon "ResolvedByGate" (PVar "resolved")) () (EApp (EApp (EVar "driveWith") (EVar "CompleteWarnings")) (EVar "resolved"))))))))))) (EVar "go")))
(DTypeSig false "frontSingle" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyFun (TyCon "FrontDriveIn") (TyEffect () (Some "e") (TyTuple (TyVar "a") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyFun (TyCon "FrontInput") (TyFun (TyCon "FrontNaming") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect () (Some "e") (TyApp (TyCon "FrontOutput") (TyVar "a")))))))))
(DFunDef false "frontSingle" ((PVar "exportsFor") (PVar "drive") (PVar "fi") (PVar "naming") (PTuple (PVar "mid") (PVar "path") (PVar "raw"))) (EBlock (DoLet false false (PVar "desugared") (EApp (EApp (EApp (EVar "desugarStamped") (EFieldAccess (EVar "naming") "fnDriveName")) (EFieldAccess (EVar "naming") "fnStampedUnder")) (EVar "raw"))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EApp (EApp (EApp (EVar "moduleTrusted") (EFieldAccess (EVar "fi") "fiAllowInternal")) (EFieldAccess (EVar "fi") "fiTrusted")) (EVar "mid"))) (EListLit)) (EApp (EVar "ownClasses") (EApp (EApp (EVar "moduleClass") (EFieldAccess (EVar "fi") "fiClasses")) (EVar "mid")))) (EListLit)) (EFieldAccess (EVar "fi") "fiRuntimeSrc")) (EFieldAccess (EVar "fi") "fiCoreSrc"))) (DoLet false false (PVar "s") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyzeSurface") (EVar "exportsFor")) (EVar "mid")) (EFieldAccess (EVar "naming") "fnDriveName")) (EVar "walk")) (EVar "raw")) (EVar "desugared"))) (DoExpr (EMatch (EFieldAccess (EVar "s") "resolveClean") (arm (PCon "False") () (EApp (EVar "undrivenOutput") (EListLit (ETuple (EVar "path") (EFieldAccess (EVar "s") "surfaceDiags"))))) (arm (PCon "True") () (EBlock (DoLet false false (PTuple (PVar "kept") (PVar "r") (PVar "outputs")) (EApp (EVar "drive") (ERecordCreate "FrontDriveIn" ((fa "fdInputs" (EFieldAccess (EVar "fi") "fiInputs")) (fa "fdResolved" (EFieldAccess (EVar "s") "surfaceResolved")) (fa "fdMods" (EListLit)) (fa "fdFileModule" (EApp (EVar "Some") (EVar "mid"))))))) (DoLet false false (PVar "tcHalf") (EApp (EVar "tcHalfOfPerModule") (EApp (EApp (EMethodRef "map") (EVar "dropModSchemes")) (EFieldAccess (EVar "r") "trDiagnostics")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "drivenOutput") (EListLit (ETuple (EVar "path") (EBinOp "++" (EFieldAccess (EVar "s") "surfaceDiags") (EVar "tcHalf"))))) (EVar "r")) (EVar "outputs")) (EVar "kept")))))))))
(DTypeSig true "internalFrontWalk" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ResolveWalk")))))
(DFunDef false "internalFrontWalk" ((PVar "sibling") (PVar "rsrc") (PVar "csrc")) (EBlock (DoLet false false (PVar "runtimeP") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreP") (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (DoExpr (ERecordUpdate (EApp (EApp (EApp (EVar "keyedWalk") (EVar "runtimeP")) (EVar "coreP")) (EApp (EApp (EVar "preludeGeneration") (EVar "rsrc")) (EVar "csrc"))) ((fa "rwSibling" (EVar "sibling")))))))
(DTypeSig true "guardedFrontWalk" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TrustClasses") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ResolveWalk"))))))))
(DFunDef false "guardedFrontWalk" ((PVar "allowInternal") (PVar "trusted") (PVar "classes") (PVar "sibling") (PVar "rsrc") (PVar "csrc")) (ERecordUpdate (EApp (EApp (EApp (EVar "internalFrontWalk") (EVar "sibling")) (EVar "rsrc")) (EVar "csrc")) ((fa "rwAllowInternal" (EVar "allowInternal")) (fa "rwTrusted" (EVar "trusted")) (fa "rwClasses" (EVar "classes")))))
(DTypeSig false "drivenGraph" (TyFun (TyFun (TyCon "FrontDriveIn") (TyEffect () (Some "e") (TyTuple (TyVar "a") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyFun (TyCon "GraphWarnings") (TyFun (TyCon "FrontDriveIn") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect () (Some "e") (TyApp (TyCon "FrontOutput") (TyVar "a"))))))))
(DFunDef false "drivenGraph" ((PVar "drive") (PVar "warnings") (PVar "d") (PVar "buckets")) (EBlock (DoLet false false (PTuple (PVar "kept") (PVar "r") (PVar "outputs")) (EApp (EVar "drive") (EVar "d"))) (DoLet false false (PVar "folded") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typecheckDiagsFold") (EVar "outputs")) (EFieldAccess (EFieldAccess (EVar "d") "fdInputs") "diSibling")) (EVar "warnings")) (EFieldAccess (EVar "d") "fdResolved")) (EFieldAccess (EVar "d") "fdMods")) (EApp (EVar "resolvedModules") (EFieldAccess (EVar "d") "fdResolved"))) (EApp (EApp (EMethodRef "map") (EVar "dropModSchemes")) (EFieldAccess (EVar "r") "trDiagnostics"))) (EVar "buckets"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "drivenOutput") (EVar "folded")) (EVar "r")) (EVar "outputs")) (EVar "kept")))))
(DTypeSig false "resolveBucket" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "resolveBucket" ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EApp (EMethodRef "map") (EVar "diagOfResError")) (EVar "errs"))))
(DTypeSig false "undrivenOutput" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "FrontOutput") (TyVar "a"))))
(DFunDef false "undrivenOutput" ((PVar "buckets")) (ERecordCreate "FrontOutput" ((fa "foDiags" (EVar "buckets")) (fa "foReport" (EVar "undrivenReport")) (fa "foOutputs" (EApp (EVar "emptyDriveOutputs") (ELit LUnit))) (fa "foDriven" (EVar "None")))))
(DTypeSig false "drivenOutput" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "TcReport") (TyFun (TyCon "DriveOutputs") (TyFun (TyVar "a") (TyApp (TyCon "FrontOutput") (TyVar "a")))))))
(DFunDef false "drivenOutput" ((PVar "buckets") (PVar "r") (PVar "outputs") (PVar "kept")) (ERecordCreate "FrontOutput" ((fa "foDiags" (EVar "buckets")) (fa "foReport" (EIf (EApp (EApp (EVar "anyList") (EVar "cjHasErrD")) (EVar "buckets")) (ERecordUpdate (EVar "r") ((fa "trChecked" (EVar "None")))) (EVar "r"))) (fa "foOutputs" (EVar "outputs")) (fa "foDriven" (EApp (EVar "Some") (EVar "kept"))))))
(DTypeSig false "undrivenReport" (TyCon "TcReport"))
(DFunDef false "undrivenReport" () (ERecordCreate "TcReport" ((fa "trPartial" (EApp (EApp (EApp (EVar "partialAnalysis") (EListLit)) (EListLit)) (EVar "noEntryTables"))) (fa "trDiagnostics" (EListLit)) (fa "trResidual" (EListLit)) (fa "trChecked" (EVar "None")) (fa "trEvidenceFaults" (EListLit)))))
(DTypeSig false "deriveErrToDiag" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Diag")))
(DFunDef false "deriveErrToDiag" ((PTuple (PVar "msg") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RCannotDerive")) (EVar "msg")) (EVar "loc")))
(DTypeSig false "guardWarnToDiag" (TyFun (TyTuple (TyCon "DiagCode") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Diag")))
(DFunDef false "guardWarnToDiag" ((PTuple (PVar "code") (PVar "msg") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "code")) (EApp (EVar "stripWarnPrefix") (EVar "msg"))) (EVar "loc")))
(DTypeSig false "preludeShadowWarnToDiag" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Diag"))))
(DFunDef false "preludeShadowWarnToDiag" ((PVar "modName") (PTuple PWild (PVar "mname") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevWarning")) (EApp (EVar "Coded") (EVar "WPreludeMethodShadow"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "interface method `")) (EVar "mname") (ELit (LString "` shadows the prelude function `")) (EVar "mname") (ELit (LString "`, which is no longer reachable by its bare name in ")) (EApp (EVar "moduleScopeText") (EVar "modName"))))) (EVar "loc")) (EApp (EVar "Some") (EApp (EVar "stringConcat") (EListLit (ELit (LString "rename the interface method `")) (EVar "mname") (ELit (LString "`")))))) (EVar "None")) (EVar "Alone")))
(DTypeSig false "moduleScopeText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleScopeText" ((PLit (LString ""))) (ELit (LString "this module")))
(DFunDef false "moduleScopeText" ((PVar "m")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "module `")) (EVar "m") (ELit (LString "`")))))
(DTypeSig false "stripWarnPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripWarnPrefix" ((PVar "s")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 9))) (EVar "s")) (ELit (LString "Warning: "))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 9))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "s")))
(DTypeSig true "analyzeToLines" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "analyzeToLines" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "progSrc")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "ppDiag")) (EApp (EApp (EApp (EVar "analyze") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "progSrc")))))
(DTypeSig false "lookupBucket" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "lookupBucket" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupBucket" ((PVar "f") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "f")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupBucket") (EVar "f")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "putBucket" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "putBucket" ((PVar "f") (PVar "v") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (ETuple (EVar "f") (EVar "v")))) (clause ((PCons (PTuple (PVar "k") (PVar "old")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "f")) (EBinOp "::" (ETuple (EVar "f") (EVar "v")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k") (EVar "old")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "pushDiag" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "pushDiag" ((PVar "f") (PVar "d") (PVar "buckets")) (EMatch (EApp (EApp (EVar "lookupBucket") (EVar "f")) (EVar "buckets")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "putBucket") (EVar "f")) (EListLit (EVar "d"))) (EVar "buckets"))) (arm (PCon "Some" (PVar "ds")) () (EApp (EApp (EApp (EVar "putBucket") (EVar "f")) (EBinOp "++" (EVar "ds") (EListLit (EVar "d")))) (EVar "buckets")))))
(DTypeSig false "seedBucket" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "seedBucket" ((PVar "f") (PVar "buckets")) (EMatch (EApp (EApp (EVar "lookupBucket") (EVar "f")) (EVar "buckets")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "putBucket") (EVar "f")) (EListLit)) (EVar "buckets"))) (arm (PCon "Some" PWild) () (EVar "buckets"))))
(DTypeSig true "pushDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "pushDiags" (PWild (PList) (PVar "buckets")) (EVar "buckets"))
(DFunDef false "pushDiags" ((PVar "f") (PVar "ds") (PVar "buckets")) (EMatch (EApp (EApp (EVar "lookupBucket") (EVar "f")) (EVar "buckets")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "putBucket") (EVar "f")) (EVar "ds")) (EVar "buckets"))) (arm (PCon "Some" (PVar "existing")) () (EApp (EApp (EApp (EVar "putBucket") (EVar "f")) (EBinOp "++" (EVar "existing") (EVar "ds"))) (EVar "buckets")))))
(DTypeSig false "cachePut" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "cachePut" ((PVar "f") (PVar "v") (PVar "xs")) (EBinOp "::" (ETuple (EVar "f") (EVar "v")) (EApp (EApp (EVar "cacheRemove") (EVar "f")) (EVar "xs"))))
(DTypeSig false "cacheRemove" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "cacheRemove" (PWild (PList)) (EListLit))
(DFunDef false "cacheRemove" ((PVar "f") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "f")) (EApp (EApp (EVar "cacheRemove") (EVar "f")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "cacheRemove") (EVar "f")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "wrappedRead" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "wrappedRead" ((PVar "cacheRef") (PVar "staleRef") (PVar "parseCacheRef") (PVar "read") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "read") (EVar "path"))) (ELam ((PVar "src")) (EMatch (EApp (EApp (EVar "parseCachedLocated") (EVar "parseCacheRef")) (EVar "src")) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cacheRef")) (EApp (EApp (EApp (EVar "cachePut") (EVar "path")) (EVar "src")) (EUnOp "!" (EVar "cacheRef"))))) (DoExpr (EApp (EVar "Some") (EVar "src"))))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "staleRef")) (EBinOp "::" (ETuple (EVar "path") (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "e"))) (EUnOp "!" (EVar "staleRef"))))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "path")) (EUnOp "!" (EVar "cacheRef"))) (arm (PCon "Some" (PVar "good")) () (EApp (EVar "Some") (EVar "good"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "src")))))))))))
(DTypeSig false "wrappedReadFor" (TyFun (TyCon "ProjectLoad") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag")))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "wrappedReadFor" ((PVar "load") (PVar "staleRef") (PVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "wrappedRead") (EFieldAccess (EVar "load") "plCache")) (EVar "staleRef")) (EFieldAccess (EVar "load") "plParseCache")) (EFieldAccess (EVar "load") "plRead")) (EVar "path")))
(DTypeSig true "parseErrDiag" (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyCon "Diag"))))
(DFunDef false "parseErrDiag" ((PVar "path") (PVar "e")) (EApp (EApp (EVar "parseDiagnosticToDiag") (EVar "path")) (EApp (EVar "parseErrorDiagnostic") (EVar "e"))))
(DTypeSig true "loadErrorDiag" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String") (TyCon "Diag"))))))))
(DFunDef false "loadErrorDiag" (PWild PWild PWild (PCon "LoadParseFailed" (PVar "mpath") (PVar "msrc") (PVar "pe"))) (ETuple (EVar "mpath") (EVar "msrc") (EApp (EApp (EVar "parseErrDiag") (EVar "mpath")) (EVar "pe"))))
(DFunDef false "loadErrorDiag" ((PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PAs "err" (PCon "LoadUnknownModule" (PVar "mid") (PVar "importer") (PVar "site")))) (EBlock (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "loc")) (EMatch (EVar "site") (arm (PCon "Some" (PTuple (PVar "isrc") (PVar "iloc"))) () (ETuple (EVar "importer") (EVar "isrc") (EApp (EVar "Some") (EVar "iloc")))) (arm (PCon "None") () (ETuple (EVar "target") (EVar "tsrc") (EVar "None"))))) (DoLet false false (PVar "projectRoot") (EApp (EApp (EMethodRef "map") (EVar "findProjectRootOrSelf")) (EApp (EVar "entryDirectory") (EVar "file")))) (DoLet false false (PVar "roots") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "projectRoot")) (EApp (EMethodRef "toList") (EVar "stdlibDir")))) (DoLet false false (PVar "decls") (EApp (EVar "parseLocated") (EVar "src"))) (DoLet false false (PVar "note") (EApp (EApp (EApp (EVar "nestedImportNote") (EVar "roots")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "help") (EApp (EApp (EApp (EVar "missingModuleHelp") (EVar "projectRoot")) (EVar "stdlibDir")) (EApp (EApp (EVar "importWritten") (EVar "mid")) (EVar "decls")))) (DoLet false false (PVar "hint") (EMatch (EVar "help") (arm (PCon "Some" (PVar "text")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "availableModulesHint")) (EVar "stdlibDir"))))) (DoExpr (ETuple (EVar "file") (EVar "src") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RModuleLoad")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "loadErrorMessage") (EVar "err")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString "")))) (EVar "loc"))))))
(DFunDef false "loadErrorDiag" (PWild (PVar "tsrc") (PVar "target") (PVar "le")) (EMatch (EApp (EApp (EVar "loadErrorSite") (EVar "target")) (EVar "le")) (arm (PCon "Some" (PTuple (PVar "code") (PVar "e") (PVar "file") (PVar "fsrc") (PVar "loc"))) () (ETuple (EVar "file") (EApp (EApp (EVar "optionOr") (EVar "tsrc")) (EVar "fsrc")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "code")) (EVar "e")) (EVar "loc")))) (arm (PCon "None") () (ETuple (EVar "target") (EVar "tsrc") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RModuleLoad")) (EApp (EVar "loadErrorMessage") (EVar "le"))) (EVar "None"))))))
(DTypeSig true "judgeInProject" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyCon "TextJudge"))))
(DFunDef false "judgeInProject" ((PVar "judge") (PVar "target") (PVar "path") (PVar "text")) (EBlock (DoLet false true (PVar "project") (ELam ((PVar "file")) (EApp (EApp (EMethodRef "map") (EVar "findProjectRootOrSelf")) (EApp (EVar "entryDirectory") (EVar "file"))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "project") (EVar "path")) (EApp (EVar "project") (EVar "target"))) (EApp (EApp (EVar "judge") (EVar "path")) (EVar "text")) (EListLit)))))
(DTypeSig true "loadErrorDiags" (TyFun (TyCon "TextJudge") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))))
(DFunDef false "loadErrorDiags" ((PVar "judge") PWild PWild (PVar "target") (PCon "LoadParseFailed" (PVar "mpath") (PVar "msrc") (PVar "pe"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "judgeInProject") (EVar "judge")) (EVar "target"))) (DoExpr (ETuple (EVar "mpath") (EVar "msrc") (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EApp (EVar "own") (EVar "mpath"))) (EVar "mpath")) (EVar "msrc")) (EVar "pe"))))))
(DFunDef false "loadErrorDiags" (PWild (PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "le"))) (DoExpr (ETuple (EVar "file") (EVar "src") (EListLit (EVar "d"))))))
(DTypeSig true "sourceReadDiag" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Diag"))))
(DFunDef false "sourceReadDiag" ((PVar "target") (PCon "Some" (PVar "why"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RFileNotFound")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read file `")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (EVar "None")))
(DFunDef false "sourceReadDiag" ((PVar "target") (PCon "None")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RFileNotUtf8")) (EApp (EVar "sourceNotUtf8Message") (EVar "target"))) (EVar "None")))
(DTypeSig true "ppDiagOrBare" (TyFun (TyFun (TyCon "Diag") (TyCon "String")) (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RPackageManifest")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RTestModuleImport")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" ((PVar "render") (PVar "d")) (EApp (EVar "render") (EVar "d")))
(DTypeSig true "loadErrorText" (TyFun (TyCon "TextJudge") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "loadErrorText" ((PVar "judge") (PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "ds")) (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorDiags") (EVar "judge")) (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "le"))) (DoExpr (EApp (EApp (EApp (EVar "ppDiagsOrBare") (EVar "src")) (EVar "file")) (EVar "ds")))))
(DTypeSig true "ppDiagsOrBare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "String")))))
(DFunDef false "ppDiagsOrBare" ((PVar "src") (PVar "file") (PVar "ds")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file")))) (EVar "ds"))))
(DData Public "ProjectLoad" () ((variant "ProjectLoad" (ConNamed (field "plCache" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "plParseCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "plParse" (TyCon "ModuleParser")) (field "plFacts" (TyApp (TyCon "Option") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyTuple (TyCon "DriveInputs") (TyApp (TyCon "OrdMap") (TyCon "String"))))))) (field "plOwnership" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))) (field "plRead" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "plEntry" (TyCon "String")) (field "plRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "plRuntimeSrc" (TyCon "String")) (field "plCoreSrc" (TyCon "String"))))) ())
(DData Public "ProjectQuery" () ((variant "ProjectQuery" (ConNamed (field "pqLoad" (TyCon "ProjectLoad")) (field "pqTrust" (TyCon "QueryTrust"))))) ())
(DData Public "QueryTrust" () ((variant "TrustEvery" (ConPos)) (variant "TrustJudged" (ConPos (TyCon "String"))) (variant "TrustNamed" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClass")))) ())
(DTypeSig true "freshLoad" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ProjectLoad")))))))
(DFunDef false "freshLoad" ((PVar "read") (PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (ERecordCreate "ProjectLoad" ((fa "plCache" (EApp (EVar "Ref") (EListLit))) (fa "plParseCache" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "plParse" (EFieldAccess (EVar "sourceCheckFiles") "cfParse")) (fa "plFacts" (EVar "None")) (fa "plOwnership" (EApp (EApp (EVar "rootsOwnership") (EVar "entry")) (EVar "roots"))) (fa "plRead" (EVar "read")) (fa "plEntry" (EVar "entry")) (fa "plRoots" (EVar "roots")) (fa "plRuntimeSrc" (EVar "runtimeSrc")) (fa "plCoreSrc" (EVar "coreSrc")))))
(DTypeSig true "rootsOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "rootsOwnership" ((PVar "entry") (PVar "roots") (PVar "mods")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "Some" (PVar "stdlibDir")) () (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entry")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods")))) (arm (PCon "None") () (ETuple (EVar "False") (EListLit)))))
(DTypeSig true "openQuery" (TyFun (TyCon "ProjectLoad") (TyCon "ProjectQuery")))
(DFunDef false "openQuery" ((PVar "load")) (ERecordCreate "ProjectQuery" ((fa "pqLoad" (EVar "load")) (fa "pqTrust" (EVar "TrustEvery")))))
(DTypeSig true "checkQuery" (TyFun (TyCon "ProjectLoad") (TyFun (TyCon "String") (TyCon "ProjectQuery"))))
(DFunDef false "checkQuery" ((PVar "load") (PVar "stdlibDir")) (ERecordCreate "ProjectQuery" ((fa "pqLoad" (EVar "load")) (fa "pqTrust" (EApp (EVar "TrustJudged") (EVar "stdlibDir"))))))
(DTypeSig false "queryTrust" (TyFun (TyCon "QueryTrust") (TyFun (TyCon "ProjectLoad") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses")))))))
(DFunDef false "queryTrust" ((PCon "TrustEvery") PWild PWild) (ETuple (EVar "True") (EListLit) (EVar "noClasses")))
(DFunDef false "queryTrust" ((PCon "TrustNamed" (PVar "trusted") (PVar "cls")) PWild PWild) (ETuple (EVar "False") (EVar "trusted") (EApp (EVar "ownClasses") (EVar "cls"))))
(DFunDef false "queryTrust" ((PCon "TrustJudged" (PVar "stdlibDir")) (PVar "load") (PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EFieldAccess (EVar "load") "plEntry")) (EFieldAccess (EVar "load") "plRoots")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoExpr (ETuple (EVar "False") (EVar "trusted") (EVar "classes")))))
(DTypeSig true "analyzeProject" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "analyzeProject" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PTuple PWild (PVar "results")) (EApp (EApp (EVar "analyzeProjectFull") (EVar "exportsFor")) (EVar "query"))) (DoExpr (EVar "results"))))
(DTypeSig false "analyzeProjectFull" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "ModDiags")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "analyzeProjectFull" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PTuple (PVar "report") (PVar "results")) (EApp (EApp (EVar "analyzeProjectReport") (EVar "exportsFor")) (EVar "query"))) (DoExpr (EMatch (EVar "report") (arm (PCon "Some" (PVar "r")) () (ETuple (EFieldAccess (EVar "r") "trDiagnostics") (EVar "results"))) (arm (PCon "None") () (ETuple (EListLit) (EVar "results")))))))
(DTypeSig true "analyzeProjectReport" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyTuple (TyApp (TyCon "Option") (TyCon "TcReport")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "analyzeProjectReport" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PTuple (PVar "keyed") (PVar "results")) (EApp (EApp (EVar "analyzeProjectKeyed") (EVar "exportsFor")) (EVar "query"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EVar "fst") (EApp (EVar "fst") (EVar "k"))))) (EVar "keyed")) (EVar "results")))))
(DData Public "GraphId" () ((variant "GraphId" (ConNamed (field "giEntry" (TyCon "String")) (field "giSteps" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
(DTypeSig true "graphIdOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "GraphId")))
(DFunDef false "graphIdOf" ((PVar "mods")) (ERecordCreate "GraphId" ((fa "giEntry" (EApp (EVar "lastModId") (EVar "mods"))) (fa "giSteps" (EApp (EApp (EMethodRef "map") (EVar "moduleStepKey")) (EVar "mods"))))))
(DTypeSig false "lastModId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))
(DFunDef false "lastModId" ((PVar "mods")) (EMatch (EApp (EVar "last") (EVar "mods")) (arm (PCon "Some" (PTuple (PVar "mid") PWild PWild)) () (EVar "mid")) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "graphIdSame" (TyFun (TyCon "GraphId") (TyFun (TyCon "GraphId") (TyCon "Bool"))))
(DFunDef false "graphIdSame" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "giEntry") (EFieldAccess (EVar "b") "giEntry")) (EApp (EApp (EVar "allList") (EVar "isSome")) (EFieldAccess (EVar "a") "giSteps"))) (EBinOp "==" (EFieldAccess (EVar "a") "giSteps") (EFieldAccess (EVar "b") "giSteps"))))
(DTypeSig true "analyzeProjectKeyed" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyTuple (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")) (TyCon "GraphId"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "analyzeProjectKeyed" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PVar "analysis") (EApp (EApp (EVar "analyzeProjectResolved") (EVar "exportsFor")) (EVar "query"))) (DoExpr (ETuple (EFieldAccess (EVar "analysis") "paKeyed") (EFieldAccess (EVar "analysis") "paDiags")))))
(DData Public "ProjectAnalysis" () ((variant "ProjectAnalysis" (ConNamed (field "paKeyed" (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")) (TyCon "GraphId")))) (field "paResolved" (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))) (field "paDrive" (TyApp (TyCon "Option") (TyCon "CheckDrive"))) (field "paDiags" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))) ())
(DTypeSig true "analyzeProjectResolved" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyCon "ProjectAnalysis")))))
(DFunDef false "analyzeProjectResolved" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PVar "load") (EFieldAccess (EVar "query") "pqLoad")) (DoLet false false (PVar "staleRef") (EApp (EVar "newStale") (ELit LUnit))) (DoLet false false (PVar "wread") (EApp (EApp (EVar "wrappedReadFor") (EVar "load")) (EVar "staleRef"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "projectKeyedFromLoad") (EVar "exportsFor")) (EVar "query")) (EVar "staleRef")) (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedNotesE") (EFieldAccess (EVar "load") "plParse")) (EFieldAccess (EVar "load") "plParseCache")) (EVar "wread")) (EFieldAccess (EVar "load") "plEntry")) (EFieldAccess (EVar "load") "plRoots"))))))
(DData Public "SourcesAnalysis" () ((variant "SourcesAnalysis" (ConNamed (field "saKeyed" (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")) (TyCon "GraphId")))) (field "saDrive" (TyApp (TyCon "Option") (TyCon "CheckDrive"))) (field "saDiags" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "saSources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "saJudged" (TyCon "GraphJudged"))))) ())
(DTypeSig true "analyzeProjectKeyedSources" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyCon "SourcesAnalysis")))))
(DFunDef false "analyzeProjectKeyedSources" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PTuple (PVar "loaded") (PVar "analysis")) (EApp (EApp (EVar "keyedLoad") (EVar "exportsFor")) (EVar "query"))) (DoExpr (ERecordCreate "SourcesAnalysis" ((fa "saKeyed" (EFieldAccess (EVar "analysis") "paKeyed")) (fa "saDrive" (EFieldAccess (EVar "analysis") "paDrive")) (fa "saDiags" (EFieldAccess (EVar "analysis") "paDiags")) (fa "saSources" (EFieldAccess (EVar "loaded") "jlSources")) (fa "saJudged" (EFieldAccess (EVar "loaded") "jlJudged")))))))
(DTypeSig false "keyedLoad" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") (Some "e") (TyTuple (TyCon "JudgedLoad") (TyCon "ProjectAnalysis"))))))
(DFunDef false "keyedLoad" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PVar "load") (EFieldAccess (EVar "query") "pqLoad")) (DoLet false false (PVar "staleRef") (EApp (EVar "newStale") (ELit LUnit))) (DoLet false false (PVar "wread") (EApp (EApp (EVar "wrappedReadFor") (EVar "load")) (EVar "staleRef"))) (DoLet false false (PVar "loaded") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesJudgedE") (EFieldAccess (EVar "load") "plParse")) (EFieldAccess (EVar "load") "plParseCache")) (EVar "wread")) (EFieldAccess (EVar "load") "plEntry")) (EFieldAccess (EVar "load") "plRoots"))) (DoExpr (ETuple (EVar "loaded") (EApp (EApp (EApp (EApp (EVar "projectKeyedFromLoad") (EVar "exportsFor")) (EVar "query")) (EVar "staleRef")) (EFieldAccess (EVar "loaded") "jlResult"))))))
(DTypeSig false "projectKeyedFromLoad" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyEffect ("IO") (Some "e") (TyCon "ProjectAnalysis")))))))
(DFunDef false "projectKeyedFromLoad" ((PVar "_exportsFor") (PVar "_query") (PVar "staleRef") (PCon "Err" (PCon "LoadParseFailed" (PVar "mpath") (PVar "msrc") (PVar "pe")))) (EApp (EVar "failedAnalysis") (EApp (EApp (EVar "appendStale") (EVar "staleRef")) (EListLit (ETuple (EVar "mpath") (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "mpath")) (EVar "msrc")) (EVar "pe")))))))
(DFunDef false "projectKeyedFromLoad" ((PVar "_exportsFor") (PVar "query") (PVar "staleRef") (PCon "Err" (PVar "le"))) (EBlock (DoLet false false (PVar "load") (EFieldAccess (EVar "query") "pqLoad")) (DoLet false false (PVar "entrySrc") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "load") "plEntry")) (EUnOp "!" (EFieldAccess (EVar "load") "plCache"))))) (DoLet false false (PTuple (PVar "file") PWild (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "last") (EFieldAccess (EVar "load") "plRoots"))) (EVar "entrySrc")) (EFieldAccess (EVar "load") "plEntry")) (EVar "le"))) (DoExpr (EApp (EVar "failedAnalysis") (EApp (EApp (EVar "appendStale") (EVar "staleRef")) (EListLit (ETuple (EVar "file") (EListLit (EVar "d")))))))))
(DFunDef false "projectKeyedFromLoad" ((PVar "exportsFor") (PVar "query") (PVar "staleRef") (PCon "Ok" (PTuple (PVar "mods") (PVar "notes")))) (EBlock (DoLet false false (PVar "load") (EFieldAccess (EVar "query") "pqLoad")) (DoLet false false (PVar "roots") (EFieldAccess (EVar "load") "plRoots")) (DoLet false false (PTuple (PVar "allowInternal") (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EVar "queryTrust") (EFieldAccess (EVar "query") "pqTrust")) (EVar "load")) (EVar "mods"))) (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EFieldAccess (EVar "load") "plEntry")) (EVar "roots"))) (DoLet false false (PTuple (PVar "inputs") (PVar "steps")) (EMatch (EFieldAccess (EVar "load") "plFacts") (arm (PCon "None") () (ETuple (EApp (EApp (EVar "ownedInputs") (EVar "load")) (EVar "mods")) (EVar "RecordSteps"))) (arm (PCon "Some" (PVar "prepare")) () (EBlock (DoLet false false (PTuple (PVar "config") (PVar "files")) (EApp (EVar "prepare") (EVar "mods"))) (DoExpr (ETuple (EVar "config") (EApp (EVar "RecordFiles") (EVar "files")))))))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EVar "exportsFor")) (EApp (EApp (EVar "keptResolved") (EVar "steps")) (EVar "chainKey"))) (ERecordCreate "FrontInput" ((fa "fiInputs" (ERecordUpdate (EVar "inputs") ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods")))))) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EFieldAccess (EVar "load") "plRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EVar "load") "plCoreSrc")) (fa "fiPolicy" (EApp (EApp (EVar "DriveUnblocked") (EVar "chainKey")) (EVar "steps"))) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoExpr (ERecordCreate "ProjectAnalysis" ((fa "paKeyed" (EApp (EVar "Some") (ETuple (ETuple (EFieldAccess (EVar "front") "foReport") (EFieldAccess (EVar "front") "foOutputs")) (EApp (EVar "graphIdOf") (EVar "mods"))))) (fa "paResolved" (EFieldAccess (EVar "front") "foDriven")) (fa "paDrive" (EApp (EApp (EMethodRef "map") (ELam ((PVar "resolved")) (EApp (EApp (EApp (EApp (EApp (EVar "checkDriveOf") (EApp (EVar "omKeys") (EFieldAccess (EVar "inputs") "diStdlibOwned"))) (EVar "mods")) (EVar "resolved")) (EFieldAccess (EVar "front") "foReport")) (EFieldAccess (EVar "front") "foOutputs")))) (EFieldAccess (EVar "front") "foDriven"))) (fa "paDiags" (EApp (EApp (EVar "appendStale") (EVar "staleRef")) (EApp (EApp (EVar "withOverrideNotes") (EVar "notes")) (EFieldAccess (EVar "front") "foDiags")))))))))
(DTypeSig false "ownedInputs" (TyFun (TyCon "ProjectLoad") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "DriveInputs")))))
(DFunDef false "ownedInputs" ((PVar "load") (PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "owned")) (EApp (EFieldAccess (EVar "load") "plOwnership") (EVar "mods"))) (DoExpr (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EDictApp "flat")) (EVar "owned")))))
(DTypeSig false "failedAnalysis" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "ProjectAnalysis")))
(DFunDef false "failedAnalysis" ((PVar "diags")) (ERecordCreate "ProjectAnalysis" ((fa "paKeyed" (EVar "None")) (fa "paResolved" (EVar "None")) (fa "paDrive" (EVar "None")) (fa "paDiags" (EVar "diags")))))
(DTypeSig false "overrideDiag" (TyFun (TyCon "OverrideNote") (TyCon "Diag")))
(DFunDef false "overrideDiag" ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WPackageOverride")) (EFieldAccess (EVar "n") "onText")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EFieldAccess (EVar "n") "onFile")) (EFieldAccess (EVar "n") "onLine")) (ELit (LInt 0))) (EFieldAccess (EVar "n") "onLine")) (ELit (LInt 0))))))
(DTypeSig true "withOverrideNotes" (TyFun (TyApp (TyCon "List") (TyCon "OverrideNote")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "withOverrideNotes" ((PVar "notes") (PVar "buckets")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "pushDiags") (EFieldAccess (EVar "n") "onFile")) (EListLit (EApp (EVar "overrideDiag") (EVar "n")))) (EVar "acc")))) (EVar "buckets")) (EVar "notes")))
(DTypeSig true "cjWithOverrideNotes" (TyFun (TyApp (TyCon "List") (TyCon "OverrideNote")) (TyFun (TyCon "CheckJson") (TyCon "CheckJson"))))
(DFunDef false "cjWithOverrideNotes" ((PVar "notes") (PCon "CjParts" (PVar "key") (PVar "triples"))) (EApp (EApp (EVar "CjParts") (EVar "key")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EVar "addNoteTriple") (EVar "n")) (EVar "acc")))) (EVar "triples")) (EVar "notes"))))
(DFunDef false "cjWithOverrideNotes" (PWild (PVar "cj")) (EVar "cj"))
(DTypeSig false "addNoteTriple" (TyFun (TyCon "OverrideNote") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "addNoteTriple" ((PVar "n") (PVar "triples")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "f") PWild PWild)) (EBinOp "==" (EVar "f") (EFieldAccess (EVar "n") "onFile")))) (EVar "triples")) (EApp (EApp (EApp (EVar "cjFoldIntoFile") (EFieldAccess (EVar "n") "onFile")) (EListLit (EApp (EVar "overrideDiag") (EVar "n")))) (EVar "triples")) (EBinOp "++" (EVar "triples") (EListLit (ETuple (EFieldAccess (EVar "n") "onFile") (ELit (LString "")) (EListLit (EApp (EVar "overrideDiag") (EVar "n"))))))))
(DTypeSig true "emitOverrideNotes" (TyFun (TyApp (TyCon "List") (TyCon "OverrideNote")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitOverrideNotes" ((PVar "notes")) (EApp (EApp (EDictApp "each") (ELam ((PVar "n")) (EApp (EVar "ePutStrLn") (EFieldAccess (EVar "n") "onText")))) (EVar "notes")))
(DTypeSig false "bucketsResolveRejected" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Bool")))
(DFunDef false "bucketsResolveRejected" ((PVar "buckets")) (EApp (EApp (EVar "anyList") (ELam ((PVar "b")) (EApp (EVar "resolveRejected") (EApp (EVar "snd") (EVar "b"))))) (EVar "buckets")))
(DTypeSig true "projectEntrySchemes" (TyFun (TyCon "ProjectLoad") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))
(DFunDef false "projectEntrySchemes" ((PVar "load")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pa")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "p"))) (ETuple (EVar "n") (EApp (EApp (EVar "pubSchemeIn") (EFieldAccess (EVar "pa") "paTypeScope")) (EVar "p"))))) (EApp (EVar "publishedEntrySchemes") (EFieldAccess (EVar "pa") "paSchemes"))))) (EApp (EVar "projectEntryAnalysis") (EVar "load"))))
(DTypeSig false "projectEntryAnalysis" (TyFun (TyCon "ProjectLoad") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartialAnalysis")))))
(DFunDef false "projectEntryAnalysis" ((PVar "load")) (EApp (EApp (EApp (EVar "projectEntryAnalysisOr") (EVar "noStdlibExports")) (ELam (PWild) (EVar "None"))) (EVar "load")))
(DTypeSig true "projectEntryAnalysisOr" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyFun (TyCon "GraphId") (TyApp (TyCon "Option") (TyCon "PartialAnalysis"))) (TyFun (TyCon "ProjectLoad") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartialAnalysis")))))))
(DFunDef false "projectEntryAnalysisOr" ((PVar "exportsFor") (PVar "kept") (PVar "load")) (EBlock (DoLet false false (PVar "roots") (EFieldAccess (EVar "load") "plRoots")) (DoLet false false (PVar "staleRef") (EApp (EVar "newStale") (ELit LUnit))) (DoLet false false (PVar "wread") (EApp (EApp (EVar "wrappedReadFor") (EVar "load")) (EVar "staleRef"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedNotesE") (EFieldAccess (EVar "load") "plParse")) (EFieldAccess (EVar "load") "plParseCache")) (EVar "wread")) (EFieldAccess (EVar "load") "plEntry")) (EVar "roots")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EMatch (EApp (EVar "kept") (EApp (EVar "graphIdOf") (EVar "mods"))) (arm (PCon "Some" (PVar "pa")) () (EApp (EVar "Some") (EVar "pa"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "sibling") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "internalFrontWalk") (EVar "sibling")) (EFieldAccess (EVar "load") "plRuntimeSrc")) (EFieldAccess (EVar "load") "plCoreSrc"))) (DoLet false false (PTuple PWild (PVar "resolved")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "servedResolve") (EVar "exportsFor")) (EVar "walk")) (EApp (EApp (EVar "chainKeyOf") (EFieldAccess (EVar "load") "plEntry")) (EVar "roots"))) (EVar "noLibraryTrees")) (EVar "mods")) (EApp (EVar "desugarGraph") (EVar "mods")))) (DoLet false false (PTuple (PVar "inputs") (PVar "files")) (EMatch (EFieldAccess (EVar "load") "plFacts") (arm (PCon "None") () (ETuple (EApp (EApp (EVar "ownedInputs") (EVar "load")) (EVar "mods")) (EVar "omEmpty"))) (arm (PCon "Some" (PVar "prepare")) () (EApp (EVar "prepare") (EVar "mods"))))) (DoLet false false (PVar "config") (ERecordUpdate (EVar "inputs") ((fa "diSibling" (EVar "sibling"))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "files")) (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EVar "checkModulesPartialK") (EVar "config")) (EVar "resolved"))) (EBlock (DoLet false false (PTuple (PVar "report") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChainReport") (EApp (EVar "RecordFiles") (EVar "files"))) (EVar "config")) (EVar "False")) (EApp (EApp (EVar "chainKeyOf") (EFieldAccess (EVar "load") "plEntry")) (EVar "roots"))) (EVar "mods")) (EVar "resolved"))) (DoExpr (EApp (EVar "Some") (EFieldAccess (EVar "report") "trPartial"))))))))))))))
(DTypeSig false "newStale" (TyFun (TyCon "Unit") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "newStale" (PWild) (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "midPath" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyCon "String")))
(DFunDef false "midPath" ((PTuple PWild (PVar "p") PWild)) (EVar "p"))
(DTypeSig true "seedAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "seedAll" ((PList) (PVar "buckets")) (EVar "buckets"))
(DFunDef false "seedAll" ((PCons (PVar "f") (PVar "fs")) (PVar "buckets")) (EApp (EApp (EVar "seedAll") (EVar "fs")) (EApp (EApp (EVar "seedBucket") (EVar "f")) (EVar "buckets"))))
(DTypeSig false "appendStale" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "appendStale" ((PVar "staleRef") (PVar "buckets")) (EApp (EApp (EVar "foldStale") (EUnOp "!" (EVar "staleRef"))) (EVar "buckets")))
(DTypeSig false "foldStale" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "foldStale" ((PList) (PVar "buckets")) (EVar "buckets"))
(DFunDef false "foldStale" ((PCons (PTuple (PVar "path") (PVar "d")) (PVar "rest")) (PVar "buckets")) (EApp (EApp (EVar "foldStale") (EVar "rest")) (EApp (EApp (EApp (EVar "pushDiag") (EVar "path")) (EVar "d")) (EApp (EApp (EVar "seedBucket") (EVar "path")) (EVar "buckets")))))
(DTypeSig false "resolvePass" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ResolveWalk") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyCon "LibraryTrees") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyApp (TyCon "List") (TyCon "ResolvedModule")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "ResolvedModule")))))))))))))))
(DFunDef false "resolvePass" ((PVar "exportsFor") (PVar "walk") (PVar "subjectOf") (PVar "trees") (PVar "served")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList) (PVar "buckets") (PVar "done")) (ETuple (EVar "buckets") (EApp (EVar "reverseL") (EVar "done")))) (clause ((PVar "known") (PVar "ids") (PCons (PAs "m" (PTuple (PVar "mid") (PVar "path") (PVar "desugared"))) (PVar "rest")) (PVar "buckets") (PVar "done")) (EBlock (DoLet false false (PVar "trusted") (EApp (EApp (EApp (EVar "moduleTrusted") (EFieldAccess (EVar "walk") "rwAllowInternal")) (EFieldAccess (EVar "walk") "rwTrusted")) (EVar "mid"))) (DoLet false false (PVar "subject") (EApp (EVar "subjectOf") (EVar "mid"))) (DoLet false false (PVar "checked") (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "trees") "ltChecked")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "rest"))))) (DoLet false false (PVar "graph") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EVar "joinNl") (EListLit (EVar "k") (EApp (EVar "boolKey") (EVar "trusted")) (EApp (EVar "classKey") (EApp (EApp (EVar "moduleClass") (EFieldAccess (EVar "walk") "rwClasses")) (EVar "mid"))) (EApp (EVar "boolKey") (EBinOp "==" (EApp (EVar "omSize") (EVar "known")) (ELit (LInt 0)))) (EApp (EVar "boolKey") (EApp (EVar "isSome") (EVar "subject"))) (EApp (EApp (EVar "treeKey") (EVar "trees")) (EVar "checked")))))) (EVar "served"))) (DoLet false false (PTuple (PVar "diags") (PVar "resolved") (PVar "ident")) (EApp (EApp (EApp (EApp (EApp (EVar "servedPass") (EVar "resolveSlot")) (EVar "graph")) (EVar "ids")) (EVar "m")) (ELam (PWild) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolveGraphModule") (EVar "checked")) (EVar "walk")) (EVar "subject")) (EVar "known")) (EVar "mid")) (EVar "desugared"))) (DoExpr (ETuple (EApp (EApp (EVar "resolveErrorDiags") (EVar "exportsFor")) (EApp (EVar "resolvedModuleErrors") (EVar "r"))) (EVar "r"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "option") (EVar "known")) (ELam ((PVar "exp")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "exp") "modId")) (EVar "exp")) (EVar "known")))) (EApp (EVar "resolvedExports") (EVar "resolved")))) (EApp (EApp (EApp (EVar "withIdentity") (EVar "mid")) (EVar "ident")) (EVar "ids"))) (EVar "rest")) (EApp (EApp (EApp (EVar "pushDiags") (EVar "path")) (EVar "diags")) (EVar "buckets"))) (EBinOp "::" (EVar "resolved") (EVar "done")))))))) (EVar "go")))
(DData Private "LibraryTrees" () ((variant "LibraryTrees" (ConNamed (field "ltChecked" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ltHeaded" (TyCon "Bool"))))) ())
(DTypeSig false "noLibraryTrees" (TyCon "LibraryTrees"))
(DFunDef false "noLibraryTrees" () (ERecordCreate "LibraryTrees" ((fa "ltChecked" (EVar "omEmpty")) (fa "ltHeaded" (EVar "False")))))
(DTypeSig false "treeKey" (TyFun (TyCon "LibraryTrees") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "treeKey" ((PVar "trees") (PVar "checked")) (EIf (EApp (EVar "not") (EVar "checked")) (ELit (LString "full")) (EIf (EFieldAccess (EVar "trees") "ltHeaded") (ELit (LString "heads")) (EIf (EVar "otherwise") (ELit (LString "file")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "resolveErrorDiags" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "resolveErrorDiags" ((PVar "exportsFor") (PVar "errs")) (EApp (EApp (EMethodRef "map") (EVar "diagOfResError")) (EApp (EApp (EVar "hintResErrors") (EVar "exportsFor")) (EVar "errs"))))
(DTypeSig false "resolvedBucketsOf" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "resolvedBucketsOf" ((PVar "exportsFor") (PVar "mods") (PVar "resolved")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "buckets") (PTuple (PVar "path") (PVar "errs"))) (EApp (EApp (EApp (EVar "pushDiags") (EVar "path")) (EApp (EApp (EVar "resolveErrorDiags") (EVar "exportsFor")) (EVar "errs"))) (EVar "buckets")))) (EApp (EApp (EVar "seedAll") (EApp (EApp (EMethodRef "map") (EVar "midPath")) (EVar "mods"))) (EListLit))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EMethodRef "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "resolved"))))
(DTypeSig false "withIdentity" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "withIdentity" ((PVar "mid") (PVar "ident") (PVar "ids")) (EApp (EApp (EApp (EVar "option") (EVar "ids")) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "i")) (EVar "ids")))) (EVar "ident")))
(DTypeSig false "boolKey" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "boolKey" ((PCon "True")) (ELit (LString "T")))
(DFunDef false "boolKey" ((PCon "False")) (ELit (LString "F")))
(DTypeSig false "classKey" (TyFun (TyCon "TrustClass") (TyCon "String")))
(DFunDef false "classKey" ((PCon "TrustOwnProject")) (ELit (LString "own")))
(DFunDef false "classKey" ((PCon "TrustDependency")) (ELit (LString "dep")))
(DFunDef false "classKey" ((PCon "TrustNoProject")) (ELit (LString "none")))
(DFunDef false "classKey" ((PCon "TrustWorkingDirectory")) (ELit (LString "cwd")))
(DFunDef false "classKey" ((PCon "TrustNoFile")) (ELit (LString "text")))
(DFunDef false "classKey" ((PCon "TrustHeld")) (ELit (LString "held")))
(DTypeSig false "typecheckPassReport" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))))))
(DFunDef false "typecheckPassReport" ((PVar "steps") (PVar "inputs") (PVar "carried") (PVar "chainKey") (PVar "mods") (PVar "resolved") (PVar "buckets")) (EBlock (DoLet false false (PVar "coreP") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "preludeKey") (EApp (EVar "resolvedPreludeKey") (EVar "resolved"))) (DoLet false false (PVar "modPairs") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PVar "blocked") (EApp (EApp (EApp (EVar "resolveBlockedMods") (EVar "buckets")) (EVar "omEmpty")) (EVar "mods"))) (DoLet false false (PVar "checkedMods") (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "mid") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "blocked"))))) (EVar "mods"))) (DoLet false false (PVar "checkedResolved") (EApp (EApp (EVar "restrictResolved") (EApp (EApp (EMethodRef "map") (EVar "modIdOf")) (EVar "checkedMods"))) (EVar "resolved"))) (DoLet false false (PVar "rejected") (EApp (EVar "bucketsResolveRejected") (EVar "buckets"))) (DoLet false false (PVar "valueMain") (EBinOp "&&" (EApp (EVar "not") (EVar "rejected")) (EApp (EApp (EVar "valueMainCandidate") (EVar "coreP")) (EVar "modPairs")))) (DoLet false false (PVar "seeded") (EMatch (EVar "steps") (arm (PCon "RecordSteps") () (EApp (EVar "Some") (EVar "omEmpty"))) (arm (PCon "RecordFiles" (PVar "files")) () (EApp (EVar "Some") (EVar "files"))) (arm (PCon "StoreSteps" PWild PWild PWild) () (EVar "None")) (arm (PCon "NoSteps") () (EVar "None")))) (DoLet false false (PVar "keyedApart") (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "m"))) (EVar "blocked")) (EApp (EVar "not") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EApp (EVar "moduleRows") (EVar "m"))) (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "interfaceRows") (EApp (EVar "fst") (EVar "m"))) (EApp (EVar "snd") (EVar "m"))))))))) (EVar "modPairs"))) (DoLet false false (PTuple (PVar "driven") (PVar "outputs")) (EMatch (EVar "seeded") (arm (PCon "Some" (PVar "files")) ((GBool (EVar "keyedApart"))) (EBlock (DoExpr (EApp (EApp (EVar "narrowInterfaces") (EVar "steps")) (EVar "mods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkModulesChainReportFor") (EVar "inputs")) (EVar "valueMain")) (EVar "chainKey")) (EApp (EApp (EApp (EVar "ServingWithin") (EApp (EApp (EMethodRef "map") (EVar "moduleStepKey")) (EVar "checkedMods"))) (EVar "files")) (EApp (EApp (EMethodRef "map") (EVar "modIdOf")) (EVar "mods")))) (EVar "checkedResolved"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChainReport") (EVar "steps")) (EVar "inputs")) (EVar "valueMain")) (EVar "chainKey")) (EVar "checkedMods")) (EVar "checkedResolved"))))) (DoLet false false (PVar "report") (EIf (EVar "rejected") (ERecordUpdate (EVar "driven") ((fa "trChecked" (EVar "None")))) (EVar "driven"))) (DoExpr (ETuple (EVar "report") (EVar "outputs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typecheckDiagsFold") (EVar "outputs")) (EFieldAccess (EVar "inputs") "diSibling")) (EApp (EApp (EApp (EVar "ServedWarnings") (EApp (EApp (EApp (EVar "option") (EVar "CompleteWarnings")) (EVar "CachedWarnings")) (EApp (EApp (EApp (EVar "foldServeKey") (EVar "steps")) (EVar "preludeKey")) (EVar "chainKey")))) (EVar "carried")) (EVar "omEmpty"))) (EVar "resolved")) (EVar "mods")) (EVar "modPairs")) (EApp (EApp (EMethodRef "map") (EVar "dropModSchemes")) (EFieldAccess (EVar "report") "trDiagnostics"))) (EVar "buckets"))))))
(DTypeSig false "checkChainReport" (TyFun (TyCon "ChainSteps") (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")))))))))
(DFunDef false "checkChainReport" ((PVar "steps") (PVar "inputs") (PVar "valueMain") (PVar "chainKey") (PVar "mods") (PVar "resolved")) (EBlock (DoExpr (EApp (EApp (EVar "narrowInterfaces") (EVar "steps")) (EVar "mods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkModulesChainReportFor") (EVar "inputs")) (EVar "valueMain")) (EVar "chainKey")) (EApp (EApp (EApp (EVar "stepKeysFor") (EVar "steps")) (EFieldAccess (EVar "inputs") "diStdlibOwned")) (EVar "mods"))) (EVar "resolved")))))
(DTypeSig false "narrowInterfaces" (TyFun (TyCon "ChainSteps") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "Unit"))))
(DFunDef false "narrowInterfaces" ((PCon "NoSteps") PWild) (ELit LUnit))
(DFunDef false "narrowInterfaces" (PWild (PVar "mods")) (EApp (EVar "retainModuleInterfaces") (EApp (EApp (EMethodRef "map") (EVar "modIdOf")) (EVar "mods"))))
(DTypeSig false "modIdOf" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyCon "String")))
(DFunDef false "modIdOf" ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))
(DTypeSig false "stepKeysFor" (TyFun (TyCon "ChainSteps") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "StepKeys")))))
(DFunDef false "stepKeysFor" ((PCon "RecordSteps") PWild (PVar "mods")) (EApp (EVar "Recording") (EApp (EApp (EMethodRef "map") (EVar "moduleStepKey")) (EVar "mods"))))
(DFunDef false "stepKeysFor" ((PCon "RecordFiles" (PVar "files")) PWild (PVar "mods")) (EApp (EApp (EVar "RecordingWithFiles") (EApp (EApp (EMethodRef "map") (EVar "moduleStepKey")) (EVar "mods"))) (EVar "files")))
(DFunDef false "stepKeysFor" ((PCon "StoreSteps" (PVar "seeded") (PVar "content") (PVar "expected")) PWild (PVar "mods")) (EApp (EApp (EApp (EApp (EVar "RecordingForFiles") (EApp (EApp (EMethodRef "map") (EVar "moduleStepKey")) (EVar "mods"))) (EVar "seeded")) (EVar "content")) (EVar "expected")))
(DFunDef false "stepKeysFor" ((PCon "NoSteps") (PVar "owned") (PVar "mods")) (EApp (EVar "ReadOnly") (EApp (EApp (EVar "fileStepKeys") (EVar "owned")) (EVar "mods"))))
(DTypeSig false "fileStepKeys" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "fileStepKeys" ((PVar "owned")) (EApp (EMethodRef "map") (ELam ((PVar "m")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "modIdOf") (EVar "m"))) (EVar "owned")) (EApp (EVar "moduleStepKey") (EVar "m")) (EVar "None")))))
(DTypeSig true "servingKeys" (TyFun (TyCon "FrontDriveIn") (TyApp (TyCon "Option") (TyCon "StepKeys"))))
(DFunDef false "servingKeys" ((PVar "d")) (EMatch (EFieldAccess (EVar "d") "fdMods") (arm (PList) () (EVar "None")) (arm (PVar "mods") () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EApp (EApp (EVar "stepKeysFor") (EVar "NoSteps")) (EFieldAccess (EFieldAccess (EVar "d") "fdInputs") "diStdlibOwned")) (EVar "mods")))) (EApp (EVar "resolvedPreludeKey") (EFieldAccess (EVar "d") "fdResolved"))))))
(DTypeSig true "servingTreeKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FrontDriveIn") (TyApp (TyCon "Option") (TyCon "StepKeys")))))
(DFunDef false "servingTreeKeys" ((PVar "seeded") (PVar "d")) (EApp (EApp (EApp (EVar "savedTreeKeys") (EVar "seeded")) (EFieldAccess (EVar "d") "fdMods")) (EFieldAccess (EVar "d") "fdResolved")))
(DTypeSig true "savedTreeKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "Option") (TyCon "StepKeys"))))))
(DFunDef false "savedTreeKeys" ((PList) PWild PWild) (EVar "None"))
(DFunDef false "savedTreeKeys" ((PVar "seeded") (PVar "mods") (PVar "resolved")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "ReadOnlyTrees") (EApp (EApp (EVar "fileStepKeys") (EApp (EApp (EVar "omFromNames") (EVar "seeded")) (EVar "omEmpty"))) (EVar "mods"))))) (EApp (EVar "resolvedPreludeKey") (EVar "resolved"))))
(DData Private "GraphWarnings" () ((variant "CompleteWarnings" (ConPos)) (variant "CachedWarnings" (ConPos (TyCon "String"))) (variant "ServedWarnings" (ConPos (TyCon "GraphWarnings") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))))) ())
(DTypeSig false "typecheckDiagsFold" (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "GraphWarnings") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))))))
(DFunDef false "typecheckDiagsFold" ((PVar "outputs") (PVar "sibling") (PVar "allWarnings") (PVar "resolved") (PVar "mods") (PVar "modPairs") (PVar "tcByMid") (PVar "buckets")) (EBlock (DoLet false false (PVar "seeded") (EApp (EApp (EVar "restrictedPairs") (EFieldAccess (EVar "outputs") "doServed")) (EFieldAccess (EVar "outputs") "doCarried"))) (DoLet false false (PTuple (PVar "warnings") (PVar "carried")) (EMatch (EVar "allWarnings") (arm (PCon "ServedWarnings" (PVar "base") (PVar "rows") (PVar "stored")) () (ETuple (EVar "base") (EApp (EApp (EVar "omFromPairs") (EBinOp "++" (EApp (EApp (EVar "restrictedPairs") (EFieldAccess (EVar "outputs") "doServed")) (EVar "stored")) (EVar "seeded"))) (EVar "rows")))) (arm PWild () (ETuple (EVar "allWarnings") (EApp (EApp (EVar "omFromPairs") (EVar "seeded")) (EVar "omEmpty")))))) (DoLet false false (PVar "served") (EMatch (EVar "warnings") (arm (PCon "CachedWarnings" (PVar "key")) () (EApp (EVar "Some") (EVar "key"))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "coreP") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "preludeDecls") (EBinOp "++" (EApp (EVar "resolvedRuntime") (EVar "resolved")) (EVar "coreP"))) (DoLet false false (PVar "desugaredPool") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "modPairs"))) (EVar "omEmpty"))) (DoLet false false (PVar "passes") (ERecordCreate "RawPasses" ((fa "rpCarried" (EVar "carried")) (fa "rpCoreExports" (EApp (EVar "coreExports") (EVar "coreP"))) (fa "rpExports" (EApp (EVar "resolvedExportTable") (EVar "resolved"))) (fa "rpSubjectOf" (EApp (EApp (EVar "importerSubject") (EVar "sibling")) (EVar "modPairs"))) (fa "rpPool" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "rawPairOf")) (EVar "mods"))) (EVar "omEmpty"))) (fa "rpPrelude" (EVar "preludeDecls")) (fa "rpShadowPool" (EApp (EVar "preludeStandaloneSet") (EVar "preludeDecls"))) (fa "rpShadowGraph" (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "preludeDecls")) (EVar "modPairs"))) (fa "rpOutputs" (EVar "outputs")) (fa "rpDesugared" (EVar "desugaredPool")) (fa "rpTc" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "tcByMid"))) (EVar "omEmpty"))) (fa "rpResErrors" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "resolvedErrorsByModule") (EVar "resolved"))) (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "foldModuleTc") (EVar "passes")) (EApp (EApp (EApp (EVar "option") (EVar "None")) (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "foldGraphPart") (EVar "k")) (EVar "outputs")) (EVar "mods")) (EApp (EVar "listLen") (EVar "modPairs"))) (EVar "desugaredPool")))) (EVar "served"))) (EVar "omEmpty")) (EVar "omEmpty")) (EVar "mods")) (EVar "buckets")))))
(DData Private "RawPasses" () ((variant "RawPasses" (ConNamed (field "rpCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "rpCoreExports" (TyCon "ModuleExports")) (field "rpExports" (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))) (field "rpSubjectOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))) (field "rpPool" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (field "rpPrelude" (TyApp (TyCon "List") (TyCon "Decl"))) (field "rpShadowPool" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rpShadowGraph" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "rpOutputs" (TyCon "DriveOutputs")) (field "rpDesugared" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (field "rpTc" (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (field "rpResErrors" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ResError"))))))) ())
(DTypeSig false "foldServeKey" (TyFun (TyCon "ChainSteps") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "foldServeKey" ((PCon "NoSteps") PWild PWild) (EVar "None"))
(DFunDef false "foldServeKey" ((PCon "StoreSteps" PWild PWild PWild) PWild PWild) (EVar "None"))
(DFunDef false "foldServeKey" (PWild (PCon "Some" (PTuple (PVar "rk") (PVar "ck"))) (PVar "chainKey")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "chainFullKey") (EVar "rk")) (EVar "ck")) (EVar "chainKey"))))
(DFunDef false "foldServeKey" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "resolvedBuckets" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "String") (TyFun (TyCon "LibraryTrees") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "ResolvedProgram"))))))))))
(DFunDef false "resolvedBuckets" ((PVar "exportsFor") (PVar "walk") (PVar "chainKey") (PVar "trees") (PVar "mods") (PVar "modPairs")) (EBlock (DoExpr (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "walk") "rwPreludeKey")) (EApp (EVar "retainPassEntries") (EApp (EApp (EMethodRef "map") (EVar "modIdOf")) (EVar "mods"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "servedResolve") (EVar "exportsFor")) (EVar "walk")) (EVar "chainKey")) (EVar "trees")) (EVar "mods")) (EVar "modPairs")))))
(DTypeSig false "servedResolve" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "String") (TyFun (TyCon "LibraryTrees") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "ResolvedProgram"))))))))))
(DFunDef false "servedResolve" ((PVar "exportsFor") (PVar "walk") (PVar "chainKey") (PVar "trees") (PVar "mods") (PVar "modPairs")) (EBlock (DoLet false false (PTuple (PVar "buckets") (PVar "resolved")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolvePass") (EVar "exportsFor")) (EVar "walk")) (EApp (EApp (EVar "importerSubject") (EFieldAccess (EVar "walk") "rwSibling")) (EVar "modPairs"))) (EVar "trees")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "rk") (PVar "ck"))) (EApp (EApp (EApp (EVar "chainFullKey") (EVar "rk")) (EVar "ck")) (EVar "chainKey")))) (EFieldAccess (EVar "walk") "rwPreludeKey"))) (EVar "omEmpty")) (EVar "omEmpty")) (EApp (EApp (EVar "desugaredTriples") (EVar "mods")) (EVar "modPairs"))) (EApp (EApp (EVar "seedAll") (EApp (EApp (EMethodRef "map") (EVar "midPath")) (EVar "mods"))) (EListLit))) (EListLit))) (DoExpr (ETuple (EVar "buckets") (EApp (EApp (EVar "assembleResolved") (EVar "walk")) (EVar "resolved"))))))
(DTypeSig false "desugaredTriples" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "desugaredTriples" ((PCons (PTuple (PVar "mid") (PVar "path") PWild) (PVar "ms")) (PCons (PTuple PWild (PVar "decls")) (PVar "ps"))) (EBinOp "::" (ETuple (EVar "mid") (EVar "path") (EVar "decls")) (EApp (EApp (EVar "desugaredTriples") (EVar "ms")) (EVar "ps"))))
(DFunDef false "desugaredTriples" (PWild PWild) (EListLit))
(DTypeSig true "desugaredModPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "desugaredModPairs" ((PVar "mods")) (EApp (EVar "desugarGraph") (EVar "mods")))
(DTypeSig false "rawPairOf" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rawPairOf" ((PTuple (PVar "mid") PWild (PVar "prog"))) (ETuple (EVar "mid") (EVar "prog")))
(DTypeSig true "midToDesugaredPair" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "midToDesugaredPair" ((PTuple (PVar "mid") (PVar "path") (PVar "prog"))) (ETuple (EVar "mid") (EApp (EApp (EApp (EVar "desugarModule") (EVar "mid")) (EVar "path")) (EVar "prog"))))
(DTypeSig true "chainKeyOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "chainKeyOf" ((PVar "entry") (PVar "roots")) (EApp (EVar "joinNl") (EBinOp "::" (EVar "entry") (EVar "roots"))))
(DTypeSig false "moduleStepKey" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "moduleStepKey" ((PTuple (PVar "mid") (PVar "path") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (EApp (EApp (EApp (EVar "moduleSourceKey") (EVar "mid")) (EVar "path")) (EVar "src")))) (EApp (EVar "loadedSourceOf") (EVar "path"))))
(DTypeSig false "desugarModule" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "desugarModule" ((PVar "mid") (PVar "path") (PVar "prog")) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "desugarStamped") (EVar "mid")) (ELit (LString ""))) (EVar "prog"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "desugarKey") (EVar "path")) (EVar "src")) (EVar "prog"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EVar "moduleDesugarCacheRef"))) (arm (PCon "Some" (PVar "decls")) () (EVar "decls")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "decls") (EApp (EApp (EApp (EVar "desugarStamped") (EVar "mid")) (ELit (LString ""))) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleDesugarCacheRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "decls")) (EUnOp "!" (EVar "moduleDesugarCacheRef"))))) (DoExpr (EVar "decls"))))))))))
(DTypeSig false "desugarKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "desugarKey" ((PVar "path") (PVar "src") (PVar "prog")) (EApp (EVar "joinNl") (EBinOp "::" (EVar "path") (EBinOp "++" (EApp (EVar "importTargets") (EVar "prog")) (EListLit (EVar "src"))))))
(DTypeSig false "importTargets" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importTargets" ((PVar "prog")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" PWild (PVar "target") PWild) () (EApp (EVar "Some") (EApp (EVar "useModId") (EVar "target")))) (arm PWild () (EVar "None"))))) (EVar "prog")))
(DTypeSig false "desugaredPairUnless" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "desugaredPairUnless" ((PVar "unmemoed") (PAs "m" (PTuple (PVar "mid") PWild (PVar "prog")))) (EIf (EApp (EApp (EDictApp "elem") (EVar "mid")) (EVar "unmemoed")) (ETuple (EVar "mid") (EApp (EApp (EApp (EVar "desugarStamped") (EVar "mid")) (ELit (LString ""))) (EVar "prog"))) (EIf (EVar "otherwise") (EApp (EVar "midToDesugaredPair") (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "desugarGraph" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "desugarGraph" () (EApp (EVar "desugarGraphSkipping") (EListLit)))
(DTypeSig false "desugarGraphSkipping" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "desugarGraphSkipping" ((PVar "unmemoed") (PVar "mods")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (EApp (EVar "desugaredPairUnless") (EVar "unmemoed"))) (EVar "mods"))) (DoLet false false (PVar "old") (EUnOp "!" (EVar "moduleDesugarCacheRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleDesugarCacheRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "keptDesugared") (EVar "old")) (EVar "mods"))) (EVar "omEmpty")))) (DoExpr (EVar "pairs"))))
(DTypeSig false "keptDesugared" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "keptDesugared" (PWild (PList)) (EListLit))
(DFunDef false "keptDesugared" ((PVar "old") (PCons (PTuple PWild (PVar "path") (PVar "prog")) (PVar "rest"))) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "None") () (EApp (EApp (EVar "keptDesugared") (EVar "old")) (EVar "rest"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "desugarKey") (EVar "path")) (EVar "src")) (EVar "prog"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "old")) (arm (PCon "Some" (PVar "decls")) () (EBinOp "::" (ETuple (EVar "key") (EVar "decls")) (EApp (EApp (EVar "keptDesugared") (EVar "old")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "keptDesugared") (EVar "old")) (EVar "rest")))))))))
(DTypeSig false "moduleDesugarCacheRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "moduleDesugarCacheRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "diagCode" (TyFun (TyCon "Diag") (TyCon "DiagId")))
(DFunDef false "diagCode" ((PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild)) (EVar "code"))
(DTypeSig false "resolveRejected" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Bool")))
(DFunDef false "resolveRejected" () (EApp (EVar "anyList") (ELam ((PVar "d")) (EBinOp "&&" (EApp (EVar "diagIsError") (EVar "d")) (EBinOp "==" (EApp (EVar "diagIdKind") (EApp (EVar "diagCode") (EVar "d"))) (ELit (LString "resolve")))))))
(DTypeSig false "resolveBlockedMods" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "resolveBlockedMods" (PWild (PVar "blocked") (PList)) (EVar "blocked"))
(DFunDef false "resolveBlockedMods" ((PVar "buckets") (PVar "blocked") (PCons (PTuple (PVar "mid") (PVar "path") (PVar "prog")) (PVar "rest"))) (EBlock (DoLet false false (PVar "rejected") (EMatch (EApp (EApp (EVar "lookupBucket") (EVar "path")) (EVar "buckets")) (arm (PCon "Some" (PVar "ds")) () (EApp (EVar "resolveRejected") (EVar "ds"))) (arm (PCon "None") () (EVar "False")))) (DoLet false false (PVar "blocks") (EBinOp "||" (EVar "rejected") (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "blocked")))) (EApp (EVar "useModuleIds") (EVar "prog"))))) (DoExpr (EApp (EApp (EApp (EVar "resolveBlockedMods") (EVar "buckets")) (EIf (EVar "blocks") (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "blocked")) (EVar "blocked"))) (EVar "rest")))))
(DTypeSig false "foldModuleTc" (TyFun (TyCon "RawPasses") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))))
(DFunDef false "foldModuleTc" ((PVar "passes") (PVar "graph") (PVar "k0") (PVar "i0") (PVar "ms0") (PVar "b0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList) (PVar "buckets")) (EVar "buckets")) (clause ((PVar "known") (PVar "ids") (PCons (PTuple (PVar "mid") (PVar "path") (PVar "prog")) (PVar "rest")) (PVar "buckets")) (EBlock (DoLet false false (PVar "sibling") (EApp (EVar "isSome") (EApp (EFieldAccess (EVar "passes") "rpSubjectOf") (EVar "mid")))) (DoLet false false (PTuple (PVar "rawDiags") (PVar "exp") (PVar "ident")) (EApp (EApp (EApp (EApp (EApp (EVar "servedPass") (EVar "foldSlot")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EVar "joinNl") (EListLit (EVar "k") (EApp (EVar "boolKey") (EVar "sibling")))))) (EVar "graph"))) (EVar "ids")) (ETuple (EVar "mid") (EVar "path") (EVar "prog"))) (ELam (PWild) (EApp (EApp (EApp (EVar "servedOrRawDiags") (EVar "passes")) (EVar "known")) (ETuple (EVar "mid") (EVar "path") (EVar "prog")))))) (DoLet false false (PTuple (PVar "tcErrs") (PVar "tcWarns")) (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EListLit))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpTc")))) (DoLet false false (PVar "tcReported") (EMatch (EApp (EApp (EVar "lookupBucket") (EVar "path")) (EVar "buckets")) (arm (PCon "Some" (PVar "existing")) () (EApp (EVar "not") (EApp (EVar "resolveRejected") (EVar "existing")))) (arm (PCon "None") () (EVar "True")))) (DoLet false false (PVar "errDiags") (EIf (EVar "tcReported") (EApp (EApp (EMethodRef "map") (EVar "diagOfTypeError")) (EVar "tcErrs")) (EListLit))) (DoLet false false (PVar "warnDiags") (EIf (EVar "tcReported") (EApp (EApp (EMethodRef "map") (EVar "diagOfTypeWarning")) (EVar "tcWarns")) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "exp") "modId")) (EVar "exp")) (EVar "known"))) (EApp (EApp (EApp (EVar "withIdentity") (EVar "mid")) (EVar "ident")) (EVar "ids"))) (EVar "rest")) (EApp (EApp (EApp (EVar "pushDiags") (EVar "path")) (EBinOp "++" (EBinOp "++" (EVar "rawDiags") (EVar "errDiags")) (EVar "warnDiags"))) (EVar "buckets")))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "k0")) (EVar "i0")) (EVar "ms0")) (EVar "b0"))))
(DTypeSig false "servedOrRawDiags" (TyFun (TyCon "RawPasses") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "ModuleExports"))))))
(DFunDef false "servedOrRawDiags" ((PVar "passes") (PVar "known") (PTuple (PVar "mid") (PVar "path") (PVar "prog"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpCarried")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpExports"))) (arm (PTuple (PCon "Some" (PVar "rows")) (PCon "Some" (PVar "exp"))) () (ETuple (EApp (EApp (EMethodRef "map") (EVar "diagOfCarried")) (EVar "rows")) (EVar "exp"))) (arm PWild () (EApp (EApp (EApp (EVar "rawTreeDiags") (EVar "passes")) (EVar "known")) (ETuple (EVar "mid") (EVar "path") (EVar "prog"))))))
(DTypeSig false "isRawPassCode" (TyFun (TyCon "DiagCode") (TyCon "Bool")))
(DFunDef false "isRawPassCode" ((PCon "RCannotDerive")) (EVar "True"))
(DFunDef false "isRawPassCode" ((PCon "WGuardInexhaustive")) (EVar "True"))
(DFunDef false "isRawPassCode" ((PCon "WNonexhaustiveClauses")) (EVar "True"))
(DFunDef false "isRawPassCode" ((PCon "WPreludeMethodShadow")) (EVar "True"))
(DFunDef false "isRawPassCode" ((PCon "WUnreachableClause")) (EVar "True"))
(DFunDef false "isRawPassCode" (PWild) (EVar "False"))
(DTypeSig true "rawPassRows" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))
(DFunDef false "rawPassRows" () (EApp (EMethodRef "filterMap") (EVar "rawPassRow")))
(DTypeSig false "rawPassRow" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "TcDiag"))))
(DFunDef false "rawPassRow" ((PCon "Diag" (PVar "sev") (PCon "Coded" (PVar "code")) (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") PWild)) (EIf (EApp (EVar "isRawPassCode") (EVar "code")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EApp (EVar "carriedSeverity") (EVar "sev"))) (EVar "loc")) (EVar "msg")) (EVar "help")) (EApp (EVar "carriedFix") (EVar "fix"))) (EVar "TcAlone"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "rawPassRow" (PWild) (EVar "None"))
(DTypeSig false "carriedSeverity" (TyFun (TyCon "Severity") (TyCon "Int")))
(DFunDef false "carriedSeverity" ((PCon "SevError")) (ELit (LInt 1)))
(DFunDef false "carriedSeverity" ((PCon "SevWarning")) (ELit (LInt 2)))
(DTypeSig false "severityOfCarried" (TyFun (TyCon "Int") (TyCon "Severity")))
(DFunDef false "severityOfCarried" ((PLit (LInt 1))) (EVar "SevError"))
(DFunDef false "severityOfCarried" (PWild) (EVar "SevWarning"))
(DTypeSig false "carriedFix" (TyFun (TyApp (TyCon "Option") (TyCon "Fix")) (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))
(DFunDef false "carriedFix" ((PCon "Some" (PCon "Fix" (PVar "l") (PVar "r")))) (EApp (EVar "Some") (ETuple (EVar "l") (EVar "r"))))
(DFunDef false "carriedFix" (PWild) (EVar "None"))
(DTypeSig false "diagOfCarried" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfCarried" ((PCon "TcDiag" (PVar "code") (PVar "severity") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EApp (EVar "severityOfCarried") (EVar "severity"))) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EApp (EApp (EMethodRef "map") (EVar "fixOfLocRepl")) (EVar "fix"))) (EApp (EApp (EVar "placesOf") (EVar "diagOfCarried")) (EVar "behind"))))
(DTypeSig true "errorsOfRows" (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "errorsOfRows" ((PVar "carried") (PVar "errs")) (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EApp (EApp (EMethodRef "map") (EVar "diagOfCarried")) (EVar "carried"))) (EApp (EApp (EMethodRef "map") (EVar "diagOfTypeError")) (EVar "errs"))))
(DTypeSig false "rawTreeDiags" (TyFun (TyCon "RawPasses") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "ModuleExports"))))))
(DFunDef false "rawTreeDiags" ((PVar "passes") (PVar "known") (PTuple (PVar "mid") PWild (PVar "prog"))) (EBlock (DoLet false false (PVar "desugared") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpDesugared")))) (DoLet false false (PVar "surface") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpExports"))) (DoLet false false (PVar "subject") (EApp (EFieldAccess (EVar "passes") "rpSubjectOf") (EVar "mid"))) (DoLet false false (PTuple (PVar "imported") (PVar "exp")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "importedCtorDeclsStep") (EVar "surface")) (EFieldAccess (EVar "passes") "rpCoreExports")) (EFieldAccess (EVar "passes") "rpPool")) (EVar "subject")) (EVar "known")) (ETuple (EVar "mid") (EVar "desugared")))) (DoLet false false (PVar "guardWarns") (EApp (EApp (EApp (EVar "checkedGuardWarnings") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "passes") "rpResErrors")))) (EBinOp "++" (EVar "imported") (EFieldAccess (EVar "passes") "rpPrelude"))) (EVar "prog"))) (DoLet false false (PVar "shadowDiags") (EApp (EApp (EMethodRef "map") (EApp (EVar "preludeShadowWarnToDiag") (EVar "mid"))) (EApp (EApp (EVar "preludeStandaloneShadowsWith") (EFieldAccess (EVar "passes") "rpShadowPool")) (EVar "desugared")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "deriveErrToDiag")) (EApp (EVar "checkDerives") (EVar "prog"))) (EApp (EApp (EMethodRef "map") (EVar "guardWarnToDiag")) (EVar "guardWarns"))) (EVar "shadowDiags")) (EVar "exp")))))
(DData Private "PassKey" () ((variant "PassKey" (ConNamed (field "pkGraph" (TyCon "String")) (field "pkPath" (TyCon "String")) (field "pkSource" (TyCon "String")) (field "pkImports" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))) ())
(DImpl true "Eq" ((TyCon "PassKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PassKey" ((rf "pkGraph" (PVar "$der$a0")) (rf "pkPath" (PVar "$der$a1")) (rf "pkSource" (PVar "$der$a2")) (rf "pkImports" (PVar "$der$a3"))) false) (PRec "PassKey" ((rf "pkGraph" (PVar "$der$b0")) (rf "pkPath" (PVar "$der$b1")) (rf "pkSource" (PVar "$der$b2")) (rf "pkImports" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DData Private "PassEntry" ("a") ((variant "PassEntry" (ConNamed (field "peKey" (TyCon "PassKey")) (field "peIdentity" (TyCon "Int")) (field "peDiags" (TyApp (TyCon "List") (TyCon "Diag"))) (field "peValue" (TyVar "a"))))) ())
(DData Private "PassCaches" () ((variant "PassCaches" (ConNamed (field "pcResolve" (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyCon "ResolvedModule")))) (field "pcFold" (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyCon "ModuleExports")))) (field "pcSerial" (TyCon "Int"))))) ())
(DTypeSig false "passCacheRef" (TyApp (TyCon "Ref") (TyCon "PassCaches")))
(DFunDef false "passCacheRef" () (EApp (EVar "Ref") (EApp (EVar "emptyPassCaches") (ELit LUnit))))
(DTypeSig false "emptyPassCaches" (TyFun (TyCon "Unit") (TyCon "PassCaches")))
(DFunDef false "emptyPassCaches" (PWild) (ERecordCreate "PassCaches" ((fa "pcResolve" (EVar "omEmpty")) (fa "pcFold" (EVar "omEmpty")) (fa "pcSerial" (ELit (LInt 0))))))
(DData Private "PassSlot" ("a") ((variant "PassSlot" (ConNamed (field "slotEntries" (TyFun (TyCon "PassCaches") (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyVar "a"))))) (field "slotKeep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "PassEntry") (TyVar "a")) (TyFun (TyCon "PassCaches") (TyCon "PassCaches")))))))) ())
(DTypeSig false "resolveSlot" (TyApp (TyCon "PassSlot") (TyCon "ResolvedModule")))
(DFunDef false "resolveSlot" () (ERecordCreate "PassSlot" ((fa "slotEntries" (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcResolve"))) (fa "slotKeep" (ELam ((PVar "mid") (PVar "entry") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "pcResolve" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "c") "pcResolve"))))))))))
(DTypeSig false "foldSlot" (TyApp (TyCon "PassSlot") (TyCon "ModuleExports")))
(DFunDef false "foldSlot" () (ERecordCreate "PassSlot" ((fa "slotEntries" (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcFold"))) (fa "slotKeep" (ELam ((PVar "mid") (PVar "entry") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "pcFold" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "c") "pcFold"))))))))))
(DTypeSig false "retainPassEntries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))
(DFunDef false "retainPassEntries" ((PVar "mids")) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "passCacheRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (ERecordUpdate (EVar "c") ((fa "pcResolve" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "c") "pcResolve"))) (fa "pcFold" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "c") "pcFold")))))))))
(DTypeSig true "clearProjectPassEntries" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearProjectPassEntries" ((PLit LUnit)) (EApp (EVar "retainPassEntries") (EListLit)))
(DTypeSig false "keepPassEntry" (TyFun (TyApp (TyCon "PassSlot") (TyVar "a")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "PassEntry") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "keepPassEntry" ((PVar "slot") (PVar "mid") (PVar "entry")) (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (EApp (EApp (EApp (EFieldAccess (EVar "slot") "slotKeep") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "passCacheRef") "value"))))
(DTypeSig false "freshPassIdentity" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "freshPassIdentity" (PWild) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "passCacheRef") "value")) (DoLet false false (PVar "next") (EBinOp "+" (EFieldAccess (EVar "c") "pcSerial") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (ERecordUpdate (EVar "c") ((fa "pcSerial" (EVar "next")))))) (DoExpr (EVar "next"))))
(DTypeSig false "servedPass" (TyFun (TyApp (TyCon "PassSlot") (TyVar "a")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyVar "a")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyVar "a") (TyApp (TyCon "Option") (TyCon "Int"))))))))))
(DFunDef false "servedPass" (PWild (PCon "None") PWild PWild (PVar "compute")) (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EVar "None")))))
(DFunDef false "servedPass" ((PVar "slot") (PCon "Some" (PVar "g")) (PVar "ids") (PTuple (PVar "mid") (PVar "path") (PVar "prog")) (PVar "compute")) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EApp (EVar "Some") (EApp (EVar "freshPassIdentity") (ELit LUnit))))))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoLet false false (PVar "key") (ERecordCreate "PassKey" ((fa "pkGraph" (EVar "g")) (fa "pkPath" (EVar "path")) (fa "pkSource" (EVar "src")) (fa "pkImports" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "ids")))) (EApp (EVar "useModuleIds") (EVar "prog"))))))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EApp (EFieldAccess (EVar "slot") "slotEntries") (EFieldAccess (EVar "passCacheRef") "value")))) (ELam ((PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EVar "e") "peKey") (EVar "key")) (EApp (EVar "Some") (EVar "e")) (EVar "None"))))) (DoExpr (EMatch (EVar "hit") (arm (PCon "Some" (PVar "e")) () (ETuple (EFieldAccess (EVar "e") "peDiags") (EFieldAccess (EVar "e") "peValue") (EApp (EVar "Some") (EFieldAccess (EVar "e") "peIdentity")))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoLet false false (PVar "ident") (EApp (EVar "freshPassIdentity") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "keepPassEntry") (EVar "slot")) (EVar "mid")) (ERecordCreate "PassEntry" ((fa "peKey" (EVar "key")) (fa "peIdentity" (EVar "ident")) (fa "peDiags" (EVar "diags")) (fa "peValue" (EVar "value")))))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EApp (EVar "Some") (EVar "ident"))))))))))))
(DTypeSig false "foldGraphPart" (TyFun (TyCon "String") (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "foldGraphPart" ((PVar "chainFull") (PVar "outputs") (PVar "mods") (PVar "count") (PVar "pool")) (EBlock (DoLet false false (PVar "declarers") (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "mid") PWild PWild)) (EApp (EApp (EVar "anyList") (EVar "declaresInterface")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "pool")))))) (EVar "mods"))) (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "path") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "path")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "src")))) (ELit (LString ""))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))) (EVar "declarers"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isSome")) (EVar "rows")) (EApp (EVar "Some") (EApp (EVar "joinNl") (EBinOp "++" (EListLit (EApp (EVar "lenKey") (EVar "chainFull")) (EApp (EVar "lenKey") (EApp (EVar "intToString") (EDictApp "count"))) (EApp (EVar "lenKey") (EApp (EVar "ifaceIndexText") (EFieldAccess (EVar "outputs") "doIfaceExports")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "optionOr") (ELit (LString "")))) (EVar "rows"))))) (EVar "None")))))
(DTypeSig false "declaresInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresInterface" ((PRec "DInterface" () false)) (EVar "True"))
(DFunDef false "declaresInterface" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declaresInterface") (EVar "d")))
(DFunDef false "declaresInterface" (PWild) (EVar "False"))
(DTypeSig false "ifaceIndexText" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyCon "String")))
(DFunDef false "ifaceIndexText" ((PVar "idx")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (EApp (EApp (EVar "ifaceRowsText") (EVar "mid")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "idx"))))) (EApp (EVar "omKeys") (EVar "idx")))))
(DTypeSig false "ifaceRowsText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyCon "String"))))
(DFunDef false "ifaceRowsText" ((PVar "mid") (PVar "rows")) (EApp (EVar "stringConcat") (EBinOp "::" (EApp (EVar "lenKey") (EVar "mid")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "fst") (EVar "row"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "joinNl") (EApp (EVar "snd") (EVar "row")))))) (ELit (LString ""))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "rows"))))))
(DTypeSig true "analyzeProjectToLines" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))))
(DFunDef false "analyzeProjectToLines" ((PVar "cacheRef") (PVar "read") (PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PVar "load") (ERecordUpdate (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (EVar "read")) (EVar "entry")) (EVar "roots")) (EVar "runtimeSrc")) (EVar "coreSrc")) ((fa "plCache" (EVar "cacheRef"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "analyzeProject") (EVar "noStdlibExports")) (EApp (EVar "openQuery") (EVar "load"))) (EVar "projectLines")) (EVar "joinNl")))))
(DTypeSig false "projectLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "projectLines" ((PList)) (EListLit))
(DFunDef false "projectLines" ((PCons (PTuple (PVar "file") (PVar "ds")) (PVar "rest"))) (EBinOp "::" (EBinOp "++" (ELit (LString "## FILE ")) (EVar "file")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "ppDiagLoc")) (EVar "ds")) (EApp (EVar "projectLines") (EVar "rest")))))
(DTypeSig false "ppDiagLoc" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "ppDiagLoc" ((PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "None") PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))))
(DFunDef false "ppDiagLoc" ((PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild PWild)) PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString "@"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "sl") (ELit (LInt 1)))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))))
(DTypeSig true "cjPosition" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "cjPosition" ((PVar "line") (PVar "ch")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "ch"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))))))
(DTypeSig true "cjRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))))
(DFunDef false "cjRange" ((PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "end")) (EApp (EApp (EVar "cjPosition") (EVar "el")) (EVar "ec"))) (ETuple (ELit (LString "start")) (EApp (EApp (EVar "cjPosition") (EVar "sl")) (EVar "sc"))))))
(DTypeSig true "cjRangeOfLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Json"))))
(DFunDef false "cjRangeOfLoc" ((PVar "src") (PVar "loc")) (EApp (EApp (EVar "cjRangeOfLocIn") (EApp (EVar "sourceIndexOf") (EVar "src"))) (EVar "loc")))
(DTypeSig false "sourceIndexOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SourceIndex"))))
(DFunDef false "sourceIndexOf" ((PLit (LString ""))) (EVar "None"))
(DFunDef false "sourceIndexOf" ((PVar "src")) (EApp (EVar "Some") (EApp (EVar "indexSource") (EVar "src"))))
(DTypeSig false "cjRangeOfLocIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Json"))))
(DFunDef false "cjRangeOfLocIn" ((PCon "None") (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EApp (EApp (EApp (EApp (EVar "cjRange") (EBinOp "-" (EVar "sl") (ELit (LInt 1)))) (EVar "sc")) (EBinOp "-" (EVar "el") (ELit (LInt 1)))) (EVar "ec")))
(DFunDef false "cjRangeOfLocIn" ((PCon "Some" (PVar "index")) (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "start"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "a") (PVar "b")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "end"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "c") (PVar "d")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "cjRange") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))))))))))))))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EVar "positions")))))
(DFunDef false "cjRangeOfLocIn" (PWild (PCon "None")) (EVar "JNull"))
(DTypeSig false "cjSevCode" (TyFun (TyCon "Severity") (TyCon "Int")))
(DFunDef false "cjSevCode" ((PCon "SevError")) (ELit (LInt 1)))
(DFunDef false "cjSevCode" (PWild) (ELit (LInt 2)))
(DTypeSig true "optField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Json")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "optField" ((PVar "k") (PCon "Some" (PVar "v"))) (EListLit (ETuple (EVar "k") (EVar "v"))))
(DFunDef false "optField" (PWild (PCon "None")) (EListLit))
(DTypeSig true "cjFixJson" (TyFun (TyCon "Fix") (TyCon "Json")))
(DFunDef false "cjFixJson" () (EApp (EVar "cjFixJsonWithSource") (ELit (LString ""))))
(DTypeSig false "cjFixJsonWithSource" (TyFun (TyCon "String") (TyFun (TyCon "Fix") (TyCon "Json"))))
(DFunDef false "cjFixJsonWithSource" ((PVar "src")) (EApp (EVar "cjFixJsonIn") (EApp (EVar "sourceIndexOf") (EVar "src"))))
(DTypeSig false "cjFixJsonIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Fix") (TyCon "Json"))))
(DFunDef false "cjFixJsonIn" ((PVar "index") (PCon "Fix" (PVar "loc") (PVar "repl"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "cjRangeOfLocIn") (EMethodRef "index")) (EApp (EVar "Some") (EVar "loc")))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EVar "repl"))))))
(DFunDef false "cjFixJsonIn" ((PVar "index") (PCon "FixEdits" (PVar "applicability") (PVar "edits"))) (EApp (EApp (EApp (EVar "fixEditsJson") (ELam ((PVar "loc")) (EApp (EApp (EVar "cjRangeOfLocIn") (EMethodRef "index")) (EApp (EVar "Some") (EVar "loc"))))) (EVar "applicability")) (EVar "edits")))
(DTypeSig true "fixEditsJson" (TyFun (TyFun (TyCon "Loc") (TyCon "Json")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "Json")))))
(DFunDef false "fixEditsJson" ((PVar "rangeOf") (PVar "applicability") (PVar "edits")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "applicability")) (EApp (EVar "JString") (EVar "applicability"))) (ETuple (ELit (LString "edits")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "loc") (PVar "repl"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "rangeOf") (EVar "loc"))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EVar "repl"))))))) (EVar "edits"))))))))
(DTypeSig true "cjDiagnostic" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "Json")))))
(DFunDef false "cjDiagnostic" (PWild (PVar "src") (PVar "diag")) (EApp (EApp (EVar "cjDiagnosticIn") (EApp (EApp (EVar "indexFor") (EVar "src")) (EListLit (EVar "diag")))) (EVar "diag")))
(DTypeSig false "indexFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "Option") (TyCon "SourceIndex")))))
(DFunDef false "indexFor" ((PVar "src") (PVar "diags")) (EIf (EApp (EApp (EDictApp "any") (EVar "needsSourceIndex")) (EVar "diags")) (EApp (EVar "sourceIndexOf") (EVar "src")) (EVar "None")))
(DTypeSig false "needsSourceIndex" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "needsSourceIndex" ((PCon "Diag" PWild PWild PWild (PVar "loc") PWild (PVar "fix") PWild)) (EBinOp "||" (EApp (EVar "isSome") (EVar "loc")) (EApp (EVar "isSome") (EVar "fix"))))
(DTypeSig false "cjDiagnosticsIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "cjDiagnosticsIn" ((PVar "index") (PVar "diag")) (EApp (EApp (EMethodRef "map") (EApp (EVar "cjDiagnosticIn") (EMethodRef "index"))) (EApp (EVar "eachPlace") (EVar "diag"))))
(DTypeSig false "cjDiagnosticIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Diag") (TyCon "Json"))))
(DFunDef false "cjDiagnosticIn" ((PVar "index") (PVar "diag")) (EMatch (EApp (EVar "shownDiag") (EVar "diag")) (arm (PAs "d" (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") PWild)) () (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JString") (EApp (EVar "diagIdText") (EVar "code"))))) (EApp (EApp (EVar "optField") (ELit (LString "fix"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "cjFixJsonIn") (EMethodRef "index"))) (EVar "fix")))) (EApp (EApp (EVar "optField") (ELit (LString "help"))) (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "help")))) (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EApp (EVar "diagKind") (EVar "sev")) (EVar "code")))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "msg"))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "cjRangeOfLocIn") (EMethodRef "index")) (EVar "loc"))))) (EApp (EApp (EVar "optField") (ELit (LString "repeatOf"))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EApp (EVar "cjRangeOfLocIn") (EMethodRef "index")) (EVar "Some"))) (EApp (EVar "repeatOf") (EVar "d"))))) (EListLit (ETuple (ELit (LString "severity")) (EApp (EVar "JInt") (EApp (EVar "cjSevCode") (EVar "sev")))) (ETuple (ELit (LString "source")) (EApp (EVar "JString") (ELit (LString "medaka"))))))))))
(DTypeSig true "cjFileEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Json")))))
(DFunDef false "cjFileEntry" ((PVar "path") (PVar "src") (PVar "diags")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "indexFor") (EVar "src")) (EVar "diags"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "cjDiagnosticsIn") (EMethodRef "index"))) (EVar "diags"))))))))))
(DTypeSig false "cjTriple" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyCon "Json")))
(DFunDef false "cjTriple" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "path")) (EVar "src")) (EVar "diags")))
(DTypeSig true "cjAllToJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "String")))
(DFunDef false "cjAllToJson" ((PVar "triples")) (EApp (EApp (EVar "cjAllToJsonWith") (EListLit)) (EVar "triples")))
(DTypeSig true "cjAllToJsonWith" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "String"))))
(DFunDef false "cjAllToJsonWith" ((PVar "extra") (PVar "triples")) (EApp (EVar "render") (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "cjTriple")) (EVar "triples")))))) (EVar "extra")))))
(DTypeSig true "pendingStaleNotice" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "pendingStaleNotice" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "pendingPreludeNotices" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "pendingPreludeNotices" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "pendingEnvelopeExtras" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "pendingEnvelopeExtras" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "runEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "runEnvelopeFields" (PWild) (EApp (EVar "envelopeFieldsFor") (EApp (EVar "takePerfSink") (ELit LUnit))))
(DTypeSig true "peekRunEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "peekRunEnvelopeFields" (PWild) (EApp (EVar "envelopeFieldsFor") (EApp (EVar "peekPerfSink") (ELit LUnit))))
(DTypeSig false "envelopeFieldsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "envelopeFieldsFor" ((PVar "lines")) (EBlock (DoLet false false (PVar "perfF") (EMatch (EVar "lines") (arm (PList) () (EListLit)) (arm (PVar "ls") () (EListLit (ETuple (ELit (LString "perf")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EApp (EVar "JString") (EVar "l")))) (EVar "ls"))))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EVar "staleNoticeFields") (ELit LUnit)) (EVar "perfF")) (EUnOp "!" (EVar "pendingEnvelopeExtras"))))))
(DTypeSig true "abortEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "abortEnvelopeFields" (PWild) (EBinOp "++" (EApp (EVar "staleNoticeFields") (ELit LUnit)) (EUnOp "!" (EVar "pendingEnvelopeExtras"))))
(DTypeSig false "staleNoticeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "staleNoticeFields" (PWild) (EBlock (DoLet false false (PVar "staleF") (EMatch (EUnOp "!" (EVar "pendingStaleNotice")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "msg")) () (EListLit (ETuple (ELit (LString "staleBinary")) (EApp (EVar "JString") (EVar "msg"))))))) (DoExpr (EBinOp "++" (EVar "staleF") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "field") (PVar "msg"))) (ETuple (EVar "field") (EApp (EVar "JString") (EVar "msg"))))) (EUnOp "!" (EVar "pendingPreludeNotices")))))))
(DTypeSig true "flushRunEnvelope" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("Stderr") (Some "e") (TyCon "Unit"))))
(DFunDef false "flushRunEnvelope" ((PVar "triples")) (EMatch (ETuple (EVar "triples") (EApp (EVar "runEnvelopeFields") (ELit LUnit))) (arm (PTuple (PList) (PList)) () (ELit LUnit)) (arm (PTuple (PVar "ts") (PVar "extra")) () (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "cjAllToJsonWith") (EVar "extra")) (EVar "ts"))))))
(DTypeSig true "readDiagSrc" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PList))) (ETuple (EVar "path") (ELit (LString "")) (EListLit)))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PVar "diags"))) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (ETuple (EVar "path") (EVar "src") (EVar "diags"))) (arm (PCon "None") () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (ETuple (EVar "path") (EVar "src") (EVar "diags"))) (arm (PCon "Err" PWild) () (ETuple (EVar "path") (ELit (LString "")) (EVar "diags")))))))
(DTypeSig true "projectWarnings" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Int"))))))
(DFunDef false "projectWarnings" ((PVar "foreignOf") (PVar "triples")) (EBlock (DoLet false false (PVar "warns") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (ETuple (EVar "path") (EVar "src") (EApp (EApp (EMethodRef "filter") (EVar "diagIsWarn")) (EVar "diags"))))) (EVar "triples"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EApp (EApp (EDictApp "flatMap") (EVar "ownerOnlyWarns")) (EVar "warns"))) (ETuple (EVar "warns") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "foreign") (EApp (EVar "foreignOf") (ELit LUnit))) (DoLet false false (PTuple (PVar "theirs") PWild) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "path") PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "foreign")))) (EVar "warns"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EApp (EVar "shownWarns") (EVar "foreign"))) (EVar "warns")) (EApp (EMethodRef "length") (EApp (EApp (EDictApp "flatMap") (EVar "ownerOnlyWarns")) (EVar "theirs"))))))))))
(DTypeSig false "shownWarns" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "shownWarns" ((PVar "foreign") (PAs "triple" (PTuple (PVar "path") (PVar "src") (PVar "warns")))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "foreign")) (ETuple (EVar "path") (EVar "src") (EApp (EApp (EMethodRef "filter") (EVar "isCompositionWarn")) (EVar "warns"))) (EIf (EVar "otherwise") (EVar "triple") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ownerOnlyWarns" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "ownerOnlyWarns" ((PTuple PWild PWild (PVar "warns"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isCompositionWarn") (EVar "d"))))) (EVar "warns")))
(DTypeSig true "joinedOrNone" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "joinedOrNone" ((PList)) (EVar "None"))
(DFunDef false "joinedOrNone" ((PVar "ls")) (EApp (EVar "Some") (EApp (EVar "joinNl") (EVar "ls"))))
(DTypeSig true "renderTripleErrors" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderTripleErrors" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EBlock (DoLet false false (PVar "errs") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path"))) (EVar "errs")))))))
(DTypeSig true "renderTripleWarnings" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderTripleWarnings" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EBlock (DoLet false false (PVar "ws") (EApp (EApp (EMethodRef "filter") (EVar "diagIsWarn")) (EVar "diags"))) (DoExpr (EMatch (EVar "ws") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path"))) (EVar "ws")))))))
(DTypeSig true "residualOrGeneric" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "residualOrGeneric" ((PVar "pathMap") (PVar "target") (PVar "residual")) (EMatch (EApp (EApp (EVar "renderTcDiags") (EVar "pathMap")) (EVar "residual")) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "error: type error in ")) (EVar "target")) (ELit (LString " detected during elaboration; no located diagnostic is available for it")))) (arm (PVar "rendered") () (EApp (EVar "joinNl") (EVar "rendered")))))
(DTypeSig true "diagIsWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "diagIsWarn" ((PVar "d")) (EApp (EVar "not") (EApp (EVar "diagIsError") (EVar "d"))))
(DTypeSig true "compositionWarnCodes" (TyApp (TyCon "List") (TyCon "DiagCode")))
(DFunDef false "compositionWarnCodes" () (EListLit (EVar "WIncomparableImpls") (EVar "WPreludeMethodShadow")))
(DTypeSig false "isCompositionWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isCompositionWarn" ((PCon "Diag" (PCon "SevWarning") (PCon "Coded" (PVar "c")) PWild PWild PWild PWild PWild)) (EApp (EApp (EDictApp "elem") (EVar "c")) (EVar "compositionWarnCodes")))
(DFunDef false "isCompositionWarn" (PWild) (EVar "False"))
(DTypeSig true "emitDiagExitCode" (TyCon "Int"))
(DFunDef false "emitDiagExitCode" () (ELit (LInt 3)))
(DTypeSig true "emitWarnedEnv" (TyCon "String"))
(DFunDef false "emitWarnedEnv" () (ELit (LString "MEDAKA_EMIT_WARNED")))
(DTypeSig true "renderSymbolDefects" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "renderSymbolDefects" ((PVar "file") (PVar "ds")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBlock (DoLet false false (PTuple (PVar "at") (PVar "diag")) (EApp (EApp (EVar "symbolDefectDiag") (EVar "file")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "noSrcLines")) (EVar "at")) (EVar "diag")))))) (EVar "ds")))
(DTypeSig false "symbolDefectDiag" (TyFun (TyCon "String") (TyFun (TyCon "SymbolDefect") (TyTuple (TyCon "String") (TyCon "Diag")))))
(DFunDef false "symbolDefectDiag" ((PVar "file") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "physicalDiag") (EVar "file")) (EApp (EVar "defectOrigin") (EVar "d"))) (EApp (EVar "defectCode") (EVar "d"))) (EApp (EVar "defectMessage") (EVar "d"))))
(DTypeSig false "physicalDiag" (TyFun (TyCon "String") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Diag")))))))
(DFunDef false "physicalDiag" ((PVar "file") (PVar "origin") (PVar "code") (PVar "message")) (EBlock (DoLet false false (PTuple (PVar "f") (PVar "line") (PVar "col")) (EApp (EVar "originPosition") (EVar "origin"))) (DoLet false false (PVar "at") (EIf (EBinOp "==" (EVar "f") (ELit (LString ""))) (EVar "file") (EVar "f"))) (DoLet false false (PVar "loc") (EIf (EBinOp "&&" (EBinOp ">" (EVar "line") (ELit (LInt 0))) (EBinOp "/=" (EVar "at") (ELit (LString "")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "at")) (EVar "line")) (EVar "col")) (EVar "line")) (EVar "col"))) (EVar "None"))) (DoExpr (ETuple (EVar "at") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "] "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EVar "loc"))))))
(DTypeSig true "symbolDefectDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "symbolDefectDiags" ((PVar "file") (PVar "ds")) (EApp (EApp (EMethodRef "map") (EApp (EVar "symbolDefectDiag") (EVar "file"))) (EVar "ds")))
(DTypeSig true "llvmSymbolDefectDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LlvmSymbols.SymbolDefect")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "llvmSymbolDefectDiags" ((PVar "file") (PVar "ds")) (EApp (EApp (EMethodRef "map") (EApp (EVar "llvmSymbolDefectDiag") (EVar "file"))) (EVar "ds")))
(DTypeSig false "llvmSymbolDefectDiag" (TyFun (TyCon "String") (TyFun (TyCon "LlvmSymbols.SymbolDefect") (TyTuple (TyCon "String") (TyCon "Diag")))))
(DFunDef false "llvmSymbolDefectDiag" ((PVar "file") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "physicalDiag") (EVar "file")) (EApp (EVar "LlvmSymbols.defectOrigin") (EVar "d"))) (EApp (EVar "LlvmSymbols.defectCode") (EVar "d"))) (EApp (EVar "LlvmSymbols.defectMessage") (EVar "d"))))
(DTypeSig true "emitGateDiags" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitGateDiags" ((PVar "foreignOf") (PVar "modsWithPath") (PVar "buckets")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EMethodRef "map") (EVar "readDiagSrc")) (EVar "buckets"))) (DoLet false false (PTuple (PVar "warns") PWild) (EApp (EApp (EVar "projectWarnings") (EVar "foreignOf")) (EVar "triples"))) (DoExpr (ETuple (EApp (EApp (EDictApp "flatMap") (EVar "renderTripleErrors")) (EVar "triples")) (EApp (EApp (EDictApp "flatMap") (EVar "renderTripleWarnings")) (EBinOp "++" (EVar "warns") (EApp (EVar "mainShapeTriple") (EVar "modsWithPath"))))))))
(DTypeSig false "mainShapeTriple" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "mainShapeTriple" ((PVar "mods")) (EMatch (EApp (EVar "lastModTriple") (EVar "mods")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple PWild (PVar "path") (PVar "decls"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls")) (arm (PList) () (EListLit)) (arm (PVar "ws") () (EListLit (EApp (EVar "readDiagSrc") (ETuple (EVar "path") (EVar "ws")))))))))
(DTypeSig false "lastModTriple" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "lastModTriple" ((PList)) (EVar "None"))
(DFunDef false "lastModTriple" ((PList (PVar "m"))) (EApp (EVar "Some") (EVar "m")))
(DFunDef false "lastModTriple" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastModTriple") (EVar "rest")))
(DTypeSig true "relDiagPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relDiagPath" ((PVar "root") (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path")) (EVar "path")))))
(DTypeSig true "relDiagTriple" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "relDiagTriple" ((PVar "root") (PTuple (PVar "path") (PVar "src") (PVar "diags"))) (ETuple (EApp (EApp (EVar "relDiagPath") (EVar "root")) (EVar "path")) (EVar "src") (EVar "diags")))
(DTypeSig true "cjFoldIntoFile" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "cjFoldIntoFile" (PWild (PList) (PVar "triples0")) (EVar "triples0"))
(DFunDef false "cjFoldIntoFile" ((PVar "path") (PVar "extra") (PVar "triples0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "p") (PVar "s") (PVar "ds")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "p") (EVar "path")) (EBinOp "::" (ETuple (EVar "p") (EVar "s") (EBinOp "++" (EVar "ds") (EVar "extra"))) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "p") (EVar "s") (EVar "ds")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "triples0"))))
(DTypeSig true "findMainFunDef" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "findMainFunDef" ((PList)) (EVar "None"))
(DFunDef false "findMainFunDef" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "findMainFunDef") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "findMainFunDef" ((PCons (PCon "DFunDef" PWild (PLit (LString "main")) (PVar "ps") (PVar "body") (PVar "site") PWild) PWild)) (EApp (EVar "Some") (ETuple (EVar "ps") (EVar "body") (EVar "site"))))
(DFunDef false "findMainFunDef" ((PCons PWild (PVar "rest"))) (EApp (EVar "findMainFunDef") (EVar "rest")))
(DTypeSig true "mainBodyLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "mainBodyLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "mainBodyLoc" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "mainBodyLoc") (EVar "f")))
(DFunDef false "mainBodyLoc" ((PCon "EBinOp" PWild (PVar "a") PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EFieldAccess" (PVar "a") PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EIndex" (PVar "a") PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "ESlice" (PVar "a") PWild PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" (PWild) (EVar "None"))
(DTypeSig false "mainLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "mainLoc" ((PVar "body") (PVar "site")) (EApp (EApp (EVar "optionOr") (EVar "site")) (EApp (EVar "mainBodyLoc") (EVar "body"))))
(DTypeSig true "mainArityMsg" (TyCon "String"))
(DFunDef false "mainArityMsg" () (ELit (LString "`main` must be a value, not a function; write `main = ...`, not `main () = ...`")))
(DTypeSig true "mainMissingMsg" (TyCon "String"))
(DFunDef false "mainMissingMsg" () (ELit (LString "no `main` in this file; add `main = ...`")))
(DTypeSig true "mainArityWarning" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Diag"))))
(DFunDef false "mainArityWarning" ((PVar "decls")) (EMatch (EApp (EVar "findMainFunDef") (EVar "decls")) (arm (PCon "Some" (PTuple (PCons PWild PWild) (PVar "body") (PVar "site"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WMainShape")) (EVar "mainArityMsg")) (EApp (EVar "Some") (EApp (EApp (EVar "mainLoc") (EVar "body")) (EVar "site")))))) (arm PWild () (EVar "None"))))
(DTypeSig true "mainShapeWarnings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "mainShapeWarnings" (PWild PWild PWild (PVar "entryDecls")) (EMatch (EApp (EVar "mainArityWarning") (EVar "entryDecls")) (arm (PCon "Some" (PVar "d")) () (EListLit (EVar "d"))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "mainEntryError" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Diag"))))
(DFunDef false "mainEntryError" ((PVar "decls")) (EMatch (EApp (EVar "findMainFunDef") (EVar "decls")) (arm (PCon "Some" (PTuple (PCons PWild PWild) (PVar "body") (PVar "site"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainShape")) (EVar "mainArityMsg")) (EApp (EVar "Some") (EApp (EApp (EVar "mainLoc") (EVar "body")) (EVar "site")))))) (arm (PCon "Some" (PTuple (PList) PWild PWild)) () (EVar "None")) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "missingMainDiag") (EVar "decls"))))))
(DTypeSig true "missingMainDiag" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Diag")))
(DFunDef false "missingMainDiag" ((PVar "decls")) (EMatch (EApp (EVar "importedMainMember") (EVar "decls")) (arm (PCon "Some" (PTuple (PVar "modName") (PVar "m"))) () (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainMissing")) (EApp (EApp (EVar "mainImportedMsg") (EVar "modName")) (EVar "m"))) (EApp (EVar "Some") (EApp (EVar "useMemberLoc") (EVar "m"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainMissing")) (EVar "mainMissingMsg")) (EVar "None")))))
(DTypeSig false "mainImportedMsg" (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyCon "String"))))
(DFunDef false "mainImportedMsg" ((PVar "modName") (PCon "UseMember" (PVar "origin") PWild PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "written") (EMatch (EVar "alias") (arm (PCon "Some" (PVar "a")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "origin")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`main` must be defined in the entry file, not imported by `import ")) (EApp (EVar "$core.display") (EVar "modName"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "}`; add `main = ...` to this file"))))))
(DTypeSig false "importedMainMember" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "UseMember")))))
(DFunDef false "importedMainMember" ((PList)) (EVar "None"))
(DFunDef false "importedMainMember" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "importedMainMember") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "importedMainMember" ((PCons (PCon "DUse" PWild (PCon "UseGroup" (PVar "ns") (PVar "members")) PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (ELit (LString "main"))))) (EVar "members")) (arm (PCons (PVar "m") PWild) () (EApp (EVar "Some") (ETuple (EApp (EVar "joinDot") (EVar "ns")) (EVar "m")))) (arm (PList) () (EApp (EVar "importedMainMember") (EVar "rest")))))
(DFunDef false "importedMainMember" ((PCons PWild (PVar "rest"))) (EApp (EVar "importedMainMember") (EVar "rest")))
(DTypeSig false "useMemberLoc" (TyFun (TyCon "UseMember") (TyCon "Loc")))
(DFunDef false "useMemberLoc" ((PCon "UseMember" PWild PWild (PVar "l") PWild)) (EVar "l"))
(DTypeSig true "ppMainEntryError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppMainEntryError" (PWild (PVar "file") (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "None") PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))))
(DFunDef false "ppMainEntryError" ((PVar "src") (PVar "file") (PVar "d")) (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "file")) (EVar "d")))
(DTypeSig true "diagIsError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "diagIsError" ((PCon "Diag" (PCon "SevError") PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "diagIsError" (PWild) (EVar "False"))
(DTypeSig false "cjHasErrD" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyCon "Bool")))
(DFunDef false "cjHasErrD" ((PTuple PWild (PVar "diags"))) (EApp (EApp (EVar "anyList") (EVar "diagIsError")) (EVar "diags")))
(DTypeSig true "readFileSafe" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "readFileSafe" ((PVar "path")) (EMatch (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "loadedSourceOf") (EVar "path")) (EVar "None")) (arm (PCon "Some" (PVar "src")) () (EVar "src")) (arm (PCon "None") () (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "path"))))))
(DTypeAlias true "TextJudge" () (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))
(DTypeSig false "cjParseErrJson" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "cjParseErrJson" ((PVar "judge") (PVar "target") (PVar "src") (PVar "e")) (EApp (EVar "cjAllToJson") (EListLit (ETuple (EVar "target") (EVar "src") (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EApp (EVar "judge") (EVar "target"))) (EVar "target")) (EVar "src")) (EVar "e"))))))
(DData Public "CheckJson" () ((variant "CjRendered" (ConPos (TyCon "String"))) (variant "CjParts" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) ())
(DTypeSig true "ppCheckJson" (TyFun (TyCon "CheckJson") (TyCon "String")))
(DFunDef false "ppCheckJson" ((PCon "CjRendered" (PVar "json"))) (EVar "json"))
(DFunDef false "ppCheckJson" ((PCon "CjParts" PWild (PVar "triples"))) (EApp (EVar "cjAllToJson") (EVar "triples")))
(DTypeSig true "cjSingleParts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyTuple (TyCon "CheckJson") (TyCon "Bool")))))))
(DFunDef false "cjSingleParts" ((PVar "target") (PVar "src") (PVar "decls") (PVar "diags")) (EBlock (DoLet false false (PVar "hasErr") (EApp (EApp (EVar "anyList") (EVar "diagIsError")) (EVar "diags"))) (DoLet false false (PVar "mainWarns") (EIf (EVar "hasErr") (EListLit) (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls")))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "target")) (EListLit (ETuple (EVar "target") (EVar "src") (EBinOp "++" (EVar "diags") (EVar "mainWarns"))))) (EVar "hasErr")))))
(DTypeSig true "checkJsonFile" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool"))))))))))
(DFunDef false "checkJsonFile" ((PVar "files") (PVar "allowInternal") (PVar "rsrc") (PVar "csrc") (PVar "target") (PVar "stdlibDir")) (EBlock (DoLet false false (PTuple (PVar "cj") (PVar "hasErr") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "files")) (EVar "allowInternal")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "stdlibDir"))) (DoExpr (ETuple (EApp (EVar "ppCheckJson") (EVar "cj")) (EVar "hasErr")))))
(DData Public "CheckFiles" () ((variant "CheckFiles" (ConNamed (field "cfParse" (TyCon "ModuleParser")) (field "cfRead" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "cfSeed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "ServedLibraries"))))) (field "cfHeads" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))) (field "cfTrace" (TyApp (TyCon "Option") (TyCon "TraceSink")))))) ())
(DTypeSig true "sourceCheckFiles" (TyCon "CheckFiles"))
(DFunDef false "sourceCheckFiles" () (ERecordCreate "CheckFiles" ((fa "cfParse" (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (ELam (PWild PWild) (EVar "noServedLibraries"))) (fa "cfHeads" (ELam (PWild PWild PWild) (EVar "None"))) (fa "cfTrace" (EVar "None")))))
(DTypeSig true "checkJsonFileParts" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "CheckDrive")))))))))))
(DFunDef false "checkJsonFileParts" ((PVar "files") (PVar "allowInternal") (PVar "rsrc") (PVar "csrc") (PVar "target") (PVar "stdlibDir")) (EBlock (DoLet false false (PVar "src") (EMatch (EApp (EFieldAccess (EVar "files") "cfRead") (EVar "target")) (arm (PCon "Some" (PVar "held")) () (EVar "held")) (arm (PCon "None") () (EApp (EVar "readFileSafe") (EVar "target"))))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EFieldAccess (EVar "files") "cfParse")) (EFieldAccess (EVar "files") "cfRead")) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "le")) () (EBlock (DoLet false false (PVar "judge") (EApp (EApp (EApp (EApp (EVar "judgeFile") (EVar "files")) (EVar "allowInternal")) (ETuple (EVar "rsrc") (EVar "csrc"))) (EVar "stdlibDir"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cjLoadFailure") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "stdlibDir")) (EVar "le")) (EVar "True") (EVar "None"))))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") (PVar "notes"))) () (EBlock (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedFront") (EVar "files")) (EVar "allowInternal")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "stdlibDir")) (EVar "modsWithPath")) (ELam ((PVar "served") (PVar "headed")) (EApp (EApp (EApp (EVar "DriveUnblockedServed") (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (EVar "NoSteps")) (ERecordCreate "ServedFront" ((fa "sfServed" (EVar "served")) (fa "sfHeaded" (EVar "headed")) (fa "sfFull" (ELam (PWild) (EApp (EApp (EVar "frontProgramOf") (EVar "modsWithPath")) (EListLit)))))))))) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EMatch (EVar "modsWithPath") (arm (PList (PTuple PWild PWild (PVar "decls"))) () (EApp (EApp (EApp (EApp (EVar "cjSingleParts") (EVar "target")) (EVar "src")) (EVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "cjGraphParts") (EVar "target")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "modsWithPath"))) (EFieldAccess (EVar "front") "foDiags"))))) (DoExpr (ETuple (EApp (EApp (EVar "cjWithOverrideNotes") (EVar "notes")) (EVar "cj")) (EVar "hasErr") (EFieldAccess (EVar "front") "foDriven")))))))))
(DTypeSig true "judgeFile" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyCon "TextJudge"))))))
(DFunDef false "judgeFile" ((PVar "files") (PVar "allowInternal") (PTuple (PVar "runtimeSrc") (PVar "coreSrc")) (PVar "stdlibDir") (PVar "target") (PVar "text")) (EBlock (DoLet false true (PVar "read") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "target")) (EApp (EVar "Some") (EVar "text")) (EApp (EFieldAccess (EVar "files") "cfRead") (EVar "path"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EFieldAccess (EVar "files") "cfParse")) (EVar "read")) (EVar "target")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (arm (PCon "Err" (PVar "le")) () (EApp (EApp (EApp (EApp (EVar "loadJudgement") (EVar "stdlibDir")) (EVar "text")) (EVar "target")) (EVar "le"))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") PWild)) () (EBlock (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedFront") (EVar "files")) (EVar "allowInternal")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "stdlibDir")) (EVar "modsWithPath")) (ELam ((PVar "served") PWild) (EApp (EApp (EVar "CheckServedLibraries") (EVar "served")) (EVar "noStoredModules"))))) (DoExpr (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "entry")) (EApp (EApp (EVar "entryBucket") (EVar "entry")) (EFieldAccess (EVar "front") "foDiags")))) (EApp (EVar "last") (EVar "modsWithPath"))))))))))
(DTypeSig true "loadJudgement" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "loadJudgement" (PWild PWild PWild (PCon "LoadParseFailed" PWild PWild PWild)) (EListLit))
(DFunDef false "loadJudgement" ((PVar "stdlibDir") (PVar "text") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") PWild (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "text")) (EVar "target")) (EVar "le"))) (DoExpr (EIf (EBinOp "==" (EVar "file") (EVar "target")) (EListLit (EVar "d")) (EListLit)))))
(DTypeSig true "entryBucket" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "entryBucket" ((PTuple PWild (PVar "path") PWild) (PVar "buckets")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupAssoc") (EVar "path")) (EVar "buckets"))))
(DTypeSig false "checkedFront" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyFun (TyCon "ServedLibraries") (TyFun (TyCon "Bool") (TyCon "FrontPolicy"))) (TyEffect ("IO") None (TyApp (TyCon "FrontOutput") (TyCon "CheckDrive"))))))))))))
(DFunDef false "checkedFront" ((PVar "files") (PVar "allowInternal") (PVar "rsrc") (PVar "csrc") (PVar "target") (PVar "stdlibDir") (PVar "modsWithPath") (PVar "policyOf")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "mods") (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "modsWithPath"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PVar "served") (EApp (EApp (EFieldAccess (EVar "files") "cfSeed") (EVar "ownedStdlib")) (EVar "modsWithPath"))) (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "modsWithPath"))) (fa "diTrace" (EFieldAccess (EVar "files") "cfTrace"))))) (DoLet false false (PVar "headed") (EApp (EApp (EApp (EFieldAccess (EVar "files") "cfHeads") (EVar "inputs")) (EVar "served")) (EVar "modsWithPath"))) (DoLet false false (PVar "loaded") (EApp (EApp (EVar "optionOr") (EVar "modsWithPath")) (EVar "headed"))) (DoLet false false (PVar "unmemoed") (EIf (EApp (EVar "isSome") (EVar "headed")) (EFieldAccess (EVar "served") "slIds") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EVar "checkDriveReport") (EVar "chainKey"))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EVar "inputs")) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EApp (EApp (EVar "policyOf") (EVar "served")) (EApp (EVar "isSome") (EVar "headed")))) (fa "fiProgram" (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EVar "unmemoed")))))))))
(DTypeSig true "frontProgramOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "FrontProgram"))))
(DFunDef false "frontProgramOf" ((PList (PVar "m")) PWild) (EApp (EVar "FrontFile") (EVar "m")))
(DFunDef false "frontProgramOf" ((PVar "mods") (PVar "unmemoed")) (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EApp (EVar "desugarGraphSkipping") (EVar "unmemoed")) (EVar "mods"))))
(DTypeSig true "checkJsonText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool"))))))))
(DFunDef false "checkJsonText" ((PVar "stdlibDir") (PVar "rsrc") (PVar "csrc") (PVar "src")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EApp (EVar "Some") (EVar "src")) (EVar "None")))) (EVar "textEntry")) (EListLit (EVar "stdlibDir"))) (EVar "rsrc")) (EVar "csrc"))) (DoLet false false (PTuple (PVar "loaded") (PVar "analysis")) (EApp (EApp (EVar "keyedLoad") (EApp (EVar "stdlibExportsReader") (EListLit (EVar "stdlibDir")))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EVar "stdlibDir")))) (DoExpr (EMatch (EFieldAccess (EVar "loaded") "jlResult") (arm (PCon "Err" (PVar "le")) () (EBlock (DoLet false true (PVar "judge") (ELam ((PVar "path")) (ELam ((PVar "text")) (EApp (EApp (EVar "judgeQuery") (EApp (EVar "stdlibExportsReader") (EListLit (EVar "stdlibDir")))) (EApp (EApp (EVar "checkQuery") (ERecordUpdate (EVar "load") ((fa "plRead" (ELam ((PVar "asked")) (EIf (EBinOp "==" (EVar "asked") (EVar "path")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))) (fa "plCache" (EApp (EVar "Ref") (EListLit)))))) (EVar "stdlibDir")))))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cjLoadFailure") (EVar "judge")) (EVar "textEntry")) (EVar "src")) (EVar "stdlibDir")) (EVar "le")) (EVar "True"))))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") PWild)) () (EMatch (EVar "modsWithPath") (arm (PList (PTuple PWild PWild (PVar "decls"))) () (EApp (EApp (EApp (EApp (EVar "cjSingleParts") (EVar "textEntry")) (EVar "src")) (EVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "analysis") "paDiags")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "cjGraphParts") (EVar "textEntry")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "modsWithPath"))) (EFieldAccess (EVar "analysis") "paDiags")))))))))
(DTypeSig true "preludeDriveInputs" (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyCon "DriveInputs"))))))))
(DFunDef false "preludeDriveInputs" ((PVar "profile") (PVar "rsrc") (PVar "csrc") (PVar "flatEntry") (PVar "owned") (PVar "sibling")) (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EVar "profile")) (EVar "flatEntry")) (EVar "owned")) ((fa "diPreludeKey" (EApp (EVar "Some") (EApp (EApp (EVar "preludeGeneration") (EVar "rsrc")) (EVar "csrc")))) (fa "diSibling" (EVar "sibling")))))
(DTypeSig true "tcDiagText" (TyFun (TyCon "TcDiag") (TyCon "String")))
(DFunDef false "tcDiagText" ((PVar "d")) (EBlock (DoLet false false (PCon "Diag" PWild PWild PWild PWild (PVar "help") PWild PWild) (EApp (EVar "diagOfTypeError") (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EApp (EVar "diagOfTypeError") (EVar "d"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))
(DTypeSig true "reportErrorMessages" (TyFun (TyCon "TcReport") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reportErrorMessages" ((PVar "report")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PTuple PWild (PVar "errors") PWild))) (EApp (EApp (EMethodRef "map") (EVar "tcDiagText")) (EVar "errors")))) (EFieldAccess (EVar "report") "trDiagnostics")))
(DTypeSig true "siblingPairsAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair")))))))
(DFunDef false "siblingPairsAt" ((PVar "path") (PVar "roots") (PVar "mods")) (EMatch (EApp (EVar "last") (EVar "mods")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "entry") PWild PWild)) () (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "own") PWild)) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "mods")) (EVar "mid")) (EIf (EBinOp "==" (EVar "mid") (EVar "entry")) (EVar "path") (EVar "own"))))) (EVar "mods")))))
(DTypeSig true "siblingTargetEnv" (TyCon "String"))
(DFunDef false "siblingTargetEnv" () (ELit (LString "MEDAKA_SIBLING_TARGET")))
(DTypeSig true "siblingPairsStanding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair")))))))
(DFunDef false "siblingPairsStanding" ((PVar "standIns") (PVar "roots") (PVar "mods")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "own") PWild)) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "mods")) (EVar "mid")) (EApp (EApp (EVar "standsForOr") (EVar "own")) (EVar "standIns"))))) (EVar "mods")))
(DTypeSig false "standsForOr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "standsForOr" ((PVar "own") (PVar "standIns")) (EApp (EApp (EVar "optionOr") (EVar "own")) (EApp (EApp (EVar "omLookup") (EApp (EVar "canonicalOrSelf") (EVar "own"))) (EVar "standIns"))))
(DTypeSig true "siblingStandInsEnv" (TyCon "String"))
(DFunDef false "siblingStandInsEnv" () (ELit (LString "MEDAKA_SIBLING_STANDINS")))
(DTypeSig true "standInText" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "standInText" ((PVar "rows")) (ELetGroup ((lgb "unlined" (clause ((PVar "path")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\t"))) (EVar "path"))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "path"))))))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "copy") (PVar "real"))) (EBinOp "||" (EApp (EVar "unlined") (EVar "copy")) (EApp (EVar "unlined") (EVar "real"))))) (EVar "rows")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "copy") (PVar "real"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "copy"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (EVar "rows"))) (ELit (LString "\n")))))))
(DTypeSig true "standInRows" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "standInRows" ((PVar "text")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc"))) (clause ((PCons (PVar "line") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "copy") (PVar "real")) () (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "copy")) (EVar "real")) (EVar "acc")))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "stand-in rows: not a `<copy>\\t<real>` line: ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))))))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "text")))) (EVar "omEmpty"))))
(DTypeSig true "cjLoadFailure" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "CheckJson"))))))))
(DFunDef false "cjLoadFailure" ((PVar "judge") (PVar "target") (PVar "src") (PVar "stdlibDir") (PVar "le")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "CjRendered") (EApp (EApp (EApp (EApp (EVar "cjParseErrJson") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonLoadErr") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "stdlibDir")) (EVar "le"))))))
(DTypeSig true "judgeQuery" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "judgeQuery" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PVar "analysis") (EApp (EApp (EVar "analyzeProjectResolved") (EVar "exportsFor")) (EVar "query"))) (DoExpr (EMatch (EFieldAccess (EVar "analysis") "paDiags") (arm (PList) () (EListLit)) (arm (PVar "buckets") () (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EFieldAccess (EVar "query") "pqLoad") "plEntry")) (EVar "buckets"))))))))
(DTypeSig true "cjGraphParts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool"))))))))
(DFunDef false "cjGraphParts" ((PVar "target") (PVar "stdlibDir") (PVar "mods") (PVar "results")) (EBlock (DoLet false false (PVar "hasErr") (EApp (EApp (EVar "anyList") (EVar "cjHasErrD")) (EVar "results"))) (DoLet false false (PVar "mainWarns") (EMatch (ETuple (EVar "hasErr") (EApp (EVar "lastDecls") (EVar "mods"))) (arm (PTuple (PCon "False") (PCon "Some" (PVar "edecls"))) () (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "edecls"))) (arm PWild () (EListLit)))) (DoLet false false (PVar "triples") (EApp (EApp (EMethodRef "map") (EVar "readDiagSrc")) (EVar "results"))) (DoLet false false (PVar "root") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (DoLet false false (PVar "relTriples") (EApp (EApp (EMethodRef "map") (EApp (EVar "relDiagTriple") (EVar "root"))) (EVar "triples"))) (DoLet false false (PVar "entryKey") (EApp (EApp (EVar "relDiagPath") (EVar "root")) (EVar "target"))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "entryKey")) (EApp (EApp (EApp (EVar "cjFoldIntoFile") (EVar "entryKey")) (EVar "mainWarns")) (EVar "relTriples"))) (EVar "hasErr")))))
(DTypeSig false "lastDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "lastDecls" ((PList)) (EVar "None"))
(DFunDef false "lastDecls" ((PList (PTuple PWild (PVar "ds")))) (EApp (EVar "Some") (EVar "ds")))
(DFunDef false "lastDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastDecls") (EVar "rest")))
(DTypeSig true "checkJsonLoadErr" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool")))))))))
(DFunDef false "checkJsonLoadErr" ((PVar "judge") (PVar "target") PWild PWild (PCon "LoadParseFailed" (PVar "mpath") (PVar "msrc") (PVar "pe"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "judgeInProject") (EVar "judge")) (EVar "target"))) (DoExpr (ETuple (EApp (EVar "CjRendered") (EApp (EApp (EApp (EApp (EVar "cjParseErrJson") (EVar "own")) (EVar "mpath")) (EVar "msrc")) (EVar "pe"))) (EVar "True")))))
(DFunDef false "checkJsonLoadErr" (PWild (PVar "target") (PVar "src") (PVar "stdlibDir") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") (PVar "fsrc") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "src")) (EVar "target")) (EVar "le"))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "target")) (EListLit (ETuple (EVar "file") (EVar "fsrc") (EListLit (EApp (EApp (EApp (EVar "withModulesHelp") (EVar "stdlibDir")) (EVar "le")) (EVar "d")))))) (EVar "True")))))
(DTypeSig true "withModulesHelp" (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyFun (TyCon "Diag") (TyEffect ("IO") None (TyCon "Diag"))))))
(DFunDef false "withModulesHelp" ((PVar "stdlibDir") (PCon "LoadUnknownModule" (PVar "mid") (PVar "importer") (PVar "site")) (PCon "Diag" (PVar "sev") (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") (PVar "loc") (PCon "None") (PVar "fix") (PVar "others"))) (EBlock (DoLet false false (PVar "projectRoot") (EApp (EApp (EMethodRef "map") (EVar "findProjectRootOrSelf")) (EApp (EVar "entryDirectory") (EVar "importer")))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "option") (EVar "mid")) (ELam ((PTuple (PVar "src") PWild)) (EApp (EApp (EVar "importWritten") (EVar "mid")) (EApp (EVar "parseLocated") (EVar "src"))))) (EVar "site"))) (DoLet false false (PVar "help") (EMatch (EApp (EApp (EApp (EVar "missingModuleHelp") (EVar "projectRoot")) (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "written")) (arm (PCon "Some" (PVar "help")) () (EApp (EVar "Some") (EVar "help"))) (arm (PCon "None") () (EMatch (EApp (EVar "availableModulesText") (EVar "stdlibDir")) (arm (PLit (LString "")) () (EVar "None")) (arm (PVar "txt") () (EApp (EVar "Some") (EVar "txt"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EApp (EVar "Coded") (EVar "RModuleLoad"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "others")))))
(DFunDef false "withModulesHelp" (PWild PWild (PVar "d")) (EVar "d"))
