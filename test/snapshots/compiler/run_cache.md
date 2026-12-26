# META
source_lines=218
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/run_cache.mdk — the object `run` prepared for a program, kept
-- on disk for the next run of the same program.
--
-- A `run` on the VM whose key equals an earlier run's executes the object that
-- run prepared: its modules are loaded, to be digested, and nothing is checked
-- or lowered (docs/design/INTERPRETER-DESIGN.md, D5). The key is `runCacheKey` over every
-- input the object and the warnings printed before the program starts are a
-- function of; the caller lists them, this module only frames and hashes.
--
-- An entry is two files under `<cache root>/run`: `<key>.bco`, the object's
-- bytes, and `<key>.run`, one header line, a line with the entry index and the
-- SHA-256 of the object, and then the warnings. The header line holds the
-- SHA-256 of all that follows it, so a file cut short by a concurrent writer or
-- a full disk, or changed where it lay, reads as no entry. Each file is staged
-- and renamed into place, the object first.
--
-- Every failure here leaves the run to prepare its program as if there were no
-- cache: an unset `HOME`, an unwritable directory, a damaged entry.

import bytes as B
import hex as Hex
import crypto.sha256_fast as Sha256Fast
import fs.{makeDirAll}
import list.{sortBy, take, unique}
import path as Path
import string.{endsWith, join, split, splitOnce}
import int as Int
import support.content_digest.{sha256Hex}
import support.path.{cacheRootOf, canonicalOrSelf, dirOf}
import support.util.{envOr}

-- What a run keeps of the program it prepared: the index of its entry
-- function, the warnings it printed before the program started, and the
-- object's bytes.
public export data CachedRun = CachedRun {
  entry : Int,
  warnings : String,
  object : B.Bytes,
}

-- The key of a run whose inputs are [fields], in a fixed order.
export
runCacheKey : List String -> String
runCacheKey fields = sha256Hex (framedFields (formatTag :: fields))

-- [fields] as one text, each framed by its length: no two lists share a text
-- by one field running into the next, so a list is itself a field.
export
framedFields : List String -> String
framedFields fields = join "" (map framed fields)

framed : String -> String
framed field = "\{intToString (stringLength field)}:\{field}"

-- Where the run cache lives: `run` under the medaka cache directory
-- (`support/path.cacheRootOf`), or None when `MEDAKA_NO_RUN_CACHE` is set to a
-- non-empty value or no cache directory applies.
export
runCacheDir : Unit -> <IO> Option String
runCacheDir _ =
  if envOr "MEDAKA_NO_RUN_CACHE" "" /= "" then
    None
  else
    map
      (root => Path.join root "run")
      (cacheRootOf
        (getEnv "MEDAKA_CACHE_DIR")
        (getEnv "XDG_CACHE_HOME")
        (getEnv "HOME"))

-- What every run and build on this machine reads, whatever program it is for,
-- each with what a warning calls it and the spellings of its path: the running
-- binary, the library and the runtime's sources under the install's root
-- (`MEDAKA_ROOT`, else the binary's directory), and the cache directory.  A
-- place has its canonical path as a second spelling, which is the one the
-- runtime judges a write by.
export
machinePlaces : Unit -> <IO> List (String, List String)
machinePlaces _ =
  let exe = executablePath ()
  let root = envOr "MEDAKA_ROOT" (dirOf exe)
  let spelt path = unique [path, canonicalOrSelf path]
  let kept =
    cacheRootOf
      (getEnv "MEDAKA_CACHE_DIR")
      (getEnv "XDG_CACHE_HOME")
      (getEnv "HOME")
  let cache = match kept
    Some dir => [("medaka's cache directory", spelt dir)]
    None => []
  [
      ("the compiler", spelt exe),
      ("the standard library", spelt (Path.join root "stdlib")),
      ("the runtime's sources", spelt (Path.join root "runtime")),
    ]
    ++ cache

-- The running binary as a key names it: the sources it was built from and its
-- file's path, size and modification time, so a rebuilt or replaced binary
-- reads none of the entries its predecessor wrote. None when the file cannot be
-- examined.
export
binaryIdentity : Unit -> <IO> Option String
binaryIdentity _ =
  let exe = executablePath ()
  match statFile exe
    Err _ => None
    Ok (size, _, _, mtime) =>
      Some
        "\{buildFingerprint ()} \{exe} \{intToString size} \{intToString (floatToInt mtime)}"

objectPath : String -> String -> String
objectPath dir key = Path.join dir "\{key}.bco"

headerPath : String -> String -> String
headerPath dir key = Path.join dir "\{key}.run"

headerSuffix : String
headerSuffix = ".run"

formatTag : String
formatTag = "medaka-run-2"

digestOf : B.Bytes -> String
digestOf object = Hex.encode (Sha256Fast.digest object)

-- The entry [dir] holds under [key], or None when it holds none that is whole.
export
readCachedRun : String -> String -> <IO> Option CachedRun
readCachedRun dir key = do
  text <- okOrNone (readFile (headerPath dir key))
  (entry, digest, warnings) <- parseHeader text
  raw <- okOrNone (readFileBytes (objectPath dir key))
  let object = B.fromArrayAssumeByteDomain raw
  if digestOf object == digest then
    Some CachedRun { entry = entry, warnings = warnings, object = object }
  else
    None

okOrNone : Result e a -> Option a
okOrNone (Ok value) = Some value
okOrNone (Err _) = None

-- The entry index, object digest and warnings of a header file's [text], or
-- None when the text is not a whole header file.
parseHeader : String -> Option (Int, String, String)
parseHeader text = do
  (header, body) <- splitOnce "\n" text
  (facts, warnings) <- splitOnce "\n" body
  match split " " facts
    [entryText, digest] if header == headerLine body => do
      entry <- Int.parse entryText
      if entry >= 0 then Some (entry, digest, warnings) else None
    _ => None

-- The first line of a header file whose other lines are [body].
headerLine : String -> String
headerLine body = "\{formatTag} \{sha256Hex body}"

renderHeader : CachedRun -> String
renderHeader run =
  let body = "\{intToString run.entry} \{digestOf run.object}\n\{run.warnings}"
  "\{headerLine body}\n\{body}"

-- Keeps [run] in [dir] under [key], then trims the directory to `entryLimit`
-- entries. A failure is dropped: the next run of the program prepares it again.
export
writeCachedRun : String -> String -> CachedRun -> <IO> Unit
writeCachedRun dir key run =
  let written = do
    _ <- mapErr display (makeDirAll dir)
    _ <- stagedBytes (objectPath dir key) (B.toArray run.object)
    staged (headerPath dir key) (renderHeader run)
  match written
    Ok _ => trimEntries entryLimit dir
    Err _ => ()

staged : String -> String -> <IO> Result String Unit
staged target text = do
  let stage = "\{target}.new"
  _ <- writeFile stage text
  rename stage target

stagedBytes : String -> Array Int -> <IO> Result String Unit
stagedBytes target bytes = do
  let stage = "\{target}.new"
  _ <- writeFileBytes stage bytes
  rename stage target

-- How many entries the directory keeps. A trim that finds more removes the
-- oldest down to half of this, so it runs once per that many new programs.
entryLimit : Int
entryLimit = 512

-- Removes the oldest entries of [dir] when it holds more than [limit], leaving
-- half of [limit]. An entry is as old as its header file.
trimEntries : Int -> String -> <IO> Unit
trimEntries limit dir = match listDir dir
  Err _ => ()
  Ok names =>
    let headers = filter (endsWith headerSuffix) names
    if length headers > limit then
      let dated = map (name => (headerAge (Path.join dir name), name)) headers
      let byAge = sortBy (a b => compare (fst a) (fst b)) dated
      removeEntries dir (map snd (take (length headers - limit / 2) byAge))

removeEntries : String -> List String -> <IO> Unit
removeEntries _ [] = ()
removeEntries dir (name :: rest) =
  let key = stringSlice 0 (stringLength name - stringLength headerSuffix) name
  bestEffort "another run may have trimmed it" (removeFile (headerPath dir key))
  bestEffort "another run may have trimmed it" (removeFile (objectPath dir key))
  removeEntries dir rest

headerAge : String -> <IO> Float
headerAge file = match statFile file
  Ok (_, _, _, mtime) => mtime
  Err _ => 0.0
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256Fast"))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("list") ((mem "sortBy" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseAlias ("path") "Path"))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "join" false) (mem "split" false) (mem "splitOnce" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "path") ((mem "cacheRootOf" false) (mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DData Public "CachedRun" () ((variant "CachedRun" (ConNamed (field "entry" (TyCon "Int")) (field "warnings" (TyCon "String")) (field "object" (TyCon "B.Bytes"))))) ())
(DTypeSig true "runCacheKey" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "runCacheKey" ((PVar "fields")) (EApp (EVar "sha256Hex") (EApp (EVar "framedFields") (EBinOp "::" (EVar "formatTag") (EVar "fields")))))
(DTypeSig true "framedFields" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "framedFields" ((PVar "fields")) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "framed")) (EVar "fields"))))
(DTypeSig false "framed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "framed" ((PVar "field")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "field"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "field"))) (ELit (LString ""))))
(DTypeSig true "runCacheDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "runCacheDir" (PWild) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_RUN_CACHE"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "map") (ELam ((PVar "root")) (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "run"))))) (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME")))))))
(DTypeSig true "machinePlaces" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "machinePlaces" (PWild) (EBlock (DoLet false false (PVar "exe") (EApp (EVar "executablePath") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "dirOf") (EVar "exe")))) (DoLet false true (PVar "spelt") (ELam ((PVar "path")) (EApp (EVar "unique") (EListLit (EVar "path") (EApp (EVar "canonicalOrSelf") (EVar "path")))))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME"))))) (DoLet false false (PVar "cache") (EMatch (EVar "kept") (arm (PCon "Some" (PVar "dir")) () (EListLit (ETuple (ELit (LString "medaka's cache directory")) (EApp (EVar "spelt") (EVar "dir"))))) (arm (PCon "None") () (EListLit)))) (DoExpr (EBinOp "++" (EListLit (ETuple (ELit (LString "the compiler")) (EApp (EVar "spelt") (EVar "exe"))) (ETuple (ELit (LString "the standard library")) (EApp (EVar "spelt") (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "stdlib"))))) (ETuple (ELit (LString "the runtime's sources")) (EApp (EVar "spelt") (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "runtime")))))) (EVar "cache")))))
(DTypeSig true "binaryIdentity" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "binaryIdentity" (PWild) (EBlock (DoLet false false (PVar "exe") (EApp (EVar "executablePath") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "statFile") (EVar "exe")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PTuple (PVar "size") PWild PWild (PVar "mtime"))) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "exe"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "size")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "floatToInt") (EVar "mtime"))))) (ELit (LString "")))))))))
(DTypeSig false "objectPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "objectPath" ((PVar "dir") (PVar "key")) (EApp (EApp (EVar "Path.join") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".bco")))))
(DTypeSig false "headerPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "headerPath" ((PVar "dir") (PVar "key")) (EApp (EApp (EVar "Path.join") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".run")))))
(DTypeSig false "headerSuffix" (TyCon "String"))
(DFunDef false "headerSuffix" () (ELit (LString ".run")))
(DTypeSig false "formatTag" (TyCon "String"))
(DFunDef false "formatTag" () (ELit (LString "medaka-run-2")))
(DTypeSig false "digestOf" (TyFun (TyCon "B.Bytes") (TyCon "String")))
(DFunDef false "digestOf" ((PVar "object")) (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EVar "object"))))
(DTypeSig true "readCachedRun" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "CachedRun"))))))
(DFunDef false "readCachedRun" ((PVar "dir") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "okOrNone") (EApp (EVar "readFile") (EApp (EApp (EVar "headerPath") (EVar "dir")) (EVar "key"))))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseHeader") (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "entry") (PVar "digest") (PVar "warnings")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "okOrNone") (EApp (EVar "readFileBytes") (EApp (EApp (EVar "objectPath") (EVar "dir")) (EVar "key"))))) (ELam ((PVar "raw")) (ELet false (PVar "object") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "raw")) (EIf (EBinOp "==" (EApp (EVar "digestOf") (EVar "object")) (EVar "digest")) (EApp (EVar "Some") (ERecordCreate "CachedRun" ((fa "entry" (EVar "entry")) (fa "warnings" (EVar "warnings")) (fa "object" (EVar "object"))))) (EVar "None"))))))))))))
(DTypeSig false "okOrNone" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "okOrNone" ((PCon "Ok" (PVar "value"))) (EApp (EVar "Some") (EVar "value")))
(DFunDef false "okOrNone" ((PCon "Err" PWild)) (EVar "None"))
(DTypeSig false "parseHeader" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))
(DFunDef false "parseHeader" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "\n"))) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "header") (PVar "body")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "\n"))) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "facts") (PVar "warnings")) () (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "facts")) (arm (PList (PVar "entryText") (PVar "digest")) ((GBool (EBinOp "==" (EVar "header") (EApp (EVar "headerLine") (EVar "body"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EVar "entryText"))) (ELam ((PVar "entry")) (EIf (EBinOp ">=" (EVar "entry") (ELit (LInt 0))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "digest") (EVar "warnings"))) (EVar "None"))))) (arm PWild () (EVar "None"))))))))))))
(DTypeSig false "headerLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headerLine" ((PVar "body")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "formatTag"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "sha256Hex") (EVar "body")))) (ELit (LString ""))))
(DTypeSig false "renderHeader" (TyFun (TyCon "CachedRun") (TyCon "String")))
(DFunDef false "renderHeader" ((PVar "run")) (EBlock (DoLet false false (PVar "body") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "run") "entry")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "digestOf") (EFieldAccess (EVar "run") "object")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "warnings"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "headerLine") (EVar "body")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))))
(DTypeSig true "writeCachedRun" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CachedRun") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "writeCachedRun" ((PVar "dir") (PVar "key") (PVar "run")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EVar "dir")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stagedBytes") (EApp (EApp (EVar "objectPath") (EVar "dir")) (EVar "key"))) (EApp (EVar "B.toArray") (EFieldAccess (EVar "run") "object")))) (ELam (PWild) (EApp (EApp (EVar "staged") (EApp (EApp (EVar "headerPath") (EVar "dir")) (EVar "key"))) (EApp (EVar "renderHeader") (EVar "run")))))))) (DoExpr (EMatch (EVar "written") (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "trimEntries") (EVar "entryLimit")) (EVar "dir"))) (arm (PCon "Err" PWild) () (ELit LUnit))))))
(DTypeSig false "staged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "staged" ((PVar "target") (PVar "text")) (ELet false (PVar "stage") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ".new"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "stage")) (EVar "text"))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "stage")) (EVar "target"))))))
(DTypeSig false "stagedBytes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "stagedBytes" ((PVar "target") (PVar "bytes")) (ELet false (PVar "stage") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ".new"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "stage")) (EVar "bytes"))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "stage")) (EVar "target"))))))
(DTypeSig false "entryLimit" (TyCon "Int"))
(DFunDef false "entryLimit" () (ELit (LInt 512)))
(DTypeSig false "trimEntries" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "trimEntries" ((PVar "limit") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "names")) () (EBlock (DoLet false false (PVar "headers") (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (EVar "headerSuffix"))) (EVar "names"))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "length") (EVar "headers")) (EVar "limit")) (EBlock (DoLet false false (PVar "dated") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "headerAge") (EApp (EApp (EVar "Path.join") (EVar "dir")) (EVar "name"))) (EVar "name")))) (EVar "headers"))) (DoLet false false (PVar "byAge") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))))) (EVar "dated"))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "length") (EVar "headers")) (EBinOp "/" (EVar "limit") (ELit (LInt 2))))) (EVar "byAge")))))) (ELit LUnit)))))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntries" (PWild (PList)) (ELit LUnit))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "name")) (EApp (EVar "stringLength") (EVar "headerSuffix")))) (EVar "name"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "another run may have trimmed it"))) (EApp (EVar "removeFile") (EApp (EApp (EVar "headerPath") (EVar "dir")) (EVar "key"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "another run may have trimmed it"))) (EApp (EVar "removeFile") (EApp (EApp (EVar "objectPath") (EVar "dir")) (EVar "key"))))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))
(DTypeSig false "headerAge" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "headerAge" ((PVar "file")) (EMatch (EApp (EVar "statFile") (EVar "file")) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "mtime"))) () (EVar "mtime")) (arm (PCon "Err" PWild) () (ELit (LFloat 0.0)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256Fast"))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("list") ((mem "sortBy" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseAlias ("path") "Path"))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "join" false) (mem "split" false) (mem "splitOnce" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "path") ((mem "cacheRootOf" false) (mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DData Public "CachedRun" () ((variant "CachedRun" (ConNamed (field "entry" (TyCon "Int")) (field "warnings" (TyCon "String")) (field "object" (TyCon "B.Bytes"))))) ())
(DTypeSig true "runCacheKey" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "runCacheKey" ((PVar "fields")) (EApp (EVar "sha256Hex") (EApp (EVar "framedFields") (EBinOp "::" (EVar "formatTag") (EVar "fields")))))
(DTypeSig true "framedFields" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "framedFields" ((PVar "fields")) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "framed")) (EVar "fields"))))
(DTypeSig false "framed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "framed" ((PVar "field")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "field"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "field"))) (ELit (LString ""))))
(DTypeSig true "runCacheDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "runCacheDir" (PWild) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_RUN_CACHE"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EApp (EApp (EMethodRef "map") (ELam ((PVar "root")) (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "run"))))) (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME")))))))
(DTypeSig true "machinePlaces" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "machinePlaces" (PWild) (EBlock (DoLet false false (PVar "exe") (EApp (EVar "executablePath") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "dirOf") (EVar "exe")))) (DoLet false true (PVar "spelt") (ELam ((PVar "path")) (EApp (EVar "unique") (EListLit (EVar "path") (EApp (EVar "canonicalOrSelf") (EVar "path")))))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME"))))) (DoLet false false (PVar "cache") (EMatch (EVar "kept") (arm (PCon "Some" (PVar "dir")) () (EListLit (ETuple (ELit (LString "medaka's cache directory")) (EApp (EVar "spelt") (EVar "dir"))))) (arm (PCon "None") () (EListLit)))) (DoExpr (EBinOp "++" (EListLit (ETuple (ELit (LString "the compiler")) (EApp (EVar "spelt") (EVar "exe"))) (ETuple (ELit (LString "the standard library")) (EApp (EVar "spelt") (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "stdlib"))))) (ETuple (ELit (LString "the runtime's sources")) (EApp (EVar "spelt") (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "runtime")))))) (EVar "cache")))))
(DTypeSig true "binaryIdentity" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "binaryIdentity" (PWild) (EBlock (DoLet false false (PVar "exe") (EApp (EVar "executablePath") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "statFile") (EVar "exe")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PTuple (PVar "size") PWild PWild (PVar "mtime"))) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "exe"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "size")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "floatToInt") (EVar "mtime"))))) (ELit (LString "")))))))))
(DTypeSig false "objectPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "objectPath" ((PVar "dir") (PVar "key")) (EApp (EApp (EVar "Path.join") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".bco")))))
(DTypeSig false "headerPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "headerPath" ((PVar "dir") (PVar "key")) (EApp (EApp (EVar "Path.join") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".run")))))
(DTypeSig false "headerSuffix" (TyCon "String"))
(DFunDef false "headerSuffix" () (ELit (LString ".run")))
(DTypeSig false "formatTag" (TyCon "String"))
(DFunDef false "formatTag" () (ELit (LString "medaka-run-2")))
(DTypeSig false "digestOf" (TyFun (TyCon "B.Bytes") (TyCon "String")))
(DFunDef false "digestOf" ((PVar "object")) (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EVar "object"))))
(DTypeSig true "readCachedRun" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "CachedRun"))))))
(DFunDef false "readCachedRun" ((PVar "dir") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "okOrNone") (EApp (EVar "readFile") (EApp (EApp (EVar "headerPath") (EVar "dir")) (EVar "key"))))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseHeader") (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "entry") (PVar "digest") (PVar "warnings")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "okOrNone") (EApp (EVar "readFileBytes") (EApp (EApp (EVar "objectPath") (EVar "dir")) (EVar "key"))))) (ELam ((PVar "raw")) (ELet false (PVar "object") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "raw")) (EIf (EBinOp "==" (EApp (EVar "digestOf") (EVar "object")) (EVar "digest")) (EApp (EVar "Some") (ERecordCreate "CachedRun" ((fa "entry" (EVar "entry")) (fa "warnings" (EVar "warnings")) (fa "object" (EVar "object"))))) (EVar "None"))))))))))))
(DTypeSig false "okOrNone" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "okOrNone" ((PCon "Ok" (PVar "value"))) (EApp (EVar "Some") (EVar "value")))
(DFunDef false "okOrNone" ((PCon "Err" PWild)) (EVar "None"))
(DTypeSig false "parseHeader" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))
(DFunDef false "parseHeader" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "\n"))) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "header") (PVar "body")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "\n"))) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "facts") (PVar "warnings")) () (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "facts")) (arm (PList (PVar "entryText") (PVar "digest")) ((GBool (EBinOp "==" (EVar "header") (EApp (EVar "headerLine") (EVar "body"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EVar "entryText"))) (ELam ((PVar "entry")) (EIf (EBinOp ">=" (EVar "entry") (ELit (LInt 0))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "digest") (EVar "warnings"))) (EVar "None"))))) (arm PWild () (EVar "None"))))))))))))
(DTypeSig false "headerLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headerLine" ((PVar "body")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "formatTag"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "sha256Hex") (EVar "body")))) (ELit (LString ""))))
(DTypeSig false "renderHeader" (TyFun (TyCon "CachedRun") (TyCon "String")))
(DFunDef false "renderHeader" ((PVar "run")) (EBlock (DoLet false false (PVar "body") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "run") "entry")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "digestOf") (EFieldAccess (EVar "run") "object")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "warnings"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "headerLine") (EVar "body")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))))
(DTypeSig true "writeCachedRun" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CachedRun") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "writeCachedRun" ((PVar "dir") (PVar "key") (PVar "run")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EVar "dir")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stagedBytes") (EApp (EApp (EVar "objectPath") (EVar "dir")) (EVar "key"))) (EApp (EVar "B.toArray") (EFieldAccess (EVar "run") "object")))) (ELam (PWild) (EApp (EApp (EVar "staged") (EApp (EApp (EVar "headerPath") (EVar "dir")) (EVar "key"))) (EApp (EVar "renderHeader") (EVar "run")))))))) (DoExpr (EMatch (EVar "written") (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "trimEntries") (EVar "entryLimit")) (EVar "dir"))) (arm (PCon "Err" PWild) () (ELit LUnit))))))
(DTypeSig false "staged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "staged" ((PVar "target") (PVar "text")) (ELet false (PVar "stage") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ".new"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "stage")) (EVar "text"))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "stage")) (EVar "target"))))))
(DTypeSig false "stagedBytes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "stagedBytes" ((PVar "target") (PVar "bytes")) (ELet false (PVar "stage") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ".new"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "stage")) (EVar "bytes"))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "stage")) (EVar "target"))))))
(DTypeSig false "entryLimit" (TyCon "Int"))
(DFunDef false "entryLimit" () (ELit (LInt 512)))
(DTypeSig false "trimEntries" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "trimEntries" ((PVar "limit") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "names")) () (EBlock (DoLet false false (PVar "headers") (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (EVar "headerSuffix"))) (EVar "names"))) (DoExpr (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "headers")) (EVar "limit")) (EBlock (DoLet false false (PVar "dated") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "headerAge") (EApp (EApp (EVar "Path.join") (EVar "dir")) (EVar "name"))) (EVar "name")))) (EVar "headers"))) (DoLet false false (PVar "byAge") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))))) (EVar "dated"))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "headers")) (EBinOp "/" (EVar "limit") (ELit (LInt 2))))) (EVar "byAge")))))) (ELit LUnit)))))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntries" (PWild (PList)) (ELit LUnit))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "name")) (EApp (EVar "stringLength") (EVar "headerSuffix")))) (EVar "name"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "another run may have trimmed it"))) (EApp (EVar "removeFile") (EApp (EApp (EVar "headerPath") (EVar "dir")) (EVar "key"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "another run may have trimmed it"))) (EApp (EVar "removeFile") (EApp (EApp (EVar "objectPath") (EVar "dir")) (EVar "key"))))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))
(DTypeSig false "headerAge" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "headerAge" ((PVar "file")) (EMatch (EApp (EVar "statFile") (EVar "file")) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "mtime"))) () (EVar "mtime")) (arm (PCon "Err" PWild) () (ELit (LFloat 0.0)))))
