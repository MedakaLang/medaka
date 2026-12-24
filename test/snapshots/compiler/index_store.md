# META
source_lines=179
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/index_store.mdk — the symbol index's entries, kept in a directory
-- for the next process.
--
-- A server that starts in a project has to index every file of it before it
-- answers.  A store holds what the last one made of each file (`tools/index_entry.mdk`),
-- and an entry is used again under the rule a running server uses for what it
-- holds in memory: the file's text and the prelude's are the same, and the other
-- files answer its questions as they did.  So a store can cost time and never an
-- answer: an entry that is absent, damaged, of another text or of another scope
-- is no entry, and the file is indexed.
--
-- A store is for one scope: the compiler that wrote the entries and the ground
-- they were made over, which is the library, the project and its manifests
-- (`tools/agent_symbols.mdk`, `groundKey`).  The compiler is named by the sources
-- its index code was built from, so one built again after an edit to other code
-- reads what its predecessor wrote; and the files are no part of a scope, so a
-- build with a file more or fewer reads the entries of the rest.
--
-- It is a directory of the project, `<root>/.medaka/mcp-index/<view>/<scope>`, with
-- one file for each source, and a project of fewer than `storeFloor` files has
-- none: indexing it takes less than reading a store would.  A scope has a
-- directory of its own so that a compiler reads nothing of another's, and the
-- one that writes removes the others: a view holds the entries of one scope.
-- `MEDAKA_MCP_INDEX_DIR` names another place for every project and lifts the
-- floor; `MEDAKA_NO_MCP_INDEX` set to anything turns the store off.

import bytes as Bytes
import fs.{makeDirAll}
import hash_map.{get as hmGet, insertInPlace as hmSet, new as hmNew}
import string.{endsWith, startsWith}
import support.char.{isHexDigit}
import support.path.{canonicalOrSelf}
import support.util.{envOr}
import tools.index_entry.{Extra, decodeEntry, encodeEntry}
import tools.index_maker.{makerOf}
import tools.refindex.{Held}
import tools.run_cache.{binaryIdentity}

-- [stDir] holds the entries, and [stScope] is what each of them says it is for;
-- [stView] is the directory [stDir] is in, beside those of other scopes.  [stMade]
-- says whether the directory is known to be there.
export data Store = Store {
  stView : String,
  stDir : String,
  stScope : String,
  stMade : Ref Bool,
}

-- The files of its own a project has before it gets a store.
export
storeFloor : Int
storeFloor = 32

entrySuffix : String
entrySuffix = ".ix"

stageSuffix : String
stageSuffix = ".new"

-- The store of the project at [root] over the library at [stdlibDir], for the
-- ground [ground], [own] of its files being the project's.  None when the project is
-- to have none, or when this compiler cannot say what it was built from.
export
openStore : String -> String -> String -> Int -> <IO> Option Store
openStore stdlibDir root ground own =
  let override = envOr "MEDAKA_MCP_INDEX_DIR" ""
  let view = hashStringHex "\{stdlibDir}\n\{root}"
  let dir =
    if envOr "MEDAKA_NO_MCP_INDEX" "" /= "" then
      None
    else if startsWith "/" override then
      Some "\{override}/\{hashStringHex (canonicalOrSelf root)}/\{view}"
    else if own >= storeFloor then
      Some "\{root}/.medaka/mcp-index/\{view}"
    else
      None
  do
    path <- dir
    maker <- writerOf ()
    Some (storeIn path "\{maker} \{ground}")

-- The store for the scope [scope] under the directory [view].
export
storeIn : String -> String -> Store
storeIn view scope = Store {
  stView = view,
  stDir = "\{view}/\{scopeName scope}",
  stScope = scope,
  stMade = Ref False,
}

-- The name of a scope's directory.  An entry repeats the scope, so two scopes of
-- one name cost each other their entries and nothing else.
scopeName : String -> String
scopeName scope = hashStringHex scope

-- What says which compiler wrote an entry: the sources its index code was built
-- from (`tools/index_maker.mdk`), or for a compiler that says nothing of its sources
-- its file as it stands.
writerOf : Unit -> <IO> Option String
writerOf _ = match buildFingerprint ()
  "" => binaryIdentity ()
  baked => Some (makerOf baked)

-- The file of the entry of [path].  A name is the hash of the path, which the entry
-- repeats: two paths of one name cost each other a miss.
entryFile : Store -> String -> String
entryFile store path = "\{store.stDir}/\{hashStringHex path}\{entrySuffix}"

-- What the store holds of the file [path], whose text has the digest [text].
export
loadEntry : Store -> String -> String -> <IO> Option (Held, Extra)
loadEntry store path text = match readFileBytes (entryFile store path)
  Err _ => None
  Ok bytes =>
    decodeEntry store.stScope path text (Bytes.fromArrayAssumeByteDomain bytes)

-- Keep what a build made of the file [path].  A file is staged under a name of
-- this process and renamed into place, so no reader meets half of one.
export
saveEntry : Store -> String -> Held -> Extra -> <IO> Unit
saveEntry store path held extra =
  if not !store.stMade then
    bestEffort
      "a store that cannot be made keeps nothing, and the next build indexes"
      (makeDirAll store.stDir)
    store.stMade := True
  let target = entryFile store path
  let stage = "\{target}.\{intToString (processIdRaw ())}\{stageSuffix}"
  match encodeEntry store.stScope path held extra
    None => ()
    Some bytes =>
      let kept = do
        _ <- writeFileBytes stage (Bytes.toArray bytes)
        rename stage target
      match kept
        Ok _ => ()
        Err _ =>
          bestEffort
            "a stage that was never written is not there"
            (removeFile stage)

-- Remove what the store holds beside the entries of [paths]: the entries of files
-- that are gone, what a process that stopped while writing left, and the
-- directories of other scopes.
export
pruneStore : Store -> List String -> <IO> Unit
pruneStore store paths =
  let wanted = hmNew ()
  each (path => hmSet "\{hashStringHex path}\{entrySuffix}" () wanted) paths
  removeEntries store.stDir (name => isNone (hmGet name wanted))
  each
    (name =>
      if name /= scopeName store.stScope && isScopeName name then
        let dir = "\{store.stView}/\{name}"
        removeEntries dir (_ => True)
        bestEffort
          "a directory with a file of another kind stays"
          (removeDir dir))
    (resultOr [] (listDir store.stView))

-- Whether [name] is one `scopeName` gives: the directories a view holds beside
-- those are not the store's to remove.
isScopeName : String -> Bool
isScopeName name =
  stringLength name == stringLength (scopeName "")
    && all isHexDigit (stringToChars name)

-- Remove from [dir] the entries whose names [gone] accepts, and every stage.
removeEntries : String -> (String -> Bool) -> <IO> Unit
removeEntries dir gone =
  each
    (name =>
      if endsWith entrySuffix name && gone name
        || endsWith stageSuffix name then
        bestEffort
          "what stays is read as no entry"
          (removeFile "\{dir}/\{name}"))
    (resultOr [] (listDir dir))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "Bytes"))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "char") ((mem "isHexDigit" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("tools" "index_entry") ((mem "Extra" false) (mem "decodeEntry" false) (mem "encodeEntry" false))))
(DUse false (UseGroup ("tools" "index_maker") ((mem "makerOf" false))))
(DUse false (UseGroup ("tools" "refindex") ((mem "Held" false))))
(DUse false (UseGroup ("tools" "run_cache") ((mem "binaryIdentity" false))))
(DData Abstract "Store" () ((variant "Store" (ConNamed (field "stView" (TyCon "String")) (field "stDir" (TyCon "String")) (field "stScope" (TyCon "String")) (field "stMade" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig true "storeFloor" (TyCon "Int"))
(DFunDef false "storeFloor" () (ELit (LInt 32)))
(DTypeSig false "entrySuffix" (TyCon "String"))
(DFunDef false "entrySuffix" () (ELit (LString ".ix")))
(DTypeSig false "stageSuffix" (TyCon "String"))
(DFunDef false "stageSuffix" () (ELit (LString ".new")))
(DTypeSig true "openStore" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Store"))))))))
(DFunDef false "openStore" ((PVar "stdlibDir") (PVar "root") (PVar "ground") (PVar "own")) (EBlock (DoLet false false (PVar "override") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_MCP_INDEX_DIR"))) (ELit (LString "")))) (DoLet false false (PVar "view") (EApp (EVar "hashStringHex") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoLet false false (PVar "dir") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_MCP_INDEX"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "override")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "override"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EApp (EVar "canonicalOrSelf") (EVar "root"))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "view"))) (ELit (LString "")))) (EIf (EBinOp ">=" (EVar "own") (EVar "storeFloor")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/.medaka/mcp-index/"))) (EApp (EVar "$core.display") (EVar "view"))) (ELit (LString "")))) (EVar "None"))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EVar "dir")) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writerOf") (ELit LUnit))) (ELam ((PVar "maker")) (EApp (EVar "Some") (EApp (EApp (EVar "storeIn") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "maker"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "ground"))) (ELit (LString ""))))))))))))
(DTypeSig true "storeIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Store"))))
(DFunDef false "storeIn" ((PVar "view") (PVar "scope")) (ERecordCreate "Store" ((fa "stView" (EVar "view")) (fa "stDir" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "view"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "scopeName") (EVar "scope")))) (ELit (LString "")))) (fa "stScope" (EVar "scope")) (fa "stMade" (EApp (EVar "Ref") (EVar "False"))))))
(DTypeSig false "scopeName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "scopeName" ((PVar "scope")) (EApp (EVar "hashStringHex") (EVar "scope")))
(DTypeSig false "writerOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "writerOf" (PWild) (EMatch (EApp (EVar "buildFingerprint") (ELit LUnit)) (arm (PLit (LString "")) () (EApp (EVar "binaryIdentity") (ELit LUnit))) (arm (PVar "baked") () (EApp (EVar "Some") (EApp (EVar "makerOf") (EVar "baked"))))))
(DTypeSig false "entryFile" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryFile" ((PVar "store") (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "path")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "entrySuffix"))) (ELit (LString ""))))
(DTypeSig true "loadEntry" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Held") (TyCon "Extra"))))))))
(DFunDef false "loadEntry" ((PVar "store") (PVar "path") (PVar "text")) (EMatch (EApp (EVar "readFileBytes") (EApp (EApp (EVar "entryFile") (EVar "store")) (EVar "path"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "bytes")) () (EApp (EApp (EApp (EApp (EVar "decodeEntry") (EFieldAccess (EVar "store") "stScope")) (EVar "path")) (EVar "text")) (EApp (EVar "Bytes.fromArrayAssumeByteDomain") (EVar "bytes"))))))
(DTypeSig true "saveEntry" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyFun (TyCon "Extra") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "saveEntry" ((PVar "store") (PVar "path") (PVar "held") (PVar "extra")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "store") "stMade"))) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a store that cannot be made keeps nothing, and the next build indexes"))) (EApp (EVar "makeDirAll") (EFieldAccess (EVar "store") "stDir")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "store") "stMade")) (EVar "True")))) (ELit LUnit))) (DoLet false false (PVar "target") (EApp (EApp (EVar "entryFile") (EVar "store")) (EVar "path"))) (DoLet false false (PVar "stage") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "stageSuffix"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "encodeEntry") (EFieldAccess (EVar "store") "stScope")) (EVar "path")) (EVar "held")) (EVar "extra")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "bytes")) () (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "stage")) (EApp (EVar "Bytes.toArray") (EVar "bytes")))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "stage")) (EVar "target"))))) (DoExpr (EMatch (EVar "kept") (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "bestEffort") (ELit (LString "a stage that was never written is not there"))) (EApp (EVar "removeFile") (EVar "stage"))))))))))))
(DTypeSig true "pruneStore" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "pruneStore" ((PVar "store") (PVar "paths")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "hmSet") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "path")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "entrySuffix"))) (ELit (LString "")))) (ELit LUnit)) (EVar "wanted")))) (EVar "paths"))) (DoExpr (EApp (EApp (EVar "removeEntries") (EFieldAccess (EVar "store") "stDir")) (ELam ((PVar "name")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "wanted")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "name") (EApp (EVar "scopeName") (EFieldAccess (EVar "store") "stScope"))) (EApp (EVar "isScopeName") (EVar "name"))) (EBlock (DoLet false false (PVar "dir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stView"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (ELam (PWild) (EVar "True")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a directory with a file of another kind stays"))) (EApp (EVar "removeDir") (EVar "dir"))))) (ELit LUnit)))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EFieldAccess (EVar "store") "stView")))))))
(DTypeSig false "isScopeName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isScopeName" ((PVar "name")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "stringLength") (EVar "name")) (EApp (EVar "stringLength") (EApp (EVar "scopeName") (ELit (LString ""))))) (EApp (EApp (EVar "all") (EVar "isHexDigit")) (EApp (EVar "stringToChars") (EVar "name")))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntries" ((PVar "dir") (PVar "gone")) (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "endsWith") (EVar "entrySuffix")) (EVar "name")) (EApp (EVar "gone") (EVar "name"))) (EApp (EApp (EVar "endsWith") (EVar "stageSuffix")) (EVar "name"))) (EApp (EApp (EVar "bestEffort") (ELit (LString "what stays is read as no entry"))) (EApp (EVar "removeFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (ELit LUnit)))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "dir")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "Bytes"))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "char") ((mem "isHexDigit" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("tools" "index_entry") ((mem "Extra" false) (mem "decodeEntry" false) (mem "encodeEntry" false))))
(DUse false (UseGroup ("tools" "index_maker") ((mem "makerOf" false))))
(DUse false (UseGroup ("tools" "refindex") ((mem "Held" false))))
(DUse false (UseGroup ("tools" "run_cache") ((mem "binaryIdentity" false))))
(DData Abstract "Store" () ((variant "Store" (ConNamed (field "stView" (TyCon "String")) (field "stDir" (TyCon "String")) (field "stScope" (TyCon "String")) (field "stMade" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig true "storeFloor" (TyCon "Int"))
(DFunDef false "storeFloor" () (ELit (LInt 32)))
(DTypeSig false "entrySuffix" (TyCon "String"))
(DFunDef false "entrySuffix" () (ELit (LString ".ix")))
(DTypeSig false "stageSuffix" (TyCon "String"))
(DFunDef false "stageSuffix" () (ELit (LString ".new")))
(DTypeSig true "openStore" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Store"))))))))
(DFunDef false "openStore" ((PVar "stdlibDir") (PVar "root") (PVar "ground") (PVar "own")) (EBlock (DoLet false false (PVar "override") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_MCP_INDEX_DIR"))) (ELit (LString "")))) (DoLet false false (PVar "view") (EApp (EVar "hashStringHex") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoLet false false (PVar "dir") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_MCP_INDEX"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "override")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "override"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EApp (EVar "canonicalOrSelf") (EVar "root"))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "view"))) (ELit (LString "")))) (EIf (EBinOp ">=" (EVar "own") (EVar "storeFloor")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/.medaka/mcp-index/"))) (EApp (EVar "$core.display") (EVar "view"))) (ELit (LString "")))) (EVar "None"))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EVar "dir")) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writerOf") (ELit LUnit))) (ELam ((PVar "maker")) (EApp (EVar "Some") (EApp (EApp (EVar "storeIn") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "maker"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "ground"))) (ELit (LString ""))))))))))))
(DTypeSig true "storeIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Store"))))
(DFunDef false "storeIn" ((PVar "view") (PVar "scope")) (ERecordCreate "Store" ((fa "stView" (EVar "view")) (fa "stDir" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "view"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "scopeName") (EVar "scope")))) (ELit (LString "")))) (fa "stScope" (EVar "scope")) (fa "stMade" (EApp (EVar "Ref") (EVar "False"))))))
(DTypeSig false "scopeName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "scopeName" ((PVar "scope")) (EApp (EVar "hashStringHex") (EVar "scope")))
(DTypeSig false "writerOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "writerOf" (PWild) (EMatch (EApp (EVar "buildFingerprint") (ELit LUnit)) (arm (PLit (LString "")) () (EApp (EVar "binaryIdentity") (ELit LUnit))) (arm (PVar "baked") () (EApp (EVar "Some") (EApp (EVar "makerOf") (EVar "baked"))))))
(DTypeSig false "entryFile" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryFile" ((PVar "store") (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "path")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "entrySuffix"))) (ELit (LString ""))))
(DTypeSig true "loadEntry" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Held") (TyCon "Extra"))))))))
(DFunDef false "loadEntry" ((PVar "store") (PVar "path") (PVar "text")) (EMatch (EApp (EVar "readFileBytes") (EApp (EApp (EVar "entryFile") (EVar "store")) (EVar "path"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "bytes")) () (EApp (EApp (EApp (EApp (EVar "decodeEntry") (EFieldAccess (EVar "store") "stScope")) (EVar "path")) (EVar "text")) (EApp (EVar "Bytes.fromArrayAssumeByteDomain") (EVar "bytes"))))))
(DTypeSig true "saveEntry" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyFun (TyCon "Extra") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "saveEntry" ((PVar "store") (PVar "path") (PVar "held") (PVar "extra")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "store") "stMade"))) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a store that cannot be made keeps nothing, and the next build indexes"))) (EApp (EVar "makeDirAll") (EFieldAccess (EVar "store") "stDir")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "store") "stMade")) (EVar "True")))) (ELit LUnit))) (DoLet false false (PVar "target") (EApp (EApp (EVar "entryFile") (EVar "store")) (EVar "path"))) (DoLet false false (PVar "stage") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "stageSuffix"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "encodeEntry") (EFieldAccess (EVar "store") "stScope")) (EVar "path")) (EVar "held")) (EVar "extra")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "bytes")) () (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "stage")) (EApp (EVar "Bytes.toArray") (EVar "bytes")))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "stage")) (EVar "target"))))) (DoExpr (EMatch (EVar "kept") (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "bestEffort") (ELit (LString "a stage that was never written is not there"))) (EApp (EVar "removeFile") (EVar "stage"))))))))))))
(DTypeSig true "pruneStore" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "pruneStore" ((PVar "store") (PVar "paths")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "hmSet") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "path")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "entrySuffix"))) (ELit (LString "")))) (ELit LUnit)) (EVar "wanted")))) (EVar "paths"))) (DoExpr (EApp (EApp (EVar "removeEntries") (EFieldAccess (EVar "store") "stDir")) (ELam ((PVar "name")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "wanted")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "name") (EApp (EVar "scopeName") (EFieldAccess (EVar "store") "stScope"))) (EApp (EVar "isScopeName") (EVar "name"))) (EBlock (DoLet false false (PVar "dir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stView"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (ELam (PWild) (EVar "True")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a directory with a file of another kind stays"))) (EApp (EVar "removeDir") (EVar "dir"))))) (ELit LUnit)))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EFieldAccess (EVar "store") "stView")))))))
(DTypeSig false "isScopeName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isScopeName" ((PVar "name")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "stringLength") (EVar "name")) (EApp (EVar "stringLength") (EApp (EVar "scopeName") (ELit (LString ""))))) (EApp (EApp (EDictApp "all") (EVar "isHexDigit")) (EApp (EVar "stringToChars") (EVar "name")))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntries" ((PVar "dir") (PVar "gone")) (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "endsWith") (EVar "entrySuffix")) (EVar "name")) (EApp (EVar "gone") (EVar "name"))) (EApp (EApp (EVar "endsWith") (EVar "stageSuffix")) (EVar "name"))) (EApp (EApp (EVar "bestEffort") (ELit (LString "what stays is read as no entry"))) (EApp (EVar "removeFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (ELit LUnit)))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "dir")))))
