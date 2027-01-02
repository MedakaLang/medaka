# META
source_lines=155
stages=DESUGAR,MARK
# SOURCE
-- A module as the loader hands it over (`LoadedDecls`), and what the latest loads
-- recorded: the text of each file they read, and the file, the home and the name of
-- each module.  One cell holds the records, and this module alone writes it.

import support.content_digest.{sha256Hex}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omInsert,
  omKeys,
  omLookup,
  omFromPairs,
}
import frontend.ast.{Decl(..)}

-- The text a load parsed, and its digest once a reader has asked for it.
data LoadedText = { source : String, digest : Ref (Option String) }

-- What the latest loads recorded:
--   * `sources`, by path, the text the loader last parsed.  A reader that keys a
--     memo on a module's text or renders a diagnostic from it asks here: the file
--     may have been edited since the load.
--   * `homes`, by module key, the file a load read the module from and the root of
--     its home, which the trust of a module judges.  Keys are injective over a load,
--     so each has one row.
--   * `names`, by module key, the name the project calls the module by
--     (`driver.module_mint.projectName`), which is what a capability policy writes
--     in front of a label the module declares.
-- A load that returns narrows all three to its graph (`settleLoad`), so they are
-- bounded by the graph and no graph size evicts a module during a load.
data LoadRecords = {
  sources : OrdMap LoadedText,
  homes : OrdMap (String, String),
  names : OrdMap String,
}

loadedSourcesRef : Ref LoadRecords
loadedSourcesRef = Ref noLoadRecords

noLoadRecords : LoadRecords
noLoadRecords =
  LoadRecords { sources = omEmpty, homes = omEmpty, names = omEmpty }

export
clearLoadedSourceRecords : Unit -> Unit
clearLoadedSourceRecords () = loadedSourcesRef := noLoadRecords

export
noteLoadedSource : String -> String -> Unit
noteLoadedSource path src =
  let records = !loadedSourcesRef
  match omLookup path records.sources
    Some old if old.source == src => ()
    _ =>
      let row = LoadedText { source = src, digest = Ref None }
      loadedSourcesRef :=
        { records | sources = omInsert path row records.sources }

export
noteLoadedHome : String -> String -> String -> Unit
noteLoadedHome key path homeRoot =
  let records = !loadedSourcesRef
  loadedSourcesRef :=
    { records | homes = omInsert key (path, homeRoot) records.homes }

export
noteLoadedName : String -> String -> Unit
noteLoadedName key name =
  let records = !loadedSourcesRef
  loadedSourcesRef := { records | names = omInsert key name records.names }

-- The name the project calls the module keyed `key` by, as the last load
-- recorded it (`projectName`); the key itself for a module no load minted.
export
moduleNameOf : String -> String
moduleNameOf key = optionOr key (omLookup key (!loadedSourcesRef).names)

-- The source the loader last parsed for `path` (None if it never did).
export
loadedSourceOf : String -> Option String
loadedSourceOf path =
  map (row => row.source) (omLookup path (!loadedSourcesRef).sources)

-- The saved syntax, interface and package readers verify the same input bytes.
-- A caller holding an older load may still ask for its digest after an edit.
export
loadedSourceDigest : String -> String -> String
loadedSourceDigest path src = match omLookup path (!loadedSourcesRef).sources
  Some row if row.source == src => match !row.digest
    Some digest => digest
    None =>
      let digest = sha256Hex src
      row.digest := Some digest
      digest
  _ => sha256Hex src

-- Each file of the latest load with the digest of the text the load parsed.
export
loadedDigests : Unit -> List (String, String)
loadedDigests () =
  let sources = (!loadedSourcesRef).sources
  filterMap
    (path =>
      map
        (row => (path, loadedSourceDigest path row.source))
        (omLookup path sources))
    (omKeys sources)

export
loadedHomeOf : String -> Option (String, String)
loadedHomeOf key = omLookup key (!loadedSourcesRef).homes

-- A module as the loader hands it over: the id it is imported by, its file and
-- its declarations.
public export data LoadedDecls = LoadedDecls {
  modId : String,
  path : String,
  decls : List Decl,
}

-- The declarations by module id, as the passes that render no path take them.
export
idAndDecls : LoadedDecls -> (String, List Decl)
idAndDecls m = (m.modId, m.decls)

-- The path by module id, by which a diagnostic of a module names its own file.
export
idAndPath : LoadedDecls -> (String, String)
idAndPath m = (m.modId, m.path)

-- The load returned `acc`: keep only the records of its modules, so what an
-- earlier load left behind is released while a later read of this graph still
-- finds every module.  A failed load settles nothing, because its caller keeps
-- rendering the last good graph.  Returns the sources kept.
export
settleLoad : List LoadedDecls -> List String
settleLoad acc =
  let kept = loadedPairs acc
  loadedSourcesRef := LoadRecords {
    sources = omFromPairs kept omEmpty,
    homes = omFromPairs (loadedHomes acc) omEmpty,
    names = omFromPairs (map (m => (m.modId, moduleNameOf m.modId)) acc) omEmpty,
  }
  map ((_, row) => row.source) kept

loadedPairs : List LoadedDecls -> List (String, LoadedText)
loadedPairs mods =
  let sources = (!loadedSourcesRef).sources
  filterMap (m => map (row => (m.path, row)) (omLookup m.path sources)) mods

loadedHomes : List LoadedDecls -> List (String, (String, String))
loadedHomes mods =
  flatMap
    (m => toList (map (home => (m.modId, home)) (loadedHomeOf m.modId)))
    mods
# DESUGAR
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DData Private "LoadedText" () ((variant "LoadedText" (ConNamed (field "source" (TyCon "String")) (field "digest" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
(DData Private "LoadRecords" () ((variant "LoadRecords" (ConNamed (field "sources" (TyApp (TyCon "OrdMap") (TyCon "LoadedText"))) (field "homes" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String")))) (field "names" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig false "loadedSourcesRef" (TyApp (TyCon "Ref") (TyCon "LoadRecords")))
(DFunDef false "loadedSourcesRef" () (EApp (EVar "Ref") (EVar "noLoadRecords")))
(DTypeSig false "noLoadRecords" (TyCon "LoadRecords"))
(DFunDef false "noLoadRecords" () (ERecordCreate "LoadRecords" ((fa "sources" (EVar "omEmpty")) (fa "homes" (EVar "omEmpty")) (fa "names" (EVar "omEmpty")))))
(DTypeSig true "clearLoadedSourceRecords" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearLoadedSourceRecords" ((PLit LUnit)) (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (EVar "noLoadRecords")))
(DTypeSig true "noteLoadedSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteLoadedSource" ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EVar "records") "sources")) (arm (PCon "Some" (PVar "old")) ((GBool (EBinOp "==" (EFieldAccess (EVar "old") "source") (EVar "src")))) (ELit LUnit)) (arm PWild () (EBlock (DoLet false false (PVar "row") (ERecordCreate "LoadedText" ((fa "source" (EVar "src")) (fa "digest" (EApp (EVar "Ref") (EVar "None")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "row")) (EFieldAccess (EVar "records") "sources")))))))))))))
(DTypeSig true "noteLoadedHome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteLoadedHome" ((PVar "key") (PVar "path") (PVar "homeRoot")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "homes" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "path") (EVar "homeRoot"))) (EFieldAccess (EVar "records") "homes")))))))))
(DTypeSig true "noteLoadedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteLoadedName" ((PVar "key") (PVar "name")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "names" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "name")) (EFieldAccess (EVar "records") "names")))))))))
(DTypeSig true "moduleNameOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleNameOf" ((PVar "key")) (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "names"))))
(DTypeSig true "loadedSourceOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "loadedSourceOf" ((PVar "path")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "source"))) (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources"))))
(DTypeSig true "loadedSourceDigest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadedSourceDigest" ((PVar "path") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")) (arm (PCon "Some" (PVar "row")) ((GBool (EBinOp "==" (EFieldAccess (EVar "row") "source") (EVar "src")))) (EMatch (EUnOp "!" (EFieldAccess (EVar "row") "digest")) (arm (PCon "Some" (PVar "digest")) () (EVar "digest")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "digest") (EApp (EVar "sha256Hex") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "row") "digest")) (EApp (EVar "Some") (EVar "digest")))) (DoExpr (EVar "digest")))))) (arm PWild () (EApp (EVar "sha256Hex") (EVar "src")))))
(DTypeSig true "loadedDigests" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "loadedDigests" ((PLit LUnit)) (EBlock (DoLet false false (PVar "sources") (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "path")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EVar "path") (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EFieldAccess (EVar "row") "source"))))) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))))) (EApp (EVar "omKeys") (EVar "sources"))))))
(DTypeSig true "loadedHomeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "loadedHomeOf" ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "homes")))
(DData Public "LoadedDecls" () ((variant "LoadedDecls" (ConNamed (field "modId" (TyCon "String")) (field "path" (TyCon "String")) (field "decls" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig true "idAndDecls" (TyFun (TyCon "LoadedDecls") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "idAndDecls" ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "modId") (EFieldAccess (EVar "m") "decls")))
(DTypeSig true "idAndPath" (TyFun (TyCon "LoadedDecls") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "idAndPath" ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "modId") (EFieldAccess (EVar "m") "path")))
(DTypeSig true "settleLoad" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "settleLoad" ((PVar "acc")) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "loadedPairs") (EVar "acc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordCreate "LoadRecords" ((fa "sources" (EApp (EApp (EVar "omFromPairs") (EVar "kept")) (EVar "omEmpty"))) (fa "homes" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "loadedHomes") (EVar "acc"))) (EVar "omEmpty"))) (fa "names" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "modId") (EApp (EVar "moduleNameOf") (EFieldAccess (EVar "m") "modId"))))) (EVar "acc"))) (EVar "omEmpty"))))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "row"))) (EFieldAccess (EVar "row") "source"))) (EVar "kept")))))
(DTypeSig false "loadedPairs" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LoadedText")))))
(DFunDef false "loadedPairs" ((PVar "mods")) (EBlock (DoLet false false (PVar "sources") (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EFieldAccess (EVar "m") "path") (EVar "row")))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "path")) (EVar "sources"))))) (EVar "mods")))))
(DTypeSig false "loadedHomes" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "loadedHomes" ((PVar "mods")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EVar "toList") (EApp (EApp (EVar "map") (ELam ((PVar "home")) (ETuple (EFieldAccess (EVar "m") "modId") (EVar "home")))) (EApp (EVar "loadedHomeOf") (EFieldAccess (EVar "m") "modId")))))) (EVar "mods")))
# MARK
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DData Private "LoadedText" () ((variant "LoadedText" (ConNamed (field "source" (TyCon "String")) (field "digest" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
(DData Private "LoadRecords" () ((variant "LoadRecords" (ConNamed (field "sources" (TyApp (TyCon "OrdMap") (TyCon "LoadedText"))) (field "homes" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String")))) (field "names" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig false "loadedSourcesRef" (TyApp (TyCon "Ref") (TyCon "LoadRecords")))
(DFunDef false "loadedSourcesRef" () (EApp (EVar "Ref") (EVar "noLoadRecords")))
(DTypeSig false "noLoadRecords" (TyCon "LoadRecords"))
(DFunDef false "noLoadRecords" () (ERecordCreate "LoadRecords" ((fa "sources" (EVar "omEmpty")) (fa "homes" (EVar "omEmpty")) (fa "names" (EVar "omEmpty")))))
(DTypeSig true "clearLoadedSourceRecords" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearLoadedSourceRecords" ((PLit LUnit)) (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (EVar "noLoadRecords")))
(DTypeSig true "noteLoadedSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteLoadedSource" ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EVar "records") "sources")) (arm (PCon "Some" (PVar "old")) ((GBool (EBinOp "==" (EFieldAccess (EVar "old") "source") (EVar "src")))) (ELit LUnit)) (arm PWild () (EBlock (DoLet false false (PVar "row") (ERecordCreate "LoadedText" ((fa "source" (EVar "src")) (fa "digest" (EApp (EVar "Ref") (EVar "None")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "row")) (EFieldAccess (EVar "records") "sources")))))))))))))
(DTypeSig true "noteLoadedHome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteLoadedHome" ((PVar "key") (PVar "path") (PVar "homeRoot")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "homes" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "path") (EVar "homeRoot"))) (EFieldAccess (EVar "records") "homes")))))))))
(DTypeSig true "noteLoadedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteLoadedName" ((PVar "key") (PVar "name")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "names" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "name")) (EFieldAccess (EVar "records") "names")))))))))
(DTypeSig true "moduleNameOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleNameOf" ((PVar "key")) (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "names"))))
(DTypeSig true "loadedSourceOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "loadedSourceOf" ((PVar "path")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "source"))) (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources"))))
(DTypeSig true "loadedSourceDigest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadedSourceDigest" ((PVar "path") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")) (arm (PCon "Some" (PVar "row")) ((GBool (EBinOp "==" (EFieldAccess (EVar "row") "source") (EVar "src")))) (EMatch (EUnOp "!" (EFieldAccess (EVar "row") "digest")) (arm (PCon "Some" (PVar "digest")) () (EVar "digest")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "digest") (EApp (EVar "sha256Hex") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "row") "digest")) (EApp (EVar "Some") (EVar "digest")))) (DoExpr (EVar "digest")))))) (arm PWild () (EApp (EVar "sha256Hex") (EVar "src")))))
(DTypeSig true "loadedDigests" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "loadedDigests" ((PLit LUnit)) (EBlock (DoLet false false (PVar "sources") (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "path")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EVar "path") (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EFieldAccess (EVar "row") "source"))))) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))))) (EApp (EVar "omKeys") (EVar "sources"))))))
(DTypeSig true "loadedHomeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "loadedHomeOf" ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "homes")))
(DData Public "LoadedDecls" () ((variant "LoadedDecls" (ConNamed (field "modId" (TyCon "String")) (field "path" (TyCon "String")) (field "decls" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig true "idAndDecls" (TyFun (TyCon "LoadedDecls") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "idAndDecls" ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "modId") (EFieldAccess (EVar "m") "decls")))
(DTypeSig true "idAndPath" (TyFun (TyCon "LoadedDecls") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "idAndPath" ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "modId") (EFieldAccess (EVar "m") "path")))
(DTypeSig true "settleLoad" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "settleLoad" ((PVar "acc")) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "loadedPairs") (EVar "acc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordCreate "LoadRecords" ((fa "sources" (EApp (EApp (EVar "omFromPairs") (EVar "kept")) (EVar "omEmpty"))) (fa "homes" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "loadedHomes") (EVar "acc"))) (EVar "omEmpty"))) (fa "names" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "modId") (EApp (EVar "moduleNameOf") (EFieldAccess (EVar "m") "modId"))))) (EVar "acc"))) (EVar "omEmpty"))))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "row"))) (EFieldAccess (EVar "row") "source"))) (EVar "kept")))))
(DTypeSig false "loadedPairs" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LoadedText")))))
(DFunDef false "loadedPairs" ((PVar "mods")) (EBlock (DoLet false false (PVar "sources") (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EFieldAccess (EVar "m") "path") (EVar "row")))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "path")) (EVar "sources"))))) (EVar "mods")))))
(DTypeSig false "loadedHomes" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "loadedHomes" ((PVar "mods")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "home")) (ETuple (EFieldAccess (EVar "m") "modId") (EVar "home")))) (EApp (EVar "loadedHomeOf") (EFieldAccess (EVar "m") "modId")))))) (EVar "mods")))
