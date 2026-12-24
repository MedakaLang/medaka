# META
source_lines=146
stages=DESUGAR,MARK
# SOURCE
-- What `stdlib/fs.mdk` says of the entries a Medaka program cannot make itself: a
-- named pipe, a hard link and a name that is not UTF-8. Native only: other programs
-- make them.

import array as A
import bytes as B
import file as F
import fs.{
  FileKind(..), copyFile, entryKind, walkFiles, walkFilesLenient, walkTree
}
import io.{runVerb}
import io_error.{IoError(..), Kind(..), newAt, toHostText}
import path.{join}
import test.{Expectation, expectAll, expectEqual, fail}
import test_process.{makeSymlink, withScratchDir}

-- An `fs` result with its error as the host spells one.
text : Result IoError a -> Result String a
text result = mapErr toHostText result

-- A lenient walk's answer with each error as the host spells one.
lenientText : (List String, List IoError) -> (List String, List String)
lenientText (files, errors) = (files, map toHostText errors)

-- `ok.txt`, and a file named by the one byte 0xff, which is not UTF-8 and
-- which no `String` can spell, so `sh` makes it and, since `removeTree`
-- leaves such an entry in place, removes it again.
withByteNamedFile : (String -> <Exec "sh", FileRead, FileWrite> Expectation) ->
  <Exec "sh", FileRead, FileWrite> Expectation
withByteNamedFile check = withScratchDir (dir =>
  let script = "printf x > \"$1/$(printf '\\377')\"; printf y > \"$1/ok.txt\""
  match runVerb "sh" ["-c", script, "sh", dir]
    Ok (0, _, _) =>
      let result = check dir
      match runVerb "sh" ["-c", "rm -f \"$1\"/*", "sh", dir]
        Ok (0, _, _) => result
        other => fail "cleanup failed: \{debug other}"
    other => fail "setup failed: \{debug other}")

test "a walk names an entry whose name is not UTF-8 as such, and the lenient walk goes on past it" = withByteNamedFile
  (dir =>
    let said =
      "EILSEQ: \{join dir "\u{fffd}"}: the name of this entry is not UTF-8, so no path names it"
    expectAll [
      expectEqual (Err said) (text (walkFiles dir)),
      expectEqual
        ([join dir "ok.txt"], [said])
        (lenientText (walkFilesLenient dir)),
      expectEqual (Err InvalidData) (mapErr (e => e.kind) (walkFiles dir)),
    ])

test "entryKind of a named pipe is SpecialFile" = withScratchDir (dir =>
  let pipe = join dir "pipe"
  match runVerb "mkfifo" [pipe]
    Ok (0, _, _) => expectEqual (Ok SpecialFile) (text (entryKind pipe))
    other => fail "mkfifo failed: \{debug other}")

-- A pipe reports no size, so a read sized by one would come back empty.
pipedText : String -> String -> <Exec "sh"> Result String String
pipedText pipe text =
  match runVerb "sh" ["-c", "printf '%s' \"$2\" > \"$1\" &", "sh", pipe, text]
    Ok (0, _, _) => Ok text
    other => Err "the writer did not start: \{debug other}"

test "readFile and readFileBytes of a named pipe read what was written to it" = withScratchDir
  (dir =>
    let pipe = join dir "pipe"
    let long = stringConcat (map (n => "line \{n}\n") [1..=3000])
    match runVerb "mkfifo" [pipe]
      Ok (0, _, _) => expectAll [
        expectEqual
          (Ok "three words here")
          (andThen (pipedText pipe "three words here") (_ => readFile pipe)),
        expectEqual
          (Ok long)
          (andThen (pipedText pipe long) (_ => readFile pipe)),
        expectEqual
          (Ok [|0x61, 0x62, 0x63|])
          (andThen (pipedText pipe "abc") (_ => readFileBytes pipe)),
        expectEqual (Ok "") (andThen (pipedText pipe "") (_ => readFile pipe)),
      ]
      other => fail "mkfifo failed: \{debug other}")

test "sameContent of a named pipe is an InvalidInput Err and does not block" = withScratchDir
  (dir =>
    let pipe = join dir "pipe"
    let path = join dir "a.bin"
    match (writeFileBytes path [||], runVerb "mkfifo" [pipe])
      (Ok _, Ok (0, _, _)) =>
        expectEqual
          (Err (newAt pipe InvalidInput "Not a regular file"))
          (F.sameContent path pipe)
      other => fail "setup failed: \{debug other}")

test "walkTree names an entry whose name is not UTF-8 as InvalidData and goes on" = withByteNamedFile
  (dir =>
    let bad = join dir "\u{fffd}"
    expectEqual
      (
        [(join dir "ok.txt", RegularFile)],
        [
          IoError {
            kind = InvalidData,
            code = "EILSEQ",
            subject = Some bad,
            message = "the name of this entry is not UTF-8, so no path names it",
          },
        ],
      )
      (walkTree (_ => True) dir))

copyBinaryAndAliases : String ->
  <Exec "ln", FileRead, FileWrite, FileLink> Expectation
copyBinaryAndAliases dir =
  let src = join dir "source"
  let dst = join dir "destination"
  let link = join dir "hardlink"
  let symlink = join dir "symlink"
  let payload = A.makeWith 140000 (i => i % 256)
  let outcome = do
    () <- writeFileBytes src payload
    () <- mapErr display (copyFile src dst)
    () <- mapErr display (copyFile src src)
    (code, _, err) <- runVerb "ln" [src, link]
    if code /= 0 then
      Err err
    else do
      () <- mapErr display (copyFile src link)
      () <- makeSymlink src symlink
      () <- mapErr display (copyFile src symlink)
      source <- readFileBytes src
      destination <- readFileBytes dst
      linked <- readFileBytes link
      symbolic <- readFileBytes symlink
      Ok (map B.fromArray [source, destination, linked, symbolic])
  expectEqual
    (Ok [
      B.fromArray payload,
      B.fromArray payload,
      B.fromArray payload,
      B.fromArray payload,
    ])
    outcome

test "copyFile preserves binary payload through multiple blocks and aliases" =
  withScratchDir copyBinaryAndAliases
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("file") "F"))
(DUse false (UseGroup ("fs") ((mem "FileKind" true) (mem "copyFile" false) (mem "entryKind" false) (mem "walkFiles" false) (mem "walkFilesLenient" false) (mem "walkTree" false))))
(DUse false (UseGroup ("io") ((mem "runVerb" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" true) (mem "Kind" true) (mem "newAt" false) (mem "toHostText" false))))
(DUse false (UseGroup ("path") ((mem "join" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "makeSymlink" false) (mem "withScratchDir" false))))
(DTypeSig false "text" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))
(DFunDef false "text" ((PVar "result")) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EVar "result")))
(DTypeSig false "lenientText" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lenientText" ((PTuple (PVar "files") (PVar "errors"))) (ETuple (EVar "files") (EApp (EApp (EVar "map") (EVar "toHostText")) (EVar "errors"))))
(DTypeSig false "withByteNamedFile" (TyFun (TyFun (TyCon "String") (TyEffect ((atom "Exec" "sh") "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ((atom "Exec" "sh") "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withByteNamedFile" ((PVar "check")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "script") (ELit (LString "printf x > \"$1/$(printf '\\377')\"; printf y > \"$1/ok.txt\""))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "result") (EApp (EVar "check") (EVar "dir"))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "rm -f \"$1\"/*")) (ELit (LString "sh")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "result")) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "cleanup failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString ""))))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "a walk names an entry whose name is not UTF-8 as such, and the lenient walk goes on past it" (EApp (EVar "withByteNamedFile") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "EILSEQ: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "�"))))) (ELit (LString ": the name of this entry is not UTF-8, so no path names it")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "said"))) (EApp (EVar "text") (EApp (EVar "walkFiles") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "ok.txt")))) (EListLit (EVar "said")))) (EApp (EVar "lenientText") (EApp (EVar "walkFilesLenient") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidData"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "walkFiles") (EVar "dir")))))))))))
(DTest false "entryKind of a named pipe is SpecialFile" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SpecialFile"))) (EApp (EVar "text") (EApp (EVar "entryKind") (EVar "pipe"))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "mkfifo failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTypeSig false "pipedText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ((atom "Exec" "sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "pipedText" ((PVar "pipe") (PVar "text")) (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "printf '%s' \"$2\" > \"$1\" &")) (ELit (LString "sh")) (EVar "pipe") (EVar "text"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Ok") (EVar "text"))) (arm (PVar "other") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the writer did not start: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))
(DTest false "readFile and readFileBytes of a named pipe read what was written to it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoLet false false (PVar "long") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 3000)) true)))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "three words here")))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "three words here")))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "long"))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (EVar "long"))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99))))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "abc")))) (ELam (PWild) (EApp (EVar "readFileBytes") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "")))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe")))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "mkfifo failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "sameContent of a named pipe is an InvalidInput Err and does not block" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.bin")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit)) (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild))) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EApp (EVar "newAt") (EVar "pipe")) (EVar "InvalidInput")) (ELit (LString "Not a regular file"))))) (EApp (EApp (EVar "F.sameContent") (EVar "path")) (EVar "pipe")))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "walkTree names an entry whose name is not UTF-8 as InvalidData and goes on" (EApp (EVar "withByteNamedFile") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "�")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "ok.txt"))) (EVar "RegularFile"))) (EListLit (ERecordCreate "IoError" ((fa "kind" (EVar "InvalidData")) (fa "code" (ELit (LString "EILSEQ"))) (fa "subject" (EApp (EVar "Some") (EVar "bad"))) (fa "message" (ELit (LString "the name of this entry is not UTF-8, so no path names it")))))))) (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir"))))))))
(DTypeSig false "copyBinaryAndAliases" (TyFun (TyCon "String") (TyEffect ((atom "Exec" "ln") "FileRead" "FileWrite" "FileLink") None (TyCon "Expectation"))))
(DFunDef false "copyBinaryAndAliases" ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "source")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "destination")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "hardlink")))) (DoLet false false (PVar "symlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "symlink")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 140000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "src")) (EVar "payload"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "dst")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "src")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (EVar "src") (EVar "link")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") PWild (PVar "err")) () (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "Err") (EVar "err")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "link")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "makeSymlink") (EVar "src")) (EVar "symlink"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "symlink")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "src"))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "dst"))) (ELam ((PVar "destination")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "link"))) (ELam ((PVar "linked")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "symlink"))) (ELam ((PVar "symbolic")) (EApp (EVar "Ok") (EApp (EApp (EVar "map") (EVar "B.fromArray")) (EListLit (EVar "source") (EVar "destination") (EVar "linked") (EVar "symbolic")))))))))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload"))))) (EVar "outcome")))))
(DTest false "copyFile preserves binary payload through multiple blocks and aliases" (EApp (EVar "withScratchDir") (EVar "copyBinaryAndAliases")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("file") "F"))
(DUse false (UseGroup ("fs") ((mem "FileKind" true) (mem "copyFile" false) (mem "entryKind" false) (mem "walkFiles" false) (mem "walkFilesLenient" false) (mem "walkTree" false))))
(DUse false (UseGroup ("io") ((mem "runVerb" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" true) (mem "Kind" true) (mem "newAt" false) (mem "toHostText" false))))
(DUse false (UseGroup ("path") ((mem "join" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "makeSymlink" false) (mem "withScratchDir" false))))
(DTypeSig false "text" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))
(DFunDef false "text" ((PVar "result")) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EVar "result")))
(DTypeSig false "lenientText" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lenientText" ((PTuple (PVar "files") (PVar "errors"))) (ETuple (EVar "files") (EApp (EApp (EMethodRef "map") (EVar "toHostText")) (EVar "errors"))))
(DTypeSig false "withByteNamedFile" (TyFun (TyFun (TyCon "String") (TyEffect ((atom "Exec" "sh") "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ((atom "Exec" "sh") "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withByteNamedFile" ((PVar "check")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "script") (ELit (LString "printf x > \"$1/$(printf '\\377')\"; printf y > \"$1/ok.txt\""))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "result") (EApp (EVar "check") (EVar "dir"))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "rm -f \"$1\"/*")) (ELit (LString "sh")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "result")) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "cleanup failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString ""))))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "a walk names an entry whose name is not UTF-8 as such, and the lenient walk goes on past it" (EApp (EVar "withByteNamedFile") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "EILSEQ: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "�"))))) (ELit (LString ": the name of this entry is not UTF-8, so no path names it")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "said"))) (EApp (EVar "text") (EApp (EVar "walkFiles") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "ok.txt")))) (EListLit (EVar "said")))) (EApp (EVar "lenientText") (EApp (EVar "walkFilesLenient") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidData"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "walkFiles") (EVar "dir")))))))))))
(DTest false "entryKind of a named pipe is SpecialFile" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SpecialFile"))) (EApp (EVar "text") (EApp (EVar "entryKind") (EVar "pipe"))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "mkfifo failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTypeSig false "pipedText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ((atom "Exec" "sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "pipedText" ((PVar "pipe") (PVar "text")) (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "printf '%s' \"$2\" > \"$1\" &")) (ELit (LString "sh")) (EVar "pipe") (EVar "text"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Ok") (EVar "text"))) (arm (PVar "other") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the writer did not start: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))
(DTest false "readFile and readFileBytes of a named pipe read what was written to it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoLet false false (PVar "long") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 3000)) true)))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "three words here")))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "three words here")))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "long"))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (EVar "long"))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99))))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "abc")))) (ELam (PWild) (EApp (EVar "readFileBytes") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "")))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe")))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "mkfifo failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "sameContent of a named pipe is an InvalidInput Err and does not block" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.bin")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit)) (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild))) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EApp (EVar "newAt") (EVar "pipe")) (EVar "InvalidInput")) (ELit (LString "Not a regular file"))))) (EApp (EApp (EVar "F.sameContent") (EVar "path")) (EVar "pipe")))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "walkTree names an entry whose name is not UTF-8 as InvalidData and goes on" (EApp (EVar "withByteNamedFile") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "�")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "ok.txt"))) (EVar "RegularFile"))) (EListLit (ERecordCreate "IoError" ((fa "kind" (EVar "InvalidData")) (fa "code" (ELit (LString "EILSEQ"))) (fa "subject" (EApp (EVar "Some") (EVar "bad"))) (fa "message" (ELit (LString "the name of this entry is not UTF-8, so no path names it")))))))) (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir"))))))))
(DTypeSig false "copyBinaryAndAliases" (TyFun (TyCon "String") (TyEffect ((atom "Exec" "ln") "FileRead" "FileWrite" "FileLink") None (TyCon "Expectation"))))
(DFunDef false "copyBinaryAndAliases" ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "source")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "destination")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "hardlink")))) (DoLet false false (PVar "symlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "symlink")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 140000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "src")) (EVar "payload"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "dst")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "src")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (EVar "src") (EVar "link")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") PWild (PVar "err")) () (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "Err") (EVar "err")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "link")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "makeSymlink") (EVar "src")) (EVar "symlink"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "symlink")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "src"))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "dst"))) (ELam ((PVar "destination")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "link"))) (ELam ((PVar "linked")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "symlink"))) (ELam ((PVar "symbolic")) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (EVar "B.fromArray")) (EListLit (EVar "source") (EVar "destination") (EVar "linked") (EVar "symbolic")))))))))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload"))))) (EVar "outcome")))))
(DTest false "copyFile preserves binary payload through multiple blocks and aliases" (EApp (EVar "withScratchDir") (EVar "copyBinaryAndAliases")))
