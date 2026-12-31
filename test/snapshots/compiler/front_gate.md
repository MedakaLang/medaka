# META
source_lines=530
stages=DESUGAR,MARK
# SOURCE
import support.path.{hostTextAt, dirOf}
import driver.errors_beside.{errorsBeside}
import driver.judge_text.{judgeText}
import driver.parse_failures.{parseFailureDiags}
-- compiler/driver/front_gate.mdk — the front-end error renderers the CLI verbs
-- share, and `build`'s front-end gate, which the emitter child runs
-- when the `build` verb asks for it (`frontGateEnv`).  Nothing here reads the
-- process environment except `frontGateOfEnv` and `diagJsonPathOfEnv`: the
-- stdlib directory is a parameter.  So a caller that is not the CLI dispatcher
-- (the emitter child) can import this module without `medaka_cli.mdk`.

import frontend.ast.{Decl}
import json.{Json(..), parse, render}
import frontend.parser.{
  parseResult,
  parseLocatedResult,
  ParseError,
}
import frontend.desugar.{desugarIn}
import frontend.resolve.{
  ResolvedProgram, resolveFile, resolveGraph, resolvedErrorsByFile,
  resolvedErrors
}
import frontend.resolve_trust.{TrustClasses(..)}
import driver.diagnostics.{
  FileDiags(..), Diag, TextJudge, emitOverrideNotes, guardedFrontWalk,
  siblingPairsOf, loadErrorDiags, ppResolveErrorsByFile, surfaceErrors
}
import driver.stdlib_exports.{hintResErrorPairs, stdlibExportsReader}
import driver.diag_text.{
  readFileSafe, ppDiagsOrBare, ppDiagCliLines, srcLinesArr
}
import driver.diag_json.{cjDiagnostic}
import driver.diag_report.{relDiagPath}
import driver.main_shape.{mainEntryError, ppMainEntryError}
import driver.check_json.{
  CheckJson(..), cjGraphParts, cjLoadFailure, cjSingleParts,
  cjWithOverrideNotes, ppCheckJson
}
import driver.load_records.{LoadedDecls(..), idAndDecls, idAndPath}
import driver.load_error.{LoadError(..)}
import driver.loader.{
  ModuleParser, loadProgramFilesUsing, loadProgramFilesLocatedE,
  loadProgramFilesLocatedNotesE
}
import driver.override_notes.{OverrideNote}
import driver.search_roots.{targetSearchRoots}
import driver.module_trust.{projectTrust}
import driver.source_read.{readSource}
import support.util.{joinNl, splitLast}
import support.stage_count.{stageExit}
import tools.target_check.{foldTargetDiags}

export
ppParseError : String -> String -> ParseError -> String
ppParseError src file e = ppDiagsOrBare src file (parseFailureDiags file src e)

-- The text of the errors of [file], which failed to parse with [e]: those of its
-- syntax, and beside them those of its other declarations.
fileErrorText : TextJudge -> String -> String -> ParseError -> <IO> String
fileErrorText judge src file e =
  ppDiagsOrBare src file (errorsBeside (judge file) file src e)

-- The text of a failed load of [target], whose source is [tsrc].  A file that
-- does not parse is named by the path the loader reached it by, as a type error
-- in it is; a target that does not parse under any other fault prints its own
-- parse error first.
export
loadFailureText : String -> String -> String -> LoadError -> <IO> String
loadFailureText stdlibDir tsrc target lerr =
  loadFailureTextBy (judgeText stdlibDir) stdlibDir tsrc target lerr

-- `loadFailureText` for a verb with a check of its own.
export
loadFailureTextBy : TextJudge ->
  String ->
  String ->
  String ->
  LoadError ->
  <IO> String
loadFailureTextBy judge stdlibDir tsrc target lerr =
  let failed = loadFailureDiags judge stdlibDir tsrc target lerr
  ppDiagsOrBare failed.source failed.path failed.diags

-- The same failure as the diagnostics a `--json` envelope carries, with the file it
-- belongs to and that file's source.
export
loadFailureDiags : TextJudge ->
  String ->
  String ->
  String ->
  LoadError ->
  <IO> FileDiags
loadFailureDiags judge stdlibDir tsrc target lerr = match (
  lerr,
  parseResult tsrc,
)
  (LoadParseFailed _ _ _, _) =>
    loadErrorDiags judge (Some stdlibDir) tsrc target lerr
  (_, Err e) => FileDiags {
    path = target,
    source = tsrc,
    diags = errorsBeside (judge target) target tsrc e,
  }
  _ => loadErrorDiags judge (Some stdlibDir) tsrc target lerr

-- The text of the parse error [e] of [target], for a verb that parses its target
-- before it loads one: what `loadFailureText` prints for the load.
export
entryParseErrorText : String ->
  String ->
  String ->
  List String ->
  ParseError ->
  <IO> String
entryParseErrorText stdlibDir tsrc target roots e =
  match loadProgramFilesLocatedE (_ => None) target roots
    Err lerr => loadFailureText stdlibDir tsrc target lerr
    Ok _ => fileErrorText (judgeText stdlibDir) tsrc target e

-- ── the `build` front-end gate ───────────────────────────────────────────────
-- `medaka build` sets this variable on the emitter child it spawns, and
-- nothing else does: the bootstrap, the fixpoint, the gates that run an emitter
-- directly and `medaka test --native`'s children start it without the variable
-- and keep the ungated driver.  Not an argv flag, because the emitter reads
-- every argument after the entry as a search root.  The value carries
-- `--allow-internal`.
frontGateEnv : String
frontGateEnv = "MEDAKA_FRONT_GATE"

-- The `env` assignment that asks the child for the gate.
frontGateAssignment : Bool -> String
frontGateAssignment True = "\{frontGateEnv}=allow-internal"
frontGateAssignment False = "\{frontGateEnv}=1"

-- `Some allowInternal` when the parent asked for the gate.
export
frontGateOfEnv : Unit -> <IO> Option Bool
frontGateOfEnv _ = match getEnv frontGateEnv
  None => None
  Some "" => None
  Some "allow-internal" => Some True
  Some _ => Some False

-- What the gate hands on when it admits a program: the search roots it loaded
-- with, the loader's (module, path, raw decls) graph with the entry last, and
-- the program as the gate's resolve read it (the desugared trees elaboration
-- reads), so the program is loaded, parsed, desugared and resolved once.
public export data FrontGraph = FrontGraph {
  fgRoots : List String,
  fgMods : List LoadedDecls,
  fgResolved : ResolvedProgram,
}

-- `build`'s front-end verdict on `entry`: load, a located parse or load error,
-- resolve, then the `main` refusal, each rendered as `check` renders it.  The
-- search roots are the entry's own (`entrySearchRoots`) and the stdlib, the set
-- every verb loads with, and never the emitter's argv roots, which also name
-- the compiler's own sources.  The prelude sources were validated by the
-- parent (`readPreludeSources`); `stdlibDir` is the directory holding them.
export
frontGate : Bool ->
  String ->
  String ->
  String ->
  String ->
  <IO> Result String FrontGraph
-- A function and not a partial application: a value is kept by every backend, and the
-- playground's cannot run what this one reaches.
frontGate allowInternal stdlibDir rsrc csrc entry =
  frontGateUsing
    (_ src => parseLocatedResult src)
    allowInternal
    stdlibDir
    rsrc
    csrc
    entry

export
frontGateUsing : ModuleParser ->
  Bool ->
  String ->
  String ->
  String ->
  String ->
  <IO> Result String FrontGraph
frontGateUsing parser allowInternal stdlibDir rsrc csrc entry =
  let roots = targetSearchRoots stdlibDir entry
  match loadProgramFilesUsing parser (_ => None) entry roots
    Err lerr => Err (loadRefusal stdlibDir entry lerr)
    Ok (mods, notes) =>
      emitOverrideNotes notes
      let pairs = map idAndDecls mods
      let (trusted, classes) = projectTrust entry roots stdlibDir pairs
      let resolved =
        gateResolve allowInternal trusted classes rsrc csrc roots mods
      match resolveRefusal roots entry mods resolved
        Some msg => Err msg
        None => match mainRefusal entry pairs
          Some msg => Err msg
          None => Ok FrontGraph {
            fgRoots = roots,
            fgMods = mods,
            fgResolved = resolved,
          }

-- The gate's one resolve, by module count, as `check` resolves: one module as a
-- single file, a graph module by module with its test sibling view.  The walk
-- looks the preludes up before the modules are desugared: binder ordinals are
-- minted in that order.
gateResolve : Bool ->
  List String ->
  TrustClasses ->
  String ->
  String ->
  List String ->
  List LoadedDecls ->
  <IO> ResolvedProgram
gateResolve allowInternal trusted classes rsrc csrc _ [LoadedDecls { modId = mid, decls = raw, ... }] =
  let walk = guardedFrontWalk allowInternal trusted classes [] rsrc csrc
  resolveFile walk mid (desugarIn mid raw)
gateResolve allowInternal trusted classes rsrc csrc roots mods =
  let walk =
    guardedFrontWalk
      allowInternal
      trusted
      classes
      (siblingPairsOf roots mods)
      rsrc
      csrc
  resolveGraph walk (map (m => (m.modId, desugarIn m.modId m.decls)) mods)

-- A failed load of [entry].  The entry is read here, not before the load, so a
-- valid entry is read once; an entry the loader could not read fails
-- `readSource` the same way.
loadRefusal : String -> String -> LoadError -> <IO> String
loadRefusal stdlibDir entry lerr = match readSource entry
  Err e => e
  Ok tsrc => loadFailureText stdlibDir tsrc entry lerr

-- Resolve's verdict, by module count.  One module: the errors of the raw-tree
-- surface passes (`surfaceErrors`), against the entry file.  A graph: each
-- module's resolve errors against its own file (`resolvedErrorsByFile`), the
-- seam `check` uses.  [roots] are the load's search roots.
export
resolveRefusal : List String ->
  String ->
  List LoadedDecls ->
  ResolvedProgram ->
  <IO> Option String
resolveRefusal roots entry [LoadedDecls { decls = raw, ... }] resolved =
  let errs =
    surfaceErrors (stdlibExportsReader roots) raw (resolvedErrors resolved)
  match errs
    [] => None
    _ =>
      let lines = srcLinesArr (entrySource entry)
      Some (joinNl (map (ppDiagCliLines lines entry) errs))
resolveRefusal roots _ mods resolved =
  let text =
    ppResolveErrorsByFile
      (hintResErrorPairs
        (stdlibExportsReader roots)
        (resolvedErrorsByFile (map idAndPath mods) resolved))
  if text == "" then None else Some text

-- A program `build` cannot start: a function-shaped `main` or none at all in
-- the entry, which the loader puts last.
mainRefusal : String -> List (String, List Decl) -> <IO> Option String
mainRefusal entry pairs = do
  (_, (_, decls)) <- splitLast pairs
  map (d => ppMainEntryError (entrySource entry) entry d) (mainEntryError decls)

-- The entry's text, for rendering a refusal; the loader has already read it.
entrySource : String -> <IO> String
entrySource entry = resultOr "" (readFile entry)

-- ── `build --json`: the gate's verdict as `check --json`'s envelope ─────────
-- On the `--json` route the child also gets `diagJsonEnv`, naming a file in the
-- parent's scratch directory.  It writes there the envelope `check --json`
-- prints for the program, from its one drive: once for a refusal, before it
-- exits `emitDiagExitCode`, and once after a successful emit for a clean
-- program.  Nothing else is written there, so the parent reads the file only
-- when the child exited 0 or with that code.  Its first line is the entry's
-- bucket key as a JSON string ("" for an envelope rendered whole), so the
-- parent can fold its own build notes into that file's diagnostics.

-- What `build` asks of the child's gate: the `--allow-internal` bit, and
-- whether the verdict also goes to the envelope file.
public export data GateAsk = GateAsk {
  askAllowInternal : Bool,
  askDiagJson : Bool,
}

diagJsonEnv : String
diagJsonEnv = "MEDAKA_DIAG_JSON"

-- The acknowledgement file: the child writes it once the gate has run and
-- delivered its verdict, so a parent that asked for the gate can tell a child
-- that ran it from an older emitter that ignores `frontGateEnv`.
gateAckEnv : String
gateAckEnv = "MEDAKA_FRONT_GATE_ACK"

-- The `env` assignments that ask the child for the gate, writing the envelope
-- to `diagPath` when the ask says so and the acknowledgement to `ackPath`.
-- Every variable is set, to empty when unused, so one inherited from the
-- caller's environment never steers the child.
export
gateAssignments : GateAsk -> String -> String -> List String
gateAssignments ask diagPath ackPath = [
  frontGateAssignment ask.askAllowInternal,
  "\{diagJsonEnv}=\{if ask.askDiagJson then diagPath else ""}",
  "\{gateAckEnv}=\{ackPath}",
]

-- The assignments for a child that is not asked for the gate.
export
noGateAssignments : List String
noGateAssignments = ["\{frontGateEnv}=", "\{diagJsonEnv}=", "\{gateAckEnv}="]

-- The child's acknowledgement, when the parent asked for one.
export
writeGateAck : Unit -> <IO> Unit
writeGateAck _ = match getEnv gateAckEnv
  None => ()
  Some "" => ()
  Some path => match writeFile path "ran\n"
    Ok _ => ()
    Err e =>
      ePutStrLn
        "error: could not write the gate acknowledgement to \{path}: \{hostTextAt path e}"
      stageExit 1

export
diagJsonPathOfEnv : Unit -> <IO> Option String
diagJsonPathOfEnv _ = match getEnv diagJsonEnv
  None => None
  Some "" => None
  Some p => Some p

-- What the `--json` gate hands on for the front end the build's drive runs in
-- (`entries/entry_support.runEmitAsked`): the entry's spelling, the stdlib
-- directory, the search roots, and the trust the resolve runs under.
public export data JsonFront = JsonFront {
  jfEntry : String,
  jfStdlibDir : String,
  jfRoots : List String,
  jfAllowInternal : Bool,
  jfTrusted : List String,
  jfClasses : TrustClasses,
  jfNotes : List OverrideNote,
}

-- `frontGate` for the `--json` route, up to the resolve: the loaded graph, or a
-- load failure as `check --json`'s envelope for it.  Resolve runs in the build's one
-- `frontEnd` run, as `check --json` runs it (`DriveUnblocked`), so a refused
-- graph's envelope also carries what `check` reports for the modules resolve
-- did not block; that check drive is the build's only one, since nothing is
-- emitted.  The `main` refusal waits for the drive (`frontJsonVerdict`): an
-- envelope with an error outranks it.
export
frontGateJson : Bool ->
  String ->
  String ->
  <IO> Result CheckJson (List LoadedDecls, JsonFront)
frontGateJson allowInternal stdlibDir entry =
  let roots = targetSearchRoots stdlibDir entry
  match loadProgramFilesLocatedNotesE (_ => None) entry roots
    Err lerr =>
      Err
        (cjLoadFailure
          (judgeText stdlibDir)
          entry
          (readFileSafe entry)
          stdlibDir
          lerr)
    Ok (mods, notes) =>
      let pairs = map idAndDecls mods
      let (trusted, classes) = projectTrust entry roots stdlibDir pairs
      Ok (
        mods,
        JsonFront {
          jfEntry = entry,
          jfStdlibDir = stdlibDir,
          jfRoots = roots,
          jfAllowInternal = allowInternal,
          jfTrusted = trusted,
          jfClasses = classes,
          jfNotes = notes,
        },
      )

-- The `--json` route's verdict over the front end's buckets: the envelope
-- with its errors, else the `main` refusal, else the target refusals folded
-- into the clean envelope, each into its own file's entry, in the order
-- `build --json` reports them.  `Ok` is the clean envelope.  The refusals'
-- files must be spelled as the envelope spells them (`jsonFrontKey`).
export
frontJsonVerdict : JsonFront ->
  List LoadedDecls ->
  List (String, List Diag) ->
  List Diag ->
  <IO> Result CheckJson CheckJson
frontJsonVerdict front mods buckets refusal =
  let entry = front.jfEntry
  let (cj, hasErr) = jsonEnvelope front mods buckets
  if hasErr then
    Err cj
  else match mainRefusalJson entry mods
    Some refused => Err refused
    None => match (refusal, cj)
      ([], _) => Ok cj
      (ds, CjParts key files) =>
        Err (CjParts key (foldTargetDiags key (readFileSafe key) ds files))
      _ => Ok cj

-- `check --json`'s envelope over the front end's buckets, and whether it holds
-- an error: a single module's is the one-file envelope, a graph's the
-- multi-module one.
export
jsonEnvelope : JsonFront ->
  List LoadedDecls ->
  List (String, List Diag) ->
  <IO> (CheckJson, Bool)
jsonEnvelope front [LoadedDecls { decls = raw, ... }] buckets =
  let (cj, hasErr) =
    cjSingleParts
      front.jfEntry
      (readFileSafe front.jfEntry)
      raw
      (flatMap snd buckets)
  (cjWithOverrideNotes front.jfNotes cj, hasErr)
jsonEnvelope front mods buckets =
  let (cj, hasErr) =
    cjGraphParts front.jfEntry front.jfStdlibDir (map idAndDecls mods) buckets
  (cjWithOverrideNotes front.jfNotes cj, hasErr)

-- A loaded module's file as the `--json` envelope spells it: the entry's
-- spelling for a single module, else relative to the root a graph's envelope
-- strips (`cjGraphParts`).
export
jsonFrontKey : JsonFront -> List LoadedDecls -> String -> String
jsonFrontKey front [_] _ = front.jfEntry
jsonFrontKey front _ path = relDiagPath (dirOf front.jfStdlibDir) path

-- The `main` refusal as its own envelope against the entry's spelling.
mainRefusalJson : String -> List LoadedDecls -> <IO> Option CheckJson
mainRefusalJson entry mods = do
  (_, LoadedDecls { decls, ... }) <- splitLast mods
  map
    (d => CjParts entry [
      FileDiags { path = entry, source = readFileSafe entry, diags = [d] },
    ])
    (mainEntryError decls)

-- The child's write: the key line, then the envelope.  A file it cannot write
-- is a build failure in its own words, not an envelope the parent never sees.
export
writeDiagJson : String -> CheckJson -> <IO> Unit
writeDiagJson path cj =
  let key = match cj
    CjParts k _ => k
    CjRendered _ => ""
  match writeFile path "\{render (JString key)}\n\{ppCheckJson cj}"
    Ok _ => ()
    Err e =>
      ePutStrLn
        "error: could not write the diagnostics envelope to \{path}: \{hostTextAt path e}"
      stageExit 1

-- The parent's read: (entry key, envelope), or `None` when the child wrote
-- nothing there.
export
readDiagJson : String -> <IO> Option (String, String)
readDiagJson path = match readFile path
  Err _ => None
  Ok text => do
    i <- stringIndexOf "\n" text
    match parse (stringSlice 0 i text)
      Ok (JString key) =>
        Some (key, stringSlice (i + 1) (stringLength text) text)
      _ => None

-- The envelope with the build's own notes (#2243) appended to the entry
-- file's `diagnostics`, as `cjFoldIntoFile` folds them: the first file whose
-- key matches, and none when no file does.  With no notes the child's bytes
-- are returned as they are.
export
envelopeWithNotes : String -> List Diag -> String -> String
envelopeWithNotes _ [] envelope = envelope
envelopeWithNotes key notes envelope = match parse envelope
  Ok (JObject members) =>
    render
      (JObject
        (arrayFromList (map (filesWithNotes key notes) (toList members))))
  _ => envelope

filesWithNotes : String -> List Diag -> (String, Json) -> (String, Json)
filesWithNotes key notes ("files", JArray files) = (
  "files",
  JArray (arrayFromList (foldNotesInto key notes (toList files))),
)
filesWithNotes _ _ member = member

foldNotesInto : String -> List Diag -> List Json -> List Json
foldNotesInto key notes xs0 = go xs0
  where
    go [] = []
    go (file :: rest) = match fileWithNotes key notes file
      Some folded => folded :: rest
      None => file :: go rest

fileWithNotes : String -> List Diag -> Json -> Option Json
fileWithNotes key notes (JObject members) = match toList members
  [("file", JString p), ("diagnostics", JArray ds)] =>
    if p == key then
      Some
        (JObject
          (arrayFromList [
            ("file", JString p),
            (
              "diagnostics",
              JArray
                (arrayFromList (toList ds ++ map (cjDiagnostic p "") notes)),
            ),
          ]))
    else
      None
  _ => None
fileWithNotes _ _ _ = None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailureDiags" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "parse" false) (mem "render" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false) (mem "parseLocatedResult" false) (mem "ParseError" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "resolveFile" false) (mem "resolveGraph" false) (mem "resolvedErrorsByFile" false) (mem "resolvedErrors" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClasses" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FileDiags" true) (mem "Diag" false) (mem "TextJudge" false) (mem "emitOverrideNotes" false) (mem "guardedFrontWalk" false) (mem "siblingPairsOf" false) (mem "loadErrorDiags" false) (mem "ppResolveErrorsByFile" false) (mem "surfaceErrors" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "hintResErrorPairs" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "readFileSafe" false) (mem "ppDiagsOrBare" false) (mem "ppDiagCliLines" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjDiagnostic" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "relDiagPath" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainEntryError" false) (mem "ppMainEntryError" false))))
(DUse false (UseGroup ("driver" "check_json") ((mem "CheckJson" true) (mem "cjGraphParts" false) (mem "cjLoadFailure" false) (mem "cjSingleParts" false) (mem "cjWithOverrideNotes" false) (mem "ppCheckJson" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false) (mem "idAndPath" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "ModuleParser" false) (mem "loadProgramFilesUsing" false) (mem "loadProgramFilesLocatedE" false) (mem "loadProgramFilesLocatedNotesE" false))))
(DUse false (UseGroup ("driver" "override_notes") ((mem "OverrideNote" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "projectTrust" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitLast" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("tools" "target_check") ((mem "foldTargetDiags" false))))
(DTypeSig true "ppParseError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyCon "String")))))
(DFunDef false "ppParseError" ((PVar "src") (PVar "file") (PVar "e")) (EApp (EApp (EApp (EVar "ppDiagsOrBare") (EVar "src")) (EVar "file")) (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "file")) (EVar "src")) (EVar "e"))))
(DTypeSig false "fileErrorText" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "fileErrorText" ((PVar "judge") (PVar "src") (PVar "file") (PVar "e")) (EApp (EApp (EApp (EVar "ppDiagsOrBare") (EVar "src")) (EVar "file")) (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EApp (EVar "judge") (EVar "file"))) (EVar "file")) (EVar "src")) (EVar "e"))))
(DTypeSig true "loadFailureText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "loadFailureText" ((PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "lerr")) (EApp (EApp (EApp (EApp (EApp (EVar "loadFailureTextBy") (EApp (EVar "judgeText") (EVar "stdlibDir"))) (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))
(DTypeSig true "loadFailureTextBy" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "loadFailureTextBy" ((PVar "judge") (PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "lerr")) (EBlock (DoLet false false (PVar "failed") (EApp (EApp (EApp (EApp (EApp (EVar "loadFailureDiags") (EVar "judge")) (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr"))) (DoExpr (EApp (EApp (EApp (EVar "ppDiagsOrBare") (EFieldAccess (EVar "failed") "source")) (EFieldAccess (EVar "failed") "path")) (EFieldAccess (EVar "failed") "diags")))))
(DTypeSig true "loadFailureDiags" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "FileDiags"))))))))
(DFunDef false "loadFailureDiags" ((PVar "judge") (PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "lerr")) (EMatch (ETuple (EVar "lerr") (EApp (EVar "parseResult") (EVar "tsrc"))) (arm (PTuple (PCon "LoadParseFailed" PWild PWild PWild) PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorDiags") (EVar "judge")) (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "lerr"))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (EVar "tsrc")) (fa "diags" (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EApp (EVar "judge") (EVar "target"))) (EVar "target")) (EVar "tsrc")) (EVar "e")))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorDiags") (EVar "judge")) (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))))
(DTypeSig true "entryParseErrorText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "entryParseErrorText" ((PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "roots") (PVar "e")) (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EVar "fileErrorText") (EApp (EVar "judgeText") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "e")))))
(DTypeSig false "frontGateEnv" (TyCon "String"))
(DFunDef false "frontGateEnv" () (ELit (LString "MEDAKA_FRONT_GATE")))
(DTypeSig false "frontGateAssignment" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "frontGateAssignment" ((PCon "True")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "frontGateEnv"))) (ELit (LString "=allow-internal"))))
(DFunDef false "frontGateAssignment" ((PCon "False")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "frontGateEnv"))) (ELit (LString "=1"))))
(DTypeSig true "frontGateOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "frontGateOfEnv" (PWild) (EMatch (EApp (EVar "getEnv") (EVar "frontGateEnv")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PCon "Some" (PLit (LString "allow-internal"))) () (EApp (EVar "Some") (EVar "True"))) (arm (PCon "Some" PWild) () (EApp (EVar "Some") (EVar "False")))))
(DData Public "FrontGraph" () ((variant "FrontGraph" (ConNamed (field "fgRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "fgMods" (TyApp (TyCon "List") (TyCon "LoadedDecls"))) (field "fgResolved" (TyCon "ResolvedProgram"))))) ())
(DTypeSig true "frontGate" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FrontGraph")))))))))
(DFunDef false "frontGate" ((PVar "allowInternal") (PVar "stdlibDir") (PVar "rsrc") (PVar "csrc") (PVar "entry")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "frontGateUsing") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "allowInternal")) (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) (EVar "entry")))
(DTypeSig true "frontGateUsing" (TyFun (TyCon "ModuleParser") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FrontGraph"))))))))))
(DFunDef false "frontGateUsing" ((PVar "parser") (PVar "allowInternal") (PVar "stdlibDir") (PVar "rsrc") (PVar "csrc") (PVar "entry")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EVar "parser")) (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadRefusal") (EVar "stdlibDir")) (EVar "entry")) (EVar "lerr")))) (arm (PCon "Ok" (PTuple (PVar "mods") (PVar "notes"))) () (EBlock (DoExpr (EApp (EVar "emitOverrideNotes") (EVar "notes"))) (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "mods"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "entry")) (EVar "roots")) (EVar "stdlibDir")) (EVar "pairs"))) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gateResolve") (EVar "allowInternal")) (EVar "trusted")) (EVar "classes")) (EVar "rsrc")) (EVar "csrc")) (EVar "roots")) (EVar "mods"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "resolveRefusal") (EVar "roots")) (EVar "entry")) (EVar "mods")) (EVar "resolved")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "mainRefusal") (EVar "entry")) (EVar "pairs")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EApp (EVar "Ok") (ERecordCreate "FrontGraph" ((fa "fgRoots" (EVar "roots")) (fa "fgMods" (EVar "mods")) (fa "fgResolved" (EVar "resolved"))))))))))))))))
(DTypeSig false "gateResolve" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TrustClasses") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "ResolvedProgram"))))))))))
(DFunDef false "gateResolve" ((PVar "allowInternal") (PVar "trusted") (PVar "classes") (PVar "rsrc") (PVar "csrc") PWild (PList (PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "decls" (PVar "raw"))) true))) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EVar "allowInternal")) (EVar "trusted")) (EVar "classes")) (EListLit)) (EVar "rsrc")) (EVar "csrc"))) (DoExpr (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EVar "mid")) (EApp (EApp (EVar "desugarIn") (EVar "mid")) (EVar "raw"))))))
(DFunDef false "gateResolve" ((PVar "allowInternal") (PVar "trusted") (PVar "classes") (PVar "rsrc") (PVar "csrc") (PVar "roots") (PVar "mods")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EVar "allowInternal")) (EVar "trusted")) (EVar "classes")) (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (EVar "rsrc")) (EVar "csrc"))) (DoExpr (EApp (EApp (EVar "resolveGraph") (EVar "walk")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "modId") (EApp (EApp (EVar "desugarIn") (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "decls"))))) (EVar "mods"))))))
(DTypeSig false "loadRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "loadRefusal" ((PVar "stdlibDir") (PVar "entry") (PVar "lerr")) (EMatch (EApp (EVar "readSource") (EVar "entry")) (arm (PCon "Err" (PVar "e")) () (EVar "e")) (arm (PCon "Ok" (PVar "tsrc")) () (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "entry")) (EVar "lerr")))))
(DTypeSig true "resolveRefusal" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "resolveRefusal" ((PVar "roots") (PVar "entry") (PList (PRec "LoadedDecls" ((rf "decls" (PVar "raw"))) true)) (PVar "resolved")) (EBlock (DoLet false false (PVar "errs") (EApp (EApp (EApp (EVar "surfaceErrors") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EVar "raw")) (EApp (EVar "resolvedErrors") (EVar "resolved")))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EVar "None")) (arm PWild () (EBlock (DoLet false false (PVar "lines") (EApp (EVar "srcLinesArr") (EApp (EVar "entrySource") (EVar "entry")))) (DoExpr (EApp (EVar "Some") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EVar "lines")) (EVar "entry"))) (EVar "errs")))))))))))
(DFunDef false "resolveRefusal" ((PVar "roots") PWild (PVar "mods") (PVar "resolved")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "ppResolveErrorsByFile") (EApp (EApp (EVar "hintResErrorPairs") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EVar "map") (EVar "idAndPath")) (EVar "mods"))) (EVar "resolved"))))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EVar "text"))))))
(DTypeSig false "mainRefusal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "mainRefusal" ((PVar "entry") (PVar "pairs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "splitLast") (EVar "pairs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PTuple PWild (PVar "decls"))) () (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "ppMainEntryError") (EApp (EVar "entrySource") (EVar "entry"))) (EVar "entry")) (EVar "d")))) (EApp (EVar "mainEntryError") (EVar "decls"))))))))
(DTypeSig false "entrySource" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "entrySource" ((PVar "entry")) (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "entry"))))
(DData Public "GateAsk" () ((variant "GateAsk" (ConNamed (field "askAllowInternal" (TyCon "Bool")) (field "askDiagJson" (TyCon "Bool"))))) ())
(DTypeSig false "diagJsonEnv" (TyCon "String"))
(DFunDef false "diagJsonEnv" () (ELit (LString "MEDAKA_DIAG_JSON")))
(DTypeSig false "gateAckEnv" (TyCon "String"))
(DFunDef false "gateAckEnv" () (ELit (LString "MEDAKA_FRONT_GATE_ACK")))
(DTypeSig true "gateAssignments" (TyFun (TyCon "GateAsk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "gateAssignments" ((PVar "ask") (PVar "diagPath") (PVar "ackPath")) (EListLit (EApp (EVar "frontGateAssignment") (EFieldAccess (EVar "ask") "askAllowInternal")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "diagJsonEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EVar "diagPath") (ELit (LString ""))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gateAckEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "ackPath"))) (ELit (LString "")))))
(DTypeSig true "noGateAssignments" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "noGateAssignments" () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "frontGateEnv"))) (ELit (LString "="))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "diagJsonEnv"))) (ELit (LString "="))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gateAckEnv"))) (ELit (LString "=")))))
(DTypeSig true "writeGateAck" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "writeGateAck" (PWild) (EMatch (EApp (EVar "getEnv") (EVar "gateAckEnv")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PLit (LString ""))) () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "ran\n"))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not write the gate acknowledgement to ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig true "diagJsonPathOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "diagJsonPathOfEnv" (PWild) (EMatch (EApp (EVar "getEnv") (EVar "diagJsonEnv")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PCon "Some" (PVar "p")) () (EApp (EVar "Some") (EVar "p")))))
(DData Public "JsonFront" () ((variant "JsonFront" (ConNamed (field "jfEntry" (TyCon "String")) (field "jfStdlibDir" (TyCon "String")) (field "jfRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "jfAllowInternal" (TyCon "Bool")) (field "jfTrusted" (TyApp (TyCon "List") (TyCon "String"))) (field "jfClasses" (TyCon "TrustClasses")) (field "jfNotes" (TyApp (TyCon "List") (TyCon "OverrideNote")))))) ())
(DTypeSig true "frontGateJson" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "CheckJson")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyCon "JsonFront"))))))))
(DFunDef false "frontGateJson" ((PVar "allowInternal") (PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedNotesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EVar "cjLoadFailure") (EApp (EVar "judgeText") (EVar "stdlibDir"))) (EVar "entry")) (EApp (EVar "readFileSafe") (EVar "entry"))) (EVar "stdlibDir")) (EVar "lerr")))) (arm (PCon "Ok" (PTuple (PVar "mods") (PVar "notes"))) () (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "mods"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "entry")) (EVar "roots")) (EVar "stdlibDir")) (EVar "pairs"))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "mods") (ERecordCreate "JsonFront" ((fa "jfEntry" (EVar "entry")) (fa "jfStdlibDir" (EVar "stdlibDir")) (fa "jfRoots" (EVar "roots")) (fa "jfAllowInternal" (EVar "allowInternal")) (fa "jfTrusted" (EVar "trusted")) (fa "jfClasses" (EVar "classes")) (fa "jfNotes" (EVar "notes")))))))))))))
(DTypeSig true "frontJsonVerdict" (TyFun (TyCon "JsonFront") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "CheckJson")) (TyCon "CheckJson"))))))))
(DFunDef false "frontJsonVerdict" ((PVar "front") (PVar "mods") (PVar "buckets") (PVar "refusal")) (EBlock (DoLet false false (PVar "entry") (EFieldAccess (EVar "front") "jfEntry")) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EApp (EApp (EApp (EVar "jsonEnvelope") (EVar "front")) (EVar "mods")) (EVar "buckets"))) (DoExpr (EIf (EVar "hasErr") (EApp (EVar "Err") (EVar "cj")) (EMatch (EApp (EApp (EVar "mainRefusalJson") (EVar "entry")) (EVar "mods")) (arm (PCon "Some" (PVar "refused")) () (EApp (EVar "Err") (EVar "refused"))) (arm (PCon "None") () (EMatch (ETuple (EVar "refusal") (EVar "cj")) (arm (PTuple (PList) PWild) () (EApp (EVar "Ok") (EVar "cj"))) (arm (PTuple (PVar "ds") (PCon "CjParts" (PVar "key") (PVar "files"))) () (EApp (EVar "Err") (EApp (EApp (EVar "CjParts") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "foldTargetDiags") (EVar "key")) (EApp (EVar "readFileSafe") (EVar "key"))) (EVar "ds")) (EVar "files"))))) (arm PWild () (EApp (EVar "Ok") (EVar "cj"))))))))))
(DTypeSig true "jsonEnvelope" (TyFun (TyCon "JsonFront") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool")))))))
(DFunDef false "jsonEnvelope" ((PVar "front") (PList (PRec "LoadedDecls" ((rf "decls" (PVar "raw"))) true)) (PVar "buckets")) (EBlock (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EApp (EApp (EApp (EApp (EVar "cjSingleParts") (EFieldAccess (EVar "front") "jfEntry")) (EApp (EVar "readFileSafe") (EFieldAccess (EVar "front") "jfEntry"))) (EVar "raw")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "buckets")))) (DoExpr (ETuple (EApp (EApp (EVar "cjWithOverrideNotes") (EFieldAccess (EVar "front") "jfNotes")) (EVar "cj")) (EVar "hasErr")))))
(DFunDef false "jsonEnvelope" ((PVar "front") (PVar "mods") (PVar "buckets")) (EBlock (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EApp (EApp (EApp (EApp (EVar "cjGraphParts") (EFieldAccess (EVar "front") "jfEntry")) (EFieldAccess (EVar "front") "jfStdlibDir")) (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "mods"))) (EVar "buckets"))) (DoExpr (ETuple (EApp (EApp (EVar "cjWithOverrideNotes") (EFieldAccess (EVar "front") "jfNotes")) (EVar "cj")) (EVar "hasErr")))))
(DTypeSig true "jsonFrontKey" (TyFun (TyCon "JsonFront") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "jsonFrontKey" ((PVar "front") (PList PWild) PWild) (EFieldAccess (EVar "front") "jfEntry"))
(DFunDef false "jsonFrontKey" ((PVar "front") PWild (PVar "path")) (EApp (EApp (EVar "relDiagPath") (EApp (EVar "dirOf") (EFieldAccess (EVar "front") "jfStdlibDir"))) (EVar "path")))
(DTypeSig false "mainRefusalJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "CheckJson"))))))
(DFunDef false "mainRefusalJson" ((PVar "entry") (PVar "mods")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "splitLast") (EVar "mods"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PRec "LoadedDecls" ((rf "decls" None)) true)) () (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EVar "CjParts") (EVar "entry")) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "entry")) (fa "source" (EApp (EVar "readFileSafe") (EVar "entry"))) (fa "diags" (EListLit (EVar "d"))))))))) (EApp (EVar "mainEntryError") (EVar "decls"))))))))
(DTypeSig true "writeDiagJson" (TyFun (TyCon "String") (TyFun (TyCon "CheckJson") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeDiagJson" ((PVar "path") (PVar "cj")) (EBlock (DoLet false false (PVar "key") (EMatch (EVar "cj") (arm (PCon "CjParts" (PVar "k") PWild) () (EVar "k")) (arm (PCon "CjRendered" PWild) () (ELit (LString ""))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "render") (EApp (EVar "JString") (EVar "key"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "ppCheckJson") (EVar "cj")))) (ELit (LString "")))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not write the diagnostics envelope to ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig true "readDiagJson" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "readDiagJson" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "text"))) (ELam ((PVar "i")) (EMatch (EApp (EVar "parse") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "text"))) (arm (PCon "Ok" (PCon "JString" (PVar "key"))) () (EApp (EVar "Some") (ETuple (EVar "key") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))))) (arm PWild () (EVar "None"))))))))
(DTypeSig true "envelopeWithNotes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "envelopeWithNotes" (PWild (PList) (PVar "envelope")) (EVar "envelope"))
(DFunDef false "envelopeWithNotes" ((PVar "key") (PVar "notes") (PVar "envelope")) (EMatch (EApp (EVar "parse") (EVar "envelope")) (arm (PCon "Ok" (PCon "JObject" (PVar "members"))) () (EApp (EVar "render") (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EApp (EApp (EVar "filesWithNotes") (EVar "key")) (EVar "notes"))) (EApp (EVar "toList") (EVar "members"))))))) (arm PWild () (EVar "envelope"))))
(DTypeSig false "filesWithNotes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyTuple (TyCon "String") (TyCon "Json")) (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "filesWithNotes" ((PVar "key") (PVar "notes") (PTuple (PLit (LString "files")) (PCon "JArray" (PVar "files")))) (ETuple (ELit (LString "files")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EVar "foldNotesInto") (EVar "key")) (EVar "notes")) (EApp (EVar "toList") (EVar "files")))))))
(DFunDef false "filesWithNotes" (PWild PWild (PVar "member")) (EVar "member"))
(DTypeSig false "foldNotesInto" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "Json"))))))
(DFunDef false "foldNotesInto" ((PVar "key") (PVar "notes") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "file") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "fileWithNotes") (EVar "key")) (EVar "notes")) (EVar "file")) (arm (PCon "Some" (PVar "folded")) () (EBinOp "::" (EVar "folded") (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (EVar "file") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "fileWithNotes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json"))))))
(DFunDef false "fileWithNotes" ((PVar "key") (PVar "notes") (PCon "JObject" (PVar "members"))) (EMatch (EApp (EVar "toList") (EVar "members")) (arm (PList (PTuple (PLit (LString "file")) (PCon "JString" (PVar "p"))) (PTuple (PLit (LString "diagnostics")) (PCon "JArray" (PVar "ds")))) () (EIf (EBinOp "==" (EVar "p") (EVar "key")) (EApp (EVar "Some") (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "p"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EVar "toList") (EVar "ds")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "cjDiagnostic") (EVar "p")) (ELit (LString "")))) (EVar "notes")))))))))) (EVar "None"))) (arm PWild () (EVar "None"))))
(DFunDef false "fileWithNotes" (PWild PWild PWild) (EVar "None"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailureDiags" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "parse" false) (mem "render" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false) (mem "parseLocatedResult" false) (mem "ParseError" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "resolveFile" false) (mem "resolveGraph" false) (mem "resolvedErrorsByFile" false) (mem "resolvedErrors" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClasses" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FileDiags" true) (mem "Diag" false) (mem "TextJudge" false) (mem "emitOverrideNotes" false) (mem "guardedFrontWalk" false) (mem "siblingPairsOf" false) (mem "loadErrorDiags" false) (mem "ppResolveErrorsByFile" false) (mem "surfaceErrors" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "hintResErrorPairs" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "readFileSafe" false) (mem "ppDiagsOrBare" false) (mem "ppDiagCliLines" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjDiagnostic" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "relDiagPath" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainEntryError" false) (mem "ppMainEntryError" false))))
(DUse false (UseGroup ("driver" "check_json") ((mem "CheckJson" true) (mem "cjGraphParts" false) (mem "cjLoadFailure" false) (mem "cjSingleParts" false) (mem "cjWithOverrideNotes" false) (mem "ppCheckJson" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false) (mem "idAndPath" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "ModuleParser" false) (mem "loadProgramFilesUsing" false) (mem "loadProgramFilesLocatedE" false) (mem "loadProgramFilesLocatedNotesE" false))))
(DUse false (UseGroup ("driver" "override_notes") ((mem "OverrideNote" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "projectTrust" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitLast" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("tools" "target_check") ((mem "foldTargetDiags" false))))
(DTypeSig true "ppParseError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyCon "String")))))
(DFunDef false "ppParseError" ((PVar "src") (PVar "file") (PVar "e")) (EApp (EApp (EApp (EVar "ppDiagsOrBare") (EVar "src")) (EVar "file")) (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "file")) (EVar "src")) (EVar "e"))))
(DTypeSig false "fileErrorText" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "fileErrorText" ((PVar "judge") (PVar "src") (PVar "file") (PVar "e")) (EApp (EApp (EApp (EVar "ppDiagsOrBare") (EVar "src")) (EVar "file")) (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EApp (EVar "judge") (EVar "file"))) (EVar "file")) (EVar "src")) (EVar "e"))))
(DTypeSig true "loadFailureText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "loadFailureText" ((PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "lerr")) (EApp (EApp (EApp (EApp (EApp (EVar "loadFailureTextBy") (EApp (EVar "judgeText") (EVar "stdlibDir"))) (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))
(DTypeSig true "loadFailureTextBy" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "loadFailureTextBy" ((PVar "judge") (PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "lerr")) (EBlock (DoLet false false (PVar "failed") (EApp (EApp (EApp (EApp (EApp (EVar "loadFailureDiags") (EVar "judge")) (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr"))) (DoExpr (EApp (EApp (EApp (EVar "ppDiagsOrBare") (EFieldAccess (EVar "failed") "source")) (EFieldAccess (EVar "failed") "path")) (EFieldAccess (EVar "failed") "diags")))))
(DTypeSig true "loadFailureDiags" (TyFun (TyCon "TextJudge") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "FileDiags"))))))))
(DFunDef false "loadFailureDiags" ((PVar "judge") (PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "lerr")) (EMatch (ETuple (EVar "lerr") (EApp (EVar "parseResult") (EVar "tsrc"))) (arm (PTuple (PCon "LoadParseFailed" PWild PWild PWild) PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorDiags") (EVar "judge")) (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "lerr"))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (EVar "tsrc")) (fa "diags" (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EApp (EVar "judge") (EVar "target"))) (EVar "target")) (EVar "tsrc")) (EVar "e")))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorDiags") (EVar "judge")) (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))))
(DTypeSig true "entryParseErrorText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "entryParseErrorText" ((PVar "stdlibDir") (PVar "tsrc") (PVar "target") (PVar "roots") (PVar "e")) (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EVar "fileErrorText") (EApp (EVar "judgeText") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "e")))))
(DTypeSig false "frontGateEnv" (TyCon "String"))
(DFunDef false "frontGateEnv" () (ELit (LString "MEDAKA_FRONT_GATE")))
(DTypeSig false "frontGateAssignment" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "frontGateAssignment" ((PCon "True")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "frontGateEnv"))) (ELit (LString "=allow-internal"))))
(DFunDef false "frontGateAssignment" ((PCon "False")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "frontGateEnv"))) (ELit (LString "=1"))))
(DTypeSig true "frontGateOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "frontGateOfEnv" (PWild) (EMatch (EApp (EVar "getEnv") (EVar "frontGateEnv")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PCon "Some" (PLit (LString "allow-internal"))) () (EApp (EVar "Some") (EVar "True"))) (arm (PCon "Some" PWild) () (EApp (EVar "Some") (EVar "False")))))
(DData Public "FrontGraph" () ((variant "FrontGraph" (ConNamed (field "fgRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "fgMods" (TyApp (TyCon "List") (TyCon "LoadedDecls"))) (field "fgResolved" (TyCon "ResolvedProgram"))))) ())
(DTypeSig true "frontGate" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FrontGraph")))))))))
(DFunDef false "frontGate" ((PVar "allowInternal") (PVar "stdlibDir") (PVar "rsrc") (PVar "csrc") (PVar "entry")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "frontGateUsing") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "allowInternal")) (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) (EVar "entry")))
(DTypeSig true "frontGateUsing" (TyFun (TyCon "ModuleParser") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FrontGraph"))))))))))
(DFunDef false "frontGateUsing" ((PVar "parser") (PVar "allowInternal") (PVar "stdlibDir") (PVar "rsrc") (PVar "csrc") (PVar "entry")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EVar "parser")) (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadRefusal") (EVar "stdlibDir")) (EVar "entry")) (EVar "lerr")))) (arm (PCon "Ok" (PTuple (PVar "mods") (PVar "notes"))) () (EBlock (DoExpr (EApp (EVar "emitOverrideNotes") (EVar "notes"))) (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "mods"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "entry")) (EVar "roots")) (EVar "stdlibDir")) (EVar "pairs"))) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gateResolve") (EVar "allowInternal")) (EVar "trusted")) (EVar "classes")) (EVar "rsrc")) (EVar "csrc")) (EVar "roots")) (EVar "mods"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "resolveRefusal") (EVar "roots")) (EVar "entry")) (EVar "mods")) (EVar "resolved")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "mainRefusal") (EVar "entry")) (EVar "pairs")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EApp (EVar "Ok") (ERecordCreate "FrontGraph" ((fa "fgRoots" (EVar "roots")) (fa "fgMods" (EVar "mods")) (fa "fgResolved" (EVar "resolved"))))))))))))))))
(DTypeSig false "gateResolve" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TrustClasses") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "ResolvedProgram"))))))))))
(DFunDef false "gateResolve" ((PVar "allowInternal") (PVar "trusted") (PVar "classes") (PVar "rsrc") (PVar "csrc") PWild (PList (PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "decls" (PVar "raw"))) true))) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EVar "allowInternal")) (EVar "trusted")) (EVar "classes")) (EListLit)) (EVar "rsrc")) (EVar "csrc"))) (DoExpr (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EVar "mid")) (EApp (EApp (EVar "desugarIn") (EVar "mid")) (EVar "raw"))))))
(DFunDef false "gateResolve" ((PVar "allowInternal") (PVar "trusted") (PVar "classes") (PVar "rsrc") (PVar "csrc") (PVar "roots") (PVar "mods")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EVar "allowInternal")) (EVar "trusted")) (EVar "classes")) (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (EVar "rsrc")) (EVar "csrc"))) (DoExpr (EApp (EApp (EVar "resolveGraph") (EVar "walk")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "modId") (EApp (EApp (EVar "desugarIn") (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "decls"))))) (EVar "mods"))))))
(DTypeSig false "loadRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "loadRefusal" ((PVar "stdlibDir") (PVar "entry") (PVar "lerr")) (EMatch (EApp (EVar "readSource") (EVar "entry")) (arm (PCon "Err" (PVar "e")) () (EVar "e")) (arm (PCon "Ok" (PVar "tsrc")) () (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "entry")) (EVar "lerr")))))
(DTypeSig true "resolveRefusal" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "resolveRefusal" ((PVar "roots") (PVar "entry") (PList (PRec "LoadedDecls" ((rf "decls" (PVar "raw"))) true)) (PVar "resolved")) (EBlock (DoLet false false (PVar "errs") (EApp (EApp (EApp (EVar "surfaceErrors") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EVar "raw")) (EApp (EVar "resolvedErrors") (EVar "resolved")))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EVar "None")) (arm PWild () (EBlock (DoLet false false (PVar "lines") (EApp (EVar "srcLinesArr") (EApp (EVar "entrySource") (EVar "entry")))) (DoExpr (EApp (EVar "Some") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EVar "lines")) (EVar "entry"))) (EVar "errs")))))))))))
(DFunDef false "resolveRefusal" ((PVar "roots") PWild (PVar "mods") (PVar "resolved")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "ppResolveErrorsByFile") (EApp (EApp (EVar "hintResErrorPairs") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EMethodRef "map") (EVar "idAndPath")) (EVar "mods"))) (EVar "resolved"))))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EVar "text"))))))
(DTypeSig false "mainRefusal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "mainRefusal" ((PVar "entry") (PVar "pairs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "splitLast") (EVar "pairs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PTuple PWild (PVar "decls"))) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "ppMainEntryError") (EApp (EVar "entrySource") (EVar "entry"))) (EVar "entry")) (EVar "d")))) (EApp (EVar "mainEntryError") (EVar "decls"))))))))
(DTypeSig false "entrySource" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "entrySource" ((PVar "entry")) (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "entry"))))
(DData Public "GateAsk" () ((variant "GateAsk" (ConNamed (field "askAllowInternal" (TyCon "Bool")) (field "askDiagJson" (TyCon "Bool"))))) ())
(DTypeSig false "diagJsonEnv" (TyCon "String"))
(DFunDef false "diagJsonEnv" () (ELit (LString "MEDAKA_DIAG_JSON")))
(DTypeSig false "gateAckEnv" (TyCon "String"))
(DFunDef false "gateAckEnv" () (ELit (LString "MEDAKA_FRONT_GATE_ACK")))
(DTypeSig true "gateAssignments" (TyFun (TyCon "GateAsk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "gateAssignments" ((PVar "ask") (PVar "diagPath") (PVar "ackPath")) (EListLit (EApp (EVar "frontGateAssignment") (EFieldAccess (EVar "ask") "askAllowInternal")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "diagJsonEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EVar "diagPath") (ELit (LString ""))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gateAckEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "ackPath"))) (ELit (LString "")))))
(DTypeSig true "noGateAssignments" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "noGateAssignments" () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "frontGateEnv"))) (ELit (LString "="))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "diagJsonEnv"))) (ELit (LString "="))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "gateAckEnv"))) (ELit (LString "=")))))
(DTypeSig true "writeGateAck" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "writeGateAck" (PWild) (EMatch (EApp (EVar "getEnv") (EVar "gateAckEnv")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PLit (LString ""))) () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "ran\n"))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not write the gate acknowledgement to ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig true "diagJsonPathOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "diagJsonPathOfEnv" (PWild) (EMatch (EApp (EVar "getEnv") (EVar "diagJsonEnv")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PCon "Some" (PVar "p")) () (EApp (EVar "Some") (EVar "p")))))
(DData Public "JsonFront" () ((variant "JsonFront" (ConNamed (field "jfEntry" (TyCon "String")) (field "jfStdlibDir" (TyCon "String")) (field "jfRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "jfAllowInternal" (TyCon "Bool")) (field "jfTrusted" (TyApp (TyCon "List") (TyCon "String"))) (field "jfClasses" (TyCon "TrustClasses")) (field "jfNotes" (TyApp (TyCon "List") (TyCon "OverrideNote")))))) ())
(DTypeSig true "frontGateJson" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "CheckJson")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyCon "JsonFront"))))))))
(DFunDef false "frontGateJson" ((PVar "allowInternal") (PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedNotesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EVar "cjLoadFailure") (EApp (EVar "judgeText") (EVar "stdlibDir"))) (EVar "entry")) (EApp (EVar "readFileSafe") (EVar "entry"))) (EVar "stdlibDir")) (EVar "lerr")))) (arm (PCon "Ok" (PTuple (PVar "mods") (PVar "notes"))) () (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "mods"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "entry")) (EVar "roots")) (EVar "stdlibDir")) (EVar "pairs"))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "mods") (ERecordCreate "JsonFront" ((fa "jfEntry" (EVar "entry")) (fa "jfStdlibDir" (EVar "stdlibDir")) (fa "jfRoots" (EVar "roots")) (fa "jfAllowInternal" (EVar "allowInternal")) (fa "jfTrusted" (EVar "trusted")) (fa "jfClasses" (EVar "classes")) (fa "jfNotes" (EVar "notes")))))))))))))
(DTypeSig true "frontJsonVerdict" (TyFun (TyCon "JsonFront") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "CheckJson")) (TyCon "CheckJson"))))))))
(DFunDef false "frontJsonVerdict" ((PVar "front") (PVar "mods") (PVar "buckets") (PVar "refusal")) (EBlock (DoLet false false (PVar "entry") (EFieldAccess (EVar "front") "jfEntry")) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EApp (EApp (EApp (EVar "jsonEnvelope") (EVar "front")) (EVar "mods")) (EVar "buckets"))) (DoExpr (EIf (EVar "hasErr") (EApp (EVar "Err") (EVar "cj")) (EMatch (EApp (EApp (EVar "mainRefusalJson") (EVar "entry")) (EVar "mods")) (arm (PCon "Some" (PVar "refused")) () (EApp (EVar "Err") (EVar "refused"))) (arm (PCon "None") () (EMatch (ETuple (EVar "refusal") (EVar "cj")) (arm (PTuple (PList) PWild) () (EApp (EVar "Ok") (EVar "cj"))) (arm (PTuple (PVar "ds") (PCon "CjParts" (PVar "key") (PVar "files"))) () (EApp (EVar "Err") (EApp (EApp (EVar "CjParts") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "foldTargetDiags") (EVar "key")) (EApp (EVar "readFileSafe") (EVar "key"))) (EVar "ds")) (EVar "files"))))) (arm PWild () (EApp (EVar "Ok") (EVar "cj"))))))))))
(DTypeSig true "jsonEnvelope" (TyFun (TyCon "JsonFront") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyCon "CheckJson") (TyCon "Bool")))))))
(DFunDef false "jsonEnvelope" ((PVar "front") (PList (PRec "LoadedDecls" ((rf "decls" (PVar "raw"))) true)) (PVar "buckets")) (EBlock (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EApp (EApp (EApp (EApp (EVar "cjSingleParts") (EFieldAccess (EVar "front") "jfEntry")) (EApp (EVar "readFileSafe") (EFieldAccess (EVar "front") "jfEntry"))) (EVar "raw")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "buckets")))) (DoExpr (ETuple (EApp (EApp (EVar "cjWithOverrideNotes") (EFieldAccess (EVar "front") "jfNotes")) (EVar "cj")) (EVar "hasErr")))))
(DFunDef false "jsonEnvelope" ((PVar "front") (PVar "mods") (PVar "buckets")) (EBlock (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EApp (EApp (EApp (EApp (EVar "cjGraphParts") (EFieldAccess (EVar "front") "jfEntry")) (EFieldAccess (EVar "front") "jfStdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "mods"))) (EVar "buckets"))) (DoExpr (ETuple (EApp (EApp (EVar "cjWithOverrideNotes") (EFieldAccess (EVar "front") "jfNotes")) (EVar "cj")) (EVar "hasErr")))))
(DTypeSig true "jsonFrontKey" (TyFun (TyCon "JsonFront") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "jsonFrontKey" ((PVar "front") (PList PWild) PWild) (EFieldAccess (EVar "front") "jfEntry"))
(DFunDef false "jsonFrontKey" ((PVar "front") PWild (PVar "path")) (EApp (EApp (EVar "relDiagPath") (EApp (EVar "dirOf") (EFieldAccess (EVar "front") "jfStdlibDir"))) (EVar "path")))
(DTypeSig false "mainRefusalJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "CheckJson"))))))
(DFunDef false "mainRefusalJson" ((PVar "entry") (PVar "mods")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "splitLast") (EVar "mods"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PRec "LoadedDecls" ((rf "decls" None)) true)) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EVar "CjParts") (EVar "entry")) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "entry")) (fa "source" (EApp (EVar "readFileSafe") (EVar "entry"))) (fa "diags" (EListLit (EVar "d"))))))))) (EApp (EVar "mainEntryError") (EVar "decls"))))))))
(DTypeSig true "writeDiagJson" (TyFun (TyCon "String") (TyFun (TyCon "CheckJson") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeDiagJson" ((PVar "path") (PVar "cj")) (EBlock (DoLet false false (PVar "key") (EMatch (EVar "cj") (arm (PCon "CjParts" (PVar "k") PWild) () (EVar "k")) (arm (PCon "CjRendered" PWild) () (ELit (LString ""))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "render") (EApp (EVar "JString") (EVar "key"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "ppCheckJson") (EVar "cj")))) (ELit (LString "")))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not write the diagnostics envelope to ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig true "readDiagJson" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "readDiagJson" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "text"))) (ELam ((PVar "i")) (EMatch (EApp (EVar "parse") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "text"))) (arm (PCon "Ok" (PCon "JString" (PVar "key"))) () (EApp (EVar "Some") (ETuple (EVar "key") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))))) (arm PWild () (EVar "None"))))))))
(DTypeSig true "envelopeWithNotes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "envelopeWithNotes" (PWild (PList) (PVar "envelope")) (EVar "envelope"))
(DFunDef false "envelopeWithNotes" ((PVar "key") (PVar "notes") (PVar "envelope")) (EMatch (EApp (EVar "parse") (EVar "envelope")) (arm (PCon "Ok" (PCon "JObject" (PVar "members"))) () (EApp (EVar "render") (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "filesWithNotes") (EVar "key")) (EVar "notes"))) (EApp (EMethodRef "toList") (EVar "members"))))))) (arm PWild () (EVar "envelope"))))
(DTypeSig false "filesWithNotes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyTuple (TyCon "String") (TyCon "Json")) (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "filesWithNotes" ((PVar "key") (PVar "notes") (PTuple (PLit (LString "files")) (PCon "JArray" (PVar "files")))) (ETuple (ELit (LString "files")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EVar "foldNotesInto") (EVar "key")) (EVar "notes")) (EApp (EMethodRef "toList") (EVar "files")))))))
(DFunDef false "filesWithNotes" (PWild PWild (PVar "member")) (EVar "member"))
(DTypeSig false "foldNotesInto" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "Json"))))))
(DFunDef false "foldNotesInto" ((PVar "key") (PVar "notes") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "file") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "fileWithNotes") (EVar "key")) (EVar "notes")) (EVar "file")) (arm (PCon "Some" (PVar "folded")) () (EBinOp "::" (EVar "folded") (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (EVar "file") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "fileWithNotes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json"))))))
(DFunDef false "fileWithNotes" ((PVar "key") (PVar "notes") (PCon "JObject" (PVar "members"))) (EMatch (EApp (EMethodRef "toList") (EVar "members")) (arm (PList (PTuple (PLit (LString "file")) (PCon "JString" (PVar "p"))) (PTuple (PLit (LString "diagnostics")) (PCon "JArray" (PVar "ds")))) () (EIf (EBinOp "==" (EVar "p") (EVar "key")) (EApp (EVar "Some") (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "p"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "ds")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "cjDiagnostic") (EVar "p")) (ELit (LString "")))) (EVar "notes")))))))))) (EVar "None"))) (arm PWild () (EVar "None"))))
(DFunDef false "fileWithNotes" (PWild PWild PWild) (EVar "None"))
