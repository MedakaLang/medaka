# META
source_lines=52
stages=DESUGAR,MARK
# SOURCE
-- A count of the operations a stage performs, for the perf gate.
--
-- Allocation is deterministic but does not show a scan that allocates nothing,
-- such as a list searched once per element, and time shows one only in a stage
-- long enough to grade.  The count shows it in any stage.
--
-- `opBump` is called where such a scan would be: `contains` and `lookupAssoc`
-- (support/util.mdk), the evaluator's frame lookups and a few loops of resolve
-- and the typechecker.  No pass reads the counter, so it cannot change what the
-- compiler emits: `opCounter` and `opCountOn` are private, and `opSnap` is for
-- the profile drivers, tests and `medaka run`'s `[perf]` rows.  Writing a `Ref`
-- has no effect in a type, so a counted function keeps its signature.
--
-- Counting is off until a driver turns it on (`setOpCounting (perfEnabled ())`).
-- The counter is never reset; a stage's count is the difference of two reads.
--
-- support/util.mdk imports this module, so it may import nothing that imports
-- util.

import u64 as U64

-- The cumulative operation counter.  Module-private: read only via `opSnap`.
opCounter : Ref Int
opCounter = Ref 0

-- Whether `opBump` counts.  Default False (off).  Module-private: flipped only via
-- `setOpCounting`.
opCountOn : Ref Bool
opCountOn = Ref False

-- Turn counting on/off.  Called ONCE by a profiler driver at entry with the value of
-- `perfEnabled ()`; never per element (getEnv is <IO> and must stay out of the scan).
export
setOpCounting : Bool -> Unit
setOpCounting b = opCountOn := b

-- Count one operation, but ONLY when counting is on (Option C gating).  Pure-typed:
-- `setRef` carries no effect row, so callers keep their non-<IO> signatures.
export
opBump : Unit -> Unit
opBump () = match !opCountOn
  -- Incremented in `U64`, which wraps and needs no overflow check: `opBump` runs on
  -- every interpreted step, and the check an `Int` `+ 1` carries kept LLVM from
  -- inlining it there (about +12% of the interpreter's instructions per step).
  True => opCounter := U64.toIntTruncating (U64.truncate !opCounter + 1)
  False => ()

-- Read the cumulative counter.  Paired snapshots (before/after a stage) yield that
-- stage's op delta, exactly as timer.mdk's `allocSnap` yields an alloc delta.
export
opSnap : Unit -> Int
opSnap () = !opCounter
# DESUGAR
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig false "opCounter" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "opCounter" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "opCountOn" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "opCountOn" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "setOpCounting" (TyFun (TyCon "Bool") (TyCon "Unit")))
(DFunDef false "setOpCounting" ((PVar "b")) (EApp (EApp (EVar "$setRef") (EVar "opCountOn")) (EVar "b")))
(DTypeSig true "opBump" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "opBump" ((PLit LUnit)) (EMatch (EUnOp "!" (EVar "opCountOn")) (arm (PCon "True") () (EApp (EApp (EVar "$setRef") (EVar "opCounter")) (EApp (EVar "U64.toIntTruncating") (EBinOp "+" (EApp (EVar "U64.truncate") (EUnOp "!" (EVar "opCounter"))) (ELit (LInt 1)))))) (arm (PCon "False") () (ELit LUnit))))
(DTypeSig true "opSnap" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "opSnap" ((PLit LUnit)) (EUnOp "!" (EVar "opCounter")))
# MARK
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig false "opCounter" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "opCounter" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "opCountOn" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "opCountOn" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "setOpCounting" (TyFun (TyCon "Bool") (TyCon "Unit")))
(DFunDef false "setOpCounting" ((PVar "b")) (EApp (EApp (EVar "$setRef") (EVar "opCountOn")) (EVar "b")))
(DTypeSig true "opBump" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "opBump" ((PLit LUnit)) (EMatch (EUnOp "!" (EVar "opCountOn")) (arm (PCon "True") () (EApp (EApp (EVar "$setRef") (EVar "opCounter")) (EApp (EVar "U64.toIntTruncating") (EBinOp "+" (EApp (EVar "U64.truncate") (EUnOp "!" (EVar "opCounter"))) (ELit (LInt 1)))))) (arm (PCon "False") () (ELit LUnit))))
(DTypeSig true "opSnap" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "opSnap" ((PLit LUnit)) (EUnOp "!" (EVar "opCounter")))
