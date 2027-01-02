# META
source_lines=124
stages=DESUGAR,MARK
# SOURCE
-- A check of many files: `medaka check <dir>`, `medaka check a.mdk b.mdk` and
-- `medaka check` with no target.  Each file is checked by a `medaka check` of
-- its own, run as a child, so a file's check is the one `medaka check <file>`
-- gives and the files are checked side by side.
import driver.cli_diagnostics.{dieMsg}
import driver.search_roots.{findProjectRoot}
import list.{last, reverse, zip}
import set.{Set}
import support.cli_targets.{expandLintTarget}
import support.path.{canonicalOrSelf}
import support.stage_count.{stageExit}
import support.util.{filterList, joinWith, listLen, splitNl, startsWith}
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
-- failing file's diagnostics are shown as the child wrote them, each once: the
-- mistake of one module is in the answer of every file that imports it.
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
    let failed = reportChildren flags.cfTypes Set.empty 0 (zip files results)
    let total = listLen files
    if failed == 0 then
      putStrLn "-- checked \{intToString total} file(s): all ok"
    else
      putStrLn
        "-- checked \{intToString total} file(s): \{intToString failed} with errors"
      stageExit 1

-- Shows each child's outcome and counts the files that failed.  [shown] holds the
-- diagnostics printed so far.
reportChildren : Bool ->
  Set String ->
  Int ->
  List (String, Result String (Int, String, String)) ->
  <IO> Int
reportChildren _ _ failed [] = failed
reportChildren types shown failed ((file, child) :: rest) =
  let blocks = result (_ => []) ((_, _, err) => diagnosticBlocks err) child
  let fresh = filterList (b => not (Set.has b shown)) blocks
  let passed =
    checkChildReport
      types
      file
      fresh
      (isEmpty fresh && not (isEmpty blocks))
      child
  reportChildren
    types
    (fold (flip Set.insert) shown fresh)
    (if passed then failed else failed + 1)
    rest

-- The diagnostics of a human report, each with the lines under it.
export
diagnosticBlocks : String -> List String
diagnosticBlocks report = blocksOnto [] [] (splitNl report)

blocksOnto : List String -> List String -> List String -> List String
blocksOnto done current [] = reverse (closeBlock current done)
blocksOnto done current [""] = blocksOnto done current []
blocksOnto done current (l :: rest)
  | startsWith "error: " l || startsWith "warning: " l =
    blocksOnto (closeBlock current done) [l] rest
  | otherwise = blocksOnto done (l :: current) rest

closeBlock : List String -> List String -> List String
closeBlock current done = match joinWith "\n" (reverse current)
  "" => done
  block => block :: done

-- Shows one child check's outcome and says whether the file passed.  [fresh] are
-- its diagnostics no earlier file showed; [told] says that it had some and an
-- earlier file showed them all.
checkChildReport : Bool ->
  String ->
  List String ->
  Bool ->
  Result String (Int, String, String) ->
  <IO> Bool
checkChildReport types file fresh told (Ok (code, out, _)) =
  each ePutStrLn fresh
  if told && code /= 0 then
    ePutStrLn "-- \{file}: nothing beyond the errors above"
  let okLines = filterList (startsWith "-- ") (splitNl out)
  if code /= 0 || types then
    putStr out
  else
    putStrLn (optionOr "-- \{file}: ok" (last okLines))
  code == 0
checkChildReport _ file _ _ (Err e) =
  ePutStrLn "medaka check: \{file}: \{e}"
  False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("set") ((mem "Set" false))))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("support" "cli_targets") ((mem "expandLintTarget" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "joinWith" false) (mem "listLen" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("test_process") ((mem "testJobs" false))))
(DTypeSig true "runCheckProjectCmd" (TyFun (TyCon "CheckFlags") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckProjectCmd" ((PVar "flags")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given and no medaka.toml in ")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString " or any directory above it; pass a file.mdk or directory target, or run inside a project"))))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given; checking the project at ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "runCheckManyTargets") (EVar "flags")) (EListLit (EVar "root"))))))))))
(DData Public "CheckFlags" () ((variant "CheckFlags" (ConNamed (field "cfTypes" (TyCon "Bool")) (field "cfArgs" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "runCheckManyTargets" (TyFun (TyCon "CheckFlags") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runCheckManyTargets" ((PVar "flags") (PVar "targets")) (EMatch (EApp (EApp (EVar "flatMap") (EVar "expandLintTarget")) (EVar "targets")) (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka check: no .mdk files found")))) (arm (PVar "files") () (EBlock (DoLet false false (PVar "results") (EApp (EApp (EApp (EVar "runCommandBatch") (EApp (EVar "executablePath") (ELit LUnit))) (EApp (EVar "testJobs") (ELit LUnit))) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "check"))) (EFieldAccess (EVar "flags") "cfArgs")) (EListLit (EVar "f"))))) (EVar "files")))) (DoLet false false (PVar "failed") (EApp (EApp (EApp (EApp (EVar "reportChildren") (EFieldAccess (EVar "flags") "cfTypes")) (EVar "Set.empty")) (ELit (LInt 0))) (EApp (EApp (EVar "zip") (EVar "files")) (EVar "results")))) (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "files"))) (DoExpr (EIf (EBinOp "==" (EVar "failed") (ELit (LInt 0))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): all ok")))) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " with errors"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))))))
(DTypeSig false "reportChildren" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))) (TyEffect ("IO") None (TyCon "Int")))))))
(DFunDef false "reportChildren" (PWild PWild (PVar "failed") (PList)) (EVar "failed"))
(DFunDef false "reportChildren" ((PVar "types") (PVar "shown") (PVar "failed") (PCons (PTuple (PVar "file") (PVar "child")) (PVar "rest"))) (EBlock (DoLet false false (PVar "blocks") (EApp (EApp (EApp (EVar "result") (ELam (PWild) (EListLit))) (ELam ((PTuple PWild PWild (PVar "err"))) (EApp (EVar "diagnosticBlocks") (EVar "err")))) (EVar "child"))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EVar "b")) (EVar "shown"))))) (EVar "blocks"))) (DoLet false false (PVar "passed") (EApp (EApp (EApp (EApp (EApp (EVar "checkChildReport") (EVar "types")) (EVar "file")) (EVar "fresh")) (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "fresh")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "blocks"))))) (EVar "child"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reportChildren") (EVar "types")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "flip") (EVar "Set.insert"))) (EVar "shown")) (EVar "fresh"))) (EIf (EVar "passed") (EVar "failed") (EBinOp "+" (EVar "failed") (ELit (LInt 1))))) (EVar "rest")))))
(DTypeSig true "diagnosticBlocks" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "diagnosticBlocks" ((PVar "report")) (EApp (EApp (EApp (EVar "blocksOnto") (EListLit)) (EListLit)) (EApp (EVar "splitNl") (EVar "report"))))
(DTypeSig false "blocksOnto" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "blocksOnto" ((PVar "done") (PVar "current") (PList)) (EApp (EVar "reverse") (EApp (EApp (EVar "closeBlock") (EVar "current")) (EVar "done"))))
(DFunDef false "blocksOnto" ((PVar "done") (PVar "current") (PList (PLit (LString "")))) (EApp (EApp (EApp (EVar "blocksOnto") (EVar "done")) (EVar "current")) (EListLit)))
(DFunDef false "blocksOnto" ((PVar "done") (PVar "current") (PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "error: "))) (EVar "l")) (EApp (EApp (EVar "startsWith") (ELit (LString "warning: "))) (EVar "l"))) (EApp (EApp (EApp (EVar "blocksOnto") (EApp (EApp (EVar "closeBlock") (EVar "current")) (EVar "done"))) (EListLit (EVar "l"))) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "blocksOnto") (EVar "done")) (EBinOp "::" (EVar "l") (EVar "current"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "closeBlock" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "closeBlock" ((PVar "current") (PVar "done")) (EMatch (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EVar "reverse") (EVar "current"))) (arm (PLit (LString "")) () (EVar "done")) (arm (PVar "block") () (EBinOp "::" (EVar "block") (EVar "done")))))
(DTypeSig false "checkChildReport" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "checkChildReport" ((PVar "types") (PVar "file") (PVar "fresh") (PVar "told") (PCon "Ok" (PTuple (PVar "code") (PVar "out") PWild))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "ePutStrLn")) (EVar "fresh"))) (DoExpr (EIf (EBinOp "&&" (EVar "told") (EBinOp "/=" (EVar "code") (ELit (LInt 0)))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": nothing beyond the errors above")))) (ELit LUnit))) (DoLet false false (PVar "okLines") (EApp (EApp (EVar "filterList") (EApp (EVar "startsWith") (ELit (LString "-- ")))) (EApp (EVar "splitNl") (EVar "out")))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EVar "types")) (EApp (EVar "putStr") (EVar "out")) (EApp (EVar "putStrLn") (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": ok")))) (EApp (EVar "last") (EVar "okLines")))))) (DoExpr (EBinOp "==" (EVar "code") (ELit (LInt 0))))))
(DFunDef false "checkChildReport" (PWild (PVar "file") PWild PWild (PCon "Err" (PVar "e"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EVar "False"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("set") ((mem "Set" false))))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("support" "cli_targets") ((mem "expandLintTarget" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "joinWith" false) (mem "listLen" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("test_process") ((mem "testJobs" false))))
(DTypeSig true "runCheckProjectCmd" (TyFun (TyCon "CheckFlags") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckProjectCmd" ((PVar "flags")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given and no medaka.toml in ")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString " or any directory above it; pass a file.mdk or directory target, or run inside a project"))))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given; checking the project at ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "runCheckManyTargets") (EVar "flags")) (EListLit (EVar "root"))))))))))
(DData Public "CheckFlags" () ((variant "CheckFlags" (ConNamed (field "cfTypes" (TyCon "Bool")) (field "cfArgs" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "runCheckManyTargets" (TyFun (TyCon "CheckFlags") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runCheckManyTargets" ((PVar "flags") (PVar "targets")) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "expandLintTarget")) (EVar "targets")) (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka check: no .mdk files found")))) (arm (PVar "files") () (EBlock (DoLet false false (PVar "results") (EApp (EApp (EApp (EVar "runCommandBatch") (EApp (EVar "executablePath") (ELit LUnit))) (EApp (EVar "testJobs") (ELit LUnit))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "check"))) (EFieldAccess (EVar "flags") "cfArgs")) (EListLit (EVar "f"))))) (EVar "files")))) (DoLet false false (PVar "failed") (EApp (EApp (EApp (EApp (EVar "reportChildren") (EFieldAccess (EVar "flags") "cfTypes")) (EVar "Set.empty")) (ELit (LInt 0))) (EApp (EApp (EVar "zip") (EVar "files")) (EVar "results")))) (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "files"))) (DoExpr (EIf (EBinOp "==" (EVar "failed") (ELit (LInt 0))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): all ok")))) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " with errors"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))))))
(DTypeSig false "reportChildren" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))) (TyEffect ("IO") None (TyCon "Int")))))))
(DFunDef false "reportChildren" (PWild PWild (PVar "failed") (PList)) (EVar "failed"))
(DFunDef false "reportChildren" ((PVar "types") (PVar "shown") (PVar "failed") (PCons (PTuple (PVar "file") (PVar "child")) (PVar "rest"))) (EBlock (DoLet false false (PVar "blocks") (EApp (EApp (EApp (EVar "result") (ELam (PWild) (EListLit))) (ELam ((PTuple PWild PWild (PVar "err"))) (EApp (EVar "diagnosticBlocks") (EVar "err")))) (EVar "child"))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EVar "b")) (EVar "shown"))))) (EVar "blocks"))) (DoLet false false (PVar "passed") (EApp (EApp (EApp (EApp (EApp (EVar "checkChildReport") (EVar "types")) (EVar "file")) (EVar "fresh")) (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "fresh")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "blocks"))))) (EVar "child"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reportChildren") (EVar "types")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "flip") (EVar "Set.insert"))) (EVar "shown")) (EVar "fresh"))) (EIf (EVar "passed") (EVar "failed") (EBinOp "+" (EVar "failed") (ELit (LInt 1))))) (EVar "rest")))))
(DTypeSig true "diagnosticBlocks" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "diagnosticBlocks" ((PVar "report")) (EApp (EApp (EApp (EVar "blocksOnto") (EListLit)) (EListLit)) (EApp (EVar "splitNl") (EVar "report"))))
(DTypeSig false "blocksOnto" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "blocksOnto" ((PVar "done") (PVar "current") (PList)) (EApp (EVar "reverse") (EApp (EApp (EVar "closeBlock") (EVar "current")) (EVar "done"))))
(DFunDef false "blocksOnto" ((PVar "done") (PVar "current") (PList (PLit (LString "")))) (EApp (EApp (EApp (EVar "blocksOnto") (EVar "done")) (EVar "current")) (EListLit)))
(DFunDef false "blocksOnto" ((PVar "done") (PVar "current") (PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "error: "))) (EVar "l")) (EApp (EApp (EVar "startsWith") (ELit (LString "warning: "))) (EVar "l"))) (EApp (EApp (EApp (EVar "blocksOnto") (EApp (EApp (EVar "closeBlock") (EVar "current")) (EVar "done"))) (EListLit (EVar "l"))) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "blocksOnto") (EVar "done")) (EBinOp "::" (EVar "l") (EVar "current"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "closeBlock" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "closeBlock" ((PVar "current") (PVar "done")) (EMatch (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EVar "reverse") (EVar "current"))) (arm (PLit (LString "")) () (EVar "done")) (arm (PVar "block") () (EBinOp "::" (EVar "block") (EVar "done")))))
(DTypeSig false "checkChildReport" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "checkChildReport" ((PVar "types") (PVar "file") (PVar "fresh") (PVar "told") (PCon "Ok" (PTuple (PVar "code") (PVar "out") PWild))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "ePutStrLn")) (EVar "fresh"))) (DoExpr (EIf (EBinOp "&&" (EVar "told") (EBinOp "/=" (EVar "code") (ELit (LInt 0)))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": nothing beyond the errors above")))) (ELit LUnit))) (DoLet false false (PVar "okLines") (EApp (EApp (EVar "filterList") (EApp (EVar "startsWith") (ELit (LString "-- ")))) (EApp (EVar "splitNl") (EVar "out")))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EVar "types")) (EApp (EVar "putStr") (EVar "out")) (EApp (EVar "putStrLn") (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": ok")))) (EApp (EVar "last") (EVar "okLines")))))) (DoExpr (EBinOp "==" (EVar "code") (ELit (LInt 0))))))
(DFunDef false "checkChildReport" (PWild (PVar "file") PWild PWild (PCon "Err" (PVar "e"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EVar "False"))))
