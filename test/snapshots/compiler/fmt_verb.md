# META
source_lines=249
stages=DESUGAR,MARK
# SOURCE
-- `medaka fmt`: its three modes over files and directories, and what each reports.  The
-- formatter is `tools/fmt.mdk`.

import driver.cli_args.{requireArgs}
import driver.cli_diagnostics.{dieMsg, sourceReadLine}
import tools.fmt.{formatSourceChecked, formattedParseFault, FmtMode(..)}
import support.util.{joinWith, filterList, contains}
import support.stage_count.{stageExit}
import support.path.{hostTextAt}
import support.pinned_paths.{pinnedRefusal}
import support.replace_file.{rewriteSource}
import string.{lines}
import args.{ArgSpec, Args(..), spec, switch, unknownFlagMessage}
import frontend.lexer.{tokenizeWithOffsetPairs}
import driver.source_read.{readSourceE, readTargetE}
import driver.front_gate.{ppParseError}
import support.cli_targets.{expandLintTarget}

-- Only `--write` changes a file.  A bare `medaka fmt` is `--check`: it names the files
-- that are not formatted and exits 1 if there are any, like `gofmt -l`.  That default
-- holds for one file, several and a directory, where `--stdout` takes exactly one file.
-- `--write` always says what it did: the path of each file written, and for several
-- targets how many there were (`fmtWriteSummaryLine`).
export
fmtHelpText : String
fmtHelpText = stringConcat [
  "medaka fmt — Format .mdk file(s)\n", "\n", "Usage:\n",
  "  medaka fmt [--check | --stdout | --write] <path>...\n", "\n",
  "Read-only unless --write is given.\n", "\n",
  "  (default)    same as --check: reports files that are not formatted\n",
  "               (exit 1 if any); prints nothing when already formatted.\n",
  "               Never writes.\n",
  "  --check      explicit form of the default\n",
  "  --stdout     print the formatted result to stdout (single file only);\n",
  "               never writes\n",
  "  --write, -w  rewrite the file(s) in place; print \"formatted <path>\" for\n",
  "               each file rewritten and, for several, a last line with the\n",
  "               count (\"formatted N file(s)\" / \"already formatted\")\n",
  "\n",
  "A path may be a file or a directory (recursively expanded; dotfiles and\n",
  "dot-dirs are skipped).\n"
]

export
runFmtCmd : List String -> <IO> Unit
runFmtCmd argv =
  -- The conflict is read off raw argv, before the parse, so that
  -- `medaka fmt --write --stdout --zzz` reports it and not the unknown flag.
  assertFmtOneMode argv
  runFmtArgs (requireArgs fmtArgSpec argv)

-- Two modes at once are refused, as `medaka snapshot` refuses them: a precedence rule
-- would turn an intended `--write` into a run that writes nothing and exits 0.
assertFmtOneMode : List String -> <IO> Unit
assertFmtOneMode argv = match fmtModeConflict argv
  [] => ()
  [_] => ()
  many =>
    ePutStrLn
      "medaka fmt: \{joinWith " " many} are mutually exclusive; pass one"
    stageExit 1

runFmtArgs : Args -> <IO> Unit
runFmtArgs a =
  -- `-w` is a flag here, so a bare `-x` is a mistyped flag and not a path, where
  -- `args.mdk` leaves an undeclared single-dash token as a positional.
  assertFmtNoDashTargets a.positionals
  match (fmtModeOf a, a.positionals)
    (_, []) =>
      ePutStrLn "Usage: medaka fmt [--check | --stdout | --write] <path>..."
      stageExit 1
    (mode, [target]) => match listDir target
      Err _ => fmtOne mode target
      Ok _ => fmtManyTargets mode [target]
    (mode, targets) => fmtManyTargets mode targets

assertFmtNoDashTargets : List String -> <IO> Unit
assertFmtNoDashTargets [] = ()
assertFmtNoDashTargets (x :: rest) =
  if stringLength x > 0 && stringSlice 0 1 x == "-" then
    dieMsg (unknownFlagMessage fmtArgSpec x)
  else
    assertFmtNoDashTargets rest

-- The three modes are LAST-WINS (each arm overwrites `mode`).  `Args.given` keeps argv order and records the
-- CANONICAL name whichever spelling was typed, so `-w` lands here as
-- `--write`.  Default is `FmtCheck`.
fmtModeOf : Args -> FmtMode
fmtModeOf a = fmtModeGo a.given FmtCheck

fmtModeGo : List (String, Option String) -> FmtMode -> FmtMode
fmtModeGo [] m = m
fmtModeGo ((k, _) :: rest) m
  | k == "--check" = fmtModeGo rest FmtCheck
  | k == "--stdout" = fmtModeGo rest FmtStdout
  | k == "--write" = fmtModeGo rest FmtWrite
  | otherwise = fmtModeGo rest m

-- Multiple targets and/or a directory target: expand to concrete .mdk files
-- and format each, aggregating. `--stdout` only makes sense for one file.
fmtManyTargets : FmtMode -> List String -> <IO> Unit
fmtManyTargets FmtStdout _ =
  dieMsg "medaka fmt: --stdout requires exactly one file"
fmtManyTargets mode targets =
  let files = flatMap expandLintTarget targets
  match files
    [] => dieMsg "medaka fmt: no .mdk files found"
    _ =>
      let (failed, changed) = fmtFilesGo mode files (0, 0)
      let _ = match mode
        FmtWrite => putStrLn (fmtWriteSummaryLine changed failed)
        _ => ()
      if failed > 0 then stageExit 1

-- Fold over an expanded file list, formatting each and aggregating whether
-- how many files had an error (read failure, parse error, a byte-pinned
-- refusal, or a --check finding unformatted output — mirrors
-- `lintFilesGo`'s aggregation) and, for `--write`, how many files were rewritten,
-- so that the caller prints one summary line for the batch.
fmtFilesGo : FmtMode -> List String -> (Int, Int) -> <IO> (Int, Int)
fmtFilesGo _ [] acc = acc
fmtFilesGo mode (f :: rest) (failedAcc, changedAcc) =
  let (hadErr, changed) = fmtOneReport mode f
  fmtFilesGo mode rest (
    failedAcc + (if hadErr then 1 else 0),
    changedAcc + (if changed then 1 else 0),
  )

-- One line summarizing a `--write` run over N files: 0 changed reads as
-- "already formatted" (mirrors `fmtOne`'s single-file wording), one file
-- changed keeps the singular, more than one pluralizes.  A file that failed
-- (refused as byte-pinned, unparseable, unwritable) is counted after the
-- semicolon, so the line never claims a tree is formatted when it is not.
fmtWriteSummaryLine : Int -> Int -> String
fmtWriteSummaryLine 0 0 = "already formatted"
fmtWriteSummaryLine 1 0 = "formatted 1 file"
fmtWriteSummaryLine n 0 = "formatted \{intToString n} files"
fmtWriteSummaryLine n failed =
  "formatted \{intToString n} \{if n == 1 then "file" else "files"}; \{intToString failed} not rewritten (see above)"

-- Like `fmtOne` but reports to stdout/stderr and RETURNS (hadErr, changed)
-- instead of exiting immediately, so `fmtFilesGo` can aggregate across many
-- files (the single-file path still calls `fmtOne` directly and exits per
-- its own original codes, unchanged). `changed` is only meaningful for
-- `FmtWrite` — every other mode returns `False` for it.
fmtOneReport : FmtMode -> String -> <IO> (Bool, Bool)
fmtOneReport mode file = match readForFmt mode file
  Err e =>
    ePutStrLn (sourceReadLine file e)
    (True, False)
  -- One lexing pass shared by the parse check and the formatter.
  Ok src => match tokenizeWithOffsetPairs src
    (toks, pairs) => match formatSourceChecked src toks pairs
      Err e =>
        ePutStrLn (ppParseError src file e)
        (True, False)
      Ok formatted => match mode
        FmtStdout =>
          putStr formatted
          (False, False)
        FmtCheck =>
          if formatted == src then
            (False, False)
          else
            ePutStrLn (notFormattedMsg file src formatted)
            (True, False)
        FmtWrite =>
          if formatted == src then
            (False, False)
          else match pinnedRefusal file
            Some refusal =>
              ePutStrLn refusal
              (True, False)
            None => match formattedParseFault formatted
              Some fault =>
                ePutStrLn (fmtFaultLine file fault)
                (True, False)
              None => match rewriteSource file src formatted
                Err msg =>
                  ePutStrLn "\{file}: \{hostTextAt file msg}"
                  (True, False)
                Ok _ =>
                  putStrLn (wroteLine file)
                  (False, True)

wroteLine : String -> String
wroteLine file = "formatted \{file}"

-- What `fmt --write` says in place of rewriting [file] with text that does
-- not parse.
fmtFaultLine : String -> String -> String
fmtFaultLine file fault =
  "\{file}: not rewritten: the formatted text does not parse (\{fault}). This is a fault in `medaka fmt`, and the file is unchanged; `medaka fmt --stdout \{file}` prints the text"

fmtArgSpec : ArgSpec
fmtArgSpec = spec "fmt" [
  switch ["--check"] "report unformatted files; write nothing",
  switch ["--stdout"] "print the formatted source of one file",
  switch ["--write", "-w"] "rewrite the file in place",
]

-- The modes [argv] names, when more than one is a conflict.
fmtModeConflict : List String -> List String
fmtModeConflict argv =
  let writeOn = contains "--write" argv || contains "-w" argv
  let named = filterList (f => contains f argv) ["--check", "--stdout"]
  if writeOn then named ++ ["--write"] else named

-- What `fmt --check` says about a file that is not formatted: the first line
-- at which it differs from its formatted text, in the `file:line:` form an
-- editor jumps to.
notFormattedMsg : String -> String -> String -> String
notFormattedMsg file src formatted =
  "\{file}:\{firstChangedLine 1 (lines src) (lines formatted)}: not formatted"

firstChangedLine : Int -> List String -> List String -> Int
firstChangedLine n (x :: xs) (y :: ys) =
  if x == y then firstChangedLine (n + 1) xs ys else n
firstChangedLine n _ _ = n

-- `fmt --write` writes the file back; the other modes read it once.
readForFmt : FmtMode -> String -> <FileRead> Result (Option String) String
readForFmt FmtWrite file = readTargetE file
readForFmt _ file = readSourceE file

fmtOne : FmtMode -> String -> <IO> Unit
fmtOne mode file = match readForFmt mode file
  Err e => dieMsg (sourceReadLine file e)
  -- One lexing pass shared by the parse check and the formatter.
  Ok src => match tokenizeWithOffsetPairs src
    (toks, pairs) => match formatSourceChecked src toks pairs
      Err e => dieMsg (ppParseError src file e)
      Ok formatted => match mode
        FmtStdout => putStr formatted
        FmtCheck =>
          if formatted == src then
            ()
          else
            dieMsg (notFormattedMsg file src formatted)
        FmtWrite =>
          if formatted == src then
            putStrLn "already formatted"
          else match pinnedRefusal file
            Some refusal => dieMsg refusal
            None => match formattedParseFault formatted
              Some fault => dieMsg (fmtFaultLine file fault)
              None => match rewriteSource file src formatted
                Err msg => dieMsg "\{file}: \{hostTextAt file msg}"
                Ok _ => putStrLn (wroteLine file)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "sourceReadLine" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false) (mem "formattedParseFault" false) (mem "FmtMode" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("string") ((mem "lines" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readSourceE" false) (mem "readTargetE" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "ppParseError" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "expandLintTarget" false))))
(DTypeSig true "fmtHelpText" (TyCon "String"))
(DFunDef false "fmtHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka fmt — Format .mdk file(s)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka fmt [--check | --stdout | --write] <path>...\n")) (ELit (LString "\n")) (ELit (LString "Read-only unless --write is given.\n")) (ELit (LString "\n")) (ELit (LString "  (default)    same as --check: reports files that are not formatted\n")) (ELit (LString "               (exit 1 if any); prints nothing when already formatted.\n")) (ELit (LString "               Never writes.\n")) (ELit (LString "  --check      explicit form of the default\n")) (ELit (LString "  --stdout     print the formatted result to stdout (single file only);\n")) (ELit (LString "               never writes\n")) (ELit (LString "  --write, -w  rewrite the file(s) in place; print \"formatted <path>\" for\n")) (ELit (LString "               each file rewritten and, for several, a last line with the\n")) (ELit (LString "               count (\"formatted N file(s)\" / \"already formatted\")\n")) (ELit (LString "\n")) (ELit (LString "A path may be a file or a directory (recursively expanded; dotfiles and\n")) (ELit (LString "dot-dirs are skipped).\n")))))
(DTypeSig true "runFmtCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFmtCmd" ((PVar "argv")) (EBlock (DoExpr (EApp (EVar "assertFmtOneMode") (EVar "argv"))) (DoExpr (EApp (EVar "runFmtArgs") (EApp (EApp (EVar "requireArgs") (EVar "fmtArgSpec")) (EVar "argv"))))))
(DTypeSig false "assertFmtOneMode" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertFmtOneMode" ((PVar "argv")) (EMatch (EApp (EVar "fmtModeConflict") (EVar "argv")) (arm (PList) () (ELit LUnit)) (arm (PList PWild) () (ELit LUnit)) (arm (PVar "many") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fmt: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "many")))) (ELit (LString " are mutually exclusive; pass one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
(DTypeSig false "runFmtArgs" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFmtArgs" ((PVar "a")) (EBlock (DoExpr (EApp (EVar "assertFmtNoDashTargets") (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EMatch (ETuple (EApp (EVar "fmtModeOf") (EVar "a")) (EFieldAccess (EVar "a") "positionals")) (arm (PTuple PWild (PList)) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka fmt [--check | --stdout | --write] <path>...")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple (PVar "mode") (PList (PVar "target"))) () (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "fmtOne") (EVar "mode")) (EVar "target"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "fmtManyTargets") (EVar "mode")) (EListLit (EVar "target")))))) (arm (PTuple (PVar "mode") (PVar "targets")) () (EApp (EApp (EVar "fmtManyTargets") (EVar "mode")) (EVar "targets")))))))
(DTypeSig false "assertFmtNoDashTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertFmtNoDashTargets" ((PList)) (ELit LUnit))
(DFunDef false "assertFmtNoDashTargets" ((PCons (PVar "x") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "x")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "x")) (ELit (LString "-")))) (EApp (EVar "dieMsg") (EApp (EApp (EVar "unknownFlagMessage") (EVar "fmtArgSpec")) (EVar "x"))) (EApp (EVar "assertFmtNoDashTargets") (EVar "rest"))))
(DTypeSig false "fmtModeOf" (TyFun (TyCon "Args") (TyCon "FmtMode")))
(DFunDef false "fmtModeOf" ((PVar "a")) (EApp (EApp (EVar "fmtModeGo") (EFieldAccess (EVar "a") "given")) (EVar "FmtCheck")))
(DTypeSig false "fmtModeGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "FmtMode") (TyCon "FmtMode"))))
(DFunDef false "fmtModeGo" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "fmtModeGo" ((PCons (PTuple (PVar "k") PWild) (PVar "rest")) (PVar "m")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--check"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtCheck")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--stdout"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtStdout")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--write"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtWrite")) (EIf (EVar "otherwise") (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "fmtManyTargets" (TyFun (TyCon "FmtMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "fmtManyTargets" ((PCon "FmtStdout") PWild) (EApp (EVar "dieMsg") (ELit (LString "medaka fmt: --stdout requires exactly one file"))))
(DFunDef false "fmtManyTargets" ((PVar "mode") (PVar "targets")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "flatMap") (EVar "expandLintTarget")) (EVar "targets"))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka fmt: no .mdk files found")))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "failed") (PVar "changed")) (EApp (EApp (EApp (EVar "fmtFilesGo") (EVar "mode")) (EVar "files")) (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (DoLet false false PWild (EMatch (EVar "mode") (arm (PCon "FmtWrite") () (EApp (EVar "putStrLn") (EApp (EApp (EVar "fmtWriteSummaryLine") (EVar "changed")) (EVar "failed")))) (arm PWild () (ELit LUnit)))) (DoExpr (EIf (EBinOp ">" (EVar "failed") (ELit (LInt 0))) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))
(DTypeSig false "fmtFilesGo" (TyFun (TyCon "FmtMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "fmtFilesGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "fmtFilesGo" ((PVar "mode") (PCons (PVar "f") (PVar "rest")) (PTuple (PVar "failedAcc") (PVar "changedAcc"))) (EBlock (DoLet false false (PTuple (PVar "hadErr") (PVar "changed")) (EApp (EApp (EVar "fmtOneReport") (EVar "mode")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "fmtFilesGo") (EVar "mode")) (EVar "rest")) (ETuple (EBinOp "+" (EVar "failedAcc") (EIf (EVar "hadErr") (ELit (LInt 1)) (ELit (LInt 0)))) (EBinOp "+" (EVar "changedAcc") (EIf (EVar "changed") (ELit (LInt 1)) (ELit (LInt 0)))))))))
(DTypeSig false "fmtWriteSummaryLine" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "fmtWriteSummaryLine" ((PLit (LInt 0)) (PLit (LInt 0))) (ELit (LString "already formatted")))
(DFunDef false "fmtWriteSummaryLine" ((PLit (LInt 1)) (PLit (LInt 0))) (ELit (LString "formatted 1 file")))
(DFunDef false "fmtWriteSummaryLine" ((PVar "n") (PLit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "formatted ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files"))))
(DFunDef false "fmtWriteSummaryLine" ((PVar "n") (PVar "failed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "formatted ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "file")) (ELit (LString "files"))))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " not rewritten (see above)"))))
(DTypeSig false "fmtOneReport" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "fmtOneReport" ((PVar "mode") (PVar "file")) (EMatch (EApp (EApp (EVar "readForFmt") (EVar "mode")) (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" (PVar "formatted")) () (EMatch (EVar "mode") (arm (PCon "FmtStdout") () (EBlock (DoExpr (EApp (EVar "putStr") (EVar "formatted"))) (DoExpr (ETuple (EVar "False") (EVar "False"))))) (arm (PCon "FmtCheck") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ETuple (EVar "False") (EVar "False")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "notFormattedMsg") (EVar "file")) (EVar "src")) (EVar "formatted")))) (DoExpr (ETuple (EVar "True") (EVar "False")))))) (arm (PCon "FmtWrite") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ETuple (EVar "False") (EVar "False")) (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "None") () (EMatch (EApp (EVar "formattedParseFault") (EVar "formatted")) (arm (PCon "Some" (PVar "fault")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "fmtFaultLine") (EVar "file")) (EVar "fault")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "wroteLine") (EVar "file")))) (DoExpr (ETuple (EVar "False") (EVar "True"))))))))))))))))))))
(DTypeSig false "wroteLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wroteLine" ((PVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "formatted ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))
(DTypeSig false "fmtFaultLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fmtFaultLine" ((PVar "file") (PVar "fault")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": not rewritten: the formatted text does not parse ("))) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString "). This is a fault in `medaka fmt`, and the file is unchanged; `medaka fmt --stdout "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "` prints the text"))))
(DTypeSig false "fmtArgSpec" (TyCon "ArgSpec"))
(DFunDef false "fmtArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--check")))) (ELit (LString "report unformatted files; write nothing"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--stdout")))) (ELit (LString "print the formatted source of one file"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--write")) (ELit (LString "-w")))) (ELit (LString "rewrite the file in place"))))))
(DTypeSig false "fmtModeConflict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fmtModeConflict" ((PVar "argv")) (EBlock (DoLet false false (PVar "writeOn") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "--write"))) (EVar "argv")) (EApp (EApp (EVar "contains") (ELit (LString "-w"))) (EVar "argv")))) (DoLet false false (PVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "contains") (EVar "f")) (EVar "argv")))) (EListLit (ELit (LString "--check")) (ELit (LString "--stdout"))))) (DoExpr (EIf (EVar "writeOn") (EBinOp "++" (EVar "named") (EListLit (ELit (LString "--write")))) (EVar "named")))))
(DTypeSig false "notFormattedMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "notFormattedMsg" ((PVar "file") (PVar "src") (PVar "formatted")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "firstChangedLine") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "src"))) (EApp (EVar "lines") (EVar "formatted"))))) (ELit (LString ": not formatted"))))
(DTypeSig false "firstChangedLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "firstChangedLine" ((PVar "n") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EApp (EVar "firstChangedLine") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "xs")) (EVar "ys")) (EVar "n")))
(DFunDef false "firstChangedLine" ((PVar "n") PWild PWild) (EVar "n"))
(DTypeSig false "readForFmt" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String"))))))
(DFunDef false "readForFmt" ((PCon "FmtWrite") (PVar "file")) (EApp (EVar "readTargetE") (EVar "file")))
(DFunDef false "readForFmt" (PWild (PVar "file")) (EApp (EVar "readSourceE") (EVar "file")))
(DTypeSig false "fmtOne" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "fmtOne" ((PVar "mode") (PVar "file")) (EMatch (EApp (EApp (EVar "readForFmt") (EVar "mode")) (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "formatted")) () (EMatch (EVar "mode") (arm (PCon "FmtStdout") () (EApp (EVar "putStr") (EVar "formatted"))) (arm (PCon "FmtCheck") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ELit LUnit) (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "notFormattedMsg") (EVar "file")) (EVar "src")) (EVar "formatted"))))) (arm (PCon "FmtWrite") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (EApp (EVar "putStrLn") (ELit (LString "already formatted"))) (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "dieMsg") (EVar "refusal"))) (arm (PCon "None") () (EMatch (EApp (EVar "formattedParseFault") (EVar "formatted")) (arm (PCon "Some" (PVar "fault")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "fmtFaultLine") (EVar "file")) (EVar "fault")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "putStrLn") (EApp (EVar "wroteLine") (EVar "file")))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "sourceReadLine" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false) (mem "formattedParseFault" false) (mem "FmtMode" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("string") ((mem "lines" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readSourceE" false) (mem "readTargetE" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "ppParseError" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "expandLintTarget" false))))
(DTypeSig true "fmtHelpText" (TyCon "String"))
(DFunDef false "fmtHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka fmt — Format .mdk file(s)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka fmt [--check | --stdout | --write] <path>...\n")) (ELit (LString "\n")) (ELit (LString "Read-only unless --write is given.\n")) (ELit (LString "\n")) (ELit (LString "  (default)    same as --check: reports files that are not formatted\n")) (ELit (LString "               (exit 1 if any); prints nothing when already formatted.\n")) (ELit (LString "               Never writes.\n")) (ELit (LString "  --check      explicit form of the default\n")) (ELit (LString "  --stdout     print the formatted result to stdout (single file only);\n")) (ELit (LString "               never writes\n")) (ELit (LString "  --write, -w  rewrite the file(s) in place; print \"formatted <path>\" for\n")) (ELit (LString "               each file rewritten and, for several, a last line with the\n")) (ELit (LString "               count (\"formatted N file(s)\" / \"already formatted\")\n")) (ELit (LString "\n")) (ELit (LString "A path may be a file or a directory (recursively expanded; dotfiles and\n")) (ELit (LString "dot-dirs are skipped).\n")))))
(DTypeSig true "runFmtCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFmtCmd" ((PVar "argv")) (EBlock (DoExpr (EApp (EVar "assertFmtOneMode") (EVar "argv"))) (DoExpr (EApp (EVar "runFmtArgs") (EApp (EApp (EVar "requireArgs") (EVar "fmtArgSpec")) (EVar "argv"))))))
(DTypeSig false "assertFmtOneMode" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertFmtOneMode" ((PVar "argv")) (EMatch (EApp (EVar "fmtModeConflict") (EVar "argv")) (arm (PList) () (ELit LUnit)) (arm (PList PWild) () (ELit LUnit)) (arm (PVar "many") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fmt: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "many")))) (ELit (LString " are mutually exclusive; pass one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
(DTypeSig false "runFmtArgs" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFmtArgs" ((PVar "a")) (EBlock (DoExpr (EApp (EVar "assertFmtNoDashTargets") (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EMatch (ETuple (EApp (EVar "fmtModeOf") (EVar "a")) (EFieldAccess (EVar "a") "positionals")) (arm (PTuple PWild (PList)) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka fmt [--check | --stdout | --write] <path>...")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple (PVar "mode") (PList (PVar "target"))) () (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "fmtOne") (EVar "mode")) (EVar "target"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "fmtManyTargets") (EVar "mode")) (EListLit (EVar "target")))))) (arm (PTuple (PVar "mode") (PVar "targets")) () (EApp (EApp (EVar "fmtManyTargets") (EVar "mode")) (EVar "targets")))))))
(DTypeSig false "assertFmtNoDashTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertFmtNoDashTargets" ((PList)) (ELit LUnit))
(DFunDef false "assertFmtNoDashTargets" ((PCons (PVar "x") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "x")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "x")) (ELit (LString "-")))) (EApp (EVar "dieMsg") (EApp (EApp (EVar "unknownFlagMessage") (EVar "fmtArgSpec")) (EVar "x"))) (EApp (EVar "assertFmtNoDashTargets") (EVar "rest"))))
(DTypeSig false "fmtModeOf" (TyFun (TyCon "Args") (TyCon "FmtMode")))
(DFunDef false "fmtModeOf" ((PVar "a")) (EApp (EApp (EVar "fmtModeGo") (EFieldAccess (EVar "a") "given")) (EVar "FmtCheck")))
(DTypeSig false "fmtModeGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "FmtMode") (TyCon "FmtMode"))))
(DFunDef false "fmtModeGo" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "fmtModeGo" ((PCons (PTuple (PVar "k") PWild) (PVar "rest")) (PVar "m")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--check"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtCheck")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--stdout"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtStdout")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--write"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtWrite")) (EIf (EVar "otherwise") (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "fmtManyTargets" (TyFun (TyCon "FmtMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "fmtManyTargets" ((PCon "FmtStdout") PWild) (EApp (EVar "dieMsg") (ELit (LString "medaka fmt: --stdout requires exactly one file"))))
(DFunDef false "fmtManyTargets" ((PVar "mode") (PVar "targets")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EDictApp "flatMap") (EVar "expandLintTarget")) (EVar "targets"))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka fmt: no .mdk files found")))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "failed") (PVar "changed")) (EApp (EApp (EApp (EVar "fmtFilesGo") (EVar "mode")) (EVar "files")) (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (DoLet false false PWild (EMatch (EVar "mode") (arm (PCon "FmtWrite") () (EApp (EVar "putStrLn") (EApp (EApp (EVar "fmtWriteSummaryLine") (EVar "changed")) (EVar "failed")))) (arm PWild () (ELit LUnit)))) (DoExpr (EIf (EBinOp ">" (EVar "failed") (ELit (LInt 0))) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))
(DTypeSig false "fmtFilesGo" (TyFun (TyCon "FmtMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "fmtFilesGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "fmtFilesGo" ((PVar "mode") (PCons (PVar "f") (PVar "rest")) (PTuple (PVar "failedAcc") (PVar "changedAcc"))) (EBlock (DoLet false false (PTuple (PVar "hadErr") (PVar "changed")) (EApp (EApp (EVar "fmtOneReport") (EVar "mode")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "fmtFilesGo") (EVar "mode")) (EVar "rest")) (ETuple (EBinOp "+" (EVar "failedAcc") (EIf (EVar "hadErr") (ELit (LInt 1)) (ELit (LInt 0)))) (EBinOp "+" (EVar "changedAcc") (EIf (EVar "changed") (ELit (LInt 1)) (ELit (LInt 0)))))))))
(DTypeSig false "fmtWriteSummaryLine" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "fmtWriteSummaryLine" ((PLit (LInt 0)) (PLit (LInt 0))) (ELit (LString "already formatted")))
(DFunDef false "fmtWriteSummaryLine" ((PLit (LInt 1)) (PLit (LInt 0))) (ELit (LString "formatted 1 file")))
(DFunDef false "fmtWriteSummaryLine" ((PVar "n") (PLit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "formatted ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files"))))
(DFunDef false "fmtWriteSummaryLine" ((PVar "n") (PVar "failed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "formatted ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "file")) (ELit (LString "files"))))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " not rewritten (see above)"))))
(DTypeSig false "fmtOneReport" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "fmtOneReport" ((PVar "mode") (PVar "file")) (EMatch (EApp (EApp (EVar "readForFmt") (EVar "mode")) (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" (PVar "formatted")) () (EMatch (EVar "mode") (arm (PCon "FmtStdout") () (EBlock (DoExpr (EApp (EVar "putStr") (EVar "formatted"))) (DoExpr (ETuple (EVar "False") (EVar "False"))))) (arm (PCon "FmtCheck") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ETuple (EVar "False") (EVar "False")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "notFormattedMsg") (EVar "file")) (EVar "src")) (EVar "formatted")))) (DoExpr (ETuple (EVar "True") (EVar "False")))))) (arm (PCon "FmtWrite") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ETuple (EVar "False") (EVar "False")) (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "None") () (EMatch (EApp (EVar "formattedParseFault") (EVar "formatted")) (arm (PCon "Some" (PVar "fault")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "fmtFaultLine") (EVar "file")) (EVar "fault")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "wroteLine") (EVar "file")))) (DoExpr (ETuple (EVar "False") (EVar "True"))))))))))))))))))))
(DTypeSig false "wroteLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wroteLine" ((PVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "formatted ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))
(DTypeSig false "fmtFaultLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fmtFaultLine" ((PVar "file") (PVar "fault")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": not rewritten: the formatted text does not parse ("))) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString "). This is a fault in `medaka fmt`, and the file is unchanged; `medaka fmt --stdout "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "` prints the text"))))
(DTypeSig false "fmtArgSpec" (TyCon "ArgSpec"))
(DFunDef false "fmtArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--check")))) (ELit (LString "report unformatted files; write nothing"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--stdout")))) (ELit (LString "print the formatted source of one file"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--write")) (ELit (LString "-w")))) (ELit (LString "rewrite the file in place"))))))
(DTypeSig false "fmtModeConflict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fmtModeConflict" ((PVar "argv")) (EBlock (DoLet false false (PVar "writeOn") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "--write"))) (EVar "argv")) (EApp (EApp (EVar "contains") (ELit (LString "-w"))) (EVar "argv")))) (DoLet false false (PVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "contains") (EVar "f")) (EVar "argv")))) (EListLit (ELit (LString "--check")) (ELit (LString "--stdout"))))) (DoExpr (EIf (EVar "writeOn") (EBinOp "++" (EVar "named") (EListLit (ELit (LString "--write")))) (EVar "named")))))
(DTypeSig false "notFormattedMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "notFormattedMsg" ((PVar "file") (PVar "src") (PVar "formatted")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "firstChangedLine") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "src"))) (EApp (EVar "lines") (EVar "formatted"))))) (ELit (LString ": not formatted"))))
(DTypeSig false "firstChangedLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "firstChangedLine" ((PVar "n") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EApp (EVar "firstChangedLine") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "xs")) (EVar "ys")) (EVar "n")))
(DFunDef false "firstChangedLine" ((PVar "n") PWild PWild) (EVar "n"))
(DTypeSig false "readForFmt" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String"))))))
(DFunDef false "readForFmt" ((PCon "FmtWrite") (PVar "file")) (EApp (EVar "readTargetE") (EVar "file")))
(DFunDef false "readForFmt" (PWild (PVar "file")) (EApp (EVar "readSourceE") (EVar "file")))
(DTypeSig false "fmtOne" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "fmtOne" ((PVar "mode") (PVar "file")) (EMatch (EApp (EApp (EVar "readForFmt") (EVar "mode")) (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "formatted")) () (EMatch (EVar "mode") (arm (PCon "FmtStdout") () (EApp (EVar "putStr") (EVar "formatted"))) (arm (PCon "FmtCheck") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ELit LUnit) (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "notFormattedMsg") (EVar "file")) (EVar "src")) (EVar "formatted"))))) (arm (PCon "FmtWrite") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (EApp (EVar "putStrLn") (ELit (LString "already formatted"))) (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "dieMsg") (EVar "refusal"))) (arm (PCon "None") () (EMatch (EApp (EVar "formattedParseFault") (EVar "formatted")) (arm (PCon "Some" (PVar "fault")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "fmtFaultLine") (EVar "file")) (EVar "fault")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "putStrLn") (EApp (EVar "wroteLine") (EVar "file")))))))))))))))))))
