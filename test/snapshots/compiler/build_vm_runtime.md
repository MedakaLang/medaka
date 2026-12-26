# META
source_lines=241
stages=DESUGAR,MARK
# SOURCE
import support.path.{hostText, joinPath, chopExt}
import io.{runCommandOk}
import driver.cc_version.{ccVersionText}
import crypto.sha256_fast as Sha256Fast
import bytes.{encodeUtf8, fromArray}
import hex as Hex
import list.{sort}
import string.{endsWith, lines, trimAscii}
import temp.{createFileIn}

sourceFiles : String -> <IO> Result String (List String)
sourceFiles directory = do
  files <- mapErr hostText (listDir directory)
  let sources = sort (filter (endsWith ".c") files)
  if isEmpty sources then Err "VM runtime has no C sources" else Ok sources

inputText : String -> List String -> <IO> Result String String
inputText _ [] = Ok ""
inputText directory (name :: rest) = do
  content <- mapErr hostText (readFile (joinPath directory name))
  tail <- inputText directory rest
  Ok "\{name}:\{display (stringLength content)}:\{content}\{tail}"

-- The hex SHA-256 of `prefix` followed by each named file of `directory`,
-- framed by name and length.
inputDigest : String -> String -> List String -> <IO> Result String String
inputDigest prefix directory names = do
  sources <- inputText directory names
  Ok (Hex.encode (Sha256Fast.digest (encodeUtf8 (prefix ++ sources))))

-- The hex SHA-256 of a file's bytes.
export
fileDigest : String -> <IO> Result String String
fileDigest path = do
  octets <- readFileBytes path
  match fromArray octets
    Some bytes => Ok (Hex.encode (Sha256Fast.digest bytes))
    None => Err "\{path}: a read byte is outside 0..255"

-- `inputDigest` of the files [names] of the runtime's directory [runtime] and of
-- every header there, any of which one of them may include.
export
runtimeDigest : String -> String -> List String -> <IO> Result String String
runtimeDigest prefix runtime names = do
  files <- mapErr hostText (listDir runtime)
  inputDigest prefix runtime (names ++ sort (filter (endsWith ".h") files))

cacheKey : String -> String -> List String -> <IO> Result String String
cacheKey cc runtime flags = do
  let directory = joinPath runtime "vm"
  files <- mapErr hostText (listDir directory)
  sources <- inputText
    directory
    (sort (filter (name => endsWith ".c" name || endsWith ".h" name) files))
  version <- ccVersionText cc
  runtimeDigest (debug (cc, version, flags) ++ sources) runtime []

objectName : String -> String
objectName source = "vm_" ++ chopExt source ++ ".o"

compileSources : String ->
  String ->
  List String ->
  String ->
  List String ->
  <IO> Result String (List String)
compileSources cc directory flags temporary = go
  where
    go [] = Ok []
    go (source :: rest) = do
      let output = joinPath temporary (objectName source)
      _ <- runCommandOk
        cc
        (flags ++ ["-c", joinPath directory source, "-o", output])
      outputs <- go rest
      Ok (output :: outputs)

archiveMember : String -> Bool
archiveMember name =
  name /= ""
    && name /= "__.SYMDEF"
    && name /= "__.SYMDEF SORTED"
    && name /= "__.SYMDEF_64"
    && name /= "__.SYMDEF_64 SORTED"

archiveValid : String -> List String -> <IO> Bool
archiveValid path sources = archiveHolds path (map objectName sources)

archiveHolds : String -> List String -> <IO> Bool
archiveHolds path members = match runCommandOk "ar" ["t", path]
  Ok (output, _) =>
    sort (filter archiveMember (map trimAscii (lines output))) == sort members
  Err _ => False

publishArchive : String -> String -> String -> <IO> String
publishArchive directory destination archive =
  let publish = do
    _ <- runCommandOk "mkdir" ["-p", directory]
    path <- mapErr display (createFileIn directory)
    let moved = do
      _ <- runCommandOk "cp" [archive, path]
      _ <- runCommandOk "mv" ["-f", path, destination]
      Ok destination
    match moved
      Ok result =>
        recordCached result
        Ok result
      Err reason =>
        bestEffort
          "a failed cache publication leaves only an unused temporary archive"
          (removeFile path)
        Err reason
  resultOr archive publish

-- A hit refreshes the entry's mtime, so the build cache's age sweep keeps it.
reused : String -> <IO> String
reused path =
  bestEffort
    "a stale mtime only lets the entry age out early; the next build repopulates it"
    (touchEach [path, cachedDigestPath path])
  path

-- Whether the object or archive a cache holds at [path] has the bytes it was
-- kept with.  A file is written whole or not at all, so one that was cut short
-- or changed was damaged where it lay; it is still there under its name, and a
-- link reads it as an error that points nowhere near the cache, or as other
-- code.  So its SHA-256 is kept beside it, written once the file is in place,
-- and an entry without one, or that does not hash to it, is no entry: the
-- caller makes it again over the damaged one.  The file is read in this
-- process, so the check needs no tool on the box.
export
cachedWhole : String -> <IO> Bool
cachedWhole path = match readFile (cachedDigestPath path)
  Ok recorded => fileDigest path == Ok (trimAscii recorded)
  Err _ => False

-- Where the digest of the cached file [path] is kept.
export
cachedDigestPath : String -> String
cachedDigestPath path = path ++ ".sha256"

-- Keep the digest of a file just put in a cache; one left without is made
-- again by the next build, so a failure here costs only that.
export
recordCached : String -> <IO> Unit
recordCached path = match fileDigest path
  Ok digest =>
    bestEffort
      "recording the cache entry's digest; without one the next build makes the entry again"
      (writeFile (cachedDigestPath path) (digest ++ "\n"))
  Err _ => ()

-- Sets each file's modification time to now, stopping at the first that refuses.
export
touchEach : List String -> <IO> Result String Unit
touchEach [] = Ok ()
touchEach (path :: rest) = do
  _ <- setModifiedTime path (wallTimeSec ())
  touchEach rest

-- VM objects have their own cache: the ordinary runtime object does not include them.
-- Hash every C source and header, including generated adapters, before reusing an archive.
export
linkVmRuntime : String ->
  String ->
  List String ->
  String ->
  String ->
  <IO> Result String (List String)
linkVmRuntime cc runtime flags cache temporary = do
  let directory = joinPath runtime "vm"
  sources <- sourceFiles directory
  let destination =
    if cache == "" then
      ""
    else match cacheKey cc runtime flags
      Ok key => joinPath cache ("vm-" ++ key ++ ".a")
      Err _ => ""
  if destination /= ""
    && cachedWhole destination
    && archiveValid destination sources then
    Ok [reused destination]
  else do
    objects <- compileSources cc directory flags temporary sources
    let archive = joinPath temporary "vm.a"
    _ <- if fileExists archive then removeFile archive else Ok ()
    match runCommandOk "ar" (["rcs", archive] ++ objects)
      Err _ => Ok objects
      Ok _ => Ok [
        if destination == "" then
          archive
        else
          publishArchive cache destination archive,
      ]

unitKey : String -> String -> String -> List String -> <IO> Result String String
unitKey cc runtime unit flags = do
  version <- ccVersionText cc
  runtimeDigest (debug (cc, version, flags, unit)) runtime ["medaka_\{unit}.c"]

-- One runtime unit (process or stdio) as a single-member archive: only a
-- strong reference to the unit's API extracts the member, and the runtime's
-- weak startup hook then initializes it before Medaka code, so a program that
-- uses neither keeps neither the worker nor its queue.  The member stays native
-- so the system archiver needs no LLVM bitcode plugin.  The archive is cached
-- beside the VM's, keyed on the compiler, its flags, the unit's source and the
-- runtime's headers; a `cache` of "" compiles into `temporary` only, and an archiver
-- failure falls back to the bare object.
export
runtimeUnitArchive : String ->
  String ->
  String ->
  List String ->
  String ->
  String ->
  <IO> Result String String
runtimeUnitArchive cc runtime unit flags cache temporary = do
  let member = "\{unit}.o"
  let destination =
    if cache == "" then
      ""
    else match unitKey cc runtime unit flags
      Ok key => joinPath cache "\{unit}-\{key}.a"
      Err _ => ""
  if destination /= ""
    && cachedWhole destination
    && archiveHolds destination [member] then
    Ok (reused destination)
  else do
    let object = joinPath temporary member
    _ <- runCommandOk
      cc
      (flags ++ ["-c", joinPath runtime "medaka_\{unit}.c", "-o", object])
    let archive = joinPath temporary "\{unit}.a"
    _ <- if fileExists archive then removeFile archive else Ok ()
    match runCommandOk "ar" ["rcs", archive, object]
      Err _ => Ok object
      Ok _ => Ok (if destination == "" then
        archive
      else
        publishArchive cache destination archive)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "joinPath" false) (mem "chopExt" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "cc_version") ((mem "ccVersionText" false))))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256Fast"))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false) (mem "fromArray" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "lines" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("temp") ((mem "createFileIn" false))))
(DTypeSig false "sourceFiles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceFiles" ((PVar "directory")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "listDir") (EVar "directory")))) (ELam ((PVar "files")) (ELet false (PVar "sources") (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".c")))) (EVar "files"))) (EIf (EApp (EVar "isEmpty") (EVar "sources")) (EApp (EVar "Err") (ELit (LString "VM runtime has no C sources"))) (EApp (EVar "Ok") (EVar "sources")))))))
(DTypeSig false "inputText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "inputText" (PWild (PList)) (EApp (EVar "Ok") (ELit (LString ""))))
(DFunDef false "inputText" ((PVar "directory") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "directory")) (EVar "name"))))) (ELam ((PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "directory")) (EVar "rest"))) (ELam ((PVar "tail")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "display") (EApp (EVar "stringLength") (EVar "content"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "content"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))))))))
(DTypeSig false "inputDigest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "inputDigest" ((PVar "prefix") (PVar "directory") (PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "directory")) (EVar "names"))) (ELam ((PVar "sources")) (EApp (EVar "Ok") (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EApp (EVar "encodeUtf8") (EBinOp "++" (EVar "prefix") (EVar "sources")))))))))
(DTypeSig true "fileDigest" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "fileDigest" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "path"))) (ELam ((PVar "octets")) (EMatch (EApp (EVar "fromArray") (EVar "octets")) (arm (PCon "Some" (PVar "bytes")) () (EApp (EVar "Ok") (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EVar "bytes"))))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": a read byte is outside 0..255")))))))))
(DTypeSig true "runtimeDigest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "runtimeDigest" ((PVar "prefix") (PVar "runtime") (PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "listDir") (EVar "runtime")))) (ELam ((PVar "files")) (EApp (EApp (EApp (EVar "inputDigest") (EVar "prefix")) (EVar "runtime")) (EBinOp "++" (EVar "names") (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".h")))) (EVar "files"))))))))
(DTypeSig false "cacheKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "cacheKey" ((PVar "cc") (PVar "runtime") (PVar "flags")) (ELet false (PVar "directory") (EApp (EApp (EVar "joinPath") (EVar "runtime")) (ELit (LString "vm"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "listDir") (EVar "directory")))) (ELam ((PVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "directory")) (EApp (EVar "sort") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".c"))) (EVar "name")) (EApp (EApp (EVar "endsWith") (ELit (LString ".h"))) (EVar "name"))))) (EVar "files"))))) (ELam ((PVar "sources")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ccVersionText") (EVar "cc"))) (ELam ((PVar "version")) (EApp (EApp (EApp (EVar "runtimeDigest") (EBinOp "++" (EApp (EVar "debug") (ETuple (EVar "cc") (EVar "version") (EVar "flags"))) (EVar "sources"))) (EVar "runtime")) (EListLit))))))))))
(DTypeSig false "objectName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "objectName" ((PVar "source")) (EBinOp "++" (EBinOp "++" (ELit (LString "vm_")) (EApp (EVar "chopExt") (EVar "source"))) (ELit (LString ".o"))))
(DTypeSig false "compileSources" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "compileSources" ((PVar "cc") (PVar "directory") (PVar "flags") (PVar "temporary")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "source") (PVar "rest"))) (ELet false (PVar "output") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (EApp (EVar "objectName") (EVar "source"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EBinOp "++" (EVar "flags") (EListLit (ELit (LString "-c")) (EApp (EApp (EVar "joinPath") (EVar "directory")) (EVar "source")) (ELit (LString "-o")) (EVar "output"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "rest"))) (ELam ((PVar "outputs")) (EApp (EVar "Ok") (EBinOp "::" (EVar "output") (EVar "outputs"))))))))))) (EVar "go")))
(DTypeSig false "archiveMember" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "archiveMember" ((PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF SORTED")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF_64")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF_64 SORTED")))))
(DTypeSig false "archiveValid" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "archiveValid" ((PVar "path") (PVar "sources")) (EApp (EApp (EVar "archiveHolds") (EVar "path")) (EApp (EApp (EVar "map") (EVar "objectName")) (EVar "sources"))))
(DTypeSig false "archiveHolds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "archiveHolds" ((PVar "path") (PVar "members")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EListLit (ELit (LString "t")) (EVar "path"))) (arm (PCon "Ok" (PTuple (PVar "output") PWild)) () (EBinOp "==" (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EVar "archiveMember")) (EApp (EApp (EVar "map") (EVar "trimAscii")) (EApp (EVar "lines") (EVar "output"))))) (EApp (EVar "sort") (EVar "members")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "publishArchive" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "publishArchive" ((PVar "directory") (PVar "destination") (PVar "archive")) (EBlock (DoLet false false (PVar "publish") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "directory")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "createFileIn") (EVar "directory")))) (ELam ((PVar "path")) (ELet false (PVar "moved") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "cp"))) (EListLit (EVar "archive") (EVar "path")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mv"))) (EListLit (ELit (LString "-f")) (EVar "path") (EVar "destination")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "destination")))))) (EMatch (EVar "moved") (arm (PCon "Ok" (PVar "result")) () (EBlock (DoExpr (EApp (EVar "recordCached") (EVar "result"))) (DoExpr (EApp (EVar "Ok") (EVar "result"))))) (arm (PCon "Err" (PVar "reason")) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a failed cache publication leaves only an unused temporary archive"))) (EApp (EVar "removeFile") (EVar "path")))) (DoExpr (EApp (EVar "Err") (EVar "reason")))))))))))) (DoExpr (EApp (EApp (EVar "resultOr") (EVar "archive")) (EVar "publish")))))
(DTypeSig false "reused" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "reused" ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a stale mtime only lets the entry age out early; the next build repopulates it"))) (EApp (EVar "touchEach") (EListLit (EVar "path") (EApp (EVar "cachedDigestPath") (EVar "path")))))) (DoExpr (EVar "path"))))
(DTypeSig true "cachedWhole" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "cachedWhole" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EApp (EVar "cachedDigestPath") (EVar "path"))) (arm (PCon "Ok" (PVar "recorded")) () (EBinOp "==" (EApp (EVar "fileDigest") (EVar "path")) (EApp (EVar "Ok") (EApp (EVar "trimAscii") (EVar "recorded"))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "cachedDigestPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cachedDigestPath" ((PVar "path")) (EBinOp "++" (EVar "path") (ELit (LString ".sha256"))))
(DTypeSig true "recordCached" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "recordCached" ((PVar "path")) (EMatch (EApp (EVar "fileDigest") (EVar "path")) (arm (PCon "Ok" (PVar "digest")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "recording the cache entry's digest; without one the next build makes the entry again"))) (EApp (EApp (EVar "writeFile") (EApp (EVar "cachedDigestPath") (EVar "path"))) (EBinOp "++" (EVar "digest") (ELit (LString "\n")))))) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig true "touchEach" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "touchEach" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "touchEach" ((PCons (PVar "path") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "setModifiedTime") (EVar "path")) (EApp (EVar "wallTimeSec") (ELit LUnit)))) (ELam (PWild) (EApp (EVar "touchEach") (EVar "rest")))))
(DTypeSig true "linkVmRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "linkVmRuntime" ((PVar "cc") (PVar "runtime") (PVar "flags") (PVar "cache") (PVar "temporary")) (ELet false (PVar "directory") (EApp (EApp (EVar "joinPath") (EVar "runtime")) (ELit (LString "vm"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sourceFiles") (EVar "directory"))) (ELam ((PVar "sources")) (ELet false (PVar "destination") (EIf (EBinOp "==" (EVar "cache") (ELit (LString ""))) (ELit (LString "")) (EMatch (EApp (EApp (EApp (EVar "cacheKey") (EVar "cc")) (EVar "runtime")) (EVar "flags")) (arm (PCon "Ok" (PVar "key")) () (EApp (EApp (EVar "joinPath") (EVar "cache")) (EBinOp "++" (EBinOp "++" (ELit (LString "vm-")) (EVar "key")) (ELit (LString ".a"))))) (arm (PCon "Err" PWild) () (ELit (LString ""))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "destination") (ELit (LString ""))) (EApp (EVar "cachedWhole") (EVar "destination"))) (EApp (EApp (EVar "archiveValid") (EVar "destination")) (EVar "sources"))) (EApp (EVar "Ok") (EListLit (EApp (EVar "reused") (EVar "destination")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "compileSources") (EVar "cc")) (EVar "directory")) (EVar "flags")) (EVar "temporary")) (EVar "sources"))) (ELam ((PVar "objects")) (ELet false (PVar "archive") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (ELit (LString "vm.a"))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "fileExists") (EVar "archive")) (EApp (EVar "removeFile") (EVar "archive")) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EBinOp "++" (EListLit (ELit (LString "rcs")) (EVar "archive")) (EVar "objects"))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "objects"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EListLit (EIf (EBinOp "==" (EVar "destination") (ELit (LString ""))) (EVar "archive") (EApp (EApp (EApp (EVar "publishArchive") (EVar "cache")) (EVar "destination")) (EVar "archive"))))))))))))))))))
(DTypeSig false "unitKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "unitKey" ((PVar "cc") (PVar "runtime") (PVar "unit") (PVar "flags")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ccVersionText") (EVar "cc"))) (ELam ((PVar "version")) (EApp (EApp (EApp (EVar "runtimeDigest") (EApp (EVar "debug") (ETuple (EVar "cc") (EVar "version") (EVar "flags") (EVar "unit")))) (EVar "runtime")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".c"))))))))
(DTypeSig true "runtimeUnitArchive" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "runtimeUnitArchive" ((PVar "cc") (PVar "runtime") (PVar "unit") (PVar "flags") (PVar "cache") (PVar "temporary")) (ELet false (PVar "member") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".o"))) (ELet false (PVar "destination") (EIf (EBinOp "==" (EVar "cache") (ELit (LString ""))) (ELit (LString "")) (EMatch (EApp (EApp (EApp (EApp (EVar "unitKey") (EVar "cc")) (EVar "runtime")) (EVar "unit")) (EVar "flags")) (arm (PCon "Ok" (PVar "key")) () (EApp (EApp (EVar "joinPath") (EVar "cache")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".a"))))) (arm (PCon "Err" PWild) () (ELit (LString ""))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "destination") (ELit (LString ""))) (EApp (EVar "cachedWhole") (EVar "destination"))) (EApp (EApp (EVar "archiveHolds") (EVar "destination")) (EListLit (EVar "member")))) (EApp (EVar "Ok") (EApp (EVar "reused") (EVar "destination"))) (ELet false (PVar "object") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (EVar "member")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EBinOp "++" (EVar "flags") (EListLit (ELit (LString "-c")) (EApp (EApp (EVar "joinPath") (EVar "runtime")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".c")))) (ELit (LString "-o")) (EVar "object"))))) (ELam (PWild) (ELet false (PVar "archive") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".a")))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "fileExists") (EVar "archive")) (EApp (EVar "removeFile") (EVar "archive")) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EListLit (ELit (LString "rcs")) (EVar "archive") (EVar "object"))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "object"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EIf (EBinOp "==" (EVar "destination") (ELit (LString ""))) (EVar "archive") (EApp (EApp (EApp (EVar "publishArchive") (EVar "cache")) (EVar "destination")) (EVar "archive"))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "joinPath" false) (mem "chopExt" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "cc_version") ((mem "ccVersionText" false))))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256Fast"))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false) (mem "fromArray" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "lines" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("temp") ((mem "createFileIn" false))))
(DTypeSig false "sourceFiles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceFiles" ((PVar "directory")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "listDir") (EVar "directory")))) (ELam ((PVar "files")) (ELet false (PVar "sources") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".c")))) (EVar "files"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "sources")) (EApp (EVar "Err") (ELit (LString "VM runtime has no C sources"))) (EApp (EVar "Ok") (EVar "sources")))))))
(DTypeSig false "inputText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "inputText" (PWild (PList)) (EApp (EVar "Ok") (ELit (LString ""))))
(DFunDef false "inputText" ((PVar "directory") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "directory")) (EVar "name"))))) (ELam ((PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "directory")) (EVar "rest"))) (ELam ((PVar "tail")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EApp (EVar "stringLength") (EVar "content"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "content"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))))))))
(DTypeSig false "inputDigest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "inputDigest" ((PVar "prefix") (PVar "directory") (PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "directory")) (EVar "names"))) (ELam ((PVar "sources")) (EApp (EVar "Ok") (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EApp (EVar "encodeUtf8") (EBinOp "++" (EVar "prefix") (EVar "sources")))))))))
(DTypeSig true "fileDigest" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "fileDigest" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "path"))) (ELam ((PVar "octets")) (EMatch (EApp (EVar "fromArray") (EVar "octets")) (arm (PCon "Some" (PVar "bytes")) () (EApp (EVar "Ok") (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EVar "bytes"))))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": a read byte is outside 0..255")))))))))
(DTypeSig true "runtimeDigest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "runtimeDigest" ((PVar "prefix") (PVar "runtime") (PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "listDir") (EVar "runtime")))) (ELam ((PVar "files")) (EApp (EApp (EApp (EVar "inputDigest") (EVar "prefix")) (EVar "runtime")) (EBinOp "++" (EVar "names") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".h")))) (EVar "files"))))))))
(DTypeSig false "cacheKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "cacheKey" ((PVar "cc") (PVar "runtime") (PVar "flags")) (ELet false (PVar "directory") (EApp (EApp (EVar "joinPath") (EVar "runtime")) (ELit (LString "vm"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "listDir") (EVar "directory")))) (ELam ((PVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "directory")) (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".c"))) (EVar "name")) (EApp (EApp (EVar "endsWith") (ELit (LString ".h"))) (EVar "name"))))) (EVar "files"))))) (ELam ((PVar "sources")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ccVersionText") (EVar "cc"))) (ELam ((PVar "version")) (EApp (EApp (EApp (EVar "runtimeDigest") (EBinOp "++" (EApp (EMethodRef "debug") (ETuple (EVar "cc") (EVar "version") (EVar "flags"))) (EVar "sources"))) (EVar "runtime")) (EListLit))))))))))
(DTypeSig false "objectName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "objectName" ((PVar "source")) (EBinOp "++" (EBinOp "++" (ELit (LString "vm_")) (EApp (EVar "chopExt") (EVar "source"))) (ELit (LString ".o"))))
(DTypeSig false "compileSources" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "compileSources" ((PVar "cc") (PVar "directory") (PVar "flags") (PVar "temporary")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "source") (PVar "rest"))) (ELet false (PVar "output") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (EApp (EVar "objectName") (EVar "source"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EBinOp "++" (EVar "flags") (EListLit (ELit (LString "-c")) (EApp (EApp (EVar "joinPath") (EVar "directory")) (EVar "source")) (ELit (LString "-o")) (EVar "output"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "rest"))) (ELam ((PVar "outputs")) (EApp (EVar "Ok") (EBinOp "::" (EVar "output") (EVar "outputs"))))))))))) (EVar "go")))
(DTypeSig false "archiveMember" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "archiveMember" ((PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF SORTED")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF_64")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF_64 SORTED")))))
(DTypeSig false "archiveValid" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "archiveValid" ((PVar "path") (PVar "sources")) (EApp (EApp (EVar "archiveHolds") (EVar "path")) (EApp (EApp (EMethodRef "map") (EVar "objectName")) (EVar "sources"))))
(DTypeSig false "archiveHolds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "archiveHolds" ((PVar "path") (PVar "members")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EListLit (ELit (LString "t")) (EVar "path"))) (arm (PCon "Ok" (PTuple (PVar "output") PWild)) () (EBinOp "==" (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EVar "archiveMember")) (EApp (EApp (EMethodRef "map") (EVar "trimAscii")) (EApp (EVar "lines") (EVar "output"))))) (EApp (EVar "sort") (EVar "members")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "publishArchive" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "publishArchive" ((PVar "directory") (PVar "destination") (PVar "archive")) (EBlock (DoLet false false (PVar "publish") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "directory")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "createFileIn") (EVar "directory")))) (ELam ((PVar "path")) (ELet false (PVar "moved") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "cp"))) (EListLit (EVar "archive") (EVar "path")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mv"))) (EListLit (ELit (LString "-f")) (EVar "path") (EVar "destination")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "destination")))))) (EMatch (EVar "moved") (arm (PCon "Ok" (PVar "result")) () (EBlock (DoExpr (EApp (EVar "recordCached") (EVar "result"))) (DoExpr (EApp (EVar "Ok") (EVar "result"))))) (arm (PCon "Err" (PVar "reason")) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a failed cache publication leaves only an unused temporary archive"))) (EApp (EVar "removeFile") (EVar "path")))) (DoExpr (EApp (EVar "Err") (EVar "reason")))))))))))) (DoExpr (EApp (EApp (EVar "resultOr") (EVar "archive")) (EVar "publish")))))
(DTypeSig false "reused" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "reused" ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a stale mtime only lets the entry age out early; the next build repopulates it"))) (EApp (EVar "touchEach") (EListLit (EVar "path") (EApp (EVar "cachedDigestPath") (EVar "path")))))) (DoExpr (EVar "path"))))
(DTypeSig true "cachedWhole" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "cachedWhole" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EApp (EVar "cachedDigestPath") (EVar "path"))) (arm (PCon "Ok" (PVar "recorded")) () (EBinOp "==" (EApp (EVar "fileDigest") (EVar "path")) (EApp (EVar "Ok") (EApp (EVar "trimAscii") (EVar "recorded"))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "cachedDigestPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cachedDigestPath" ((PVar "path")) (EBinOp "++" (EVar "path") (ELit (LString ".sha256"))))
(DTypeSig true "recordCached" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "recordCached" ((PVar "path")) (EMatch (EApp (EVar "fileDigest") (EVar "path")) (arm (PCon "Ok" (PVar "digest")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "recording the cache entry's digest; without one the next build makes the entry again"))) (EApp (EApp (EVar "writeFile") (EApp (EVar "cachedDigestPath") (EVar "path"))) (EBinOp "++" (EVar "digest") (ELit (LString "\n")))))) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig true "touchEach" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "touchEach" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "touchEach" ((PCons (PVar "path") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "setModifiedTime") (EVar "path")) (EApp (EVar "wallTimeSec") (ELit LUnit)))) (ELam (PWild) (EApp (EVar "touchEach") (EVar "rest")))))
(DTypeSig true "linkVmRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "linkVmRuntime" ((PVar "cc") (PVar "runtime") (PVar "flags") (PVar "cache") (PVar "temporary")) (ELet false (PVar "directory") (EApp (EApp (EVar "joinPath") (EVar "runtime")) (ELit (LString "vm"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sourceFiles") (EVar "directory"))) (ELam ((PVar "sources")) (ELet false (PVar "destination") (EIf (EBinOp "==" (EVar "cache") (ELit (LString ""))) (ELit (LString "")) (EMatch (EApp (EApp (EApp (EVar "cacheKey") (EVar "cc")) (EVar "runtime")) (EVar "flags")) (arm (PCon "Ok" (PVar "key")) () (EApp (EApp (EVar "joinPath") (EVar "cache")) (EBinOp "++" (EBinOp "++" (ELit (LString "vm-")) (EVar "key")) (ELit (LString ".a"))))) (arm (PCon "Err" PWild) () (ELit (LString ""))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "destination") (ELit (LString ""))) (EApp (EVar "cachedWhole") (EVar "destination"))) (EApp (EApp (EVar "archiveValid") (EVar "destination")) (EVar "sources"))) (EApp (EVar "Ok") (EListLit (EApp (EVar "reused") (EVar "destination")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "compileSources") (EVar "cc")) (EVar "directory")) (EVar "flags")) (EVar "temporary")) (EVar "sources"))) (ELam ((PVar "objects")) (ELet false (PVar "archive") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (ELit (LString "vm.a"))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "fileExists") (EVar "archive")) (EApp (EVar "removeFile") (EVar "archive")) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EBinOp "++" (EListLit (ELit (LString "rcs")) (EVar "archive")) (EVar "objects"))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "objects"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EListLit (EIf (EBinOp "==" (EVar "destination") (ELit (LString ""))) (EVar "archive") (EApp (EApp (EApp (EVar "publishArchive") (EVar "cache")) (EVar "destination")) (EVar "archive"))))))))))))))))))
(DTypeSig false "unitKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "unitKey" ((PVar "cc") (PVar "runtime") (PVar "unit") (PVar "flags")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ccVersionText") (EVar "cc"))) (ELam ((PVar "version")) (EApp (EApp (EApp (EVar "runtimeDigest") (EApp (EMethodRef "debug") (ETuple (EVar "cc") (EVar "version") (EVar "flags") (EVar "unit")))) (EVar "runtime")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".c"))))))))
(DTypeSig true "runtimeUnitArchive" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "runtimeUnitArchive" ((PVar "cc") (PVar "runtime") (PVar "unit") (PVar "flags") (PVar "cache") (PVar "temporary")) (ELet false (PVar "member") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".o"))) (ELet false (PVar "destination") (EIf (EBinOp "==" (EVar "cache") (ELit (LString ""))) (ELit (LString "")) (EMatch (EApp (EApp (EApp (EApp (EVar "unitKey") (EVar "cc")) (EVar "runtime")) (EVar "unit")) (EVar "flags")) (arm (PCon "Ok" (PVar "key")) () (EApp (EApp (EVar "joinPath") (EVar "cache")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".a"))))) (arm (PCon "Err" PWild) () (ELit (LString ""))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "destination") (ELit (LString ""))) (EApp (EVar "cachedWhole") (EVar "destination"))) (EApp (EApp (EVar "archiveHolds") (EVar "destination")) (EListLit (EVar "member")))) (EApp (EVar "Ok") (EApp (EVar "reused") (EVar "destination"))) (ELet false (PVar "object") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (EVar "member")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EBinOp "++" (EVar "flags") (EListLit (ELit (LString "-c")) (EApp (EApp (EVar "joinPath") (EVar "runtime")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".c")))) (ELit (LString "-o")) (EVar "object"))))) (ELam (PWild) (ELet false (PVar "archive") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".a")))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "fileExists") (EVar "archive")) (EApp (EVar "removeFile") (EVar "archive")) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EListLit (ELit (LString "rcs")) (EVar "archive") (EVar "object"))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "object"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EIf (EBinOp "==" (EVar "destination") (ELit (LString ""))) (EVar "archive") (EApp (EApp (EApp (EVar "publishArchive") (EVar "cache")) (EVar "destination")) (EVar "archive"))))))))))))))))
