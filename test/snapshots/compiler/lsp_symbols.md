# META
source_lines=100
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_symbols.mdk — the workspace symbols: the declarations of a project
-- whose name an editor's query may mean, from the symbol index.

import hash_map.{get as hmGet, insertInPlace as hmSet, new as hmNew}
import json.{Json(..), jObject}
import list.{sortOn, take}
import string.{chars, startsWith, contains, toLower}
import support.source_index.{indexSource}
import tools.agent_symbols.{
  Site(..), Snapshot, Symbol(..), SymbolKind(..), Target(..), allSymbols,
  definitionSite, sourceText
}
import tools.lsp_positions.{locToLspRange}

-- The most symbols one answer has.  An editor asks again as the query grows.
mostSymbols : Int
mostSymbols = 256

{- | How far [name] is from [query], which is in lower case: 0 when it is the name, 1 when
   the name starts with it, 2 when the name has it, and 3 when the name has its letters in
   order.

   > map (closeness "lso") ["LsO", "lsof", "allSome", "lineStartsOf", "slot"]
   [Some 0, Some 1, Some 2, Some 3, None] -}
export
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
export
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "startsWith" false) (mem "contains" false) (mem "toLower" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "SymbolKind" true) (mem "Target" true) (mem "allSymbols" false) (mem "definitionSite" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false))))
(DTypeSig false "mostSymbols" (TyCon "Int"))
(DFunDef false "mostSymbols" () (ELit (LInt 256)))
(DTypeSig true "closeness" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "closeness" ((PVar "query") (PVar "name")) (EBlock (DoLet false false (PVar "lower") (EApp (EVar "toLower") (EVar "name"))) (DoExpr (EIf (EBinOp "==" (EVar "lower") (EVar "query")) (EApp (EVar "Some") (ELit (LInt 0))) (EIf (EApp (EApp (EVar "startsWith") (EVar "query")) (EVar "lower")) (EApp (EVar "Some") (ELit (LInt 1))) (EIf (EApp (EApp (EVar "contains") (EVar "query")) (EVar "lower")) (EApp (EVar "Some") (ELit (LInt 2))) (EIf (EApp (EApp (EVar "inOrder") (EApp (EVar "chars") (EVar "query"))) (EApp (EVar "chars") (EVar "lower"))) (EApp (EVar "Some") (ELit (LInt 3))) (EVar "None"))))))))
(DTypeSig false "inOrder" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "inOrder" ((PList) PWild) (EVar "True"))
(DFunDef false "inOrder" (PWild (PList)) (EVar "False"))
(DFunDef false "inOrder" ((PCons (PVar "q") (PVar "qs")) (PCons (PVar "c") (PVar "cs"))) (EApp (EApp (EVar "inOrder") (EIf (EBinOp "==" (EVar "q") (EVar "c")) (EVar "qs") (EBinOp "::" (EVar "q") (EVar "qs")))) (EVar "cs")))
(DTypeSig true "workspaceSymbols" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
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
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "startsWith" false) (mem "contains" false) (mem "toLower" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "SymbolKind" true) (mem "Target" true) (mem "allSymbols" false) (mem "definitionSite" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false))))
(DTypeSig false "mostSymbols" (TyCon "Int"))
(DFunDef false "mostSymbols" () (ELit (LInt 256)))
(DTypeSig true "closeness" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "closeness" ((PVar "query") (PVar "name")) (EBlock (DoLet false false (PVar "lower") (EApp (EVar "toLower") (EVar "name"))) (DoExpr (EIf (EBinOp "==" (EVar "lower") (EVar "query")) (EApp (EVar "Some") (ELit (LInt 0))) (EIf (EApp (EApp (EVar "startsWith") (EVar "query")) (EVar "lower")) (EApp (EVar "Some") (ELit (LInt 1))) (EIf (EApp (EApp (EVar "contains") (EVar "query")) (EVar "lower")) (EApp (EVar "Some") (ELit (LInt 2))) (EIf (EApp (EApp (EVar "inOrder") (EApp (EVar "chars") (EVar "query"))) (EApp (EVar "chars") (EVar "lower"))) (EApp (EVar "Some") (ELit (LInt 3))) (EVar "None"))))))))
(DTypeSig false "inOrder" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "inOrder" ((PList) PWild) (EVar "True"))
(DFunDef false "inOrder" (PWild (PList)) (EVar "False"))
(DFunDef false "inOrder" ((PCons (PVar "q") (PVar "qs")) (PCons (PVar "c") (PVar "cs"))) (EApp (EApp (EVar "inOrder") (EIf (EBinOp "==" (EVar "q") (EVar "c")) (EVar "qs") (EBinOp "::" (EVar "q") (EVar "qs")))) (EVar "cs")))
(DTypeSig true "workspaceSymbols" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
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
