# META
source_lines=24
stages=DESUGAR,MARK
# SOURCE
-- The flag floor every verb of the `medaka` command shares: argv read by the verb's
-- `ArgSpec`, or the rejection printed and the process ended.

import support.stage_count.{stageExit}
import args.{ArgSpec, Args(..), parse, usageExitCode}

-- The conventions C1, C2 and C3 of `docs/ops/CLI-CONFORMANCE.md`: a value flag takes
-- both spellings, `--flag v` and `--flag=v`; a token that looks like a flag and is none
-- of the verb's is rejected, never read as a file name and never ignored; and the
-- rejection goes to stderr, names the token and the flags the verb has, and exits
-- `usageExitCode`, whatever the verb's other exit codes are.  The scan and the
-- sentences are `stdlib/args.mdk`'s, rendered from the verb's one `ArgSpec`.
--
-- `test/diff_compiler_cli_reject_floor_test.mdk` finds the verbs it covers by the text
-- `requireArgs <name>ArgSpec` and the `spec "<verb>"` head of that value, so a rename of
-- this function or of that suffix changes the test with it.
export
requireArgs : ArgSpec -> List String -> <IO> Args
requireArgs sp argv = match parse sp argv
  Ok a => a
  Err msg =>
    ePutStrLn msg
    stageExit usageExitCode
    Args { given = [], positionals = [], rest = [], aliases = [] }
# DESUGAR
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "parse" false) (mem "usageExitCode" false))))
(DTypeSig true "requireArgs" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Args")))))
(DFunDef false "requireArgs" ((PVar "sp") (PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "sp")) (EVar "argv")) (arm (PCon "Ok" (PVar "a")) () (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "stageExit") (EVar "usageExitCode"))) (DoExpr (ERecordCreate "Args" ((fa "given" (EListLit)) (fa "positionals" (EListLit)) (fa "rest" (EListLit)) (fa "aliases" (EListLit)))))))))
# MARK
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "parse" false) (mem "usageExitCode" false))))
(DTypeSig true "requireArgs" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Args")))))
(DFunDef false "requireArgs" ((PVar "sp") (PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "sp")) (EVar "argv")) (arm (PCon "Ok" (PVar "a")) () (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "stageExit") (EVar "usageExitCode"))) (DoExpr (ERecordCreate "Args" ((fa "given" (EListLit)) (fa "positionals" (EListLit)) (fa "rest" (EListLit)) (fa "aliases" (EListLit)))))))))
