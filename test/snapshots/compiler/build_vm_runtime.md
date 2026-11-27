# META
source_lines=124
stages=DESUGAR,MARK
# SOURCE
import support.cli_targets.{hostText}
import io.{runCommandOk}
import crypto.sha256_fast.{sha256Fast}
import bytes.{encodeUtf8}
import hex as Hex
import list.{sort}
import string.{endsWith, lines, trimAscii}
import temp.{createFileIn}
import support.path.{joinPath, chopExt}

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

cacheKey : String -> String -> List String -> <IO> Result String String
cacheKey cc runtime flags = do
  let directory = joinPath runtime "vm"
  files <- mapErr hostText (listDir directory)
  sources <- inputText
    directory
    (sort (filter (name => endsWith ".c" name || endsWith ".h" name) files))
  headers <- inputText runtime ["medaka_abi.h", "medaka_runtime.h"]
  (version, _) <- runCommandOk cc ["--version"]
  Ok
    (Hex.encode
      (sha256Fast
        (encodeUtf8 (debug (cc, version, flags) ++ sources ++ headers))))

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
archiveValid path sources = match runCommandOk "ar" ["t", path]
  Ok (output, _) =>
    sort (filter archiveMember (map trimAscii (lines output)))
      == sort (map objectName sources)
  Err _ => False

publishArchive : String -> String -> String -> <IO> String
publishArchive directory destination archive =
  let publish = do
    _ <- runCommandOk "mkdir" ["-p", directory]
    path <- createFileIn directory
    let moved = do
      _ <- runCommandOk "cp" [archive, path]
      _ <- runCommandOk "mv" ["-f", path, destination]
      Ok destination
    match moved
      Ok result => Ok result
      Err reason =>
        bestEffort
          "a failed cache publication leaves only an unused temporary archive"
          (removeFile path)
        Err reason
  resultOr archive publish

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
    && fileExists destination
    && archiveValid destination sources then
    Ok [destination]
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "cli_targets") ((mem "hostText" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("crypto" "sha256_fast") ((mem "sha256Fast" false))))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "lines" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("temp") ((mem "createFileIn" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "chopExt" false))))
(DTypeSig false "sourceFiles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceFiles" ((PVar "directory")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "listDir") (EVar "directory")))) (ELam ((PVar "files")) (ELet false (PVar "sources") (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".c")))) (EVar "files"))) (EIf (EApp (EVar "isEmpty") (EVar "sources")) (EApp (EVar "Err") (ELit (LString "VM runtime has no C sources"))) (EApp (EVar "Ok") (EVar "sources")))))))
(DTypeSig false "inputText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "inputText" (PWild (PList)) (EApp (EVar "Ok") (ELit (LString ""))))
(DFunDef false "inputText" ((PVar "directory") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "directory")) (EVar "name"))))) (ELam ((PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "directory")) (EVar "rest"))) (ELam ((PVar "tail")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "display") (EApp (EVar "stringLength") (EVar "content"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "content"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))))))))
(DTypeSig false "cacheKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "cacheKey" ((PVar "cc") (PVar "runtime") (PVar "flags")) (ELet false (PVar "directory") (EApp (EApp (EVar "joinPath") (EVar "runtime")) (ELit (LString "vm"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "listDir") (EVar "directory")))) (ELam ((PVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "directory")) (EApp (EVar "sort") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".c"))) (EVar "name")) (EApp (EApp (EVar "endsWith") (ELit (LString ".h"))) (EVar "name"))))) (EVar "files"))))) (ELam ((PVar "sources")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "runtime")) (EListLit (ELit (LString "medaka_abi.h")) (ELit (LString "medaka_runtime.h"))))) (ELam ((PVar "headers")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EListLit (ELit (LString "--version"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "version") PWild) () (EApp (EVar "Ok") (EApp (EVar "Hex.encode") (EApp (EVar "sha256Fast") (EApp (EVar "encodeUtf8") (EBinOp "++" (EBinOp "++" (EApp (EVar "debug") (ETuple (EVar "cc") (EVar "version") (EVar "flags"))) (EVar "sources")) (EVar "headers"))))))))))))))))))
(DTypeSig false "objectName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "objectName" ((PVar "source")) (EBinOp "++" (EBinOp "++" (ELit (LString "vm_")) (EApp (EVar "chopExt") (EVar "source"))) (ELit (LString ".o"))))
(DTypeSig false "compileSources" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "compileSources" ((PVar "cc") (PVar "directory") (PVar "flags") (PVar "temporary")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "source") (PVar "rest"))) (ELet false (PVar "output") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (EApp (EVar "objectName") (EVar "source"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EBinOp "++" (EVar "flags") (EListLit (ELit (LString "-c")) (EApp (EApp (EVar "joinPath") (EVar "directory")) (EVar "source")) (ELit (LString "-o")) (EVar "output"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "rest"))) (ELam ((PVar "outputs")) (EApp (EVar "Ok") (EBinOp "::" (EVar "output") (EVar "outputs"))))))))))) (EVar "go")))
(DTypeSig false "archiveMember" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "archiveMember" ((PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF SORTED")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF_64")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF_64 SORTED")))))
(DTypeSig false "archiveValid" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "archiveValid" ((PVar "path") (PVar "sources")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EListLit (ELit (LString "t")) (EVar "path"))) (arm (PCon "Ok" (PTuple (PVar "output") PWild)) () (EBinOp "==" (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EVar "archiveMember")) (EApp (EApp (EVar "map") (EVar "trimAscii")) (EApp (EVar "lines") (EVar "output"))))) (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "objectName")) (EVar "sources"))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "publishArchive" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "publishArchive" ((PVar "directory") (PVar "destination") (PVar "archive")) (EBlock (DoLet false false (PVar "publish") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "directory")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "createFileIn") (EVar "directory"))) (ELam ((PVar "path")) (ELet false (PVar "moved") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "cp"))) (EListLit (EVar "archive") (EVar "path")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mv"))) (EListLit (ELit (LString "-f")) (EVar "path") (EVar "destination")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "destination")))))) (EMatch (EVar "moved") (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))) (arm (PCon "Err" (PVar "reason")) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a failed cache publication leaves only an unused temporary archive"))) (EApp (EVar "removeFile") (EVar "path")))) (DoExpr (EApp (EVar "Err") (EVar "reason")))))))))))) (DoExpr (EApp (EApp (EVar "resultOr") (EVar "archive")) (EVar "publish")))))
(DTypeSig true "linkVmRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "linkVmRuntime" ((PVar "cc") (PVar "runtime") (PVar "flags") (PVar "cache") (PVar "temporary")) (ELet false (PVar "directory") (EApp (EApp (EVar "joinPath") (EVar "runtime")) (ELit (LString "vm"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sourceFiles") (EVar "directory"))) (ELam ((PVar "sources")) (ELet false (PVar "destination") (EIf (EBinOp "==" (EVar "cache") (ELit (LString ""))) (ELit (LString "")) (EMatch (EApp (EApp (EApp (EVar "cacheKey") (EVar "cc")) (EVar "runtime")) (EVar "flags")) (arm (PCon "Ok" (PVar "key")) () (EApp (EApp (EVar "joinPath") (EVar "cache")) (EBinOp "++" (EBinOp "++" (ELit (LString "vm-")) (EVar "key")) (ELit (LString ".a"))))) (arm (PCon "Err" PWild) () (ELit (LString ""))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "destination") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "destination"))) (EApp (EApp (EVar "archiveValid") (EVar "destination")) (EVar "sources"))) (EApp (EVar "Ok") (EListLit (EVar "destination"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "compileSources") (EVar "cc")) (EVar "directory")) (EVar "flags")) (EVar "temporary")) (EVar "sources"))) (ELam ((PVar "objects")) (ELet false (PVar "archive") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (ELit (LString "vm.a"))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "fileExists") (EVar "archive")) (EApp (EVar "removeFile") (EVar "archive")) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EBinOp "++" (EListLit (ELit (LString "rcs")) (EVar "archive")) (EVar "objects"))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "objects"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EListLit (EIf (EBinOp "==" (EVar "destination") (ELit (LString ""))) (EVar "archive") (EApp (EApp (EApp (EVar "publishArchive") (EVar "cache")) (EVar "destination")) (EVar "archive"))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "cli_targets") ((mem "hostText" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("crypto" "sha256_fast") ((mem "sha256Fast" false))))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "lines" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("temp") ((mem "createFileIn" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "chopExt" false))))
(DTypeSig false "sourceFiles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceFiles" ((PVar "directory")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "listDir") (EVar "directory")))) (ELam ((PVar "files")) (ELet false (PVar "sources") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".c")))) (EVar "files"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "sources")) (EApp (EVar "Err") (ELit (LString "VM runtime has no C sources"))) (EApp (EVar "Ok") (EVar "sources")))))))
(DTypeSig false "inputText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "inputText" (PWild (PList)) (EApp (EVar "Ok") (ELit (LString ""))))
(DFunDef false "inputText" ((PVar "directory") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "directory")) (EVar "name"))))) (ELam ((PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "directory")) (EVar "rest"))) (ELam ((PVar "tail")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EApp (EVar "stringLength") (EVar "content"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "content"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))))))))
(DTypeSig false "cacheKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "cacheKey" ((PVar "cc") (PVar "runtime") (PVar "flags")) (ELet false (PVar "directory") (EApp (EApp (EVar "joinPath") (EVar "runtime")) (ELit (LString "vm"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "listDir") (EVar "directory")))) (ELam ((PVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "directory")) (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".c"))) (EVar "name")) (EApp (EApp (EVar "endsWith") (ELit (LString ".h"))) (EVar "name"))))) (EVar "files"))))) (ELam ((PVar "sources")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inputText") (EVar "runtime")) (EListLit (ELit (LString "medaka_abi.h")) (ELit (LString "medaka_runtime.h"))))) (ELam ((PVar "headers")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EListLit (ELit (LString "--version"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "version") PWild) () (EApp (EVar "Ok") (EApp (EVar "Hex.encode") (EApp (EVar "sha256Fast") (EApp (EVar "encodeUtf8") (EBinOp "++" (EBinOp "++" (EApp (EMethodRef "debug") (ETuple (EVar "cc") (EVar "version") (EVar "flags"))) (EVar "sources")) (EVar "headers"))))))))))))))))))
(DTypeSig false "objectName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "objectName" ((PVar "source")) (EBinOp "++" (EBinOp "++" (ELit (LString "vm_")) (EApp (EVar "chopExt") (EVar "source"))) (ELit (LString ".o"))))
(DTypeSig false "compileSources" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "compileSources" ((PVar "cc") (PVar "directory") (PVar "flags") (PVar "temporary")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "source") (PVar "rest"))) (ELet false (PVar "output") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (EApp (EVar "objectName") (EVar "source"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EBinOp "++" (EVar "flags") (EListLit (ELit (LString "-c")) (EApp (EApp (EVar "joinPath") (EVar "directory")) (EVar "source")) (ELit (LString "-o")) (EVar "output"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "rest"))) (ELam ((PVar "outputs")) (EApp (EVar "Ok") (EBinOp "::" (EVar "output") (EVar "outputs"))))))))))) (EVar "go")))
(DTypeSig false "archiveMember" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "archiveMember" ((PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF SORTED")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF_64")))) (EBinOp "/=" (EVar "name") (ELit (LString "__.SYMDEF_64 SORTED")))))
(DTypeSig false "archiveValid" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "archiveValid" ((PVar "path") (PVar "sources")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EListLit (ELit (LString "t")) (EVar "path"))) (arm (PCon "Ok" (PTuple (PVar "output") PWild)) () (EBinOp "==" (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EVar "archiveMember")) (EApp (EApp (EMethodRef "map") (EVar "trimAscii")) (EApp (EVar "lines") (EVar "output"))))) (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "objectName")) (EVar "sources"))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "publishArchive" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "publishArchive" ((PVar "directory") (PVar "destination") (PVar "archive")) (EBlock (DoLet false false (PVar "publish") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "directory")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "createFileIn") (EVar "directory"))) (ELam ((PVar "path")) (ELet false (PVar "moved") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "cp"))) (EListLit (EVar "archive") (EVar "path")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mv"))) (EListLit (ELit (LString "-f")) (EVar "path") (EVar "destination")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "destination")))))) (EMatch (EVar "moved") (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))) (arm (PCon "Err" (PVar "reason")) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a failed cache publication leaves only an unused temporary archive"))) (EApp (EVar "removeFile") (EVar "path")))) (DoExpr (EApp (EVar "Err") (EVar "reason")))))))))))) (DoExpr (EApp (EApp (EVar "resultOr") (EVar "archive")) (EVar "publish")))))
(DTypeSig true "linkVmRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "linkVmRuntime" ((PVar "cc") (PVar "runtime") (PVar "flags") (PVar "cache") (PVar "temporary")) (ELet false (PVar "directory") (EApp (EApp (EVar "joinPath") (EVar "runtime")) (ELit (LString "vm"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sourceFiles") (EVar "directory"))) (ELam ((PVar "sources")) (ELet false (PVar "destination") (EIf (EBinOp "==" (EVar "cache") (ELit (LString ""))) (ELit (LString "")) (EMatch (EApp (EApp (EApp (EVar "cacheKey") (EVar "cc")) (EVar "runtime")) (EVar "flags")) (arm (PCon "Ok" (PVar "key")) () (EApp (EApp (EVar "joinPath") (EVar "cache")) (EBinOp "++" (EBinOp "++" (ELit (LString "vm-")) (EVar "key")) (ELit (LString ".a"))))) (arm (PCon "Err" PWild) () (ELit (LString ""))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "destination") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "destination"))) (EApp (EApp (EVar "archiveValid") (EVar "destination")) (EVar "sources"))) (EApp (EVar "Ok") (EListLit (EVar "destination"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "compileSources") (EVar "cc")) (EVar "directory")) (EVar "flags")) (EVar "temporary")) (EVar "sources"))) (ELam ((PVar "objects")) (ELet false (PVar "archive") (EApp (EApp (EVar "joinPath") (EVar "temporary")) (ELit (LString "vm.a"))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "fileExists") (EVar "archive")) (EApp (EVar "removeFile") (EVar "archive")) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EBinOp "++" (EListLit (ELit (LString "rcs")) (EVar "archive")) (EVar "objects"))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "objects"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EListLit (EIf (EBinOp "==" (EVar "destination") (ELit (LString ""))) (EVar "archive") (EApp (EApp (EApp (EVar "publishArchive") (EVar "cache")) (EVar "destination")) (EVar "archive"))))))))))))))))))
