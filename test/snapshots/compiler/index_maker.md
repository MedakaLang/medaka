# META
source_lines=239
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/index_maker.mdk — which compiler made an entry of the symbol index.
--
-- What a build keeps of a file is made by the code of `tools/agent_symbols.mdk` and
-- of every module it imports, however far.  Two compilers whose sources agree on
-- those files make the same entry of the same text, so the store names the maker
-- of an entry by a digest of them (`tools/index_store.mdk`), and a compiler built
-- again after an edit elsewhere reads what the one before it wrote.
--
-- A binary says one thing of its sources, the fingerprint of all of them
-- (`buildFingerprint`).  So the digest is taken from the sources on disk, and only
-- when they are the binary's: read once, they hash to its fingerprint, and the
-- digest is of the same texts.  It is recorded beside the sources then, since a
-- compiler mostly starts after its sources have been edited again.  A compiler
-- that has neither names itself by the fingerprint of all its sources.

import driver.source_stamp.{isSource, maxDepth}
import fs.{makeDirAll}
import hash_map.{
  HashMap, entries as hmEntries, get as hmGet, insertInPlace as hmSet,
  new as hmNew
}
import list.{sort}
import string.{
  endsWith, join, lines, split, startsWith, stripPrefix, takeWhile, trim
}
import support.content_digest.{sha256Hex}
import support.path.{dirOf, joinPath}
import support.util.{envOr}

-- The module whose imports say what an entry is made by, and the two every
-- module is compiled with.
madeBy : List String
madeBy =
  ["compiler/tools/agent_symbols.mdk", "stdlib/core.mdk", "stdlib/runtime.mdk"]

-- Where an import is looked for, as `test/lib/emitter_fingerprint.sh` has them.
searchRoots : List String
searchRoots = ["compiler", "stdlib"]

-- The tree a compiler's sources are in.
sourceRoot : Unit -> <IO> String
sourceRoot _ = envOr "MEDAKA_ROOT" (dirOf (executablePath ()))

-- What says which compiler wrote an entry, for a compiler that says [baked] of its
-- sources.
export
makerOf : String -> <IO> String
makerOf baked = makerIn baked (sourceRoot ())

-- `makerOf` for the sources under [root].
export
makerIn : String -> String -> <IO> String
makerIn baked root = match recorded root baked
  Some digest => "index \{digest}"
  None => match digestFromSources baked root
    Some digest =>
      record root baked digest
      "index \{digest}"
    None => "sources \{baked}"

-- Record the digest of this compiler's index code while its sources are the ones
-- on disk.  Every start of a compiler that found them so calls this, so the
-- record is there when a server starts after the next edit.  Where no record can
-- be kept none is made: every start would read the sources for nothing.
export
noteMaker : String -> <IO> Unit
noteMaker baked =
  if baked /= "" then
    let root = sourceRoot ()
    if isNone (recorded root baked) && canRecord root then
      each (record root baked) (toList (digestFromSources baked root))

recordPath : String -> String
recordPath root = joinPath (joinPath root ".medaka") "index-maker"

-- The digest recorded under [root] for the compiler that says [baked].
recorded : String -> String -> <IO> Option String
recorded root baked = match readFile (recordPath root)
  Err _ => None
  Ok text => match split " " text
    ["v1", fingerprint, digest, "\n"] if fingerprint == baked
      && stringLength digest == 64 => Some digest
    _ => None

stagePath : String -> <IO> String
stagePath root = "\{recordPath root}.\{intToString (processIdRaw ())}.new"

-- Whether a record can be written under [root]: its stage can.
canRecord : String -> <IO> Bool
canRecord root =
  bestEffort
    "a directory that cannot be made fails the write below"
    (makeDirAll (dirOf (recordPath root)))
  isOk (writeFile (stagePath root) "")

-- The record is staged under a name of this process and renamed into place, so
-- that no reader meets half of one.
record : String -> String -> String -> <IO> Unit
record root baked digest =
  let target = recordPath root
  let stage = stagePath root
  bestEffort
    "a record that cannot be kept leaves the next start to take the digest again"
    (makeDirAll (dirOf target))
  let kept = do
    _ <- writeFile stage "v1 \{baked} \{digest} \n"
    rename stage target
  match kept
    Ok _ => ()
    Err _ =>
      bestEffort
        "a stage that stays is written over by the next"
        (removeFile stage)

-- The digest of the index code under [root], when the sources there are the
-- ones [baked] is the fingerprint of.
digestFromSources : String -> String -> <IO> Option String
digestFromSources baked root = do
  texts <- sourcesUnder root
  if fingerprintOf texts == baked && not (declaresDependencies root) then
    Some (indexDigest texts)
  else
    None

-- A manifest that names other projects adds places an import is looked for,
-- which `closureOf` does not search.
declaresDependencies : String -> <IO> Bool
declaresDependencies root =
  match readFile (joinPath (joinPath root "compiler") "medaka.toml")
    Err _ => False
    Ok text =>
      any (line => startsWith "[dependencies]" (trim line)) (lines text)

-- Every source the fingerprint covers, by its path from [root]: the `.mdk` files
-- under `compiler/` and `stdlib/` that are no test sibling.  None when one cannot
-- be read.
export
sourcesUnder : String -> <IO> Option (List (String, String))
sourcesUnder root =
  let found = Ref (Some [])
  each (dir => gather root 0 dir found) searchRoots
  !found

gather : String ->
  Int ->
  String ->
  Ref (Option (List (String, String))) ->
  <IO> Unit
gather root depth dir found = match listDir (joinPath root dir)
  Err _ => found := None
  Ok names =>
    if depth > maxDepth then
      found := None
    else
      each (name => gatherOne root depth "\{dir}/\{name}" name found) names

gatherOne : String ->
  Int ->
  String ->
  String ->
  Ref (Option (List (String, String))) ->
  <IO> Unit
gatherOne root depth path name found =
  if isSource name then match (readFile (joinPath root path), !found)
    (Ok text, Some rows) => found := Some ((path, text) :: rows)
    _ => found := None
  else if not (endsWith ".mdk" name) && isOk (listDir (joinPath root path)) then
    gather root (depth + 1) path found

-- The fingerprint of [texts], as `test/build_native_medaka.sh` bakes it into a
-- compiler: the SHA-256 of each path on a line and then its text, the paths in
-- byte order.
export
fingerprintOf : List (String, String) -> String
fingerprintOf texts =
  sha256Hex (join "" (map ((path, text) => "\{path}\n\{text}") (sort texts)))

-- The digest of what an entry is made by among [texts]: the path and text of
-- each file `closureOf` reaches.
export
indexDigest : List (String, String) -> String
indexDigest texts =
  let byPath = hmNew ()
  each ((path, text) => hmSet path text byPath) texts
  sha256Hex
    (join
      "\n"
      (map
        (path => "\{path} \{sha256Hex (optionOr "" (hmGet path byPath))}")
        (closureOf byPath)))

-- The files [madeBy] reach by their imports among the sources [byPath], sorted.
-- An import is read off its line, and each module it could name is taken where
-- there is such a file: `import a.b` reads `a.b` when there is one and the name
-- `b` of `a` otherwise, so both are.  More files than a build reads cost a store
-- that is given up too early; fewer would let a compiler read what another code
-- made, and `tools/index_maker_test.mdk` holds this against the loader's own walk.
export
closureOf : HashMap String String -> List String
closureOf byPath =
  let seen = hmNew ()
  each (visit byPath seen) madeBy
  sort (map fst (hmEntries seen))

visit : HashMap String String -> HashMap String Unit -> String -> Unit
visit byPath seen path =
  if isNone (hmGet path seen) then match hmGet path byPath
    None => ()
    Some text =>
      hmSet path () seen
      each (visit byPath seen) (flatMap importedFiles (lines text))

-- The files the line [line] could import, were they there.
importedFiles : String -> List String
importedFiles line =
  let rest = match stripPrefix "export import " line
    Some after => Some after
    None => stripPrefix "import " line
  flatMap
    (after =>
      let named = split "." (takeWhile isModuleChar (trim after))
      let whole = filter (/= "") named
      flatMap
        (segments => map (dir => "\{dir}/\{join "/" segments}.mdk") searchRoots)
        (filter (/= []) [whole, dropLast whole]))
    (toList rest)

isModuleChar : Char -> Bool
isModuleChar c =
  c == '.'
    || c == '_'
    || c >= 'a' && c <= 'z'
    || c >= 'A' && c <= 'Z'
    || c >= '0' && c <= '9'

dropLast : List a -> List a
dropLast [] = []
dropLast [_] = []
dropLast (x :: rest) = x :: dropLast rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "isSource" false) (mem "maxDepth" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "entries" false "hmEntries") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "join" false) (mem "lines" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "takeWhile" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DTypeSig false "madeBy" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "madeBy" () (EListLit (ELit (LString "compiler/tools/agent_symbols.mdk")) (ELit (LString "stdlib/core.mdk")) (ELit (LString "stdlib/runtime.mdk"))))
(DTypeSig false "searchRoots" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "searchRoots" () (EListLit (ELit (LString "compiler")) (ELit (LString "stdlib"))))
(DTypeSig false "sourceRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "sourceRoot" (PWild) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "dirOf") (EApp (EVar "executablePath") (ELit LUnit)))))
(DTypeSig true "makerOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "makerOf" ((PVar "baked")) (EApp (EApp (EVar "makerIn") (EVar "baked")) (EApp (EVar "sourceRoot") (ELit LUnit))))
(DTypeSig true "makerIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "makerIn" ((PVar "baked") (PVar "root")) (EMatch (EApp (EApp (EVar "recorded") (EVar "root")) (EVar "baked")) (arm (PCon "Some" (PVar "digest")) () (EBinOp "++" (EBinOp "++" (ELit (LString "index ")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "digestFromSources") (EVar "baked")) (EVar "root")) (arm (PCon "Some" (PVar "digest")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "record") (EVar "root")) (EVar "baked")) (EVar "digest"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "index ")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "")))))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "sources ")) (EApp (EVar "$core.display") (EVar "baked"))) (ELit (LString ""))))))))
(DTypeSig true "noteMaker" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteMaker" ((PVar "baked")) (EIf (EBinOp "/=" (EVar "baked") (ELit (LString ""))) (EBlock (DoLet false false (PVar "root") (EApp (EVar "sourceRoot") (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "recorded") (EVar "root")) (EVar "baked"))) (EApp (EVar "canRecord") (EVar "root"))) (EApp (EApp (EVar "each") (EApp (EApp (EVar "record") (EVar "root")) (EVar "baked"))) (EApp (EVar "toList") (EApp (EApp (EVar "digestFromSources") (EVar "baked")) (EVar "root")))) (ELit LUnit)))) (ELit LUnit)))
(DTypeSig false "recordPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "recordPath" ((PVar "root")) (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString ".medaka")))) (ELit (LString "index-maker"))))
(DTypeSig false "recorded" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "recorded" ((PVar "root") (PVar "baked")) (EMatch (EApp (EVar "readFile") (EApp (EVar "recordPath") (EVar "root"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "text")) (arm (PList (PLit (LString "v1")) (PVar "fingerprint") (PVar "digest") (PLit (LString "\n"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "fingerprint") (EVar "baked")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "digest")) (ELit (LInt 64)))))) (EApp (EVar "Some") (EVar "digest"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "stagePath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stagePath" ((PVar "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "recordPath") (EVar "root")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString ".new"))))
(DTypeSig false "canRecord" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "canRecord" ((PVar "root")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a directory that cannot be made fails the write below"))) (EApp (EVar "makeDirAll") (EApp (EVar "dirOf") (EApp (EVar "recordPath") (EVar "root")))))) (DoExpr (EApp (EVar "isOk") (EApp (EApp (EVar "writeFile") (EApp (EVar "stagePath") (EVar "root"))) (ELit (LString "")))))))
(DTypeSig false "record" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "record" ((PVar "root") (PVar "baked") (PVar "digest")) (EBlock (DoLet false false (PVar "target") (EApp (EVar "recordPath") (EVar "root"))) (DoLet false false (PVar "stage") (EApp (EVar "stagePath") (EVar "root"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a record that cannot be kept leaves the next start to take the digest again"))) (EApp (EVar "makeDirAll") (EApp (EVar "dirOf") (EVar "target"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "stage")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "v1 ")) (EApp (EVar "$core.display") (EVar "baked"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString " \n"))))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "stage")) (EVar "target"))))) (DoExpr (EMatch (EVar "kept") (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "bestEffort") (ELit (LString "a stage that stays is written over by the next"))) (EApp (EVar "removeFile") (EVar "stage"))))))))
(DTypeSig false "digestFromSources" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "digestFromSources" ((PVar "baked") (PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sourcesUnder") (EVar "root"))) (ELam ((PVar "texts")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "fingerprintOf") (EVar "texts")) (EVar "baked")) (EApp (EVar "not") (EApp (EVar "declaresDependencies") (EVar "root")))) (EApp (EVar "Some") (EApp (EVar "indexDigest") (EVar "texts"))) (EVar "None")))))
(DTypeSig false "declaresDependencies" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "declaresDependencies" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (ELit (LString "medaka.toml")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "any") (ELam ((PVar "line")) (EApp (EApp (EVar "startsWith") (ELit (LString "[dependencies]"))) (EApp (EVar "trim") (EVar "line"))))) (EApp (EVar "lines") (EVar "text"))))))
(DTypeSig true "sourcesUnder" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "sourcesUnder" ((PVar "root")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (EApp (EVar "Some") (EListLit)))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "dir")) (EApp (EApp (EApp (EApp (EVar "gather") (EVar "root")) (ELit (LInt 0))) (EVar "dir")) (EVar "found")))) (EVar "searchRoots"))) (DoExpr (EUnOp "!" (EVar "found")))))
(DTypeSig false "gather" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "gather" ((PVar "root") (PVar "depth") (PVar "dir") (PVar "found")) (EMatch (EApp (EVar "listDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "dir"))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "$setRef") (EVar "found")) (EVar "None"))) (arm (PCon "Ok" (PVar "names")) () (EIf (EBinOp ">" (EVar "depth") (EVar "maxDepth")) (EApp (EApp (EVar "$setRef") (EVar "found")) (EVar "None")) (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "gatherOne") (EVar "root")) (EVar "depth")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "name")) (EVar "found")))) (EVar "names"))))))
(DTypeSig false "gatherOne" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "gatherOne" ((PVar "root") (PVar "depth") (PVar "path") (PVar "name") (PVar "found")) (EIf (EApp (EVar "isSource") (EVar "name")) (EMatch (ETuple (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "path"))) (EUnOp "!" (EVar "found"))) (arm (PTuple (PCon "Ok" (PVar "text")) (PCon "Some" (PVar "rows"))) () (EApp (EApp (EVar "$setRef") (EVar "found")) (EApp (EVar "Some") (EBinOp "::" (ETuple (EVar "path") (EVar "text")) (EVar "rows"))))) (arm PWild () (EApp (EApp (EVar "$setRef") (EVar "found")) (EVar "None")))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name"))) (EApp (EVar "isOk") (EApp (EVar "listDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "path"))))) (EApp (EApp (EApp (EApp (EVar "gather") (EVar "root")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "path")) (EVar "found")) (ELit LUnit))))
(DTypeSig true "fingerprintOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))
(DFunDef false "fingerprintOf" ((PVar "texts")) (EApp (EVar "sha256Hex") (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "text"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))) (EApp (EVar "sort") (EVar "texts"))))))
(DTypeSig true "indexDigest" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))
(DFunDef false "indexDigest" ((PVar "texts")) (EBlock (DoLet false false (PVar "byPath") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "path") (PVar "text"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "text")) (EVar "byPath")))) (EVar "texts"))) (DoExpr (EApp (EVar "sha256Hex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "sha256Hex") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byPath")))))) (ELit (LString ""))))) (EApp (EVar "closureOf") (EVar "byPath"))))))))
(DTypeSig true "closureOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "closureOf" ((PVar "byPath")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "visit") (EVar "byPath")) (EVar "seen"))) (EVar "madeBy"))) (DoExpr (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "hmEntries") (EVar "seen")))))))
(DTypeSig false "visit" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "visit" ((PVar "byPath") (PVar "seen") (PVar "path")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "seen"))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byPath")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "text")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "visit") (EVar "byPath")) (EVar "seen"))) (EApp (EApp (EVar "flatMap") (EVar "importedFiles")) (EApp (EVar "lines") (EVar "text")))))))) (ELit LUnit)))
(DTypeSig false "importedFiles" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importedFiles" ((PVar "line")) (EBlock (DoLet false false (PVar "rest") (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "export import "))) (EVar "line")) (arm (PCon "Some" (PVar "after")) () (EApp (EVar "Some") (EVar "after"))) (arm (PCon "None") () (EApp (EApp (EVar "stripPrefix") (ELit (LString "import "))) (EVar "line"))))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "after")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "split") (ELit (LString "."))) (EApp (EApp (EVar "takeWhile") (EVar "isModuleChar")) (EApp (EVar "trim") (EVar "after"))))) (DoLet false false (PVar "whole") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EVar "named"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "segments")) (EApp (EApp (EVar "map") (ELam ((PVar "dir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "segments")))) (ELit (LString ".mdk"))))) (EVar "searchRoots")))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EListLit)))) (EListLit (EVar "whole") (EApp (EVar "dropLast") (EVar "whole"))))))))) (EApp (EVar "toList") (EVar "rest"))))))
(DTypeSig false "isModuleChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isModuleChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "."))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))))
(DTypeSig false "dropLast" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "dropLast" ((PList)) (EListLit))
(DFunDef false "dropLast" ((PList PWild)) (EListLit))
(DFunDef false "dropLast" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "dropLast") (EVar "rest"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "isSource" false) (mem "maxDepth" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "entries" false "hmEntries") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "join" false) (mem "lines" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "takeWhile" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DTypeSig false "madeBy" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "madeBy" () (EListLit (ELit (LString "compiler/tools/agent_symbols.mdk")) (ELit (LString "stdlib/core.mdk")) (ELit (LString "stdlib/runtime.mdk"))))
(DTypeSig false "searchRoots" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "searchRoots" () (EListLit (ELit (LString "compiler")) (ELit (LString "stdlib"))))
(DTypeSig false "sourceRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "sourceRoot" (PWild) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "dirOf") (EApp (EVar "executablePath") (ELit LUnit)))))
(DTypeSig true "makerOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "makerOf" ((PVar "baked")) (EApp (EApp (EVar "makerIn") (EVar "baked")) (EApp (EVar "sourceRoot") (ELit LUnit))))
(DTypeSig true "makerIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "makerIn" ((PVar "baked") (PVar "root")) (EMatch (EApp (EApp (EVar "recorded") (EVar "root")) (EVar "baked")) (arm (PCon "Some" (PVar "digest")) () (EBinOp "++" (EBinOp "++" (ELit (LString "index ")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "digestFromSources") (EVar "baked")) (EVar "root")) (arm (PCon "Some" (PVar "digest")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "record") (EVar "root")) (EVar "baked")) (EVar "digest"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "index ")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "")))))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "sources ")) (EApp (EVar "$core.display") (EVar "baked"))) (ELit (LString ""))))))))
(DTypeSig true "noteMaker" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteMaker" ((PVar "baked")) (EIf (EBinOp "/=" (EVar "baked") (ELit (LString ""))) (EBlock (DoLet false false (PVar "root") (EApp (EVar "sourceRoot") (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "recorded") (EVar "root")) (EVar "baked"))) (EApp (EVar "canRecord") (EVar "root"))) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "record") (EVar "root")) (EVar "baked"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "digestFromSources") (EVar "baked")) (EVar "root")))) (ELit LUnit)))) (ELit LUnit)))
(DTypeSig false "recordPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "recordPath" ((PVar "root")) (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString ".medaka")))) (ELit (LString "index-maker"))))
(DTypeSig false "recorded" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "recorded" ((PVar "root") (PVar "baked")) (EMatch (EApp (EVar "readFile") (EApp (EVar "recordPath") (EVar "root"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "text")) (arm (PList (PLit (LString "v1")) (PVar "fingerprint") (PVar "digest") (PLit (LString "\n"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "fingerprint") (EVar "baked")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "digest")) (ELit (LInt 64)))))) (EApp (EVar "Some") (EVar "digest"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "stagePath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stagePath" ((PVar "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "recordPath") (EVar "root")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString ".new"))))
(DTypeSig false "canRecord" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "canRecord" ((PVar "root")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a directory that cannot be made fails the write below"))) (EApp (EVar "makeDirAll") (EApp (EVar "dirOf") (EApp (EVar "recordPath") (EVar "root")))))) (DoExpr (EApp (EVar "isOk") (EApp (EApp (EVar "writeFile") (EApp (EVar "stagePath") (EVar "root"))) (ELit (LString "")))))))
(DTypeSig false "record" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "record" ((PVar "root") (PVar "baked") (PVar "digest")) (EBlock (DoLet false false (PVar "target") (EApp (EVar "recordPath") (EVar "root"))) (DoLet false false (PVar "stage") (EApp (EVar "stagePath") (EVar "root"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a record that cannot be kept leaves the next start to take the digest again"))) (EApp (EVar "makeDirAll") (EApp (EVar "dirOf") (EVar "target"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "stage")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "v1 ")) (EApp (EVar "$core.display") (EVar "baked"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString " \n"))))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "stage")) (EVar "target"))))) (DoExpr (EMatch (EVar "kept") (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "bestEffort") (ELit (LString "a stage that stays is written over by the next"))) (EApp (EVar "removeFile") (EVar "stage"))))))))
(DTypeSig false "digestFromSources" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "digestFromSources" ((PVar "baked") (PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sourcesUnder") (EVar "root"))) (ELam ((PVar "texts")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "fingerprintOf") (EVar "texts")) (EVar "baked")) (EApp (EVar "not") (EApp (EVar "declaresDependencies") (EVar "root")))) (EApp (EVar "Some") (EApp (EVar "indexDigest") (EVar "texts"))) (EVar "None")))))
(DTypeSig false "declaresDependencies" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "declaresDependencies" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (ELit (LString "medaka.toml")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "line")) (EApp (EApp (EVar "startsWith") (ELit (LString "[dependencies]"))) (EApp (EVar "trim") (EVar "line"))))) (EApp (EVar "lines") (EVar "text"))))))
(DTypeSig true "sourcesUnder" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "sourcesUnder" ((PVar "root")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (EApp (EVar "Some") (EListLit)))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "dir")) (EApp (EApp (EApp (EApp (EVar "gather") (EVar "root")) (ELit (LInt 0))) (EVar "dir")) (EVar "found")))) (EVar "searchRoots"))) (DoExpr (EUnOp "!" (EVar "found")))))
(DTypeSig false "gather" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "gather" ((PVar "root") (PVar "depth") (PVar "dir") (PVar "found")) (EMatch (EApp (EVar "listDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "dir"))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "$setRef") (EVar "found")) (EVar "None"))) (arm (PCon "Ok" (PVar "names")) () (EIf (EBinOp ">" (EVar "depth") (EVar "maxDepth")) (EApp (EApp (EVar "$setRef") (EVar "found")) (EVar "None")) (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "gatherOne") (EVar "root")) (EVar "depth")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "name")) (EVar "found")))) (EVar "names"))))))
(DTypeSig false "gatherOne" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "gatherOne" ((PVar "root") (PVar "depth") (PVar "path") (PVar "name") (PVar "found")) (EIf (EApp (EVar "isSource") (EVar "name")) (EMatch (ETuple (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "path"))) (EUnOp "!" (EVar "found"))) (arm (PTuple (PCon "Ok" (PVar "text")) (PCon "Some" (PVar "rows"))) () (EApp (EApp (EVar "$setRef") (EVar "found")) (EApp (EVar "Some") (EBinOp "::" (ETuple (EVar "path") (EVar "text")) (EVar "rows"))))) (arm PWild () (EApp (EApp (EVar "$setRef") (EVar "found")) (EVar "None")))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name"))) (EApp (EVar "isOk") (EApp (EVar "listDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "path"))))) (EApp (EApp (EApp (EApp (EVar "gather") (EVar "root")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "path")) (EVar "found")) (ELit LUnit))))
(DTypeSig true "fingerprintOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))
(DFunDef false "fingerprintOf" ((PVar "texts")) (EApp (EVar "sha256Hex") (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "text"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))) (EApp (EVar "sort") (EVar "texts"))))))
(DTypeSig true "indexDigest" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))
(DFunDef false "indexDigest" ((PVar "texts")) (EBlock (DoLet false false (PVar "byPath") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "path") (PVar "text"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "text")) (EVar "byPath")))) (EVar "texts"))) (DoExpr (EApp (EVar "sha256Hex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "sha256Hex") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byPath")))))) (ELit (LString ""))))) (EApp (EVar "closureOf") (EVar "byPath"))))))))
(DTypeSig true "closureOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "closureOf" ((PVar "byPath")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "visit") (EVar "byPath")) (EVar "seen"))) (EVar "madeBy"))) (DoExpr (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "hmEntries") (EVar "seen")))))))
(DTypeSig false "visit" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "visit" ((PVar "byPath") (PVar "seen") (PVar "path")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "seen"))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byPath")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "text")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "visit") (EVar "byPath")) (EVar "seen"))) (EApp (EApp (EDictApp "flatMap") (EVar "importedFiles")) (EApp (EVar "lines") (EVar "text")))))))) (ELit LUnit)))
(DTypeSig false "importedFiles" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importedFiles" ((PVar "line")) (EBlock (DoLet false false (PVar "rest") (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "export import "))) (EVar "line")) (arm (PCon "Some" (PVar "after")) () (EApp (EVar "Some") (EVar "after"))) (arm (PCon "None") () (EApp (EApp (EVar "stripPrefix") (ELit (LString "import "))) (EVar "line"))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "after")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "split") (ELit (LString "."))) (EApp (EApp (EVar "takeWhile") (EVar "isModuleChar")) (EApp (EVar "trim") (EVar "after"))))) (DoLet false false (PVar "whole") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EVar "named"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "segments")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "dir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "segments")))) (ELit (LString ".mdk"))))) (EVar "searchRoots")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EListLit)))) (EListLit (EVar "whole") (EApp (EVar "dropLast") (EVar "whole"))))))))) (EApp (EMethodRef "toList") (EVar "rest"))))))
(DTypeSig false "isModuleChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isModuleChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "."))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))))
(DTypeSig false "dropLast" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "dropLast" ((PList)) (EListLit))
(DFunDef false "dropLast" ((PList PWild)) (EListLit))
(DFunDef false "dropLast" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "dropLast") (EVar "rest"))))
