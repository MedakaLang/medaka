# META
source_lines=340
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_analysis.mdk — what a check of an open document says: its own
-- diagnostics, those of its project's files and packages by the owner that states them, and
-- what a request may answer from until the next check (`Analysis`).

import driver.check_json.{judgeQuery}
import driver.diagnostics.{
  Diag(..), DiagId(..), Severity(..), mkDiag, fileFront, InternalExterns(..),
  analyzeProjectKeyedSources, loadErrorDiag, withOverrideNotes, checkQuery
}
import driver.errors_beside.{errorsBeside}
import driver.interface_files.{PreludeInputs}
import driver.load_error.{LoadError(..), loadErrorMessage}
import driver.module_trust.{stdlibHolds}
import driver.parse_memo.{parseCachedLocated, retainParsed}
import driver.load_graph.{GraphJudged, judgeGraphFrom}
import driver.override_notes.{overrideNotesOf}
import driver.search_roots.{targetSearchRootsOf, projectDirOf, projectRootFrom}
import driver.package_graph.{
  PackageError, faultSites, faultManifests, rootDependent, graphPackages,
  rootPackageDir
}
import driver.stdlib_exports.{stdlibExportsReader}
import frontend.ast.{Decl, Loc(..)}
import frontend.parser.{parseLocatedResult}
import frontend.resolve.{fileDriveName}
import list.{take, maximumBy}
import support.diag_codes.{DiagCode(..)}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey}
import support.path.{canonicalOrSelf}
import support.util.{startsWith}
import tools.lsp_document_env.{editorProjectLoad}
import tools.lsp_documents.{Docs, Kept(..), projectParseCache, anyImport}
import tools.lsp_env.{reportEnv}
import tools.lsp_placement.{
  documentId, Placement(..), placedName, placedTrust, placedRoots
}
import tools.lsp_publish.{Owner(..)}
import tools.target_gate.{withTargetRefusal}
import types.publish.{TcReport}

-- Single-document diagnostics over the buffer's located decls, through
-- `frontEnd`, with the typecheck drive's report: `None` when resolve rejected
-- the buffer and nothing was driven.  The internal-extern guard is lifted only
-- for a document `placedTrust` trusts.  A clean buffer that declares a `main`
-- the selected profile refuses carries the refusal.
singleDocumentDiagnostics : PreludeInputs ->
  Placement ->
  List Decl ->
  <IO> (List Diag, Option TcReport)
singleDocumentDiagnostics prelude placement decls =
  let trust = placedTrust prelude.pnStdlibDir placement
  let ofStdlib = match placement
    OnDisk file _ => stdlibHolds prelude.pnStdlibDir file
    NoFile _ => False
  let front =
    fileFront
      (stdlibExportsReader (placedRoots prelude.pnStdlibDir placement))
      (documentId prelude.pnStdlibDir placement)
      ofStdlib
      (if trust.etTrusted then InternalAllowed else InternalGuarded)
      trust.etClass
      prelude.pnRuntimeSrc
      prelude.pnCoreSrc
      decls
  let judged =
    withTargetRefusal
      prelude
      (placedName placement)
      front.foDriven
      front.foDiags
  (flatMap snd judged, map (_ => front.foReport) front.foDriven)

-- One analysis of an open document: each owner's diagnostics by the path the
-- load names the file at (clean files → []), the texts the load read by that
-- path, and what the analysis keeps for requests.
public export data Analysis =
  Analysis (List (Owner, List (String, List Diag))) (OrdMap String) (Option Kept)

-- Run analyzeProject over the graph rooted at the edited file.  `docs` already
-- holds the just-edited buffer; the read override maps a loader file path back
-- to the Docs buffer for that uri (unsaved buffers shadow disk).  The judgement
-- of the package graph the load made is the project's, whether or not the
-- module walk then failed; every other diagnostic, the at-entry copy included,
-- is the document's.
--
-- Roots mirror the build/run loader (`medaka_cli` runRunCmd): the edited file's
-- directory first (user modules shadow stdlib), then MEDAKA_ROOT/stdlib so an
-- `import json` / other stdlib module resolves (without this, a buffer importing
-- a stdlib module reports a spurious `UnknownModule`).
projectAnalysis : PreludeInputs ->
  Placement ->
  String ->
  String ->
  List (String, String) ->
  Docs ->
  <IO> Analysis
projectAnalysis prelude placement uri text opens docs =
  let rootFile = placedName placement
  let load = editorProjectLoad prelude placement opens docs
  -- The internal-extern guard is `check`'s without `--allow-internal`: the
  -- stdlib's modules, and the entry project's own when its manifest grants
  -- `allow-internal`, are trusted; a dependency's never.  The single-document
  -- path (`singleDocumentDiagnostics`) judges the same rule on the one file.
  let analysed =
    analyzeProjectKeyedSources
      (stdlibExportsReader (placedRoots prelude.pnStdlibDir placement))
      (checkQuery load prelude.pnStdlibDir)
  let judged =
    withTargetRefusal prelude load.plEntry analysed.saDrive analysed.saDiags
  let named =
    map (b => if fst b == load.plEntry then (rootFile, snd b) else b) judged
  let (project, files) = match placement
    OnDisk _ derived =>
      let projectDir = projectDirOf derived
      let dependency = dependencyPlacement analysed.saJudged
      (
        graphStatements (canonicalOrSelf projectDir) analysed.saJudged,
        withEntryFault rootFile dependency named,
      )
    NoFile _ => ([], named)
  -- A resolve-blocked entry is not the last module the drive checked, so its
  -- report holds another module's locals and seed: nothing is kept.
  let kept = do
    ((report, _), graph) <- analysed.saKeyed
    if report.trPartial.paModule == graph.giEntry then
      Some (KeptGraph text graph report.trPartial)
    else
      None
  Analysis
    (project ++ [(OwnerDoc uri, notStatedBy project files)])
    analysed.saSources
    kept

-- [files] less those the statements [project] name: the load reports the
-- graph's faults and notes on the manifests the graph's judgement states.
notStatedBy : List (Owner, List (String, List Diag)) ->
  List (String, List Diag) ->
  List (String, List Diag)
notStatedBy project files =
  let stated = omFromNames (flatMap (b => map fst (snd b)) project) omEmpty
  filter (b => not (omHasKey (fst b) stated)) files

-- A package fault, and an import fault raised in a module of a dependency, are
-- published on the file they belong to; the document whose load they failed
-- gets them too, at the start of its first line, because that is the buffer an
-- editor shows.  [dependency] says whether a file is a dependency's module.
withEntryFault : String ->
  (String -> <IO> Bool) ->
  List (String, List Diag) ->
  <IO> List (String, List Diag)
withEntryFault entry dependency results =
  match packageFaults entry dependency results
    [] => results
    faults => results ++ [(entry, faults)]

packageFaults : String ->
  (String -> <IO> Bool) ->
  List (String, List Diag) ->
  <IO> List Diag
packageFaults entry dependency results =
  flatMap
    (b =>
      if fst b == entry then
        []
      else
        flatMap (atEntry entry (dependency (fst b))) (snd b))
    results

atEntry : String -> Bool -> Diag -> List Diag
atEntry entry _ (Diag _ (Coded RPackageManifest) msg _ _ _ _) =
  [mkDiag SevError RPackageManifest msg (Some (Loc entry 1 0 1 0))]
atEntry entry True (Diag _ (Coded RModuleLoad) msg _ _ _ _) =
  [mkDiag SevError RModuleLoad msg (Some (Loc entry 1 0 1 0))]
atEntry _ _ _ = []

-- Whether a file is a module of a dependency of the load [judged] made: the
-- deepest package directory of its graph holding the file is not the root
-- package's.  A graph that failed has no packages and walked no module; a
-- file no package directory holds (a stdlib module) is no dependency's.
dependencyPlacement : GraphJudged -> <IO> (String -> <IO> Bool)
dependencyPlacement judged = match judged.gjResult
  Err _ => _ => False
  Ok (_, graph) =>
    let root = canonicalOrSelf (rootPackageDir graph)
    let dirs = map canonicalOrSelf (graphPackages graph)
    file =>
      let canon = canonicalOrSelf file
      let holding = filter (dir => startsWith "\{dir}/" canon) dirs
      match maximumBy (a b => compare (stringLength a) (stringLength b)) holding
        Some dir => dir /= root
        None => False

-- The statements of the package graph judgement [judged] of the project whose
-- real root directory is [dir].  The project's owner states every manifest the
-- graph read, `[]` when clean, with the faults any reader of it finds; the
-- root graph's owner states them with the faults that depend on the root
-- (`rootDependent`) and the notes of the requirements the root replaced.  The
-- root-only owner states the root manifest with the faults of the keys only it
-- is judged for.
graphStatements : String ->
  GraphJudged ->
  <IO> List (Owner, List (String, List Diag))
graphStatements dir judged =
  let reading = judged.gjReading
  let read = map (manifest => (manifest, [])) reading.grManifests
  let rootOnly = err => elem err reading.grRootFaults
  let (notes, placed) = match judged.gjResult
    Ok (_, graph) => (withOverrideNotes (overrideNotesOf graph) read, _ => [])
    Err fault => (read, keep => diagsByManifest (placedFaults keep fault))
  let anyReader = err => not (rootOnly err || rootDependent err)
  [
    (OwnerProject dir, read ++ placed anyReader),
    (OwnerRootGraph dir, notes ++ placed rootDependent),
    (OwnerRootKeys dir, take 1 read ++ placed rootOnly),
  ]

-- Each fault [keep] picks of a failed load's packages as the diagnostic of
-- the manifest it is in, at the start of the line it is at (a `Loc` line
-- counts from 1), or of the manifest alone when the fault has no line.  A
-- fault on two lines is stated on both.  Empty for a load error that is no
-- package fault.
placedFaults : (PackageError -> Bool) -> LoadError -> List (String, Diag)
placedFaults keep (LoadPackages errs notes) =
  flatMap
    (err =>
      let text = loadErrorMessage (LoadPackages [err] notes)
      match faultSites err
        [] =>
          map
            (manifest => (manifest, mkDiag SevError RPackageManifest text None))
            (faultManifests err)
        sites =>
          map
            ((manifest, line) => (
              manifest,
              mkDiag
                SevError
                RPackageManifest
                text
                (Some (Loc manifest line 0 line 0)),
            ))
            sites)
    (filter keep errs)
placedFaults _ _ = []

-- [placed], each diagnostic filed under its manifest on its own.
diagsByManifest : List (String, Diag) -> List (String, List Diag)
diagsByManifest = map ((manifest, p) => (manifest, [p]))

-- What the analysis of [text] in the place of the document at [placement] says of it
-- (`driver.errors_beside`).  [text] is not the document's: the sources and trees the
-- session keeps by file are read and not added to.
judgeDocument : PreludeInputs ->
  Placement ->
  List (String, String) ->
  Docs ->
  String ->
  <IO> List Diag
judgeDocument prelude placement opens docs text = match parseLocatedResult text
  Err _ => []
  Ok decls if anyImport decls =>
    let load = editorProjectLoad prelude placement opens docs
    let read = load.plRead
    let entry = load.plEntry
    judgeQuery
      (stdlibExportsReader (placedRoots prelude.pnStdlibDir placement))
      (checkQuery
        { load |
          plCache = Ref !load.plCache,
          plParseCache = Ref !load.plParseCache,
          plRead = path => if path == entry then Some text else read path,
        }
        prelude.pnStdlibDir)
  Ok decls => fst (singleDocumentDiagnostics prelude placement decls)

-- The single-document or project analysis of a freshly-edited buffer.  A
-- buffer that does not parse is its errors (`errorsBeside`) and its project's
-- package graph judgement.
export
analyzeDocument : PreludeInputs ->
  Placement ->
  String ->
  String ->
  List (String, String) ->
  Docs ->
  <IO> Analysis
analyzeDocument prelude placement uri text opens docs =
  let own = ds => [(OwnerDoc uri, [(placedName placement, ds)])]
  match parseCachedLocated projectParseCache text
    Err e =>
      let (project, atDoc) = graphJudgement prelude.pnStdlibDir placement text
      let judge other =
        if isEmpty atDoc then
          judgeDocument prelude placement opens docs other
        else
          []
      Analysis
        (project ++ own (errorsBeside judge "" text e ++ atDoc))
        omEmpty
        None
    Ok decls =>
      if anyImport decls then
        projectAnalysis prelude placement uri text opens docs
      else
        -- a one-module graph: the parse memo keeps this buffer's parse alone
        retainParsed projectParseCache [text]
        let (diags, driven) = singleDocumentDiagnostics prelude placement decls
        let kept = do
          report <- driven
          let docId = documentId prelude.pnStdlibDir placement
          if report.trPartial.paModule == fileDriveName docId then
            Some (KeptOne text (reportEnv docId report))
          else
            None
        let (project, atDoc) = graphJudgement prelude.pnStdlibDir placement text
        Analysis (project ++ own (diags ++ atDoc)) omEmpty kept

-- The judgement of the package graph of the project holding a document the
-- project path does not analyse, stated as the project path states the one its
-- load made (`graphStatements`), and the faults the document is given at the
-- start of its first line.  A document in no project has neither.
graphJudgement : String ->
  Placement ->
  String ->
  <IO> (List (Owner, List (String, List Diag)), List Diag)
graphJudgement _ (NoFile _) _ = ([], [])
graphJudgement stdlibDir (OnDisk rootFile derived) text =
  let dir = canonicalOrSelf (projectDirOf derived)
  let judged =
    judgeGraphFrom
      derived.dpHome
      (projectRootFrom derived)
      (targetSearchRootsOf derived stdlibDir)
      rootFile
  let atDoc = match judged.gjResult
    Ok _ => []
    Err fault =>
      let (_, _, d) = loadErrorDiag (Some stdlibDir) text rootFile fault
      atEntry rootFile False d
  (graphStatements dir judged, atDoc)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "check_json") ((mem "judgeQuery" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "DiagId" true) (mem "Severity" true) (mem "mkDiag" false) (mem "fileFront" false) (mem "InternalExterns" true) (mem "analyzeProjectKeyedSources" false) (mem "loadErrorDiag" false) (mem "withOverrideNotes" false) (mem "checkQuery" false))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true) (mem "loadErrorMessage" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "stdlibHolds" false))))
(DUse false (UseGroup ("driver" "parse_memo") ((mem "parseCachedLocated" false) (mem "retainParsed" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "GraphJudged" false) (mem "judgeGraphFrom" false))))
(DUse false (UseGroup ("driver" "override_notes") ((mem "overrideNotesOf" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRootsOf" false) (mem "projectDirOf" false) (mem "projectRootFrom" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageError" false) (mem "faultSites" false) (mem "faultManifests" false) (mem "rootDependent" false) (mem "graphPackages" false) (mem "rootPackageDir" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "fileDriveName" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "maximumBy" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "editorProjectLoad" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "Kept" true) (mem "projectParseCache" false) (mem "anyImport" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "reportEnv" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "documentId" false) (mem "Placement" true) (mem "placedName" false) (mem "placedTrust" false) (mem "placedRoots" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "Owner" true))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false))))
(DTypeSig false "singleDocumentDiagnostics" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "Option") (TyCon "TcReport"))))))))
(DFunDef false "singleDocumentDiagnostics" ((PVar "prelude") (PVar "placement") (PVar "decls")) (EBlock (DoLet false false (PVar "trust") (EApp (EApp (EVar "placedTrust") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement"))) (DoLet false false (PVar "ofStdlib") (EMatch (EVar "placement") (arm (PCon "OnDisk" (PVar "file") PWild) () (EApp (EApp (EVar "stdlibHolds") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "file"))) (arm (PCon "NoFile" PWild) () (EVar "False")))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileFront") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "documentId") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement"))) (EVar "ofStdlib")) (EIf (EFieldAccess (EVar "trust") "etTrusted") (EVar "InternalAllowed") (EVar "InternalGuarded"))) (EFieldAccess (EVar "trust") "etClass")) (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "decls"))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "prelude")) (EApp (EVar "placedName") (EVar "placement"))) (EFieldAccess (EVar "front") "foDriven")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (ETuple (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "judged")) (EApp (EApp (EVar "map") (ELam (PWild) (EFieldAccess (EVar "front") "foReport"))) (EFieldAccess (EVar "front") "foDriven"))))))
(DData Public "Analysis" () ((variant "Analysis" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Kept"))))) ())
(DTypeSig false "projectAnalysis" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Analysis")))))))))
(DFunDef false "projectAnalysis" ((PVar "prelude") (PVar "placement") (PVar "uri") (PVar "text") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "rootFile") (EApp (EVar "placedName") (EVar "placement"))) (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EVar "prelude")) (EVar "placement")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PVar "analysed") (EApp (EApp (EVar "analyzeProjectKeyedSources") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EFieldAccess (EVar "prelude") "pnStdlibDir")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "prelude")) (EFieldAccess (EVar "load") "plEntry")) (EFieldAccess (EVar "analysed") "saDrive")) (EFieldAccess (EVar "analysed") "saDiags"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EFieldAccess (EVar "load") "plEntry")) (ETuple (EVar "rootFile") (EApp (EVar "snd") (EVar "b"))) (EVar "b")))) (EVar "judged"))) (DoLet false false (PTuple (PVar "project") (PVar "files")) (EMatch (EVar "placement") (arm (PCon "OnDisk" PWild (PVar "derived")) () (EBlock (DoLet false false (PVar "projectDir") (EApp (EVar "projectDirOf") (EVar "derived"))) (DoLet false false (PVar "dependency") (EApp (EVar "dependencyPlacement") (EFieldAccess (EVar "analysed") "saJudged"))) (DoExpr (ETuple (EApp (EApp (EVar "graphStatements") (EApp (EVar "canonicalOrSelf") (EVar "projectDir"))) (EFieldAccess (EVar "analysed") "saJudged")) (EApp (EApp (EApp (EVar "withEntryFault") (EVar "rootFile")) (EVar "dependency")) (EVar "named")))))) (arm (PCon "NoFile" PWild) () (ETuple (EListLit) (EVar "named"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "analysed") "saKeyed")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PTuple (PVar "report") PWild) (PVar "graph")) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paModule") (EFieldAccess (EVar "graph") "giEntry")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KeptGraph") (EVar "text")) (EVar "graph")) (EFieldAccess (EVar "report") "trPartial"))) (EVar "None"))))))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EListLit (ETuple (EApp (EVar "OwnerDoc") (EVar "uri")) (EApp (EApp (EVar "notStatedBy") (EVar "project")) (EVar "files")))))) (EFieldAccess (EVar "analysed") "saSources")) (EVar "kept")))))
(DTypeSig false "notStatedBy" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "notStatedBy" ((PVar "project") (PVar "files")) (EBlock (DoLet false false (PVar "stated") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "snd") (EVar "b"))))) (EVar "project"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "b"))) (EVar "stated"))))) (EVar "files")))))
(DTypeSig false "withEntryFault" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "withEntryFault" ((PVar "entry") (PVar "dependency") (PVar "results")) (EMatch (EApp (EApp (EApp (EVar "packageFaults") (EVar "entry")) (EVar "dependency")) (EVar "results")) (arm (PList) () (EVar "results")) (arm (PVar "faults") () (EBinOp "++" (EVar "results") (EListLit (ETuple (EVar "entry") (EVar "faults")))))))
(DTypeSig false "packageFaults" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "packageFaults" ((PVar "entry") (PVar "dependency") (PVar "results")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EVar "entry")) (EListLit) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "atEntry") (EVar "entry")) (EApp (EVar "dependency") (EApp (EVar "fst") (EVar "b"))))) (EApp (EVar "snd") (EVar "b")))))) (EVar "results")))
(DTypeSig false "atEntry" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "atEntry" ((PVar "entry") PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RPackageManifest")) (PVar "msg") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "entry")) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))))
(DFunDef false "atEntry" ((PVar "entry") (PCon "True") (PCon "Diag" PWild (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RModuleLoad")) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "entry")) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))))
(DFunDef false "atEntry" (PWild PWild PWild) (EListLit))
(DTypeSig false "dependencyPlacement" (TyFun (TyCon "GraphJudged") (TyEffect ("IO") None (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "dependencyPlacement" ((PVar "judged")) (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Err" PWild) () (ELam (PWild) (EVar "False"))) (arm (PCon "Ok" (PTuple PWild (PVar "graph"))) () (EBlock (DoLet false false (PVar "root") (EApp (EVar "canonicalOrSelf") (EApp (EVar "rootPackageDir") (EVar "graph")))) (DoLet false false (PVar "dirs") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EVar "graphPackages") (EVar "graph")))) (DoExpr (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (DoLet false false (PVar "holding") (EApp (EApp (EVar "filter") (ELam ((PVar "dir")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "canon")))) (EVar "dirs"))) (DoExpr (EMatch (EApp (EApp (EVar "maximumBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "stringLength") (EVar "a"))) (EApp (EVar "stringLength") (EVar "b"))))) (EVar "holding")) (arm (PCon "Some" (PVar "dir")) () (EBinOp "/=" (EVar "dir") (EVar "root"))) (arm (PCon "None") () (EVar "False")))))))))))
(DTypeSig false "graphStatements" (TyFun (TyCon "String") (TyFun (TyCon "GraphJudged") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))))
(DFunDef false "graphStatements" ((PVar "dir") (PVar "judged")) (EBlock (DoLet false false (PVar "reading") (EFieldAccess (EVar "judged") "gjReading")) (DoLet false false (PVar "read") (EApp (EApp (EVar "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EListLit)))) (EFieldAccess (EVar "reading") "grManifests"))) (DoLet false false (PVar "rootOnly") (ELam ((PVar "err")) (EApp (EApp (EVar "elem") (EVar "err")) (EFieldAccess (EVar "reading") "grRootFaults")))) (DoLet false false (PTuple (PVar "notes") (PVar "placed")) (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Ok" (PTuple PWild (PVar "graph"))) () (ETuple (EApp (EApp (EVar "withOverrideNotes") (EApp (EVar "overrideNotesOf") (EVar "graph"))) (EVar "read")) (ELam (PWild) (EListLit)))) (arm (PCon "Err" (PVar "fault")) () (ETuple (EVar "read") (ELam ((PVar "keep")) (EApp (EVar "diagsByManifest") (EApp (EApp (EVar "placedFaults") (EVar "keep")) (EVar "fault")))))))) (DoLet false false (PVar "anyReader") (ELam ((PVar "err")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "rootOnly") (EVar "err")) (EApp (EVar "rootDependent") (EVar "err")))))) (DoExpr (EListLit (ETuple (EApp (EVar "OwnerProject") (EVar "dir")) (EBinOp "++" (EVar "read") (EApp (EVar "placed") (EVar "anyReader")))) (ETuple (EApp (EVar "OwnerRootGraph") (EVar "dir")) (EBinOp "++" (EVar "notes") (EApp (EVar "placed") (EVar "rootDependent")))) (ETuple (EApp (EVar "OwnerRootKeys") (EVar "dir")) (EBinOp "++" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "read")) (EApp (EVar "placed") (EVar "rootOnly"))))))))
(DTypeSig false "placedFaults" (TyFun (TyFun (TyCon "PackageError") (TyCon "Bool")) (TyFun (TyCon "LoadError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "placedFaults" ((PVar "keep") (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "loadErrorMessage") (EApp (EApp (EVar "LoadPackages") (EListLit (EVar "err"))) (EVar "notes")))) (DoExpr (EMatch (EApp (EVar "faultSites") (EVar "err")) (arm (PList) () (EApp (EApp (EVar "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "text")) (EVar "None"))))) (EApp (EVar "faultManifests") (EVar "err")))) (arm (PVar "sites") () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "manifest") (PVar "line"))) (ETuple (EVar "manifest") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "manifest")) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0)))))))) (EVar "sites")))))))) (EApp (EApp (EVar "filter") (EVar "keep")) (EVar "errs"))))
(DFunDef false "placedFaults" (PWild PWild) (EListLit))
(DTypeSig false "diagsByManifest" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "diagsByManifest" () (EApp (EVar "map") (ELam ((PTuple (PVar "manifest") (PVar "p"))) (ETuple (EVar "manifest") (EListLit (EVar "p"))))))
(DTypeSig false "judgeDocument" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "judgeDocument" ((PVar "prelude") (PVar "placement") (PVar "opens") (PVar "docs") (PVar "text")) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EVar "prelude")) (EVar "placement")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PVar "read") (EFieldAccess (EVar "load") "plRead")) (DoLet false false (PVar "entry") (EFieldAccess (EVar "load") "plEntry")) (DoExpr (EApp (EApp (EVar "judgeQuery") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "checkQuery") (ERecordUpdate (EVar "load") ((fa "plCache" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "load") "plCache")))) (fa "plParseCache" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "load") "plParseCache")))) (fa "plRead" (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "entry")) (EApp (EVar "Some") (EVar "text")) (EApp (EVar "read") (EVar "path")))))))) (EFieldAccess (EVar "prelude") "pnStdlibDir")))))) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "fst") (EApp (EApp (EApp (EVar "singleDocumentDiagnostics") (EVar "prelude")) (EVar "placement")) (EVar "decls"))))))
(DTypeSig true "analyzeDocument" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Analysis")))))))))
(DFunDef false "analyzeDocument" ((PVar "prelude") (PVar "placement") (PVar "uri") (PVar "text") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "own") (ELam ((PVar "ds")) (EListLit (ETuple (EApp (EVar "OwnerDoc") (EVar "uri")) (EListLit (ETuple (EApp (EVar "placedName") (EVar "placement")) (EVar "ds"))))))) (DoExpr (EMatch (EApp (EApp (EVar "parseCachedLocated") (EVar "projectParseCache")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")) (EVar "text"))) (DoLet false true (PVar "judge") (ELam ((PVar "other")) (EIf (EApp (EVar "isEmpty") (EVar "atDoc")) (EApp (EApp (EApp (EApp (EApp (EVar "judgeDocument") (EVar "prelude")) (EVar "placement")) (EVar "opens")) (EVar "docs")) (EVar "other")) (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EVar "judge")) (ELit (LString ""))) (EVar "text")) (EVar "e")) (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "None"))))) (arm (PCon "Ok" (PVar "decls")) () (EIf (EApp (EVar "anyImport") (EVar "decls")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectAnalysis") (EVar "prelude")) (EVar "placement")) (EVar "uri")) (EVar "text")) (EVar "opens")) (EVar "docs")) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EListLit (EVar "text")))) (DoLet false false (PTuple (PVar "diags") (PVar "driven")) (EApp (EApp (EApp (EVar "singleDocumentDiagnostics") (EVar "prelude")) (EVar "placement")) (EVar "decls"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EVar "driven")) (ELam ((PVar "report")) (ELet false (PVar "docId") (EApp (EApp (EVar "documentId") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paModule") (EApp (EVar "fileDriveName") (EVar "docId"))) (EApp (EVar "Some") (EApp (EApp (EVar "KeptOne") (EVar "text")) (EApp (EApp (EVar "reportEnv") (EVar "docId")) (EVar "report")))) (EVar "None")))))) (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")) (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "++" (EVar "diags") (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "kept"))))))))))
(DTypeSig false "graphJudgement" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "graphJudgement" (PWild (PCon "NoFile" PWild) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "graphJudgement" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "rootFile") (PVar "derived")) (PVar "text")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "canonicalOrSelf") (EApp (EVar "projectDirOf") (EVar "derived")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EFieldAccess (EVar "derived") "dpHome")) (EApp (EVar "projectRootFrom") (EVar "derived"))) (EApp (EApp (EVar "targetSearchRootsOf") (EVar "derived")) (EVar "stdlibDir"))) (EVar "rootFile"))) (DoLet false false (PVar "atDoc") (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Ok" PWild) () (EListLit)) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoLet false false (PTuple PWild PWild (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "text")) (EVar "rootFile")) (EVar "fault"))) (DoExpr (EApp (EApp (EApp (EVar "atEntry") (EVar "rootFile")) (EVar "False")) (EVar "d"))))))) (DoExpr (ETuple (EApp (EApp (EVar "graphStatements") (EVar "dir")) (EVar "judged")) (EVar "atDoc")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "check_json") ((mem "judgeQuery" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "DiagId" true) (mem "Severity" true) (mem "mkDiag" false) (mem "fileFront" false) (mem "InternalExterns" true) (mem "analyzeProjectKeyedSources" false) (mem "loadErrorDiag" false) (mem "withOverrideNotes" false) (mem "checkQuery" false))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true) (mem "loadErrorMessage" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "stdlibHolds" false))))
(DUse false (UseGroup ("driver" "parse_memo") ((mem "parseCachedLocated" false) (mem "retainParsed" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "GraphJudged" false) (mem "judgeGraphFrom" false))))
(DUse false (UseGroup ("driver" "override_notes") ((mem "overrideNotesOf" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRootsOf" false) (mem "projectDirOf" false) (mem "projectRootFrom" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageError" false) (mem "faultSites" false) (mem "faultManifests" false) (mem "rootDependent" false) (mem "graphPackages" false) (mem "rootPackageDir" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "fileDriveName" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "maximumBy" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "editorProjectLoad" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "Kept" true) (mem "projectParseCache" false) (mem "anyImport" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "reportEnv" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "documentId" false) (mem "Placement" true) (mem "placedName" false) (mem "placedTrust" false) (mem "placedRoots" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "Owner" true))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false))))
(DTypeSig false "singleDocumentDiagnostics" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "Option") (TyCon "TcReport"))))))))
(DFunDef false "singleDocumentDiagnostics" ((PVar "prelude") (PVar "placement") (PVar "decls")) (EBlock (DoLet false false (PVar "trust") (EApp (EApp (EVar "placedTrust") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement"))) (DoLet false false (PVar "ofStdlib") (EMatch (EVar "placement") (arm (PCon "OnDisk" (PVar "file") PWild) () (EApp (EApp (EVar "stdlibHolds") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "file"))) (arm (PCon "NoFile" PWild) () (EVar "False")))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileFront") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "documentId") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement"))) (EVar "ofStdlib")) (EIf (EFieldAccess (EVar "trust") "etTrusted") (EVar "InternalAllowed") (EVar "InternalGuarded"))) (EFieldAccess (EVar "trust") "etClass")) (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "decls"))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "prelude")) (EApp (EVar "placedName") (EVar "placement"))) (EFieldAccess (EVar "front") "foDriven")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (ETuple (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "judged")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EFieldAccess (EVar "front") "foReport"))) (EFieldAccess (EVar "front") "foDriven"))))))
(DData Public "Analysis" () ((variant "Analysis" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Kept"))))) ())
(DTypeSig false "projectAnalysis" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Analysis")))))))))
(DFunDef false "projectAnalysis" ((PVar "prelude") (PVar "placement") (PVar "uri") (PVar "text") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "rootFile") (EApp (EVar "placedName") (EVar "placement"))) (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EVar "prelude")) (EVar "placement")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PVar "analysed") (EApp (EApp (EVar "analyzeProjectKeyedSources") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EFieldAccess (EVar "prelude") "pnStdlibDir")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "prelude")) (EFieldAccess (EVar "load") "plEntry")) (EFieldAccess (EVar "analysed") "saDrive")) (EFieldAccess (EVar "analysed") "saDiags"))) (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EFieldAccess (EVar "load") "plEntry")) (ETuple (EVar "rootFile") (EApp (EVar "snd") (EVar "b"))) (EVar "b")))) (EVar "judged"))) (DoLet false false (PTuple (PVar "project") (PVar "files")) (EMatch (EVar "placement") (arm (PCon "OnDisk" PWild (PVar "derived")) () (EBlock (DoLet false false (PVar "projectDir") (EApp (EVar "projectDirOf") (EVar "derived"))) (DoLet false false (PVar "dependency") (EApp (EVar "dependencyPlacement") (EFieldAccess (EVar "analysed") "saJudged"))) (DoExpr (ETuple (EApp (EApp (EVar "graphStatements") (EApp (EVar "canonicalOrSelf") (EVar "projectDir"))) (EFieldAccess (EVar "analysed") "saJudged")) (EApp (EApp (EApp (EVar "withEntryFault") (EVar "rootFile")) (EVar "dependency")) (EVar "named")))))) (arm (PCon "NoFile" PWild) () (ETuple (EListLit) (EVar "named"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "analysed") "saKeyed")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PTuple (PVar "report") PWild) (PVar "graph")) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paModule") (EFieldAccess (EVar "graph") "giEntry")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KeptGraph") (EVar "text")) (EVar "graph")) (EFieldAccess (EVar "report") "trPartial"))) (EVar "None"))))))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EListLit (ETuple (EApp (EVar "OwnerDoc") (EVar "uri")) (EApp (EApp (EVar "notStatedBy") (EVar "project")) (EVar "files")))))) (EFieldAccess (EVar "analysed") "saSources")) (EVar "kept")))))
(DTypeSig false "notStatedBy" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "notStatedBy" ((PVar "project") (PVar "files")) (EBlock (DoLet false false (PVar "stated") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "snd") (EVar "b"))))) (EVar "project"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "b"))) (EVar "stated"))))) (EVar "files")))))
(DTypeSig false "withEntryFault" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "withEntryFault" ((PVar "entry") (PVar "dependency") (PVar "results")) (EMatch (EApp (EApp (EApp (EVar "packageFaults") (EVar "entry")) (EVar "dependency")) (EVar "results")) (arm (PList) () (EVar "results")) (arm (PVar "faults") () (EBinOp "++" (EVar "results") (EListLit (ETuple (EVar "entry") (EVar "faults")))))))
(DTypeSig false "packageFaults" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "packageFaults" ((PVar "entry") (PVar "dependency") (PVar "results")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EVar "entry")) (EListLit) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "atEntry") (EVar "entry")) (EApp (EVar "dependency") (EApp (EVar "fst") (EVar "b"))))) (EApp (EVar "snd") (EVar "b")))))) (EVar "results")))
(DTypeSig false "atEntry" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "atEntry" ((PVar "entry") PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RPackageManifest")) (PVar "msg") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "entry")) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))))
(DFunDef false "atEntry" ((PVar "entry") (PCon "True") (PCon "Diag" PWild (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RModuleLoad")) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "entry")) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))))
(DFunDef false "atEntry" (PWild PWild PWild) (EListLit))
(DTypeSig false "dependencyPlacement" (TyFun (TyCon "GraphJudged") (TyEffect ("IO") None (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "dependencyPlacement" ((PVar "judged")) (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Err" PWild) () (ELam (PWild) (EVar "False"))) (arm (PCon "Ok" (PTuple PWild (PVar "graph"))) () (EBlock (DoLet false false (PVar "root") (EApp (EVar "canonicalOrSelf") (EApp (EVar "rootPackageDir") (EVar "graph")))) (DoLet false false (PVar "dirs") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EVar "graphPackages") (EVar "graph")))) (DoExpr (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (DoLet false false (PVar "holding") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "dir")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "canon")))) (EVar "dirs"))) (DoExpr (EMatch (EApp (EApp (EVar "maximumBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "stringLength") (EVar "a"))) (EApp (EVar "stringLength") (EVar "b"))))) (EVar "holding")) (arm (PCon "Some" (PVar "dir")) () (EBinOp "/=" (EVar "dir") (EVar "root"))) (arm (PCon "None") () (EVar "False")))))))))))
(DTypeSig false "graphStatements" (TyFun (TyCon "String") (TyFun (TyCon "GraphJudged") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))))
(DFunDef false "graphStatements" ((PVar "dir") (PVar "judged")) (EBlock (DoLet false false (PVar "reading") (EFieldAccess (EVar "judged") "gjReading")) (DoLet false false (PVar "read") (EApp (EApp (EMethodRef "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EListLit)))) (EFieldAccess (EVar "reading") "grManifests"))) (DoLet false false (PVar "rootOnly") (ELam ((PVar "err")) (EApp (EApp (EDictApp "elem") (EVar "err")) (EFieldAccess (EVar "reading") "grRootFaults")))) (DoLet false false (PTuple (PVar "notes") (PVar "placed")) (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Ok" (PTuple PWild (PVar "graph"))) () (ETuple (EApp (EApp (EVar "withOverrideNotes") (EApp (EVar "overrideNotesOf") (EVar "graph"))) (EVar "read")) (ELam (PWild) (EListLit)))) (arm (PCon "Err" (PVar "fault")) () (ETuple (EVar "read") (ELam ((PVar "keep")) (EApp (EVar "diagsByManifest") (EApp (EApp (EVar "placedFaults") (EVar "keep")) (EVar "fault")))))))) (DoLet false false (PVar "anyReader") (ELam ((PVar "err")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "rootOnly") (EVar "err")) (EApp (EVar "rootDependent") (EVar "err")))))) (DoExpr (EListLit (ETuple (EApp (EVar "OwnerProject") (EVar "dir")) (EBinOp "++" (EVar "read") (EApp (EVar "placed") (EVar "anyReader")))) (ETuple (EApp (EVar "OwnerRootGraph") (EVar "dir")) (EBinOp "++" (EVar "notes") (EApp (EVar "placed") (EVar "rootDependent")))) (ETuple (EApp (EVar "OwnerRootKeys") (EVar "dir")) (EBinOp "++" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "read")) (EApp (EVar "placed") (EVar "rootOnly"))))))))
(DTypeSig false "placedFaults" (TyFun (TyFun (TyCon "PackageError") (TyCon "Bool")) (TyFun (TyCon "LoadError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "placedFaults" ((PVar "keep") (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "loadErrorMessage") (EApp (EApp (EVar "LoadPackages") (EListLit (EVar "err"))) (EVar "notes")))) (DoExpr (EMatch (EApp (EVar "faultSites") (EVar "err")) (arm (PList) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "text")) (EVar "None"))))) (EApp (EVar "faultManifests") (EVar "err")))) (arm (PVar "sites") () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "manifest") (PVar "line"))) (ETuple (EVar "manifest") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "manifest")) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0)))))))) (EVar "sites")))))))) (EApp (EApp (EMethodRef "filter") (EVar "keep")) (EVar "errs"))))
(DFunDef false "placedFaults" (PWild PWild) (EListLit))
(DTypeSig false "diagsByManifest" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "diagsByManifest" () (EApp (EMethodRef "map") (ELam ((PTuple (PVar "manifest") (PVar "p"))) (ETuple (EVar "manifest") (EListLit (EVar "p"))))))
(DTypeSig false "judgeDocument" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "judgeDocument" ((PVar "prelude") (PVar "placement") (PVar "opens") (PVar "docs") (PVar "text")) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EVar "prelude")) (EVar "placement")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PVar "read") (EFieldAccess (EVar "load") "plRead")) (DoLet false false (PVar "entry") (EFieldAccess (EVar "load") "plEntry")) (DoExpr (EApp (EApp (EVar "judgeQuery") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "checkQuery") (ERecordUpdate (EVar "load") ((fa "plCache" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "load") "plCache")))) (fa "plParseCache" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "load") "plParseCache")))) (fa "plRead" (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "entry")) (EApp (EVar "Some") (EVar "text")) (EApp (EVar "read") (EVar "path")))))))) (EFieldAccess (EVar "prelude") "pnStdlibDir")))))) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "fst") (EApp (EApp (EApp (EVar "singleDocumentDiagnostics") (EVar "prelude")) (EVar "placement")) (EVar "decls"))))))
(DTypeSig true "analyzeDocument" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Analysis")))))))))
(DFunDef false "analyzeDocument" ((PVar "prelude") (PVar "placement") (PVar "uri") (PVar "text") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "own") (ELam ((PVar "ds")) (EListLit (ETuple (EApp (EVar "OwnerDoc") (EVar "uri")) (EListLit (ETuple (EApp (EVar "placedName") (EVar "placement")) (EVar "ds"))))))) (DoExpr (EMatch (EApp (EApp (EVar "parseCachedLocated") (EVar "projectParseCache")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")) (EVar "text"))) (DoLet false true (PVar "judge") (ELam ((PVar "other")) (EIf (EApp (EMethodRef "isEmpty") (EVar "atDoc")) (EApp (EApp (EApp (EApp (EApp (EVar "judgeDocument") (EVar "prelude")) (EVar "placement")) (EVar "opens")) (EVar "docs")) (EVar "other")) (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EVar "judge")) (ELit (LString ""))) (EVar "text")) (EVar "e")) (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "None"))))) (arm (PCon "Ok" (PVar "decls")) () (EIf (EApp (EVar "anyImport") (EVar "decls")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectAnalysis") (EVar "prelude")) (EVar "placement")) (EVar "uri")) (EVar "text")) (EVar "opens")) (EVar "docs")) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EListLit (EVar "text")))) (DoLet false false (PTuple (PVar "diags") (PVar "driven")) (EApp (EApp (EApp (EVar "singleDocumentDiagnostics") (EVar "prelude")) (EVar "placement")) (EVar "decls"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EVar "driven")) (ELam ((PVar "report")) (ELet false (PVar "docId") (EApp (EApp (EVar "documentId") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paModule") (EApp (EVar "fileDriveName") (EVar "docId"))) (EApp (EVar "Some") (EApp (EApp (EVar "KeptOne") (EVar "text")) (EApp (EApp (EVar "reportEnv") (EVar "docId")) (EVar "report")))) (EVar "None")))))) (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement")) (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "++" (EVar "diags") (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "kept"))))))))))
(DTypeSig false "graphJudgement" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "graphJudgement" (PWild (PCon "NoFile" PWild) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "graphJudgement" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "rootFile") (PVar "derived")) (PVar "text")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "canonicalOrSelf") (EApp (EVar "projectDirOf") (EVar "derived")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EFieldAccess (EVar "derived") "dpHome")) (EApp (EVar "projectRootFrom") (EVar "derived"))) (EApp (EApp (EVar "targetSearchRootsOf") (EVar "derived")) (EVar "stdlibDir"))) (EVar "rootFile"))) (DoLet false false (PVar "atDoc") (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Ok" PWild) () (EListLit)) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoLet false false (PTuple PWild PWild (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "text")) (EVar "rootFile")) (EVar "fault"))) (DoExpr (EApp (EApp (EApp (EVar "atEntry") (EVar "rootFile")) (EVar "False")) (EVar "d"))))))) (DoExpr (ETuple (EApp (EApp (EVar "graphStatements") (EVar "dir")) (EVar "judged")) (EVar "atDoc")))))
