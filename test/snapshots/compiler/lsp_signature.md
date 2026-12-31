# META
source_lines=180
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_signature.mdk — the `SignatureHelp` an editor shows inside an
-- application: what is applied with its type, and the parameter the cursor is at.

import array.{get as arrayAt}
import json.{Json(..), jArray, jObject}
import list.{reverse, head}
import driver.interface_files.{PreludeInputs}
import string.{split}
import support.char.{isIdentChar}
import support.display_text.{displayText}
import support.source_index.{indexSource, offsetToSourcePosition}
import tools.completion_site.{completionSiteAt, receiverText}
import tools.doctest_code.{placedCode}
import tools.lint_scope.{bindersNamed}
import tools.lsp_document_env.{hoverEnvFor, isChecked}
import tools.lsp_documents.{Docs, docsGet, readAs, repairedSource}
import tools.lsp_env.{
  HoverHit(..), writtenNameAt, hoverSchemeAt, binderScheme, ppHoverScheme,
  scopesOfSource
}
import tools.lsp_message.{requestUri, writeMessage, responseMsg, fieldOr}
import tools.lsp_placement.{placementOf, selectProfileOf}
import tools.lsp_positions.{lspPositionToOffset}
import tools.name_places.{isUpperName}
import tools.receivers.{Receiver(..), boundReceiver, receivedValue}
import tools.signature_site.{CallSite, callSiteAt}
import tools.source_repair.{signaturesBut}

{- | The parameters a type as it is printed takes, each from one character up to another.
   A constraint before `=>` is none.

   > map ((a, b) => stringSlice a b "Eq a => a -> (b -> <IO> c) -> d") (parametersOf "Eq a => a -> (b -> <IO> c) -> d")
   ["a", "(b -> <IO> c)"]

   > parametersOf "List Int"
   [] -}
parametersOf : String -> List (Int, Int)
parametersOf type' =
  let chars = stringToChars type'
  let at i = optionOr ' ' (arrayAt i chars)
  -- [from] is where the part being read starts, and [depth] how many brackets hold it
  let go i from depth found =
    if i >= arrayLength chars then
      found
    else match (at i, at (i + 1))
      ('-', '>') =>
        if depth == 0 then
          go (i + 2) (i + 2) depth ((from, i) :: found)
        else
          go (i + 2) from depth found
      ('=', '>') => go (i + 2) (if depth == 0 then i + 2 else from) depth found
      ('(' | '[' | '{' | '<', _) => go (i + 1) from (depth + 1) found
      (')' | ']' | '}' | '>', _) => go (i + 1) from (depth - 1) found
      ('"', _) => go (stringEnd chars (i + 1)) from depth found
      _ => go (i + 1) from depth found
  map (trimmed at) (reverse (go 0 0 0 []))

-- Where the string that is open at [i] ends.
stringEnd : Array Char -> Int -> Int
stringEnd chars start = go start
  where
    go i = match arrayAt i chars
      None | Some '"' => i + 1
      Some '\\' => go (i + 2)
      Some _ => go (i + 1)

-- A part without the spaces around it.
trimmed : (Int -> Char) -> (Int, Int) -> (Int, Int)
trimmed at (from, to)
  | from < to && at from == ' ' = trimmed at (from + 1, to)
  | from < to && at (to - 1) == ' ' = trimmed at (from, to - 1)
  | otherwise = (from, to)

{- | The help for the argument numbered [argument] of [name], whose type prints as
   [type'], or `None` when the type takes no such argument.  With [offsets] a parameter is
   given by its place in the label, else by its text. -}
export
signatureHelp : Bool -> String -> String -> Int -> Option Json
signatureHelp offsets name type' argument =
  let label = "\{name} : \{type'}"
  let before = stringLength label - stringLength type'
  let parameters = map ((a, b) => (before + a, before + b)) (parametersOf type')
  let parameter (from, to) =
    if offsets then
      jArray [JInt (units label from), JInt (units label to)]
    else
      JString (stringSlice from to label)
  if argument >= length parameters then
    None
  else
    Some
      (jObject [
        (
          "signatures",
          jArray [
            jObject [
              ("label", JString label),
              (
                "parameters",
                jArray (map (p => jObject [("label", parameter p)]) parameters),
              ),
            ],
          ],
        ),
        ("activeSignature", JInt 0),
        ("activeParameter", JInt argument),
      ])

-- The place [at] of [text] as an editor counts it, in UTF-16 code units.
units : String -> Int -> Int
units text at =
  fold
    (n c => n + (if charCode c > 0xFFFF then 2 else 1))
    0
    (stringToChars (stringSlice 0 at text))

-- What the application around the cursor is of, with its type and the parameter the
-- cursor is at; null where there is none, or its type is not known.
export
handleSignatureHelp : PreludeInputs -> Json -> Json -> Docs -> <IO> Unit
handleSignatureHelp prelude idJson params docs =
  let result = do
    uri <- requestUri params
    src <- docsGet uri docs
    offset <- lspPositionToOffset (indexSource src) (fieldOr "position" params)
    call <- callSiteAt src offset
    let _ = selectProfileOf (placementOf prelude.pnStdlibDir uri)
    type' <- calledType prelude uri src offset call docs
    signatureHelp
      docs.dcClient.clOffsets
      (stringSlice call.caFrom call.caTo src)
      type'
      call.caArgument
  writeMessage (responseMsg idJson (optionOr JNull result))

-- The type of what [call] applies, as hover shows it.  The text the last check read
-- answers for a name; else the application is replaced by what it applies, bound to a
-- name, which parses whatever is missing after it.
calledType : PreludeInputs ->
  String ->
  String ->
  Int ->
  CallSite ->
  Docs ->
  <IO> Option String
calledType prelude uri src offset call docs = do
  (line, col) <- offsetToSourcePosition (indexSource src) call.caTo
  let isName = isWrittenName (stringSlice call.caFrom call.caTo src)
  (text, moved) <- if isName && isChecked uri src docs then
    Some (src, 0)
  else
    let applied = Receiver {
      reWhole = call.caFrom,
      reFrom = call.caFrom,
      reTo = call.caTo,
    }
    map
      (bound => (
        signaturesBut line (repairedSource bound),
        stringLength (boundReceiver 0 "") - 2,
      ))
      (receiverText (completionSiteAt src offset) applied)
  env <- readAs uri text docs (held docs2 => hoverEnvFor prelude uri held docs2)
  let scopes = scopesOfSource text
  hit <- if isName then
    andThen
      (writtenNameAt (placedCode text) (line - 1, col + moved))
      (hoverSchemeAt scopes env)
  else do
    seen <- scopes
    binder <- head (bindersNamed seen (receivedValue 0))
    map LocalHit (binderScheme binder env.heLocals)
  Some (displayText (ppHoverScheme env.heTypeScope hit))

-- Whether [text] is a name, bare or under a qualifier.
isWrittenName : String -> Bool
isWrittenName text = match reverse (split "." text)
  name :: qualifiers =>
    all isIdentChar (toList (stringToChars name)) && all isUpperName qualifiers
  [] => False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "head" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToSourcePosition" false))))
(DUse false (UseGroup ("tools" "completion_site") ((mem "completionSiteAt" false) (mem "receiverText" false))))
(DUse false (UseGroup ("tools" "doctest_code") ((mem "placedCode" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "bindersNamed" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "hoverEnvFor" false) (mem "isChecked" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsGet" false) (mem "readAs" false) (mem "repairedSource" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "HoverHit" true) (mem "writtenNameAt" false) (mem "hoverSchemeAt" false) (mem "binderScheme" false) (mem "ppHoverScheme" false) (mem "scopesOfSource" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false) (mem "fieldOr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "placementOf" false) (mem "selectProfileOf" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "isUpperName" false))))
(DUse false (UseGroup ("tools" "receivers") ((mem "Receiver" true) (mem "boundReceiver" false) (mem "receivedValue" false))))
(DUse false (UseGroup ("tools" "signature_site") ((mem "CallSite" false) (mem "callSiteAt" false))))
(DUse false (UseGroup ("tools" "source_repair") ((mem "signaturesBut" false))))
(DTypeSig false "parametersOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "parametersOf" ((PVar "type'")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "type'"))) (DoLet false true (PVar "at") (ELam ((PVar "i")) (EApp (EApp (EVar "optionOr") (ELit (LChar " "))) (EApp (EApp (EVar "arrayAt") (EVar "i")) (EVar "chars"))))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (ELam ((PVar "from")) (ELam ((PVar "depth")) (ELam ((PVar "found")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "found") (EMatch (ETuple (EApp (EVar "at") (EVar "i")) (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PTuple (PLit (LChar "-")) (PLit (LChar ">"))) () (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "depth")) (EBinOp "::" (ETuple (EVar "from") (EVar "i")) (EVar "found"))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EVar "depth")) (EVar "found")))) (arm (PTuple (PLit (LChar "=")) (PLit (LChar ">"))) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "from"))) (EVar "depth")) (EVar "found"))) (arm (PTuple (POr (PLit (LChar "(")) (PLit (LChar "[")) (PLit (LChar "{")) (PLit (LChar "<"))) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "found"))) (arm (PTuple (POr (PLit (LChar ")")) (PLit (LChar "]")) (PLit (LChar "}")) (PLit (LChar ">"))) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "found"))) (arm (PTuple (PLit (LChar "\"")) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "from")) (EVar "depth")) (EVar "found"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "depth")) (EVar "found")))))))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "trimmed") (EVar "at"))) (EApp (EVar "reverse") (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))))))
(DTypeSig false "stringEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "stringEnd" ((PVar "chars") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EMatch (EApp (EApp (EVar "arrayAt") (EVar "i")) (EVar "chars")) (arm (POr (PCon "None") (PCon "Some" (PLit (LChar "\"")))) () (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Some" (PLit (LChar "\\"))) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (arm (PCon "Some" PWild) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "trimmed" (TyFun (TyFun (TyCon "Int") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trimmed" ((PVar "at") (PTuple (PVar "from") (PVar "to"))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "from") (EVar "to")) (EBinOp "==" (EApp (EVar "at") (EVar "from")) (ELit (LChar " ")))) (EApp (EApp (EVar "trimmed") (EVar "at")) (ETuple (EBinOp "+" (EVar "from") (ELit (LInt 1))) (EVar "to"))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "from") (EVar "to")) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "to") (ELit (LInt 1)))) (ELit (LChar " ")))) (EApp (EApp (EVar "trimmed") (EVar "at")) (ETuple (EVar "from") (EBinOp "-" (EVar "to") (ELit (LInt 1))))) (EIf (EVar "otherwise") (ETuple (EVar "from") (EVar "to")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "signatureHelp" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Json")))))))
(DFunDef false "signatureHelp" ((PVar "offsets") (PVar "name") (PVar "type'") (PVar "argument")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "type'"))) (ELit (LString "")))) (DoLet false false (PVar "before") (EBinOp "-" (EApp (EVar "stringLength") (EVar "label")) (EApp (EVar "stringLength") (EVar "type'")))) (DoLet false false (PVar "parameters") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "a") (PVar "b"))) (ETuple (EBinOp "+" (EVar "before") (EVar "a")) (EBinOp "+" (EVar "before") (EVar "b"))))) (EApp (EVar "parametersOf") (EVar "type'")))) (DoLet false true (PVar "parameter") (ELam ((PTuple (PVar "from") (PVar "to"))) (EIf (EVar "offsets") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (EApp (EApp (EVar "units") (EVar "label")) (EVar "from"))) (EApp (EVar "JInt") (EApp (EApp (EVar "units") (EVar "label")) (EVar "to"))))) (EApp (EVar "JString") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "label")))))) (DoExpr (EIf (EBinOp ">=" (EVar "argument") (EApp (EVar "length") (EVar "parameters"))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "signatures")) (EApp (EVar "jArray") (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "parameters")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "parameter") (EVar "p"))))))) (EVar "parameters"))))))))) (ETuple (ELit (LString "activeSignature")) (EApp (EVar "JInt") (ELit (LInt 0)))) (ETuple (ELit (LString "activeParameter")) (EApp (EVar "JInt") (EVar "argument"))))))))))
(DTypeSig false "units" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "units" ((PVar "text") (PVar "at")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "c")) (EBinOp "+" (EVar "n") (EIf (EBinOp ">" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 65535))) (ELit (LInt 2)) (ELit (LInt 1)))))) (ELit (LInt 0))) (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "text")))))
(DTypeSig true "handleSignatureHelp" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleSignatureHelp" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lspPositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params")))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "callSiteAt") (EVar "src")) (EVar "offset"))) (ELam ((PVar "call")) (ELet false PWild (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "calledType") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "offset")) (EVar "call")) (EVar "docs"))) (ELam ((PVar "type'")) (EApp (EApp (EApp (EApp (EVar "signatureHelp") (EFieldAccess (EFieldAccess (EVar "docs") "dcClient") "clOffsets")) (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "call") "caFrom")) (EFieldAccess (EVar "call") "caTo")) (EVar "src"))) (EVar "type'")) (EFieldAccess (EVar "call") "caArgument")))))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EVar "result")))))))
(DTypeSig false "calledType" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "CallSite") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "calledType" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "offset") (PVar "call") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "src"))) (EFieldAccess (EVar "call") "caTo"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (ELet false (PVar "isName") (EApp (EVar "isWrittenName") (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "call") "caFrom")) (EFieldAccess (EVar "call") "caTo")) (EVar "src"))) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "&&" (EVar "isName") (EApp (EApp (EApp (EVar "isChecked") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EApp (EVar "Some") (ETuple (EVar "src") (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "applied") (ERecordCreate "Receiver" ((fa "reWhole" (EFieldAccess (EVar "call") "caFrom")) (fa "reFrom" (EFieldAccess (EVar "call") "caFrom")) (fa "reTo" (EFieldAccess (EVar "call") "caTo"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "bound")) (ETuple (EApp (EApp (EVar "signaturesBut") (EVar "line")) (EApp (EVar "repairedSource") (EVar "bound"))) (EBinOp "-" (EApp (EVar "stringLength") (EApp (EApp (EVar "boundReceiver") (ELit (LInt 0))) (ELit (LString "")))) (ELit (LInt 2)))))) (EApp (EApp (EVar "receiverText") (EApp (EApp (EVar "completionSiteAt") (EVar "src")) (EVar "offset"))) (EVar "applied"))))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "text") (PVar "moved")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "held")) (EVar "docs2"))))) (ELam ((PVar "env")) (ELet false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text")) (EApp (EApp (EVar "$core.andThen") (EIf (EVar "isName") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedCode") (EVar "text"))) (ETuple (EBinOp "-" (EVar "line") (ELit (LInt 1))) (EBinOp "+" (EVar "col") (EVar "moved"))))) (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env"))) (EApp (EApp (EVar "$core.andThen") (EVar "scopes")) (ELam ((PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EApp (EVar "bindersNamed") (EVar "seen")) (EApp (EVar "receivedValue") (ELit (LInt 0)))))) (ELam ((PVar "binder")) (EApp (EApp (EVar "map") (EVar "LocalHit")) (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "env") "heLocals"))))))))) (ELam ((PVar "hit")) (EApp (EVar "Some") (EApp (EVar "displayText") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit")))))))))))))))))))
(DTypeSig false "isWrittenName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWrittenName" ((PVar "text")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "text"))) (arm (PCons (PVar "name") (PVar "qualifiers")) () (EBinOp "&&" (EApp (EApp (EVar "all") (EVar "isIdentChar")) (EApp (EVar "toList") (EApp (EVar "stringToChars") (EVar "name")))) (EApp (EApp (EVar "all") (EVar "isUpperName")) (EVar "qualifiers")))) (arm (PList) () (EVar "False"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "head" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToSourcePosition" false))))
(DUse false (UseGroup ("tools" "completion_site") ((mem "completionSiteAt" false) (mem "receiverText" false))))
(DUse false (UseGroup ("tools" "doctest_code") ((mem "placedCode" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "bindersNamed" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "hoverEnvFor" false) (mem "isChecked" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsGet" false) (mem "readAs" false) (mem "repairedSource" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "HoverHit" true) (mem "writtenNameAt" false) (mem "hoverSchemeAt" false) (mem "binderScheme" false) (mem "ppHoverScheme" false) (mem "scopesOfSource" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false) (mem "fieldOr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "placementOf" false) (mem "selectProfileOf" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "isUpperName" false))))
(DUse false (UseGroup ("tools" "receivers") ((mem "Receiver" true) (mem "boundReceiver" false) (mem "receivedValue" false))))
(DUse false (UseGroup ("tools" "signature_site") ((mem "CallSite" false) (mem "callSiteAt" false))))
(DUse false (UseGroup ("tools" "source_repair") ((mem "signaturesBut" false))))
(DTypeSig false "parametersOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "parametersOf" ((PVar "type'")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "type'"))) (DoLet false true (PVar "at") (ELam ((PVar "i")) (EApp (EApp (EVar "optionOr") (ELit (LChar " "))) (EApp (EApp (EVar "arrayAt") (EVar "i")) (EVar "chars"))))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (ELam ((PVar "from")) (ELam ((PVar "depth")) (ELam ((PVar "found")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "found") (EMatch (ETuple (EApp (EVar "at") (EVar "i")) (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PTuple (PLit (LChar "-")) (PLit (LChar ">"))) () (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "depth")) (EBinOp "::" (ETuple (EVar "from") (EVar "i")) (EVar "found"))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EVar "depth")) (EVar "found")))) (arm (PTuple (PLit (LChar "=")) (PLit (LChar ">"))) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "from"))) (EVar "depth")) (EVar "found"))) (arm (PTuple (POr (PLit (LChar "(")) (PLit (LChar "[")) (PLit (LChar "{")) (PLit (LChar "<"))) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "found"))) (arm (PTuple (POr (PLit (LChar ")")) (PLit (LChar "]")) (PLit (LChar "}")) (PLit (LChar ">"))) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "found"))) (arm (PTuple (PLit (LChar "\"")) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "from")) (EVar "depth")) (EVar "found"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "depth")) (EVar "found")))))))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "trimmed") (EVar "at"))) (EApp (EVar "reverse") (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))))))
(DTypeSig false "stringEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "stringEnd" ((PVar "chars") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EMatch (EApp (EApp (EVar "arrayAt") (EVar "i")) (EVar "chars")) (arm (POr (PCon "None") (PCon "Some" (PLit (LChar "\"")))) () (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Some" (PLit (LChar "\\"))) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (arm (PCon "Some" PWild) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "trimmed" (TyFun (TyFun (TyCon "Int") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trimmed" ((PVar "at") (PTuple (PVar "from") (PVar "to"))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "from") (EVar "to")) (EBinOp "==" (EApp (EVar "at") (EVar "from")) (ELit (LChar " ")))) (EApp (EApp (EVar "trimmed") (EVar "at")) (ETuple (EBinOp "+" (EVar "from") (ELit (LInt 1))) (EVar "to"))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "from") (EVar "to")) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "to") (ELit (LInt 1)))) (ELit (LChar " ")))) (EApp (EApp (EVar "trimmed") (EVar "at")) (ETuple (EVar "from") (EBinOp "-" (EVar "to") (ELit (LInt 1))))) (EIf (EVar "otherwise") (ETuple (EVar "from") (EVar "to")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "signatureHelp" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Json")))))))
(DFunDef false "signatureHelp" ((PVar "offsets") (PVar "name") (PVar "type'") (PVar "argument")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "type'"))) (ELit (LString "")))) (DoLet false false (PVar "before") (EBinOp "-" (EApp (EVar "stringLength") (EVar "label")) (EApp (EVar "stringLength") (EVar "type'")))) (DoLet false false (PVar "parameters") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "a") (PVar "b"))) (ETuple (EBinOp "+" (EVar "before") (EVar "a")) (EBinOp "+" (EVar "before") (EVar "b"))))) (EApp (EVar "parametersOf") (EVar "type'")))) (DoLet false true (PVar "parameter") (ELam ((PTuple (PVar "from") (PVar "to"))) (EIf (EVar "offsets") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (EApp (EApp (EVar "units") (EVar "label")) (EVar "from"))) (EApp (EVar "JInt") (EApp (EApp (EVar "units") (EVar "label")) (EVar "to"))))) (EApp (EVar "JString") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "label")))))) (DoExpr (EIf (EBinOp ">=" (EVar "argument") (EApp (EMethodRef "length") (EVar "parameters"))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "signatures")) (EApp (EVar "jArray") (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "parameters")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "parameter") (EVar "p"))))))) (EVar "parameters"))))))))) (ETuple (ELit (LString "activeSignature")) (EApp (EVar "JInt") (ELit (LInt 0)))) (ETuple (ELit (LString "activeParameter")) (EApp (EVar "JInt") (EVar "argument"))))))))))
(DTypeSig false "units" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "units" ((PVar "text") (PVar "at")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "c")) (EBinOp "+" (EVar "n") (EIf (EBinOp ">" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 65535))) (ELit (LInt 2)) (ELit (LInt 1)))))) (ELit (LInt 0))) (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "text")))))
(DTypeSig true "handleSignatureHelp" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleSignatureHelp" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lspPositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params")))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "callSiteAt") (EVar "src")) (EVar "offset"))) (ELam ((PVar "call")) (ELet false PWild (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "calledType") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "offset")) (EVar "call")) (EVar "docs"))) (ELam ((PVar "type'")) (EApp (EApp (EApp (EApp (EVar "signatureHelp") (EFieldAccess (EFieldAccess (EVar "docs") "dcClient") "clOffsets")) (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "call") "caFrom")) (EFieldAccess (EVar "call") "caTo")) (EVar "src"))) (EVar "type'")) (EFieldAccess (EVar "call") "caArgument")))))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EVar "result")))))))
(DTypeSig false "calledType" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "CallSite") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "calledType" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "offset") (PVar "call") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "src"))) (EFieldAccess (EVar "call") "caTo"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (ELet false (PVar "isName") (EApp (EVar "isWrittenName") (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "call") "caFrom")) (EFieldAccess (EVar "call") "caTo")) (EVar "src"))) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "&&" (EVar "isName") (EApp (EApp (EApp (EVar "isChecked") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EApp (EVar "Some") (ETuple (EVar "src") (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "applied") (ERecordCreate "Receiver" ((fa "reWhole" (EFieldAccess (EVar "call") "caFrom")) (fa "reFrom" (EFieldAccess (EVar "call") "caFrom")) (fa "reTo" (EFieldAccess (EVar "call") "caTo"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "bound")) (ETuple (EApp (EApp (EVar "signaturesBut") (EVar "line")) (EApp (EVar "repairedSource") (EVar "bound"))) (EBinOp "-" (EApp (EVar "stringLength") (EApp (EApp (EVar "boundReceiver") (ELit (LInt 0))) (ELit (LString "")))) (ELit (LInt 2)))))) (EApp (EApp (EVar "receiverText") (EApp (EApp (EVar "completionSiteAt") (EVar "src")) (EVar "offset"))) (EVar "applied"))))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "text") (PVar "moved")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "held")) (EVar "docs2"))))) (ELam ((PVar "env")) (ELet false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text")) (EApp (EApp (EVar "$core.andThen") (EIf (EVar "isName") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedCode") (EVar "text"))) (ETuple (EBinOp "-" (EVar "line") (ELit (LInt 1))) (EBinOp "+" (EVar "col") (EVar "moved"))))) (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env"))) (EApp (EApp (EVar "$core.andThen") (EVar "scopes")) (ELam ((PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EApp (EVar "bindersNamed") (EVar "seen")) (EApp (EVar "receivedValue") (ELit (LInt 0)))))) (ELam ((PVar "binder")) (EApp (EApp (EMethodRef "map") (EVar "LocalHit")) (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "env") "heLocals"))))))))) (ELam ((PVar "hit")) (EApp (EVar "Some") (EApp (EVar "displayText") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit")))))))))))))))))))
(DTypeSig false "isWrittenName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWrittenName" ((PVar "text")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "text"))) (arm (PCons (PVar "name") (PVar "qualifiers")) () (EBinOp "&&" (EApp (EApp (EDictApp "all") (EVar "isIdentChar")) (EApp (EMethodRef "toList") (EApp (EVar "stringToChars") (EVar "name")))) (EApp (EApp (EDictApp "all") (EVar "isUpperName")) (EVar "qualifiers")))) (arm (PList) () (EVar "False"))))
