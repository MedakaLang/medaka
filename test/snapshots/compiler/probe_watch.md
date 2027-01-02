# META
source_lines=92
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/probe_watch.mdk — one program of a `medaka test` run, started
-- under the limit `--timeout` sets on each of its tests.
--
-- A panic ends a probe by itself, and the run is resumed after the test it ended
-- in.  A test that never returns is brought to the same end here: the probe is
-- killed when no sentinel line has come for the limit, and its standard error is
-- given a last line that says so (`timedOutLine`), which the engine's report
-- quotes as it quotes an abort.

import driver.scratch_dir.{makeTempDir, cleanupTempDir}
import support.path.{hostTextAt, joinPath}
import support.util.{endsWith}
import tools.probe_transcript.{
  boundCommand, emptyInputRef, runUnderSeed, seededWords, testTimeoutRef,
  timedOutLine
}
import bytes.{decodeUtf8Lossy, fromArrayAssumeByteDomain}

-- When the limit first applies: from the start of the program, or from its first
-- sentinel line, for a program that loads and elaborates a file before that.
public export data WatchFrom = FromStart | FromFirstMark deriving (Eq)

-- `runUnderSeed`, held to the run's limit when it has one.
export
runWatched : WatchFrom ->
  List String ->
  <IO> Result String (Int, String, String)
runWatched from words = match !testTimeoutRef
  None => runUnderSeed words
  Some seconds => do
    dir <- makeTempDir ()
    let (program, arguments) =
      boundCommand "sh" (watchWords from seconds dir ++ seededWords words)
    let ran = do
      (code, _, said) <- runCommand program arguments
      out <- captured (joinPath dir "out")
      err <- captured (joinPath dir "err")
      let late = code /= 0 && fileExists (joinPath dir "over")
      let all = said ++ err
      let ended = if late then endedLine all ++ timedOutLine seconds else all
      Ok (code, out, ended)
    let _ = cleanupTempDir dir
    ran

-- The arguments of `sh` before the program's own words, which `env` starts.
watchWords : WatchFrom -> Int -> String -> List String
watchWords from seconds dir = [
  "-c",
  watchScript,
  "sh",
  dir,
  intToString seconds,
  if from == FromStart then "start" else "mark",
  if !emptyInputRef then "empty" else "own",
  "env",
]

captured : String -> <IO> Result String String
captured path = match readFileBytes path
  Err e => Err (hostTextAt path e)
  Ok bytes => Ok (decodeUtf8Lossy (fromArrayAssumeByteDomain bytes))

-- [text] with its last line ended.
endedLine : String -> String
endedLine text = if text == "" || endsWith "\n" text then text else text ++ "\n"

-- The program takes the place of this shell, so it is the child `runCommand` waits
-- for, with the standard input, the signals and the exit status it has without a
-- limit.  The watcher is no child of it, since a program may wait for its
-- children.  It counts sentinel lines, and ends with the program, or ends the
-- program when `medaka test` is gone.
watchScript : String
watchScript =
  r#"dir=$1 limit=$2 from=$3 input=$4; shift 4
parent=$PPID
: > "$dir/out"; : > "$dir/err"
( (
  LC_ALL=C; export LC_ALL
  seen=0; since=$(date +%s)
  while sleep 0.2; [ -d "$dir" ] && kill -0 $$ 2>/dev/null; do
    if ! kill -0 "$parent" 2>/dev/null; then kill -KILL $$; exit; fi
    marks=$({ cat "$dir/out"; echo; cat "$dir/err"; } | grep -c '^@@__mdk_')
    now=$(date +%s)
    if [ "$marks" != "$seen" ] || { [ "$marks" = 0 ] && [ "$from" = mark ]; }; then
      seen=$marks; since=$now
    elif [ $((now - since)) -gt "$limit" ]; then
      : > "$dir/over"; kill -KILL $$; exit
    fi
  done
) < /dev/null > /dev/null 2>&1 & )
if [ "$input" = empty ]; then exec < /dev/null; fi
exec "$@" > "$dir/out" 2> "$dir/err""#
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "makeTempDir" false) (mem "cleanupTempDir" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "boundCommand" false) (mem "emptyInputRef" false) (mem "runUnderSeed" false) (mem "seededWords" false) (mem "testTimeoutRef" false) (mem "timedOutLine" false))))
(DUse false (UseGroup ("bytes") ((mem "decodeUtf8Lossy" false) (mem "fromArrayAssumeByteDomain" false))))
(DData Public "WatchFrom" () ((variant "FromStart" (ConPos)) (variant "FromFirstMark" (ConPos))) ())
(DImpl true "Eq" ((TyCon "WatchFrom")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FromStart") (PCon "FromStart")) () (EVar "True")) (arm (PTuple (PCon "FromFirstMark") (PCon "FromFirstMark")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "runWatched" (TyFun (TyCon "WatchFrom") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "runWatched" ((PVar "from") (PVar "words")) (EMatch (EUnOp "!" (EVar "testTimeoutRef")) (arm (PCon "None") () (EApp (EVar "runUnderSeed") (EVar "words"))) (arm (PCon "Some" (PVar "seconds")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "makeTempDir") (ELit LUnit))) (ELam ((PVar "dir")) (ELet false (PTuple (PVar "program") (PVar "arguments")) (EApp (EApp (EVar "boundCommand") (ELit (LString "sh"))) (EBinOp "++" (EApp (EApp (EApp (EVar "watchWords") (EVar "from")) (EVar "seconds")) (EVar "dir")) (EApp (EVar "seededWords") (EVar "words")))) (ELet false (PVar "ran") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommand") (EVar "program")) (EVar "arguments"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") PWild (PVar "said")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "captured") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "out"))))) (ELam ((PVar "out")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "captured") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "err"))))) (ELam ((PVar "err")) (ELet false (PVar "late") (EBinOp "&&" (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "over"))))) (ELet false (PVar "all") (EBinOp "++" (EVar "said") (EVar "err")) (ELet false (PVar "ended") (EIf (EVar "late") (EBinOp "++" (EApp (EVar "endedLine") (EVar "all")) (EApp (EVar "timedOutLine") (EVar "seconds"))) (EVar "all")) (EApp (EVar "Ok") (ETuple (EVar "code") (EVar "out") (EVar "ended")))))))))))))) (ELet false PWild (EApp (EVar "cleanupTempDir") (EVar "dir")) (EVar "ran")))))))))
(DTypeSig false "watchWords" (TyFun (TyCon "WatchFrom") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "watchWords" ((PVar "from") (PVar "seconds") (PVar "dir")) (EListLit (ELit (LString "-c")) (EVar "watchScript") (ELit (LString "sh")) (EVar "dir") (EApp (EVar "intToString") (EVar "seconds")) (EIf (EBinOp "==" (EVar "from") (EVar "FromStart")) (ELit (LString "start")) (ELit (LString "mark"))) (EIf (EUnOp "!" (EVar "emptyInputRef")) (ELit (LString "empty")) (ELit (LString "own"))) (ELit (LString "env"))))
(DTypeSig false "captured" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "captured" ((PVar "path")) (EMatch (EApp (EVar "readFileBytes") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "bytes")) () (EApp (EVar "Ok") (EApp (EVar "decodeUtf8Lossy") (EApp (EVar "fromArrayAssumeByteDomain") (EVar "bytes")))))))
(DTypeSig false "endedLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "endedLine" ((PVar "text")) (EIf (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EApp (EVar "endsWith") (ELit (LString "\n"))) (EVar "text"))) (EVar "text") (EBinOp "++" (EVar "text") (ELit (LString "\n")))))
(DTypeSig false "watchScript" (TyCon "String"))
(DFunDef false "watchScript" () (ELit (LString "dir=$1 limit=$2 from=$3 input=$4; shift 4\nparent=$PPID\n: > \"$dir/out\"; : > \"$dir/err\"\n( (\n  LC_ALL=C; export LC_ALL\n  seen=0; since=$(date +%s)\n  while sleep 0.2; [ -d \"$dir\" ] && kill -0 $$ 2>/dev/null; do\n    if ! kill -0 \"$parent\" 2>/dev/null; then kill -KILL $$; exit; fi\n    marks=$({ cat \"$dir/out\"; echo; cat \"$dir/err\"; } | grep -c '^@@__mdk_')\n    now=$(date +%s)\n    if [ \"$marks\" != \"$seen\" ] || { [ \"$marks\" = 0 ] && [ \"$from\" = mark ]; }; then\n      seen=$marks; since=$now\n    elif [ $((now - since)) -gt \"$limit\" ]; then\n      : > \"$dir/over\"; kill -KILL $$; exit\n    fi\n  done\n) < /dev/null > /dev/null 2>&1 & )\nif [ \"$input\" = empty ]; then exec < /dev/null; fi\nexec \"$@\" > \"$dir/out\" 2> \"$dir/err\"")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "makeTempDir" false) (mem "cleanupTempDir" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "boundCommand" false) (mem "emptyInputRef" false) (mem "runUnderSeed" false) (mem "seededWords" false) (mem "testTimeoutRef" false) (mem "timedOutLine" false))))
(DUse false (UseGroup ("bytes") ((mem "decodeUtf8Lossy" false) (mem "fromArrayAssumeByteDomain" false))))
(DData Public "WatchFrom" () ((variant "FromStart" (ConPos)) (variant "FromFirstMark" (ConPos))) ())
(DImpl true "Eq" ((TyCon "WatchFrom")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FromStart") (PCon "FromStart")) () (EVar "True")) (arm (PTuple (PCon "FromFirstMark") (PCon "FromFirstMark")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "runWatched" (TyFun (TyCon "WatchFrom") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "runWatched" ((PVar "from") (PVar "words")) (EMatch (EUnOp "!" (EVar "testTimeoutRef")) (arm (PCon "None") () (EApp (EVar "runUnderSeed") (EVar "words"))) (arm (PCon "Some" (PVar "seconds")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "makeTempDir") (ELit LUnit))) (ELam ((PVar "dir")) (ELet false (PTuple (PVar "program") (PVar "arguments")) (EApp (EApp (EVar "boundCommand") (ELit (LString "sh"))) (EBinOp "++" (EApp (EApp (EApp (EVar "watchWords") (EVar "from")) (EVar "seconds")) (EVar "dir")) (EApp (EVar "seededWords") (EVar "words")))) (ELet false (PVar "ran") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommand") (EVar "program")) (EVar "arguments"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") PWild (PVar "said")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "captured") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "out"))))) (ELam ((PVar "out")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "captured") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "err"))))) (ELam ((PVar "err")) (ELet false (PVar "late") (EBinOp "&&" (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "over"))))) (ELet false (PVar "all") (EBinOp "++" (EVar "said") (EVar "err")) (ELet false (PVar "ended") (EIf (EVar "late") (EBinOp "++" (EApp (EVar "endedLine") (EDictApp "all")) (EApp (EVar "timedOutLine") (EVar "seconds"))) (EDictApp "all")) (EApp (EVar "Ok") (ETuple (EVar "code") (EVar "out") (EVar "ended")))))))))))))) (ELet false PWild (EApp (EVar "cleanupTempDir") (EVar "dir")) (EVar "ran")))))))))
(DTypeSig false "watchWords" (TyFun (TyCon "WatchFrom") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "watchWords" ((PVar "from") (PVar "seconds") (PVar "dir")) (EListLit (ELit (LString "-c")) (EVar "watchScript") (ELit (LString "sh")) (EVar "dir") (EApp (EVar "intToString") (EVar "seconds")) (EIf (EBinOp "==" (EVar "from") (EVar "FromStart")) (ELit (LString "start")) (ELit (LString "mark"))) (EIf (EUnOp "!" (EVar "emptyInputRef")) (ELit (LString "empty")) (ELit (LString "own"))) (ELit (LString "env"))))
(DTypeSig false "captured" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "captured" ((PVar "path")) (EMatch (EApp (EVar "readFileBytes") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "bytes")) () (EApp (EVar "Ok") (EApp (EVar "decodeUtf8Lossy") (EApp (EVar "fromArrayAssumeByteDomain") (EVar "bytes")))))))
(DTypeSig false "endedLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "endedLine" ((PVar "text")) (EIf (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EApp (EVar "endsWith") (ELit (LString "\n"))) (EVar "text"))) (EVar "text") (EBinOp "++" (EVar "text") (ELit (LString "\n")))))
(DTypeSig false "watchScript" (TyCon "String"))
(DFunDef false "watchScript" () (ELit (LString "dir=$1 limit=$2 from=$3 input=$4; shift 4\nparent=$PPID\n: > \"$dir/out\"; : > \"$dir/err\"\n( (\n  LC_ALL=C; export LC_ALL\n  seen=0; since=$(date +%s)\n  while sleep 0.2; [ -d \"$dir\" ] && kill -0 $$ 2>/dev/null; do\n    if ! kill -0 \"$parent\" 2>/dev/null; then kill -KILL $$; exit; fi\n    marks=$({ cat \"$dir/out\"; echo; cat \"$dir/err\"; } | grep -c '^@@__mdk_')\n    now=$(date +%s)\n    if [ \"$marks\" != \"$seen\" ] || { [ \"$marks\" = 0 ] && [ \"$from\" = mark ]; }; then\n      seen=$marks; since=$now\n    elif [ $((now - since)) -gt \"$limit\" ]; then\n      : > \"$dir/over\"; kill -KILL $$; exit\n    fi\n  done\n) < /dev/null > /dev/null 2>&1 & )\nif [ \"$input\" = empty ]; then exec < /dev/null; fi\nexec \"$@\" > \"$dir/out\" 2> \"$dir/err\"")))
