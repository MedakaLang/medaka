# META
source_lines=78
stages=DESUGAR,MARK
# SOURCE
-- A check of many files: `medaka check <dir>`, `medaka check a.mdk b.mdk` and
-- `medaka check` with no target.  Each file is checked by a `medaka check` of
-- its own, run as a child, so a file's check is the one `medaka check <file>`
-- gives and the files are checked side by side.
import driver.cli_diagnostics.{dieMsg}
import driver.search_roots.{findProjectRoot}
import list.{last, zipWith}
import support.cli_targets.{expandLintTarget}
import support.path.{canonicalOrSelf}
import support.stage_count.{stageExit}
import support.util.{filterList, listLen, splitNl, startsWith}
import test_process.{testJobs}

-- `medaka check` with no target checks the project around the cwd: the
-- nearest directory above it holding a `medaka.toml`, as `medaka test` finds
-- it.  The chosen root goes to stderr, because a run started in a
-- subdirectory checks more than that subdirectory.
export
runCheckProjectCmd : CheckFlags -> <IO> Unit
runCheckProjectCmd flags =
  let cwd = canonicalOrSelf "."
  match findProjectRoot cwd
    None =>
      dieMsg
        "medaka check: no target given and no medaka.toml in \{cwd} or any directory above it; pass a file.mdk or directory target, or run inside a project"
    Some root =>
      ePutStrLn "medaka check: no target given; checking the project at \{root}"
      runCheckManyTargets flags [root]

-- The flags a multi-file check hands each child, and whether a clean file's
-- scheme dump is shown (`--types`) or only its `-- file: ok (…)` line.
public export data CheckFlags = CheckFlags {
  cfTypes : Bool,
  cfArgs : List String,
}

-- Checks every `.mdk` file under the targets, each in a child `medaka check`
-- run in parallel, then prints one total and exits 1 if any file failed.  A
-- failing file's diagnostics are shown as the child wrote them.
export
runCheckManyTargets : CheckFlags -> List String -> <IO> Unit
runCheckManyTargets flags targets = match flatMap expandLintTarget targets
  [] => dieMsg "medaka check: no .mdk files found"
  files =>
    let results =
      runCommandBatch
        (executablePath ())
        (testJobs ())
        (map (f => ["check"] ++ flags.cfArgs ++ [f]) files)
    let failed =
      listLen
        (filterList
          not
          (zipWith (checkChildReport flags.cfTypes) files results))
    let total = listLen files
    if failed == 0 then
      putStrLn "-- checked \{intToString total} file(s): all ok"
    else
      putStrLn
        "-- checked \{intToString total} file(s): \{intToString failed} with errors"
      stageExit 1

-- Shows one child check's outcome and says whether the file passed.
checkChildReport : Bool ->
  String ->
  Result String (Int, String, String) ->
  <IO> Bool
checkChildReport types file (Ok (code, out, err)) =
  ePutStr err
  let okLines = filterList (startsWith "-- ") (splitNl out)
  if code /= 0 || types then
    putStr out
  else
    putStrLn (optionOr "-- \{file}: ok" (last okLines))
  code == 0
checkChildReport _ file (Err e) =
  ePutStrLn "medaka check: \{file}: \{e}"
  False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "expandLintTarget" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("test_process") ((mem "testJobs" false))))
(DTypeSig true "runCheckProjectCmd" (TyFun (TyCon "CheckFlags") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckProjectCmd" ((PVar "flags")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given and no medaka.toml in ")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString " or any directory above it; pass a file.mdk or directory target, or run inside a project"))))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given; checking the project at ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "runCheckManyTargets") (EVar "flags")) (EListLit (EVar "root"))))))))))
(DData Public "CheckFlags" () ((variant "CheckFlags" (ConNamed (field "cfTypes" (TyCon "Bool")) (field "cfArgs" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "runCheckManyTargets" (TyFun (TyCon "CheckFlags") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runCheckManyTargets" ((PVar "flags") (PVar "targets")) (EMatch (EApp (EApp (EVar "flatMap") (EVar "expandLintTarget")) (EVar "targets")) (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka check: no .mdk files found")))) (arm (PVar "files") () (EBlock (DoLet false false (PVar "results") (EApp (EApp (EApp (EVar "runCommandBatch") (EApp (EVar "executablePath") (ELit LUnit))) (EApp (EVar "testJobs") (ELit LUnit))) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "check"))) (EFieldAccess (EVar "flags") "cfArgs")) (EListLit (EVar "f"))))) (EVar "files")))) (DoLet false false (PVar "failed") (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "not")) (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "checkChildReport") (EFieldAccess (EVar "flags") "cfTypes"))) (EVar "files")) (EVar "results"))))) (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "files"))) (DoExpr (EIf (EBinOp "==" (EVar "failed") (ELit (LInt 0))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): all ok")))) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " with errors"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))))))
(DTypeSig false "checkChildReport" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "checkChildReport" ((PVar "types") (PVar "file") (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err")))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "err"))) (DoLet false false (PVar "okLines") (EApp (EApp (EVar "filterList") (EApp (EVar "startsWith") (ELit (LString "-- ")))) (EApp (EVar "splitNl") (EVar "out")))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EVar "types")) (EApp (EVar "putStr") (EVar "out")) (EApp (EVar "putStrLn") (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": ok")))) (EApp (EVar "last") (EVar "okLines")))))) (DoExpr (EBinOp "==" (EVar "code") (ELit (LInt 0))))))
(DFunDef false "checkChildReport" (PWild (PVar "file") (PCon "Err" (PVar "e"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EVar "False"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "expandLintTarget" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("test_process") ((mem "testJobs" false))))
(DTypeSig true "runCheckProjectCmd" (TyFun (TyCon "CheckFlags") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckProjectCmd" ((PVar "flags")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given and no medaka.toml in ")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString " or any directory above it; pass a file.mdk or directory target, or run inside a project"))))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given; checking the project at ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "runCheckManyTargets") (EVar "flags")) (EListLit (EVar "root"))))))))))
(DData Public "CheckFlags" () ((variant "CheckFlags" (ConNamed (field "cfTypes" (TyCon "Bool")) (field "cfArgs" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "runCheckManyTargets" (TyFun (TyCon "CheckFlags") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runCheckManyTargets" ((PVar "flags") (PVar "targets")) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "expandLintTarget")) (EVar "targets")) (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka check: no .mdk files found")))) (arm (PVar "files") () (EBlock (DoLet false false (PVar "results") (EApp (EApp (EApp (EVar "runCommandBatch") (EApp (EVar "executablePath") (ELit LUnit))) (EApp (EVar "testJobs") (ELit LUnit))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "check"))) (EFieldAccess (EVar "flags") "cfArgs")) (EListLit (EVar "f"))))) (EVar "files")))) (DoLet false false (PVar "failed") (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "not")) (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "checkChildReport") (EFieldAccess (EVar "flags") "cfTypes"))) (EVar "files")) (EVar "results"))))) (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "files"))) (DoExpr (EIf (EBinOp "==" (EVar "failed") (ELit (LInt 0))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): all ok")))) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " with errors"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))))))
(DTypeSig false "checkChildReport" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "checkChildReport" ((PVar "types") (PVar "file") (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err")))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "err"))) (DoLet false false (PVar "okLines") (EApp (EApp (EVar "filterList") (EApp (EVar "startsWith") (ELit (LString "-- ")))) (EApp (EVar "splitNl") (EVar "out")))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EVar "types")) (EApp (EVar "putStr") (EVar "out")) (EApp (EVar "putStrLn") (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": ok")))) (EApp (EVar "last") (EVar "okLines")))))) (DoExpr (EBinOp "==" (EVar "code") (ELit (LInt 0))))))
(DFunDef false "checkChildReport" (PWild (PVar "file") (PCon "Err" (PVar "e"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EVar "False"))))
