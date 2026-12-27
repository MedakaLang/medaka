# META
source_lines=71
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_client.mdk — what a client says of itself in its first request, as
-- far as the server's answers depend on it.

import json.{Json(..), asArray, asString, get, jArray, jObject}

{- | [clOffsets] is whether a parameter of a signature may be given by its place in the
   label, [clWatches] whether the client reports changed files to a server that asks,
   and [clFolders] the URIs of the folders it has open. -}
public export data Client = Client {
  clOffsets : Bool,
  clWatches : Bool,
  clFolders : List String,
}

{- | A client that says nothing. -}
export
plainClient : Client
plainClient = Client { clOffsets = False, clWatches = False, clFolders = [] }

{- | The client that starts a session with [params]. -}
export
clientOf : Json -> Client
clientOf params =
  let has path = at (["capabilities"] ++ path) params == Some (JBool True)
  let folders =
    andThen (at ["workspaceFolders"] params) asArray
      |> option [] toList
      |> filterMap (folder => andThen (get "uri" folder) asString)
  let root = andThen (at ["rootUri"] params) asString
  Client {
    clOffsets = has [
      "textDocument",
      "signatureHelp",
      "signatureInformation",
      "parameterInformation",
      "labelOffsetSupport",
    ],
    clWatches =
      has ["workspace", "didChangeWatchedFiles", "dynamicRegistration"],
    clFolders = if isEmpty folders then toList root else folders,
  }

at : List String -> Json -> Option Json
at path json = fold (found key => andThen found (get key)) (Some json) path

{- | The `client/registerCapability` parameters that ask for the changes of sources and
   manifests. -}
export
watchRegistration : Json
watchRegistration =
  let watcher glob = jObject [("globPattern", JString glob)]
  jObject [
    (
      "registrations",
      jArray [
        jObject [
          ("id", JString "medaka-watched-files"),
          ("method", JString "workspace/didChangeWatchedFiles"),
          (
            "registerOptions",
            jObject [
              (
                "watchers",
                jArray (map watcher ["**/*.mdk", "**/medaka.toml"]),
              ),
            ],
          ),
        ],
      ],
    ),
  ]
# DESUGAR
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asString" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false))))
(DData Public "Client" () ((variant "Client" (ConNamed (field "clOffsets" (TyCon "Bool")) (field "clWatches" (TyCon "Bool")) (field "clFolders" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "plainClient" (TyCon "Client"))
(DFunDef false "plainClient" () (ERecordCreate "Client" ((fa "clOffsets" (EVar "False")) (fa "clWatches" (EVar "False")) (fa "clFolders" (EListLit)))))
(DTypeSig true "clientOf" (TyFun (TyCon "Json") (TyCon "Client")))
(DFunDef false "clientOf" ((PVar "params")) (EBlock (DoLet false true (PVar "has") (ELam ((PVar "path")) (EBinOp "==" (EApp (EApp (EVar "at") (EBinOp "++" (EListLit (ELit (LString "capabilities"))) (EVar "path"))) (EVar "params")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))))) (DoLet false false (PVar "folders") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "at") (EListLit (ELit (LString "workspaceFolders")))) (EVar "params"))) (EVar "asArray")) (EApp (EApp (EVar "option") (EListLit)) (EVar "toList"))) (EApp (EVar "filterMap") (ELam ((PVar "folder")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "uri"))) (EVar "folder"))) (EVar "asString")))))) (DoLet false false (PVar "root") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "at") (EListLit (ELit (LString "rootUri")))) (EVar "params"))) (EVar "asString"))) (DoExpr (ERecordCreate "Client" ((fa "clOffsets" (EApp (EVar "has") (EListLit (ELit (LString "textDocument")) (ELit (LString "signatureHelp")) (ELit (LString "signatureInformation")) (ELit (LString "parameterInformation")) (ELit (LString "labelOffsetSupport"))))) (fa "clWatches" (EApp (EVar "has") (EListLit (ELit (LString "workspace")) (ELit (LString "didChangeWatchedFiles")) (ELit (LString "dynamicRegistration"))))) (fa "clFolders" (EIf (EApp (EVar "isEmpty") (EVar "folders")) (EApp (EVar "toList") (EVar "root")) (EVar "folders"))))))))
(DTypeSig false "at" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "at" ((PVar "path") (PVar "json")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "found") (PVar "key")) (EApp (EApp (EVar "andThen") (EVar "found")) (EApp (EVar "get") (EVar "key"))))) (EApp (EVar "Some") (EVar "json"))) (EVar "path")))
(DTypeSig true "watchRegistration" (TyCon "Json"))
(DFunDef false "watchRegistration" () (EBlock (DoLet false true (PVar "watcher") (ELam ((PVar "glob")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "globPattern")) (EApp (EVar "JString") (EVar "glob"))))))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "registrations")) (EApp (EVar "jArray") (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "id")) (EApp (EVar "JString") (ELit (LString "medaka-watched-files")))) (ETuple (ELit (LString "method")) (EApp (EVar "JString") (ELit (LString "workspace/didChangeWatchedFiles")))) (ETuple (ELit (LString "registerOptions")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "watchers")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "watcher")) (EListLit (ELit (LString "**/*.mdk")) (ELit (LString "**/medaka.toml")))))))))))))))))))
# MARK
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asString" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false))))
(DData Public "Client" () ((variant "Client" (ConNamed (field "clOffsets" (TyCon "Bool")) (field "clWatches" (TyCon "Bool")) (field "clFolders" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "plainClient" (TyCon "Client"))
(DFunDef false "plainClient" () (ERecordCreate "Client" ((fa "clOffsets" (EVar "False")) (fa "clWatches" (EVar "False")) (fa "clFolders" (EListLit)))))
(DTypeSig true "clientOf" (TyFun (TyCon "Json") (TyCon "Client")))
(DFunDef false "clientOf" ((PVar "params")) (EBlock (DoLet false true (PVar "has") (ELam ((PVar "path")) (EBinOp "==" (EApp (EApp (EVar "at") (EBinOp "++" (EListLit (ELit (LString "capabilities"))) (EVar "path"))) (EVar "params")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))))) (DoLet false false (PVar "folders") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "at") (EListLit (ELit (LString "workspaceFolders")))) (EVar "params"))) (EVar "asArray")) (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList"))) (EApp (EMethodRef "filterMap") (ELam ((PVar "folder")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "uri"))) (EVar "folder"))) (EVar "asString")))))) (DoLet false false (PVar "root") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "at") (EListLit (ELit (LString "rootUri")))) (EVar "params"))) (EVar "asString"))) (DoExpr (ERecordCreate "Client" ((fa "clOffsets" (EApp (EVar "has") (EListLit (ELit (LString "textDocument")) (ELit (LString "signatureHelp")) (ELit (LString "signatureInformation")) (ELit (LString "parameterInformation")) (ELit (LString "labelOffsetSupport"))))) (fa "clWatches" (EApp (EVar "has") (EListLit (ELit (LString "workspace")) (ELit (LString "didChangeWatchedFiles")) (ELit (LString "dynamicRegistration"))))) (fa "clFolders" (EIf (EApp (EMethodRef "isEmpty") (EVar "folders")) (EApp (EMethodRef "toList") (EVar "root")) (EVar "folders"))))))))
(DTypeSig false "at" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "at" ((PVar "path") (PVar "json")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "found") (PVar "key")) (EApp (EApp (EMethodRef "andThen") (EVar "found")) (EApp (EVar "get") (EVar "key"))))) (EApp (EVar "Some") (EVar "json"))) (EVar "path")))
(DTypeSig true "watchRegistration" (TyCon "Json"))
(DFunDef false "watchRegistration" () (EBlock (DoLet false true (PVar "watcher") (ELam ((PVar "glob")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "globPattern")) (EApp (EVar "JString") (EVar "glob"))))))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "registrations")) (EApp (EVar "jArray") (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "id")) (EApp (EVar "JString") (ELit (LString "medaka-watched-files")))) (ETuple (ELit (LString "method")) (EApp (EVar "JString") (ELit (LString "workspace/didChangeWatchedFiles")))) (ETuple (ELit (LString "registerOptions")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "watchers")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "watcher")) (EListLit (ELit (LString "**/*.mdk")) (ELit (LString "**/medaka.toml")))))))))))))))))))
