# META
source_lines=204
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_completion.mdk — `textDocument/completion`: what may be written at a
-- cursor, by the kind of place `tools.completion_site` finds there.

import driver.interface_files.{PreludeInputs}
import json.{Json(..), jObject, jArray, get}
import list.{head, unique}
import string.{splitOnce, stripPrefix}
import support.ordmap.{omEmpty, omHasKey, omInsert}
import support.source_index.{indexSource}
import support.util.{startsWith}
import tools.agent_symbols.{SymbolKind(..)}
import tools.completion_site.{
  CompletionSite, Wanted(..), completionSiteAt, localsInScope, receiverText
}
import tools.lint_scope.{Binder}
import tools.lsp_asked.{boundRecords, projectDocument}
import tools.lsp_document_env.{isChecked, completionEnvFor}
import tools.lsp_documents.{Docs, docsPut, docsGet, readAs, repairedSource}
import tools.lsp_env.{HoverEnv, binderScheme}
import tools.lsp_message.{
  requestUri, writeMessage, responseMsg, fieldOr, fieldStr
}
import tools.lsp_names.{RecordType(..), moduleMembers, recordFields}
import tools.lsp_placement.{placementOf, selectProfileOf}
import tools.lsp_positions.{lspPositionToOffset}
import tools.name_places.{NamePlace(..)}
import tools.receivers.{receivedValue}
import tools.source_repair.{signaturesBut}
import types.publish.{PubScheme, ScopeNames, ppPubScheme, pubSchemeIn}
import types.type_spelling.{TypeScope, anyScope}

-- One name completion can offer: its spelling, the protocol's number for its kind, and
-- the scheme of a value or a constructor.
data Offer = Offer String Int (Option PubScheme)

kindFunction : Int
kindFunction = 3

kindConstructor : Int
kindConstructor = 4

kindModule : Int
kindModule = 9

kindField : Int
kindField = 5

kindVariable : Int
kindVariable = 6

kindType : Int
kindType = 7

kindInterface : Int
kindInterface = 8

kindLabel : Int
kindLabel = 23

-- The offers that start with [prefix], each spelling once: the first of a spelling
-- wins, so the nearer tier answers.
filterCompletions : TypeScope -> String -> List Offer -> List Json
filterCompletions scope prefix = go omEmpty
  where
    go _ [] = []
    go seen ((Offer n kind scheme) :: rest)
      | startsWith prefix n && not (omHasKey n seen) =
        jCompletionItem n kind (map (ppPubScheme << pubSchemeIn scope) scheme)
          :: go (omInsert n () seen) rest
      | otherwise = go seen rest

-- One CompletionItem { label, kind, detail }; a name with no scheme has no detail.
jCompletionItem : String -> Int -> Option String -> Json
jCompletionItem label kind detail =
  jObject
    ([("label", JString label), ("kind", JInt kind)]
      ++ option [] (d => [("detail", JString d)]) detail)

-- What a document offers at [place]: a type where one is written, a value or a
-- constructor in an expression or a pattern, and nothing where a declaration makes a
-- name.
offersAt : NamePlace -> ScopeNames -> List (String, PubScheme) -> List Offer
offersAt place names values = match place
  PlaceValue => valueOffers ++ schemeOffers kindConstructor names.snCtors
  PlaceType =>
    plainOffers kindType names.snTypes
      ++ plainOffers kindInterface names.snIfaces
      ++ plainOffers kindLabel names.snLabels
  PlaceTypeHead | PlaceConstructor | PlaceField | PlaceImport => []
  where
    valueOffers = schemeOffers kindFunction values

schemeOffers : Int -> List (String, PubScheme) -> List Offer
schemeOffers kind = map ((n, scheme) => Offer n kind (Some scheme))

plainOffers : Int -> List String -> List Offer
plainOffers kind = map (n => Offer n kind None)

-- What is offered where the cursor is: the names of the kind that stands there and that
-- the place sees.  The declarations of the buffer that do not parse are left out of
-- what is read, so an unfinished one costs no other its names.
completionFor : PreludeInputs -> String -> String -> Json -> Docs -> <IO> Json
completionFor prelude uri src params docs =
  match lspPositionToOffset (indexSource src) (fieldOr "position" params)
    None => JNull
    -- the second `.` of a range asks for nothing
    Some offset if isTyped "." params
      && stringSlice (max 0 (offset - 2)) offset src == ".." => jArray []
    Some offset =>
      let site = completionSiteAt src offset
      let (scope, offers) = offersFor prelude uri src site docs
      jArray (filterCompletions scope site.stPrefix offers)

-- Whether an editor asks by itself, because [char] was typed.
isTyped : String -> Json -> Bool
isTyped char params =
  andThen (get "context" params) (fieldStr "triggerCharacter") == Some char

-- The offers at [site] of the buffer [src], with the scope their types are shown in.
offersFor : PreludeInputs ->
  String ->
  String ->
  CompletionSite ->
  Docs ->
  <IO> (TypeScope, List Offer)
offersFor prelude uri src site docs =
  let (document, _) = projectDocument prelude.pnStdlibDir uri src docs
  let session = docs.dcSymbols
  -- the text to check when the last check did not read the source
  let checked text = signaturesBut (fst site.stAt) (repairedSource text)
  let whole = if isChecked uri src docs then src else checked site.stText
  let envOf _ =
    readAs uri whole docs (text held => completionEnvFor prelude uri text held)
  let fieldsOf record =
    plainOffers kindField (recordFields session document record)
  match site.stWanted
    Unknown => (anyScope, [])
    MemberOf spelling =>
      let offer (name, kind) = Offer name (memberKind kind) None
      -- the import may be one that nothing else makes, so it has to be read whole
      let (asked, _) =
        projectDocument
          prelude.pnStdlibDir
          uri
          site.stText
          (docsPut uri site.stText docs)
      (anyScope, map offer (moduleMembers session asked spelling))
    LabelOf constructor => (anyScope, fieldsOf (Written constructor))
    FieldOf receiver =>
      let record = andThen (receiverText site receiver) (text =>
        boundRecords prelude uri docs (checked text) [receivedValue 0]
          |> head
          |> option None snd)
      (anyScope, option [] fieldsOf record)
    NameIn place qualifier => match envOf ()
      None => (anyScope, [])
      Some (env, values) =>
        let locals =
          if place == PlaceValue && isNone qualifier then
            localOffers env (localsInScope site)
          else
            []
        let known = offersAt place (env.heNames ()) values
        let offered = locals ++ qualifiersOf known ++ known
        (
          env.heTypeScope,
          option offered (q => qualifiedOffers q offered) qualifier,
        )

-- The qualifiers some of [offers] are written under.
qualifiersOf : List Offer -> List Offer
qualifiersOf offers =
  offers
    |> filterMap ((Offer name _ _) => map fst (splitOnce "." name))
    |> unique
    |> plainOffers kindModule

-- The locals [binders], each with the type the check gave it.
localOffers : HoverEnv -> List Binder -> List Offer
localOffers env =
  map (b => Offer b.binderName kindVariable (binderScheme b env.heLocals))

memberKind : SymbolKind -> Int
memberKind KindType = kindType
memberKind KindInterface = kindInterface
memberKind KindEffect = kindLabel
memberKind _ = kindFunction

-- The offers under qualifier [q], as they are written after `q.`.
qualifiedOffers : String -> List Offer -> List Offer
qualifiedOffers q = filterMap ((Offer name kind scheme) =>
  map (n => Offer n kind scheme) (stripPrefix "\{q}." name))

export
handleCompletion : PreludeInputs -> Json -> Json -> Docs -> <IO> Unit
handleCompletion prelude idJson params docs =
  let result = match requestUri params
    None => JNull
    Some uri => match docsGet uri docs
      None => JNull
      Some src =>
        selectProfileOf (placementOf prelude.pnStdlibDir uri)
        completionFor prelude uri src params docs
  writeMessage (responseMsg idJson result)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "get" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "SymbolKind" true))))
(DUse false (UseGroup ("tools" "completion_site") ((mem "CompletionSite" false) (mem "Wanted" true) (mem "completionSiteAt" false) (mem "localsInScope" false) (mem "receiverText" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" false))))
(DUse false (UseGroup ("tools" "lsp_asked") ((mem "boundRecords" false) (mem "projectDocument" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "isChecked" false) (mem "completionEnvFor" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsPut" false) (mem "docsGet" false) (mem "readAs" false) (mem "repairedSource" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "HoverEnv" false) (mem "binderScheme" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false) (mem "fieldOr" false) (mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "RecordType" true) (mem "moduleMembers" false) (mem "recordFields" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "placementOf" false) (mem "selectProfileOf" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true))))
(DUse false (UseGroup ("tools" "receivers") ((mem "receivedValue" false))))
(DUse false (UseGroup ("tools" "source_repair") ((mem "signaturesBut" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "ScopeNames" false) (mem "ppPubScheme" false) (mem "pubSchemeIn" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false) (mem "anyScope" false))))
(DData Private "Offer" () ((variant "Offer" (ConPos (TyCon "String") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "PubScheme"))))) ())
(DTypeSig false "kindFunction" (TyCon "Int"))
(DFunDef false "kindFunction" () (ELit (LInt 3)))
(DTypeSig false "kindConstructor" (TyCon "Int"))
(DFunDef false "kindConstructor" () (ELit (LInt 4)))
(DTypeSig false "kindModule" (TyCon "Int"))
(DFunDef false "kindModule" () (ELit (LInt 9)))
(DTypeSig false "kindField" (TyCon "Int"))
(DFunDef false "kindField" () (ELit (LInt 5)))
(DTypeSig false "kindVariable" (TyCon "Int"))
(DFunDef false "kindVariable" () (ELit (LInt 6)))
(DTypeSig false "kindType" (TyCon "Int"))
(DFunDef false "kindType" () (ELit (LInt 7)))
(DTypeSig false "kindInterface" (TyCon "Int"))
(DFunDef false "kindInterface" () (ELit (LInt 8)))
(DTypeSig false "kindLabel" (TyCon "Int"))
(DFunDef false "kindLabel" () (ELit (LInt 23)))
(DTypeSig false "filterCompletions" (TyFun (TyCon "TypeScope") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Json"))))))
(DFunDef false "filterCompletions" ((PVar "scope") (PVar "prefix")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PCon "Offer" (PVar "n") (PVar "kind") (PVar "scheme")) (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")))) (EBinOp "::" (EApp (EApp (EApp (EVar "jCompletionItem") (EVar "n")) (EVar "kind")) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "ppPubScheme") (EApp (EVar "pubSchemeIn") (EVar "scope")))) (EVar "scheme"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "omEmpty"))))
(DTypeSig false "jCompletionItem" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "jCompletionItem" ((PVar "label") (PVar "kind") (PVar "detail")) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JInt") (EVar "kind")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "d")) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "d")))))) (EVar "detail")))))
(DTypeSig false "offersAt" (TyFun (TyCon "NamePlace") (TyFun (TyCon "ScopeNames") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyCon "Offer"))))))
(DFunDef false "offersAt" ((PVar "place") (PVar "names") (PVar "values")) (ELetGroup ((lgb "valueOffers" (clause () (EApp (EApp (EVar "schemeOffers") (EVar "kindFunction")) (EVar "values"))))) (EMatch (EVar "place") (arm (PCon "PlaceValue") () (EBinOp "++" (EVar "valueOffers") (EApp (EApp (EVar "schemeOffers") (EVar "kindConstructor")) (EFieldAccess (EVar "names") "snCtors")))) (arm (PCon "PlaceType") () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "plainOffers") (EVar "kindType")) (EFieldAccess (EVar "names") "snTypes")) (EApp (EApp (EVar "plainOffers") (EVar "kindInterface")) (EFieldAccess (EVar "names") "snIfaces"))) (EApp (EApp (EVar "plainOffers") (EVar "kindLabel")) (EFieldAccess (EVar "names") "snLabels")))) (arm (POr (PCon "PlaceTypeHead") (PCon "PlaceConstructor") (PCon "PlaceField") (PCon "PlaceImport")) () (EListLit)))))
(DTypeSig false "schemeOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "schemeOffers" ((PVar "kind")) (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "scheme"))) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EApp (EVar "Some") (EVar "scheme"))))))
(DTypeSig false "plainOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "plainOffers" ((PVar "kind")) (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "None")))))
(DTypeSig false "completionFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Json"))))))))
(DFunDef false "completionFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "lspPositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params"))) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "offset")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "isTyped") (ELit (LString "."))) (EVar "params")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EVar "offset") (ELit (LInt 2))))) (EVar "offset")) (EVar "src")) (ELit (LString "..")))))) (EApp (EVar "jArray") (EListLit))) (arm (PCon "Some" (PVar "offset")) () (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "completionSiteAt") (EVar "src")) (EVar "offset"))) (DoLet false false (PTuple (PVar "scope") (PVar "offers")) (EApp (EApp (EApp (EApp (EApp (EVar "offersFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "site")) (EVar "docs"))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "filterCompletions") (EVar "scope")) (EFieldAccess (EVar "site") "stPrefix")) (EVar "offers"))))))))
(DTypeSig false "isTyped" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "isTyped" ((PVar "char") (PVar "params")) (EBinOp "==" (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "context"))) (EVar "params"))) (EApp (EVar "fieldStr") (ELit (LString "triggerCharacter")))) (EApp (EVar "Some") (EVar "char"))))
(DTypeSig false "offersFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CompletionSite") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "TypeScope") (TyApp (TyCon "List") (TyCon "Offer"))))))))))
(DFunDef false "offersFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "site") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "document") PWild) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (DoLet false false (PVar "session") (EFieldAccess (EVar "docs") "dcSymbols")) (DoLet false true (PVar "checked") (ELam ((PVar "text")) (EApp (EApp (EVar "signaturesBut") (EApp (EVar "fst") (EFieldAccess (EVar "site") "stAt"))) (EApp (EVar "repairedSource") (EVar "text"))))) (DoLet false false (PVar "whole") (EIf (EApp (EApp (EApp (EVar "isChecked") (EVar "uri")) (EVar "src")) (EVar "docs")) (EVar "src") (EApp (EVar "checked") (EFieldAccess (EVar "site") "stText")))) (DoLet false true (PVar "envOf") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "whole")) (EVar "docs")) (ELam ((PVar "text") (PVar "held")) (EApp (EApp (EApp (EApp (EVar "completionEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "text")) (EVar "held")))))) (DoLet false true (PVar "fieldsOf") (ELam ((PVar "record")) (EApp (EApp (EVar "plainOffers") (EVar "kindField")) (EApp (EApp (EApp (EVar "recordFields") (EVar "session")) (EVar "document")) (EVar "record"))))) (DoExpr (EMatch (EFieldAccess (EVar "site") "stWanted") (arm (PCon "Unknown") () (ETuple (EVar "anyScope") (EListLit))) (arm (PCon "MemberOf" (PVar "spelling")) () (EBlock (DoLet false true (PVar "offer") (ELam ((PTuple (PVar "name") (PVar "kind"))) (EApp (EApp (EApp (EVar "Offer") (EVar "name")) (EApp (EVar "memberKind") (EVar "kind"))) (EVar "None")))) (DoLet false false (PTuple (PVar "asked") PWild) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")) (EFieldAccess (EVar "site") "stText")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EFieldAccess (EVar "site") "stText")) (EVar "docs")))) (DoExpr (ETuple (EVar "anyScope") (EApp (EApp (EVar "map") (EVar "offer")) (EApp (EApp (EApp (EVar "moduleMembers") (EVar "session")) (EVar "asked")) (EVar "spelling"))))))) (arm (PCon "LabelOf" (PVar "constructor")) () (ETuple (EVar "anyScope") (EApp (EVar "fieldsOf") (EApp (EVar "Written") (EVar "constructor"))))) (arm (PCon "FieldOf" (PVar "receiver")) () (EBlock (DoLet false false (PVar "record") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "receiverText") (EVar "site")) (EVar "receiver"))) (ELam ((PVar "text")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EVar "boundRecords") (EVar "prelude")) (EVar "uri")) (EVar "docs")) (EApp (EVar "checked") (EVar "text"))) (EListLit (EApp (EVar "receivedValue") (ELit (LInt 0))))) (EVar "head")) (EApp (EApp (EVar "option") (EVar "None")) (EVar "snd")))))) (DoExpr (ETuple (EVar "anyScope") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "fieldsOf")) (EVar "record")))))) (arm (PCon "NameIn" (PVar "place") (PVar "qualifier")) () (EMatch (EApp (EVar "envOf") (ELit LUnit)) (arm (PCon "None") () (ETuple (EVar "anyScope") (EListLit))) (arm (PCon "Some" (PTuple (PVar "env") (PVar "values"))) () (EBlock (DoLet false false (PVar "locals") (EIf (EBinOp "&&" (EBinOp "==" (EVar "place") (EVar "PlaceValue")) (EApp (EVar "isNone") (EVar "qualifier"))) (EApp (EApp (EVar "localOffers") (EVar "env")) (EApp (EVar "localsInScope") (EVar "site"))) (EListLit))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "offersAt") (EVar "place")) (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit))) (EVar "values"))) (DoLet false false (PVar "offered") (EBinOp "++" (EBinOp "++" (EVar "locals") (EApp (EVar "qualifiersOf") (EVar "known"))) (EVar "known"))) (DoExpr (ETuple (EFieldAccess (EVar "env") "heTypeScope") (EApp (EApp (EApp (EVar "option") (EVar "offered")) (ELam ((PVar "q")) (EApp (EApp (EVar "qualifiedOffers") (EVar "q")) (EVar "offered")))) (EVar "qualifier"))))))))))))
(DTypeSig false "qualifiersOf" (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Offer"))))
(DFunDef false "qualifiersOf" ((PVar "offers")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "offers") (EApp (EVar "filterMap") (ELam ((PCon "Offer" (PVar "name") PWild PWild)) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "name")))))) (EVar "unique")) (EApp (EVar "plainOffers") (EVar "kindModule"))))
(DTypeSig false "localOffers" (TyFun (TyCon "HoverEnv") (TyFun (TyApp (TyCon "List") (TyCon "Binder")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "localOffers" ((PVar "env")) (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "Offer") (EFieldAccess (EVar "b") "binderName")) (EVar "kindVariable")) (EApp (EApp (EVar "binderScheme") (EVar "b")) (EFieldAccess (EVar "env") "heLocals"))))))
(DTypeSig false "memberKind" (TyFun (TyCon "SymbolKind") (TyCon "Int")))
(DFunDef false "memberKind" ((PCon "KindType")) (EVar "kindType"))
(DFunDef false "memberKind" ((PCon "KindInterface")) (EVar "kindInterface"))
(DFunDef false "memberKind" ((PCon "KindEffect")) (EVar "kindLabel"))
(DFunDef false "memberKind" (PWild) (EVar "kindFunction"))
(DTypeSig false "qualifiedOffers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "qualifiedOffers" ((PVar "q")) (EApp (EVar "filterMap") (ELam ((PCon "Offer" (PVar "name") (PVar "kind") (PVar "scheme"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "scheme")))) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ".")))) (EVar "name"))))))
(DTypeSig true "handleCompletion" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleCompletion" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "completionFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "get" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "SymbolKind" true))))
(DUse false (UseGroup ("tools" "completion_site") ((mem "CompletionSite" false) (mem "Wanted" true) (mem "completionSiteAt" false) (mem "localsInScope" false) (mem "receiverText" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" false))))
(DUse false (UseGroup ("tools" "lsp_asked") ((mem "boundRecords" false) (mem "projectDocument" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "isChecked" false) (mem "completionEnvFor" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsPut" false) (mem "docsGet" false) (mem "readAs" false) (mem "repairedSource" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "HoverEnv" false) (mem "binderScheme" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false) (mem "fieldOr" false) (mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "RecordType" true) (mem "moduleMembers" false) (mem "recordFields" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "placementOf" false) (mem "selectProfileOf" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true))))
(DUse false (UseGroup ("tools" "receivers") ((mem "receivedValue" false))))
(DUse false (UseGroup ("tools" "source_repair") ((mem "signaturesBut" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "ScopeNames" false) (mem "ppPubScheme" false) (mem "pubSchemeIn" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false) (mem "anyScope" false))))
(DData Private "Offer" () ((variant "Offer" (ConPos (TyCon "String") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "PubScheme"))))) ())
(DTypeSig false "kindFunction" (TyCon "Int"))
(DFunDef false "kindFunction" () (ELit (LInt 3)))
(DTypeSig false "kindConstructor" (TyCon "Int"))
(DFunDef false "kindConstructor" () (ELit (LInt 4)))
(DTypeSig false "kindModule" (TyCon "Int"))
(DFunDef false "kindModule" () (ELit (LInt 9)))
(DTypeSig false "kindField" (TyCon "Int"))
(DFunDef false "kindField" () (ELit (LInt 5)))
(DTypeSig false "kindVariable" (TyCon "Int"))
(DFunDef false "kindVariable" () (ELit (LInt 6)))
(DTypeSig false "kindType" (TyCon "Int"))
(DFunDef false "kindType" () (ELit (LInt 7)))
(DTypeSig false "kindInterface" (TyCon "Int"))
(DFunDef false "kindInterface" () (ELit (LInt 8)))
(DTypeSig false "kindLabel" (TyCon "Int"))
(DFunDef false "kindLabel" () (ELit (LInt 23)))
(DTypeSig false "filterCompletions" (TyFun (TyCon "TypeScope") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Json"))))))
(DFunDef false "filterCompletions" ((PVar "scope") (PVar "prefix")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PCon "Offer" (PVar "n") (PVar "kind") (PVar "scheme")) (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")))) (EBinOp "::" (EApp (EApp (EApp (EVar "jCompletionItem") (EVar "n")) (EVar "kind")) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "ppPubScheme") (EApp (EVar "pubSchemeIn") (EVar "scope")))) (EVar "scheme"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "omEmpty"))))
(DTypeSig false "jCompletionItem" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "jCompletionItem" ((PVar "label") (PVar "kind") (PVar "detail")) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JInt") (EVar "kind")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "d")) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "d")))))) (EVar "detail")))))
(DTypeSig false "offersAt" (TyFun (TyCon "NamePlace") (TyFun (TyCon "ScopeNames") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyCon "Offer"))))))
(DFunDef false "offersAt" ((PVar "place") (PVar "names") (PVar "values")) (ELetGroup ((lgb "valueOffers" (clause () (EApp (EApp (EVar "schemeOffers") (EVar "kindFunction")) (EVar "values"))))) (EMatch (EVar "place") (arm (PCon "PlaceValue") () (EBinOp "++" (EVar "valueOffers") (EApp (EApp (EVar "schemeOffers") (EVar "kindConstructor")) (EFieldAccess (EVar "names") "snCtors")))) (arm (PCon "PlaceType") () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "plainOffers") (EVar "kindType")) (EFieldAccess (EVar "names") "snTypes")) (EApp (EApp (EVar "plainOffers") (EVar "kindInterface")) (EFieldAccess (EVar "names") "snIfaces"))) (EApp (EApp (EVar "plainOffers") (EVar "kindLabel")) (EFieldAccess (EVar "names") "snLabels")))) (arm (POr (PCon "PlaceTypeHead") (PCon "PlaceConstructor") (PCon "PlaceField") (PCon "PlaceImport")) () (EListLit)))))
(DTypeSig false "schemeOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "schemeOffers" ((PVar "kind")) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "scheme"))) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EApp (EVar "Some") (EVar "scheme"))))))
(DTypeSig false "plainOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "plainOffers" ((PVar "kind")) (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "None")))))
(DTypeSig false "completionFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Json"))))))))
(DFunDef false "completionFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "lspPositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params"))) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "offset")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "isTyped") (ELit (LString "."))) (EVar "params")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EVar "offset") (ELit (LInt 2))))) (EVar "offset")) (EVar "src")) (ELit (LString "..")))))) (EApp (EVar "jArray") (EListLit))) (arm (PCon "Some" (PVar "offset")) () (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "completionSiteAt") (EVar "src")) (EVar "offset"))) (DoLet false false (PTuple (PVar "scope") (PVar "offers")) (EApp (EApp (EApp (EApp (EApp (EVar "offersFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "site")) (EVar "docs"))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "filterCompletions") (EVar "scope")) (EFieldAccess (EVar "site") "stPrefix")) (EVar "offers"))))))))
(DTypeSig false "isTyped" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "isTyped" ((PVar "char") (PVar "params")) (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "context"))) (EVar "params"))) (EApp (EVar "fieldStr") (ELit (LString "triggerCharacter")))) (EApp (EVar "Some") (EVar "char"))))
(DTypeSig false "offersFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CompletionSite") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "TypeScope") (TyApp (TyCon "List") (TyCon "Offer"))))))))))
(DFunDef false "offersFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "site") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "document") PWild) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (DoLet false false (PVar "session") (EFieldAccess (EVar "docs") "dcSymbols")) (DoLet false true (PVar "checked") (ELam ((PVar "text")) (EApp (EApp (EVar "signaturesBut") (EApp (EVar "fst") (EFieldAccess (EVar "site") "stAt"))) (EApp (EVar "repairedSource") (EVar "text"))))) (DoLet false false (PVar "whole") (EIf (EApp (EApp (EApp (EVar "isChecked") (EVar "uri")) (EVar "src")) (EVar "docs")) (EVar "src") (EApp (EVar "checked") (EFieldAccess (EVar "site") "stText")))) (DoLet false true (PVar "envOf") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "whole")) (EVar "docs")) (ELam ((PVar "text") (PVar "held")) (EApp (EApp (EApp (EApp (EVar "completionEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "text")) (EVar "held")))))) (DoLet false true (PVar "fieldsOf") (ELam ((PVar "record")) (EApp (EApp (EVar "plainOffers") (EVar "kindField")) (EApp (EApp (EApp (EVar "recordFields") (EVar "session")) (EVar "document")) (EVar "record"))))) (DoExpr (EMatch (EFieldAccess (EVar "site") "stWanted") (arm (PCon "Unknown") () (ETuple (EVar "anyScope") (EListLit))) (arm (PCon "MemberOf" (PVar "spelling")) () (EBlock (DoLet false true (PVar "offer") (ELam ((PTuple (PVar "name") (PVar "kind"))) (EApp (EApp (EApp (EVar "Offer") (EVar "name")) (EApp (EVar "memberKind") (EVar "kind"))) (EVar "None")))) (DoLet false false (PTuple (PVar "asked") PWild) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")) (EFieldAccess (EVar "site") "stText")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EFieldAccess (EVar "site") "stText")) (EVar "docs")))) (DoExpr (ETuple (EVar "anyScope") (EApp (EApp (EMethodRef "map") (EVar "offer")) (EApp (EApp (EApp (EVar "moduleMembers") (EVar "session")) (EVar "asked")) (EVar "spelling"))))))) (arm (PCon "LabelOf" (PVar "constructor")) () (ETuple (EVar "anyScope") (EApp (EVar "fieldsOf") (EApp (EVar "Written") (EVar "constructor"))))) (arm (PCon "FieldOf" (PVar "receiver")) () (EBlock (DoLet false false (PVar "record") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "receiverText") (EVar "site")) (EVar "receiver"))) (ELam ((PVar "text")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EVar "boundRecords") (EVar "prelude")) (EVar "uri")) (EVar "docs")) (EApp (EVar "checked") (EVar "text"))) (EListLit (EApp (EVar "receivedValue") (ELit (LInt 0))))) (EVar "head")) (EApp (EApp (EVar "option") (EVar "None")) (EVar "snd")))))) (DoExpr (ETuple (EVar "anyScope") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "fieldsOf")) (EVar "record")))))) (arm (PCon "NameIn" (PVar "place") (PVar "qualifier")) () (EMatch (EApp (EVar "envOf") (ELit LUnit)) (arm (PCon "None") () (ETuple (EVar "anyScope") (EListLit))) (arm (PCon "Some" (PTuple (PVar "env") (PVar "values"))) () (EBlock (DoLet false false (PVar "locals") (EIf (EBinOp "&&" (EBinOp "==" (EVar "place") (EVar "PlaceValue")) (EApp (EVar "isNone") (EVar "qualifier"))) (EApp (EApp (EVar "localOffers") (EVar "env")) (EApp (EVar "localsInScope") (EVar "site"))) (EListLit))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "offersAt") (EVar "place")) (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit))) (EVar "values"))) (DoLet false false (PVar "offered") (EBinOp "++" (EBinOp "++" (EVar "locals") (EApp (EVar "qualifiersOf") (EVar "known"))) (EVar "known"))) (DoExpr (ETuple (EFieldAccess (EVar "env") "heTypeScope") (EApp (EApp (EApp (EVar "option") (EVar "offered")) (ELam ((PVar "q")) (EApp (EApp (EVar "qualifiedOffers") (EVar "q")) (EVar "offered")))) (EVar "qualifier"))))))))))))
(DTypeSig false "qualifiersOf" (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Offer"))))
(DFunDef false "qualifiersOf" ((PVar "offers")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "offers") (EApp (EMethodRef "filterMap") (ELam ((PCon "Offer" (PVar "name") PWild PWild)) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "name")))))) (EVar "unique")) (EApp (EVar "plainOffers") (EVar "kindModule"))))
(DTypeSig false "localOffers" (TyFun (TyCon "HoverEnv") (TyFun (TyApp (TyCon "List") (TyCon "Binder")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "localOffers" ((PVar "env")) (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "Offer") (EFieldAccess (EVar "b") "binderName")) (EVar "kindVariable")) (EApp (EApp (EVar "binderScheme") (EVar "b")) (EFieldAccess (EVar "env") "heLocals"))))))
(DTypeSig false "memberKind" (TyFun (TyCon "SymbolKind") (TyCon "Int")))
(DFunDef false "memberKind" ((PCon "KindType")) (EVar "kindType"))
(DFunDef false "memberKind" ((PCon "KindInterface")) (EVar "kindInterface"))
(DFunDef false "memberKind" ((PCon "KindEffect")) (EVar "kindLabel"))
(DFunDef false "memberKind" (PWild) (EVar "kindFunction"))
(DTypeSig false "qualifiedOffers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "qualifiedOffers" ((PVar "q")) (EApp (EMethodRef "filterMap") (ELam ((PCon "Offer" (PVar "name") (PVar "kind") (PVar "scheme"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "scheme")))) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ".")))) (EVar "name"))))))
(DTypeSig true "handleCompletion" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleCompletion" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "completionFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
