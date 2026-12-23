# META
source_lines=189
stages=DESUGAR,MARK
# SOURCE
-- What `term` answers for a stream that is a terminal and for one that is not,
-- in a compiled program and under `medaka run`. The program script gives its
-- command a pseudo-terminal, so the test needs no terminal of its own.

import test.{Expectation, expectEach, expectTextContainsAll, fail}
import test_process.{boundedVerb, medakaBin, withScratchDir}

-- Writes one line for each stream. The lines for `stdout` and `stderr` hold
-- `connected`, `size` and `colorEnabled`, in that order.
probeSource : String
probeSource =
  """
import term as Term

main =
  println "stdin \\{debug (Term.connected Term.stdin)}"
  println
    "stdout \\{debug (Term.connected Term.stdout)} \\{debug (Term.size Term.stdout)} \\{debug (Term.colorEnabled Term.stdout)}"
  println
    "stderr \\{debug (Term.connected Term.stderr)} \\{debug (Term.size Term.stderr)} \\{debug (Term.colorEnabled Term.stderr)}"
"""

-- Asks about `stdout` during and after an open byte channel, which moves the process's
-- descriptor 1 onto standard error. A channel opens only when standard error is another
-- file than standard input and output.
channelSource : String
channelSource =
  """
import stdio_async.{open, release}
import term as Term

main = match open ()
  Err _ => println "open failed"
  Ok channel =>
    let during = (Term.connected Term.stdout, Term.size Term.stdout)
    match release channel
      Err _ => println "release failed"
      Ok () => println "\\{debug during} \\{debug (Term.connected Term.stdout)}"
"""

-- The Linux and macOS forms of script take the command differently. Its input
-- is a pipe because a form may refuse an input such as /dev/null, whose
-- terminal settings it cannot read. It may also echo an end-of-input mark into
-- the output, so the output is searched rather than compared.
terminalScript : String
terminalScript =
  """
if [ "$(uname)" = Linux ]; then
  : | env SHELL=/bin/sh script -qec "$1" /dev/null
else
  : | script -q /dev/null sh -c "$1"
fi
"""

-- Where the program's streams go: all three to a terminal of 100 columns and
-- 30 rows, only `stdout` to that terminal, or none of them.
data Streams = OnTerminal | OnlyStdoutOnTerminal | Redirected

runShell : Streams -> String -> <Exec> Result String (Int, String, String)
runShell OnTerminal command = boundedVerb "sh" [
  "-c",
  terminalScript,
  "terminal",
  "stty cols 100 rows 30; \{command}",
]
runShell OnlyStdoutOnTerminal command =
  runShell OnTerminal "\{command} </dev/null 2>/dev/null"
runShell Redirected command = boundedVerb "sh" ["-c", "\{command} </dev/null"]

-- Runs `program`, a shell command, with only the given color variables set,
-- and passes when its output has every needle.
answers : String -> Streams -> List String -> List String -> <Exec> Expectation
answers program streams variables needles =
  let unset = "env -u NO_COLOR -u FORCE_COLOR -u TERM"
  let command = "\{unset} \{stringJoin " " variables} \{program}"
  match runShell streams command
    Err e => fail "could not run the probe: \{e}"
    Ok (0, out, _) => expectTextContainsAll needles out
    Ok (code, out, err) =>
      fail "the probe exited \{intToString code}: \{debug (out ++ err)}"

terminalSize : String
terminalSize = "Some (Size { width = 100, height = 30 })"

expectAnswers : String -> <Exec> Expectation
expectAnswers program = expectEach [
  (
    "every stream on a terminal",
    answers
      program
      OnTerminal
      ["TERM=xterm"]
      [
        "stdin True",
        "stdout True \{terminalSize} True",
        "stderr True \{terminalSize} True",
      ],
  ),
  (
    "only stdout on a terminal",
    answers
      program
      OnlyStdoutOnTerminal
      ["TERM=xterm"]
      [
        "stdin False",
        "stdout True \{terminalSize} True",
        "stderr False None False",
      ],
  ),
  (
    "NO_COLOR on a terminal",
    answers
      program
      OnTerminal
      ["TERM=xterm", "NO_COLOR=1"]
      [
        "stdout True \{terminalSize} False",
        "stderr True \{terminalSize} False",
      ],
  ),
  (
    "a dumb terminal",
    answers
      program
      OnTerminal
      ["TERM=dumb"]
      ["stdout True \{terminalSize} False"],
  ),
  (
    "no terminal",
    answers
      program
      Redirected
      ["TERM=xterm"]
      [
        "stdin False",
        "stdout False None False",
        "stderr False None False",
      ],
  ),
  (
    "FORCE_COLOR without a terminal",
    answers
      program
      Redirected
      ["TERM=xterm", "FORCE_COLOR=1"]
      [
        "stdout False None True",
        "stderr False None True",
      ],
  ),
]

withProbe : String ->
  (String -> <e> Expectation) ->
  <FileRead, FileWrite | e> Expectation
withProbe text body = withScratchDir (dir =>
  let source = "\{dir}/probe.mdk"
  match writeFile source text
    Err e => fail "could not write \{source}: \{e}"
    Ok _ => body source)

-- [check] on the command that runs the program built from [text].
withCompiled : String ->
  (String -> <Exec, IO> Expectation) ->
  <Exec, IO, FileRead, FileWrite> Expectation
withCompiled text check = withProbe text (source =>
  let binary = "\{source}.out"
  match boundedVerb (medakaBin ()) ["build", source, "-o", binary]
    Ok (0, _, _) => check "'\{binary}'"
    Ok (_, out, err) => fail "could not build the probe: \{out}\{err}"
    Err e => fail "could not start the build: \{e}")

test "a program under `medaka run` sees which of its streams are a terminal" = withProbe
  probeSource
  (source => expectAnswers "'\{medakaBin ()}' run --engine vm '\{source}'")

test "a compiled program sees which of its streams are a terminal" =
  withCompiled probeSource expectAnswers

test "standard output is asked about where an open byte channel keeps it" = withCompiled
  channelSource
  (program =>
    answers
      "\{program} 2>/dev/null"
      OnTerminal
      ["TERM=xterm"]
      ["(True, \{terminalSize}) True"])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectEach" false) (mem "expectTextContainsAll" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "boundedVerb" false) (mem "medakaBin" false) (mem "withScratchDir" false))))
(DTypeSig false "probeSource" (TyCon "String"))
(DFunDef false "probeSource" () (ELit (LString "import term as Term\n\nmain =\n  println \"stdin \\{debug (Term.connected Term.stdin)}\"\n  println\n    \"stdout \\{debug (Term.connected Term.stdout)} \\{debug (Term.size Term.stdout)} \\{debug (Term.colorEnabled Term.stdout)}\"\n  println\n    \"stderr \\{debug (Term.connected Term.stderr)} \\{debug (Term.size Term.stderr)} \\{debug (Term.colorEnabled Term.stderr)}\"\n")))
(DTypeSig false "channelSource" (TyCon "String"))
(DFunDef false "channelSource" () (ELit (LString "import stdio_async.{open, release}\nimport term as Term\n\nmain = match open ()\n  Err _ => println \"open failed\"\n  Ok channel =>\n    let during = (Term.connected Term.stdout, Term.size Term.stdout)\n    match release channel\n      Err _ => println \"release failed\"\n      Ok () => println \"\\{debug during} \\{debug (Term.connected Term.stdout)}\"\n")))
(DTypeSig false "terminalScript" (TyCon "String"))
(DFunDef false "terminalScript" () (ELit (LString "if [ \"$(uname)\" = Linux ]; then\n  : | env SHELL=/bin/sh script -qec \"$1\" /dev/null\nelse\n  : | script -q /dev/null sh -c \"$1\"\nfi\n")))
(DData Private "Streams" () ((variant "OnTerminal" (ConPos)) (variant "OnlyStdoutOnTerminal" (ConPos)) (variant "Redirected" (ConPos))) ())
(DTypeSig false "runShell" (TyFun (TyCon "Streams") (TyFun (TyCon "String") (TyEffect ("Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "runShell" ((PCon "OnTerminal") (PVar "command")) (EApp (EApp (EVar "boundedVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "terminalScript") (ELit (LString "terminal")) (EBinOp "++" (EBinOp "++" (ELit (LString "stty cols 100 rows 30; ")) (EApp (EVar "$core.display") (EVar "command"))) (ELit (LString ""))))))
(DFunDef false "runShell" ((PCon "OnlyStdoutOnTerminal") (PVar "command")) (EApp (EApp (EVar "runShell") (EVar "OnTerminal")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "command"))) (ELit (LString " </dev/null 2>/dev/null")))))
(DFunDef false "runShell" ((PCon "Redirected") (PVar "command")) (EApp (EApp (EVar "boundedVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "command"))) (ELit (LString " </dev/null"))))))
(DTypeSig false "answers" (TyFun (TyCon "String") (TyFun (TyCon "Streams") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec") None (TyCon "Expectation")))))))
(DFunDef false "answers" ((PVar "program") (PVar "streams") (PVar "variables") (PVar "needles")) (EBlock (DoLet false false (PVar "unset") (ELit (LString "env -u NO_COLOR -u FORCE_COLOR -u TERM"))) (DoLet false false (PVar "command") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unset"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "stringJoin") (ELit (LString " "))) (EVar "variables")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "program"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "runShell") (EVar "streams")) (EVar "command")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not run the probe: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EApp (EVar "expectTextContainsAll") (EVar "needles")) (EVar "out"))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the probe exited ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EBinOp "++" (EVar "out") (EVar "err"))))) (ELit (LString "")))))))))
(DTypeSig false "terminalSize" (TyCon "String"))
(DFunDef false "terminalSize" () (ELit (LString "Some (Size { width = 100, height = 30 })")))
(DTypeSig false "expectAnswers" (TyFun (TyCon "String") (TyEffect ("Exec") None (TyCon "Expectation"))))
(DFunDef false "expectAnswers" ((PVar "program")) (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "every stream on a terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "OnTerminal")) (EListLit (ELit (LString "TERM=xterm")))) (EListLit (ELit (LString "stdin True")) (EBinOp "++" (EBinOp "++" (ELit (LString "stdout True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " True"))) (EBinOp "++" (EBinOp "++" (ELit (LString "stderr True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " True")))))) (ETuple (ELit (LString "only stdout on a terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "OnlyStdoutOnTerminal")) (EListLit (ELit (LString "TERM=xterm")))) (EListLit (ELit (LString "stdin False")) (EBinOp "++" (EBinOp "++" (ELit (LString "stdout True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " True"))) (ELit (LString "stderr False None False"))))) (ETuple (ELit (LString "NO_COLOR on a terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "OnTerminal")) (EListLit (ELit (LString "TERM=xterm")) (ELit (LString "NO_COLOR=1")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "stdout True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " False"))) (EBinOp "++" (EBinOp "++" (ELit (LString "stderr True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " False")))))) (ETuple (ELit (LString "a dumb terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "OnTerminal")) (EListLit (ELit (LString "TERM=dumb")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "stdout True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " False")))))) (ETuple (ELit (LString "no terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "Redirected")) (EListLit (ELit (LString "TERM=xterm")))) (EListLit (ELit (LString "stdin False")) (ELit (LString "stdout False None False")) (ELit (LString "stderr False None False"))))) (ETuple (ELit (LString "FORCE_COLOR without a terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "Redirected")) (EListLit (ELit (LString "TERM=xterm")) (ELit (LString "FORCE_COLOR=1")))) (EListLit (ELit (LString "stdout False None True")) (ELit (LString "stderr False None True"))))))))
(DTypeSig false "withProbe" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Expectation"))) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Expectation")))))
(DFunDef false "withProbe" ((PVar "text") (PVar "body")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "source") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/probe.mdk")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "source")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not write ")) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "body") (EVar "source")))))))))
(DTypeSig false "withCompiled" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation")))))
(DFunDef false "withCompiled" ((PVar "text") (PVar "check")) (EApp (EApp (EVar "withProbe") (EVar "text")) (ELam ((PVar "source")) (EBlock (DoLet false false (PVar "binary") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString ".out")))) (DoExpr (EMatch (EApp (EApp (EVar "boundedVerb") (EApp (EVar "medakaBin") (ELit LUnit))) (EListLit (ELit (LString "build")) (EVar "source") (ELit (LString "-o")) (EVar "binary"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "check") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "binary"))) (ELit (LString "'"))))) (arm (PCon "Ok" (PTuple PWild (PVar "out") (PVar "err"))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not build the probe: ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not start the build: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))))))
(DTest false "a program under `medaka run` sees which of its streams are a terminal" (EApp (EApp (EVar "withProbe") (EVar "probeSource")) (ELam ((PVar "source")) (EApp (EVar "expectAnswers") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EApp (EVar "medakaBin") (ELit LUnit)))) (ELit (LString "' run --engine vm '"))) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString "'")))))))
(DTest false "a compiled program sees which of its streams are a terminal" (EApp (EApp (EVar "withCompiled") (EVar "probeSource")) (EVar "expectAnswers")))
(DTest false "standard output is asked about where an open byte channel keeps it" (EApp (EApp (EVar "withCompiled") (EVar "channelSource")) (ELam ((PVar "program")) (EApp (EApp (EApp (EApp (EVar "answers") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "program"))) (ELit (LString " 2>/dev/null")))) (EVar "OnTerminal")) (EListLit (ELit (LString "TERM=xterm")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(True, ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString ") True"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectEach" false) (mem "expectTextContainsAll" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "boundedVerb" false) (mem "medakaBin" false) (mem "withScratchDir" false))))
(DTypeSig false "probeSource" (TyCon "String"))
(DFunDef false "probeSource" () (ELit (LString "import term as Term\n\nmain =\n  println \"stdin \\{debug (Term.connected Term.stdin)}\"\n  println\n    \"stdout \\{debug (Term.connected Term.stdout)} \\{debug (Term.size Term.stdout)} \\{debug (Term.colorEnabled Term.stdout)}\"\n  println\n    \"stderr \\{debug (Term.connected Term.stderr)} \\{debug (Term.size Term.stderr)} \\{debug (Term.colorEnabled Term.stderr)}\"\n")))
(DTypeSig false "channelSource" (TyCon "String"))
(DFunDef false "channelSource" () (ELit (LString "import stdio_async.{open, release}\nimport term as Term\n\nmain = match open ()\n  Err _ => println \"open failed\"\n  Ok channel =>\n    let during = (Term.connected Term.stdout, Term.size Term.stdout)\n    match release channel\n      Err _ => println \"release failed\"\n      Ok () => println \"\\{debug during} \\{debug (Term.connected Term.stdout)}\"\n")))
(DTypeSig false "terminalScript" (TyCon "String"))
(DFunDef false "terminalScript" () (ELit (LString "if [ \"$(uname)\" = Linux ]; then\n  : | env SHELL=/bin/sh script -qec \"$1\" /dev/null\nelse\n  : | script -q /dev/null sh -c \"$1\"\nfi\n")))
(DData Private "Streams" () ((variant "OnTerminal" (ConPos)) (variant "OnlyStdoutOnTerminal" (ConPos)) (variant "Redirected" (ConPos))) ())
(DTypeSig false "runShell" (TyFun (TyCon "Streams") (TyFun (TyCon "String") (TyEffect ("Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "runShell" ((PCon "OnTerminal") (PVar "command")) (EApp (EApp (EVar "boundedVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "terminalScript") (ELit (LString "terminal")) (EBinOp "++" (EBinOp "++" (ELit (LString "stty cols 100 rows 30; ")) (EApp (EVar "$core.display") (EVar "command"))) (ELit (LString ""))))))
(DFunDef false "runShell" ((PCon "OnlyStdoutOnTerminal") (PVar "command")) (EApp (EApp (EVar "runShell") (EVar "OnTerminal")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "command"))) (ELit (LString " </dev/null 2>/dev/null")))))
(DFunDef false "runShell" ((PCon "Redirected") (PVar "command")) (EApp (EApp (EVar "boundedVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "command"))) (ELit (LString " </dev/null"))))))
(DTypeSig false "answers" (TyFun (TyCon "String") (TyFun (TyCon "Streams") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec") None (TyCon "Expectation")))))))
(DFunDef false "answers" ((PVar "program") (PVar "streams") (PVar "variables") (PVar "needles")) (EBlock (DoLet false false (PVar "unset") (ELit (LString "env -u NO_COLOR -u FORCE_COLOR -u TERM"))) (DoLet false false (PVar "command") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unset"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "stringJoin") (ELit (LString " "))) (EVar "variables")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "program"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "runShell") (EVar "streams")) (EVar "command")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not run the probe: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EApp (EVar "expectTextContainsAll") (EVar "needles")) (EVar "out"))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the probe exited ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EBinOp "++" (EVar "out") (EVar "err"))))) (ELit (LString "")))))))))
(DTypeSig false "terminalSize" (TyCon "String"))
(DFunDef false "terminalSize" () (ELit (LString "Some (Size { width = 100, height = 30 })")))
(DTypeSig false "expectAnswers" (TyFun (TyCon "String") (TyEffect ("Exec") None (TyCon "Expectation"))))
(DFunDef false "expectAnswers" ((PVar "program")) (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "every stream on a terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "OnTerminal")) (EListLit (ELit (LString "TERM=xterm")))) (EListLit (ELit (LString "stdin True")) (EBinOp "++" (EBinOp "++" (ELit (LString "stdout True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " True"))) (EBinOp "++" (EBinOp "++" (ELit (LString "stderr True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " True")))))) (ETuple (ELit (LString "only stdout on a terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "OnlyStdoutOnTerminal")) (EListLit (ELit (LString "TERM=xterm")))) (EListLit (ELit (LString "stdin False")) (EBinOp "++" (EBinOp "++" (ELit (LString "stdout True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " True"))) (ELit (LString "stderr False None False"))))) (ETuple (ELit (LString "NO_COLOR on a terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "OnTerminal")) (EListLit (ELit (LString "TERM=xterm")) (ELit (LString "NO_COLOR=1")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "stdout True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " False"))) (EBinOp "++" (EBinOp "++" (ELit (LString "stderr True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " False")))))) (ETuple (ELit (LString "a dumb terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "OnTerminal")) (EListLit (ELit (LString "TERM=dumb")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "stdout True ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString " False")))))) (ETuple (ELit (LString "no terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "Redirected")) (EListLit (ELit (LString "TERM=xterm")))) (EListLit (ELit (LString "stdin False")) (ELit (LString "stdout False None False")) (ELit (LString "stderr False None False"))))) (ETuple (ELit (LString "FORCE_COLOR without a terminal")) (EApp (EApp (EApp (EApp (EVar "answers") (EVar "program")) (EVar "Redirected")) (EListLit (ELit (LString "TERM=xterm")) (ELit (LString "FORCE_COLOR=1")))) (EListLit (ELit (LString "stdout False None True")) (ELit (LString "stderr False None True"))))))))
(DTypeSig false "withProbe" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Expectation"))) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Expectation")))))
(DFunDef false "withProbe" ((PVar "text") (PVar "body")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "source") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/probe.mdk")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "source")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not write ")) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "body") (EVar "source")))))))))
(DTypeSig false "withCompiled" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation")))))
(DFunDef false "withCompiled" ((PVar "text") (PVar "check")) (EApp (EApp (EVar "withProbe") (EVar "text")) (ELam ((PVar "source")) (EBlock (DoLet false false (PVar "binary") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString ".out")))) (DoExpr (EMatch (EApp (EApp (EVar "boundedVerb") (EApp (EVar "medakaBin") (ELit LUnit))) (EListLit (ELit (LString "build")) (EVar "source") (ELit (LString "-o")) (EVar "binary"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "check") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "binary"))) (ELit (LString "'"))))) (arm (PCon "Ok" (PTuple PWild (PVar "out") (PVar "err"))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not build the probe: ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not start the build: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))))))
(DTest false "a program under `medaka run` sees which of its streams are a terminal" (EApp (EApp (EVar "withProbe") (EVar "probeSource")) (ELam ((PVar "source")) (EApp (EVar "expectAnswers") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EApp (EVar "medakaBin") (ELit LUnit)))) (ELit (LString "' run --engine vm '"))) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString "'")))))))
(DTest false "a compiled program sees which of its streams are a terminal" (EApp (EApp (EVar "withCompiled") (EVar "probeSource")) (EVar "expectAnswers")))
(DTest false "standard output is asked about where an open byte channel keeps it" (EApp (EApp (EVar "withCompiled") (EVar "channelSource")) (ELam ((PVar "program")) (EApp (EApp (EApp (EApp (EVar "answers") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "program"))) (ELit (LString " 2>/dev/null")))) (EVar "OnTerminal")) (EListLit (ELit (LString "TERM=xterm")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(True, ")) (EApp (EVar "$core.display") (EVar "terminalSize"))) (ELit (LString ") True"))))))))
