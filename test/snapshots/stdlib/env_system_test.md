# META
source_lines=55
stages=DESUGAR,MARK
# SOURCE
-- What `stdlib/env.mdk` says of the process and the machine, compared with what
-- the system's own tools say. Native only: the tools are other programs.

import env.{Arch(..), Os(..), arch, cpuCount, hostName, os, pid}
import int as Int
import string.{trim}
import test.{
  Expectation, expectAll, expectAtLeast, expectAtMost, expectEqual, fail, pass
}

-- Grades the trimmed output of a program. One that is missing or fails grades
-- nothing: not every system has each of them.
withOutput : (program : String) ->
  List String ->
  (String -> <e> Expectation) ->
  <Exec program | e> Expectation
withOutput program arguments grade = match runCommand program arguments
  Ok (0, out, _) => grade (trim out)
  _ => pass

test "pid is the parent process id of a child" =
  withOutput
    "sh"
    ["-c", "echo $PPID"]
    (out => expectEqual (Some (pid ())) (Int.parse out))

test "hostName is what uname -n prints" =
  withOutput "uname" ["-n"] (out => expectEqual out (hostName ()))

-- `nproc` may count fewer: some versions also apply a container's CPU quota.
test "cpuCount is between what nproc prints and the machine's processors" = expectAll
  [
    expectAtLeast 1 (cpuCount ()),
    withOutput "nproc" [] (out =>
      expectAtLeast (optionOr 0 (Int.parse out)) (cpuCount ())),
    withOutput
      "nproc"
      ["--all"]
      (out => expectAtMost (optionOr 0 (Int.parse out)) (cpuCount ())),
  ]

test "os and arch are what uname prints" = expectAll [
  withOutput
    "uname"
    ["-s"]
    (out => match (out, os)
      ("Linux", Linux) | ("Darwin", MacOs) => pass
      _ => fail "uname -s prints \{out} and os is \{debug os}"),
  withOutput
    "uname"
    ["-m"]
    (out => match (out, arch)
      ("x86_64", X86_64) | ("aarch64", Arm64) | ("arm64", Arm64) => pass
      _ => fail "uname -m prints \{out} and arch is \{debug arch}"),
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("env") ((mem "Arch" true) (mem "Os" true) (mem "arch" false) (mem "cpuCount" false) (mem "hostName" false) (mem "os" false) (mem "pid" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("string") ((mem "trim" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "fail" false) (mem "pass" false))))
(DTypeSig false "withOutput" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Expectation"))) (TyEffect ((atom "Exec" (name "program"))) (Some "e") (TyCon "Expectation"))))))
(DFunDef false "withOutput" ((PVar "program") (PVar "arguments") (PVar "grade")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "program")) (EVar "arguments")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "grade") (EApp (EVar "trim") (EVar "out")))) (arm PWild () (EVar "pass"))))
(DTest false "pid is the parent process id of a child" (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "echo $PPID")))) (ELam ((PVar "out")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "pid") (ELit LUnit)))) (EApp (EVar "Int.parse") (EVar "out"))))))
(DTest false "hostName is what uname -n prints" (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "uname"))) (EListLit (ELit (LString "-n")))) (ELam ((PVar "out")) (EApp (EApp (EVar "expectEqual") (EVar "out")) (EApp (EVar "hostName") (ELit LUnit))))))
(DTest false "cpuCount is between what nproc prints and the machine's processors" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 1))) (EApp (EVar "cpuCount") (ELit LUnit))) (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "nproc"))) (EListLit)) (ELam ((PVar "out")) (EApp (EApp (EVar "expectAtLeast") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "Int.parse") (EVar "out")))) (EApp (EVar "cpuCount") (ELit LUnit))))) (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "nproc"))) (EListLit (ELit (LString "--all")))) (ELam ((PVar "out")) (EApp (EApp (EVar "expectAtMost") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "Int.parse") (EVar "out")))) (EApp (EVar "cpuCount") (ELit LUnit))))))))
(DTest false "os and arch are what uname prints" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "uname"))) (EListLit (ELit (LString "-s")))) (ELam ((PVar "out")) (EMatch (ETuple (EVar "out") (EVar "os")) (arm (POr (PTuple (PLit (LString "Linux")) (PCon "Linux")) (PTuple (PLit (LString "Darwin")) (PCon "MacOs"))) () (EVar "pass")) (arm PWild () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "uname -s prints ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString " and os is "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "os")))) (ELit (LString "")))))))) (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "uname"))) (EListLit (ELit (LString "-m")))) (ELam ((PVar "out")) (EMatch (ETuple (EVar "out") (EVar "arch")) (arm (POr (PTuple (PLit (LString "x86_64")) (PCon "X86_64")) (PTuple (PLit (LString "aarch64")) (PCon "Arm64")) (PTuple (PLit (LString "arm64")) (PCon "Arm64"))) () (EVar "pass")) (arm PWild () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "uname -m prints ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString " and arch is "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "arch")))) (ELit (LString "")))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("env") ((mem "Arch" true) (mem "Os" true) (mem "arch" false) (mem "cpuCount" false) (mem "hostName" false) (mem "os" false) (mem "pid" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("string") ((mem "trim" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "fail" false) (mem "pass" false))))
(DTypeSig false "withOutput" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Expectation"))) (TyEffect ((atom "Exec" (name "program"))) (Some "e") (TyCon "Expectation"))))))
(DFunDef false "withOutput" ((PVar "program") (PVar "arguments") (PVar "grade")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "program")) (EVar "arguments")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "grade") (EApp (EVar "trim") (EVar "out")))) (arm PWild () (EVar "pass"))))
(DTest false "pid is the parent process id of a child" (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "echo $PPID")))) (ELam ((PVar "out")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "pid") (ELit LUnit)))) (EApp (EVar "Int.parse") (EVar "out"))))))
(DTest false "hostName is what uname -n prints" (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "uname"))) (EListLit (ELit (LString "-n")))) (ELam ((PVar "out")) (EApp (EApp (EVar "expectEqual") (EVar "out")) (EApp (EVar "hostName") (ELit LUnit))))))
(DTest false "cpuCount is between what nproc prints and the machine's processors" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 1))) (EApp (EVar "cpuCount") (ELit LUnit))) (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "nproc"))) (EListLit)) (ELam ((PVar "out")) (EApp (EApp (EVar "expectAtLeast") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "Int.parse") (EVar "out")))) (EApp (EVar "cpuCount") (ELit LUnit))))) (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "nproc"))) (EListLit (ELit (LString "--all")))) (ELam ((PVar "out")) (EApp (EApp (EVar "expectAtMost") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "Int.parse") (EVar "out")))) (EApp (EVar "cpuCount") (ELit LUnit))))))))
(DTest false "os and arch are what uname prints" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "uname"))) (EListLit (ELit (LString "-s")))) (ELam ((PVar "out")) (EMatch (ETuple (EVar "out") (EVar "os")) (arm (POr (PTuple (PLit (LString "Linux")) (PCon "Linux")) (PTuple (PLit (LString "Darwin")) (PCon "MacOs"))) () (EVar "pass")) (arm PWild () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "uname -s prints ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString " and os is "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "os")))) (ELit (LString "")))))))) (EApp (EApp (EApp (EVar "withOutput") (ELit (LString "uname"))) (EListLit (ELit (LString "-m")))) (ELam ((PVar "out")) (EMatch (ETuple (EVar "out") (EVar "arch")) (arm (POr (PTuple (PLit (LString "x86_64")) (PCon "X86_64")) (PTuple (PLit (LString "aarch64")) (PCon "Arm64")) (PTuple (PLit (LString "arm64")) (PCon "Arm64"))) () (EVar "pass")) (arm PWild () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "uname -m prints ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString " and arch is "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "arch")))) (ELit (LString "")))))))))))
