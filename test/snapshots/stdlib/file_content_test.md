# META
source_lines=189
stages=DESUGAR,MARK
# SOURCE
-- Tests for `file.sameContent`.
--
-- The tests of its private comparison, with readers that return blocks of
-- different lengths, are in `stdlib/file_test.mdk`.

import array as A
import file.{FileError(..), FileErrorKind(..), sameContent}
import list.{replicate}
import path.{joinPath}
import string.{startsWith}
import test.{Expectation, expectAll, expectEqual, expectFalse, fail, holds}
import test_process.{makeSymlink, withScratchDir}

-- The bytes 0 to 250 over and over, `n` of them.
patterned : Int -> Array Int
patterned n = A.makeWith n (i => i % 251)

-- `arr` with the byte at `at` changed to another value.
changedAt : Int -> Array Int -> Array Int
changedAt at arr =
  A.mapWithIndex (i x => if i == at then (x + 1) % 256 else x) arr

-- The verdict of `sameContent` on two new files holding `x` and `y`.
sameContentOf : String ->
  Array Int ->
  Array Int ->
  <FileRead, FileWrite> Result FileError Bool
sameContentOf dir x y =
  let a = joinPath dir "a.bin"
  let b = joinPath dir "b.bin"
  match (writeFileBytes a x, writeFileBytes b y)
    (Ok _, Ok _) => sameContent a b
    other => Err FileError {
      kind = Other,
      path = dir,
      message = "setup failed: \{debug other}",
    }

-- An `Err` of `kind` about `path`, whose message does not repeat the path.
expectErrAbout : FileErrorKind -> String -> Result FileError Bool -> Expectation
expectErrAbout _ path (Ok verdict) =
  fail "expected an Err about \{path}, got Ok \{debug verdict}"
expectErrAbout kind path (Err e) = expectAll [
  expectEqual kind e.kind,
  expectEqual path e.path,
  expectFalse (startsWith path e.message),
]

-- Larger than two of the 64 KiB blocks `sameContent` asks for.
bigBytes : Array Int
bigBytes = patterned 200000

test "sameContent of two files with equal bytes is Ok True" = withScratchDir
  (dir => expectEqual (Ok True) (sameContentOf dir bigBytes bigBytes))

test "sameContent finds a difference in the first byte" = withScratchDir (dir =>
  expectEqual (Ok False) (sameContentOf dir bigBytes (changedAt 0 bigBytes)))

test "sameContent finds a difference in the middle of a file" = withScratchDir
  (dir =>
    expectEqual
      (Ok False)
      (sameContentOf dir bigBytes (changedAt 100000 bigBytes)))

test "sameContent finds a difference in the last byte" = withScratchDir (dir =>
  expectEqual
    (Ok False)
    (sameContentOf dir bigBytes (changedAt 199999 bigBytes)))

test "sameContent finds a difference in a small file" = withScratchDir (dir =>
  expectEqual (Ok False) (sameContentOf dir [|97, 98, 99|] [|97, 98, 100|]))

test "sameContent of files of different sizes with a common prefix is Ok False" = withScratchDir
  (dir => expectAll [
    expectEqual
      (Ok False)
      (sameContentOf dir bigBytes (A.take 150000 bigBytes)),
    expectEqual (Ok False) (sameContentOf dir (A.take 150000 bigBytes) bigBytes),
  ])

-- Writes `text` to `path` unless it already holds it, so that a second run in
-- another process never truncates a file the first is reading.
holding : (path : String) ->
  String ->
  <FileRead path, FileWrite path> Result String Unit
holding path text =
  if readFile path == Ok text then Ok () else writeFile path text

-- Every other test here computes its paths, and a computed path holds the whole
-- `FileRead` domain. Two literal paths give `sameContent` one grant for each
-- file, and reading the second inside the first one's reader must be within
-- both.
test "sameContent reads both files when each path is a grant of its own" =
  let made = do
    () <- holding "/tmp/medaka_fs_content_grant_a.txt" "the same\n"
    () <- holding "/tmp/medaka_fs_content_grant_b.txt" "the same\n"
    holding "/tmp/medaka_fs_content_grant_c.txt" "another\n"
  expectAll [
    expectEqual (Ok ()) made,
    expectEqual
      (Ok True)
      (sameContent
        "/tmp/medaka_fs_content_grant_a.txt"
        "/tmp/medaka_fs_content_grant_b.txt"),
    expectEqual
      (Ok False)
      (sameContent
        "/tmp/medaka_fs_content_grant_a.txt"
        "/tmp/medaka_fs_content_grant_c.txt"),
  ]

test "sameContent of two empty files is Ok True" =
  withScratchDir (dir => expectEqual (Ok True) (sameContentOf dir [||] [||]))

test "sameContent of an empty file and a file of one byte is Ok False" = withScratchDir
  (dir => expectAll [
    expectEqual (Ok False) (sameContentOf dir [||] [|0|]),
    expectEqual (Ok False) (sameContentOf dir [|0|] [||]),
  ])

test "sameContent of a file against itself is Ok True" = withScratchDir (dir =>
  let path = joinPath dir "a.bin"
  match writeFileBytes path bigBytes
    Err e => fail "setup failed: \{e}"
    Ok _ => expectEqual (Ok True) (sameContent path path))

test "sameContent of a file against a link to it is Ok True" = withScratchDir
  (dir =>
    let path = joinPath dir "a.bin"
    let link = joinPath dir "link"
    match (writeFileBytes path bigBytes, makeSymlink path link)
      (Ok _, Ok _) => expectAll [
        expectEqual (Ok True) (sameContent path link),
        expectEqual (Ok True) (sameContent link path),
      ]
      other => fail "setup failed: \{debug other}")

test "sameContent of a directory is a WrongKind Err naming it, on either side" = withScratchDir
  (dir =>
    let path = joinPath dir "a.bin"
    match writeFileBytes path [|1|]
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectErrAbout WrongKind dir (sameContent dir path),
        expectErrAbout WrongKind dir (sameContent path dir),
      ])

test "sameContent of a missing path is a NotFound Err naming it, on either side" = withScratchDir
  (dir =>
    let path = joinPath dir "a.bin"
    let absent = joinPath dir "absent"
    match writeFileBytes path [|1|]
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectErrAbout NotFound absent (sameContent absent path),
        expectErrAbout NotFound absent (sameContent path absent),
      ])

-- How many descriptors this process holds, where the host lists them.
openDescriptors : Unit -> <FileRead> Option Int
openDescriptors () = match listDir "/proc/self/fd"
  Ok names => Some (length names)
  Err _ => None

test "sameContent closes both readers whether the files match or differ" = withScratchDir
  (dir =>
    let a = joinPath dir "a.bin"
    let b = joinPath dir "b.bin"
    let c = joinPath dir "c.bin"
    match (
      writeFileBytes a bigBytes,
      writeFileBytes b bigBytes,
      writeFileBytes c (changedAt 70000 bigBytes),
    )
      (Ok _, Ok _, Ok _) =>
        let before = openDescriptors ()
        let verdicts =
          map (_ => (sameContent a b, sameContent a c)) (replicate 20 ())
        expectAll [
          expectEqual (replicate 20 (Ok True, Ok False)) verdicts,
          expectEqual before (openDescriptors ()),
        ]
      other => fail "setup failed: \{debug other}")

prop "sameContent agrees with == on the bytes" (xs : List Int) (ys : List Int) (same : Bool) =
  let x = A.fromList (map (n => bitAnd n 255) xs)
  let y = if same then x else A.fromList (map (n => bitAnd n 255) ys)
  holds
    (withScratchDir (dir => expectEqual (Ok (x == y)) (sameContentOf dir x y)))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("file") ((mem "FileError" true) (mem "FileErrorKind" true) (mem "sameContent" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("path") ((mem "joinPath" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "fail" false) (mem "holds" false))))
(DUse false (UseGroup ("test_process") ((mem "makeSymlink" false) (mem "withScratchDir" false))))
(DTypeSig false "patterned" (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "patterned" ((PVar "n")) (EApp (EApp (EVar "A.makeWith") (EVar "n")) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 251))))))
(DTypeSig false "changedAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Int")))))
(DFunDef false "changedAt" ((PVar "at") (PVar "arr")) (EApp (EApp (EVar "A.mapWithIndex") (ELam ((PVar "i") (PVar "x")) (EIf (EBinOp "==" (EVar "i") (EVar "at")) (EBinOp "%" (EBinOp "+" (EVar "x") (ELit (LInt 1))) (ELit (LInt 256))) (EVar "x")))) (EVar "arr")))
(DTypeSig false "sameContentOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool")))))))
(DFunDef false "sameContentOf" ((PVar "dir") (PVar "x") (PVar "y")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "b.bin")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "a")) (EVar "x")) (EApp (EApp (EVar "writeFileBytes") (EVar "b")) (EVar "y"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EApp (EVar "sameContent") (EVar "a")) (EVar "b"))) (arm (PVar "other") () (EApp (EVar "Err") (ERecordCreate "FileError" ((fa "kind" (EVar "Other")) (fa "path" (EVar "dir")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString ""))))))))))))
(DTypeSig false "expectErrAbout" (TyFun (TyCon "FileErrorKind") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool")) (TyCon "Expectation")))))
(DFunDef false "expectErrAbout" (PWild (PVar "path") (PCon "Ok" (PVar "verdict"))) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected an Err about ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ", got Ok "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "verdict")))) (ELit (LString "")))))
(DFunDef false "expectErrAbout" ((PVar "kind") (PVar "path") (PCon "Err" (PVar "e"))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "kind")) (EFieldAccess (EVar "e") "kind")) (EApp (EApp (EVar "expectEqual") (EVar "path")) (EFieldAccess (EVar "e") "path")) (EApp (EVar "expectFalse") (EApp (EApp (EVar "startsWith") (EVar "path")) (EFieldAccess (EVar "e") "message"))))))
(DTypeSig false "bigBytes" (TyApp (TyCon "Array") (TyCon "Int")))
(DFunDef false "bigBytes" () (EApp (EVar "patterned") (ELit (LInt 200000))))
(DTest false "sameContent of two files with equal bytes is Ok True" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "bigBytes")) (EVar "bigBytes"))))))
(DTest false "sameContent finds a difference in the first byte" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "bigBytes")) (EApp (EApp (EVar "changedAt") (ELit (LInt 0))) (EVar "bigBytes")))))))
(DTest false "sameContent finds a difference in the middle of a file" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "bigBytes")) (EApp (EApp (EVar "changedAt") (ELit (LInt 100000))) (EVar "bigBytes")))))))
(DTest false "sameContent finds a difference in the last byte" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "bigBytes")) (EApp (EApp (EVar "changedAt") (ELit (LInt 199999))) (EVar "bigBytes")))))))
(DTest false "sameContent finds a difference in a small file" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EArrayLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99)))) (EArrayLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 100))))))))
(DTest false "sameContent of files of different sizes with a common prefix is Ok False" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "bigBytes")) (EApp (EApp (EVar "A.take") (ELit (LInt 150000))) (EVar "bigBytes")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EApp (EApp (EVar "A.take") (ELit (LInt 150000))) (EVar "bigBytes"))) (EVar "bigBytes"))))))))
(DTypeSig false "holding" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileRead" (name "path")) (atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "holding" ((PVar "path") (PVar "text")) (EIf (EBinOp "==" (EApp (EVar "readFile") (EVar "path")) (EApp (EVar "Ok") (EVar "text"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text"))))
(DTest false "sameContent reads both files when each path is a grant of its own" (EBlock (DoLet false false (PVar "made") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "holding") (ELit (LString "/tmp/medaka_fs_content_grant_a.txt"))) (ELit (LString "the same\n")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "holding") (ELit (LString "/tmp/medaka_fs_content_grant_b.txt"))) (ELit (LString "the same\n")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "holding") (ELit (LString "/tmp/medaka_fs_content_grant_c.txt"))) (ELit (LString "another\n")))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "made")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "sameContent") (ELit (LString "/tmp/medaka_fs_content_grant_a.txt"))) (ELit (LString "/tmp/medaka_fs_content_grant_b.txt")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EVar "sameContent") (ELit (LString "/tmp/medaka_fs_content_grant_a.txt"))) (ELit (LString "/tmp/medaka_fs_content_grant_c.txt")))))))))
(DTest false "sameContent of two empty files is Ok True" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EArrayLit)) (EArrayLit))))))
(DTest false "sameContent of an empty file and a file of one byte is Ok False" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EArrayLit)) (EArrayLit (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EArrayLit (ELit (LInt 0)))) (EArrayLit))))))))
(DTest false "sameContent of a file against itself is Ok True" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "bigBytes")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "sameContent") (EVar "path")) (EVar "path"))))))))))
(DTest false "sameContent of a file against a link to it is Ok True" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "link")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "bigBytes")) (EApp (EApp (EVar "makeSymlink") (EVar "path")) (EVar "link"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "sameContent") (EVar "path")) (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "sameContent") (EVar "link")) (EVar "path")))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "sameContent of a directory is a WrongKind Err naming it, on either side" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 1)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "expectErrAbout") (EVar "WrongKind")) (EVar "dir")) (EApp (EApp (EVar "sameContent") (EVar "dir")) (EVar "path"))) (EApp (EApp (EApp (EVar "expectErrAbout") (EVar "WrongKind")) (EVar "dir")) (EApp (EApp (EVar "sameContent") (EVar "path")) (EVar "dir"))))))))))))
(DTest false "sameContent of a missing path is a NotFound Err naming it, on either side" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "absent") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 1)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "expectErrAbout") (EVar "NotFound")) (EVar "absent")) (EApp (EApp (EVar "sameContent") (EVar "absent")) (EVar "path"))) (EApp (EApp (EApp (EVar "expectErrAbout") (EVar "NotFound")) (EVar "absent")) (EApp (EApp (EVar "sameContent") (EVar "path")) (EVar "absent"))))))))))))
(DTypeSig false "openDescriptors" (TyFun (TyCon "Unit") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "openDescriptors" ((PLit LUnit)) (EMatch (EApp (EVar "listDir") (ELit (LString "/proc/self/fd"))) (arm (PCon "Ok" (PVar "names")) () (EApp (EVar "Some") (EApp (EVar "length") (EVar "names")))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTest false "sameContent closes both readers whether the files match or differ" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "b.bin")))) (DoLet false false (PVar "c") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "c.bin")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "a")) (EVar "bigBytes")) (EApp (EApp (EVar "writeFileBytes") (EVar "b")) (EVar "bigBytes")) (EApp (EApp (EVar "writeFileBytes") (EVar "c")) (EApp (EApp (EVar "changedAt") (ELit (LInt 70000))) (EVar "bigBytes")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "before") (EApp (EVar "openDescriptors") (ELit LUnit))) (DoLet false false (PVar "verdicts") (EApp (EApp (EVar "map") (ELam (PWild) (ETuple (EApp (EApp (EVar "sameContent") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "sameContent") (EVar "a")) (EVar "c"))))) (EApp (EApp (EVar "replicate") (ELit (LInt 20))) (ELit LUnit)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "replicate") (ELit (LInt 20))) (ETuple (EApp (EVar "Ok") (EVar "True")) (EApp (EVar "Ok") (EVar "False"))))) (EVar "verdicts")) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EVar "openDescriptors") (ELit LUnit)))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DProp false "sameContent agrees with == on the bytes" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int"))) (pp "same" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "x") (EApp (EVar "A.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 255))))) (EVar "xs")))) (DoLet false false (PVar "y") (EIf (EVar "same") (EVar "x") (EApp (EVar "A.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 255))))) (EVar "ys"))))) (DoExpr (EApp (EVar "holds") (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EBinOp "==" (EVar "x") (EVar "y")))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "x")) (EVar "y")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("file") ((mem "FileError" true) (mem "FileErrorKind" true) (mem "sameContent" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("path") ((mem "joinPath" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "fail" false) (mem "holds" false))))
(DUse false (UseGroup ("test_process") ((mem "makeSymlink" false) (mem "withScratchDir" false))))
(DTypeSig false "patterned" (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "patterned" ((PVar "n")) (EApp (EApp (EVar "A.makeWith") (EVar "n")) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 251))))))
(DTypeSig false "changedAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Int")))))
(DFunDef false "changedAt" ((PVar "at") (PVar "arr")) (EApp (EApp (EVar "A.mapWithIndex") (ELam ((PVar "i") (PVar "x")) (EIf (EBinOp "==" (EVar "i") (EVar "at")) (EBinOp "%" (EBinOp "+" (EVar "x") (ELit (LInt 1))) (ELit (LInt 256))) (EVar "x")))) (EVar "arr")))
(DTypeSig false "sameContentOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool")))))))
(DFunDef false "sameContentOf" ((PVar "dir") (PVar "x") (PVar "y")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "b.bin")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "a")) (EVar "x")) (EApp (EApp (EVar "writeFileBytes") (EVar "b")) (EVar "y"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EApp (EVar "sameContent") (EVar "a")) (EVar "b"))) (arm (PVar "other") () (EApp (EVar "Err") (ERecordCreate "FileError" ((fa "kind" (EVar "Other")) (fa "path" (EVar "dir")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString ""))))))))))))
(DTypeSig false "expectErrAbout" (TyFun (TyCon "FileErrorKind") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool")) (TyCon "Expectation")))))
(DFunDef false "expectErrAbout" (PWild (PVar "path") (PCon "Ok" (PVar "verdict"))) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected an Err about ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ", got Ok "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "verdict")))) (ELit (LString "")))))
(DFunDef false "expectErrAbout" ((PVar "kind") (PVar "path") (PCon "Err" (PVar "e"))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "kind")) (EFieldAccess (EVar "e") "kind")) (EApp (EApp (EVar "expectEqual") (EVar "path")) (EFieldAccess (EVar "e") "path")) (EApp (EVar "expectFalse") (EApp (EApp (EVar "startsWith") (EVar "path")) (EFieldAccess (EVar "e") "message"))))))
(DTypeSig false "bigBytes" (TyApp (TyCon "Array") (TyCon "Int")))
(DFunDef false "bigBytes" () (EApp (EVar "patterned") (ELit (LInt 200000))))
(DTest false "sameContent of two files with equal bytes is Ok True" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "bigBytes")) (EVar "bigBytes"))))))
(DTest false "sameContent finds a difference in the first byte" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "bigBytes")) (EApp (EApp (EVar "changedAt") (ELit (LInt 0))) (EVar "bigBytes")))))))
(DTest false "sameContent finds a difference in the middle of a file" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "bigBytes")) (EApp (EApp (EVar "changedAt") (ELit (LInt 100000))) (EVar "bigBytes")))))))
(DTest false "sameContent finds a difference in the last byte" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "bigBytes")) (EApp (EApp (EVar "changedAt") (ELit (LInt 199999))) (EVar "bigBytes")))))))
(DTest false "sameContent finds a difference in a small file" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EArrayLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99)))) (EArrayLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 100))))))))
(DTest false "sameContent of files of different sizes with a common prefix is Ok False" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "bigBytes")) (EApp (EApp (EVar "A.take") (ELit (LInt 150000))) (EVar "bigBytes")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EApp (EApp (EVar "A.take") (ELit (LInt 150000))) (EVar "bigBytes"))) (EVar "bigBytes"))))))))
(DTypeSig false "holding" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileRead" (name "path")) (atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "holding" ((PVar "path") (PVar "text")) (EIf (EBinOp "==" (EApp (EVar "readFile") (EVar "path")) (EApp (EVar "Ok") (EVar "text"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text"))))
(DTest false "sameContent reads both files when each path is a grant of its own" (EBlock (DoLet false false (PVar "made") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "holding") (ELit (LString "/tmp/medaka_fs_content_grant_a.txt"))) (ELit (LString "the same\n")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "holding") (ELit (LString "/tmp/medaka_fs_content_grant_b.txt"))) (ELit (LString "the same\n")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "holding") (ELit (LString "/tmp/medaka_fs_content_grant_c.txt"))) (ELit (LString "another\n")))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "made")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "sameContent") (ELit (LString "/tmp/medaka_fs_content_grant_a.txt"))) (ELit (LString "/tmp/medaka_fs_content_grant_b.txt")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EVar "sameContent") (ELit (LString "/tmp/medaka_fs_content_grant_a.txt"))) (ELit (LString "/tmp/medaka_fs_content_grant_c.txt")))))))))
(DTest false "sameContent of two empty files is Ok True" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EArrayLit)) (EArrayLit))))))
(DTest false "sameContent of an empty file and a file of one byte is Ok False" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EArrayLit)) (EArrayLit (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EArrayLit (ELit (LInt 0)))) (EArrayLit))))))))
(DTest false "sameContent of a file against itself is Ok True" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "bigBytes")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "sameContent") (EVar "path")) (EVar "path"))))))))))
(DTest false "sameContent of a file against a link to it is Ok True" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "link")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "bigBytes")) (EApp (EApp (EVar "makeSymlink") (EVar "path")) (EVar "link"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "sameContent") (EVar "path")) (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "sameContent") (EVar "link")) (EVar "path")))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "sameContent of a directory is a WrongKind Err naming it, on either side" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 1)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "expectErrAbout") (EVar "WrongKind")) (EVar "dir")) (EApp (EApp (EVar "sameContent") (EVar "dir")) (EVar "path"))) (EApp (EApp (EApp (EVar "expectErrAbout") (EVar "WrongKind")) (EVar "dir")) (EApp (EApp (EVar "sameContent") (EVar "path")) (EVar "dir"))))))))))))
(DTest false "sameContent of a missing path is a NotFound Err naming it, on either side" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "absent") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 1)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "expectErrAbout") (EVar "NotFound")) (EVar "absent")) (EApp (EApp (EVar "sameContent") (EVar "absent")) (EVar "path"))) (EApp (EApp (EApp (EVar "expectErrAbout") (EVar "NotFound")) (EVar "absent")) (EApp (EApp (EVar "sameContent") (EVar "path")) (EVar "absent"))))))))))))
(DTypeSig false "openDescriptors" (TyFun (TyCon "Unit") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "openDescriptors" ((PLit LUnit)) (EMatch (EApp (EVar "listDir") (ELit (LString "/proc/self/fd"))) (arm (PCon "Ok" (PVar "names")) () (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "names")))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTest false "sameContent closes both readers whether the files match or differ" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "b.bin")))) (DoLet false false (PVar "c") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "c.bin")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "a")) (EVar "bigBytes")) (EApp (EApp (EVar "writeFileBytes") (EVar "b")) (EVar "bigBytes")) (EApp (EApp (EVar "writeFileBytes") (EVar "c")) (EApp (EApp (EVar "changedAt") (ELit (LInt 70000))) (EVar "bigBytes")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "before") (EApp (EVar "openDescriptors") (ELit LUnit))) (DoLet false false (PVar "verdicts") (EApp (EApp (EMethodRef "map") (ELam (PWild) (ETuple (EApp (EApp (EVar "sameContent") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "sameContent") (EVar "a")) (EVar "c"))))) (EApp (EApp (EVar "replicate") (ELit (LInt 20))) (ELit LUnit)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "replicate") (ELit (LInt 20))) (ETuple (EApp (EVar "Ok") (EVar "True")) (EApp (EVar "Ok") (EVar "False"))))) (EVar "verdicts")) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EVar "openDescriptors") (ELit LUnit)))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DProp false "sameContent agrees with == on the bytes" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int"))) (pp "same" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "x") (EApp (EVar "A.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 255))))) (EVar "xs")))) (DoLet false false (PVar "y") (EIf (EVar "same") (EVar "x") (EApp (EVar "A.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 255))))) (EVar "ys"))))) (DoExpr (EApp (EVar "holds") (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EBinOp "==" (EVar "x") (EVar "y")))) (EApp (EApp (EApp (EVar "sameContentOf") (EVar "dir")) (EVar "x")) (EVar "y")))))))))
