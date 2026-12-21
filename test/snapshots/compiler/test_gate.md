# META
source_lines=370
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_gate.mdk — how a target is judged before any of its tests
-- run: the rule that applies to it, its trust, and the refusal it earns.
--
-- The judgements that need no elaboration are made here; those read off a drive
-- (`singleFileGate`, `gatedDrive`) are in `tools/test_trees.mdk`, beside the
-- trees that drive yields.

import frontend.ast.{Decl}
import tools.target_parse.{TestTarget, targetExamples}
import frontend.resolve.{ResolvedProgram, TrustClasses, resolvedErrorsByFile}
import driver.loader.{
  modIdToPath, LoadError, findProjectRoot, readSource, projectTrust, heldTrust,
  EntryTrust, entryTrust, heldEntryTrust
}
import tools.doctest.{Engine}
import tools.prop_runner.{hasProps}
import tools.probe_transcript.{testPolicyRef}
import support.ordmap.{OrdMap, omLookup}
import tools.test_runner.{hasTests}
import driver.diagnostics.{
  loadErrorDiag, ppDiagOrBare, ppDiagCliLines, srcLinesArr, Diag(..),
  diagIsError, diagIdKind, diagOfResError, hintResErrorPairs,
  stdlibExportsReader
}
import support.util.{
  testFileSuffix, joinNl, isNonEmptyL, filterList, endsWith, splitOnChar
}
import support.path.{dirOf, baseOf, joinPath, canonicalOrSelf}
import tools.test_options.{typecheckFirst}

-- How a file is judged before anything runs.
public export data GateRule =
  -- as `medaka check` judges it
  | JudgeTypes
  -- the same, of an exempt file a compiled engine has to build
  | JudgeTypesForBuild
  -- an exempt file under the interpreter alone: resolve is its only gate
  | JudgeNames
  deriving (Eq)

export
gateRuleFor : List Engine -> TestTarget -> <IO> GateRule
gateRuleFor engines target
  | not (typecheckExempt target) = JudgeTypes
  | typecheckFirst engines = JudgeTypesForBuild
  | otherwise = JudgeNames

-- Is [target] exempt from the typechecker's verdict?
--
-- `medaka test` must not pass a module that `medaka check` rejects.  A doctest
-- run elaborates the module without surfacing its type errors, including those in
-- functions no doctest exercises, so the module is type-checked first, exactly as
-- `medaka check` does it, and a module that fails runs no example.
--
-- The exemption is for modules that declare `test "…"` or `prop "…"` and no
-- doctest.  Those two phases deliberately run constructs the typechecker rejects:
-- the ported eval-regression corpus (`test/ported/*.mdk`, run by
-- `test/diff_compiler_ported.sh`) asserts over `let rec` non-function right-hand
-- sides, `deriving (Num)`, ambiguous instances resolved by eval's argument tag,
-- and more.  Gating those files would break a suite whose point is where eval and
-- check diverge.
--
-- A module with no test-facing construct of any kind is not exempt: nothing in it
-- is for eval to run, so the divergence argument does not apply, and exempting it
-- would report success on source `medaka check` rejects.  Such a module that
-- type-checks prints `(no doctests found)` and exits 0.  That is not a gate that
-- ran nothing: the file was type-checked, and a source file with no tests is the
-- common case, so a nonzero exit would keep `medaka test <dir>` red on any real
-- project.
--
-- A doctest wins over the exemption: its guard comes first, so a module that
-- carries doctests beside `test` or `prop` declarations is type-checked.  Much of
-- the stdlib is such a module and would stop being gated if the guards were
-- reordered.  What counts as a doctest is `isInputLine` over `expandBlock`
-- (`tools/doctest.mdk`): an unprefixed `> expr` line inside a block comment is
-- one, so a search for `-- >` alone undercounts them.
--
-- The exemption is announced, not silent.  An ill-typed exempt module dies with a
-- bare `runtime error [E-PANIC]`, which nothing connects to a type error, so the
-- printing arm first prints `typecheckSkipNotice`.  It is a note, not a failure:
-- `test/ported/*.mdk` must exit 0.  It goes to stderr, because
-- `test/diff_compiler_ported.sh` parses the reports on stdout for counts and would
-- grade the line as report text; that gate classifies stderr by
-- `^runtime error \[E-PANIC\]`, which the note cannot match.
--
-- This is the predicate alone, with no side effect: the printing arm (`runTest`)
-- pairs it with `exemptNotice`, and the arm that returns data
-- (`runTestGradedReport`) reads it silently.
--
-- The exemption suppresses the typechecker's verdict, not the typecheck: the
-- phases evaluate trees that come out of an elaboration, so an exempt module is
-- still elaborated and its type diagnostics are not rendered.  It is not exempt
-- from the load or from resolve: a load fault (`loadFailure`) or a name error
-- refuses the module (exit 1) before any engine runs it (`exemptResolveGate`).
--
-- The exemption is narrowed by path as well as by declaration shape:
-- `isNewVehiclePath` excludes the `*_test.mdk` siblings ([P-TEST-SIBLING] in
-- AGENTS.md), so a sibling under `compiler/` or `stdlib/`, or in a project's own
-- `test/` directory, is always type-checked.
typecheckExempt : TestTarget -> <IO> Bool
typecheckExempt target
  | isNonEmptyL (targetExamples target.source) = False
  | isNewVehiclePath target.path = False
  | otherwise = hasProps target.decls || hasTests target.decls

-- The `[P-TEST-SIBLING]` convention (AGENTS.md): a `*_test.mdk` sibling is the
-- in-tree test vehicle (S-2), and must not inherit the `test`/`prop` exemption
-- meant for the eval-vs-check divergence corpus (`test/ported/*.mdk`) — that
-- corpus predates the convention and keeps the exemption unchanged, which it
-- does for free: not one of its files carries the `_test.mdk` suffix
-- (`git ls-files 'test/ported/*_test.mdk'` is empty).
--
-- The rule is the suffix AND one of two path shapes: a `compiler`/`stdlib`
-- SEGMENT, or a real project's own `test/` directory.  The suffix alone is too
-- wide — it also claims a scratch or synthetic `*_test.mdk` that belongs to no
-- project at all, and a directory that merely CONTAINS the text `compiler` or
-- `stdlib` in its name.
--
-- The segment half is a `/`-delimited SEGMENT match over the CANONICALIZED
-- target, not a substring test over the string the CLI was handed.  Both halves
-- are load-bearing, and a bare `substringMatch "compiler/"` got each one wrong
-- in the opposite direction:
--   • canonicalization, because the classification must not depend on the
--     invocation FORM.  `medaka test compiler/types/x_test.mdk` and, from
--     inside that directory, `medaka test x_test.mdk` name the same module; the
--     second carries no `compiler/` substring, so the substring form silently
--     re-exempted the file the convention exists to guard.
--   • segment matching, because `compiler`/`stdlib` must be real path
--     components.  A tree under `…/mycompiler/…` or `…/newstdlib/…` contains
--     the substring without containing the directory.
-- `canonicalOrSelf` returns its input unchanged on an unresolvable path, so an
-- already-relative, already-`compiler/`-rooted target still classifies the same.
--
-- The project half (`underProjectTestDir`) covers the vehicles that live
-- outside `compiler/`/`stdlib/` — `pds/test/*_test.mdk`,
-- `sqlite/test/*_test.mdk` and any future project's — which are ordinary
-- type-checkable code, not eval-vs-check divergence corpora: gating all 26
-- tracked `*_test.mdk` files outside `compiler/`/`stdlib/` surfaced four type
-- errors, every one of them ordinary (a missing `deriving`, an unimported type
-- name, an under-general signature, an unannotated ambiguous literal).  It asks
-- the filesystem instead of consulting a roster, so a project added later is in
-- scope with no edit here ([W-PROJECT-BY-MANIFEST]) — the same live derivation
-- `test/preflight.sh` and `test/diff_compiler_project_enrolment.sh` use.
--
-- The third half (`underMedakaRepoTestDir`) is this repository's OWN `test/`
-- directory, which the project half cannot reach: the medaka repo root carries
-- no `medaka.toml` of its own (`compiler/` and each sibling project has one,
-- the root does not), so `findProjectRoot` walks past it to the filesystem root
-- and answers `None`.  The repo's `test/*_test.mdk` gate-tests are ordinary
-- type-checkable code by the same argument as any project's, and were the last
-- `*_test.mdk` files still inheriting the exemption (#2679).  It too asks the
-- filesystem — the `test/` directory whose SIBLING is the compiler project —
-- rather than naming a root.
isNewVehiclePath : String -> <IO> Bool
isNewVehiclePath target =
  if endsWith testFileSuffix target then
    let canon = canonicalOrSelf target
    hasVehicleSegment canon
      || underProjectTestDir canon
      || underMedakaRepoTestDir canon
  else
    False

-- Is `compiler` or `stdlib` a whole `/`-delimited component of `path`?
hasVehicleSegment : String -> Bool
hasVehicleSegment path =
  isNonEmptyL
    (filterList
      (seg => seg == "compiler" || seg == "stdlib")
      (splitOnChar '/' path))

-- Does `target` sit directly in the `test/` directory of a REAL project — a
-- directory named exactly `test` with a `medaka.toml` at or above it?  The
-- manifest is what makes it a project ([W-PROJECT-BY-MANIFEST]); WHICH project
-- is irrelevant, so nothing here enumerates them.  A scratch tree with no
-- manifest anywhere above it answers `None` and keeps the exemption.
--
-- Takes the CANONICAL path, like its two siblings above.  `baseOf (dirOf p)`
-- is a spelling test, so on a raw argument `test/./x_test.mdk` answers `.`
-- rather than `test` and the exemption survives a path a user can type by
-- accident -- the same file, addressed two ways, typechecked one way and not
-- the other.
underProjectTestDir : String -> <IO> Bool
underProjectTestDir target =
  let d = dirOf target
  if baseOf d == "test" then isSome (findProjectRoot d) else False

-- Does `target` sit directly in the medaka repository's own `test/` directory?
-- That directory has no manifest at or above it, so `underProjectTestDir`
-- cannot see it; what identifies it instead is its SIBLING — a `test/` whose
-- parent also holds the compiler project's `medaka.toml` is this tree's `test/`
-- and no other.  Derived, not a roster, and worktree-local: it answers about
-- the checkout the target lives in, not about the one the running binary was
-- built from.
--
-- The direct-child rule matters: `test/ported/*.mdk` sits a directory deeper
-- (its `dirOf` is `…/test/ported`), so the eval-vs-check divergence corpus is
-- untouched and keeps its exemption.
underMedakaRepoTestDir : String -> <IO> Bool
underMedakaRepoTestDir target =
  let d = dirOf target
  baseOf d == "test" && fileExists (joinPath (dirOf d) "compiler/medaka.toml")

-- The exemption's announcement, on the printing arm only.  The silent twin
-- (`runTestGradedReport`, for MCP and `--json`) has no stderr channel of its own
-- and makes the same decision without it.
export
exemptNotice : GateRule -> TestTarget -> <IO> Unit
exemptNotice JudgeNames target = ePutStrLn (typecheckSkipNotice target)
exemptNotice _ _ = ()

-- The announcement for the `test "…"`/`prop "…"` exemption (issue #1680).  Names
-- the module, the disjunct of `hasProps || hasTests` that exempted it, and the
-- command that DOES type-check it.  The note is printed before the resolve gate
-- runs, so it says a name error is refused as one.  Only an interpreter-only
-- run is exempt (`typecheckFirst`), and that run evaluates the file untyped, so
-- an ensuing panic may be an uncaught type error.
typecheckSkipNotice : TestTarget -> String
typecheckSkipNotice target =
  "note: typechecking was skipped for \{target.path}: it declares \{skipReasonDecls target.decls} and no doctests, so an unresolved name is still refused as a name error, but `medaka test` runs it untyped and a runtime error below may be an uncaught type error; to type-check it, run `medaka check \{target.path}`"

-- Which disjunct of the exemption predicate fired.  Both are reported when both
-- hold: the two are independent reasons and a reader debugging one should not be
-- told only about the other.
skipReasonDecls : List Decl -> String
skipReasonDecls userDecls
  | hasTests userDecls && hasProps userDecls =
    "`test \"…\"` and `prop \"…\"` decls"
  | hasTests userDecls = "`test \"…\"` decls"
  | otherwise = "`prop \"…\"` decls"

-- Setup failures have no structured location; diagnostic failures retain per-file source.
-- lint-disable-next-line rule-clone-type
public export data TestReportError =
  | TestSetupError String
  | TestDiagnosticError (List (String, String, List Diag))

export
renderTestReportError : TestReportError -> String
renderTestReportError (TestSetupError text) = text
renderTestReportError (TestDiagnosticError triples) =
  joinNl (flatMap renderFileErrors triples)

renderFileErrors : (String, String, List Diag) -> List String
renderFileErrors (path, src, diags) =
  -- #2044: split the source ONCE, not once per diagnostic.
  map
    (ppDiagOrBare (ppDiagCliLines (srcLinesArr src) path))
    (filter diagIsError diags)

-- The trust judgement of a test target: `check`'s, and the held one when the
-- run is held to a policy.
export
targetTrust : String -> String -> <IO> EntryTrust
targetTrust target stdlibDir = match !testPolicyRef
  Some _ => heldEntryTrust target stdlibDir
  None => entryTrust target stdlibDir

-- `targetTrust` for a loaded graph.
export
graphTrust : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> (List String, TrustClasses)
graphTrust target roots stdlibDir mods = match !testPolicyRef
  Some _ => heldTrust target roots stdlibDir mods
  None => projectTrust target roots stdlibDir mods

-- A load failure as the diagnostic `analyzeProject` attributes to it: a parse
-- failure to the module that owns it, anything else (unknown module, cycle,
-- unreadable file, package fault) to the entry.  It refuses an exempt target
-- too: the exemption suppresses the typechecker's verdict, and a load that
-- failed gives the native probe's scratch project nothing true to report.
export
loadFailure : String -> String -> LoadError -> <IO> TestReportError
loadFailure stdlibDir target le =
  let tsrc = resultOr "" (readSource target)
  let (file, src, d) = loadErrorDiag (Some stdlibDir) tsrc target le
  TestDiagnosticError [(file, src, [d])]

export
diagnosticGate : OrdMap String ->
  List (String, List Diag) ->
  Option TestReportError
diagnosticGate sources results =
  let triples =
    map
      ((path, ds) => (
        path,
        option "" identity (omLookup path sources),
        ds,
      ))
      results
  if isNonEmptyL (filter diagIsError (flatMap ((_, _, ds) => ds) triples)) then
    Some (TestDiagnosticError triples)
  else
    None

-- The exempt gate over a loaded graph: the errors of [written], the graph as
-- `prepareMulti` resolved it with the gated arm's guard and sibling view,
-- each against its own file.  The typechecker's verdict and `R-CANNOT-DERIVE`
-- stay exempt, so this reads resolve alone; nothing is elaborated, so a graph
-- resolve rejected never reaches an elaboration, and an exempt module's one
-- elaboration drives [written] as it is.
-- An unbound name carries `check`'s import remedy (`hintResErrorPairs`).
export
exemptResolveGate : String ->
  OrdMap String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  <IO> Option TestReportError
exemptResolveGate stdlibDir sources mods written =
  diagnosticGate
    sources
    (map
      ((file, errs) => (file, map diagOfResError errs))
      (hintResErrorPairs
        (stdlibExportsReader stdlibDir)
        (resolvedErrorsByFile (map modIdToPath mods) written)))

-- What a gate's refusal prints: [err]'s diagnostics under the line that says
-- which kind of fault refused the file.  A file judged for a build keeps the
-- name line for a refusal that is resolve's alone, so its scope fault reads the
-- same under every engine.
export
gateRefusal : GateRule -> TestTarget -> TestReportError -> String
gateRefusal rule target err =
  let text = renderTestReportError err
  let namesOnly = match rule
    JudgeTypes => False
    JudgeTypesForBuild => namesAlone err
    JudgeNames => True
  if namesOnly then
    nameGateFail target.path text
  else
    typecheckGateFail target.path text

typecheckGateFail : String -> String -> String
typecheckGateFail target errText = "\{typecheckGateHead target}\n\{errText}"

-- The first line of `typecheckGateFail`, which a directory run reads off a
-- child's stderr to tell a file that failed its typecheck from a dead runner.
export
typecheckGateHead : String -> String
typecheckGateHead target =
  "type error in \{target}; `medaka test` requires it to `medaka check` first:"

-- The refusal of a file whose names do not resolve: a scope fault is not
-- called a type error.
nameGateFail : String -> String -> String
nameGateFail target errText = "\{nameGateHead target}\n\{errText}"

-- The first line of `nameGateFail`; a directory run reads it as it reads
-- `typecheckGateHead`.
export
nameGateHead : String -> String
nameGateHead target =
  "name error in \{target}; `medaka test` requires its names to resolve, as `medaka check` reports:"

-- Is every error of [err] one of resolve's?
namesAlone : TestReportError -> Bool
namesAlone (TestSetupError _) = False
namesAlone (TestDiagnosticError triples) =
  match filter diagIsError (flatMap ((_, _, ds) => ds) triples)
    [] => False
    errors => all isNameDiag errors

isNameDiag : Diag -> Bool
isNameDiag (Diag _ ident _ _ _ _) = diagIdKind ident == "resolve"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "TrustClasses" false) (mem "resolvedErrorsByFile" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "modIdToPath" false) (mem "LoadError" false) (mem "findProjectRoot" false) (mem "readSource" false) (mem "projectTrust" false) (mem "heldTrust" false) (mem "EntryTrust" false) (mem "entryTrust" false) (mem "heldEntryTrust" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "testPolicyRef" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "hasTests" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "loadErrorDiag" false) (mem "ppDiagOrBare" false) (mem "ppDiagCliLines" false) (mem "srcLinesArr" false) (mem "Diag" true) (mem "diagIsError" false) (mem "diagIdKind" false) (mem "diagOfResError" false) (mem "hintResErrorPairs" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("support" "util") ((mem "testFileSuffix" false) (mem "joinNl" false) (mem "isNonEmptyL" false) (mem "filterList" false) (mem "endsWith" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "typecheckFirst" false))))
(DData Public "GateRule" () ((variant "JudgeTypes" (ConPos)) (variant "JudgeTypesForBuild" (ConPos)) (variant "JudgeNames" (ConPos))) ())
(DImpl true "Eq" ((TyCon "GateRule")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "JudgeTypes") (PCon "JudgeTypes")) () (EVar "True")) (arm (PTuple (PCon "JudgeTypesForBuild") (PCon "JudgeTypesForBuild")) () (EVar "True")) (arm (PTuple (PCon "JudgeNames") (PCon "JudgeNames")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "gateRuleFor" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "GateRule")))))
(DFunDef false "gateRuleFor" ((PVar "engines") (PVar "target")) (EIf (EApp (EVar "not") (EApp (EVar "typecheckExempt") (EVar "target"))) (EVar "JudgeTypes") (EIf (EApp (EVar "typecheckFirst") (EVar "engines")) (EVar "JudgeTypesForBuild") (EIf (EVar "otherwise") (EVar "JudgeNames") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "typecheckExempt" (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "typecheckExempt" ((PVar "target")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source"))) (EVar "False") (EIf (EApp (EVar "isNewVehiclePath") (EFieldAccess (EVar "target") "path")) (EVar "False") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (EApp (EVar "hasTests") (EFieldAccess (EVar "target") "decls"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isNewVehiclePath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isNewVehiclePath" ((PVar "target")) (EIf (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "target")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EVar "hasVehicleSegment") (EVar "canon")) (EApp (EVar "underProjectTestDir") (EVar "canon"))) (EApp (EVar "underMedakaRepoTestDir") (EVar "canon"))))) (EVar "False")))
(DTypeSig false "hasVehicleSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasVehicleSegment" ((PVar "path")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterList") (ELam ((PVar "seg")) (EBinOp "||" (EBinOp "==" (EVar "seg") (ELit (LString "compiler"))) (EBinOp "==" (EVar "seg") (ELit (LString "stdlib")))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "path")))))
(DTypeSig false "underProjectTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underProjectTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "isSome") (EApp (EVar "findProjectRoot") (EVar "d"))) (EVar "False")))))
(DTypeSig false "underMedakaRepoTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underMedakaRepoTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "d"))) (ELit (LString "compiler/medaka.toml"))))))))
(DTypeSig true "exemptNotice" (TyFun (TyCon "GateRule") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "exemptNotice" ((PCon "JudgeNames") (PVar "target")) (EApp (EVar "ePutStrLn") (EApp (EVar "typecheckSkipNotice") (EVar "target"))))
(DFunDef false "exemptNotice" (PWild PWild) (ELit LUnit))
(DTypeSig false "typecheckSkipNotice" (TyFun (TyCon "TestTarget") (TyCon "String")))
(DFunDef false "typecheckSkipNotice" ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: typechecking was skipped for ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "target") "path"))) (ELit (LString ": it declares "))) (EApp (EVar "$core.display") (EApp (EVar "skipReasonDecls") (EFieldAccess (EVar "target") "decls")))) (ELit (LString " and no doctests, so an unresolved name is still refused as a name error, but `medaka test` runs it untyped and a runtime error below may be an uncaught type error; to type-check it, run `medaka check "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "target") "path"))) (ELit (LString "`"))))
(DTypeSig false "skipReasonDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "skipReasonDecls" ((PVar "userDecls")) (EIf (EBinOp "&&" (EApp (EVar "hasTests") (EVar "userDecls")) (EApp (EVar "hasProps") (EVar "userDecls"))) (ELit (LString "`test \"…\"` and `prop \"…\"` decls")) (EIf (EApp (EVar "hasTests") (EVar "userDecls")) (ELit (LString "`test \"…\"` decls")) (EIf (EVar "otherwise") (ELit (LString "`prop \"…\"` decls")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Public "TestReportError" () ((variant "TestSetupError" (ConPos (TyCon "String"))) (variant "TestDiagnosticError" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) ())
(DTypeSig true "renderTestReportError" (TyFun (TyCon "TestReportError") (TyCon "String")))
(DFunDef false "renderTestReportError" ((PCon "TestSetupError" (PVar "text"))) (EVar "text"))
(DFunDef false "renderTestReportError" ((PCon "TestDiagnosticError" (PVar "triples"))) (EApp (EVar "joinNl") (EApp (EApp (EVar "flatMap") (EVar "renderFileErrors")) (EVar "triples"))))
(DTypeSig false "renderFileErrors" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderFileErrors" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EVar "map") (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path")))) (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig true "targetTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "targetTrust" ((PVar "target") (PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "heldEntryTrust") (EVar "target")) (EVar "stdlibDir"))) (arm (PCon "None") () (EApp (EApp (EVar "entryTrust") (EVar "target")) (EVar "stdlibDir")))))
(DTypeSig true "graphTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "graphTrust" ((PVar "target") (PVar "roots") (PVar "stdlibDir") (PVar "mods")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods")))))
(DTypeSig true "loadFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "TestReportError"))))))
(DFunDef false "loadFailure" ((PVar "stdlibDir") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PVar "tsrc") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readSource") (EVar "target")))) (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "le"))) (DoExpr (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "file") (EVar "src") (EListLit (EVar "d"))))))))
(DTypeSig true "diagnosticGate" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "Option") (TyCon "TestReportError")))))
(DFunDef false "diagnosticGate" ((PVar "sources") (PVar "results")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))) (EVar "ds")))) (EVar "results"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples")))) (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EVar "triples"))) (EVar "None")))))
(DTypeSig true "exemptResolveGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestReportError"))))))))
(DFunDef false "exemptResolveGate" ((PVar "stdlibDir") (PVar "sources") (PVar "mods") (PVar "written")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EApp (EVar "map") (EVar "diagOfResError")) (EVar "errs"))))) (EApp (EApp (EVar "hintResErrorPairs") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EVar "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "written"))))))
(DTypeSig true "gateRefusal" (TyFun (TyCon "GateRule") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TestReportError") (TyCon "String")))))
(DFunDef false "gateRefusal" ((PVar "rule") (PVar "target") (PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "renderTestReportError") (EVar "err"))) (DoLet false false (PVar "namesOnly") (EMatch (EVar "rule") (arm (PCon "JudgeTypes") () (EVar "False")) (arm (PCon "JudgeTypesForBuild") () (EApp (EVar "namesAlone") (EVar "err"))) (arm (PCon "JudgeNames") () (EVar "True")))) (DoExpr (EIf (EVar "namesOnly") (EApp (EApp (EVar "nameGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text")) (EApp (EApp (EVar "typecheckGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text"))))))
(DTypeSig false "typecheckGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typecheckGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "typecheckGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig true "typecheckGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typecheckGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "type error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires it to `medaka check` first:"))))
(DTypeSig false "nameGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nameGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "nameGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig true "nameGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "nameGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires its names to resolve, as `medaka check` reports:"))))
(DTypeSig false "namesAlone" (TyFun (TyCon "TestReportError") (TyCon "Bool")))
(DFunDef false "namesAlone" ((PCon "TestSetupError" PWild)) (EVar "False"))
(DFunDef false "namesAlone" ((PCon "TestDiagnosticError" (PVar "triples"))) (EMatch (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples"))) (arm (PList) () (EVar "False")) (arm (PVar "errors") () (EApp (EApp (EVar "all") (EVar "isNameDiag")) (EVar "errors")))))
(DTypeSig false "isNameDiag" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isNameDiag" ((PCon "Diag" PWild (PVar "ident") PWild PWild PWild PWild)) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "ident")) (ELit (LString "resolve"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "TrustClasses" false) (mem "resolvedErrorsByFile" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "modIdToPath" false) (mem "LoadError" false) (mem "findProjectRoot" false) (mem "readSource" false) (mem "projectTrust" false) (mem "heldTrust" false) (mem "EntryTrust" false) (mem "entryTrust" false) (mem "heldEntryTrust" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "testPolicyRef" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "hasTests" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "loadErrorDiag" false) (mem "ppDiagOrBare" false) (mem "ppDiagCliLines" false) (mem "srcLinesArr" false) (mem "Diag" true) (mem "diagIsError" false) (mem "diagIdKind" false) (mem "diagOfResError" false) (mem "hintResErrorPairs" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("support" "util") ((mem "testFileSuffix" false) (mem "joinNl" false) (mem "isNonEmptyL" false) (mem "filterList" false) (mem "endsWith" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "typecheckFirst" false))))
(DData Public "GateRule" () ((variant "JudgeTypes" (ConPos)) (variant "JudgeTypesForBuild" (ConPos)) (variant "JudgeNames" (ConPos))) ())
(DImpl true "Eq" ((TyCon "GateRule")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "JudgeTypes") (PCon "JudgeTypes")) () (EVar "True")) (arm (PTuple (PCon "JudgeTypesForBuild") (PCon "JudgeTypesForBuild")) () (EVar "True")) (arm (PTuple (PCon "JudgeNames") (PCon "JudgeNames")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "gateRuleFor" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "GateRule")))))
(DFunDef false "gateRuleFor" ((PVar "engines") (PVar "target")) (EIf (EApp (EVar "not") (EApp (EVar "typecheckExempt") (EVar "target"))) (EVar "JudgeTypes") (EIf (EApp (EVar "typecheckFirst") (EVar "engines")) (EVar "JudgeTypesForBuild") (EIf (EVar "otherwise") (EVar "JudgeNames") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "typecheckExempt" (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "typecheckExempt" ((PVar "target")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source"))) (EVar "False") (EIf (EApp (EVar "isNewVehiclePath") (EFieldAccess (EVar "target") "path")) (EVar "False") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (EApp (EVar "hasTests") (EFieldAccess (EVar "target") "decls"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isNewVehiclePath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isNewVehiclePath" ((PVar "target")) (EIf (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "target")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EVar "hasVehicleSegment") (EVar "canon")) (EApp (EVar "underProjectTestDir") (EVar "canon"))) (EApp (EVar "underMedakaRepoTestDir") (EVar "canon"))))) (EVar "False")))
(DTypeSig false "hasVehicleSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasVehicleSegment" ((PVar "path")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterList") (ELam ((PVar "seg")) (EBinOp "||" (EBinOp "==" (EVar "seg") (ELit (LString "compiler"))) (EBinOp "==" (EVar "seg") (ELit (LString "stdlib")))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "path")))))
(DTypeSig false "underProjectTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underProjectTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "isSome") (EApp (EVar "findProjectRoot") (EVar "d"))) (EVar "False")))))
(DTypeSig false "underMedakaRepoTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underMedakaRepoTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "d"))) (ELit (LString "compiler/medaka.toml"))))))))
(DTypeSig true "exemptNotice" (TyFun (TyCon "GateRule") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "exemptNotice" ((PCon "JudgeNames") (PVar "target")) (EApp (EVar "ePutStrLn") (EApp (EVar "typecheckSkipNotice") (EVar "target"))))
(DFunDef false "exemptNotice" (PWild PWild) (ELit LUnit))
(DTypeSig false "typecheckSkipNotice" (TyFun (TyCon "TestTarget") (TyCon "String")))
(DFunDef false "typecheckSkipNotice" ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: typechecking was skipped for ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "target") "path"))) (ELit (LString ": it declares "))) (EApp (EVar "$core.display") (EApp (EVar "skipReasonDecls") (EFieldAccess (EVar "target") "decls")))) (ELit (LString " and no doctests, so an unresolved name is still refused as a name error, but `medaka test` runs it untyped and a runtime error below may be an uncaught type error; to type-check it, run `medaka check "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "target") "path"))) (ELit (LString "`"))))
(DTypeSig false "skipReasonDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "skipReasonDecls" ((PVar "userDecls")) (EIf (EBinOp "&&" (EApp (EVar "hasTests") (EVar "userDecls")) (EApp (EVar "hasProps") (EVar "userDecls"))) (ELit (LString "`test \"…\"` and `prop \"…\"` decls")) (EIf (EApp (EVar "hasTests") (EVar "userDecls")) (ELit (LString "`test \"…\"` decls")) (EIf (EVar "otherwise") (ELit (LString "`prop \"…\"` decls")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Public "TestReportError" () ((variant "TestSetupError" (ConPos (TyCon "String"))) (variant "TestDiagnosticError" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) ())
(DTypeSig true "renderTestReportError" (TyFun (TyCon "TestReportError") (TyCon "String")))
(DFunDef false "renderTestReportError" ((PCon "TestSetupError" (PVar "text"))) (EVar "text"))
(DFunDef false "renderTestReportError" ((PCon "TestDiagnosticError" (PVar "triples"))) (EApp (EVar "joinNl") (EApp (EApp (EDictApp "flatMap") (EVar "renderFileErrors")) (EVar "triples"))))
(DTypeSig false "renderFileErrors" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderFileErrors" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path")))) (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig true "targetTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "targetTrust" ((PVar "target") (PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "heldEntryTrust") (EVar "target")) (EVar "stdlibDir"))) (arm (PCon "None") () (EApp (EApp (EVar "entryTrust") (EVar "target")) (EVar "stdlibDir")))))
(DTypeSig true "graphTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "graphTrust" ((PVar "target") (PVar "roots") (PVar "stdlibDir") (PVar "mods")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods")))))
(DTypeSig true "loadFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "TestReportError"))))))
(DFunDef false "loadFailure" ((PVar "stdlibDir") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PVar "tsrc") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readSource") (EVar "target")))) (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "le"))) (DoExpr (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "file") (EVar "src") (EListLit (EVar "d"))))))))
(DTypeSig true "diagnosticGate" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "Option") (TyCon "TestReportError")))))
(DFunDef false "diagnosticGate" ((PVar "sources") (PVar "results")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))) (EVar "ds")))) (EVar "results"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples")))) (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EVar "triples"))) (EVar "None")))))
(DTypeSig true "exemptResolveGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestReportError"))))))))
(DFunDef false "exemptResolveGate" ((PVar "stdlibDir") (PVar "sources") (PVar "mods") (PVar "written")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EApp (EMethodRef "map") (EVar "diagOfResError")) (EVar "errs"))))) (EApp (EApp (EVar "hintResErrorPairs") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EMethodRef "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "written"))))))
(DTypeSig true "gateRefusal" (TyFun (TyCon "GateRule") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TestReportError") (TyCon "String")))))
(DFunDef false "gateRefusal" ((PVar "rule") (PVar "target") (PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "renderTestReportError") (EVar "err"))) (DoLet false false (PVar "namesOnly") (EMatch (EVar "rule") (arm (PCon "JudgeTypes") () (EVar "False")) (arm (PCon "JudgeTypesForBuild") () (EApp (EVar "namesAlone") (EVar "err"))) (arm (PCon "JudgeNames") () (EVar "True")))) (DoExpr (EIf (EVar "namesOnly") (EApp (EApp (EVar "nameGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text")) (EApp (EApp (EVar "typecheckGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text"))))))
(DTypeSig false "typecheckGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typecheckGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "typecheckGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig true "typecheckGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typecheckGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "type error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires it to `medaka check` first:"))))
(DTypeSig false "nameGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nameGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "nameGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig true "nameGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "nameGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires its names to resolve, as `medaka check` reports:"))))
(DTypeSig false "namesAlone" (TyFun (TyCon "TestReportError") (TyCon "Bool")))
(DFunDef false "namesAlone" ((PCon "TestSetupError" PWild)) (EVar "False"))
(DFunDef false "namesAlone" ((PCon "TestDiagnosticError" (PVar "triples"))) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples"))) (arm (PList) () (EVar "False")) (arm (PVar "errors") () (EApp (EApp (EDictApp "all") (EVar "isNameDiag")) (EVar "errors")))))
(DTypeSig false "isNameDiag" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isNameDiag" ((PCon "Diag" PWild (PVar "ident") PWild PWild PWild PWild)) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "ident")) (ELit (LString "resolve"))))
