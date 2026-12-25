# META
source_lines=320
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
-- (`tools/agent_symbols.mdk`, `groundOf`).  The compiler is named by the sources
-- its index code was built from, so one built again after an edit to other code
-- reads what its predecessor wrote; and the files are no part of a scope, so a
-- build with a file more or fewer reads the entries of the rest.
--
-- The project of a git repository has its store in the directory the repository's
-- checkouts share, `<main checkout>/.git/medaka-mcp-index/<view>/<scope>`, with one
-- file for each source.  An entry there names its files below the checkout, whatever
-- directory that is (`tools/index_wire.mdk`, `writtenBelow`), so a checkout made a
-- moment ago reads what the others wrote of every file whose text it shares.  A
-- view holds the scopes of the `keptScopes` compilers that used it last, and a file
-- two checkouts have different texts of is kept as the one that wrote it last has
-- it.
--
-- A project outside any repository has its store in its own directory,
-- `<root>/.medaka/mcp-index/<view>/<scope>`, for one scope: the compiler that writes
-- removes the others, and the entries of files that are gone.
--
-- A project of fewer than `storeFloor` files has no store: indexing it takes less
-- than reading one would.  `MEDAKA_MCP_INDEX_DIR` names another place for every
-- project, kept as a project's own is, and lifts the floor; `MEDAKA_NO_MCP_INDEX`
-- set to anything turns the store off.

import bytes as Bytes
import fs.{makeDirAll}
import hash_map.{get as hmGet, insertInPlace as hmSet, new as hmNew}
import list.{drop, reverse, sortOn}
import string.{endsWith, join, startsWith, stripPrefix, trim}
import support.char.{isHexDigit}
import support.path.{canonicalOrSelf, dirOf}
import support.util.{envOr}
import tools.index_entry.{Extra, decodeEntry, encodeEntry}
import tools.index_maker.{makerOf}
import tools.index_wire.{markedBelow}
import tools.refindex.{Held}
import tools.run_cache.{binaryIdentity}

-- [stDir] holds the entries, and [stScope] is what each of them says it is for;
-- [stView] is the directory [stDir] is in, beside those of other scopes.  [stMade]
-- says whether the directory is known to be there.  [stTop] is the checkout the
-- entries name their files below, for a store that every checkout of a repository
-- reads, and empty for a store of one directory.
export data Store = Store {
  stTop : String,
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

-- The directory of a repository's stores, in the one its checkouts share.
sharedPlace : String
sharedPlace = "medaka-mcp-index"

-- The scopes a view of a repository's store keeps: those of the compilers that
-- used it last.
export
keptScopes : Int
keptScopes = 6

-- The file of a scope whose time says when a compiler last used it.
stampFile : String
stampFile = "used"

-- The seconds after which a stage is what a process that stopped left.
stageAge : Float
stageAge = 600.0

-- The store of the project at [root] over the library at [stdlibDir], for the
-- ground [ground], [own] of its files being the project's.  None when the project
-- is to have none, or when this compiler cannot say what it was built from.
export
openStore : String -> String -> List String -> Int -> <IO> Option Store
openStore stdlibDir root ground own =
  let override = envOr "MEDAKA_MCP_INDEX_DIR" ""
  -- A root is often spelled from the directory the compiler runs in, as `.` is.
  let real = canonicalOrSelf root
  let place =
    if envOr "MEDAKA_NO_MCP_INDEX" "" /= "" then
      None
    else if startsWith "/" override then
      Some ("", "\{override}/\{hashStringHex real}")
    else if own < storeFloor then
      None
    else match checkoutOf real
      Some (top, shared) => Some (top, "\{shared}/\{sharedPlace}")
      None => Some ("", "\{root}/.medaka/mcp-index")
  do
    (top, home) <- place
    maker <- writerOf ()
    view <- markedBelow top "\{stdlibDir}\n\{root}\n\{real}"
    scope <- scopeOf maker top ground
    Some (storeIn top "\{home}/\{hashStringHex view}" scope)

-- What a store is for: the compiler [maker] and the ground [ground], named below
-- the checkout [top] when there is one.
export
scopeOf : String -> String -> List String -> Option String
scopeOf maker top ground =
  map
    (named => "\{maker} \{hashStringHex named}")
    (markedBelow top (join "\n" ground))

-- The store for the scope [scope] under the directory [view], of the checkout
-- [top] or with an empty [top] of one directory.
export
storeIn : String -> String -> String -> Store
storeIn top view scope = Store {
  stTop = top,
  stView = view,
  stDir = "\{view}/\{scopeName scope}",
  stScope = scope,
  stMade = Ref False,
}

-- The checkout the directory [dir] is in, and the directory its repository keeps
-- for all its checkouts.  None for a directory in no repository.  [dir] is a whole
-- path: the search goes up through its parents.
export
checkoutOf : String -> <IO> Option (String, String)
checkoutOf dir = checkoutAbove 64 dir

checkoutAbove : Int -> String -> <IO> Option (String, String)
checkoutAbove left dir =
  if left == 0 then
    None
  else match sharedOf dir
    Some shared => Some (dir, shared)
    None =>
      let up = dirOf dir
      if up == dir || up == "." || up == "" then
        None
      else
        checkoutAbove (left - 1) up

-- The directory the checkout at [top] shares with the others of its repository:
-- its `.git` when that is a directory, which makes it the main one.  The `.git`
-- of any other is a file that names the checkout's own directory inside the main
-- one's, where the file `commondir` names the shared one.
sharedOf : String -> <IO> Option String
sharedOf top =
  let dot = "\{top}/.git"
  let named = match statFile dot
    Err _ => None
    Ok (_, True, _, _) => Some dot
    Ok _ =>
      map
        (own =>
          let dir = within top own
          match readFile "\{dir}/commondir"
            Ok common => within dir (trim common)
            Err _ => dir)
        (andThen (toOption (readFile dot)) (text =>
          stripPrefix "gitdir: " (trim text)))
  andThen named (dir => if isDirectory dir then Some dir else None)

within : String -> String -> <IO> String
within base path =
  canonicalOrSelf (if startsWith "/" path then path else "\{base}/\{path}")

isDirectory : String -> <IO> Bool
isDirectory path = match statFile path
  Ok (_, isDir, _, _) => isDir
  Err _ => False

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
entryFile store path = "\{store.stDir}/\{entryName store.stTop path}"

-- The name of the entry of [path] in a store of the checkout [top].
entryName : String -> String -> String
entryName top path =
  "\{hashStringHex (optionOr path (markedBelow top path))}\{entrySuffix}"

-- What the store holds of the file [path], whose text has the digest [text].
export
loadEntry : Store -> String -> String -> <IO> Option (Held, Extra)
loadEntry store path text = match readFileBytes (entryFile store path)
  Err _ => None
  Ok bytes =>
    decodeEntry
      store.stTop
      store.stScope
      path
      text
      (Bytes.fromArrayAssumeByteDomain bytes)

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
  match encodeEntry store.stTop store.stScope path held extra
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

-- Tidy the store after a build over the files [paths].  A store of one directory
-- keeps the entries of those and nothing else: not the entries of files that are
-- gone, nor what a process that stopped while writing left, nor the directories
-- of other scopes.  A store of every checkout is no one checkout's to empty: its
-- scope is marked as used now, a stage is removed once it is `stageAge` old, and
-- the view keeps the `keptScopes` scopes used last.
export
pruneStore : Store -> List String -> <IO> Unit
pruneStore store paths =
  if store.stTop == "" then
    let wanted = hmNew ()
    each (path => hmSet (entryName "" path) () wanted) paths
    removeFiles store.stDir (name =>
      endsWith entrySuffix name && isNone (hmGet name wanted)
        || endsWith stageSuffix name)
    each (removeScope store.stView) (otherScopes store)
  else
    let stamp = "\{store.stDir}/\{stampFile}"
    bestEffort
      "a store that cannot be made keeps nothing"
      (makeDirAll store.stDir)
    bestEffort "an unmarked scope is the first to go" (writeFile stamp "")
    let old = modifiedAt stamp - stageAge
    removeFiles store.stDir (name =>
      endsWith stageSuffix name && modifiedAt "\{store.stDir}/\{name}" < old)
    let used name = modifiedAt "\{store.stView}/\{name}/\{stampFile}"
    let latest =
      reverse (sortOn fst (map (name => (used name, name)) (otherScopes store)))
    each
      ((_, name) => removeScope store.stView name)
      (drop (keptScopes - 1) latest)

-- The directories of the scopes beside [store]'s in its view.
otherScopes : Store -> <IO> List String
otherScopes store =
  filter
    (name => name /= scopeName store.stScope && isScopeName name)
    (resultOr [] (listDir store.stView))

-- Remove the scope [name] of the view [view].
removeScope : String -> String -> <IO> Unit
removeScope view name =
  let dir = "\{view}/\{name}"
  removeFiles dir (file =>
    endsWith entrySuffix file || endsWith stageSuffix file || file == stampFile)
  bestEffort "a directory with a file of another kind stays" (removeDir dir)

-- When the file [path] was last written, or zero for none.
modifiedAt : String -> <IO> Float
modifiedAt path = match statFile path
  Ok (_, _, _, at) => at
  Err _ => 0.0

-- Whether [name] is one `scopeName` gives: the directories a view holds beside
-- those are not the store's to remove.
isScopeName : String -> Bool
isScopeName name =
  stringLength name == stringLength (scopeName "")
    && all isHexDigit (stringToChars name)

-- Remove from [dir] the files whose names [gone] accepts.
removeFiles : String -> (String -> <IO> Bool) -> <IO> Unit
removeFiles dir gone =
  each
    (name =>
      if gone name then
        bestEffort
          "what stays is read as no entry"
          (removeFile "\{dir}/\{name}"))
    (resultOr [] (listDir dir))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "Bytes"))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "reverse" false) (mem "sortOn" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "join" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "char") ((mem "isHexDigit" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("tools" "index_entry") ((mem "Extra" false) (mem "decodeEntry" false) (mem "encodeEntry" false))))
(DUse false (UseGroup ("tools" "index_maker") ((mem "makerOf" false))))
(DUse false (UseGroup ("tools" "index_wire") ((mem "markedBelow" false))))
(DUse false (UseGroup ("tools" "refindex") ((mem "Held" false))))
(DUse false (UseGroup ("tools" "run_cache") ((mem "binaryIdentity" false))))
(DData Abstract "Store" () ((variant "Store" (ConNamed (field "stTop" (TyCon "String")) (field "stView" (TyCon "String")) (field "stDir" (TyCon "String")) (field "stScope" (TyCon "String")) (field "stMade" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig true "storeFloor" (TyCon "Int"))
(DFunDef false "storeFloor" () (ELit (LInt 32)))
(DTypeSig false "entrySuffix" (TyCon "String"))
(DFunDef false "entrySuffix" () (ELit (LString ".ix")))
(DTypeSig false "stageSuffix" (TyCon "String"))
(DFunDef false "stageSuffix" () (ELit (LString ".new")))
(DTypeSig false "sharedPlace" (TyCon "String"))
(DFunDef false "sharedPlace" () (ELit (LString "medaka-mcp-index")))
(DTypeSig true "keptScopes" (TyCon "Int"))
(DFunDef false "keptScopes" () (ELit (LInt 6)))
(DTypeSig false "stampFile" (TyCon "String"))
(DFunDef false "stampFile" () (ELit (LString "used")))
(DTypeSig false "stageAge" (TyCon "Float"))
(DFunDef false "stageAge" () (ELit (LFloat 600.0)))
(DTypeSig true "openStore" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Store"))))))))
(DFunDef false "openStore" ((PVar "stdlibDir") (PVar "root") (PVar "ground") (PVar "own")) (EBlock (DoLet false false (PVar "override") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_MCP_INDEX_DIR"))) (ELit (LString "")))) (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoLet false false (PVar "place") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_MCP_INDEX"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "override")) (EApp (EVar "Some") (ETuple (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "override"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "real")))) (ELit (LString ""))))) (EIf (EBinOp "<" (EVar "own") (EVar "storeFloor")) (EVar "None") (EMatch (EApp (EVar "checkoutOf") (EVar "real")) (arm (PCon "Some" (PTuple (PVar "top") (PVar "shared"))) () (EApp (EVar "Some") (ETuple (EVar "top") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shared"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "sharedPlace"))) (ELit (LString "")))))) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/.medaka/mcp-index"))))))))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EVar "place")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "top") (PVar "home")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writerOf") (ELit LUnit))) (ELam ((PVar "maker")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "markedBelow") (EVar "top")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (ELam ((PVar "view")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "scopeOf") (EVar "maker")) (EVar "top")) (EVar "ground"))) (ELam ((PVar "scope")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "storeIn") (EVar "top")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "view")))) (ELit (LString "")))) (EVar "scope"))))))))))))))))
(DTypeSig true "scopeOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "scopeOf" ((PVar "maker") (PVar "top") (PVar "ground")) (EApp (EApp (EVar "map") (ELam ((PVar "named")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "maker"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "named")))) (ELit (LString ""))))) (EApp (EApp (EVar "markedBelow") (EVar "top")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "ground")))))
(DTypeSig true "storeIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Store")))))
(DFunDef false "storeIn" ((PVar "top") (PVar "view") (PVar "scope")) (ERecordCreate "Store" ((fa "stTop" (EVar "top")) (fa "stView" (EVar "view")) (fa "stDir" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "view"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "scopeName") (EVar "scope")))) (ELit (LString "")))) (fa "stScope" (EVar "scope")) (fa "stMade" (EApp (EVar "Ref") (EVar "False"))))))
(DTypeSig true "checkoutOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "checkoutOf" ((PVar "dir")) (EApp (EApp (EVar "checkoutAbove") (ELit (LInt 64))) (EVar "dir")))
(DTypeSig false "checkoutAbove" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "checkoutAbove" ((PVar "left") (PVar "dir")) (EIf (EBinOp "==" (EVar "left") (ELit (LInt 0))) (EVar "None") (EMatch (EApp (EVar "sharedOf") (EVar "dir")) (arm (PCon "Some" (PVar "shared")) () (EApp (EVar "Some") (ETuple (EVar "dir") (EVar "shared")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "up") (EApp (EVar "dirOf") (EVar "dir"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "up") (EVar "dir")) (EBinOp "==" (EVar "up") (ELit (LString ".")))) (EBinOp "==" (EVar "up") (ELit (LString "")))) (EVar "None") (EApp (EApp (EVar "checkoutAbove") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "up")))))))))
(DTypeSig false "sharedOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sharedOf" ((PVar "top")) (EBlock (DoLet false false (PVar "dot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "/.git")))) (DoLet false false (PVar "named") (EMatch (EApp (EVar "statFile") (EVar "dot")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PTuple PWild (PCon "True") PWild PWild)) () (EApp (EVar "Some") (EVar "dot"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "map") (ELam ((PVar "own")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "within") (EVar "top")) (EVar "own"))) (DoExpr (EMatch (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/commondir")))) (arm (PCon "Ok" (PVar "common")) () (EApp (EApp (EVar "within") (EVar "dir")) (EApp (EVar "trim") (EVar "common")))) (arm (PCon "Err" PWild) () (EVar "dir"))))))) (EApp (EApp (EVar "andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "dot")))) (ELam ((PVar "text")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "gitdir: "))) (EApp (EVar "trim") (EVar "text"))))))))) (DoExpr (EApp (EApp (EVar "andThen") (EVar "named")) (ELam ((PVar "dir")) (EIf (EApp (EVar "isDirectory") (EVar "dir")) (EApp (EVar "Some") (EVar "dir")) (EVar "None")))))))
(DTypeSig false "within" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "within" ((PVar "base") (PVar "path")) (EApp (EVar "canonicalOrSelf") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EVar "path") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))
(DTypeSig false "isDirectory" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isDirectory" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild PWild)) () (EVar "isDir")) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "scopeName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "scopeName" ((PVar "scope")) (EApp (EVar "hashStringHex") (EVar "scope")))
(DTypeSig false "writerOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "writerOf" (PWild) (EMatch (EApp (EVar "buildFingerprint") (ELit LUnit)) (arm (PLit (LString "")) () (EApp (EVar "binaryIdentity") (ELit LUnit))) (arm (PVar "baked") () (EApp (EVar "Some") (EApp (EVar "makerOf") (EVar "baked"))))))
(DTypeSig false "entryFile" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryFile" ((PVar "store") (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "entryName") (EFieldAccess (EVar "store") "stTop")) (EVar "path")))) (ELit (LString ""))))
(DTypeSig false "entryName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryName" ((PVar "top") (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "markedBelow") (EVar "top")) (EVar "path")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "entrySuffix"))) (ELit (LString ""))))
(DTypeSig true "loadEntry" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Held") (TyCon "Extra"))))))))
(DFunDef false "loadEntry" ((PVar "store") (PVar "path") (PVar "text")) (EMatch (EApp (EVar "readFileBytes") (EApp (EApp (EVar "entryFile") (EVar "store")) (EVar "path"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "bytes")) () (EApp (EApp (EApp (EApp (EApp (EVar "decodeEntry") (EFieldAccess (EVar "store") "stTop")) (EFieldAccess (EVar "store") "stScope")) (EVar "path")) (EVar "text")) (EApp (EVar "Bytes.fromArrayAssumeByteDomain") (EVar "bytes"))))))
(DTypeSig true "saveEntry" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyFun (TyCon "Extra") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "saveEntry" ((PVar "store") (PVar "path") (PVar "held") (PVar "extra")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "store") "stMade"))) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a store that cannot be made keeps nothing, and the next build indexes"))) (EApp (EVar "makeDirAll") (EFieldAccess (EVar "store") "stDir")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "store") "stMade")) (EVar "True")))) (ELit LUnit))) (DoLet false false (PVar "target") (EApp (EApp (EVar "entryFile") (EVar "store")) (EVar "path"))) (DoLet false false (PVar "stage") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "stageSuffix"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "encodeEntry") (EFieldAccess (EVar "store") "stTop")) (EFieldAccess (EVar "store") "stScope")) (EVar "path")) (EVar "held")) (EVar "extra")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "bytes")) () (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "stage")) (EApp (EVar "Bytes.toArray") (EVar "bytes")))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "stage")) (EVar "target"))))) (DoExpr (EMatch (EVar "kept") (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "bestEffort") (ELit (LString "a stage that was never written is not there"))) (EApp (EVar "removeFile") (EVar "stage"))))))))))))
(DTypeSig true "pruneStore" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "pruneStore" ((PVar "store") (PVar "paths")) (EIf (EBinOp "==" (EFieldAccess (EVar "store") "stTop") (ELit (LString ""))) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EApp (EVar "entryName") (ELit (LString ""))) (EVar "path"))) (ELit LUnit)) (EVar "wanted")))) (EVar "paths"))) (DoExpr (EApp (EApp (EVar "removeFiles") (EFieldAccess (EVar "store") "stDir")) (ELam ((PVar "name")) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "endsWith") (EVar "entrySuffix")) (EVar "name")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "wanted")))) (EApp (EApp (EVar "endsWith") (EVar "stageSuffix")) (EVar "name")))))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "removeScope") (EFieldAccess (EVar "store") "stView"))) (EApp (EVar "otherScopes") (EVar "store"))))) (EBlock (DoLet false false (PVar "stamp") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "stampFile"))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a store that cannot be made keeps nothing"))) (EApp (EVar "makeDirAll") (EFieldAccess (EVar "store") "stDir")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "an unmarked scope is the first to go"))) (EApp (EApp (EVar "writeFile") (EVar "stamp")) (ELit (LString ""))))) (DoLet false false (PVar "old") (EBinOp "-" (EApp (EVar "modifiedAt") (EVar "stamp")) (EVar "stageAge"))) (DoExpr (EApp (EApp (EVar "removeFiles") (EFieldAccess (EVar "store") "stDir")) (ELam ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "endsWith") (EVar "stageSuffix")) (EVar "name")) (EBinOp "<" (EApp (EVar "modifiedAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "old")))))) (DoLet false true (PVar "used") (ELam ((PVar "name")) (EApp (EVar "modifiedAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stView"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "stampFile"))) (ELit (LString "")))))) (DoLet false false (PVar "latest") (EApp (EVar "reverse") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "used") (EVar "name")) (EVar "name")))) (EApp (EVar "otherScopes") (EVar "store")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "name"))) (EApp (EApp (EVar "removeScope") (EFieldAccess (EVar "store") "stView")) (EVar "name")))) (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "keptScopes") (ELit (LInt 1)))) (EVar "latest")))))))
(DTypeSig false "otherScopes" (TyFun (TyCon "Store") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "otherScopes" ((PVar "store")) (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "&&" (EBinOp "/=" (EVar "name") (EApp (EVar "scopeName") (EFieldAccess (EVar "store") "stScope"))) (EApp (EVar "isScopeName") (EVar "name"))))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EFieldAccess (EVar "store") "stView")))))
(DTypeSig false "removeScope" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeScope" ((PVar "view") (PVar "name")) (EBlock (DoLet false false (PVar "dir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "view"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "removeFiles") (EVar "dir")) (ELam ((PVar "file")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (EVar "entrySuffix")) (EVar "file")) (EApp (EApp (EVar "endsWith") (EVar "stageSuffix")) (EVar "file"))) (EBinOp "==" (EVar "file") (EVar "stampFile")))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a directory with a file of another kind stays"))) (EApp (EVar "removeDir") (EVar "dir"))))))
(DTypeSig false "modifiedAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "modifiedAt" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "at"))) () (EVar "at")) (arm (PCon "Err" PWild) () (ELit (LFloat 0.0)))))
(DTypeSig false "isScopeName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isScopeName" ((PVar "name")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "stringLength") (EVar "name")) (EApp (EVar "stringLength") (EApp (EVar "scopeName") (ELit (LString ""))))) (EApp (EApp (EVar "all") (EVar "isHexDigit")) (EApp (EVar "stringToChars") (EVar "name")))))
(DTypeSig false "removeFiles" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeFiles" ((PVar "dir") (PVar "gone")) (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EIf (EApp (EVar "gone") (EVar "name")) (EApp (EApp (EVar "bestEffort") (ELit (LString "what stays is read as no entry"))) (EApp (EVar "removeFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (ELit LUnit)))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "dir")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "Bytes"))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "reverse" false) (mem "sortOn" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "join" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "char") ((mem "isHexDigit" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("tools" "index_entry") ((mem "Extra" false) (mem "decodeEntry" false) (mem "encodeEntry" false))))
(DUse false (UseGroup ("tools" "index_maker") ((mem "makerOf" false))))
(DUse false (UseGroup ("tools" "index_wire") ((mem "markedBelow" false))))
(DUse false (UseGroup ("tools" "refindex") ((mem "Held" false))))
(DUse false (UseGroup ("tools" "run_cache") ((mem "binaryIdentity" false))))
(DData Abstract "Store" () ((variant "Store" (ConNamed (field "stTop" (TyCon "String")) (field "stView" (TyCon "String")) (field "stDir" (TyCon "String")) (field "stScope" (TyCon "String")) (field "stMade" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig true "storeFloor" (TyCon "Int"))
(DFunDef false "storeFloor" () (ELit (LInt 32)))
(DTypeSig false "entrySuffix" (TyCon "String"))
(DFunDef false "entrySuffix" () (ELit (LString ".ix")))
(DTypeSig false "stageSuffix" (TyCon "String"))
(DFunDef false "stageSuffix" () (ELit (LString ".new")))
(DTypeSig false "sharedPlace" (TyCon "String"))
(DFunDef false "sharedPlace" () (ELit (LString "medaka-mcp-index")))
(DTypeSig true "keptScopes" (TyCon "Int"))
(DFunDef false "keptScopes" () (ELit (LInt 6)))
(DTypeSig false "stampFile" (TyCon "String"))
(DFunDef false "stampFile" () (ELit (LString "used")))
(DTypeSig false "stageAge" (TyCon "Float"))
(DFunDef false "stageAge" () (ELit (LFloat 600.0)))
(DTypeSig true "openStore" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Store"))))))))
(DFunDef false "openStore" ((PVar "stdlibDir") (PVar "root") (PVar "ground") (PVar "own")) (EBlock (DoLet false false (PVar "override") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_MCP_INDEX_DIR"))) (ELit (LString "")))) (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoLet false false (PVar "place") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_MCP_INDEX"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "override")) (EApp (EVar "Some") (ETuple (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "override"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "real")))) (ELit (LString ""))))) (EIf (EBinOp "<" (EVar "own") (EVar "storeFloor")) (EVar "None") (EMatch (EApp (EVar "checkoutOf") (EVar "real")) (arm (PCon "Some" (PTuple (PVar "top") (PVar "shared"))) () (EApp (EVar "Some") (ETuple (EVar "top") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shared"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "sharedPlace"))) (ELit (LString "")))))) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/.medaka/mcp-index"))))))))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EVar "place")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "top") (PVar "home")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writerOf") (ELit LUnit))) (ELam ((PVar "maker")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "markedBelow") (EVar "top")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (ELam ((PVar "view")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "scopeOf") (EVar "maker")) (EVar "top")) (EVar "ground"))) (ELam ((PVar "scope")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "storeIn") (EVar "top")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "view")))) (ELit (LString "")))) (EVar "scope"))))))))))))))))
(DTypeSig true "scopeOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "scopeOf" ((PVar "maker") (PVar "top") (PVar "ground")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "named")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "maker"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "named")))) (ELit (LString ""))))) (EApp (EApp (EVar "markedBelow") (EVar "top")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "ground")))))
(DTypeSig true "storeIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Store")))))
(DFunDef false "storeIn" ((PVar "top") (PVar "view") (PVar "scope")) (ERecordCreate "Store" ((fa "stTop" (EVar "top")) (fa "stView" (EVar "view")) (fa "stDir" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "view"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "scopeName") (EVar "scope")))) (ELit (LString "")))) (fa "stScope" (EVar "scope")) (fa "stMade" (EApp (EVar "Ref") (EVar "False"))))))
(DTypeSig true "checkoutOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "checkoutOf" ((PVar "dir")) (EApp (EApp (EVar "checkoutAbove") (ELit (LInt 64))) (EVar "dir")))
(DTypeSig false "checkoutAbove" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "checkoutAbove" ((PVar "left") (PVar "dir")) (EIf (EBinOp "==" (EVar "left") (ELit (LInt 0))) (EVar "None") (EMatch (EApp (EVar "sharedOf") (EVar "dir")) (arm (PCon "Some" (PVar "shared")) () (EApp (EVar "Some") (ETuple (EVar "dir") (EVar "shared")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "up") (EApp (EVar "dirOf") (EVar "dir"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "up") (EVar "dir")) (EBinOp "==" (EVar "up") (ELit (LString ".")))) (EBinOp "==" (EVar "up") (ELit (LString "")))) (EVar "None") (EApp (EApp (EVar "checkoutAbove") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "up")))))))))
(DTypeSig false "sharedOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sharedOf" ((PVar "top")) (EBlock (DoLet false false (PVar "dot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "/.git")))) (DoLet false false (PVar "named") (EMatch (EApp (EVar "statFile") (EVar "dot")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PTuple PWild (PCon "True") PWild PWild)) () (EApp (EVar "Some") (EVar "dot"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "own")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "within") (EVar "top")) (EVar "own"))) (DoExpr (EMatch (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/commondir")))) (arm (PCon "Ok" (PVar "common")) () (EApp (EApp (EVar "within") (EVar "dir")) (EApp (EVar "trim") (EVar "common")))) (arm (PCon "Err" PWild) () (EVar "dir"))))))) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "dot")))) (ELam ((PVar "text")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "gitdir: "))) (EApp (EVar "trim") (EVar "text"))))))))) (DoExpr (EApp (EApp (EMethodRef "andThen") (EVar "named")) (ELam ((PVar "dir")) (EIf (EApp (EVar "isDirectory") (EVar "dir")) (EApp (EVar "Some") (EVar "dir")) (EVar "None")))))))
(DTypeSig false "within" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "within" ((PVar "base") (PVar "path")) (EApp (EVar "canonicalOrSelf") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EVar "path") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))
(DTypeSig false "isDirectory" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isDirectory" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild PWild)) () (EVar "isDir")) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "scopeName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "scopeName" ((PVar "scope")) (EApp (EVar "hashStringHex") (EVar "scope")))
(DTypeSig false "writerOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "writerOf" (PWild) (EMatch (EApp (EVar "buildFingerprint") (ELit LUnit)) (arm (PLit (LString "")) () (EApp (EVar "binaryIdentity") (ELit LUnit))) (arm (PVar "baked") () (EApp (EVar "Some") (EApp (EVar "makerOf") (EVar "baked"))))))
(DTypeSig false "entryFile" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryFile" ((PVar "store") (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "entryName") (EFieldAccess (EVar "store") "stTop")) (EVar "path")))) (ELit (LString ""))))
(DTypeSig false "entryName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryName" ((PVar "top") (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "markedBelow") (EVar "top")) (EVar "path")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "entrySuffix"))) (ELit (LString ""))))
(DTypeSig true "loadEntry" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Held") (TyCon "Extra"))))))))
(DFunDef false "loadEntry" ((PVar "store") (PVar "path") (PVar "text")) (EMatch (EApp (EVar "readFileBytes") (EApp (EApp (EVar "entryFile") (EVar "store")) (EVar "path"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "bytes")) () (EApp (EApp (EApp (EApp (EApp (EVar "decodeEntry") (EFieldAccess (EVar "store") "stTop")) (EFieldAccess (EVar "store") "stScope")) (EVar "path")) (EVar "text")) (EApp (EVar "Bytes.fromArrayAssumeByteDomain") (EVar "bytes"))))))
(DTypeSig true "saveEntry" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyFun (TyCon "Extra") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "saveEntry" ((PVar "store") (PVar "path") (PVar "held") (PVar "extra")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "store") "stMade"))) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a store that cannot be made keeps nothing, and the next build indexes"))) (EApp (EVar "makeDirAll") (EFieldAccess (EVar "store") "stDir")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "store") "stMade")) (EVar "True")))) (ELit LUnit))) (DoLet false false (PVar "target") (EApp (EApp (EVar "entryFile") (EVar "store")) (EVar "path"))) (DoLet false false (PVar "stage") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "stageSuffix"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "encodeEntry") (EFieldAccess (EVar "store") "stTop")) (EFieldAccess (EVar "store") "stScope")) (EVar "path")) (EVar "held")) (EVar "extra")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "bytes")) () (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "stage")) (EApp (EVar "Bytes.toArray") (EVar "bytes")))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "stage")) (EVar "target"))))) (DoExpr (EMatch (EVar "kept") (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "bestEffort") (ELit (LString "a stage that was never written is not there"))) (EApp (EVar "removeFile") (EVar "stage"))))))))))))
(DTypeSig true "pruneStore" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "pruneStore" ((PVar "store") (PVar "paths")) (EIf (EBinOp "==" (EFieldAccess (EVar "store") "stTop") (ELit (LString ""))) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EApp (EVar "entryName") (ELit (LString ""))) (EVar "path"))) (ELit LUnit)) (EVar "wanted")))) (EVar "paths"))) (DoExpr (EApp (EApp (EVar "removeFiles") (EFieldAccess (EVar "store") "stDir")) (ELam ((PVar "name")) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "endsWith") (EVar "entrySuffix")) (EVar "name")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "wanted")))) (EApp (EApp (EVar "endsWith") (EVar "stageSuffix")) (EVar "name")))))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "removeScope") (EFieldAccess (EVar "store") "stView"))) (EApp (EVar "otherScopes") (EVar "store"))))) (EBlock (DoLet false false (PVar "stamp") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "stampFile"))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a store that cannot be made keeps nothing"))) (EApp (EVar "makeDirAll") (EFieldAccess (EVar "store") "stDir")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "an unmarked scope is the first to go"))) (EApp (EApp (EVar "writeFile") (EVar "stamp")) (ELit (LString ""))))) (DoLet false false (PVar "old") (EBinOp "-" (EApp (EVar "modifiedAt") (EVar "stamp")) (EVar "stageAge"))) (DoExpr (EApp (EApp (EVar "removeFiles") (EFieldAccess (EVar "store") "stDir")) (ELam ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "endsWith") (EVar "stageSuffix")) (EVar "name")) (EBinOp "<" (EApp (EVar "modifiedAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "old")))))) (DoLet false true (PVar "used") (ELam ((PVar "name")) (EApp (EVar "modifiedAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "stView"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "stampFile"))) (ELit (LString "")))))) (DoLet false false (PVar "latest") (EApp (EVar "reverse") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "used") (EVar "name")) (EVar "name")))) (EApp (EVar "otherScopes") (EVar "store")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "name"))) (EApp (EApp (EVar "removeScope") (EFieldAccess (EVar "store") "stView")) (EVar "name")))) (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "keptScopes") (ELit (LInt 1)))) (EVar "latest")))))))
(DTypeSig false "otherScopes" (TyFun (TyCon "Store") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "otherScopes" ((PVar "store")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "&&" (EBinOp "/=" (EVar "name") (EApp (EVar "scopeName") (EFieldAccess (EVar "store") "stScope"))) (EApp (EVar "isScopeName") (EVar "name"))))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EFieldAccess (EVar "store") "stView")))))
(DTypeSig false "removeScope" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeScope" ((PVar "view") (PVar "name")) (EBlock (DoLet false false (PVar "dir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "view"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "removeFiles") (EVar "dir")) (ELam ((PVar "file")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (EVar "entrySuffix")) (EVar "file")) (EApp (EApp (EVar "endsWith") (EVar "stageSuffix")) (EVar "file"))) (EBinOp "==" (EVar "file") (EVar "stampFile")))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a directory with a file of another kind stays"))) (EApp (EVar "removeDir") (EVar "dir"))))))
(DTypeSig false "modifiedAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "modifiedAt" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "at"))) () (EVar "at")) (arm (PCon "Err" PWild) () (ELit (LFloat 0.0)))))
(DTypeSig false "isScopeName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isScopeName" ((PVar "name")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "stringLength") (EVar "name")) (EApp (EVar "stringLength") (EApp (EVar "scopeName") (ELit (LString ""))))) (EApp (EApp (EDictApp "all") (EVar "isHexDigit")) (EApp (EVar "stringToChars") (EVar "name")))))
(DTypeSig false "removeFiles" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeFiles" ((PVar "dir") (PVar "gone")) (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EIf (EApp (EVar "gone") (EVar "name")) (EApp (EApp (EVar "bestEffort") (ELit (LString "what stays is read as no entry"))) (EApp (EVar "removeFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (ELit LUnit)))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "dir")))))
