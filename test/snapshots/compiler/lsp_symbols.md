# META
source_lines=157
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_symbols.mdk — the workspace symbols: the declarations of a project
-- whose name an editor's query may mean, from the symbol index.

import hash_map.{get as hmGet, insertInPlace as hmSet, new as hmNew}
import json.{Json(..), jObject, jArray}
import list.{sortOn, take, head, uniqueOn}
import string.{chars, startsWith, contains, toLower}
import support.source_index.{indexSource}
import tools.agent_symbols.{
  Site(..), Snapshot, Symbol(..), SymbolKind(..), Target(..), allSymbols,
  definitionSite, sourceText
}
import tools.lsp_positions.{locToLspRange}
import support.manifest.{manifestThere}
import support.path.{canonicalOrSelf}
import tools.lsp_asked.{projectDocument}
import tools.lsp_documents.{Docs, docsRevision, docsPrepareResult}
import tools.lsp_message.{requestUri, writeMessage, responseMsg, fieldStr}
import tools.lsp_names.{ProjectDocument(..), snapshotOfDocument}
import tools.lsp_placement.{pathOfUri, nameOfPath}
import tools.syntax_queries.{symbolsFromRecovered}

-- The most symbols one answer has.  An editor asks again as the query grows.
mostSymbols : Int
mostSymbols = 256

{- | How far [name] is from [query], which is in lower case: 0 when it is the name, 1 when
   the name starts with it, 2 when the name has it, and 3 when the name has its letters in
   order.

   > map (closeness "lso") ["LsO", "lsof", "allSome", "lineStartsOf", "slot"]
   [Some 0, Some 1, Some 2, Some 3, None] -}
closeness : String -> String -> Option Int
closeness query name =
  let lower = toLower name
  if lower == query then
    Some 0
  else if startsWith query lower then
    Some 1
  else if contains query lower then
    Some 2
  else if inOrder (chars query) (chars lower) then
    Some 3
  else
    None

inOrder : List Char -> List Char -> Bool
inOrder [] _ = True
inOrder _ [] = False
inOrder (q :: qs) (c :: cs) = inOrder (if q == c then qs else q :: qs) cs

{- | The project's declarations [query] may mean, the closest first, as the
   `SymbolInformation[]` of the protocol.  [uriOf] names a file. -}
workspaceSymbols : Snapshot ->
  (String -> <IO> String) ->
  String ->
  <IO> List Json
workspaceSymbols snap uriOf query =
  let wanted = toLower query
  let found =
    allSymbols snap
      |> filter (s => not s.syLibrary)
      |> filterMap (s =>
        map
          (near => ((near, stringLength s.syName, s.syName), s))
          (closeness wanted s.syName))
      |> sortOn fst
      |> take mostSymbols
  let files = hmNew ()
  let fileOf path = match hmGet path files
    Some known => known
    None =>
      let made = (uriOf path, map indexSource (sourceText snap path))
      hmSet path made files
      made
  filterMap
    ((_, s) => do
      (Site path loc) <- definitionSite snap (OfSymbol s)
      let (uri, index) = fileOf path
      range <- andThen index (i => locToLspRange i loc)
      Some
        (jObject [
          ("name", JString s.syName),
          ("kind", JInt (kindOf s.syKind)),
          (
            "location",
            jObject [("uri", JString uri), ("range", range)],
          ),
          ("containerName", JString (containerOf s)),
        ]))
    found

containerOf : Symbol -> String
containerOf s = match s.syOwner
  Some owner if owner /= s.syName => "\{s.syModule}.\{owner}"
  _ => s.syModule

-- The `SymbolKind` of the protocol, as the outline of a document has them.
kindOf : SymbolKind -> Int
kindOf KindValue = 12
kindOf KindType = 10
kindOf KindInterface = 11
kindOf KindConstructor = 22
kindOf KindField = 8
kindOf KindMethod = 6
kindOf KindEffect = 24

-- workspace/symbol → SymbolInformation[], of the projects of the open documents and of
-- the folders the client has open.
export
handleWorkspaceSymbol : String -> Json -> Json -> Docs -> <IO> Unit
handleWorkspaceSymbol stdlibDir idJson params docs =
  let query = optionOr "" (fieldStr "query" params)
  let opened =
    map ((uri, src) => projectDocument stdlibDir uri src docs) docs.dcTexts
  let blank = ProjectDocument {
    prStdlib = stdlibDir,
    prRoot = "",
    prFile = "",
    prText = "",
    prBuffers = [],
  }
  let (anyDocument, names) = optionOr (blank, []) (head opened)
  let folders =
    filterMap
      (folder => match pathOfUri folder
        Some dir if manifestThere dir =>
          Some ({ anyDocument | prRoot = canonicalOrSelf dir })
        _ => None)
      docs.dcClient.clFolders
  let projects = uniqueOn (d => d.prRoot) (map fst opened ++ folders)
  let found =
    flatMap
      (project =>
        workspaceSymbols
          (snapshotOfDocument docs.dcSymbols project)
          (nameOfPath names)
          query)
      projects
  writeMessage (responseMsg idJson (jArray found))

-- textDocument/documentSymbol → DocumentSymbol[].  The syntax is taken as prepared: a
-- document over the cache's limits has symbols too.
export
handleDocumentSymbol : Json -> Json -> Docs -> <IO> Docs
handleDocumentSymbol idJson params docs =
  let (result, updated) = match requestUri params
    None => (JNull, docs)
    Some uri =>
      let (held, syntax) = docsPrepareResult uri docs
      let symbols = do
        revision <- docsRevision uri docs
        prepared <- syntax
        toOption (symbolsFromRecovered revision prepared)
      (option JNull jArray symbols, held)
  writeMessage (responseMsg idJson result)
  updated
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "take" false) (mem "head" false) (mem "uniqueOn" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "startsWith" false) (mem "contains" false) (mem "toLower" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "SymbolKind" true) (mem "Target" true) (mem "allSymbols" false) (mem "definitionSite" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("tools" "lsp_asked") ((mem "projectDocument" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsRevision" false) (mem "docsPrepareResult" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false) (mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "ProjectDocument" true) (mem "snapshotOfDocument" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "pathOfUri" false) (mem "nameOfPath" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "symbolsFromRecovered" false))))
(DTypeSig false "mostSymbols" (TyCon "Int"))
(DFunDef false "mostSymbols" () (ELit (LInt 256)))
(DTypeSig false "closeness" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "closeness" ((PVar "query") (PVar "name")) (EBlock (DoLet false false (PVar "lower") (EApp (EVar "toLower") (EVar "name"))) (DoExpr (EIf (EBinOp "==" (EVar "lower") (EVar "query")) (EApp (EVar "Some") (ELit (LInt 0))) (EIf (EApp (EApp (EVar "startsWith") (EVar "query")) (EVar "lower")) (EApp (EVar "Some") (ELit (LInt 1))) (EIf (EApp (EApp (EVar "contains") (EVar "query")) (EVar "lower")) (EApp (EVar "Some") (ELit (LInt 2))) (EIf (EApp (EApp (EVar "inOrder") (EApp (EVar "chars") (EVar "query"))) (EApp (EVar "chars") (EVar "lower"))) (EApp (EVar "Some") (ELit (LInt 3))) (EVar "None"))))))))
(DTypeSig false "inOrder" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "inOrder" ((PList) PWild) (EVar "True"))
(DFunDef false "inOrder" (PWild (PList)) (EVar "False"))
(DFunDef false "inOrder" ((PCons (PVar "q") (PVar "qs")) (PCons (PVar "c") (PVar "cs"))) (EApp (EApp (EVar "inOrder") (EIf (EBinOp "==" (EVar "q") (EVar "c")) (EVar "qs") (EBinOp "::" (EVar "q") (EVar "qs")))) (EVar "cs")))
(DTypeSig false "workspaceSymbols" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "workspaceSymbols" ((PVar "snap") (PVar "uriOf") (PVar "query")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "toLower") (EVar "query"))) (DoLet false false (PVar "found") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "allSymbols") (EVar "snap")) (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary"))))) (EApp (EVar "filterMap") (ELam ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "near")) (ETuple (ETuple (EVar "near") (EApp (EVar "stringLength") (EFieldAccess (EVar "s") "syName")) (EFieldAccess (EVar "s") "syName")) (EVar "s")))) (EApp (EApp (EVar "closeness") (EVar "wanted")) (EFieldAccess (EVar "s") "syName")))))) (EApp (EVar "sortOn") (EVar "fst"))) (EApp (EVar "take") (EVar "mostSymbols")))) (DoLet false false (PVar "files") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "fileOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "files")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "made") (ETuple (EApp (EVar "uriOf") (EVar "path")) (EApp (EApp (EVar "map") (EVar "indexSource")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "made")) (EVar "files"))) (DoExpr (EVar "made"))))))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple PWild (PVar "s"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Site" (PVar "path") (PVar "loc")) () (ELet false (PTuple (PVar "uri") (PVar "index")) (EApp (EVar "fileOf") (EVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThen") (EVar "index")) (ELam ((PVar "i")) (EApp (EApp (EVar "locToLspRange") (EVar "i")) (EVar "loc"))))) (ELam ((PVar "range")) (EApp (EVar "Some") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "s") "syName"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JInt") (EApp (EVar "kindOf") (EFieldAccess (EVar "s") "syKind")))) (ETuple (ELit (LString "location")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "range")) (EVar "range"))))) (ETuple (ELit (LString "containerName")) (EApp (EVar "JString") (EApp (EVar "containerOf") (EVar "s")))))))))))))))) (EVar "found")))))
(DTypeSig false "containerOf" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "containerOf" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "syOwner") (arm (PCon "Some" (PVar "owner")) ((GBool (EBinOp "/=" (EVar "owner") (EFieldAccess (EVar "s") "syName")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "")))) (arm PWild () (EFieldAccess (EVar "s") "syModule"))))
(DTypeSig false "kindOf" (TyFun (TyCon "SymbolKind") (TyCon "Int")))
(DFunDef false "kindOf" ((PCon "KindValue")) (ELit (LInt 12)))
(DFunDef false "kindOf" ((PCon "KindType")) (ELit (LInt 10)))
(DFunDef false "kindOf" ((PCon "KindInterface")) (ELit (LInt 11)))
(DFunDef false "kindOf" ((PCon "KindConstructor")) (ELit (LInt 22)))
(DFunDef false "kindOf" ((PCon "KindField")) (ELit (LInt 8)))
(DFunDef false "kindOf" ((PCon "KindMethod")) (ELit (LInt 6)))
(DFunDef false "kindOf" ((PCon "KindEffect")) (ELit (LInt 24)))
(DTypeSig true "handleWorkspaceSymbol" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleWorkspaceSymbol" ((PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "query") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "fieldStr") (ELit (LString "query"))) (EVar "params")))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "uri") (PVar "src"))) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")))) (EFieldAccess (EVar "docs") "dcTexts"))) (DoLet false false (PVar "blank") (ERecordCreate "ProjectDocument" ((fa "prStdlib" (EVar "stdlibDir")) (fa "prRoot" (ELit (LString ""))) (fa "prFile" (ELit (LString ""))) (fa "prText" (ELit (LString ""))) (fa "prBuffers" (EListLit))))) (DoLet false false (PTuple (PVar "anyDocument") (PVar "names")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "blank") (EListLit))) (EApp (EVar "head") (EVar "opened")))) (DoLet false false (PVar "folders") (EApp (EApp (EVar "filterMap") (ELam ((PVar "folder")) (EMatch (EApp (EVar "pathOfUri") (EVar "folder")) (arm (PCon "Some" (PVar "dir")) ((GBool (EApp (EVar "manifestThere") (EVar "dir")))) (EApp (EVar "Some") (ERecordUpdate (EVar "anyDocument") ((fa "prRoot" (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))) (arm PWild () (EVar "None"))))) (EFieldAccess (EFieldAccess (EVar "docs") "dcClient") "clFolders"))) (DoLet false false (PVar "projects") (EApp (EApp (EVar "uniqueOn") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "prRoot"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "opened")) (EVar "folders")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "flatMap") (ELam ((PVar "project")) (EApp (EApp (EApp (EVar "workspaceSymbols") (EApp (EApp (EVar "snapshotOfDocument") (EFieldAccess (EVar "docs") "dcSymbols")) (EVar "project"))) (EApp (EVar "nameOfPath") (EVar "names"))) (EVar "query")))) (EVar "projects"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "found")))))))
(DTypeSig true "handleDocumentSymbol" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDocumentSymbol" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EBlock (DoLet false false (PTuple (PVar "held") (PVar "syntax")) (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "symbols") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "revision")) (EApp (EApp (EVar "$core.andThen") (EVar "syntax")) (ELam ((PVar "prepared")) (EApp (EVar "toOption") (EApp (EApp (EVar "symbolsFromRecovered") (EVar "revision")) (EVar "prepared")))))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "jArray")) (EVar "symbols")) (EVar "held"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "take" false) (mem "head" false) (mem "uniqueOn" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "startsWith" false) (mem "contains" false) (mem "toLower" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "SymbolKind" true) (mem "Target" true) (mem "allSymbols" false) (mem "definitionSite" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("tools" "lsp_asked") ((mem "projectDocument" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsRevision" false) (mem "docsPrepareResult" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false) (mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "ProjectDocument" true) (mem "snapshotOfDocument" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "pathOfUri" false) (mem "nameOfPath" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "symbolsFromRecovered" false))))
(DTypeSig false "mostSymbols" (TyCon "Int"))
(DFunDef false "mostSymbols" () (ELit (LInt 256)))
(DTypeSig false "closeness" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "closeness" ((PVar "query") (PVar "name")) (EBlock (DoLet false false (PVar "lower") (EApp (EVar "toLower") (EVar "name"))) (DoExpr (EIf (EBinOp "==" (EVar "lower") (EVar "query")) (EApp (EVar "Some") (ELit (LInt 0))) (EIf (EApp (EApp (EVar "startsWith") (EVar "query")) (EVar "lower")) (EApp (EVar "Some") (ELit (LInt 1))) (EIf (EApp (EApp (EVar "contains") (EVar "query")) (EVar "lower")) (EApp (EVar "Some") (ELit (LInt 2))) (EIf (EApp (EApp (EVar "inOrder") (EApp (EVar "chars") (EVar "query"))) (EApp (EVar "chars") (EVar "lower"))) (EApp (EVar "Some") (ELit (LInt 3))) (EVar "None"))))))))
(DTypeSig false "inOrder" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "inOrder" ((PList) PWild) (EVar "True"))
(DFunDef false "inOrder" (PWild (PList)) (EVar "False"))
(DFunDef false "inOrder" ((PCons (PVar "q") (PVar "qs")) (PCons (PVar "c") (PVar "cs"))) (EApp (EApp (EVar "inOrder") (EIf (EBinOp "==" (EVar "q") (EVar "c")) (EVar "qs") (EBinOp "::" (EVar "q") (EVar "qs")))) (EVar "cs")))
(DTypeSig false "workspaceSymbols" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "workspaceSymbols" ((PVar "snap") (PVar "uriOf") (PVar "query")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "toLower") (EVar "query"))) (DoLet false false (PVar "found") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "allSymbols") (EVar "snap")) (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary"))))) (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "near")) (ETuple (ETuple (EVar "near") (EApp (EVar "stringLength") (EFieldAccess (EVar "s") "syName")) (EFieldAccess (EVar "s") "syName")) (EVar "s")))) (EApp (EApp (EVar "closeness") (EVar "wanted")) (EFieldAccess (EVar "s") "syName")))))) (EApp (EVar "sortOn") (EVar "fst"))) (EApp (EVar "take") (EVar "mostSymbols")))) (DoLet false false (PVar "files") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "fileOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "files")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "made") (ETuple (EApp (EVar "uriOf") (EVar "path")) (EApp (EApp (EMethodRef "map") (EVar "indexSource")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "made")) (EVar "files"))) (DoExpr (EVar "made"))))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple PWild (PVar "s"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Site" (PVar "path") (PVar "loc")) () (ELet false (PTuple (PVar "uri") (PVar "index")) (EApp (EVar "fileOf") (EVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "andThen") (EMethodRef "index")) (ELam ((PVar "i")) (EApp (EApp (EVar "locToLspRange") (EVar "i")) (EVar "loc"))))) (ELam ((PVar "range")) (EApp (EVar "Some") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "s") "syName"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JInt") (EApp (EVar "kindOf") (EFieldAccess (EVar "s") "syKind")))) (ETuple (ELit (LString "location")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "range")) (EVar "range"))))) (ETuple (ELit (LString "containerName")) (EApp (EVar "JString") (EApp (EVar "containerOf") (EVar "s")))))))))))))))) (EVar "found")))))
(DTypeSig false "containerOf" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "containerOf" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "syOwner") (arm (PCon "Some" (PVar "owner")) ((GBool (EBinOp "/=" (EVar "owner") (EFieldAccess (EVar "s") "syName")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "")))) (arm PWild () (EFieldAccess (EVar "s") "syModule"))))
(DTypeSig false "kindOf" (TyFun (TyCon "SymbolKind") (TyCon "Int")))
(DFunDef false "kindOf" ((PCon "KindValue")) (ELit (LInt 12)))
(DFunDef false "kindOf" ((PCon "KindType")) (ELit (LInt 10)))
(DFunDef false "kindOf" ((PCon "KindInterface")) (ELit (LInt 11)))
(DFunDef false "kindOf" ((PCon "KindConstructor")) (ELit (LInt 22)))
(DFunDef false "kindOf" ((PCon "KindField")) (ELit (LInt 8)))
(DFunDef false "kindOf" ((PCon "KindMethod")) (ELit (LInt 6)))
(DFunDef false "kindOf" ((PCon "KindEffect")) (ELit (LInt 24)))
(DTypeSig true "handleWorkspaceSymbol" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleWorkspaceSymbol" ((PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "query") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "fieldStr") (ELit (LString "query"))) (EVar "params")))) (DoLet false false (PVar "opened") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "uri") (PVar "src"))) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")))) (EFieldAccess (EVar "docs") "dcTexts"))) (DoLet false false (PVar "blank") (ERecordCreate "ProjectDocument" ((fa "prStdlib" (EVar "stdlibDir")) (fa "prRoot" (ELit (LString ""))) (fa "prFile" (ELit (LString ""))) (fa "prText" (ELit (LString ""))) (fa "prBuffers" (EListLit))))) (DoLet false false (PTuple (PVar "anyDocument") (PVar "names")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "blank") (EListLit))) (EApp (EVar "head") (EVar "opened")))) (DoLet false false (PVar "folders") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "folder")) (EMatch (EApp (EVar "pathOfUri") (EVar "folder")) (arm (PCon "Some" (PVar "dir")) ((GBool (EApp (EVar "manifestThere") (EVar "dir")))) (EApp (EVar "Some") (ERecordUpdate (EVar "anyDocument") ((fa "prRoot" (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))) (arm PWild () (EVar "None"))))) (EFieldAccess (EFieldAccess (EVar "docs") "dcClient") "clFolders"))) (DoLet false false (PVar "projects") (EApp (EApp (EVar "uniqueOn") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "prRoot"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "opened")) (EVar "folders")))) (DoLet false false (PVar "found") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "project")) (EApp (EApp (EApp (EVar "workspaceSymbols") (EApp (EApp (EVar "snapshotOfDocument") (EFieldAccess (EVar "docs") "dcSymbols")) (EVar "project"))) (EApp (EVar "nameOfPath") (EVar "names"))) (EVar "query")))) (EVar "projects"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "found")))))))
(DTypeSig true "handleDocumentSymbol" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDocumentSymbol" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EBlock (DoLet false false (PTuple (PVar "held") (PVar "syntax")) (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "symbols") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "revision")) (EApp (EApp (EVar "$core.andThen") (EVar "syntax")) (ELam ((PVar "prepared")) (EApp (EVar "toOption") (EApp (EApp (EVar "symbolsFromRecovered") (EVar "revision")) (EVar "prepared")))))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "jArray")) (EVar "symbols")) (EVar "held"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
