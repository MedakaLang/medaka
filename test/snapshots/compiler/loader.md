# META
source_lines=407
stages=DESUGAR,MARK
# SOURCE
-- The program an entry file reaches through its imports, its modules in dependency
-- order with the entry last.  An import cycle is an error.
--
-- One walk (`visitModF`) serves every load, which differ in the parser they give it
-- and in what they hand back.  A load judges the package graph first
-- (`driver.load_graph`), fixes what ids are minted against (`driver.module_mint`), and
-- then follows each import to its file (`driver.import_edges`).  What it read is
-- recorded in `driver.load_records`, and why it failed is a `driver.load_error`.
--
-- Every load takes `read`, which gives the text that stands for a file on disk: an
-- editor's unsaved buffer, or a text the verb has read already.  `None` reads the file.

import support.stage_count.{stageBump}
import support.region.{RegionSite(..), withRegion}
import support.path.{baseOf}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omHasKey,
  omInsert,
}
import frontend.ast.{Decl(..), ModuleId(..), moduleKey}
import frontend.parser.{
  ParseError,
  parseResult,
  parseLocatedResult,
}
import driver.package_graph.{
  ImportTarget(..), PackageGraph, realPathsOf, contextOf, resolveImport
}
import list.{head}
import support.util.{
  reverseL,
}

import driver.entry_file.{entryDirectory, entryUnderRoots, entryUnder}
import driver.import_edges.{ImportEdge(..), importEdges, rewriteDecls}
import driver.import_faults.{
  cycleChain, selfImportClause, joinArrow, importSiteOf, testImportViolation,
  missingImport
}
import driver.load_error.{LoadError(..), loadErrorMessage}
import driver.load_graph.{GraphJudged(..), judgeGraphOfTyped}
import driver.load_records.{
  noteLoadedSource, noteLoadedHome, noteLoadedName, LoadedDecls(..), idAndDecls,
  settleLoad
}
import driver.module_mint.{MintScope, mintScopeIn, mintEntry, projectName}
import driver.module_path.{moduleIdOfPath}
import driver.override_notes.{OverrideNote(..), overrideNotesOf}
import driver.parse_memo.{parseCachedWith, retainParsed}
import driver.project_manifest.{readDeps}
import driver.search_roots.{findProjectRootOrSelf}
import driver.source_read.{readTargetE, sourceNotUtf8Message}

-- Parses the text given second, of the file given first.  The path only selects a
-- parser or a saved tree: the text may be an unsaved buffer's.
export type ModuleParser = String -> String -> <IO> Result ParseError (List Decl)

-- The declarations of the module at [path], from the text `read` gives or from disk.
readModuleAt : ModuleParser ->
  (String -> <FileRead> Option String) ->
  String ->
  <IO> Result LoadError (List Decl)
readModuleAt parseFn read path = match read path
  Some src => parsedModule parseFn path src
  None => match readTargetE path
    Err None => Err (LoadMsg (sourceNotUtf8Message path))
    Err (Some e) => Err (LoadMsg "\{path}: \{e}")
    Ok src => parsedModule parseFn path src

-- Records the text of the module at [path] and parses it.
parsedModule : ModuleParser ->
  String ->
  String ->
  <IO> Result LoadError (List Decl)
parsedModule parseFn path src =
  noteLoadedSource path src
  withRegion ParseModule (_ =>
    mapErr (LoadParseFailed path src) (parseFn path src))

-- The program of [entry] read from disk, its modules without their paths, with the
-- failure as text.
export
loadProgram : String ->
  List String ->
  <IO> Result String (List (String, List Decl))
loadProgram entry roots = mapErr loadErrorMessage (loadProgramE entry roots)

-- `loadProgram` with the failure as data.
loadProgramE : String ->
  List String ->
  <IO> Result LoadError (List (String, List Decl))
loadProgramE entry roots =
  map (mods => map idAndDecls mods) (loadProgramFilesE (_ => None) entry roots)

-- The modules a walk has loaded: their keys (`moduleKey`), and each with its file and
-- declarations, newest first, so a module stands before those it imports.
data Walked = Walked { wkSeen : OrdMap Unit, wkLoaded : List LoadedDecls }

-- What every step of one walk reads: how a module's text is parsed, what stands for a file
-- on disk, how ids are minted, the package graph, and the load's roots.
data ModuleWalk = ModuleWalk {
  parseFn : ModuleParser,
  read : String -> <FileRead> Option String,
  scope : MintScope,
  graph : PackageGraph,
  roots : List String,
}

-- Visit one import edge of [importer].  The import was resolved, and is judged
-- here, before the walk asks whether its target is already loaded: an import
-- that does not resolve fails even when another module of the same id is.
visitModF : ModuleWalk ->
  List ModuleId ->
  Walked ->
  String ->
  ImportEdge ->
  <IO> Result LoadError Walked
visitModF walk stack walked importer edge =
  match testImportViolation walk.scope.real importer edge
    Some e => Err e
    None => visitModChecked walk stack walked importer edge

-- `visitModF` after the test-import check, which runs on every import edge,
-- including edges to an already-visited module.  The module's own imports
-- resolve from the context of the package that owns the edge's context root.
visitModChecked : ModuleWalk ->
  List ModuleId ->
  Walked ->
  String ->
  ImportEdge ->
  <IO> Result LoadError Walked
visitModChecked walk _ _ importer (EdgeMissing written root target) =
  Err (missingImport walk.graph walk.roots importer written root target)
visitModChecked _ _ walked _ EdgeToPrelude = Ok walked
visitModChecked walk stack walked importer (EdgeTo { written, id, file, contextRoot, homeRoot }) =
  let ModuleWalk { scope, graph, roots, ... } = walk
  let key = moduleKey id
  if omHasKey key walked.wkSeen then
    Ok walked
  else if elem id stack then
    let aside = match stack
      top :: _ if top == id => selfImportClause roots written file
      _ => ""
    Err
      (LoadCycle
        "cyclic dependency: \{joinArrow (cycleChain key (map moduleKey stack))}\{aside}"
        importer
        (importSiteOf importer written))
  else do
    prog <- readModuleAt walk.parseFn walk.read file
    let _ = noteLoadedHome key file homeRoot
    let _ = noteLoadedName key (projectName scope id)
    let ctx = contextOf graph contextRoot
    let edges = importEdges scope graph roots contextRoot ctx prog
    let prog2 = rewriteDecls edges prog
    map
      (under => Walked {
        wkSeen = omInsert key () under.wkSeen,
        wkLoaded =
          LoadedDecls { modId = key, path = file, decls = prog2 }
            :: under.wkLoaded,
      })
      (visitModsF walk (id :: stack) walked file edges)

visitModsF : ModuleWalk ->
  List ModuleId ->
  Walked ->
  String ->
  List ImportEdge ->
  <IO> Result LoadError Walked
visitModsF walk stack walked0 importer xs0 = go walked0 xs0
  where
    go walked [] = Ok walked
    go walked (e :: es) = match visitModF walk stack walked importer e
      Err err => Err err
      Ok walked2 => go walked2 es

-- The walk from the entry file over [roots]: the load's package graph first,
-- whose faults fail the load, then the entry's own edge.  The entry is the
-- file `entryFileOf` names, the file the user typed or its real file, so it is
-- read from that path when it lies under a root, even when its id reads as
-- another file (`probe.perm.mdk` is not `probe/perm.mdk`); otherwise its id is
-- resolved like an import from the entry's package.
walkFromEntry : ModuleParser ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List LoadedDecls, List OverrideNote)
walkFromEntry parseFn read typed roots =
  (walkJudged parseFn read typed roots).jwWalked

-- `walkFromEntry` beside the judgement of the load's package graph: the walk's
-- result has no graph when the walk fails after a valid one.
walkJudged : ModuleParser ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> JudgedWalk
walkJudged parseFn read typed roots =
  let judged = judgeGraphOfTyped roots typed
  match judged.gjResult
    Err e => JudgedWalk { jwJudged = judged, jwWalked = Err e }
    Ok (entry, graph) => JudgedWalk {
      jwJudged = judged,
      jwWalked = match namelessFault entry
        Some e => Err e
        None => walkGraph parseFn read roots entry graph,
    }

-- The fault of an entry file named `.mdk`: the module it would be has no name.
export
namelessFault : String -> Option LoadError
namelessFault entry =
  if baseOf entry == ".mdk" then
    Some
      (LoadMsg
        "\{entry}: a source file needs a name before `.mdk`; rename it, for example to `main.mdk`")
  else
    None

walkGraph : ModuleParser ->
  (String -> <FileRead> Option String) ->
  List String ->
  String ->
  PackageGraph ->
  <IO> Result LoadError (List LoadedDecls, List OverrideNote)
walkGraph parseFn read roots entry graph =
  let deps = match entryDirectory entry
    Some dir => readDeps (findProjectRootOrSelf dir)
    None => []
  let scope = mintScopeIn (realPathsOf graph) deps roots
  let spelled = moduleIdOfPath roots entry
  -- An entry that is no file but that [read] serves lies where its path says.
  let held = match entryUnderRoots roots entry
    None => match find (r => entryUnder r entry) roots
      Some root if isSome (read entry) => Some (entry, root)
      _ => None
    found => found
  let target = match held
    Some (path, root) => Found path root
    None => match head roots
      Some first => resolveImport (contextOf graph first) spelled
      None => NotFound
  let edge = match target
    Found path root => EdgeTo {
      written = spelled,
      nested = False,
      id = mintEntry scope roots entry path root,
      file = path,
      contextRoot = root,
      homeRoot = match entryDirectory entry
        Some _ => root
        None => "",
    }
    _ => EdgeMissing spelled "" target
  map
    (walked => (reverseL walked.wkLoaded, overrideNotesOf graph))
    (visitModF
      ModuleWalk { parseFn, read, scope, graph, roots }
      []
      Walked { wkSeen = omEmpty, wkLoaded = [] }
      ""
      edge)

-- A walk from the entry beside the judgement of the package graph it ran over.
data JudgedWalk = JudgedWalk {
  jwJudged : GraphJudged,
  jwWalked : Result LoadError (List LoadedDecls, List OverrideNote),
}

-- What one load made: its result, the text of every file it read by the path it
-- named the file at, and the judgement of its package graph, whatever the walk
-- then did.
public export data JudgedLoad = JudgedLoad {
  jlResult : Result LoadError (List LoadedDecls, List OverrideNote),
  jlSources : OrdMap String,
  jlJudged : GraphJudged,
}

-- A walk's result as the loaders return it: the modules, with the source records
-- narrowed to them, and the requirements the root manifest replaced.
finishLoad : Result LoadError (List LoadedDecls, List OverrideNote) ->
  Result LoadError (List LoadedDecls, List OverrideNote)
finishLoad (Ok (acc, notes)) =
  let _ = settleLoad acc
  Ok (acc, notes)
finishLoad (Err e) = Err e

-- A load's result without its notes: what every loader that prints none returns.
withoutNotes : Result LoadError (List LoadedDecls, List OverrideNote) ->
  Result LoadError (List LoadedDecls)
withoutNotes = map fst

-- The program of [entry], whose expressions carry no locations.
export
loadProgramFilesE : (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List LoadedDecls)
loadProgramFilesE read entry roots =
  stageBump "load.plain"
  walkFromEntry (_ src => parseResult src) read entry roots
    |> finishLoad
    |> withoutNotes

-- `loadProgramFilesE` whose expressions carry their locations, for a caller that
-- renders diagnostics.
export
loadProgramFilesLocatedE : (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List LoadedDecls)
loadProgramFilesLocatedE read entry roots =
  withoutNotes (loadProgramFilesLocatedNotesE read entry roots)

-- `loadProgramFilesLocatedE` also handing back the requirements the root
-- manifest replaced, for a surface that prints them.
export
loadProgramFilesLocatedNotesE : (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List LoadedDecls, List OverrideNote)
loadProgramFilesLocatedNotesE read entry roots =
  loadProgramFilesUsing (_ src => parseLocatedResult src) read entry roots

-- `loadProgramFilesLocatedNotesE` with the parser given.
export
loadProgramFilesUsing : ModuleParser ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List LoadedDecls, List OverrideNote)
loadProgramFilesUsing parseModule read entry roots =
  stageBump "load.located"
  finishLoad (walkFromEntry parseModule read entry roots)

-- `finishLoad` for a walk that parsed through the memo: the memo narrows to the
-- sources the returned modules were parsed from.
finishCachedLoad : Ref (OrdMap (List Decl)) ->
  Result LoadError (List LoadedDecls, List OverrideNote) ->
  Result LoadError (List LoadedDecls, List OverrideNote)
finishCachedLoad parseCacheRef (Ok (acc, notes)) =
  retainParsed parseCacheRef (settleLoad acc)
  Ok (acc, notes)
finishCachedLoad _ (Err e) = Err e

-- `loadProgramFilesLocatedE` parsing through the memo a session keeps
-- (`driver.parse_memo`).
export
loadProgramFilesLocatedCachedE : Ref (OrdMap (List Decl)) ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List LoadedDecls)
loadProgramFilesLocatedCachedE parseCacheRef read entry roots =
  withoutNotes
    (loadProgramFilesLocatedCachedNotesE
      (_ src => parseLocatedResult src)
      parseCacheRef
      read
      entry
      roots)

-- `loadProgramFilesLocatedCachedE` also handing back the requirements the root
-- manifest replaced.
export
loadProgramFilesLocatedCachedNotesE : ModuleParser ->
  Ref (OrdMap (List Decl)) ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List LoadedDecls, List OverrideNote)
loadProgramFilesLocatedCachedNotesE parser parseCacheRef read entry roots =
  stageBump "load.cached"
  finishCachedLoad
    parseCacheRef
    (walkFromEntry
      (path src => parseCachedWith (parser path) parseCacheRef src)
      read
      entry
      roots)

-- `loadProgramFilesLocatedCachedNotesE` also handing back the sources it read and the
-- judgement of the load's package graph, whatever the module walk then did.
export
loadProgramFilesLocatedCachedSourcesJudgedE : ModuleParser ->
  Ref (OrdMap (List Decl)) ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> JudgedLoad
loadProgramFilesLocatedCachedSourcesJudgedE parser parseCacheRef read entry roots =
  let sources = Ref omEmpty
  let parse =
    path src =>
      sources := omInsert path src !sources
      parseCachedWith (parser path) parseCacheRef src
  stageBump "load.cached"
  let walk = walkJudged parse read entry roots
  let result = finishCachedLoad parseCacheRef walk.jwWalked
  JudgedLoad {
    jlResult = result,
    jlSources = !sources,
    jlJudged = walk.jwJudged,
  }
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "region") ((mem "RegionSite" true) (mem "withRegion" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ModuleId" true) (mem "moduleKey" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseResult" false) (mem "parseLocatedResult" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true) (mem "PackageGraph" false) (mem "realPathsOf" false) (mem "contextOf" false) (mem "resolveImport" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "entryDirectory" false) (mem "entryUnderRoots" false) (mem "entryUnder" false))))
(DUse false (UseGroup ("driver" "import_edges") ((mem "ImportEdge" true) (mem "importEdges" false) (mem "rewriteDecls" false))))
(DUse false (UseGroup ("driver" "import_faults") ((mem "cycleChain" false) (mem "selfImportClause" false) (mem "joinArrow" false) (mem "importSiteOf" false) (mem "testImportViolation" false) (mem "missingImport" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true) (mem "loadErrorMessage" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "GraphJudged" true) (mem "judgeGraphOfTyped" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "noteLoadedSource" false) (mem "noteLoadedHome" false) (mem "noteLoadedName" false) (mem "LoadedDecls" true) (mem "idAndDecls" false) (mem "settleLoad" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "MintScope" false) (mem "mintScopeIn" false) (mem "mintEntry" false) (mem "projectName" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "moduleIdOfPath" false))))
(DUse false (UseGroup ("driver" "override_notes") ((mem "OverrideNote" true) (mem "overrideNotesOf" false))))
(DUse false (UseGroup ("driver" "parse_memo") ((mem "parseCachedWith" false) (mem "retainParsed" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readTargetE" false) (mem "sourceNotUtf8Message" false))))
(DTypeAlias true "ModuleParser" () (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DTypeSig false "readModuleAt" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "readModuleAt" ((PVar "parseFn") (PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src"))) (arm (PCon "None") () (EMatch (EApp (EVar "readTargetE") (EVar "path")) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EApp (EVar "sourceNotUtf8Message") (EVar "path"))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src")))))))
(DTypeSig false "parsedModule" (TyFun (TyCon "ModuleParser") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "parsedModule" ((PVar "parseFn") (PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "noteLoadedSource") (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "withRegion") (EVar "ParseModule")) (ELam (PWild) (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "LoadParseFailed") (EVar "path")) (EVar "src"))) (EApp (EApp (EVar "parseFn") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "loadProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgram" ((PVar "entry") (PVar "roots")) (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EVar "loadProgramE") (EVar "entry")) (EVar "roots"))))
(DTypeSig false "loadProgramE" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgramE" ((PVar "entry") (PVar "roots")) (EApp (EApp (EVar "map") (ELam ((PVar "mods")) (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "mods")))) (EApp (EApp (EApp (EVar "loadProgramFilesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots"))))
(DData Private "Walked" () ((variant "Walked" (ConNamed (field "wkSeen" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "wkLoaded" (TyApp (TyCon "List") (TyCon "LoadedDecls")))))) ())
(DData Private "ModuleWalk" () ((variant "ModuleWalk" (ConNamed (field "parseFn" (TyCon "ModuleParser")) (field "read" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "scope" (TyCon "MintScope")) (field "graph" (TyCon "PackageGraph")) (field "roots" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "visitModF" (TyFun (TyCon "ModuleWalk") (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyCon "Walked") (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Walked")))))))))
(DFunDef false "visitModF" ((PVar "walk") (PVar "stack") (PVar "walked") (PVar "importer") (PVar "edge")) (EMatch (EApp (EApp (EApp (EVar "testImportViolation") (EFieldAccess (EFieldAccess (EVar "walk") "scope") "real")) (EVar "importer")) (EVar "edge")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "visitModChecked") (EVar "walk")) (EVar "stack")) (EVar "walked")) (EVar "importer")) (EVar "edge")))))
(DTypeSig false "visitModChecked" (TyFun (TyCon "ModuleWalk") (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyCon "Walked") (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Walked")))))))))
(DFunDef false "visitModChecked" ((PVar "walk") PWild PWild (PVar "importer") (PCon "EdgeMissing" (PVar "written") (PVar "root") (PVar "target"))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "missingImport") (EFieldAccess (EVar "walk") "graph")) (EFieldAccess (EVar "walk") "roots")) (EVar "importer")) (EVar "written")) (EVar "root")) (EVar "target"))))
(DFunDef false "visitModChecked" (PWild PWild (PVar "walked") PWild (PCon "EdgeToPrelude")) (EApp (EVar "Ok") (EVar "walked")))
(DFunDef false "visitModChecked" ((PVar "walk") (PVar "stack") (PVar "walked") (PVar "importer") (PRec "EdgeTo" ((rf "written" None) (rf "id" None) (rf "file" None) (rf "contextRoot" None) (rf "homeRoot" None)) false)) (EBlock (DoLet false false (PRec "ModuleWalk" ((rf "scope" None) (rf "graph" None) (rf "roots" None)) true) (EVar "walk")) (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EVar "walked") "wkSeen")) (EApp (EVar "Ok") (EVar "walked")) (EIf (EApp (EApp (EVar "elem") (EVar "id")) (EVar "stack")) (EBlock (DoLet false false (PVar "aside") (EMatch (EVar "stack") (arm (PCons (PVar "top") PWild) ((GBool (EBinOp "==" (EVar "top") (EVar "id")))) (EApp (EApp (EApp (EVar "selfImportClause") (EVar "roots")) (EVar "written")) (EVar "file"))) (arm PWild () (ELit (LString ""))))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LoadCycle") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cyclic dependency: ")) (EApp (EVar "$core.display") (EApp (EVar "joinArrow") (EApp (EApp (EVar "cycleChain") (EVar "key")) (EApp (EApp (EVar "map") (EVar "moduleKey")) (EVar "stack")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "aside"))) (ELit (LString "")))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModuleAt") (EFieldAccess (EVar "walk") "parseFn")) (EFieldAccess (EVar "walk") "read")) (EVar "file"))) (ELam ((PVar "prog")) (ELet false PWild (EApp (EApp (EApp (EVar "noteLoadedHome") (EVar "key")) (EVar "file")) (EVar "homeRoot")) (ELet false PWild (EApp (EApp (EVar "noteLoadedName") (EVar "key")) (EApp (EApp (EVar "projectName") (EVar "scope")) (EVar "id"))) (ELet false (PVar "ctx") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "contextRoot")) (ELet false (PVar "edges") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "importEdges") (EVar "scope")) (EVar "graph")) (EVar "roots")) (EVar "contextRoot")) (EVar "ctx")) (EVar "prog")) (ELet false (PVar "prog2") (EApp (EApp (EVar "rewriteDecls") (EVar "edges")) (EVar "prog")) (EApp (EApp (EVar "map") (ELam ((PVar "under")) (ERecordCreate "Walked" ((fa "wkSeen" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EFieldAccess (EVar "under") "wkSeen"))) (fa "wkLoaded" (EBinOp "::" (ERecordCreate "LoadedDecls" ((fa "modId" (EVar "key")) (fa "path" (EVar "file")) (fa "decls" (EVar "prog2")))) (EFieldAccess (EVar "under") "wkLoaded"))))))) (EApp (EApp (EApp (EApp (EApp (EVar "visitModsF") (EVar "walk")) (EBinOp "::" (EVar "id") (EVar "stack"))) (EVar "walked")) (EVar "file")) (EVar "edges")))))))))))))))
(DTypeSig false "visitModsF" (TyFun (TyCon "ModuleWalk") (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyCon "Walked") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Walked")))))))))
(DFunDef false "visitModsF" ((PVar "walk") (PVar "stack") (PVar "walked0") (PVar "importer") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "walked") (PList)) (EApp (EVar "Ok") (EVar "walked"))) (clause ((PVar "walked") (PCons (PVar "e") (PVar "es"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (EVar "walk")) (EVar "stack")) (EVar "walked")) (EVar "importer")) (EVar "e")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "Err") (EVar "err"))) (arm (PCon "Ok" (PVar "walked2")) () (EApp (EApp (EVar "go") (EVar "walked2")) (EVar "es"))))))) (EApp (EApp (EVar "go") (EVar "walked0")) (EVar "xs0"))))
(DTypeSig false "walkFromEntry" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))))))
(DFunDef false "walkFromEntry" ((PVar "parseFn") (PVar "read") (PVar "typed") (PVar "roots")) (EFieldAccess (EApp (EApp (EApp (EApp (EVar "walkJudged") (EVar "parseFn")) (EVar "read")) (EVar "typed")) (EVar "roots")) "jwWalked"))
(DTypeSig false "walkJudged" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "JudgedWalk")))))))
(DFunDef false "walkJudged" ((PVar "parseFn") (PVar "read") (PVar "typed") (PVar "roots")) (EBlock (DoLet false false (PVar "judged") (EApp (EApp (EVar "judgeGraphOfTyped") (EVar "roots")) (EVar "typed"))) (DoExpr (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Err" (PVar "e")) () (ERecordCreate "JudgedWalk" ((fa "jwJudged" (EVar "judged")) (fa "jwWalked" (EApp (EVar "Err") (EVar "e")))))) (arm (PCon "Ok" (PTuple (PVar "entry") (PVar "graph"))) () (ERecordCreate "JudgedWalk" ((fa "jwJudged" (EVar "judged")) (fa "jwWalked" (EMatch (EApp (EVar "namelessFault") (EVar "entry")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "walkGraph") (EVar "parseFn")) (EVar "read")) (EVar "roots")) (EVar "entry")) (EVar "graph"))))))))))))
(DTypeSig true "namelessFault" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "LoadError"))))
(DFunDef false "namelessFault" ((PVar "entry")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "entry")) (ELit (LString ".mdk"))) (EApp (EVar "Some") (EApp (EVar "LoadMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString ": a source file needs a name before `.mdk`; rename it, for example to `main.mdk`"))))) (EVar "None")))
(DTypeSig false "walkGraph" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))))
(DFunDef false "walkGraph" ((PVar "parseFn") (PVar "read") (PVar "roots") (PVar "entry") (PVar "graph")) (EBlock (DoLet false false (PVar "deps") (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" (PVar "dir")) () (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "dir")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "mintScopeIn") (EApp (EVar "realPathsOf") (EVar "graph"))) (EVar "deps")) (EVar "roots"))) (DoLet false false (PVar "spelled") (EApp (EApp (EVar "moduleIdOfPath") (EVar "roots")) (EVar "entry"))) (DoLet false false (PVar "held") (EMatch (EApp (EApp (EVar "entryUnderRoots") (EVar "roots")) (EVar "entry")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "r")) (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry")))) (EVar "roots")) (arm (PCon "Some" (PVar "root")) ((GBool (EApp (EVar "isSome") (EApp (EVar "read") (EVar "entry"))))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "root")))) (arm PWild () (EVar "None")))) (arm (PVar "found") () (EVar "found")))) (DoLet false false (PVar "target") (EMatch (EVar "held") (arm (PCon "Some" (PTuple (PVar "path") (PVar "root"))) () (EApp (EApp (EVar "Found") (EVar "path")) (EVar "root"))) (arm (PCon "None") () (EMatch (EApp (EVar "head") (EVar "roots")) (arm (PCon "Some" (PVar "first")) () (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "first"))) (EVar "spelled"))) (arm (PCon "None") () (EVar "NotFound")))))) (DoLet false false (PVar "edge") (EMatch (EVar "target") (arm (PCon "Found" (PVar "path") (PVar "root")) () (ERecordCreate "EdgeTo" ((fa "written" (EVar "spelled")) (fa "nested" (EVar "False")) (fa "id" (EApp (EApp (EApp (EApp (EApp (EVar "mintEntry") (EVar "scope")) (EVar "roots")) (EVar "entry")) (EVar "path")) (EVar "root"))) (fa "file" (EVar "path")) (fa "contextRoot" (EVar "root")) (fa "homeRoot" (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" PWild) () (EVar "root")) (arm (PCon "None") () (ELit (LString "")))))))) (arm PWild () (EApp (EApp (EApp (EVar "EdgeMissing") (EVar "spelled")) (ELit (LString ""))) (EVar "target"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "walked")) (ETuple (EApp (EVar "reverseL") (EFieldAccess (EVar "walked") "wkLoaded")) (EApp (EVar "overrideNotesOf") (EVar "graph"))))) (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (ERecordCreate "ModuleWalk" ((fa "parseFn" (EVar "parseFn")) (fa "read" (EVar "read")) (fa "scope" (EVar "scope")) (fa "graph" (EVar "graph")) (fa "roots" (EVar "roots"))))) (EListLit)) (ERecordCreate "Walked" ((fa "wkSeen" (EVar "omEmpty")) (fa "wkLoaded" (EListLit))))) (ELit (LString ""))) (EVar "edge"))))))
(DData Private "JudgedWalk" () ((variant "JudgedWalk" (ConNamed (field "jwJudged" (TyCon "GraphJudged")) (field "jwWalked" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))) ())
(DData Public "JudgedLoad" () ((variant "JudgedLoad" (ConNamed (field "jlResult" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote"))))) (field "jlSources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "jlJudged" (TyCon "GraphJudged"))))) ())
(DTypeSig false "finishLoad" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))
(DFunDef false "finishLoad" ((PCon "Ok" (PTuple (PVar "acc") (PVar "notes")))) (EBlock (DoLet false false PWild (EApp (EVar "settleLoad") (EVar "acc"))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "acc") (EVar "notes"))))))
(DFunDef false "finishLoad" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig false "withoutNotes" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "LoadedDecls")))))
(DFunDef false "withoutNotes" () (EApp (EVar "map") (EVar "fst")))
(DTypeSig true "loadProgramFilesE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))))
(DFunDef false "loadProgramFilesE" ((PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.plain")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam (PWild (PVar "src")) (EApp (EVar "parseResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots")) (EVar "finishLoad")) (EVar "withoutNotes")))))
(DTypeSig true "loadProgramFilesLocatedE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))))
(DFunDef false "loadProgramFilesLocatedE" ((PVar "read") (PVar "entry") (PVar "roots")) (EApp (EVar "withoutNotes") (EApp (EApp (EApp (EVar "loadProgramFilesLocatedNotesE") (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedNotesE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))
(DFunDef false "loadProgramFilesLocatedNotesE" ((PVar "read") (PVar "entry") (PVar "roots")) (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots")))
(DTypeSig true "loadProgramFilesUsing" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))))))
(DFunDef false "loadProgramFilesUsing" ((PVar "parseModule") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.located")))) (DoExpr (EApp (EVar "finishLoad") (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (EVar "parseModule")) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig false "finishCachedLoad" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))
(DFunDef false "finishCachedLoad" ((PVar "parseCacheRef") (PCon "Ok" (PTuple (PVar "acc") (PVar "notes")))) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "parseCacheRef")) (EApp (EVar "settleLoad") (EVar "acc")))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "acc") (EVar "notes"))))))
(DFunDef false "finishCachedLoad" (PWild (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig true "loadProgramFilesLocatedCachedE" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "LoadedDecls")))))))))
(DFunDef false "loadProgramFilesLocatedCachedE" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EApp (EVar "withoutNotes") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedNotesE") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedCachedNotesE" (TyFun (TyCon "ModuleParser") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))))
(DFunDef false "loadProgramFilesLocatedCachedNotesE" ((PVar "parser") (PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoExpr (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EApp (EVar "parseCachedWith") (EApp (EVar "parser") (EVar "path"))) (EVar "parseCacheRef")) (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "loadProgramFilesLocatedCachedSourcesJudgedE" (TyFun (TyCon "ModuleParser") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "JudgedLoad"))))))))
(DFunDef false "loadProgramFilesLocatedCachedSourcesJudgedE" ((PVar "parser") (PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "sources") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "parse") (ELam ((PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sources")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "src")) (EUnOp "!" (EVar "sources"))))) (DoExpr (EApp (EApp (EApp (EVar "parseCachedWith") (EApp (EVar "parser") (EVar "path"))) (EVar "parseCacheRef")) (EVar "src")))))) (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EVar "walkJudged") (EVar "parse")) (EVar "read")) (EVar "entry")) (EVar "roots"))) (DoLet false false (PVar "result") (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EFieldAccess (EVar "walk") "jwWalked"))) (DoExpr (ERecordCreate "JudgedLoad" ((fa "jlResult" (EVar "result")) (fa "jlSources" (EUnOp "!" (EVar "sources"))) (fa "jlJudged" (EFieldAccess (EVar "walk") "jwJudged")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "region") ((mem "RegionSite" true) (mem "withRegion" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ModuleId" true) (mem "moduleKey" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseResult" false) (mem "parseLocatedResult" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true) (mem "PackageGraph" false) (mem "realPathsOf" false) (mem "contextOf" false) (mem "resolveImport" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "entryDirectory" false) (mem "entryUnderRoots" false) (mem "entryUnder" false))))
(DUse false (UseGroup ("driver" "import_edges") ((mem "ImportEdge" true) (mem "importEdges" false) (mem "rewriteDecls" false))))
(DUse false (UseGroup ("driver" "import_faults") ((mem "cycleChain" false) (mem "selfImportClause" false) (mem "joinArrow" false) (mem "importSiteOf" false) (mem "testImportViolation" false) (mem "missingImport" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true) (mem "loadErrorMessage" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "GraphJudged" true) (mem "judgeGraphOfTyped" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "noteLoadedSource" false) (mem "noteLoadedHome" false) (mem "noteLoadedName" false) (mem "LoadedDecls" true) (mem "idAndDecls" false) (mem "settleLoad" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "MintScope" false) (mem "mintScopeIn" false) (mem "mintEntry" false) (mem "projectName" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "moduleIdOfPath" false))))
(DUse false (UseGroup ("driver" "override_notes") ((mem "OverrideNote" true) (mem "overrideNotesOf" false))))
(DUse false (UseGroup ("driver" "parse_memo") ((mem "parseCachedWith" false) (mem "retainParsed" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readTargetE" false) (mem "sourceNotUtf8Message" false))))
(DTypeAlias true "ModuleParser" () (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DTypeSig false "readModuleAt" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "readModuleAt" ((PVar "parseFn") (PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src"))) (arm (PCon "None") () (EMatch (EApp (EVar "readTargetE") (EVar "path")) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EApp (EVar "sourceNotUtf8Message") (EVar "path"))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src")))))))
(DTypeSig false "parsedModule" (TyFun (TyCon "ModuleParser") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "parsedModule" ((PVar "parseFn") (PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "noteLoadedSource") (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "withRegion") (EVar "ParseModule")) (ELam (PWild) (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "LoadParseFailed") (EVar "path")) (EVar "src"))) (EApp (EApp (EVar "parseFn") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "loadProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgram" ((PVar "entry") (PVar "roots")) (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EVar "loadProgramE") (EVar "entry")) (EVar "roots"))))
(DTypeSig false "loadProgramE" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgramE" ((PVar "entry") (PVar "roots")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mods")) (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "mods")))) (EApp (EApp (EApp (EVar "loadProgramFilesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots"))))
(DData Private "Walked" () ((variant "Walked" (ConNamed (field "wkSeen" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "wkLoaded" (TyApp (TyCon "List") (TyCon "LoadedDecls")))))) ())
(DData Private "ModuleWalk" () ((variant "ModuleWalk" (ConNamed (field "parseFn" (TyCon "ModuleParser")) (field "read" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "scope" (TyCon "MintScope")) (field "graph" (TyCon "PackageGraph")) (field "roots" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "visitModF" (TyFun (TyCon "ModuleWalk") (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyCon "Walked") (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Walked")))))))))
(DFunDef false "visitModF" ((PVar "walk") (PVar "stack") (PVar "walked") (PVar "importer") (PVar "edge")) (EMatch (EApp (EApp (EApp (EVar "testImportViolation") (EFieldAccess (EFieldAccess (EVar "walk") "scope") "real")) (EVar "importer")) (EVar "edge")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "visitModChecked") (EVar "walk")) (EVar "stack")) (EVar "walked")) (EVar "importer")) (EVar "edge")))))
(DTypeSig false "visitModChecked" (TyFun (TyCon "ModuleWalk") (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyCon "Walked") (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Walked")))))))))
(DFunDef false "visitModChecked" ((PVar "walk") PWild PWild (PVar "importer") (PCon "EdgeMissing" (PVar "written") (PVar "root") (PVar "target"))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "missingImport") (EFieldAccess (EVar "walk") "graph")) (EFieldAccess (EVar "walk") "roots")) (EVar "importer")) (EVar "written")) (EVar "root")) (EVar "target"))))
(DFunDef false "visitModChecked" (PWild PWild (PVar "walked") PWild (PCon "EdgeToPrelude")) (EApp (EVar "Ok") (EVar "walked")))
(DFunDef false "visitModChecked" ((PVar "walk") (PVar "stack") (PVar "walked") (PVar "importer") (PRec "EdgeTo" ((rf "written" None) (rf "id" None) (rf "file" None) (rf "contextRoot" None) (rf "homeRoot" None)) false)) (EBlock (DoLet false false (PRec "ModuleWalk" ((rf "scope" None) (rf "graph" None) (rf "roots" None)) true) (EVar "walk")) (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EVar "walked") "wkSeen")) (EApp (EVar "Ok") (EVar "walked")) (EIf (EApp (EApp (EDictApp "elem") (EVar "id")) (EVar "stack")) (EBlock (DoLet false false (PVar "aside") (EMatch (EVar "stack") (arm (PCons (PVar "top") PWild) ((GBool (EBinOp "==" (EVar "top") (EVar "id")))) (EApp (EApp (EApp (EVar "selfImportClause") (EVar "roots")) (EVar "written")) (EVar "file"))) (arm PWild () (ELit (LString ""))))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LoadCycle") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cyclic dependency: ")) (EApp (EVar "$core.display") (EApp (EVar "joinArrow") (EApp (EApp (EVar "cycleChain") (EVar "key")) (EApp (EApp (EMethodRef "map") (EVar "moduleKey")) (EVar "stack")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "aside"))) (ELit (LString "")))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModuleAt") (EFieldAccess (EVar "walk") "parseFn")) (EFieldAccess (EVar "walk") "read")) (EVar "file"))) (ELam ((PVar "prog")) (ELet false PWild (EApp (EApp (EApp (EVar "noteLoadedHome") (EVar "key")) (EVar "file")) (EVar "homeRoot")) (ELet false PWild (EApp (EApp (EVar "noteLoadedName") (EVar "key")) (EApp (EApp (EVar "projectName") (EVar "scope")) (EVar "id"))) (ELet false (PVar "ctx") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "contextRoot")) (ELet false (PVar "edges") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "importEdges") (EVar "scope")) (EVar "graph")) (EVar "roots")) (EVar "contextRoot")) (EVar "ctx")) (EVar "prog")) (ELet false (PVar "prog2") (EApp (EApp (EVar "rewriteDecls") (EVar "edges")) (EVar "prog")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "under")) (ERecordCreate "Walked" ((fa "wkSeen" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EFieldAccess (EVar "under") "wkSeen"))) (fa "wkLoaded" (EBinOp "::" (ERecordCreate "LoadedDecls" ((fa "modId" (EVar "key")) (fa "path" (EVar "file")) (fa "decls" (EVar "prog2")))) (EFieldAccess (EVar "under") "wkLoaded"))))))) (EApp (EApp (EApp (EApp (EApp (EVar "visitModsF") (EVar "walk")) (EBinOp "::" (EVar "id") (EVar "stack"))) (EVar "walked")) (EVar "file")) (EVar "edges")))))))))))))))
(DTypeSig false "visitModsF" (TyFun (TyCon "ModuleWalk") (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyCon "Walked") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Walked")))))))))
(DFunDef false "visitModsF" ((PVar "walk") (PVar "stack") (PVar "walked0") (PVar "importer") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "walked") (PList)) (EApp (EVar "Ok") (EVar "walked"))) (clause ((PVar "walked") (PCons (PVar "e") (PVar "es"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (EVar "walk")) (EVar "stack")) (EVar "walked")) (EVar "importer")) (EVar "e")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "Err") (EVar "err"))) (arm (PCon "Ok" (PVar "walked2")) () (EApp (EApp (EVar "go") (EVar "walked2")) (EVar "es"))))))) (EApp (EApp (EVar "go") (EVar "walked0")) (EVar "xs0"))))
(DTypeSig false "walkFromEntry" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))))))
(DFunDef false "walkFromEntry" ((PVar "parseFn") (PVar "read") (PVar "typed") (PVar "roots")) (EFieldAccess (EApp (EApp (EApp (EApp (EVar "walkJudged") (EVar "parseFn")) (EVar "read")) (EVar "typed")) (EVar "roots")) "jwWalked"))
(DTypeSig false "walkJudged" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "JudgedWalk")))))))
(DFunDef false "walkJudged" ((PVar "parseFn") (PVar "read") (PVar "typed") (PVar "roots")) (EBlock (DoLet false false (PVar "judged") (EApp (EApp (EVar "judgeGraphOfTyped") (EVar "roots")) (EVar "typed"))) (DoExpr (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Err" (PVar "e")) () (ERecordCreate "JudgedWalk" ((fa "jwJudged" (EVar "judged")) (fa "jwWalked" (EApp (EVar "Err") (EVar "e")))))) (arm (PCon "Ok" (PTuple (PVar "entry") (PVar "graph"))) () (ERecordCreate "JudgedWalk" ((fa "jwJudged" (EVar "judged")) (fa "jwWalked" (EMatch (EApp (EVar "namelessFault") (EVar "entry")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "walkGraph") (EVar "parseFn")) (EVar "read")) (EVar "roots")) (EVar "entry")) (EVar "graph"))))))))))))
(DTypeSig true "namelessFault" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "LoadError"))))
(DFunDef false "namelessFault" ((PVar "entry")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "entry")) (ELit (LString ".mdk"))) (EApp (EVar "Some") (EApp (EVar "LoadMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString ": a source file needs a name before `.mdk`; rename it, for example to `main.mdk`"))))) (EVar "None")))
(DTypeSig false "walkGraph" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))))
(DFunDef false "walkGraph" ((PVar "parseFn") (PVar "read") (PVar "roots") (PVar "entry") (PVar "graph")) (EBlock (DoLet false false (PVar "deps") (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" (PVar "dir")) () (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "dir")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "mintScopeIn") (EApp (EVar "realPathsOf") (EVar "graph"))) (EVar "deps")) (EVar "roots"))) (DoLet false false (PVar "spelled") (EApp (EApp (EVar "moduleIdOfPath") (EVar "roots")) (EVar "entry"))) (DoLet false false (PVar "held") (EMatch (EApp (EApp (EVar "entryUnderRoots") (EVar "roots")) (EVar "entry")) (arm (PCon "None") () (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "r")) (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry")))) (EVar "roots")) (arm (PCon "Some" (PVar "root")) ((GBool (EApp (EVar "isSome") (EApp (EVar "read") (EVar "entry"))))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "root")))) (arm PWild () (EVar "None")))) (arm (PVar "found") () (EVar "found")))) (DoLet false false (PVar "target") (EMatch (EVar "held") (arm (PCon "Some" (PTuple (PVar "path") (PVar "root"))) () (EApp (EApp (EVar "Found") (EVar "path")) (EVar "root"))) (arm (PCon "None") () (EMatch (EApp (EVar "head") (EVar "roots")) (arm (PCon "Some" (PVar "first")) () (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "first"))) (EVar "spelled"))) (arm (PCon "None") () (EVar "NotFound")))))) (DoLet false false (PVar "edge") (EMatch (EVar "target") (arm (PCon "Found" (PVar "path") (PVar "root")) () (ERecordCreate "EdgeTo" ((fa "written" (EVar "spelled")) (fa "nested" (EVar "False")) (fa "id" (EApp (EApp (EApp (EApp (EApp (EVar "mintEntry") (EVar "scope")) (EVar "roots")) (EVar "entry")) (EVar "path")) (EVar "root"))) (fa "file" (EVar "path")) (fa "contextRoot" (EVar "root")) (fa "homeRoot" (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" PWild) () (EVar "root")) (arm (PCon "None") () (ELit (LString "")))))))) (arm PWild () (EApp (EApp (EApp (EVar "EdgeMissing") (EVar "spelled")) (ELit (LString ""))) (EVar "target"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "walked")) (ETuple (EApp (EVar "reverseL") (EFieldAccess (EVar "walked") "wkLoaded")) (EApp (EVar "overrideNotesOf") (EVar "graph"))))) (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (ERecordCreate "ModuleWalk" ((fa "parseFn" (EVar "parseFn")) (fa "read" (EVar "read")) (fa "scope" (EVar "scope")) (fa "graph" (EVar "graph")) (fa "roots" (EVar "roots"))))) (EListLit)) (ERecordCreate "Walked" ((fa "wkSeen" (EVar "omEmpty")) (fa "wkLoaded" (EListLit))))) (ELit (LString ""))) (EVar "edge"))))))
(DData Private "JudgedWalk" () ((variant "JudgedWalk" (ConNamed (field "jwJudged" (TyCon "GraphJudged")) (field "jwWalked" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))) ())
(DData Public "JudgedLoad" () ((variant "JudgedLoad" (ConNamed (field "jlResult" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote"))))) (field "jlSources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "jlJudged" (TyCon "GraphJudged"))))) ())
(DTypeSig false "finishLoad" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))
(DFunDef false "finishLoad" ((PCon "Ok" (PTuple (PVar "acc") (PVar "notes")))) (EBlock (DoLet false false PWild (EApp (EVar "settleLoad") (EVar "acc"))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "acc") (EVar "notes"))))))
(DFunDef false "finishLoad" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig false "withoutNotes" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "LoadedDecls")))))
(DFunDef false "withoutNotes" () (EApp (EMethodRef "map") (EVar "fst")))
(DTypeSig true "loadProgramFilesE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))))
(DFunDef false "loadProgramFilesE" ((PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.plain")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam (PWild (PVar "src")) (EApp (EVar "parseResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots")) (EVar "finishLoad")) (EVar "withoutNotes")))))
(DTypeSig true "loadProgramFilesLocatedE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))))
(DFunDef false "loadProgramFilesLocatedE" ((PVar "read") (PVar "entry") (PVar "roots")) (EApp (EVar "withoutNotes") (EApp (EApp (EApp (EVar "loadProgramFilesLocatedNotesE") (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedNotesE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))
(DFunDef false "loadProgramFilesLocatedNotesE" ((PVar "read") (PVar "entry") (PVar "roots")) (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots")))
(DTypeSig true "loadProgramFilesUsing" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))))))
(DFunDef false "loadProgramFilesUsing" ((PVar "parseModule") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.located")))) (DoExpr (EApp (EVar "finishLoad") (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (EVar "parseModule")) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig false "finishCachedLoad" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))
(DFunDef false "finishCachedLoad" ((PVar "parseCacheRef") (PCon "Ok" (PTuple (PVar "acc") (PVar "notes")))) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "parseCacheRef")) (EApp (EVar "settleLoad") (EVar "acc")))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "acc") (EVar "notes"))))))
(DFunDef false "finishCachedLoad" (PWild (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig true "loadProgramFilesLocatedCachedE" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "LoadedDecls")))))))))
(DFunDef false "loadProgramFilesLocatedCachedE" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EApp (EVar "withoutNotes") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedNotesE") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedCachedNotesE" (TyFun (TyCon "ModuleParser") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))))
(DFunDef false "loadProgramFilesLocatedCachedNotesE" ((PVar "parser") (PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoExpr (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EApp (EVar "parseCachedWith") (EApp (EVar "parser") (EVar "path"))) (EVar "parseCacheRef")) (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "loadProgramFilesLocatedCachedSourcesJudgedE" (TyFun (TyCon "ModuleParser") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "JudgedLoad"))))))))
(DFunDef false "loadProgramFilesLocatedCachedSourcesJudgedE" ((PVar "parser") (PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "sources") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "parse") (ELam ((PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sources")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "src")) (EUnOp "!" (EVar "sources"))))) (DoExpr (EApp (EApp (EApp (EVar "parseCachedWith") (EApp (EVar "parser") (EVar "path"))) (EVar "parseCacheRef")) (EVar "src")))))) (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EVar "walkJudged") (EVar "parse")) (EVar "read")) (EVar "entry")) (EVar "roots"))) (DoLet false false (PVar "result") (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EFieldAccess (EVar "walk") "jwWalked"))) (DoExpr (ERecordCreate "JudgedLoad" ((fa "jlResult" (EVar "result")) (fa "jlSources" (EUnOp "!" (EVar "sources"))) (fa "jlJudged" (EFieldAccess (EVar "walk") "jwJudged")))))))
