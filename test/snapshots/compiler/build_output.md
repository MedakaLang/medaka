# META
source_lines=159
stages=DESUGAR,MARK
# SOURCE
-- Puts what a build made at the path it was asked for: the refusals of a path a build must
-- not take, and files placed whole.

import list.{findMap}
import driver.build_report.{BuildReport(..), buildOk, buildErr}
import support.path.{hostTextAt, dirOf, baseOf, joinPath, canonicalOrSelf}
import fs.{isDir}
import path.{dirname}
import file.{read, withReader}
import bytes.{toArray}
import temp.{createDirIn}
import support.replace_file.{placeFile, placeTexts}
import string.{endsWith, startsWith}

-- Why a program built from [input] cannot be written to [out], or `None`.  An
-- entry with no `.mdk` suffix, a script, is its own default output, and a link
-- step replaces whatever file it is given.  A source named `.mdk` alone has no
-- default output, and the loader refuses it by its name.
export
outputPathFault : String -> String -> <IO> Option String
outputPathFault input out
  | baseOf input == ".mdk" = None
  | canonicalOrSelf out == canonicalOrSelf input =
    Some
      "error: the program would replace its own source `\{input}`; name another file with `-o`"
  | otherwise = outputFault "-o" out

-- Why nothing can be built at [out], the value of [flag], or `None`.
export
outputFault : String -> String -> <IO> Option String
outputFault flag out
  | out == "" = Some "error: `\{flag}` is empty; give it the name of a file"
  | isDir out == Ok True =
    Some
      "error: cannot write `\{out}`: it is a directory; name a file in it with `\{flag}`"
  | isDir (dirname out) /= Ok True =
    Some
      "error: cannot write `\{out}`: there is no directory `\{dirname out}`; create it, or give `\{flag}` another path"
  | endsWith ".mdk" out && fileExists out =
    Some
      "error: `\{out}` is a source file, which the program would replace; name another file with `\{flag}`"
  | holdsOtherThanBuilt out =
    Some
      "error: `\{out}` exists and is not something `medaka build` made; remove it, or name another file with `\{flag}`"
  | otherwise = match linkFault out
    Err why => Some (couldNotWrite out why)
    Ok _ => None

-- Is there a file at [out] that is neither empty nor a program, an object or a
-- Wasm module, by its first four bytes?  One that cannot be read is left to the
-- write itself to judge, and a link gives way to the program while the file it
-- names stays.
holdsOtherThanBuilt : String -> <IO> Bool
holdsOtherThanBuilt out = match statFile out
  Ok (size, _, True, _) if size > 0
    && isSymlink out /= Ok True => match withReader out (r => read r 4)
    Ok head => not (elem (toList (toArray head)) builtHeads)
    Err _ => False
  _ => False

-- ELF; Mach-O, thin and universal; a Wasm module; LLVM bitcode, bare and wrapped.
builtHeads : List (List Int)
builtHeads = [
  [0x7f, 0x45, 0x4c, 0x46],
  [0xcf, 0xfa, 0xed, 0xfe],
  [0xca, 0xfe, 0xba, 0xbe],
  [0x00, 0x61, 0x73, 0x6d],
  [0x42, 0x43, 0xc0, 0xde],
  [0xde, 0xc0, 0x17, 0x0b],
]

-- Have [make] build a file in the scratch directory [tmpDir], and put it at
-- [outPath] once it is whole: a step that fails or is killed leaves what was at
-- [outPath] as it was.  The file is made under [outPath]'s own base name, which a
-- linker may record in it.  A pipe or a device is no file to replace, so [make]
-- is given it to write to.
export
finishedAt : String ->
  String ->
  (String -> <IO> Result String String) ->
  <IO> Result BuildReport BuildReport
finishedAt tmpDir outPath make =
  let made = if isSpecial outPath then Ok outPath else stagedName tmpDir outPath
  let result = do
    path <- mapErr (couldNotWrite outPath) made
    status <- make path
    () <- if path == outPath then
      Ok ()
    else
      mapErr (couldNotWrite outPath) (placeFile path outPath)
    Ok status
  match result
    Err why => buildErr why
    Ok status => buildOk status

-- A new name in [tmpDir] for the file that will be at [outPath].
stagedName : String -> String -> <IO> Result String String
stagedName tmpDir outPath = do
  dir <- mapErr display (createDirIn tmpDir)
  Ok (joinPath dir (baseOf outPath))

-- Whether something other than a file or a directory has the name [path].
isSpecial : String -> <IO> Bool
isSpecial path = match statFile path
  Ok (_, isDirectory, isFile, _) => not (isDirectory || isFile)
  Err _ => False

-- Why a build does not take the place of the symbolic link [path].  An output
-- file is the build's own and takes a link's place.  Written through, a link that
-- came with a checkout would choose a file outside the output directory for the
-- build to overwrite.  A link the system keeps stays, and so does a link to a
-- device, a pipe or a directory: `-o /dev/stdout` names one, whatever the
-- standard output is, and replacing it would take the name from every other
-- program.
linkFault : String -> <IO> Result String Unit
linkFault path = match isSymlink path
  Ok True =>
    if keptBySystem (canonicalOrSelf (dirOf path)) then
      Err
        "it is a symbolic link the system keeps, which a build neither writes through nor removes; name a file"
    else match statFile path
      Ok (_, _, False, _) =>
        Err
          "it is a symbolic link to something other than a file, and a build writes through no link"
      _ => Ok ()
  _ => Ok ()

-- Whether the canonical directory [holder] is one whose entries the system
-- makes: `/dev/stdout` and `/dev/fd/1` are links there.
keptBySystem : String -> Bool
keptBySystem holder =
  any
    (root => holder == root || startsWith (root ++ "/") holder)
    ["/dev", "/proc"]

-- [text] at an output path of the build, whole or not at all, and never through a
-- link.
export
writeOutput : String -> String -> <IO> Result String Unit
writeOutput path text = do
  linkFault path
  if isSpecial path then
    writeFile path text
  else
    mapErr snd (placeTexts [(path, text)])

-- The build error for an artifact that could not be written; [what] names it.
export
couldNotWrite : String -> String -> String
couldNotWrite what e = "error: could not write \{what}: \{hostTextAt what e}"

export
firstWriteError : List (String, String) -> <IO> Option String
firstWriteError outputs = findMap writeFailure outputs

writeFailure : (String, String) -> <IO> Option String
writeFailure (path, text) = match writeOutput path text
  Err e => Some (couldNotWrite path e)
  Ok _ => None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildOk" false) (mem "buildErr" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "baseOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("fs") ((mem "isDir" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false))))
(DUse false (UseGroup ("file") ((mem "read" false) (mem "withReader" false))))
(DUse false (UseGroup ("bytes") ((mem "toArray" false))))
(DUse false (UseGroup ("temp") ((mem "createDirIn" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "placeFile" false) (mem "placeTexts" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false))))
(DTypeSig true "outputPathFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outputPathFault" ((PVar "input") (PVar "out")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "input")) (ELit (LString ".mdk"))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "out")) (EApp (EVar "canonicalOrSelf") (EVar "input"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the program would replace its own source `")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString "`; name another file with `-o`")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "outputFault") (ELit (LString "-o"))) (EVar "out")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "outputFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outputFault" ((PVar "flag") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (ELit (LString ""))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "` is empty; give it the name of a file")))) (EIf (EBinOp "==" (EApp (EVar "isDir") (EVar "out")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: it is a directory; name a file in it with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EBinOp "/=" (EApp (EVar "isDir") (EApp (EVar "dirname") (EVar "out"))) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: there is no directory `"))) (EApp (EVar "$core.display") (EApp (EVar "dirname") (EVar "out")))) (ELit (LString "`; create it, or give `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "` another path")))) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "out")) (EApp (EVar "fileExists") (EVar "out"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "` is a source file, which the program would replace; name another file with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EApp (EVar "holdsOtherThanBuilt") (EVar "out")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "` exists and is not something `medaka build` made; remove it, or name another file with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "linkFault") (EVar "out")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (EVar "out")) (EVar "why")))) (arm (PCon "Ok" PWild) () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "holdsOtherThanBuilt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "holdsOtherThanBuilt" ((PVar "out")) (EMatch (EApp (EVar "statFile") (EVar "out")) (arm (PCon "Ok" (PTuple (PVar "size") PWild (PCon "True") PWild)) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "size") (ELit (LInt 0))) (EBinOp "/=" (EApp (EVar "isSymlink") (EVar "out")) (EApp (EVar "Ok") (EVar "True")))))) (EMatch (EApp (EApp (EVar "withReader") (EVar "out")) (ELam ((PVar "r")) (EApp (EApp (EVar "read") (EVar "r")) (ELit (LInt 4))))) (arm (PCon "Ok" (PVar "head")) () (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EVar "toList") (EApp (EVar "toArray") (EVar "head")))) (EVar "builtHeads")))) (arm (PCon "Err" PWild) () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "builtHeads" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "builtHeads" () (EListLit (EListLit (ELit (LInt 127)) (ELit (LInt 69)) (ELit (LInt 76)) (ELit (LInt 70))) (EListLit (ELit (LInt 207)) (ELit (LInt 250)) (ELit (LInt 237)) (ELit (LInt 254))) (EListLit (ELit (LInt 202)) (ELit (LInt 254)) (ELit (LInt 186)) (ELit (LInt 190))) (EListLit (ELit (LInt 0)) (ELit (LInt 97)) (ELit (LInt 115)) (ELit (LInt 109))) (EListLit (ELit (LInt 66)) (ELit (LInt 67)) (ELit (LInt 192)) (ELit (LInt 222))) (EListLit (ELit (LInt 222)) (ELit (LInt 192)) (ELit (LInt 23)) (ELit (LInt 11)))))
(DTypeSig true "finishedAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "finishedAt" ((PVar "tmpDir") (PVar "outPath") (PVar "make")) (EBlock (DoLet false false (PVar "made") (EIf (EApp (EVar "isSpecial") (EVar "outPath")) (EApp (EVar "Ok") (EVar "outPath")) (EApp (EApp (EVar "stagedName") (EVar "tmpDir")) (EVar "outPath")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "couldNotWrite") (EVar "outPath"))) (EVar "made"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "make") (EVar "path"))) (ELam ((PVar "status")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "path") (EVar "outPath")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "mapErr") (EApp (EVar "couldNotWrite") (EVar "outPath"))) (EApp (EApp (EVar "placeFile") (EVar "path")) (EVar "outPath"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EVar "status"))))))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "Ok" (PVar "status")) () (EApp (EVar "buildOk") (EVar "status")))))))
(DTypeSig false "stagedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "stagedName" ((PVar "tmpDir") (PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "createDirIn") (EVar "tmpDir")))) (ELam ((PVar "dir")) (EApp (EVar "Ok") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EVar "baseOf") (EVar "outPath")))))))
(DTypeSig false "isSpecial" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isSpecial" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PVar "isDirectory") (PVar "isFile") PWild)) () (EApp (EVar "not") (EBinOp "||" (EVar "isDirectory") (EVar "isFile")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "linkFault" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "linkFault" ((PVar "path")) (EMatch (EApp (EVar "isSymlink") (EVar "path")) (arm (PCon "Ok" (PCon "True")) () (EIf (EApp (EVar "keptBySystem") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "path")))) (EApp (EVar "Err") (ELit (LString "it is a symbolic link the system keeps, which a build neither writes through nor removes; name a file"))) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild (PCon "False") PWild)) () (EApp (EVar "Err") (ELit (LString "it is a symbolic link to something other than a file, and a build writes through no link")))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "keptBySystem" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "keptBySystem" ((PVar "holder")) (EApp (EApp (EVar "any") (ELam ((PVar "root")) (EBinOp "||" (EBinOp "==" (EVar "holder") (EVar "root")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (EVar "holder"))))) (EListLit (ELit (LString "/dev")) (ELit (LString "/proc")))))
(DTypeSig true "writeOutput" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeOutput" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "linkFault") (EVar "path"))) (ELam (PWild) (EIf (EApp (EVar "isSpecial") (EVar "path")) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")) (EApp (EApp (EVar "mapErr") (EVar "snd")) (EApp (EVar "placeTexts") (EListLit (ETuple (EVar "path") (EVar "text")))))))))
(DTypeSig true "couldNotWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "couldNotWrite" ((PVar "what") (PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not write ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "what")) (EVar "e")))) (ELit (LString ""))))
(DTypeSig true "firstWriteError" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstWriteError" ((PVar "outputs")) (EApp (EApp (EVar "findMap") (EVar "writeFailure")) (EVar "outputs")))
(DTypeSig false "writeFailure" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "writeFailure" ((PTuple (PVar "path") (PVar "text"))) (EMatch (EApp (EApp (EVar "writeOutput") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EVar "None"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildOk" false) (mem "buildErr" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "baseOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("fs") ((mem "isDir" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false))))
(DUse false (UseGroup ("file") ((mem "read" false) (mem "withReader" false))))
(DUse false (UseGroup ("bytes") ((mem "toArray" false))))
(DUse false (UseGroup ("temp") ((mem "createDirIn" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "placeFile" false) (mem "placeTexts" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false))))
(DTypeSig true "outputPathFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outputPathFault" ((PVar "input") (PVar "out")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "input")) (ELit (LString ".mdk"))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "out")) (EApp (EVar "canonicalOrSelf") (EVar "input"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the program would replace its own source `")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString "`; name another file with `-o`")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "outputFault") (ELit (LString "-o"))) (EVar "out")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "outputFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outputFault" ((PVar "flag") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (ELit (LString ""))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "` is empty; give it the name of a file")))) (EIf (EBinOp "==" (EApp (EVar "isDir") (EVar "out")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: it is a directory; name a file in it with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EBinOp "/=" (EApp (EVar "isDir") (EApp (EVar "dirname") (EVar "out"))) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: there is no directory `"))) (EApp (EVar "$core.display") (EApp (EVar "dirname") (EVar "out")))) (ELit (LString "`; create it, or give `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "` another path")))) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "out")) (EApp (EVar "fileExists") (EVar "out"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "` is a source file, which the program would replace; name another file with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EApp (EVar "holdsOtherThanBuilt") (EVar "out")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "` exists and is not something `medaka build` made; remove it, or name another file with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "linkFault") (EVar "out")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (EVar "out")) (EVar "why")))) (arm (PCon "Ok" PWild) () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "holdsOtherThanBuilt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "holdsOtherThanBuilt" ((PVar "out")) (EMatch (EApp (EVar "statFile") (EVar "out")) (arm (PCon "Ok" (PTuple (PVar "size") PWild (PCon "True") PWild)) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "size") (ELit (LInt 0))) (EBinOp "/=" (EApp (EVar "isSymlink") (EVar "out")) (EApp (EVar "Ok") (EVar "True")))))) (EMatch (EApp (EApp (EVar "withReader") (EVar "out")) (ELam ((PVar "r")) (EApp (EApp (EVar "read") (EVar "r")) (ELit (LInt 4))))) (arm (PCon "Ok" (PVar "head")) () (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EMethodRef "toList") (EApp (EVar "toArray") (EVar "head")))) (EVar "builtHeads")))) (arm (PCon "Err" PWild) () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "builtHeads" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "builtHeads" () (EListLit (EListLit (ELit (LInt 127)) (ELit (LInt 69)) (ELit (LInt 76)) (ELit (LInt 70))) (EListLit (ELit (LInt 207)) (ELit (LInt 250)) (ELit (LInt 237)) (ELit (LInt 254))) (EListLit (ELit (LInt 202)) (ELit (LInt 254)) (ELit (LInt 186)) (ELit (LInt 190))) (EListLit (ELit (LInt 0)) (ELit (LInt 97)) (ELit (LInt 115)) (ELit (LInt 109))) (EListLit (ELit (LInt 66)) (ELit (LInt 67)) (ELit (LInt 192)) (ELit (LInt 222))) (EListLit (ELit (LInt 222)) (ELit (LInt 192)) (ELit (LInt 23)) (ELit (LInt 11)))))
(DTypeSig true "finishedAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "finishedAt" ((PVar "tmpDir") (PVar "outPath") (PVar "make")) (EBlock (DoLet false false (PVar "made") (EIf (EApp (EVar "isSpecial") (EVar "outPath")) (EApp (EVar "Ok") (EVar "outPath")) (EApp (EApp (EVar "stagedName") (EVar "tmpDir")) (EVar "outPath")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "couldNotWrite") (EVar "outPath"))) (EVar "made"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "make") (EVar "path"))) (ELam ((PVar "status")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "path") (EVar "outPath")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "mapErr") (EApp (EVar "couldNotWrite") (EVar "outPath"))) (EApp (EApp (EVar "placeFile") (EVar "path")) (EVar "outPath"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EVar "status"))))))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "Ok" (PVar "status")) () (EApp (EVar "buildOk") (EVar "status")))))))
(DTypeSig false "stagedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "stagedName" ((PVar "tmpDir") (PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "createDirIn") (EVar "tmpDir")))) (ELam ((PVar "dir")) (EApp (EVar "Ok") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EVar "baseOf") (EVar "outPath")))))))
(DTypeSig false "isSpecial" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isSpecial" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PVar "isDirectory") (PVar "isFile") PWild)) () (EApp (EVar "not") (EBinOp "||" (EVar "isDirectory") (EVar "isFile")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "linkFault" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "linkFault" ((PVar "path")) (EMatch (EApp (EVar "isSymlink") (EVar "path")) (arm (PCon "Ok" (PCon "True")) () (EIf (EApp (EVar "keptBySystem") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "path")))) (EApp (EVar "Err") (ELit (LString "it is a symbolic link the system keeps, which a build neither writes through nor removes; name a file"))) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild (PCon "False") PWild)) () (EApp (EVar "Err") (ELit (LString "it is a symbolic link to something other than a file, and a build writes through no link")))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "keptBySystem" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "keptBySystem" ((PVar "holder")) (EApp (EApp (EDictApp "any") (ELam ((PVar "root")) (EBinOp "||" (EBinOp "==" (EVar "holder") (EVar "root")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (EVar "holder"))))) (EListLit (ELit (LString "/dev")) (ELit (LString "/proc")))))
(DTypeSig true "writeOutput" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeOutput" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "linkFault") (EVar "path"))) (ELam (PWild) (EIf (EApp (EVar "isSpecial") (EVar "path")) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")) (EApp (EApp (EVar "mapErr") (EVar "snd")) (EApp (EVar "placeTexts") (EListLit (ETuple (EVar "path") (EVar "text")))))))))
(DTypeSig true "couldNotWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "couldNotWrite" ((PVar "what") (PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not write ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "what")) (EVar "e")))) (ELit (LString ""))))
(DTypeSig true "firstWriteError" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstWriteError" ((PVar "outputs")) (EApp (EApp (EVar "findMap") (EVar "writeFailure")) (EVar "outputs")))
(DTypeSig false "writeFailure" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "writeFailure" ((PTuple (PVar "path") (PVar "text"))) (EMatch (EApp (EApp (EVar "writeOutput") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EVar "None"))))
