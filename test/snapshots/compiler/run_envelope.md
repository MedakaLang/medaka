# META
source_lines=76
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/run_envelope.mdk — what a run under `--json` owes its envelope besides
-- diagnostics: the notices staged before the program started, and the one writer of it.

import json.{Json(..)}
import driver.diag_json.{cjAllToJsonWith}
import driver.diagnostic_value.{Diag(..)}
import frontend.ast.{Decl(..)}
import support.timer.{takePerfSink, peekPerfSink}
import backend.llvm_symbols as LlvmSymbols

-- ── run --json envelope notices ─────────────────────────────────────────────
-- The run command and the evaluator's panic and exit paths share these
-- notices so any of them can flush the JSON envelope. Only `run --json`
-- stages notices.

-- The `[B-STALENESS]` verdict, deferred so it lands INSIDE the envelope instead
-- of ahead of it as prose.  `None` = fresh binary (or not `run --json`).
export
pendingStaleNotice : Ref (Option String)
pendingStaleNotice = Ref None

-- The stale lines `run` prints for the prelude's shipped files (`core.mdke`,
-- `core.mdkd`), deferred the same way: each is the envelope field it lands in
-- and the line, in the order they were staged.
export
pendingPreludeNotices : Ref (List (String, String))
pendingPreludeNotices = Ref []

-- Extra top-level members a verb stages for its own aborted-run envelope
-- (`medaka test --json` stages "seed"); appended after the notices above.
export
pendingEnvelopeExtras : Ref (List (String, Json))
pendingEnvelopeExtras = Ref []

-- The extra top-level envelope fields the deferred notices amount to: the
-- staleness verdicts staged above, plus whatever `MEDAKA_PERF=1` buffered into
-- `support.timer`'s sink (verbatim `[perf]` lines — the identical strings the
-- consumer would have seen on stderr, just inside the document).  Empty when
-- neither fired ⇒ the envelope is byte-identical to today's.
export
runEnvelopeFields : Unit -> <e> List (String, Json)
runEnvelopeFields _ = envelopeFieldsFor (takePerfSink ())

export
peekRunEnvelopeFields : Unit -> <e> List (String, Json)
peekRunEnvelopeFields _ = envelopeFieldsFor (peekPerfSink ())

envelopeFieldsFor : List String -> <e> List (String, Json)
envelopeFieldsFor lines =
  let perfF = match lines
    [] => []
    ls => [("perf", JArray (arrayFromList (map (l => JString l) ls)))]
  staleNoticeFields () ++ perfF ++ !pendingEnvelopeExtras

-- `runEnvelopeFields` without the `perf` member, for an envelope rendered ahead
-- of an abort that may never happen: reading the perf sink drains it, and the
-- lines it holds belong to whichever channel reports the run that follows.
export
abortEnvelopeFields : Unit -> <e> List (String, Json)
abortEnvelopeFields _ = staleNoticeFields () ++ !pendingEnvelopeExtras

staleNoticeFields : Unit -> <e> List (String, Json)
staleNoticeFields _ =
  let staleF = match !pendingStaleNotice
    None => []
    Some msg => [("staleBinary", JString msg)]
  staleF ++ map ((field, msg) => (field, JString msg)) !pendingPreludeNotices

-- Emit the ONE `run --json` envelope on stderr — or nothing at all when there
-- is nothing to say (no diagnostics AND no notices), which keeps a clean run on
-- a fresh binary byte-identical to before this convention landed.
export
flushRunEnvelope : List (String, String, List Diag) -> <Stderr | e> Unit
flushRunEnvelope triples = match (triples, runEnvelopeFields ())
  ([], []) => ()
  (ts, extra) => ePutStrLn (cjAllToJsonWith extra ts)
# DESUGAR
(DUse false (UseGroup ("json") ((mem "Json" true))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJsonWith" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("support" "timer") ((mem "takePerfSink" false) (mem "peekPerfSink" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "pendingStaleNotice" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "pendingStaleNotice" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "pendingPreludeNotices" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "pendingPreludeNotices" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "pendingEnvelopeExtras" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "pendingEnvelopeExtras" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "runEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "runEnvelopeFields" (PWild) (EApp (EVar "envelopeFieldsFor") (EApp (EVar "takePerfSink") (ELit LUnit))))
(DTypeSig true "peekRunEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "peekRunEnvelopeFields" (PWild) (EApp (EVar "envelopeFieldsFor") (EApp (EVar "peekPerfSink") (ELit LUnit))))
(DTypeSig false "envelopeFieldsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "envelopeFieldsFor" ((PVar "lines")) (EBlock (DoLet false false (PVar "perfF") (EMatch (EVar "lines") (arm (PList) () (EListLit)) (arm (PVar "ls") () (EListLit (ETuple (ELit (LString "perf")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EApp (EVar "JString") (EVar "l")))) (EVar "ls"))))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EVar "staleNoticeFields") (ELit LUnit)) (EVar "perfF")) (EUnOp "!" (EVar "pendingEnvelopeExtras"))))))
(DTypeSig true "abortEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "abortEnvelopeFields" (PWild) (EBinOp "++" (EApp (EVar "staleNoticeFields") (ELit LUnit)) (EUnOp "!" (EVar "pendingEnvelopeExtras"))))
(DTypeSig false "staleNoticeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "staleNoticeFields" (PWild) (EBlock (DoLet false false (PVar "staleF") (EMatch (EUnOp "!" (EVar "pendingStaleNotice")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "msg")) () (EListLit (ETuple (ELit (LString "staleBinary")) (EApp (EVar "JString") (EVar "msg"))))))) (DoExpr (EBinOp "++" (EVar "staleF") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "field") (PVar "msg"))) (ETuple (EVar "field") (EApp (EVar "JString") (EVar "msg"))))) (EUnOp "!" (EVar "pendingPreludeNotices")))))))
(DTypeSig true "flushRunEnvelope" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("Stderr") (Some "e") (TyCon "Unit"))))
(DFunDef false "flushRunEnvelope" ((PVar "triples")) (EMatch (ETuple (EVar "triples") (EApp (EVar "runEnvelopeFields") (ELit LUnit))) (arm (PTuple (PList) (PList)) () (ELit LUnit)) (arm (PTuple (PVar "ts") (PVar "extra")) () (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "cjAllToJsonWith") (EVar "extra")) (EVar "ts"))))))
# MARK
(DUse false (UseGroup ("json") ((mem "Json" true))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJsonWith" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("support" "timer") ((mem "takePerfSink" false) (mem "peekPerfSink" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "pendingStaleNotice" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "pendingStaleNotice" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "pendingPreludeNotices" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "pendingPreludeNotices" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "pendingEnvelopeExtras" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "pendingEnvelopeExtras" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "runEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "runEnvelopeFields" (PWild) (EApp (EVar "envelopeFieldsFor") (EApp (EVar "takePerfSink") (ELit LUnit))))
(DTypeSig true "peekRunEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "peekRunEnvelopeFields" (PWild) (EApp (EVar "envelopeFieldsFor") (EApp (EVar "peekPerfSink") (ELit LUnit))))
(DTypeSig false "envelopeFieldsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "envelopeFieldsFor" ((PVar "lines")) (EBlock (DoLet false false (PVar "perfF") (EMatch (EVar "lines") (arm (PList) () (EListLit)) (arm (PVar "ls") () (EListLit (ETuple (ELit (LString "perf")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EApp (EVar "JString") (EVar "l")))) (EVar "ls"))))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EVar "staleNoticeFields") (ELit LUnit)) (EVar "perfF")) (EUnOp "!" (EVar "pendingEnvelopeExtras"))))))
(DTypeSig true "abortEnvelopeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "abortEnvelopeFields" (PWild) (EBinOp "++" (EApp (EVar "staleNoticeFields") (ELit LUnit)) (EUnOp "!" (EVar "pendingEnvelopeExtras"))))
(DTypeSig false "staleNoticeFields" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "staleNoticeFields" (PWild) (EBlock (DoLet false false (PVar "staleF") (EMatch (EUnOp "!" (EVar "pendingStaleNotice")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "msg")) () (EListLit (ETuple (ELit (LString "staleBinary")) (EApp (EVar "JString") (EVar "msg"))))))) (DoExpr (EBinOp "++" (EVar "staleF") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "field") (PVar "msg"))) (ETuple (EVar "field") (EApp (EVar "JString") (EVar "msg"))))) (EUnOp "!" (EVar "pendingPreludeNotices")))))))
(DTypeSig true "flushRunEnvelope" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("Stderr") (Some "e") (TyCon "Unit"))))
(DFunDef false "flushRunEnvelope" ((PVar "triples")) (EMatch (ETuple (EVar "triples") (EApp (EVar "runEnvelopeFields") (ELit LUnit))) (arm (PTuple (PList) (PList)) () (ELit LUnit)) (arm (PTuple (PVar "ts") (PVar "extra")) () (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "cjAllToJsonWith") (EVar "extra")) (EVar "ts"))))))
