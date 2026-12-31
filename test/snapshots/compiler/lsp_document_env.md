# META
source_lines=211
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_document_env.mdk — the names of an open document with their schemes:
-- the ones its last publish kept while they still hold, else a new drive over the document
-- or over its project, whose load reads the open buffers in place of their files.

import driver.diagnostics.{
  projectEntryAnalysisOr, ProjectLoad(..), rootsOwnership, GraphId, graphIdSame
}
import driver.interface_files.{
  PreludeInputs, stdlibModuleParser, seedSessionFacts
}
import driver.entry_file.{entryFileFrom, textEntry}
import driver.search_roots.{projectDirOf}
import driver.stdlib_exports.{stdlibExportsReader}
import frontend.ast.{Decl}
import frontend.desugar_cache.{desugaredPrelude}
import frontend.resolve_trust.{internalExterns}
import frontend.visibility.{corePrivateNames}
import json.{Json(..), jObject}
import support.ordmap.{omEmpty, omFromNames, omHasKey}
import support.util.{startsWith}
import tools.lsp_documents.{
  Docs(..), Kept(..), docsKept, docsGet, projectCache, projectParseCache,
  bufferDecls, anyImport, openNamesOf, openReader
}
import tools.lsp_env.{docEnv, HoverEnv, hoverEnvOf}
import tools.lsp_message.{writeMessage, notificationMsg}
import tools.lsp_placement.{
  documentId, Placement(..), placementOf, placedTrust, placedRoots
}
import types.publish.{PubScheme, PartialAnalysis, publishedEntrySchemes}
import types.target_profile.{selectedProfile}
import types.typecheck.{driveInputsFor}

-- `docEnv` answered from what the buffer's last publish kept, when that
-- publish analyzed exactly `src`; otherwise a fresh drive over its declarations
-- `decls`.
docEnvFor : PreludeInputs ->
  String ->
  String ->
  List Decl ->
  Docs ->
  <IO> HoverEnv
docEnvFor prelude uri src decls docs = match docsKept uri docs
  Some (KeptOne keptSrc env) if keptSrc == src => env
  _ =>
    docEnv
      prelude
      (documentId prelude.pnStdlibDir (placementOf prelude.pnStdlibDir uri))
      decls

-- The hover lookup env for the buffer.  A buffer with a non-core sibling import
-- goes through the multi-module project pipeline (`projectEntryEnv`: it loads the
-- import graph and builds the env from the drive's `PartialAnalysis`, the entry's
-- own schemes plus its locals and import-scoped seed), so imported names resolve.
-- A single-file buffer keeps the fast `docEnv` path (core + runtime + this buffer
-- only).
export
hoverEnvFor : PreludeInputs -> String -> String -> Docs -> <IO> Option HoverEnv
hoverEnvFor prelude uri src docs = match bufferDecls src
  Err _ => None
  Ok decls if anyImport decls => projectEntryEnv prelude uri src docs
  Ok decls => Some (docEnvFor prelude uri src decls docs)

-- Load the import graph rooted at this buffer (same loader, cache and disk
-- fallback as `projectAnalysis`) and return the ENTRY module's own
-- schemes, with the entry's locals + import-scoped seed (runtime + core +
-- imported names) from the drive's `PartialAnalysis`.  The analysis the
-- buffer's last publish kept answers when that publish read `src` and the
-- graph this load read; otherwise the load is driven.
projectEntryEnv : PreludeInputs ->
  String ->
  String ->
  Docs ->
  <IO> Option HoverEnv
projectEntryEnv prelude uri src docs =
  let load =
    editorProjectLoad
      prelude
      (placementOf prelude.pnStdlibDir uri)
      (openNamesOf uri docs)
      docs
  map
    (pa => hoverEnvOf (publishedEntrySchemes pa.paSchemes) [] pa)
    (projectEntryAnalysisOr
      (stdlibExportsReader
        (placedRoots prelude.pnStdlibDir (placementOf prelude.pnStdlibDir uri)))
      (keptGraph uri src docs)
      load)

-- Unsaved buffers supply their own text, found by the file of the document
-- open under [uri] first. The loader checks its content memo first, then asks
-- for verified syntax for the exact dependency it read.
export
editorProjectLoad : PreludeInputs ->
  Placement ->
  List (String, String) ->
  Docs ->
  <IO> ProjectLoad
editorProjectLoad prelude placement opens docs =
  let (entryFile, readIn) = lspEntryReadIn prelude.pnStdlibDir placement
  let read = readIn opens docs
  let notice =
    msg =>
      writeMessage
        (notificationMsg
          "window/logMessage"
          (jObject [("type", JInt 2), ("message", JString msg)]))
  -- Never `[]` for a document with no file: a load with no root would read
  -- `./medaka.toml`.
  let roots = match placement
    OnDisk _ derived => [projectDirOf derived, prelude.pnStdlibDir]
    NoFile _ => [prelude.pnStdlibDir]
  let ownership = rootsOwnership entryFile roots
  let prepare =
    receipts mods =>
      let (flat, owned) = ownership mods
      let files = seedSessionFacts receipts notice prelude owned mods
      (driveInputsFor !selectedProfile flat owned, files)
  ProjectLoad {
    plCache = projectCache,
    plParseCache = projectParseCache,
    plParse = stdlibModuleParser True notice prelude,
    plFacts = map prepare docs.dcFiles,
    plOwnership = ownership,
    plRead = read,
    plEntry = entryFile,
    plRoots = roots,
    plRuntimeSrc = prelude.pnRuntimeSrc,
    plCoreSrc = prelude.pnCoreSrc,
  }

-- The entry analysis `uri`'s last publish kept, if it analyzed `src` over the
-- graph `current` names.
keptGraph : String -> String -> Docs -> GraphId -> Option PartialAnalysis
keptGraph uri src docs current = match docsKept uri docs
  Some (KeptGraph keptSrc keptId pa) =>
    if keptSrc == src && graphIdSame keptId current then Some pa else None
  _ => None

-- Whether the last check of the document [uri] was of the text [src], and kept its types.
export
isChecked : String -> String -> Docs -> Bool
isChecked uri src docs = match docsKept uri docs
  Some (KeptOne text _ | KeptGraph text _ _) => text == src
  None => False

-- The env of the buffer and the values it sees: its own, and those of the prelude, the
-- runtime and its imports.  Of core's names only the exported ones are offered; a
-- private one's spelling is still offered where the buffer or an import binds it.  A
-- primitive the buffer may not name is not offered.
export
completionEnvFor : PreludeInputs ->
  String ->
  String ->
  Docs ->
  <IO> Option (HoverEnv, List (String, PubScheme))
completionEnvFor prelude uri src docs = match bufferDecls src
  Err _ => None
  Ok decls if anyImport decls =>
    map
      (env => (
        env,
        env.heSchemes ++ offered env.heImported (env.hePrelude ++ env.heSeed),
      ))
      (projectEntryEnv prelude uri src docs)
  Ok decls =>
    let env = docEnvFor prelude uri src decls docs
    Some (env, env.heSchemes ++ offered omEmpty (env.hePrelude ++ env.heSeed))
  where
    trust =
      placedTrust prelude.pnStdlibDir (placementOf prelude.pnStdlibDir uri)
    primitives = if trust.etTrusted then [] else internalExterns
    private =
      omFromNames
        primitives
        (corePrivateNames (desugaredPrelude prelude.pnCoreSrc))
    -- a name that starts with `$` is the compiler's, and no program can write it
    offered imported = filter ((name, _) =>
      not (startsWith "$" name)
        && (omHasKey name imported || not (omHasKey name private)))

-- The path the project load reads the open document [placement] places at,
-- and the reader that answers a path the load names from the open documents of
-- a `Docs`, named as `openNames` names them.  An index or a diagnostic names
-- the document at that path, and its text is the document's open buffer.  A
-- document with no file is the load's `textEntry`.  The reader is built once
-- per table and asked once per file the load reads.
lspEntryReadIn : String ->
  Placement ->
  <IO> (String, List (String, String) -> Docs -> <FileRead> (String -> <FileRead> Option String))
lspEntryReadIn stdlibDir (OnDisk rootFile derived) =
  let entryFile =
    entryFileFrom derived.dpHome [projectDirOf derived, stdlibDir] rootFile
  (
    entryFile,
    opens docs =>
      let read = openReader stdlibDir opens docs
      path => read (bufferPath rootFile entryFile path),
  )
lspEntryReadIn stdlibDir (NoFile uri) = (
  textEntry,
  opens docs =>
    let read = openReader stdlibDir opens docs
    path => if path == textEntry then docsGet uri docs else read path,
)

-- [path] as the open documents are keyed: a file the load reads at the real
-- path of the open file [rootFile] ([entryFile]) is that file's buffer.
bufferPath : String -> String -> String -> String
bufferPath rootFile entryFile path =
  if path == entryFile then rootFile else path
# DESUGAR
(DUse false (UseGroup ("driver" "diagnostics") ((mem "projectEntryAnalysisOr" false) (mem "ProjectLoad" true) (mem "rootsOwnership" false) (mem "GraphId" false) (mem "graphIdSame" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false) (mem "stdlibModuleParser" false) (mem "seedSessionFacts" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "entryFileFrom" false) (mem "textEntry" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "projectDirOf" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "internalExterns" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "corePrivateNames" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" true) (mem "Kept" true) (mem "docsKept" false) (mem "docsGet" false) (mem "projectCache" false) (mem "projectParseCache" false) (mem "bufferDecls" false) (mem "anyImport" false) (mem "openNamesOf" false) (mem "openReader" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "docEnv" false) (mem "HoverEnv" false) (mem "hoverEnvOf" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "writeMessage" false) (mem "notificationMsg" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "documentId" false) (mem "Placement" true) (mem "placementOf" false) (mem "placedTrust" false) (mem "placedRoots" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "PartialAnalysis" false) (mem "publishedEntrySchemes" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DTypeSig false "docEnvFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "HoverEnv"))))))))
(DFunDef false "docEnvFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "decls") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PCon "KeptOne" (PVar "keptSrc") (PVar "env"))) ((GBool (EBinOp "==" (EVar "keptSrc") (EVar "src")))) (EVar "env")) (arm PWild () (EApp (EApp (EApp (EVar "docEnv") (EVar "prelude")) (EApp (EApp (EVar "documentId") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")))) (EVar "decls")))))
(DTypeSig true "hoverEnvFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))
(DFunDef false "hoverEnvFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))))))
(DTypeSig false "projectEntryEnv" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))
(DFunDef false "projectEntryEnv" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "docs")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EVar "prelude")) (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri"))) (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "docs"))) (EVar "docs"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "pa")) (EApp (EApp (EApp (EVar "hoverEnvOf") (EApp (EVar "publishedEntrySchemes") (EFieldAccess (EVar "pa") "paSchemes"))) (EListLit)) (EVar "pa")))) (EApp (EApp (EApp (EVar "projectEntryAnalysisOr") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri"))))) (EApp (EApp (EApp (EVar "keptGraph") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EVar "load"))))))
(DTypeSig true "editorProjectLoad" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "ProjectLoad")))))))
(DFunDef false "editorProjectLoad" ((PVar "prelude") (PVar "placement") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "docs"))) (DoLet false false (PVar "notice") (ELam ((PVar "msg")) (EApp (EVar "writeMessage") (EApp (EApp (EVar "notificationMsg") (ELit (LString "window/logMessage"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "msg"))))))))) (DoLet false false (PVar "roots") (EMatch (EVar "placement") (arm (PCon "OnDisk" PWild (PVar "derived")) () (EListLit (EApp (EVar "projectDirOf") (EVar "derived")) (EFieldAccess (EVar "prelude") "pnStdlibDir"))) (arm (PCon "NoFile" PWild) () (EListLit (EFieldAccess (EVar "prelude") "pnStdlibDir"))))) (DoLet false false (PVar "ownership") (EApp (EApp (EVar "rootsOwnership") (EVar "entryFile")) (EVar "roots"))) (DoLet false false (PVar "prepare") (ELam ((PVar "receipts") (PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "owned")) (EApp (EVar "ownership") (EVar "mods"))) (DoLet false false (PVar "files") (EApp (EApp (EApp (EApp (EApp (EVar "seedSessionFacts") (EVar "receipts")) (EVar "notice")) (EVar "prelude")) (EVar "owned")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flat")) (EVar "owned")) (EVar "files")))))) (DoExpr (ERecordCreate "ProjectLoad" ((fa "plCache" (EVar "projectCache")) (fa "plParseCache" (EVar "projectParseCache")) (fa "plParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "notice")) (EVar "prelude"))) (fa "plFacts" (EApp (EApp (EVar "map") (EVar "prepare")) (EFieldAccess (EVar "docs") "dcFiles"))) (fa "plOwnership" (EVar "ownership")) (fa "plRead" (EVar "read")) (fa "plEntry" (EVar "entryFile")) (fa "plRoots" (EVar "roots")) (fa "plRuntimeSrc" (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (fa "plCoreSrc" (EFieldAccess (EVar "prelude") "pnCoreSrc")))))))
(DTypeSig false "keptGraph" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "GraphId") (TyApp (TyCon "Option") (TyCon "PartialAnalysis")))))))
(DFunDef false "keptGraph" ((PVar "uri") (PVar "src") (PVar "docs") (PVar "current")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PCon "KeptGraph" (PVar "keptSrc") (PVar "keptId") (PVar "pa"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "keptSrc") (EVar "src")) (EApp (EApp (EVar "graphIdSame") (EVar "keptId")) (EVar "current"))) (EApp (EVar "Some") (EVar "pa")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig true "isChecked" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Bool")))))
(DFunDef false "isChecked" ((PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (POr (PCon "KeptOne" (PVar "text") PWild) (PCon "KeptGraph" (PVar "text") PWild PWild))) () (EBinOp "==" (EVar "text") (EVar "src"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "completionEnvFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "HoverEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))))))
(DFunDef false "completionEnvFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "docs")) (ELetGroup ((lgb "trust" (clause () (EApp (EApp (EVar "placedTrust") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri"))))) (lgb "primitives" (clause () (EIf (EFieldAccess (EVar "trust") "etTrusted") (EListLit) (EVar "internalExterns")))) (lgb "private" (clause () (EApp (EApp (EVar "omFromNames") (EVar "primitives")) (EApp (EVar "corePrivateNames") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnCoreSrc")))))) (lgb "offered" (clause ((PVar "imported")) (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "$"))) (EVar "name"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "imported")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "private")))))))))) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EVar "map") (ELam ((PVar "env")) (ETuple (EVar "env") (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EApp (EVar "offered") (EFieldAccess (EVar "env") "heImported")) (EBinOp "++" (EFieldAccess (EVar "env") "hePrelude") (EFieldAccess (EVar "env") "heSeed"))))))) (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "docs")))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "env") (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EApp (EVar "offered") (EVar "omEmpty")) (EBinOp "++" (EFieldAccess (EVar "env") "hePrelude") (EFieldAccess (EVar "env") "heSeed"))))))))))))
(DTypeSig false "lspEntryReadIn" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))))))))
(DFunDef false "lspEntryReadIn" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "rootFile") (PVar "derived"))) (EBlock (DoLet false false (PVar "entryFile") (EApp (EApp (EApp (EVar "entryFileFrom") (EFieldAccess (EVar "derived") "dpHome")) (EListLit (EApp (EVar "projectDirOf") (EVar "derived")) (EVar "stdlibDir"))) (EVar "rootFile"))) (DoExpr (ETuple (EVar "entryFile") (ELam ((PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "openReader") (EVar "stdlibDir")) (EVar "opens")) (EVar "docs"))) (DoExpr (ELam ((PVar "path")) (EApp (EVar "read") (EApp (EApp (EApp (EVar "bufferPath") (EVar "rootFile")) (EVar "entryFile")) (EVar "path")))))))))))
(DFunDef false "lspEntryReadIn" ((PVar "stdlibDir") (PCon "NoFile" (PVar "uri"))) (ETuple (EVar "textEntry") (ELam ((PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "openReader") (EVar "stdlibDir")) (EVar "opens")) (EVar "docs"))) (DoExpr (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "read") (EVar "path")))))))))
(DTypeSig false "bufferPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "bufferPath" ((PVar "rootFile") (PVar "entryFile") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "entryFile")) (EVar "rootFile") (EVar "path")))
# MARK
(DUse false (UseGroup ("driver" "diagnostics") ((mem "projectEntryAnalysisOr" false) (mem "ProjectLoad" true) (mem "rootsOwnership" false) (mem "GraphId" false) (mem "graphIdSame" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false) (mem "stdlibModuleParser" false) (mem "seedSessionFacts" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "entryFileFrom" false) (mem "textEntry" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "projectDirOf" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "internalExterns" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "corePrivateNames" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" true) (mem "Kept" true) (mem "docsKept" false) (mem "docsGet" false) (mem "projectCache" false) (mem "projectParseCache" false) (mem "bufferDecls" false) (mem "anyImport" false) (mem "openNamesOf" false) (mem "openReader" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "docEnv" false) (mem "HoverEnv" false) (mem "hoverEnvOf" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "writeMessage" false) (mem "notificationMsg" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "documentId" false) (mem "Placement" true) (mem "placementOf" false) (mem "placedTrust" false) (mem "placedRoots" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "PartialAnalysis" false) (mem "publishedEntrySchemes" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DTypeSig false "docEnvFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "HoverEnv"))))))))
(DFunDef false "docEnvFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "decls") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PCon "KeptOne" (PVar "keptSrc") (PVar "env"))) ((GBool (EBinOp "==" (EVar "keptSrc") (EVar "src")))) (EVar "env")) (arm PWild () (EApp (EApp (EApp (EVar "docEnv") (EVar "prelude")) (EApp (EApp (EVar "documentId") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")))) (EVar "decls")))))
(DTypeSig true "hoverEnvFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))
(DFunDef false "hoverEnvFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))))))
(DTypeSig false "projectEntryEnv" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))
(DFunDef false "projectEntryEnv" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "docs")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EVar "prelude")) (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri"))) (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "docs"))) (EVar "docs"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "pa")) (EApp (EApp (EApp (EVar "hoverEnvOf") (EApp (EVar "publishedEntrySchemes") (EFieldAccess (EVar "pa") "paSchemes"))) (EListLit)) (EVar "pa")))) (EApp (EApp (EApp (EVar "projectEntryAnalysisOr") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri"))))) (EApp (EApp (EApp (EVar "keptGraph") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EVar "load"))))))
(DTypeSig true "editorProjectLoad" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "ProjectLoad")))))))
(DFunDef false "editorProjectLoad" ((PVar "prelude") (PVar "placement") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "docs"))) (DoLet false false (PVar "notice") (ELam ((PVar "msg")) (EApp (EVar "writeMessage") (EApp (EApp (EVar "notificationMsg") (ELit (LString "window/logMessage"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "msg"))))))))) (DoLet false false (PVar "roots") (EMatch (EVar "placement") (arm (PCon "OnDisk" PWild (PVar "derived")) () (EListLit (EApp (EVar "projectDirOf") (EVar "derived")) (EFieldAccess (EVar "prelude") "pnStdlibDir"))) (arm (PCon "NoFile" PWild) () (EListLit (EFieldAccess (EVar "prelude") "pnStdlibDir"))))) (DoLet false false (PVar "ownership") (EApp (EApp (EVar "rootsOwnership") (EVar "entryFile")) (EVar "roots"))) (DoLet false false (PVar "prepare") (ELam ((PVar "receipts") (PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "owned")) (EApp (EVar "ownership") (EVar "mods"))) (DoLet false false (PVar "files") (EApp (EApp (EApp (EApp (EApp (EVar "seedSessionFacts") (EVar "receipts")) (EVar "notice")) (EVar "prelude")) (EVar "owned")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EDictApp "flat")) (EVar "owned")) (EVar "files")))))) (DoExpr (ERecordCreate "ProjectLoad" ((fa "plCache" (EVar "projectCache")) (fa "plParseCache" (EVar "projectParseCache")) (fa "plParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "notice")) (EVar "prelude"))) (fa "plFacts" (EApp (EApp (EMethodRef "map") (EVar "prepare")) (EFieldAccess (EVar "docs") "dcFiles"))) (fa "plOwnership" (EVar "ownership")) (fa "plRead" (EVar "read")) (fa "plEntry" (EVar "entryFile")) (fa "plRoots" (EVar "roots")) (fa "plRuntimeSrc" (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (fa "plCoreSrc" (EFieldAccess (EVar "prelude") "pnCoreSrc")))))))
(DTypeSig false "keptGraph" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "GraphId") (TyApp (TyCon "Option") (TyCon "PartialAnalysis")))))))
(DFunDef false "keptGraph" ((PVar "uri") (PVar "src") (PVar "docs") (PVar "current")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PCon "KeptGraph" (PVar "keptSrc") (PVar "keptId") (PVar "pa"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "keptSrc") (EVar "src")) (EApp (EApp (EVar "graphIdSame") (EVar "keptId")) (EVar "current"))) (EApp (EVar "Some") (EVar "pa")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig true "isChecked" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Bool")))))
(DFunDef false "isChecked" ((PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (POr (PCon "KeptOne" (PVar "text") PWild) (PCon "KeptGraph" (PVar "text") PWild PWild))) () (EBinOp "==" (EVar "text") (EVar "src"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "completionEnvFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "HoverEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))))))
(DFunDef false "completionEnvFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "docs")) (ELetGroup ((lgb "trust" (clause () (EApp (EApp (EVar "placedTrust") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri"))))) (lgb "primitives" (clause () (EIf (EFieldAccess (EVar "trust") "etTrusted") (EListLit) (EVar "internalExterns")))) (lgb "private" (clause () (EApp (EApp (EVar "omFromNames") (EVar "primitives")) (EApp (EVar "corePrivateNames") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnCoreSrc")))))) (lgb "offered" (clause ((PVar "imported")) (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "$"))) (EVar "name"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "imported")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "private")))))))))) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "env")) (ETuple (EVar "env") (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EApp (EVar "offered") (EFieldAccess (EVar "env") "heImported")) (EBinOp "++" (EFieldAccess (EVar "env") "hePrelude") (EFieldAccess (EVar "env") "heSeed"))))))) (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "docs")))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "env") (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EApp (EVar "offered") (EVar "omEmpty")) (EBinOp "++" (EFieldAccess (EVar "env") "hePrelude") (EFieldAccess (EVar "env") "heSeed"))))))))))))
(DTypeSig false "lspEntryReadIn" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))))))))
(DFunDef false "lspEntryReadIn" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "rootFile") (PVar "derived"))) (EBlock (DoLet false false (PVar "entryFile") (EApp (EApp (EApp (EVar "entryFileFrom") (EFieldAccess (EVar "derived") "dpHome")) (EListLit (EApp (EVar "projectDirOf") (EVar "derived")) (EVar "stdlibDir"))) (EVar "rootFile"))) (DoExpr (ETuple (EVar "entryFile") (ELam ((PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "openReader") (EVar "stdlibDir")) (EVar "opens")) (EVar "docs"))) (DoExpr (ELam ((PVar "path")) (EApp (EVar "read") (EApp (EApp (EApp (EVar "bufferPath") (EVar "rootFile")) (EVar "entryFile")) (EVar "path")))))))))))
(DFunDef false "lspEntryReadIn" ((PVar "stdlibDir") (PCon "NoFile" (PVar "uri"))) (ETuple (EVar "textEntry") (ELam ((PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "openReader") (EVar "stdlibDir")) (EVar "opens")) (EVar "docs"))) (DoExpr (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "read") (EVar "path")))))))))
(DTypeSig false "bufferPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "bufferPath" ((PVar "rootFile") (PVar "entryFile") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "entryFile")) (EVar "rootFile") (EVar "path")))
