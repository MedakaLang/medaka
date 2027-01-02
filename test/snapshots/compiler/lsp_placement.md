# META
source_lines=163
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_placement.mdk — which file a document's URI names, the project that
-- file is in and what it is trusted for, and the names an open document goes by: the
-- ledger's key of its file and the URI its client spelled.

import driver.module_trust.{isPreludeFile, EntryTrust(..), entryTrustFrom}
import driver.search_roots.{
  targetSearchRootsOf, DerivedProject, deriveProject, projectRootFrom
}
import driver.profile_select.{carryManifestProfileIn}
import frontend.resolve_trust.{TrustClass(..)}
import list.{partition, lookup}
import string.{indexOf}
import support.path.{canonicalOrSelf, dirOf, baseName, joinPath}
import support.util.{startsWith, preludeModuleId}
import tools.lsp_publish.{fileUri, uriLocalPath, uriSpellings}
import types.target_profile.{selectedProfile}

-- The key an MCP door gives a caller's `file` path as a document's uri.  The
-- LSP reads a uri by RFC 3986 section 3.1, so a relative path whose text before
-- its first `/` holds a `:` would name a scheme, and a path with no `/` would
-- name no directory.  Those two get `./` in front; an absolute path, a path
-- already starting `./` or `../`, and any other relative path keep their text.
export
mcpDocumentKey : String -> String
mcpDocumentKey path
  | startsWith "/" path || startsWith "./" path || startsWith "../" path = path
  | otherwise = match indexOf "/" path
    None => "./" ++ path
    Some slash => match indexOf ":" path
      Some colon => if colon < slash then "./" ++ path else path
      None => path

-- The module id of a document analysed alone: the prelude's for the prelude's own
-- file, and none for any other.
export
documentId : String -> Placement -> <IO> String
documentId stdlibDir (OnDisk file _) =
  if isPreludeFile stdlibDir file then preludeModuleId else ""
documentId _ (NoFile _) = ""

-- The local file a URI names (`tools.lsp_publish`), or `None` when it names
-- none; the loader works in plain paths. A raw `%` in a client's spelling is
-- ambiguous, so the decoded path wins when it exists on disk, else the text as
-- spelled when that exists, else the decoded path.
export
pathOfUri : String -> <FileRead> Option String
pathOfUri uri = match filter fileExists (uriSpellings uri)
  path :: _ => Some path
  [] => uriLocalPath uri

-- Where the document open under a URI is analysed: as the file at a local
-- path, in the project derived from it; or, when its URI names no local file,
-- as a text of no project whose imports resolve over the stdlib alone.
public export data Placement = OnDisk String DerivedProject | NoFile String

export
placementOf : String -> String -> <IO> Placement
placementOf stdlibDir uri = match pathOfUri uri
  Some path => OnDisk path (deriveProject stdlibDir path)
  None => NoFile uri

-- The name the document's own diagnostics are stated under: its file's path,
-- or the URI that names no file.
export
placedName : Placement -> String
placedName (OnDisk path _) = path
placedName (NoFile uri) = uri

-- What the internal-extern guard trusts the document for: one under the
-- stdlib, or in a project that grants `allow-internal`; a document in no
-- project is trusted for nothing.
export
placedTrust : String -> Placement -> <IO> EntryTrust
placedTrust stdlibDir (OnDisk file derived) =
  entryTrustFrom (projectRootFrom derived) file stdlibDir
placedTrust _ (NoFile _) =
  EntryTrust { etTrusted = False, etClass = TrustNoFile }

-- The search roots of the document's imports, the stdlib last.
export
placedRoots : String -> Placement -> <IO> List String
placedRoots stdlibDir (OnDisk _ derived) = targetSearchRootsOf derived stdlibDir
placedRoots stdlibDir (NoFile _) = [stdlibDir]

export
uriOfPath : String -> String
uriOfPath path = fileUri path

-- Put the profile of the project holding a document in force, chosen afresh per
-- drive because one server serves many projects.  A manifest whose `[target]`
-- cannot be read leaves the file under no profile; the fault is the package
-- graph's, which the document's analysis states.  A document in no project is
-- under no profile.
export
selectProfileOf : Placement -> <IO> Unit
selectProfileOf (OnDisk _ derived) =
  bestEffort
    "the package graph states the fault the profile could not be read for"
    (carryManifestProfileIn derived)
selectProfileOf (NoFile _) = selectedProfile := None

-- The ledger's key for the file at [path]: its real path, or, when it has none
-- (a dangling link), its directory's real path joined with its own name, so a
-- later live file at that path is the same entry.
export
ledgerKey : (path : String) -> <FileRead> String
ledgerKey path = match canonicalizePath path
  Ok real => real
  Err _ => joinPath (canonicalOrSelf (dirOf path)) (baseName path)

-- The ledger's key for the document open under [uri]: its file's, or, when
-- [uri] names no local file, [uri] itself.
export
documentKey : String -> <FileRead> String
documentKey uri = match pathOfUri uri
  Some path => ledgerKey path
  None => uri

-- The ledger key and URI of each open document, the one open under [own] first:
-- a file open under two URIs is named by the first.
export
openNames : String -> List (String, a) -> <FileRead> List (String, String)
openNames own xs = ownFirst own (openTable xs)

-- The ledger key and URI of each document in [xs]: one canonicalisation each,
-- read once per message and ordered for each analysis the message runs by
-- `ownFirst`.
export
openTable : List (String, a) -> <FileRead> List (String, String)
openTable xs = map ((uri, _) => (documentKey uri, uri)) xs

-- [table] with the entry open under [own] first.
export
ownFirst : String -> List (String, String) -> List (String, String)
ownFirst own table =
  let (ownNames, rest) = partition ((_, uri) => uri == own) table
  ownNames ++ rest

-- Whether [key] is a path the MCP doors pass as a document key, not a URI.
isSchemeLessKey : String -> Bool
isSchemeLessKey key = uriLocalPath key == Some key

-- The URI [path] is named by: that of the open document whose file it is, as
-- its client spelled it, else its ledger key's `file:` URI. A path that is not
-- absolute, and a document keyed by a scheme-less string, belong to
-- medaka_find, whose goldens pin `uriOfPath`: no publication names them.
export
nameOfPath : List (String, String) -> String -> <FileRead> String
nameOfPath opens path
  | not (startsWith "/" path) = uriOfPath path
  | otherwise = match openDocumentAt opens path
    (_, Some uri) => if isSchemeLessKey uri then uriOfPath uri else uri
    (key, None) => fileUri key

-- The ledger key of the file at [path], and the URI of the open document of
-- that file [opens] lists first, if one is open.
export
openDocumentAt : List (String, String) ->
  String ->
  <FileRead> (String, Option String)
openDocumentAt opens path =
  let key = ledgerKey path
  (key, lookup key opens)
# DESUGAR
(DUse false (UseGroup ("driver" "module_trust") ((mem "isPreludeFile" false) (mem "EntryTrust" true) (mem "entryTrustFrom" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRootsOf" false) (mem "DerivedProject" false) (mem "deriveProject" false) (mem "projectRootFrom" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfileIn" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" true))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "indexOf" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "baseName" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "fileUri" false) (mem "uriLocalPath" false) (mem "uriSpellings" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DTypeSig true "mcpDocumentKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "mcpDocumentKey" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "path"))) (EApp (EApp (EVar "startsWith") (ELit (LString "../"))) (EVar "path"))) (EVar "path") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "None") () (EBinOp "++" (ELit (LString "./")) (EVar "path"))) (arm (PCon "Some" (PVar "slash")) () (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString ":"))) (EVar "path")) (arm (PCon "Some" (PVar "colon")) () (EIf (EBinOp "<" (EVar "colon") (EVar "slash")) (EBinOp "++" (ELit (LString "./")) (EVar "path")) (EVar "path"))) (arm (PCon "None") () (EVar "path"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "documentId" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "documentId" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "file") PWild)) (EIf (EApp (EApp (EVar "isPreludeFile") (EVar "stdlibDir")) (EVar "file")) (EVar "preludeModuleId") (ELit (LString ""))))
(DFunDef false "documentId" (PWild (PCon "NoFile" PWild)) (ELit (LString "")))
(DTypeSig true "pathOfUri" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pathOfUri" ((PVar "uri")) (EMatch (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EVar "uriSpellings") (EVar "uri"))) (arm (PCons (PVar "path") PWild) () (EApp (EVar "Some") (EVar "path"))) (arm (PList) () (EApp (EVar "uriLocalPath") (EVar "uri")))))
(DData Public "Placement" () ((variant "OnDisk" (ConPos (TyCon "String") (TyCon "DerivedProject"))) (variant "NoFile" (ConPos (TyCon "String")))) ())
(DTypeSig true "placementOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Placement")))))
(DFunDef false "placementOf" ((PVar "stdlibDir") (PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "OnDisk") (EVar "path")) (EApp (EApp (EVar "deriveProject") (EVar "stdlibDir")) (EVar "path")))) (arm (PCon "None") () (EApp (EVar "NoFile") (EVar "uri")))))
(DTypeSig true "placedName" (TyFun (TyCon "Placement") (TyCon "String")))
(DFunDef false "placedName" ((PCon "OnDisk" (PVar "path") PWild)) (EVar "path"))
(DFunDef false "placedName" ((PCon "NoFile" (PVar "uri"))) (EVar "uri"))
(DTypeSig true "placedTrust" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "placedTrust" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "file") (PVar "derived"))) (EApp (EApp (EApp (EVar "entryTrustFrom") (EApp (EVar "projectRootFrom") (EVar "derived"))) (EVar "file")) (EVar "stdlibDir")))
(DFunDef false "placedTrust" (PWild (PCon "NoFile" PWild)) (ERecordCreate "EntryTrust" ((fa "etTrusted" (EVar "False")) (fa "etClass" (EVar "TrustNoFile")))))
(DTypeSig true "placedRoots" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "placedRoots" ((PVar "stdlibDir") (PCon "OnDisk" PWild (PVar "derived"))) (EApp (EApp (EVar "targetSearchRootsOf") (EVar "derived")) (EVar "stdlibDir")))
(DFunDef false "placedRoots" ((PVar "stdlibDir") (PCon "NoFile" PWild)) (EListLit (EVar "stdlibDir")))
(DTypeSig true "uriOfPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "uriOfPath" ((PVar "path")) (EApp (EVar "fileUri") (EVar "path")))
(DTypeSig true "selectProfileOf" (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "selectProfileOf" ((PCon "OnDisk" PWild (PVar "derived"))) (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph states the fault the profile could not be read for"))) (EApp (EVar "carryManifestProfileIn") (EVar "derived"))))
(DFunDef false "selectProfileOf" ((PCon "NoFile" PWild)) (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None")))
(DTypeSig true "ledgerKey" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "ledgerKey" ((PVar "path")) (EMatch (EApp (EVar "canonicalizePath") (EVar "path")) (arm (PCon "Ok" (PVar "real")) () (EVar "real")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "path")))) (EApp (EVar "baseName") (EVar "path"))))))
(DTypeSig true "documentKey" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "documentKey" ((PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) () (EApp (EVar "ledgerKey") (EVar "path"))) (arm (PCon "None") () (EVar "uri"))))
(DTypeSig true "openNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "openNames" ((PVar "own") (PVar "xs")) (EApp (EApp (EVar "ownFirst") (EVar "own")) (EApp (EVar "openTable") (EVar "xs"))))
(DTypeSig true "openTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "openTable" ((PVar "xs")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "uri") PWild)) (ETuple (EApp (EVar "documentKey") (EVar "uri")) (EVar "uri")))) (EVar "xs")))
(DTypeSig true "ownFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ownFirst" ((PVar "own") (PVar "table")) (EBlock (DoLet false false (PTuple (PVar "ownNames") (PVar "rest")) (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PVar "uri"))) (EBinOp "==" (EVar "uri") (EVar "own")))) (EVar "table"))) (DoExpr (EBinOp "++" (EVar "ownNames") (EVar "rest")))))
(DTypeSig false "isSchemeLessKey" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSchemeLessKey" ((PVar "key")) (EBinOp "==" (EApp (EVar "uriLocalPath") (EVar "key")) (EApp (EVar "Some") (EVar "key"))))
(DTypeSig true "nameOfPath" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String")))))
(DFunDef false "nameOfPath" ((PVar "opens") (PVar "path")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "uriOfPath") (EVar "path")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path")) (arm (PTuple PWild (PCon "Some" (PVar "uri"))) () (EIf (EApp (EVar "isSchemeLessKey") (EVar "uri")) (EApp (EVar "uriOfPath") (EVar "uri")) (EVar "uri"))) (arm (PTuple (PVar "key") (PCon "None")) () (EApp (EVar "fileUri") (EVar "key")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "openDocumentAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "openDocumentAt" ((PVar "opens") (PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "ledgerKey") (EVar "path"))) (DoExpr (ETuple (EVar "key") (EApp (EApp (EVar "lookup") (EVar "key")) (EVar "opens"))))))
# MARK
(DUse false (UseGroup ("driver" "module_trust") ((mem "isPreludeFile" false) (mem "EntryTrust" true) (mem "entryTrustFrom" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRootsOf" false) (mem "DerivedProject" false) (mem "deriveProject" false) (mem "projectRootFrom" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfileIn" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" true))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "indexOf" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "baseName" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "fileUri" false) (mem "uriLocalPath" false) (mem "uriSpellings" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DTypeSig true "mcpDocumentKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "mcpDocumentKey" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "path"))) (EApp (EApp (EVar "startsWith") (ELit (LString "../"))) (EVar "path"))) (EVar "path") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "None") () (EBinOp "++" (ELit (LString "./")) (EVar "path"))) (arm (PCon "Some" (PVar "slash")) () (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString ":"))) (EVar "path")) (arm (PCon "Some" (PVar "colon")) () (EIf (EBinOp "<" (EVar "colon") (EVar "slash")) (EBinOp "++" (ELit (LString "./")) (EVar "path")) (EVar "path"))) (arm (PCon "None") () (EVar "path"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "documentId" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "documentId" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "file") PWild)) (EIf (EApp (EApp (EVar "isPreludeFile") (EVar "stdlibDir")) (EVar "file")) (EVar "preludeModuleId") (ELit (LString ""))))
(DFunDef false "documentId" (PWild (PCon "NoFile" PWild)) (ELit (LString "")))
(DTypeSig true "pathOfUri" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pathOfUri" ((PVar "uri")) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EVar "uriSpellings") (EVar "uri"))) (arm (PCons (PVar "path") PWild) () (EApp (EVar "Some") (EVar "path"))) (arm (PList) () (EApp (EVar "uriLocalPath") (EVar "uri")))))
(DData Public "Placement" () ((variant "OnDisk" (ConPos (TyCon "String") (TyCon "DerivedProject"))) (variant "NoFile" (ConPos (TyCon "String")))) ())
(DTypeSig true "placementOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Placement")))))
(DFunDef false "placementOf" ((PVar "stdlibDir") (PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "OnDisk") (EVar "path")) (EApp (EApp (EVar "deriveProject") (EVar "stdlibDir")) (EVar "path")))) (arm (PCon "None") () (EApp (EVar "NoFile") (EVar "uri")))))
(DTypeSig true "placedName" (TyFun (TyCon "Placement") (TyCon "String")))
(DFunDef false "placedName" ((PCon "OnDisk" (PVar "path") PWild)) (EVar "path"))
(DFunDef false "placedName" ((PCon "NoFile" (PVar "uri"))) (EVar "uri"))
(DTypeSig true "placedTrust" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "placedTrust" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "file") (PVar "derived"))) (EApp (EApp (EApp (EVar "entryTrustFrom") (EApp (EVar "projectRootFrom") (EVar "derived"))) (EVar "file")) (EVar "stdlibDir")))
(DFunDef false "placedTrust" (PWild (PCon "NoFile" PWild)) (ERecordCreate "EntryTrust" ((fa "etTrusted" (EVar "False")) (fa "etClass" (EVar "TrustNoFile")))))
(DTypeSig true "placedRoots" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "placedRoots" ((PVar "stdlibDir") (PCon "OnDisk" PWild (PVar "derived"))) (EApp (EApp (EVar "targetSearchRootsOf") (EVar "derived")) (EVar "stdlibDir")))
(DFunDef false "placedRoots" ((PVar "stdlibDir") (PCon "NoFile" PWild)) (EListLit (EVar "stdlibDir")))
(DTypeSig true "uriOfPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "uriOfPath" ((PVar "path")) (EApp (EVar "fileUri") (EVar "path")))
(DTypeSig true "selectProfileOf" (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "selectProfileOf" ((PCon "OnDisk" PWild (PVar "derived"))) (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph states the fault the profile could not be read for"))) (EApp (EVar "carryManifestProfileIn") (EVar "derived"))))
(DFunDef false "selectProfileOf" ((PCon "NoFile" PWild)) (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None")))
(DTypeSig true "ledgerKey" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "ledgerKey" ((PVar "path")) (EMatch (EApp (EVar "canonicalizePath") (EVar "path")) (arm (PCon "Ok" (PVar "real")) () (EVar "real")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "path")))) (EApp (EVar "baseName") (EVar "path"))))))
(DTypeSig true "documentKey" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "documentKey" ((PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) () (EApp (EVar "ledgerKey") (EVar "path"))) (arm (PCon "None") () (EVar "uri"))))
(DTypeSig true "openNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "openNames" ((PVar "own") (PVar "xs")) (EApp (EApp (EVar "ownFirst") (EVar "own")) (EApp (EVar "openTable") (EVar "xs"))))
(DTypeSig true "openTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "openTable" ((PVar "xs")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "uri") PWild)) (ETuple (EApp (EVar "documentKey") (EVar "uri")) (EVar "uri")))) (EVar "xs")))
(DTypeSig true "ownFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ownFirst" ((PVar "own") (PVar "table")) (EBlock (DoLet false false (PTuple (PVar "ownNames") (PVar "rest")) (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PVar "uri"))) (EBinOp "==" (EVar "uri") (EVar "own")))) (EVar "table"))) (DoExpr (EBinOp "++" (EVar "ownNames") (EVar "rest")))))
(DTypeSig false "isSchemeLessKey" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSchemeLessKey" ((PVar "key")) (EBinOp "==" (EApp (EVar "uriLocalPath") (EVar "key")) (EApp (EVar "Some") (EVar "key"))))
(DTypeSig true "nameOfPath" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String")))))
(DFunDef false "nameOfPath" ((PVar "opens") (PVar "path")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "uriOfPath") (EVar "path")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path")) (arm (PTuple PWild (PCon "Some" (PVar "uri"))) () (EIf (EApp (EVar "isSchemeLessKey") (EVar "uri")) (EApp (EVar "uriOfPath") (EVar "uri")) (EVar "uri"))) (arm (PTuple (PVar "key") (PCon "None")) () (EApp (EVar "fileUri") (EVar "key")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "openDocumentAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "openDocumentAt" ((PVar "opens") (PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "ledgerKey") (EVar "path"))) (DoExpr (ETuple (EVar "key") (EApp (EApp (EVar "lookup") (EVar "key")) (EVar "opens"))))))
