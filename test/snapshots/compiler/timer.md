# META
source_lines=211
stages=DESUGAR,MARK
# SOURCE
-- Per-stage wall-clock timing helpers for the self-hosted pipeline.
-- Guarded by the MEDAKA_PERF environment variable: when unset, emitPhase and
-- emitTotal are no-ops, so drivers that import this module produce byte-identical
-- stdout to their un-instrumented counterparts.
--
-- Typical usage in a perf driver:
--   let on  = perfEnabled ()
--   let t0  = now ()
--   let res = ...stage work...
--   let t1  = now ()
--   let _   = emitPhase on "stage" (t1 - t0) "N decls"
--   ...
--   let _   = emitTotal on (tEnd - tStart)
--
-- All timing output goes to stderr so stdout is not disturbed — with ONE
-- documented exception, the sink below: `medaka run --json`'s machine channel
-- IS stderr (its stdout belongs to the user program), so for that single verb
-- this module's premise inverts and stderr is what must stay undisturbed.

import support.util.{listLen, reverseL}

-- ── the `run --json` routing sink (C4, docs/ops/CLI-CONFORMANCE.md §4) ──────
-- When ARMED, every `[perf]`/`[stats]` line this module would have written to
-- stderr is BUFFERED instead, and `medaka run --json` folds the buffer into its
-- one JSON envelope as a `perf` array.  Routed, never suppressed
-- ([W-QUIETER]): dropping the lines under `--json` would make `MEDAKA_PERF=1`
-- silently do nothing on the one verb whose channel needed the fix.
--
-- DISARMED by default, so the other fifteen verbs — and `medaka run` without
-- `--json` — write exactly the bytes they wrote before, which is what
-- `diff_compiler_perf_scaling.sh` and `profile_compiler.sh` parse with
-- `awk -F'\t'`.  Only `runRunCmd` arms it, and only under `--json`.
export
perfSinkOn : Ref Bool
perfSinkOn = Ref False

-- Buffered lines, newest first (`takePerfSink` reverses).
perfSinkLines : Ref (List String)
perfSinkLines = Ref []

-- The single routing decision for every line this module emits.  Every emitter
-- below goes through here rather than calling `ePutStrLn` itself, so the sink
-- cannot be half-applied and the line FORMAT stays defined in exactly one place
-- per emitter.
emitTimerLine : String -> <IO> Unit
emitTimerLine line =
  if !perfSinkOn then
    perfSinkLines := line :: !perfSinkLines
  else
    ePutStrLn line

-- Drain the sink, oldest line first.  Draining (rather than peeking) keeps a
-- second read from re-emitting lines the envelope already carries.
export
takePerfSink : Unit -> <e> List String
takePerfSink _ =
  let ls = !perfSinkLines
  perfSinkLines := []
  reverseL ls

export
peekPerfSink : Unit -> <e> List String
peekPerfSink _ = reverseL !perfSinkLines

-- Drain the sink to stderr as prose — `flushStaleNoticeProse`'s
-- (`medaka_cli.mdk`) sibling for the OTHER deferred `run --json` notice, and
-- the same shape.  The sink is armed for the whole of `runRunCmd`, but only
-- the paths that reach an envelope emitter drain it there; the error arms
-- exit through `runAbort`, which emits human prose rather than the envelope,
-- so without this call every staged `[perf]` line dies at process exit —
-- `MEDAKA_PERF=1 medaka run --json <file-with-a-compile-error>` silently doing
-- nothing, which is a severity INCREASE ([W-QUIETER]), not a channel choice.
-- Routed on every path, dropped on none.
--
-- A no-op when the sink is empty, which it always is unless BOTH `--json` and
-- `MEDAKA_PERF` are on ⇒ every other invocation stays byte-identical.  Drains
-- (via `takePerfSink`) rather than peeks, so a later envelope on the same run
-- could not re-emit these lines.
export
flushPerfSinkProse : Unit -> <IO> Unit
flushPerfSinkProse _ = putTimerLines (takePerfSink ())

putTimerLines : List String -> <IO> Unit
putTimerLines ls = each ePutStrLn ls

-- True when MEDAKA_PERF is set to any value in the environment.
export
perfEnabled : Unit -> <IO> Bool
perfEnabled () = isSome (getEnv "MEDAKA_PERF")

-- True when MEDAKA_STATS is set to any value in the environment.
--
-- Gates the emitter's table-cardinality dump (llvm_emit.mdk's `emitProgram`
-- entry/exit) — issue #542: a source grep for a dispatch/impl table can
-- undercount the real table by 20x-59x, so this reports the number the
-- emitter itself built rather than one reconstructed from source text.
-- SEPARATE from MEDAKA_PERF (timing) and MEDAKA_PERF_WASM (wasm work-gating)
-- — same "set to any value" rule as `perfEnabled`, not `perfWasmEnabled`'s
-- empty-string exception, because this only gates PRINTING, never work.
export
statsEnabled : Unit -> <IO> Bool
statsEnabled () = isSome (getEnv "MEDAKA_STATS")

-- Emit one named table cardinality to stderr. No-op when on = False.
-- Format: [stats] <label>\t<count>
export
emitStat : Bool -> String -> Int -> <IO> Unit
emitStat False _ _ = ()
emitStat True label count =
  emitTimerLine "[stats] \{label}\t\{intToString count}"

-- Emit a whole list of (label, count) pairs — the call shape
-- `llvm_emit.mdk`'s `emitProgramWithStats` returns. No-op (per element) when
-- on = False.
export
emitStats : Bool -> List (String, Int) -> <IO> Unit
emitStats on stats = each ((label, count) => emitStat on label count) stats

-- Whether MEDAKA_PERF_WASM is set to anything but the empty string, so that
-- `MEDAKA_PERF_WASM="$flag"` with an unset flag is off.  (`perfEnabled` counts an
-- empty value as on.)
--
-- It decides whether the `wasm-emit` stage runs at all, since that costs about ten
-- times `emit`.  A caller must branch on it: `wasmText cprog` passed to
-- `emitPhaseAO` runs whether or not its row is printed.
export
perfWasmEnabled : Unit -> <IO> Bool
perfWasmEnabled () = match getEnv "MEDAKA_PERF_WASM"
  Some "" => False
  Some _ => True
  None => False

-- Current wall-clock time in seconds (gettimeofday).
export
now : Unit -> <IO> Float
now () = wallTimeSec ()

-- Emit one timed phase to stderr.  Label, elapsed time (seconds), and an ops
-- string (free-form: "N decls", "runtime+core", etc).  No-op when on = False.
-- Format: [perf] <label>\t<elapsed>s\t<ops>
export
emitPhase : Bool -> String -> Float -> String -> <IO> Unit
emitPhase False _ _ _ = ()
emitPhase True label elapsed ops =
  emitTimerLine "[perf] \{label}\t\{floatToString elapsed}s\t\{ops}"

-- Start time of the verb currently running, recorded by `perfArm`; negative
-- means "no verb started", or the abort total was already emitted.
perfStartT : Ref Float
perfStartT = Ref (0.0 - 1.0)

-- Record `t0` as the verb's start so an error exit can still close the table
-- with a `total` row (`emitAbortTotal`).  Called once a verb has validated its
-- arguments; a usage error never arms it and so prints no `[perf]` row.
export
perfArm : Float -> <IO> Unit
perfArm t0 = perfStartT := t0

-- Close the `[perf]` table on an error exit: emit `total` from the recorded
-- start when MEDAKA_PERF is on.  One-shot (it clears the start), so layered
-- abort helpers cannot print two totals; a no-op when no verb recorded a start.
export
emitAbortTotal : Unit -> <IO> Unit
emitAbortTotal () =
  let t0 = !perfStartT
  if t0 < 0.0 then
    ()
  else
    perfStartT := 0.0 - 1.0
    emitTotal (perfEnabled ()) (now () - t0)

-- Emit the total pipeline time to stderr.  No-op when on = False.
export
emitTotal : Bool -> Float -> <IO> Unit
emitTotal False _ = ()
emitTotal True elapsed =
  emitTimerLine ("[perf] total\t" ++ floatToString elapsed ++ "s")

-- Count total declarations across a list of (moduleId, decls) pairs.
-- Used by drivers as a cheap proxy for "work units" without modifying stages.
export
totalDecls : List (String, List a) -> Int
totalDecls modules = sum (map ((_, ds) => listLen ds) modules)

-- GC-backed allocation snapshot: total bytes allocated since process start.
-- Use paired snapshots to measure per-stage byte allocations.
-- Backed by Gc.allocated_bytes (monotonically increasing float).
export
allocSnap : Unit -> <IO> Float
allocSnap () = allocBytes ()

-- Extended total emit with allocation (four-field format to match emitPhaseAO).
export
emitTotalA : Bool -> Float -> Float -> <IO> Unit
emitTotalA False _ _ = ()
emitTotalA True elapsed allocTotal =
  emitTimerLine
    "[perf] total\t\{floatToString elapsed}s\t\{floatToString (allocTotal / 1048576.0)}MB\t"

-- One stage's row, with its operation count (`opSnap` after less `opSnap` before)
-- as the fifth field:
--   [perf] <label>\t<elapsed>s\t<allocMB>MB\t<ops>\t<opDelta>
--
-- `<ops>` is free text with spaces in it, so the count is read by splitting on tabs
-- (ops_from in test/diff_compiler_perf_scaling.sh).
export
emitPhaseAO : Bool -> String -> Float -> Float -> String -> Int -> <IO> Unit
emitPhaseAO False _ _ _ _ _ = ()
emitPhaseAO True label elapsed allocDelta ops opDelta =
  emitTimerLine
    "[perf] \{label}\t\{floatToString elapsed}s\t\{floatToString (allocDelta / 1048576.0)}MB\t\{ops}\t\{intToString opDelta}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false))))
(DTypeSig true "perfSinkOn" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "perfSinkOn" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "perfSinkLines" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "perfSinkLines" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "emitTimerLine" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitTimerLine" ((PVar "line")) (EIf (EUnOp "!" (EVar "perfSinkOn")) (EApp (EApp (EVar "$setRef") (EVar "perfSinkLines")) (EBinOp "::" (EVar "line") (EUnOp "!" (EVar "perfSinkLines")))) (EApp (EVar "ePutStrLn") (EVar "line"))))
(DTypeSig true "takePerfSink" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "takePerfSink" (PWild) (EBlock (DoLet false false (PVar "ls") (EUnOp "!" (EVar "perfSinkLines"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "perfSinkLines")) (EListLit))) (DoExpr (EApp (EVar "reverseL") (EVar "ls")))))
(DTypeSig true "peekPerfSink" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "peekPerfSink" (PWild) (EApp (EVar "reverseL") (EUnOp "!" (EVar "perfSinkLines"))))
(DTypeSig true "flushPerfSinkProse" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "flushPerfSinkProse" (PWild) (EApp (EVar "putTimerLines") (EApp (EVar "takePerfSink") (ELit LUnit))))
(DTypeSig false "putTimerLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "putTimerLines" ((PVar "ls")) (EApp (EApp (EVar "each") (EVar "ePutStrLn")) (EVar "ls")))
(DTypeSig true "perfEnabled" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "perfEnabled" ((PLit LUnit)) (EApp (EVar "isSome") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_PERF")))))
(DTypeSig true "statsEnabled" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "statsEnabled" ((PLit LUnit)) (EApp (EVar "isSome") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_STATS")))))
(DTypeSig true "emitStat" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitStat" ((PCon "False") PWild PWild) (ELit LUnit))
(DFunDef false "emitStat" ((PCon "True") (PVar "label") (PVar "count")) (EApp (EVar "emitTimerLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[stats] ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "count")))) (ELit (LString "")))))
(DTypeSig true "emitStats" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitStats" ((PVar "on") (PVar "stats")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "label") (PVar "count"))) (EApp (EApp (EApp (EVar "emitStat") (EVar "on")) (EVar "label")) (EVar "count")))) (EVar "stats")))
(DTypeSig true "perfWasmEnabled" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "perfWasmEnabled" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_PERF_WASM"))) (arm (PCon "Some" (PLit (LString ""))) () (EVar "False")) (arm (PCon "Some" PWild) () (EVar "True")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "now" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "now" ((PLit LUnit)) (EApp (EVar "wallTimeSec") (ELit LUnit)))
(DTypeSig true "emitPhase" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "emitPhase" ((PCon "False") PWild PWild PWild) (ELit LUnit))
(DFunDef false "emitPhase" ((PCon "True") (PVar "label") (PVar "elapsed") (PVar "ops")) (EApp (EVar "emitTimerLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[perf] ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EVar "elapsed")))) (ELit (LString "s\t"))) (EApp (EVar "$core.display") (EVar "ops"))) (ELit (LString "")))))
(DTypeSig false "perfStartT" (TyApp (TyCon "Ref") (TyCon "Float")))
(DFunDef false "perfStartT" () (EApp (EVar "Ref") (EBinOp "-" (ELit (LFloat 0.0)) (ELit (LFloat 1.0)))))
(DTypeSig true "perfArm" (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "perfArm" ((PVar "t0")) (EApp (EApp (EVar "$setRef") (EVar "perfStartT")) (EVar "t0")))
(DTypeSig true "emitAbortTotal" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitAbortTotal" ((PLit LUnit)) (EBlock (DoLet false false (PVar "t0") (EUnOp "!" (EVar "perfStartT"))) (DoExpr (EIf (EBinOp "<" (EVar "t0") (ELit (LFloat 0.0))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "perfStartT")) (EBinOp "-" (ELit (LFloat 0.0)) (ELit (LFloat 1.0))))) (DoExpr (EApp (EApp (EVar "emitTotal") (EApp (EVar "perfEnabled") (ELit LUnit))) (EBinOp "-" (EApp (EVar "now") (ELit LUnit)) (EVar "t0")))))))))
(DTypeSig true "emitTotal" (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitTotal" ((PCon "False") PWild) (ELit LUnit))
(DFunDef false "emitTotal" ((PCon "True") (PVar "elapsed")) (EApp (EVar "emitTimerLine") (EBinOp "++" (EBinOp "++" (ELit (LString "[perf] total\t")) (EApp (EVar "floatToString") (EVar "elapsed"))) (ELit (LString "s")))))
(DTypeSig true "totalDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyVar "a")))) (TyCon "Int")))
(DFunDef false "totalDecls" ((PVar "modules")) (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "ds"))) (EApp (EVar "listLen") (EVar "ds")))) (EVar "modules"))))
(DTypeSig true "allocSnap" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "allocSnap" ((PLit LUnit)) (EApp (EVar "allocBytes") (ELit LUnit)))
(DTypeSig true "emitTotalA" (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitTotalA" ((PCon "False") PWild PWild) (ELit LUnit))
(DFunDef false "emitTotalA" ((PCon "True") (PVar "elapsed") (PVar "allocTotal")) (EApp (EVar "emitTimerLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[perf] total\t")) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EVar "elapsed")))) (ELit (LString "s\t"))) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EBinOp "/" (EVar "allocTotal") (ELit (LFloat 1048576.0)))))) (ELit (LString "MB\t")))))
(DTypeSig true "emitPhaseAO" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "emitPhaseAO" ((PCon "False") PWild PWild PWild PWild PWild) (ELit LUnit))
(DFunDef false "emitPhaseAO" ((PCon "True") (PVar "label") (PVar "elapsed") (PVar "allocDelta") (PVar "ops") (PVar "opDelta")) (EApp (EVar "emitTimerLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[perf] ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EVar "elapsed")))) (ELit (LString "s\t"))) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EBinOp "/" (EVar "allocDelta") (ELit (LFloat 1048576.0)))))) (ELit (LString "MB\t"))) (EApp (EVar "$core.display") (EVar "ops"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "opDelta")))) (ELit (LString "")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false))))
(DTypeSig true "perfSinkOn" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "perfSinkOn" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "perfSinkLines" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "perfSinkLines" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "emitTimerLine" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitTimerLine" ((PVar "line")) (EIf (EUnOp "!" (EVar "perfSinkOn")) (EApp (EApp (EVar "$setRef") (EVar "perfSinkLines")) (EBinOp "::" (EVar "line") (EUnOp "!" (EVar "perfSinkLines")))) (EApp (EVar "ePutStrLn") (EVar "line"))))
(DTypeSig true "takePerfSink" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "takePerfSink" (PWild) (EBlock (DoLet false false (PVar "ls") (EUnOp "!" (EVar "perfSinkLines"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "perfSinkLines")) (EListLit))) (DoExpr (EApp (EVar "reverseL") (EVar "ls")))))
(DTypeSig true "peekPerfSink" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "peekPerfSink" (PWild) (EApp (EVar "reverseL") (EUnOp "!" (EVar "perfSinkLines"))))
(DTypeSig true "flushPerfSinkProse" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "flushPerfSinkProse" (PWild) (EApp (EVar "putTimerLines") (EApp (EVar "takePerfSink") (ELit LUnit))))
(DTypeSig false "putTimerLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "putTimerLines" ((PVar "ls")) (EApp (EApp (EDictApp "each") (EVar "ePutStrLn")) (EVar "ls")))
(DTypeSig true "perfEnabled" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "perfEnabled" ((PLit LUnit)) (EApp (EVar "isSome") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_PERF")))))
(DTypeSig true "statsEnabled" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "statsEnabled" ((PLit LUnit)) (EApp (EVar "isSome") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_STATS")))))
(DTypeSig true "emitStat" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitStat" ((PCon "False") PWild PWild) (ELit LUnit))
(DFunDef false "emitStat" ((PCon "True") (PVar "label") (PVar "count")) (EApp (EVar "emitTimerLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[stats] ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EDictApp "count")))) (ELit (LString "")))))
(DTypeSig true "emitStats" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitStats" ((PVar "on") (PVar "stats")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "label") (PVar "count"))) (EApp (EApp (EApp (EVar "emitStat") (EVar "on")) (EVar "label")) (EDictApp "count")))) (EVar "stats")))
(DTypeSig true "perfWasmEnabled" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "perfWasmEnabled" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_PERF_WASM"))) (arm (PCon "Some" (PLit (LString ""))) () (EVar "False")) (arm (PCon "Some" PWild) () (EVar "True")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "now" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "now" ((PLit LUnit)) (EApp (EVar "wallTimeSec") (ELit LUnit)))
(DTypeSig true "emitPhase" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "emitPhase" ((PCon "False") PWild PWild PWild) (ELit LUnit))
(DFunDef false "emitPhase" ((PCon "True") (PVar "label") (PVar "elapsed") (PVar "ops")) (EApp (EVar "emitTimerLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[perf] ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EVar "elapsed")))) (ELit (LString "s\t"))) (EApp (EVar "$core.display") (EVar "ops"))) (ELit (LString "")))))
(DTypeSig false "perfStartT" (TyApp (TyCon "Ref") (TyCon "Float")))
(DFunDef false "perfStartT" () (EApp (EVar "Ref") (EBinOp "-" (ELit (LFloat 0.0)) (ELit (LFloat 1.0)))))
(DTypeSig true "perfArm" (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "perfArm" ((PVar "t0")) (EApp (EApp (EVar "$setRef") (EVar "perfStartT")) (EVar "t0")))
(DTypeSig true "emitAbortTotal" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitAbortTotal" ((PLit LUnit)) (EBlock (DoLet false false (PVar "t0") (EUnOp "!" (EVar "perfStartT"))) (DoExpr (EIf (EBinOp "<" (EVar "t0") (ELit (LFloat 0.0))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "perfStartT")) (EBinOp "-" (ELit (LFloat 0.0)) (ELit (LFloat 1.0))))) (DoExpr (EApp (EApp (EVar "emitTotal") (EApp (EVar "perfEnabled") (ELit LUnit))) (EBinOp "-" (EApp (EVar "now") (ELit LUnit)) (EVar "t0")))))))))
(DTypeSig true "emitTotal" (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitTotal" ((PCon "False") PWild) (ELit LUnit))
(DFunDef false "emitTotal" ((PCon "True") (PVar "elapsed")) (EApp (EVar "emitTimerLine") (EBinOp "++" (EBinOp "++" (ELit (LString "[perf] total\t")) (EApp (EVar "floatToString") (EVar "elapsed"))) (ELit (LString "s")))))
(DTypeSig true "totalDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyVar "a")))) (TyCon "Int")))
(DFunDef false "totalDecls" ((PVar "modules")) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "ds"))) (EApp (EVar "listLen") (EVar "ds")))) (EVar "modules"))))
(DTypeSig true "allocSnap" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "allocSnap" ((PLit LUnit)) (EApp (EVar "allocBytes") (ELit LUnit)))
(DTypeSig true "emitTotalA" (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitTotalA" ((PCon "False") PWild PWild) (ELit LUnit))
(DFunDef false "emitTotalA" ((PCon "True") (PVar "elapsed") (PVar "allocTotal")) (EApp (EVar "emitTimerLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[perf] total\t")) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EVar "elapsed")))) (ELit (LString "s\t"))) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EBinOp "/" (EVar "allocTotal") (ELit (LFloat 1048576.0)))))) (ELit (LString "MB\t")))))
(DTypeSig true "emitPhaseAO" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "emitPhaseAO" ((PCon "False") PWild PWild PWild PWild PWild) (ELit LUnit))
(DFunDef false "emitPhaseAO" ((PCon "True") (PVar "label") (PVar "elapsed") (PVar "allocDelta") (PVar "ops") (PVar "opDelta")) (EApp (EVar "emitTimerLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[perf] ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EVar "elapsed")))) (ELit (LString "s\t"))) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EBinOp "/" (EVar "allocDelta") (ELit (LFloat 1048576.0)))))) (ELit (LString "MB\t"))) (EApp (EVar "$core.display") (EVar "ops"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "opDelta")))) (ELit (LString "")))))
