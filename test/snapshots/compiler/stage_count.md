# META
source_lines=147
stages=DESUGAR,MARK
# SOURCE
-- Deterministic per-stage CALL counter: how many times each pipeline stage ran in
-- this process, so a duplicated stage shows up as a count rather than as wall time.
--
-- The counter is write-only.  Only `stageDump` reads it, and only to print; no
-- compiler pass may read it, so the output of any pass is the same whether counting
-- is on or off.  `Ref`/`setRef` are typed pure (stdlib/runtime.mdk), so `stageBump`
-- carries no effect row and can sit inside pure stage bodies.
--
-- Counting is off unless MEDAKA_STAGE_COUNTS is set non-empty, read once by
-- `stageCountInit`.  The dump goes to stderr only, as `[stage]<TAB>key<TAB>n`; the
-- prefix differs from MEDAKA_STATS's `[stats]` so a filtered read never mixes them.
--
-- The type-error trace obeys the same rule and leaves with the same dump.  It is off
-- unless MEDAKA_TC_TRACE is set non-empty.  On, every error the typechecker records
-- adds the line
--
--   [tc-trace]<TAB>code<TAB>pass<TAB>module.binding<TAB>[file:]line:col<TAB>message
--
-- where the pass is the function of `types/tc_module.mdk` that was running, and the
-- binding the one being inferred (`-` outside every binding).

import list.{partition, reverse}
import string.{split, startsWith, takeWhile}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup, omKeys}
import support.util.{joinNl}

stageCountOn : Ref Bool
stageCountOn = Ref False

stageCounts : Ref (OrdMap Int)
stageCounts = Ref omEmpty

-- Count one run of the stage named `key`; a no-op when counting is off.
export
stageBump : String -> Unit
stageBump key = match !stageCountOn
  True => stageCounts := omInsert key (countOf key + 1) !stageCounts
  False => ()

countOf : String -> Int
countOf key = optionOr 0 (omLookup key !stageCounts)

-- Turn counting on when MEDAKA_STAGE_COUNTS is set and non-empty, and the
-- type-error trace on when MEDAKA_TC_TRACE is.
export
stageCountInit : Unit -> <IO> Unit
stageCountInit () =
  typeTraceInit ()
  match getEnv "MEDAKA_STAGE_COUNTS"
    Some v => stageCountOn := v /= ""
    None => ()

-- One `[stage]` line per key, sorted; "" when counting is off.
export
stageReport : Unit -> <e> String
stageReport () = match !stageCountOn
  True =>
    stringConcat
      (map
        (key => "\{stagePrefix}\{key}\t\{countOf key}\n")
        (omKeys !stageCounts))
  False => ""

-- Print `stageReport`, then the type-error trace, to stderr.
export
stageDump : Unit -> <IO> Unit
stageDump () = match stageReport () ++ typeTraceReport ()
  "" => ()
  report => ePutStr report

-- Every process exit goes through here, so the dump runs on error exits too.
-- `stageDump` is the only dump, so each process prints its counts exactly once.
export
stageExit : Int -> <IO> Unit
stageExit code =
  stageDump ()
  exit code

-- Report an error and flush this process's counters before exiting.
export
failWith : String -> <IO> Unit
failWith msg =
  ePutStrLn msg
  stageExit 1

stagePrefix : String
stagePrefix = "[stage]\t"

-- True for a line `stageDump` printed, a stage's or the trace's; the build driver
-- separates a child's from its other stderr with it.
export
isStageLine : String -> Bool
isStageLine l = startsWith stagePrefix l || isTypeTraceLine l

-- A child process's `[stage]` and `[tc-trace]` lines belong to this process's stderr
-- on every route, `--json` included, so they are lifted out of the child's captured
-- stderr before any route decides what to embed or forward.  The rest of the
-- child's stream is returned unchanged when it has no stage lines.
export
forwardStageLines : String -> <IO> String
forwardStageLines err =
  let (stage, rest) = partition isStageLine (split "\n" err)
  let _ = match stage
    [] => ()
    _ => ePutStrLn (joinNl stage)
  joinNl rest

-- The pass now running and the lines so far, newest first; `None` when off.
typeTrace : Ref (Option (String, List String))
typeTrace = Ref None

typeTraceInit : Unit -> <IO> Unit
typeTraceInit () = match getEnv "MEDAKA_TC_TRACE"
  Some v if v /= "" => typeTrace := Some ("graph", [])
  _ => ()

-- Names the pass that runs from here on.
export
enterPass : String -> Unit
enterPass pass = match !typeTrace
  None => ()
  Some (_, lines) => typeTrace := Some (pass, lines)

-- Notes one recorded error; [describe] gives its line without the pass.
export
noteTypeError : (Unit -> (String, String)) -> Unit
noteTypeError describe = match !typeTrace
  None => ()
  Some (pass, lines) =>
    let (code, rest) = describe ()
    let line = "\{tracePrefix}\{code}\t\{pass}\t\{firstLine rest}"
    typeTrace := Some (pass, line :: lines)

firstLine : String -> String
firstLine = takeWhile (/= '\n')

-- The lines in the order the errors were recorded, "" when there are none.
typeTraceReport : Unit -> String
typeTraceReport () = match !typeTrace
  None => ""
  Some (_, lines) => stringConcat (map (l => "\{l}\n") (reverse lines))

tracePrefix : String
tracePrefix = "[tc-trace]\t"

isTypeTraceLine : String -> Bool
isTypeTraceLine l = startsWith tracePrefix l
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "startsWith" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DTypeSig false "stageCountOn" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "stageCountOn" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "stageCounts" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "stageCounts" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig true "stageBump" (TyFun (TyCon "String") (TyCon "Unit")))
(DFunDef false "stageBump" ((PVar "key")) (EMatch (EUnOp "!" (EVar "stageCountOn")) (arm (PCon "True") () (EApp (EApp (EVar "$setRef") (EVar "stageCounts")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "+" (EApp (EVar "countOf") (EVar "key")) (ELit (LInt 1)))) (EUnOp "!" (EVar "stageCounts"))))) (arm (PCon "False") () (ELit LUnit))))
(DTypeSig false "countOf" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "countOf" ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EVar "stageCounts")))))
(DTypeSig true "stageCountInit" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "stageCountInit" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "typeTraceInit") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_STAGE_COUNTS"))) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EVar "$setRef") (EVar "stageCountOn")) (EBinOp "/=" (EVar "v") (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "stageReport" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "String"))))
(DFunDef false "stageReport" ((PLit LUnit)) (EMatch (EUnOp "!" (EVar "stageCountOn")) (arm (PCon "True") () (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stagePrefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "countOf") (EVar "key")))) (ELit (LString "\n"))))) (EApp (EVar "omKeys") (EUnOp "!" (EVar "stageCounts")))))) (arm (PCon "False") () (ELit (LString "")))))
(DTypeSig true "stageDump" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "stageDump" ((PLit LUnit)) (EMatch (EBinOp "++" (EApp (EVar "stageReport") (ELit LUnit)) (EApp (EVar "typeTraceReport") (ELit LUnit))) (arm (PLit (LString "")) () (ELit LUnit)) (arm (PVar "report") () (EApp (EVar "ePutStr") (EVar "report")))))
(DTypeSig true "stageExit" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "stageExit" ((PVar "code")) (EBlock (DoExpr (EApp (EVar "stageDump") (ELit LUnit))) (DoExpr (EApp (EVar "exit") (EVar "code")))))
(DTypeSig true "failWith" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "failWith" ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig false "stagePrefix" (TyCon "String"))
(DFunDef false "stagePrefix" () (ELit (LString "[stage]\t")))
(DTypeSig true "isStageLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isStageLine" ((PVar "l")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (EVar "stagePrefix")) (EVar "l")) (EApp (EVar "isTypeTraceLine") (EVar "l"))))
(DTypeSig true "forwardStageLines" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "forwardStageLines" ((PVar "err")) (EBlock (DoLet false false (PTuple (PVar "stage") (PVar "rest")) (EApp (EApp (EVar "partition") (EVar "isStageLine")) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "err")))) (DoLet false false PWild (EMatch (EVar "stage") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EVar "stage")))))) (DoExpr (EApp (EVar "joinNl") (EVar "rest")))))
(DTypeSig false "typeTrace" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "typeTrace" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "typeTraceInit" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "typeTraceInit" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_TC_TRACE"))) (arm (PCon "Some" (PVar "v")) ((GBool (EBinOp "/=" (EVar "v") (ELit (LString ""))))) (EApp (EApp (EVar "$setRef") (EVar "typeTrace")) (EApp (EVar "Some") (ETuple (ELit (LString "graph")) (EListLit))))) (arm PWild () (ELit LUnit))))
(DTypeSig true "enterPass" (TyFun (TyCon "String") (TyCon "Unit")))
(DFunDef false "enterPass" ((PVar "pass")) (EMatch (EUnOp "!" (EVar "typeTrace")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple PWild (PVar "lines"))) () (EApp (EApp (EVar "$setRef") (EVar "typeTrace")) (EApp (EVar "Some") (ETuple (EVar "pass") (EVar "lines")))))))
(DTypeSig true "noteTypeError" (TyFun (TyFun (TyCon "Unit") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))
(DFunDef false "noteTypeError" ((PVar "describe")) (EMatch (EUnOp "!" (EVar "typeTrace")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "pass") (PVar "lines"))) () (EBlock (DoLet false false (PTuple (PVar "code") (PVar "rest")) (EApp (EVar "describe") (ELit LUnit))) (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tracePrefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "pass"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "rest")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "typeTrace")) (EApp (EVar "Some") (ETuple (EVar "pass") (EBinOp "::" (EVar "line") (EVar "lines"))))))))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" () (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar "\n"))))))
(DTypeSig false "typeTraceReport" (TyFun (TyCon "Unit") (TyCon "String")))
(DFunDef false "typeTraceReport" ((PLit LUnit)) (EMatch (EUnOp "!" (EVar "typeTrace")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PTuple PWild (PVar "lines"))) () (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\n"))))) (EApp (EVar "reverse") (EVar "lines")))))))
(DTypeSig false "tracePrefix" (TyCon "String"))
(DFunDef false "tracePrefix" () (ELit (LString "[tc-trace]\t")))
(DTypeSig false "isTypeTraceLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTypeTraceLine" ((PVar "l")) (EApp (EApp (EVar "startsWith") (EVar "tracePrefix")) (EVar "l")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "startsWith" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DTypeSig false "stageCountOn" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "stageCountOn" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "stageCounts" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "stageCounts" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig true "stageBump" (TyFun (TyCon "String") (TyCon "Unit")))
(DFunDef false "stageBump" ((PVar "key")) (EMatch (EUnOp "!" (EVar "stageCountOn")) (arm (PCon "True") () (EApp (EApp (EVar "$setRef") (EVar "stageCounts")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "+" (EApp (EVar "countOf") (EVar "key")) (ELit (LInt 1)))) (EUnOp "!" (EVar "stageCounts"))))) (arm (PCon "False") () (ELit LUnit))))
(DTypeSig false "countOf" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "countOf" ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EVar "stageCounts")))))
(DTypeSig true "stageCountInit" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "stageCountInit" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "typeTraceInit") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_STAGE_COUNTS"))) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EVar "$setRef") (EVar "stageCountOn")) (EBinOp "/=" (EVar "v") (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "stageReport" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "String"))))
(DFunDef false "stageReport" ((PLit LUnit)) (EMatch (EUnOp "!" (EVar "stageCountOn")) (arm (PCon "True") () (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stagePrefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "countOf") (EVar "key")))) (ELit (LString "\n"))))) (EApp (EVar "omKeys") (EUnOp "!" (EVar "stageCounts")))))) (arm (PCon "False") () (ELit (LString "")))))
(DTypeSig true "stageDump" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "stageDump" ((PLit LUnit)) (EMatch (EBinOp "++" (EApp (EVar "stageReport") (ELit LUnit)) (EApp (EVar "typeTraceReport") (ELit LUnit))) (arm (PLit (LString "")) () (ELit LUnit)) (arm (PVar "report") () (EApp (EVar "ePutStr") (EVar "report")))))
(DTypeSig true "stageExit" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "stageExit" ((PVar "code")) (EBlock (DoExpr (EApp (EVar "stageDump") (ELit LUnit))) (DoExpr (EApp (EVar "exit") (EVar "code")))))
(DTypeSig true "failWith" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "failWith" ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig false "stagePrefix" (TyCon "String"))
(DFunDef false "stagePrefix" () (ELit (LString "[stage]\t")))
(DTypeSig true "isStageLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isStageLine" ((PVar "l")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (EVar "stagePrefix")) (EVar "l")) (EApp (EVar "isTypeTraceLine") (EVar "l"))))
(DTypeSig true "forwardStageLines" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "forwardStageLines" ((PVar "err")) (EBlock (DoLet false false (PTuple (PVar "stage") (PVar "rest")) (EApp (EApp (EVar "partition") (EVar "isStageLine")) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "err")))) (DoLet false false PWild (EMatch (EVar "stage") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EVar "stage")))))) (DoExpr (EApp (EVar "joinNl") (EVar "rest")))))
(DTypeSig false "typeTrace" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "typeTrace" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "typeTraceInit" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "typeTraceInit" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_TC_TRACE"))) (arm (PCon "Some" (PVar "v")) ((GBool (EBinOp "/=" (EVar "v") (ELit (LString ""))))) (EApp (EApp (EVar "$setRef") (EVar "typeTrace")) (EApp (EVar "Some") (ETuple (ELit (LString "graph")) (EListLit))))) (arm PWild () (ELit LUnit))))
(DTypeSig true "enterPass" (TyFun (TyCon "String") (TyCon "Unit")))
(DFunDef false "enterPass" ((PVar "pass")) (EMatch (EUnOp "!" (EVar "typeTrace")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple PWild (PVar "lines"))) () (EApp (EApp (EVar "$setRef") (EVar "typeTrace")) (EApp (EVar "Some") (ETuple (EVar "pass") (EVar "lines")))))))
(DTypeSig true "noteTypeError" (TyFun (TyFun (TyCon "Unit") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))
(DFunDef false "noteTypeError" ((PVar "describe")) (EMatch (EUnOp "!" (EVar "typeTrace")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "pass") (PVar "lines"))) () (EBlock (DoLet false false (PTuple (PVar "code") (PVar "rest")) (EApp (EVar "describe") (ELit LUnit))) (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tracePrefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "pass"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "rest")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "typeTrace")) (EApp (EVar "Some") (ETuple (EVar "pass") (EBinOp "::" (EVar "line") (EVar "lines"))))))))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" () (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar "\n"))))))
(DTypeSig false "typeTraceReport" (TyFun (TyCon "Unit") (TyCon "String")))
(DFunDef false "typeTraceReport" ((PLit LUnit)) (EMatch (EUnOp "!" (EVar "typeTrace")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PTuple PWild (PVar "lines"))) () (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\n"))))) (EApp (EVar "reverse") (EVar "lines")))))))
(DTypeSig false "tracePrefix" (TyCon "String"))
(DFunDef false "tracePrefix" () (ELit (LString "[tc-trace]\t")))
(DTypeSig false "isTypeTraceLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTypeTraceLine" ((PVar "l")) (EApp (EApp (EVar "startsWith") (EVar "tracePrefix")) (EVar "l")))
