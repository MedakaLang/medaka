# META
source_lines=382
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/check_json.mdk — `check` as a JSON report, from a file or from a text, for
-- `medaka check --json` and the MCP server.

import types.tc_types.{TraceSink}
import types.tc_drive.{DriveInputs(..)}
import driver.interface_files.{PreludeInputs(..)}
import driver.stage_diags.{overrideDiag}
import driver.diagnostics.{
  CheckDrive(..), ChainSteps(..), keyedLoad, checkDriveReport, noStoredModules,
  FrontPolicy(..), ServedFront(..), FrontInput(..), FrontOutput(..), frontEnd,
  loadErrorDiag, judgeInProject, ProjectQuery(..), freshLoad, checkQuery,
  analyzeProjectResolved, chainKeyOf, TextJudge, frontProgramOf
}
import driver.stdlib_exports.{stdlibExportsReader}
import driver.diag_text.{readFileSafe}
import driver.diag_json.{cjAllToJson, cjFoldIntoFile}
import driver.diag_report.{readDiagSrc, relDiagPath, relFileDiags}
import driver.main_shape.{mainShapeWarnings}
import driver.diagnostic_value.{
  anyErrorIn, FileDiags(..), Diag(..), DiagId(..), diagIsError
}
import support.diag_codes.{DiagCode(..)}
import driver.errors_beside.{errorsBeside}
import types.serve_policy.{ServedLibraries(..), noServedLibraries}
import frontend.ast.{Decl(..), Loc(..)}
import frontend.parser.{
  parseLocated, parseLocatedResult, parseResult, ParseError
}
import list.{last}
import types.typecheck.{driveInputsFor}
import types.target_profile.{selectedProfile}
import driver.load_error.{LoadError(..)}
import driver.load_records.{LoadedDecls(..), idAndDecls}
import driver.loader.{ModuleParser, loadProgramFilesUsing}
import driver.override_notes.{OverrideNote(..)}
import driver.entry_file.{textEntry, entryDirectory}
import driver.module_trust.{projectTrust, stdlibOwnership}
import driver.search_roots.{targetSearchRoots, findProjectRootOrSelf}
import driver.missing_module.{
  availableModulesText, importWritten, missingModuleHelp
}
import driver.test_siblings.{siblingPairsOf}
import support.path.{dirOf}
import support.util.{lookupAssoc, anyList}
import backend.llvm_symbols as LlvmSymbols

-- ── check → structured-diagnostics JSON ─────────────────────────────────────
-- What `medaka check --json` prints, and what the medaka_check tool of
-- `medaka mcp` answers from.

-- The envelope of a file that does not parse, with the errors' typed edits.
cjParseErrJson : TextJudge -> String -> String -> ParseError -> <IO> String
cjParseErrJson judge target src e = cjAllToJson [
  FileDiags {
    path = target,
    source = src,
    diags = errorsBeside (judge target) target src e,
  },
]

-- A `check --json` envelope, before it is serialized.  Nearly every shape is
-- the ordinary per-file diagnostics `cjAllToJson` renders, and
-- `CjParts` also carries the ENTRY's path key — the value a caller needs to
-- fold diagnostics of its own into the right file's bucket, since the
-- multi-module arm relativizes paths.  The located parse-error envelope is
-- rendered as a complete envelope and always travels with
-- `hasErr = True`, which is why no caller has to fold into it.
public export data CheckJson =
  | CjRendered String
  | CjParts String (List FileDiags)

export
ppCheckJson : CheckJson -> String
ppCheckJson (CjRendered json) = json
ppCheckJson (CjParts _ files) = cjAllToJson files

-- The single-module envelope over a module's whole diagnostic list: the
-- main-shape warning joins it only on a clean program.  `decls` are the
-- entry's located decls, read after the drive that judged `main`.
export
cjSingleParts : String -> String -> List Decl -> List Diag -> (CheckJson, Bool)
cjSingleParts target src decls diags =
  let hasErr = anyList diagIsError diags
  let mainWarns = if hasErr then [] else mainShapeWarnings [] [] [] decls
  (
    CjParts target [
      FileDiags { path = target, source = src, diags = diags ++ mainWarns },
    ],
    hasErr,
  )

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

-- The same check before it is rendered (`CheckJson`), with the drive's outputs, by
-- which `medaka check --json` puts the target refusal in the same envelope.
-- [files] reads the sources.
export
checkJsonFileParts : CheckFiles ->
  Bool ->
  PreludeInputs ->
  String ->
  <IO> (CheckJson, Bool, Option CheckDrive)
checkJsonFileParts files allowInternal prelude target =
  let stdlibDir = prelude.pnStdlibDir
  let src = match files.cfRead target
    Some held => held
    None => readFileSafe target
  let roots = targetSearchRoots stdlibDir target
  match loadProgramFilesUsing files.cfParse files.cfRead target roots
    Err le =>
      let judge = judgeFile files allowInternal prelude
      (cjLoadFailure judge target src stdlibDir le, True, None)
    Ok (modsWithPath, notes) =>
      let front = checkedFront
        files
        allowInternal
        prelude
        target
        modsWithPath
        (served headed => DriveUnblockedServed
          (chainKeyOf target roots)
          NoSteps
          ServedFront {
            sfServed = served,
            sfHeaded = headed,
            sfFull = _ => frontProgramOf modsWithPath [],
          })
      let (cj, hasErr) = match modsWithPath
        [LoadedDecls { decls, ... }] =>
          cjSingleParts target src decls (flatMap snd front.foDiags)
        _ =>
          cjGraphParts
            target
            stdlibDir
            (map idAndDecls modsWithPath)
            front.foDiags
      (cjWithOverrideNotes notes cj, hasErr, front.foDriven)

-- What the check of [files] says of a text in the place of a file (`TextJudge`).  A
-- text whose names do not all resolve is not driven.
export
judgeFile : CheckFiles -> Bool -> PreludeInputs -> TextJudge
judgeFile files allowInternal prelude target text =
  let stdlibDir = prelude.pnStdlibDir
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
        prelude
        target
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
entryBucket : LoadedDecls -> List (String, List Diag) -> List Diag
entryBucket entry buckets = optionOr [] (lookupAssoc entry.path buckets)

-- The front end of `check --json` over the loaded program [modsWithPath], under the
-- policy [policyOf] makes of the modules served from files and whether they are held
-- as their heads.
checkedFront : CheckFiles ->
  Bool ->
  PreludeInputs ->
  String ->
  List LoadedDecls ->
  (ServedLibraries -> Bool -> FrontPolicy) ->
  <IO> FrontOutput CheckDrive
checkedFront files allowInternal prelude target modsWithPath policyOf =
  let stdlibDir = prelude.pnStdlibDir
  let roots = targetSearchRoots stdlibDir target
  let mods = map idAndDecls modsWithPath
  -- One trust set guards every module count, as in the human report.
  let (trusted, classes) = projectTrust target roots stdlibDir mods
  -- Who may stamp an FFI declaration: by the stdlib's root alone, where `trusted`
  -- also follows `--allow-internal` (`stdlibOwnedMods` in loader.mdk).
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
    fiRuntimeSrc = prelude.pnRuntimeSrc,
    fiCoreSrc = prelude.pnCoreSrc,
    fiPolicy = policyOf served (isSome headed),
    fiProgram = frontProgramOf loaded unmemoed,
  }

-- A text with no file checked as `check` checks a file whose imports resolve
-- over the stdlib alone: the load has no directory (`textEntry`), so a module of
-- the working directory is unknown and no manifest is read.  The answer keeps
-- `textEntry` as its `file`.
export
checkJsonText : PreludeInputs -> String -> <IO> (CheckJson, Bool)
checkJsonText prelude src =
  let stdlibDir = prelude.pnStdlibDir
  let load =
    freshLoad
      (path => if path == textEntry then Some src else None)
      textEntry
      -- Never `[]`: a load with no root would read `./medaka.toml`.
      [stdlibDir]
      prelude.pnRuntimeSrc
      prelude.pnCoreSrc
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
      [LoadedDecls { decls, ... }] =>
        cjSingleParts textEntry src decls (flatMap snd analysis.paDiags)
      _ =>
        cjGraphParts
          textEntry
          stdlibDir
          (map idAndDecls modsWithPath)
          analysis.paDiags

-- [cj] with the notes of the replaced requirements added, each to the entry of
-- its manifest.  A rendered envelope is a load failure, which has no notes.
export
cjWithOverrideNotes : List OverrideNote -> CheckJson -> CheckJson
cjWithOverrideNotes notes (CjParts key files) =
  CjParts key (fold (acc n => addNote n acc) files notes)
cjWithOverrideNotes _ cj = cj

addNote : OverrideNote -> List FileDiags -> List FileDiags
addNote n files =
  if anyList (file => file.path == n.onFile) files then
    cjFoldIntoFile n.onFile [overrideDiag n] files
  else
    files
      ++ [FileDiags { path = n.onFile, source = "", diags = [overrideDiag n] }]

-- The notes on stderr, each as the line it is.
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

-- The envelope of a loaded graph from its files' diagnostics, with paths relative
-- to the install root.  On a program with no error the main-shape warning joins it,
-- read off the entry, which is the last loaded module; the drive that produced
-- `results` must have run.
export
cjGraphParts : String ->
  String ->
  List (String, List Decl) ->
  List (String, List Diag) ->
  <IO> (CheckJson, Bool)
cjGraphParts target stdlibDir mods results =
  let hasErr = anyErrorIn results
  let mainWarns = match (hasErr, map snd (last mods))
    (False, Some edecls) => mainShapeWarnings [] [] [] edecls
    _ => []
  let files = map readDiagSrc results
  let root = dirOf stdlibDir
  let relFiles = map (relFileDiags root) files
  let entryKey = relDiagPath root target
  (CjParts entryKey (cjFoldIntoFile entryKey mainWarns relFiles), hasErr)

-- The envelope of a failed load, for an entry that parses.  A parse error of an
-- imported module is under that module's file and rendered against its source.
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
  (
    CjParts target [
      FileDiags {
        path = file,
        source = fsrc,
        diags = [withModulesHelp stdlibDir le d],
      },
    ],
    True,
  )

-- [d], the diagnostic of the load fault [le], as a `--json` envelope carries it:
-- an unknown module's has the available modules as its `help`.
export
withModulesHelp : String -> LoadError -> Diag -> <IO> Diag
withModulesHelp stdlibDir (LoadUnknownModule mid importer site) (Diag sev (Coded RModuleLoad) msg loc None fix others) =
  let projectRoot = map findProjectRootOrSelf (entryDirectory importer)
  let written =
    option mid ((src, _) => importWritten mid (parseLocated src)) site
  let here = entryDirectory importer
  let near = missingModuleHelp projectRoot here (Some stdlibDir) mid written
  let help = match near
    Some help => Some help
    None => match availableModulesText stdlibDir
      "" => None
      txt => Some txt
  Diag sev (Coded RModuleLoad) msg loc help fix others
withModulesHelp _ _ d = d
# DESUGAR
(DUse false (UseGroup ("types" "tc_types") ((mem "TraceSink" false))))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "overrideDiag" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "CheckDrive" true) (mem "ChainSteps" true) (mem "keyedLoad" false) (mem "checkDriveReport" false) (mem "noStoredModules" false) (mem "FrontPolicy" true) (mem "ServedFront" true) (mem "FrontInput" true) (mem "FrontOutput" true) (mem "frontEnd" false) (mem "loadErrorDiag" false) (mem "judgeInProject" false) (mem "ProjectQuery" true) (mem "freshLoad" false) (mem "checkQuery" false) (mem "analyzeProjectResolved" false) (mem "chainKeyOf" false) (mem "TextJudge" false) (mem "frontProgramOf" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "readFileSafe" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false) (mem "cjFoldIntoFile" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "readDiagSrc" false) (mem "relDiagPath" false) (mem "relFileDiags" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "anyErrorIn" false) (mem "FileDiags" true) (mem "Diag" true) (mem "DiagId" true) (mem "diagIsError" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" true) (mem "noServedLibraries" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocated" false) (mem "parseLocatedResult" false) (mem "parseResult" false) (mem "ParseError" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "ModuleParser" false) (mem "loadProgramFilesUsing" false))))
(DUse false (UseGroup ("driver" "override_notes") ((mem "OverrideNote" true))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "textEntry" false) (mem "entryDirectory" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "projectTrust" false) (mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false) (mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("driver" "missing_module") ((mem "availableModulesText" false) (mem "importWritten" false) (mem "missingModuleHelp" false))))
(DUse false (UseGroup ("driver" "test_siblings") ((mem "siblingPairsOf" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false) (mem "anyList" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig false "cjParseErrJson" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "cjParseErrJson" ((PVar "judge") (PVar "target") (PVar "src") (PVar "e")) (EApp (EVar "cjAllToJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (EVar "src")) (fa "diags" (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EApp (EVar "judge") (EVar "target"))) (EVar "target")) (EVar "src")) (EVar "e"))))))))
(DData Public "CheckJson" () ((variant "CjRendered" (ConPos (TyCon "String"))) (variant "CjParts" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "FileDiags"))))) ())
(DTypeSig true "ppCheckJson" (TyFun (TyCon "CheckJson") (TyCon "String")))
(DFunDef false "ppCheckJson" ((PCon "CjRendered" (PVar "json"))) (EVar "json"))
(DFunDef false "ppCheckJson" ((PCon "CjParts" PWild (PVar "files"))) (EApp (EVar "cjAllToJson") (EVar "files")))
(DTypeSig true "cjSingleParts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyTuple (TyCon "CheckJson") (TyCon "Bool")))))))
(DFunDef false "cjSingleParts" ((PVar "target") (PVar "src") (PVar "decls") (PVar "diags")) (EBlock (DoLet false false (PVar "hasErr") (EApp (EApp (EVar "anyList") (EVar "diagIsError")) (EVar "diags"))) (DoLet false false (PVar "mainWarns") (EIf (EVar "hasErr") (EListLit) (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls")))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "target")) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (EVar "src")) (fa "diags" (EBinOp "++" (EVar "diags") (EVar "mainWarns"))))))) (EVar "hasErr")))))
(DData Public "CheckFiles" () ((variant "CheckFiles" (ConNamed (field "cfParse" (TyCon "ModuleParser")) (field "cfRead" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "cfSeed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "ServedLibraries"))))) (field "cfHeads" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))) (field "cfTrace" (TyApp (TyCon "Option") (TyCon "TraceSink")))))) ())
(DTypeSig true "sourceCheckFiles" (TyCon "CheckFiles"))
(DFunDef false "sourceCheckFiles" () (ERecordCreate "CheckFiles" ((fa "cfParse" (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (ELam (PWild PWild) (EVar "noServedLibraries"))) (fa "cfHeads" (ELam (PWild PWild PWild) (EVar "None"))) (fa "cfTrace" (EVar "None")))))
(DTypeSig true "checkJsonFileParts" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "CheckDrive")))))))))
(DFunDef false "checkJsonFileParts" ((PVar "files") (PVar "allowInternal") (PVar "prelude") (PVar "target")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (DoLet false false (PVar "src") (EMatch (EApp (EFieldAccess (EVar "files") "cfRead") (EVar "target")) (arm (PCon "Some" (PVar "held")) () (EVar "held")) (arm (PCon "None") () (EApp (EVar "readFileSafe") (EVar "target"))))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EFieldAccess (EVar "files") "cfParse")) (EFieldAccess (EVar "files") "cfRead")) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "le")) () (EBlock (DoLet false false (PVar "judge") (EApp (EApp (EApp (EVar "judgeFile") (EVar "files")) (EVar "allowInternal")) (EVar "prelude"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cjLoadFailure") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "stdlibDir")) (EVar "le")) (EVar "True") (EVar "None"))))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") (PVar "notes"))) () (EBlock (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedFront") (EVar "files")) (EVar "allowInternal")) (EVar "prelude")) (EVar "target")) (EVar "modsWithPath")) (ELam ((PVar "served") (PVar "headed")) (EApp (EApp (EApp (EVar "DriveUnblockedServed") (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (EVar "NoSteps")) (ERecordCreate "ServedFront" ((fa "sfServed" (EVar "served")) (fa "sfHeaded" (EVar "headed")) (fa "sfFull" (ELam (PWild) (EApp (EApp (EVar "frontProgramOf") (EVar "modsWithPath")) (EListLit)))))))))) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EMatch (EVar "modsWithPath") (arm (PList (PRec "LoadedDecls" ((rf "decls" None)) true)) () (EApp (EApp (EApp (EApp (EVar "cjSingleParts") (EVar "target")) (EVar "src")) (EVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "cjGraphParts") (EVar "target")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "modsWithPath"))) (EFieldAccess (EVar "front") "foDiags"))))) (DoExpr (ETuple (EApp (EApp (EVar "cjWithOverrideNotes") (EVar "notes")) (EVar "cj")) (EVar "hasErr") (EFieldAccess (EVar "front") "foDriven")))))))))
(DTypeSig true "judgeFile" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyCon "TextJudge")))))
(DFunDef false "judgeFile" ((PVar "files") (PVar "allowInternal") (PVar "prelude") (PVar "target") (PVar "text")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (DoLet false true (PVar "read") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "target")) (EApp (EVar "Some") (EVar "text")) (EApp (EFieldAccess (EVar "files") "cfRead") (EVar "path"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EFieldAccess (EVar "files") "cfParse")) (EVar "read")) (EVar "target")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (arm (PCon "Err" (PVar "le")) () (EApp (EApp (EApp (EApp (EVar "loadJudgement") (EVar "stdlibDir")) (EVar "text")) (EVar "target")) (EVar "le"))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") PWild)) () (EBlock (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedFront") (EVar "files")) (EVar "allowInternal")) (EVar "prelude")) (EVar "target")) (EVar "modsWithPath")) (ELam ((PVar "served") PWild) (EApp (EApp (EVar "CheckServedLibraries") (EVar "served")) (EVar "noStoredModules"))))) (DoExpr (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "entry")) (EApp (EApp (EVar "entryBucket") (EVar "entry")) (EFieldAccess (EVar "front") "foDiags")))) (EApp (EVar "last") (EVar "modsWithPath"))))))))))
(DTypeSig true "loadJudgement" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "loadJudgement" (PWild PWild PWild (PCon "LoadParseFailed" PWild PWild PWild)) (EListLit))
(DFunDef false "loadJudgement" ((PVar "stdlibDir") (PVar "text") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") PWild (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "text")) (EVar "target")) (EVar "le"))) (DoExpr (EIf (EBinOp "==" (EVar "file") (EVar "target")) (EListLit (EVar "d")) (EListLit)))))
(DTypeSig true "entryBucket" (TyFun (TyCon "LoadedDecls") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "entryBucket" ((PVar "entry") (PVar "buckets")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "entry") "path")) (EVar "buckets"))))
(DTypeSig false "checkedFront" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyFun (TyCon "ServedLibraries") (TyFun (TyCon "Bool") (TyCon "FrontPolicy"))) (TyEffect ("IO") None (TyApp (TyCon "FrontOutput") (TyCon "CheckDrive"))))))))))
(DFunDef false "checkedFront" ((PVar "files") (PVar "allowInternal") (PVar "prelude") (PVar "target") (PVar "modsWithPath") (PVar "policyOf")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "mods") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "modsWithPath"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PVar "served") (EApp (EApp (EFieldAccess (EVar "files") "cfSeed") (EVar "ownedStdlib")) (EVar "modsWithPath"))) (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "modsWithPath"))) (fa "diTrace" (EFieldAccess (EVar "files") "cfTrace"))))) (DoLet false false (PVar "headed") (EApp (EApp (EApp (EFieldAccess (EVar "files") "cfHeads") (EVar "inputs")) (EVar "served")) (EVar "modsWithPath"))) (DoLet false false (PVar "loaded") (EApp (EApp (EVar "optionOr") (EVar "modsWithPath")) (EVar "headed"))) (DoLet false false (PVar "unmemoed") (EIf (EApp (EVar "isSome") (EVar "headed")) (EFieldAccess (EVar "served") "slIds") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EVar "checkDriveReport") (EVar "chainKey"))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EVar "inputs")) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EVar "prelude") "pnCoreSrc")) (fa "fiPolicy" (EApp (EApp (EVar "policyOf") (EVar "served")) (EApp (EVar "isSome") (EVar "headed")))) (fa "fiProgram" (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EVar "unmemoed")))))))))
(DTypeSig true "checkJsonText" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool"))))))
(DFunDef false "checkJsonText" ((PVar "prelude") (PVar "src")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EApp (EVar "Some") (EVar "src")) (EVar "None")))) (EVar "textEntry")) (EListLit (EVar "stdlibDir"))) (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc"))) (DoLet false false (PTuple (PVar "loaded") (PVar "analysis")) (EApp (EApp (EVar "keyedLoad") (EApp (EVar "stdlibExportsReader") (EListLit (EVar "stdlibDir")))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EVar "stdlibDir")))) (DoExpr (EMatch (EFieldAccess (EVar "loaded") "jlResult") (arm (PCon "Err" (PVar "le")) () (EBlock (DoLet false true (PVar "judge") (ELam ((PVar "path")) (ELam ((PVar "text")) (EApp (EApp (EVar "judgeQuery") (EApp (EVar "stdlibExportsReader") (EListLit (EVar "stdlibDir")))) (EApp (EApp (EVar "checkQuery") (ERecordUpdate (EVar "load") ((fa "plRead" (ELam ((PVar "asked")) (EIf (EBinOp "==" (EVar "asked") (EVar "path")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))) (fa "plCache" (EApp (EVar "Ref") (EListLit)))))) (EVar "stdlibDir")))))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cjLoadFailure") (EVar "judge")) (EVar "textEntry")) (EVar "src")) (EVar "stdlibDir")) (EVar "le")) (EVar "True"))))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") PWild)) () (EMatch (EVar "modsWithPath") (arm (PList (PRec "LoadedDecls" ((rf "decls" None)) true)) () (EApp (EApp (EApp (EApp (EVar "cjSingleParts") (EVar "textEntry")) (EVar "src")) (EVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "analysis") "paDiags")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "cjGraphParts") (EVar "textEntry")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "modsWithPath"))) (EFieldAccess (EVar "analysis") "paDiags")))))))))
(DTypeSig true "cjWithOverrideNotes" (TyFun (TyApp (TyCon "List") (TyCon "OverrideNote")) (TyFun (TyCon "CheckJson") (TyCon "CheckJson"))))
(DFunDef false "cjWithOverrideNotes" ((PVar "notes") (PCon "CjParts" (PVar "key") (PVar "files"))) (EApp (EApp (EVar "CjParts") (EVar "key")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EVar "addNote") (EVar "n")) (EVar "acc")))) (EVar "files")) (EVar "notes"))))
(DFunDef false "cjWithOverrideNotes" (PWild (PVar "cj")) (EVar "cj"))
(DTypeSig false "addNote" (TyFun (TyCon "OverrideNote") (TyFun (TyApp (TyCon "List") (TyCon "FileDiags")) (TyApp (TyCon "List") (TyCon "FileDiags")))))
(DFunDef false "addNote" ((PVar "n") (PVar "files")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "file")) (EBinOp "==" (EFieldAccess (EVar "file") "path") (EFieldAccess (EVar "n") "onFile")))) (EVar "files")) (EApp (EApp (EApp (EVar "cjFoldIntoFile") (EFieldAccess (EVar "n") "onFile")) (EListLit (EApp (EVar "overrideDiag") (EVar "n")))) (EVar "files")) (EBinOp "++" (EVar "files") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EFieldAccess (EVar "n") "onFile")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EApp (EVar "overrideDiag") (EVar "n"))))))))))
(DTypeSig true "cjLoadFailure" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "CheckJson"))))))))
(DFunDef false "cjLoadFailure" ((PVar "judge") (PVar "target") (PVar "src") (PVar "stdlibDir") (PVar "le")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "CjRendered") (EApp (EApp (EApp (EApp (EVar "cjParseErrJson") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonLoadErr") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "stdlibDir")) (EVar "le"))))))
(DTypeSig true "judgeQuery" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "judgeQuery" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PVar "analysis") (EApp (EApp (EVar "analyzeProjectResolved") (EVar "exportsFor")) (EVar "query"))) (DoExpr (EMatch (EFieldAccess (EVar "analysis") "paDiags") (arm (PList) () (EListLit)) (arm (PVar "buckets") () (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EFieldAccess (EVar "query") "pqLoad") "plEntry")) (EVar "buckets"))))))))
(DTypeSig true "cjGraphParts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool"))))))))
(DFunDef false "cjGraphParts" ((PVar "target") (PVar "stdlibDir") (PVar "mods") (PVar "results")) (EBlock (DoLet false false (PVar "hasErr") (EApp (EVar "anyErrorIn") (EVar "results"))) (DoLet false false (PVar "mainWarns") (EMatch (ETuple (EVar "hasErr") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "last") (EVar "mods")))) (arm (PTuple (PCon "False") (PCon "Some" (PVar "edecls"))) () (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "edecls"))) (arm PWild () (EListLit)))) (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EVar "readDiagSrc")) (EVar "results"))) (DoLet false false (PVar "root") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (DoLet false false (PVar "relFiles") (EApp (EApp (EVar "map") (EApp (EVar "relFileDiags") (EVar "root"))) (EVar "files"))) (DoLet false false (PVar "entryKey") (EApp (EApp (EVar "relDiagPath") (EVar "root")) (EVar "target"))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "entryKey")) (EApp (EApp (EApp (EVar "cjFoldIntoFile") (EVar "entryKey")) (EVar "mainWarns")) (EVar "relFiles"))) (EVar "hasErr")))))
(DTypeSig false "checkJsonLoadErr" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool")))))))))
(DFunDef false "checkJsonLoadErr" ((PVar "judge") (PVar "target") PWild PWild (PCon "LoadParseFailed" (PVar "mpath") (PVar "msrc") (PVar "pe"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "judgeInProject") (EVar "judge")) (EVar "target"))) (DoExpr (ETuple (EApp (EVar "CjRendered") (EApp (EApp (EApp (EApp (EVar "cjParseErrJson") (EVar "own")) (EVar "mpath")) (EVar "msrc")) (EVar "pe"))) (EVar "True")))))
(DFunDef false "checkJsonLoadErr" (PWild (PVar "target") (PVar "src") (PVar "stdlibDir") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") (PVar "fsrc") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "src")) (EVar "target")) (EVar "le"))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "target")) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "file")) (fa "source" (EVar "fsrc")) (fa "diags" (EListLit (EApp (EApp (EApp (EVar "withModulesHelp") (EVar "stdlibDir")) (EVar "le")) (EVar "d")))))))) (EVar "True")))))
(DTypeSig true "withModulesHelp" (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyFun (TyCon "Diag") (TyEffect ("IO") None (TyCon "Diag"))))))
(DFunDef false "withModulesHelp" ((PVar "stdlibDir") (PCon "LoadUnknownModule" (PVar "mid") (PVar "importer") (PVar "site")) (PCon "Diag" (PVar "sev") (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") (PVar "loc") (PCon "None") (PVar "fix") (PVar "others"))) (EBlock (DoLet false false (PVar "projectRoot") (EApp (EApp (EVar "map") (EVar "findProjectRootOrSelf")) (EApp (EVar "entryDirectory") (EVar "importer")))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "option") (EVar "mid")) (ELam ((PTuple (PVar "src") PWild)) (EApp (EApp (EVar "importWritten") (EVar "mid")) (EApp (EVar "parseLocated") (EVar "src"))))) (EVar "site"))) (DoLet false false (PVar "here") (EApp (EVar "entryDirectory") (EVar "importer"))) (DoLet false false (PVar "near") (EApp (EApp (EApp (EApp (EApp (EVar "missingModuleHelp") (EVar "projectRoot")) (EVar "here")) (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "mid")) (EVar "written"))) (DoLet false false (PVar "help") (EMatch (EVar "near") (arm (PCon "Some" (PVar "help")) () (EApp (EVar "Some") (EVar "help"))) (arm (PCon "None") () (EMatch (EApp (EVar "availableModulesText") (EVar "stdlibDir")) (arm (PLit (LString "")) () (EVar "None")) (arm (PVar "txt") () (EApp (EVar "Some") (EVar "txt"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EApp (EVar "Coded") (EVar "RModuleLoad"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "others")))))
(DFunDef false "withModulesHelp" (PWild PWild (PVar "d")) (EVar "d"))
# MARK
(DUse false (UseGroup ("types" "tc_types") ((mem "TraceSink" false))))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "overrideDiag" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "CheckDrive" true) (mem "ChainSteps" true) (mem "keyedLoad" false) (mem "checkDriveReport" false) (mem "noStoredModules" false) (mem "FrontPolicy" true) (mem "ServedFront" true) (mem "FrontInput" true) (mem "FrontOutput" true) (mem "frontEnd" false) (mem "loadErrorDiag" false) (mem "judgeInProject" false) (mem "ProjectQuery" true) (mem "freshLoad" false) (mem "checkQuery" false) (mem "analyzeProjectResolved" false) (mem "chainKeyOf" false) (mem "TextJudge" false) (mem "frontProgramOf" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "readFileSafe" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false) (mem "cjFoldIntoFile" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "readDiagSrc" false) (mem "relDiagPath" false) (mem "relFileDiags" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "anyErrorIn" false) (mem "FileDiags" true) (mem "Diag" true) (mem "DiagId" true) (mem "diagIsError" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" true) (mem "noServedLibraries" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocated" false) (mem "parseLocatedResult" false) (mem "parseResult" false) (mem "ParseError" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "ModuleParser" false) (mem "loadProgramFilesUsing" false))))
(DUse false (UseGroup ("driver" "override_notes") ((mem "OverrideNote" true))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "textEntry" false) (mem "entryDirectory" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "projectTrust" false) (mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false) (mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("driver" "missing_module") ((mem "availableModulesText" false) (mem "importWritten" false) (mem "missingModuleHelp" false))))
(DUse false (UseGroup ("driver" "test_siblings") ((mem "siblingPairsOf" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false) (mem "anyList" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig false "cjParseErrJson" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "cjParseErrJson" ((PVar "judge") (PVar "target") (PVar "src") (PVar "e")) (EApp (EVar "cjAllToJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (EVar "src")) (fa "diags" (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EApp (EVar "judge") (EVar "target"))) (EVar "target")) (EVar "src")) (EVar "e"))))))))
(DData Public "CheckJson" () ((variant "CjRendered" (ConPos (TyCon "String"))) (variant "CjParts" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "FileDiags"))))) ())
(DTypeSig true "ppCheckJson" (TyFun (TyCon "CheckJson") (TyCon "String")))
(DFunDef false "ppCheckJson" ((PCon "CjRendered" (PVar "json"))) (EVar "json"))
(DFunDef false "ppCheckJson" ((PCon "CjParts" PWild (PVar "files"))) (EApp (EVar "cjAllToJson") (EVar "files")))
(DTypeSig true "cjSingleParts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyTuple (TyCon "CheckJson") (TyCon "Bool")))))))
(DFunDef false "cjSingleParts" ((PVar "target") (PVar "src") (PVar "decls") (PVar "diags")) (EBlock (DoLet false false (PVar "hasErr") (EApp (EApp (EVar "anyList") (EVar "diagIsError")) (EVar "diags"))) (DoLet false false (PVar "mainWarns") (EIf (EVar "hasErr") (EListLit) (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls")))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "target")) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (EVar "src")) (fa "diags" (EBinOp "++" (EVar "diags") (EVar "mainWarns"))))))) (EVar "hasErr")))))
(DData Public "CheckFiles" () ((variant "CheckFiles" (ConNamed (field "cfParse" (TyCon "ModuleParser")) (field "cfRead" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "cfSeed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "ServedLibraries"))))) (field "cfHeads" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))) (field "cfTrace" (TyApp (TyCon "Option") (TyCon "TraceSink")))))) ())
(DTypeSig true "sourceCheckFiles" (TyCon "CheckFiles"))
(DFunDef false "sourceCheckFiles" () (ERecordCreate "CheckFiles" ((fa "cfParse" (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (ELam (PWild PWild) (EVar "noServedLibraries"))) (fa "cfHeads" (ELam (PWild PWild PWild) (EVar "None"))) (fa "cfTrace" (EVar "None")))))
(DTypeSig true "checkJsonFileParts" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "CheckDrive")))))))))
(DFunDef false "checkJsonFileParts" ((PVar "files") (PVar "allowInternal") (PVar "prelude") (PVar "target")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (DoLet false false (PVar "src") (EMatch (EApp (EFieldAccess (EVar "files") "cfRead") (EVar "target")) (arm (PCon "Some" (PVar "held")) () (EVar "held")) (arm (PCon "None") () (EApp (EVar "readFileSafe") (EVar "target"))))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EFieldAccess (EVar "files") "cfParse")) (EFieldAccess (EVar "files") "cfRead")) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "le")) () (EBlock (DoLet false false (PVar "judge") (EApp (EApp (EApp (EVar "judgeFile") (EVar "files")) (EVar "allowInternal")) (EVar "prelude"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cjLoadFailure") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "stdlibDir")) (EVar "le")) (EVar "True") (EVar "None"))))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") (PVar "notes"))) () (EBlock (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedFront") (EVar "files")) (EVar "allowInternal")) (EVar "prelude")) (EVar "target")) (EVar "modsWithPath")) (ELam ((PVar "served") (PVar "headed")) (EApp (EApp (EApp (EVar "DriveUnblockedServed") (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (EVar "NoSteps")) (ERecordCreate "ServedFront" ((fa "sfServed" (EVar "served")) (fa "sfHeaded" (EVar "headed")) (fa "sfFull" (ELam (PWild) (EApp (EApp (EVar "frontProgramOf") (EVar "modsWithPath")) (EListLit)))))))))) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EMatch (EVar "modsWithPath") (arm (PList (PRec "LoadedDecls" ((rf "decls" None)) true)) () (EApp (EApp (EApp (EApp (EVar "cjSingleParts") (EVar "target")) (EVar "src")) (EVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "cjGraphParts") (EVar "target")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "modsWithPath"))) (EFieldAccess (EVar "front") "foDiags"))))) (DoExpr (ETuple (EApp (EApp (EVar "cjWithOverrideNotes") (EVar "notes")) (EVar "cj")) (EVar "hasErr") (EFieldAccess (EVar "front") "foDriven")))))))))
(DTypeSig true "judgeFile" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyCon "TextJudge")))))
(DFunDef false "judgeFile" ((PVar "files") (PVar "allowInternal") (PVar "prelude") (PVar "target") (PVar "text")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (DoLet false true (PVar "read") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "target")) (EApp (EVar "Some") (EVar "text")) (EApp (EFieldAccess (EVar "files") "cfRead") (EVar "path"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EFieldAccess (EVar "files") "cfParse")) (EVar "read")) (EVar "target")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (arm (PCon "Err" (PVar "le")) () (EApp (EApp (EApp (EApp (EVar "loadJudgement") (EVar "stdlibDir")) (EVar "text")) (EVar "target")) (EVar "le"))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") PWild)) () (EBlock (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedFront") (EVar "files")) (EVar "allowInternal")) (EVar "prelude")) (EVar "target")) (EVar "modsWithPath")) (ELam ((PVar "served") PWild) (EApp (EApp (EVar "CheckServedLibraries") (EVar "served")) (EVar "noStoredModules"))))) (DoExpr (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "entry")) (EApp (EApp (EVar "entryBucket") (EVar "entry")) (EFieldAccess (EVar "front") "foDiags")))) (EApp (EVar "last") (EVar "modsWithPath"))))))))))
(DTypeSig true "loadJudgement" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "loadJudgement" (PWild PWild PWild (PCon "LoadParseFailed" PWild PWild PWild)) (EListLit))
(DFunDef false "loadJudgement" ((PVar "stdlibDir") (PVar "text") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") PWild (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "text")) (EVar "target")) (EVar "le"))) (DoExpr (EIf (EBinOp "==" (EVar "file") (EVar "target")) (EListLit (EVar "d")) (EListLit)))))
(DTypeSig true "entryBucket" (TyFun (TyCon "LoadedDecls") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "entryBucket" ((PVar "entry") (PVar "buckets")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "entry") "path")) (EVar "buckets"))))
(DTypeSig false "checkedFront" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyFun (TyCon "ServedLibraries") (TyFun (TyCon "Bool") (TyCon "FrontPolicy"))) (TyEffect ("IO") None (TyApp (TyCon "FrontOutput") (TyCon "CheckDrive"))))))))))
(DFunDef false "checkedFront" ((PVar "files") (PVar "allowInternal") (PVar "prelude") (PVar "target") (PVar "modsWithPath") (PVar "policyOf")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "mods") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "modsWithPath"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PVar "served") (EApp (EApp (EFieldAccess (EVar "files") "cfSeed") (EVar "ownedStdlib")) (EVar "modsWithPath"))) (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "modsWithPath"))) (fa "diTrace" (EFieldAccess (EVar "files") "cfTrace"))))) (DoLet false false (PVar "headed") (EApp (EApp (EApp (EFieldAccess (EVar "files") "cfHeads") (EVar "inputs")) (EVar "served")) (EVar "modsWithPath"))) (DoLet false false (PVar "loaded") (EApp (EApp (EVar "optionOr") (EVar "modsWithPath")) (EVar "headed"))) (DoLet false false (PVar "unmemoed") (EIf (EApp (EVar "isSome") (EVar "headed")) (EFieldAccess (EVar "served") "slIds") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EVar "checkDriveReport") (EVar "chainKey"))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EVar "inputs")) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EVar "prelude") "pnCoreSrc")) (fa "fiPolicy" (EApp (EApp (EVar "policyOf") (EVar "served")) (EApp (EVar "isSome") (EVar "headed")))) (fa "fiProgram" (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EVar "unmemoed")))))))))
(DTypeSig true "checkJsonText" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool"))))))
(DFunDef false "checkJsonText" ((PVar "prelude") (PVar "src")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EApp (EVar "Some") (EVar "src")) (EVar "None")))) (EVar "textEntry")) (EListLit (EVar "stdlibDir"))) (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc"))) (DoLet false false (PTuple (PVar "loaded") (PVar "analysis")) (EApp (EApp (EVar "keyedLoad") (EApp (EVar "stdlibExportsReader") (EListLit (EVar "stdlibDir")))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EVar "stdlibDir")))) (DoExpr (EMatch (EFieldAccess (EVar "loaded") "jlResult") (arm (PCon "Err" (PVar "le")) () (EBlock (DoLet false true (PVar "judge") (ELam ((PVar "path")) (ELam ((PVar "text")) (EApp (EApp (EVar "judgeQuery") (EApp (EVar "stdlibExportsReader") (EListLit (EVar "stdlibDir")))) (EApp (EApp (EVar "checkQuery") (ERecordUpdate (EVar "load") ((fa "plRead" (ELam ((PVar "asked")) (EIf (EBinOp "==" (EVar "asked") (EVar "path")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))) (fa "plCache" (EApp (EVar "Ref") (EListLit)))))) (EVar "stdlibDir")))))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cjLoadFailure") (EVar "judge")) (EVar "textEntry")) (EVar "src")) (EVar "stdlibDir")) (EVar "le")) (EVar "True"))))) (arm (PCon "Ok" (PTuple (PVar "modsWithPath") PWild)) () (EMatch (EVar "modsWithPath") (arm (PList (PRec "LoadedDecls" ((rf "decls" None)) true)) () (EApp (EApp (EApp (EApp (EVar "cjSingleParts") (EVar "textEntry")) (EVar "src")) (EVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "analysis") "paDiags")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "cjGraphParts") (EVar "textEntry")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "modsWithPath"))) (EFieldAccess (EVar "analysis") "paDiags")))))))))
(DTypeSig true "cjWithOverrideNotes" (TyFun (TyApp (TyCon "List") (TyCon "OverrideNote")) (TyFun (TyCon "CheckJson") (TyCon "CheckJson"))))
(DFunDef false "cjWithOverrideNotes" ((PVar "notes") (PCon "CjParts" (PVar "key") (PVar "files"))) (EApp (EApp (EVar "CjParts") (EVar "key")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EVar "addNote") (EVar "n")) (EVar "acc")))) (EVar "files")) (EVar "notes"))))
(DFunDef false "cjWithOverrideNotes" (PWild (PVar "cj")) (EVar "cj"))
(DTypeSig false "addNote" (TyFun (TyCon "OverrideNote") (TyFun (TyApp (TyCon "List") (TyCon "FileDiags")) (TyApp (TyCon "List") (TyCon "FileDiags")))))
(DFunDef false "addNote" ((PVar "n") (PVar "files")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "file")) (EBinOp "==" (EFieldAccess (EVar "file") "path") (EFieldAccess (EVar "n") "onFile")))) (EVar "files")) (EApp (EApp (EApp (EVar "cjFoldIntoFile") (EFieldAccess (EVar "n") "onFile")) (EListLit (EApp (EVar "overrideDiag") (EVar "n")))) (EVar "files")) (EBinOp "++" (EVar "files") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EFieldAccess (EVar "n") "onFile")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EApp (EVar "overrideDiag") (EVar "n"))))))))))
(DTypeSig true "cjLoadFailure" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "CheckJson"))))))))
(DFunDef false "cjLoadFailure" ((PVar "judge") (PVar "target") (PVar "src") (PVar "stdlibDir") (PVar "le")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "CjRendered") (EApp (EApp (EApp (EApp (EVar "cjParseErrJson") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonLoadErr") (EVar "judge")) (EVar "target")) (EVar "src")) (EVar "stdlibDir")) (EVar "le"))))))
(DTypeSig true "judgeQuery" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyCon "ProjectQuery") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "judgeQuery" ((PVar "exportsFor") (PVar "query")) (EBlock (DoLet false false (PVar "analysis") (EApp (EApp (EVar "analyzeProjectResolved") (EVar "exportsFor")) (EVar "query"))) (DoExpr (EMatch (EFieldAccess (EVar "analysis") "paDiags") (arm (PList) () (EListLit)) (arm (PVar "buckets") () (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "identity")) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EFieldAccess (EVar "query") "pqLoad") "plEntry")) (EVar "buckets"))))))))
(DTypeSig true "cjGraphParts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool"))))))))
(DFunDef false "cjGraphParts" ((PVar "target") (PVar "stdlibDir") (PVar "mods") (PVar "results")) (EBlock (DoLet false false (PVar "hasErr") (EApp (EVar "anyErrorIn") (EVar "results"))) (DoLet false false (PVar "mainWarns") (EMatch (ETuple (EVar "hasErr") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "last") (EVar "mods")))) (arm (PTuple (PCon "False") (PCon "Some" (PVar "edecls"))) () (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "edecls"))) (arm PWild () (EListLit)))) (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EVar "readDiagSrc")) (EVar "results"))) (DoLet false false (PVar "root") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (DoLet false false (PVar "relFiles") (EApp (EApp (EMethodRef "map") (EApp (EVar "relFileDiags") (EVar "root"))) (EVar "files"))) (DoLet false false (PVar "entryKey") (EApp (EApp (EVar "relDiagPath") (EVar "root")) (EVar "target"))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "entryKey")) (EApp (EApp (EApp (EVar "cjFoldIntoFile") (EVar "entryKey")) (EVar "mainWarns")) (EVar "relFiles"))) (EVar "hasErr")))))
(DTypeSig false "checkJsonLoadErr" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool")))))))))
(DFunDef false "checkJsonLoadErr" ((PVar "judge") (PVar "target") PWild PWild (PCon "LoadParseFailed" (PVar "mpath") (PVar "msrc") (PVar "pe"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "judgeInProject") (EVar "judge")) (EVar "target"))) (DoExpr (ETuple (EApp (EVar "CjRendered") (EApp (EApp (EApp (EApp (EVar "cjParseErrJson") (EVar "own")) (EVar "mpath")) (EVar "msrc")) (EVar "pe"))) (EVar "True")))))
(DFunDef false "checkJsonLoadErr" (PWild (PVar "target") (PVar "src") (PVar "stdlibDir") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "file") (PVar "fsrc") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "src")) (EVar "target")) (EVar "le"))) (DoExpr (ETuple (EApp (EApp (EVar "CjParts") (EVar "target")) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "file")) (fa "source" (EVar "fsrc")) (fa "diags" (EListLit (EApp (EApp (EApp (EVar "withModulesHelp") (EVar "stdlibDir")) (EVar "le")) (EVar "d")))))))) (EVar "True")))))
(DTypeSig true "withModulesHelp" (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyFun (TyCon "Diag") (TyEffect ("IO") None (TyCon "Diag"))))))
(DFunDef false "withModulesHelp" ((PVar "stdlibDir") (PCon "LoadUnknownModule" (PVar "mid") (PVar "importer") (PVar "site")) (PCon "Diag" (PVar "sev") (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") (PVar "loc") (PCon "None") (PVar "fix") (PVar "others"))) (EBlock (DoLet false false (PVar "projectRoot") (EApp (EApp (EMethodRef "map") (EVar "findProjectRootOrSelf")) (EApp (EVar "entryDirectory") (EVar "importer")))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "option") (EVar "mid")) (ELam ((PTuple (PVar "src") PWild)) (EApp (EApp (EVar "importWritten") (EVar "mid")) (EApp (EVar "parseLocated") (EVar "src"))))) (EVar "site"))) (DoLet false false (PVar "here") (EApp (EVar "entryDirectory") (EVar "importer"))) (DoLet false false (PVar "near") (EApp (EApp (EApp (EApp (EApp (EVar "missingModuleHelp") (EVar "projectRoot")) (EVar "here")) (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "mid")) (EVar "written"))) (DoLet false false (PVar "help") (EMatch (EVar "near") (arm (PCon "Some" (PVar "help")) () (EApp (EVar "Some") (EVar "help"))) (arm (PCon "None") () (EMatch (EApp (EVar "availableModulesText") (EVar "stdlibDir")) (arm (PLit (LString "")) () (EVar "None")) (arm (PVar "txt") () (EApp (EVar "Some") (EVar "txt"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EApp (EVar "Coded") (EVar "RModuleLoad"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "others")))))
(DFunDef false "withModulesHelp" (PWild PWild (PVar "d")) (EVar "d"))
