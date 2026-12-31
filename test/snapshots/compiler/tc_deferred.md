# META
source_lines=186
stages=DESUGAR,MARK
# SOURCE
-- tc_deferred: the questions inference leaves until a type is known, and what a closing level
-- answers of them: field reads whose receiver is a variable, and the literals of patterns, which
-- take their default when nothing decides them.
--
-- Spec: HM-CORE section 3, section 4 (owed, #2555).
--
-- Closure rule: this module may not import `tc_scheme` or a module above it.

import types.tc_unify.{unifyIn}
import types.tc_types.{DynCtx(..), ModuleCtx}
import types.tc_mono.{
  containsI, monoUnboundIds, tconBuiltin, tyvarId, isUnboundTvar
}
import types.tc_held.{HeldFieldRead(..)}
import types.tc_vars.{freeGenVars, lowerToCurrent}
import types.repr.{Mono(..), Tyvar(..), normalize}
import support.util.{filterList, listLen, reverseL}
import list.{take}

export
exitLevel : ModuleCtx -> Unit -> Unit
exitLevel mctx _ =
  let outer = mctx.mcCells.currentLevel.value - 1
  settleFieldReadsWhere mctx (read =>
    heldReceiverKnown read || refReadClosing outer read)
  mctx.mcCells.currentLevel := mctx.mcCells.currentLevel.value - 1
  keepFieldReadsMonomorphic mctx
  keepIndexDiscardsMonomorphic mctx

-- Called by `generalize` before it quantifies [t]: a deferred literal-pattern var
-- that is about to become a scheme variable is `Int` instead, so a literal pattern
-- never makes a binding polymorphic.
export
defaultDeferredPatLitsIn : DynCtx -> Int -> Mono -> Unit
defaultDeferredPatLitsIn dyn lvl t = match openPatLits dyn.dcModule
  [] => ()
  lits => defaultPatLitVarsIn dyn (freeGenVars lvl t) lits

-- The types of the deferred literal patterns that are still variables, newest first.
-- PERF: every generalization asks, so a type bound since is dropped for good.
openPatLits : ModuleCtx -> List Mono
openPatLits mctx = match mctx.mcCells.patLitOpen.value
  [] => []
  lits =>
    let open = filterList isUnboundTvar lits
    mctx.mcCells.patLitOpen := open
    open

-- Called where a body meets its written type, before the check that the body leaves the
-- type's variables to the caller: a deferred literal pattern over one of them is `Int`,
-- as it is when a type is generalized, so the check finds that variable fixed.
-- [declared] are the types that hold the variables.
export
settlePatLitsDeclared : DynCtx -> List Mono -> Unit
settlePatLitsDeclared dyn declared = match openPatLits dyn.dcModule
  [] => ()
  lits => defaultPatLitVarsIn dyn (flatMap monoUnboundIds declared) lits

-- [settlePatLitsDeclared] for an annotated expression: only the patterns deferred since
-- [before] of them were are its own.  One deferred earlier matched a variable of the
-- code around the annotation, which is not the annotation's to leave to a caller.
export
settlePatLitsSince : DynCtx -> Int -> List Mono -> Unit
settlePatLitsSince dyn before declared =
  match dyn.dcModule.mcCells.patLitDeferred.value
    [] => ()
    deferred =>
      defaultPatLitVarsIn
        dyn
        (flatMap monoUnboundIds declared)
        (map ((a, _, _) => a) (take (listLen deferred - before) deferred))

defaultPatLitVarsIn : DynCtx -> List Int -> List Mono -> Unit
defaultPatLitVarsIn dyn quantified xs0 = go xs0
  where
    go [] = ()
    go (a :: rest) =
      match normalize a
        TVar cell =>
          if containsI (tyvarId cell) quantified then
            unifyIn dyn (tconBuiltin "Int") a
        _ => ()
      go rest

-- The held field reads (`HeldFieldRead`) are settled oldest first, so the read
-- of a field's own field follows the read whose result it is.  One whose
-- receiver is still a variable stays held unless [final]: then it is resolved
-- as a read on an unknown receiver always was, by the record types that
-- declare the field, which reports the ambiguity.
--
-- A read is held only where it would have been that ambiguity, so the list is
-- empty throughout a program that has none.
export
settleFieldReads : ModuleCtx -> Bool -> Unit
settleFieldReads mctx final =
  settleFieldReadsWhere mctx (read => heldReceiverKnown read || final)

-- `settleFieldReads`, not final, answering the variables the resolved reads could bind:
-- those of each one's receiver and of the types it unifies through.
export
settleReadyReads : ModuleCtx -> List Int
settleReadyReads mctx =
  let reached = Ref []
  settleFieldReadsWhere mctx (read => match read
    HeldFieldRead receiver through _ _ if heldReceiverKnown read =>
      reached := flatMap monoUnboundIds (receiver :: through) ++ reached.value
      True
    _ => False)
  reached.value

-- [due] says whether a read is resolved now, asked just before it is.
settleFieldReadsWhere : ModuleCtx -> (HeldFieldRead -> Bool) -> Unit
settleFieldReadsWhere mctx due = match mctx.mcCells.fieldReadsHeld.value
  [] => ()
  held =>
    mctx.mcCells.fieldReadsHeld := []
    let kept = settleFieldReadsGo due (reverseL held)
    mctx.mcCells.fieldReadsHeld :=
      mctx.mcCells.fieldReadsHeld.value ++ reverseL kept

-- [reads] oldest first; the ones still held, oldest first.
settleFieldReadsGo : (HeldFieldRead -> Bool) ->
  List HeldFieldRead ->
  List HeldFieldRead
settleFieldReadsGo _ [] = []
settleFieldReadsGo due (read :: rest) =
  if due read then
    settleHeldFieldRead read
    settleFieldReadsGo due rest
  else
    read :: settleFieldReadsGo due rest

heldReceiverKnown : HeldFieldRead -> Bool
heldReceiverKnown (HeldFieldRead receiver _ _ _) = match normalize receiver
  TVar _ => False
  _ => True

settleHeldFieldRead : HeldFieldRead -> Unit
settleHeldFieldRead (HeldFieldRead _ _ _ settle) = settle ()

-- A `.value` read whose receiver is a variable of a level deeper than [level],
-- the one a closing level returns to.  Only the binding that closes could have
-- given that variable a type, so the read is what `.value` is on a receiver of
-- no known type, the `Ref` read; it is resolved before the level closes, and
-- the binding generalizes over the cell's contents as it always did.
refReadClosing : Int -> HeldFieldRead -> Bool
refReadClosing level (HeldFieldRead receiver _ isValue _) =
  isValue && varDeeperThan level receiver

varDeeperThan : Int -> Mono -> Bool
varDeeperThan level t = match normalize t
  TVar cell => match !cell
    Unbound _ lvl => lvl > level
    _ => False
  _ => False

-- Called when a level has closed.  The binding that closed it must not quantify
-- a variable a held read will still be unified through, or the scheme would
-- change under the uses already instantiated from it.  So the receiver of
-- everything still held, and each type its resolution unifies through, are
-- lowered to the level now current: the binding is monomorphic in the record
-- it reads or updates, and its first use fixes which record that is.
--
-- `exitLevel` resolves the reads whose receiver is known, and the `.value`
-- reads of `refReadClosing`, before it closes the level, not here: a read
-- resolved inside its level unifies with variables of that level, which the
-- binding may still generalize.
keepFieldReadsMonomorphic : ModuleCtx -> Unit
keepFieldReadsMonomorphic mctx =
  each (lowerHeldFieldRead mctx) mctx.mcCells.fieldReadsHeld.value

lowerHeldFieldRead : ModuleCtx -> HeldFieldRead -> Unit
lowerHeldFieldRead mctx (HeldFieldRead receiver through _ _) =
  lowerToCurrent mctx receiver
  each (lowerToCurrent mctx) through

-- A local binding does not quantify the container of an index assignment it discards
-- (`settleIndexDiscards`): the type its uses give the container decides whether the
-- update is lost.  At level 0 a top-level binding has closed, whose container is its
-- callers' to choose and so has no type to decide by.
keepIndexDiscardsMonomorphic : ModuleCtx -> Unit
keepIndexDiscardsMonomorphic mctx =
  if mctx.mcCells.currentLevel.value > 0 then
    each
      ((container, _, _) => lowerToCurrent mctx container)
      mctx.mcCells.indexDiscardsHeld.value
# DESUGAR
(DUse false (UseGroup ("types" "tc_unify") ((mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "containsI" false) (mem "monoUnboundIds" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "HeldFieldRead" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freeGenVars" false) (mem "lowerToCurrent" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DTypeSig true "exitLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "exitLevel" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EBinOp "||" (EApp (EVar "heldReceiverKnown") (EVar "read")) (EApp (EApp (EVar "refReadClosing") (EVar "outer")) (EVar "read")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EVar "keepFieldReadsMonomorphic") (EVar "mctx"))) (DoExpr (EApp (EVar "keepIndexDiscardsMonomorphic") (EVar "mctx")))))
(DTypeSig true "defaultDeferredPatLitsIn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "defaultDeferredPatLitsIn" ((PVar "dyn") (PVar "lvl") (PVar "t")) (EMatch (EApp (EVar "openPatLits") (EFieldAccess (EVar "dyn") "dcModule")) (arm (PList) () (ELit LUnit)) (arm (PVar "lits") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EVar "freeGenVars") (EVar "lvl")) (EVar "t"))) (EVar "lits")))))
(DTypeSig false "openPatLits" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "openPatLits" ((PVar "mctx")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitOpen") "value") (arm (PList) () (EListLit)) (arm (PVar "lits") () (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (EVar "isUnboundTvar")) (EVar "lits"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitOpen")) (EVar "open"))) (DoExpr (EVar "open"))))))
(DTypeSig true "settlePatLitsDeclared" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))
(DFunDef false "settlePatLitsDeclared" ((PVar "dyn") (PVar "declared")) (EMatch (EApp (EVar "openPatLits") (EFieldAccess (EVar "dyn") "dcModule")) (arm (PList) () (ELit LUnit)) (arm (PVar "lits") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "declared"))) (EVar "lits")))))
(DTypeSig true "settlePatLitsSince" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "settlePatLitsSince" ((PVar "dyn") (PVar "before") (PVar "declared")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitDeferred") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "deferred") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "declared"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "a") PWild PWild)) (EVar "a"))) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "listLen") (EVar "deferred")) (EVar "before"))) (EVar "deferred")))))))
(DTypeSig false "defaultPatLitVarsIn" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "defaultPatLitVarsIn" ((PVar "dyn") (PVar "quantified") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EApp (EApp (EVar "containsI") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "quantified")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EVar "a")) (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "settleFieldReads" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "Unit"))))
(DFunDef false "settleFieldReads" ((PVar "mctx") (PVar "final")) (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EBinOp "||" (EApp (EVar "heldReceiverKnown") (EVar "read")) (EVar "final")))))
(DTypeSig true "settleReadyReads" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "settleReadyReads" ((PVar "mctx")) (EBlock (DoLet false false (PVar "reached") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EMatch (EVar "read") (arm (PCon "HeldFieldRead" (PVar "receiver") (PVar "through") PWild PWild) ((GBool (EApp (EVar "heldReceiverKnown") (EVar "read")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reached")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EBinOp "::" (EVar "receiver") (EVar "through"))) (EFieldAccess (EVar "reached") "value")))) (DoExpr (EVar "True")))) (arm PWild () (EVar "False")))))) (DoExpr (EFieldAccess (EVar "reached") "value"))))
(DTypeSig false "settleFieldReadsWhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")) (TyCon "Unit"))))
(DFunDef false "settleFieldReadsWhere" ((PVar "mctx") (PVar "due")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld")) (EListLit))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EApp (EVar "reverseL") (EVar "held")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld")) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value") (EApp (EVar "reverseL") (EVar "kept")))))))))
(DTypeSig false "settleFieldReadsGo" (TyFun (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "HeldFieldRead")) (TyApp (TyCon "List") (TyCon "HeldFieldRead")))))
(DFunDef false "settleFieldReadsGo" (PWild (PList)) (EListLit))
(DFunDef false "settleFieldReadsGo" ((PVar "due") (PCons (PVar "read") (PVar "rest"))) (EIf (EApp (EVar "due") (EVar "read")) (EBlock (DoExpr (EApp (EVar "settleHeldFieldRead") (EVar "read"))) (DoExpr (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EVar "rest")))) (EBinOp "::" (EVar "read") (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EVar "rest")))))
(DTypeSig false "heldReceiverKnown" (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")))
(DFunDef false "heldReceiverKnown" ((PCon "HeldFieldRead" (PVar "receiver") PWild PWild PWild)) (EMatch (EApp (EVar "normalize") (EVar "receiver")) (arm (PCon "TVar" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "settleHeldFieldRead" (TyFun (TyCon "HeldFieldRead") (TyCon "Unit")))
(DFunDef false "settleHeldFieldRead" ((PCon "HeldFieldRead" PWild PWild PWild (PVar "settle"))) (EApp (EVar "settle") (ELit LUnit)))
(DTypeSig false "refReadClosing" (TyFun (TyCon "Int") (TyFun (TyCon "HeldFieldRead") (TyCon "Bool"))))
(DFunDef false "refReadClosing" ((PVar "level") (PCon "HeldFieldRead" (PVar "receiver") PWild (PVar "isValue") PWild)) (EBinOp "&&" (EVar "isValue") (EApp (EApp (EVar "varDeeperThan") (EVar "level")) (EVar "receiver"))))
(DTypeSig false "varDeeperThan" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "varDeeperThan" ((PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" PWild (PVar "lvl")) () (EBinOp ">" (EVar "lvl") (EVar "level"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "keepFieldReadsMonomorphic" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "keepFieldReadsMonomorphic" ((PVar "mctx")) (EApp (EApp (EVar "each") (EApp (EVar "lowerHeldFieldRead") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value")))
(DTypeSig false "lowerHeldFieldRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldFieldRead") (TyCon "Unit"))))
(DFunDef false "lowerHeldFieldRead" ((PVar "mctx") (PCon "HeldFieldRead" (PVar "receiver") (PVar "through") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "receiver"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "lowerToCurrent") (EVar "mctx"))) (EVar "through")))))
(DTypeSig false "keepIndexDiscardsMonomorphic" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "keepIndexDiscardsMonomorphic" ((PVar "mctx")) (EIf (EBinOp ">" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 0))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "container") PWild PWild)) (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "container")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld") "value")) (ELit LUnit)))
# MARK
(DUse false (UseGroup ("types" "tc_unify") ((mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "containsI" false) (mem "monoUnboundIds" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "HeldFieldRead" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freeGenVars" false) (mem "lowerToCurrent" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DTypeSig true "exitLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "exitLevel" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EBinOp "||" (EApp (EVar "heldReceiverKnown") (EVar "read")) (EApp (EApp (EVar "refReadClosing") (EVar "outer")) (EVar "read")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EVar "keepFieldReadsMonomorphic") (EVar "mctx"))) (DoExpr (EApp (EVar "keepIndexDiscardsMonomorphic") (EVar "mctx")))))
(DTypeSig true "defaultDeferredPatLitsIn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "defaultDeferredPatLitsIn" ((PVar "dyn") (PVar "lvl") (PVar "t")) (EMatch (EApp (EVar "openPatLits") (EFieldAccess (EVar "dyn") "dcModule")) (arm (PList) () (ELit LUnit)) (arm (PVar "lits") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EVar "freeGenVars") (EVar "lvl")) (EVar "t"))) (EVar "lits")))))
(DTypeSig false "openPatLits" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "openPatLits" ((PVar "mctx")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitOpen") "value") (arm (PList) () (EListLit)) (arm (PVar "lits") () (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (EVar "isUnboundTvar")) (EVar "lits"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitOpen")) (EVar "open"))) (DoExpr (EVar "open"))))))
(DTypeSig true "settlePatLitsDeclared" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))
(DFunDef false "settlePatLitsDeclared" ((PVar "dyn") (PVar "declared")) (EMatch (EApp (EVar "openPatLits") (EFieldAccess (EVar "dyn") "dcModule")) (arm (PList) () (ELit LUnit)) (arm (PVar "lits") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "declared"))) (EVar "lits")))))
(DTypeSig true "settlePatLitsSince" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "settlePatLitsSince" ((PVar "dyn") (PVar "before") (PVar "declared")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitDeferred") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "deferred") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "declared"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "a") PWild PWild)) (EVar "a"))) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "listLen") (EVar "deferred")) (EVar "before"))) (EVar "deferred")))))))
(DTypeSig false "defaultPatLitVarsIn" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "defaultPatLitVarsIn" ((PVar "dyn") (PVar "quantified") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EApp (EApp (EVar "containsI") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "quantified")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EVar "a")) (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "settleFieldReads" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "Unit"))))
(DFunDef false "settleFieldReads" ((PVar "mctx") (PVar "final")) (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EBinOp "||" (EApp (EVar "heldReceiverKnown") (EVar "read")) (EVar "final")))))
(DTypeSig true "settleReadyReads" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "settleReadyReads" ((PVar "mctx")) (EBlock (DoLet false false (PVar "reached") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EMatch (EVar "read") (arm (PCon "HeldFieldRead" (PVar "receiver") (PVar "through") PWild PWild) ((GBool (EApp (EVar "heldReceiverKnown") (EVar "read")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reached")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EBinOp "::" (EVar "receiver") (EVar "through"))) (EFieldAccess (EVar "reached") "value")))) (DoExpr (EVar "True")))) (arm PWild () (EVar "False")))))) (DoExpr (EFieldAccess (EVar "reached") "value"))))
(DTypeSig false "settleFieldReadsWhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")) (TyCon "Unit"))))
(DFunDef false "settleFieldReadsWhere" ((PVar "mctx") (PVar "due")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld")) (EListLit))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EApp (EVar "reverseL") (EVar "held")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld")) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value") (EApp (EVar "reverseL") (EVar "kept")))))))))
(DTypeSig false "settleFieldReadsGo" (TyFun (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "HeldFieldRead")) (TyApp (TyCon "List") (TyCon "HeldFieldRead")))))
(DFunDef false "settleFieldReadsGo" (PWild (PList)) (EListLit))
(DFunDef false "settleFieldReadsGo" ((PVar "due") (PCons (PVar "read") (PVar "rest"))) (EIf (EApp (EVar "due") (EVar "read")) (EBlock (DoExpr (EApp (EVar "settleHeldFieldRead") (EVar "read"))) (DoExpr (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EVar "rest")))) (EBinOp "::" (EVar "read") (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EVar "rest")))))
(DTypeSig false "heldReceiverKnown" (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")))
(DFunDef false "heldReceiverKnown" ((PCon "HeldFieldRead" (PVar "receiver") PWild PWild PWild)) (EMatch (EApp (EVar "normalize") (EVar "receiver")) (arm (PCon "TVar" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "settleHeldFieldRead" (TyFun (TyCon "HeldFieldRead") (TyCon "Unit")))
(DFunDef false "settleHeldFieldRead" ((PCon "HeldFieldRead" PWild PWild PWild (PVar "settle"))) (EApp (EVar "settle") (ELit LUnit)))
(DTypeSig false "refReadClosing" (TyFun (TyCon "Int") (TyFun (TyCon "HeldFieldRead") (TyCon "Bool"))))
(DFunDef false "refReadClosing" ((PVar "level") (PCon "HeldFieldRead" (PVar "receiver") PWild (PVar "isValue") PWild)) (EBinOp "&&" (EVar "isValue") (EApp (EApp (EVar "varDeeperThan") (EVar "level")) (EVar "receiver"))))
(DTypeSig false "varDeeperThan" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "varDeeperThan" ((PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" PWild (PVar "lvl")) () (EBinOp ">" (EVar "lvl") (EVar "level"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "keepFieldReadsMonomorphic" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "keepFieldReadsMonomorphic" ((PVar "mctx")) (EApp (EApp (EDictApp "each") (EApp (EVar "lowerHeldFieldRead") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value")))
(DTypeSig false "lowerHeldFieldRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldFieldRead") (TyCon "Unit"))))
(DFunDef false "lowerHeldFieldRead" ((PVar "mctx") (PCon "HeldFieldRead" (PVar "receiver") (PVar "through") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "receiver"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "lowerToCurrent") (EVar "mctx"))) (EVar "through")))))
(DTypeSig false "keepIndexDiscardsMonomorphic" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "keepIndexDiscardsMonomorphic" ((PVar "mctx")) (EIf (EBinOp ">" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 0))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "container") PWild PWild)) (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "container")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld") "value")) (ELit LUnit)))
