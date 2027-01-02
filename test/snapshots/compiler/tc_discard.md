# META
source_lines=178
stages=DESUGAR,MARK
# SOURCE
-- A statement whose value is dropped: what is refused, and what the report says to write.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_infer` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_num_default.{numConstrainedIds}
import types.tc_diag_text.{discardedValueFix, discardedValueMsg}
import types.tc_unify.{unifyIn}
import types.tc_goals.{UObligation(..)}
import types.tc_types.{DynCtx(..), ModuleCtx}
import types.tc_diag.{pushTypeErrorHelpFixAt, ppTypeHere}
import types.tc_groups.{exprLoc}
import types.tc_mono.{
  containsI, headMonoNode, headTyconMono, headTyconNameMono, tconBuiltin
}
import types.registry.{HeadKey(..), headKeyOfCon}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{
  Expr(..), Loc(..), TyConOrigin(..), isPreludeSpelling, preludeQualified
}
import types.repr.{Mono(..), Tyvar(..), normalize, ppMono}
import support.util.{
  anyList,
  reverseL,
}
import frontend.desugar.{exprSpanLoc}
import list.{partition}

-- A bare (non-final, non-`let`) block statement discards its value.  A free
-- result var (nothing downstream constrained it) is pinned to `Unit` via plain
-- `unify` — always succeeds, and is exactly what "this value goes unused"
-- means for an otherwise-unconstrained type.  A CONCRETE non-`Unit` type is a
-- real mismatch, but routing it through bare `unify` would render the generic
-- `Type mismatch: Int vs Unit` (ERROR-QUALITY.md dim 3/5: doesn't name the rule
-- or offer the fix), so it is reported here instead with its own code and a
-- one-token `fix` (`let _ = `) for the intentional-discard case.
export
checkStmtNotDiscarded : DynCtx -> List UObligation -> Mono -> Expr -> Unit
checkStmtNotDiscarded dyn stmtObls t e
  | isInPlaceIndexAssign t e = ()
  | otherwise = match normalize t
    TCon "Unit" _ => ()
    TVar cell => match !cell
      Unbound id _ =>
        -- A variable a pending `Num` obligation constrains is a number of a
        -- kind a later statement may still fix (`Float`), so the report says
        -- "a number"; pinning it to `Unit` instead fails as `No impl of Num for Unit`.
        if containsI id (numConstrainedIds stmtObls) then
          pushDiscardedValueDesc dyn.dcModule "a number" e
        else if isSetIndexMethod e then
          dyn.dcModule.mcCells.indexDiscardsHeld :=
            (t, dyn.dcModule, e) :: dyn.dcModule.mcCells.indexDiscardsHeld.value
        else
          unifyIn dyn t (tconBuiltin "Unit")
      Link _ => panic "checkStmtNotDiscarded: normalize left a Link"
    nt => pushDiscardedValueError dyn.dcModule nt e

-- Judges each held statement whose container has a type by now, and with [final] every
-- one.  Whether an index assignment may stand alone is a property of the container's
-- type (`isInPlaceIndexAssign`), so an unknown one decides nothing at the statement; one
-- that never becomes known may be a container whose `setIndex` returns the only copy of
-- the update, and is refused.
export
settleIndexDiscards : ModuleCtx -> Bool -> Unit
settleIndexDiscards mctx final = match mctx.mcCells.indexDiscardsHeld.value
  [] => ()
  held =>
    let (due, kept) =
      partition
        ((container, _, _) =>
          final || isSome (headTyconMono (normalize container)))
        held
    mctx.mcCells.indexDiscardsHeld := kept
    each judgeIndexDiscard (reverseL due)

judgeIndexDiscard : (Mono, ModuleCtx, Expr) -> Unit
judgeIndexDiscard (container, at, e) = match normalize container
  TCon "Unit" _ => ()
  nt => if not (isInPlaceIndexAssign nt e) then pushDiscardedValueError at nt e

-- `a[i] := v` desugars to `setIndex a i v` (`rewriteAssignIndex`, desugar.mdk), and
-- `IndexMut.setIndex : c -> k -> v -> c` (core.mdk) returns the container.  The
-- impls for `Array` and for the stdlib's `Vector` update their argument in place and
-- return it, so a statement may drop the result.  Any other impl may return a new
-- container and leave its argument alone, where dropping the result loses the update,
-- so the exemption reads the type's identity, not its spelling: a program's own
-- `Vector` is not the stdlib's.
isInPlaceIndexAssign : Mono -> Expr -> Bool
isInPlaceIndexAssign t e =
  isSetIndexMethod e && anyList (== headTyconMono t) inPlaceIndexMutTypes

inPlaceIndexMutTypes : List (Option HeadKey)
inPlaceIndexMutTypes = [
  Some (headKeyOfCon OriginBuiltin "Array"),
  Some (headKeyOfCon (OriginModule "vector") "Vector"),
]

-- Whether a statement is a call of the `IndexMut` method: what `:=` on an index
-- desugars to, or the method by its bare name.  A function of the program's own
-- that is named `setIndex` is neither.
export
isSetIndexMethod : Expr -> Bool
isSetIndexMethod (ELoc _ e) = isSetIndexMethod e
isSetIndexMethod (EDoOrigin _ e) = isSetIndexMethod e
isSetIndexMethod (EAnnot e _) = isSetIndexMethod e
isSetIndexMethod (EApp f _) = isSetIndexMethod f
isSetIndexMethod (EMethodRef n) = isPreludeSpelling "setIndex" n
isSetIndexMethod (EMethodAt n _ _) = isPreludeSpelling "setIndex" n
isSetIndexMethod (EVar n) = n == preludeQualified "setIndex"
isSetIndexMethod (ERef n _) = n == preludeQualified "setIndex"
isSetIndexMethod (EVarAt n _) = n == preludeQualified "setIndex"
isSetIndexMethod _ = False

-- A discarded `Result` or `Option` is a positive (R26): the help names the propagation or
-- the `bestEffort` discard, not `let _ =`, which would throw the error away unread.  A
-- discarded `test.Expectation` is a check its test would skip, so its help names
-- `expectAll`.  A discarded index assignment may hold the only copy of the update, so
-- its help names the binding.  None of the four carries the `let _ =` edit as a machine
-- fix, which an editor applies unread.
pushDiscardedValueError : ModuleCtx -> Mono -> Expr -> Unit
pushDiscardedValueError mctx nt e =
  let (help, fix) = match headTyconNameMono nt
    Some "Result" => (
      "propagate the error, or name the discard with `bestEffort \"<reason>\"`",
      None,
    )
    Some "Option" => (
      "handle the `None` case, rather than discarding the value",
      None,
    )
    _ => otherDiscardHelp nt e
  pushTypeErrorHelpFixAt
    mctx
    TDiscardedValue
    (exprSpanLoc e)
    (discardedValueMsg "`\{ppTypeHere mctx nt}`")
    help
    fix

otherDiscardHelp : Mono -> Expr -> (String, Option (Loc, String))
otherDiscardHelp nt e
  | isTestExpectation nt = (
    "a test has one expectation, its value, so this check would be skipped; combine the checks with `expectAll [...]`",
    None,
  )
  | isSetIndexMethod e && isNone (headTyconMono nt) = (
    "the container's type is not known here, and assigning to an index of one that is not changed in place loses the update; annotate it, as in `(c : Array Int)`",
    None,
  )
  | isSetIndexMethod e = (
    "assigning to an index returns the updated `\{ppMono nt}`; bind it, as in `let updated = c[k] := v`",
    None,
  )
  | ppMono nt == "List Unit" = (
    "to run a function on each element for its effect, write `each f xs`, which has type Unit",
    None,
  )
  | otherwise = (
    "bind it with `let _ = ...` if dropping the value is intentional",
    discardedValueFix (exprLoc e),
  )

-- The stdlib's `test.Expectation`, matched by origin so that a program's own type of
-- that name keeps the general help.
isTestExpectation : Mono -> Bool
isTestExpectation t = match headMonoNode t
  TCon "Expectation" (OriginModule "test") => True
  _ => False

pushDiscardedValueDesc : ModuleCtx -> String -> Expr -> Unit
pushDiscardedValueDesc mctx desc e =
  pushTypeErrorHelpFixAt
    mctx
    TDiscardedValue
    (exprSpanLoc e)
    (discardedValueMsg desc)
    "bind it with `let _ = ...` if dropping the value is intentional"
    (discardedValueFix (exprLoc e))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_num_default") ((mem "numConstrainedIds" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "discardedValueFix" false) (mem "discardedValueMsg" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorHelpFixAt" false) (mem "ppTypeHere" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "exprLoc" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "containsI" false) (mem "headMonoNode" false) (mem "headTyconMono" false) (mem "headTyconNameMono" false) (mem "tconBuiltin" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyOfCon" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "Loc" true) (mem "TyConOrigin" true) (mem "isPreludeSpelling" false) (mem "preludeQualified" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false) (mem "ppMono" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "reverseL" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DTypeSig true "checkStmtNotDiscarded" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "checkStmtNotDiscarded" ((PVar "dyn") (PVar "stmtObls") (PVar "t") (PVar "e")) (EIf (EApp (EApp (EVar "isInPlaceIndexAssign") (EVar "t")) (EVar "e")) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TCon" (PLit (LString "Unit")) PWild) () (ELit LUnit)) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") PWild) () (EIf (EApp (EApp (EVar "containsI") (EVar "id")) (EApp (EVar "numConstrainedIds") (EVar "stmtObls"))) (EApp (EApp (EApp (EVar "pushDiscardedValueDesc") (EFieldAccess (EVar "dyn") "dcModule")) (ELit (LString "a number"))) (EVar "e")) (EIf (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "indexDiscardsHeld")) (EBinOp "::" (ETuple (EVar "t") (EFieldAccess (EVar "dyn") "dcModule") (EVar "e")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "indexDiscardsHeld") "value"))) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))) (arm (PCon "Link" PWild) () (EApp (EVar "panic") (ELit (LString "checkStmtNotDiscarded: normalize left a Link")))))) (arm (PVar "nt") () (EApp (EApp (EApp (EVar "pushDiscardedValueError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "nt")) (EVar "e")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "settleIndexDiscards" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "Unit"))))
(DFunDef false "settleIndexDiscards" ((PVar "mctx") (PVar "final")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoLet false false (PTuple (PVar "due") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "container") PWild PWild)) (EBinOp "||" (EVar "final") (EApp (EVar "isSome") (EApp (EVar "headTyconMono") (EApp (EVar "normalize") (EVar "container"))))))) (EVar "held"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld")) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "each") (EVar "judgeIndexDiscard")) (EApp (EVar "reverseL") (EVar "due"))))))))
(DTypeSig false "judgeIndexDiscard" (TyFun (TyTuple (TyCon "Mono") (TyCon "ModuleCtx") (TyCon "Expr")) (TyCon "Unit")))
(DFunDef false "judgeIndexDiscard" ((PTuple (PVar "container") (PVar "at") (PVar "e"))) (EMatch (EApp (EVar "normalize") (EVar "container")) (arm (PCon "TCon" (PLit (LString "Unit")) PWild) () (ELit LUnit)) (arm (PVar "nt") () (EIf (EApp (EVar "not") (EApp (EApp (EVar "isInPlaceIndexAssign") (EVar "nt")) (EVar "e"))) (EApp (EApp (EApp (EVar "pushDiscardedValueError") (EVar "at")) (EVar "nt")) (EVar "e")) (ELit LUnit)))))
(DTypeSig false "isInPlaceIndexAssign" (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isInPlaceIndexAssign" ((PVar "t") (PVar "e")) (EBinOp "&&" (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "headTyconMono") (EVar "t"))))) (EVar "inPlaceIndexMutTypes"))))
(DTypeSig false "inPlaceIndexMutTypes" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "HeadKey"))))
(DFunDef false "inPlaceIndexMutTypes" () (EListLit (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EVar "OriginBuiltin")) (ELit (LString "Array")))) (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EApp (EVar "OriginModule") (ELit (LString "vector")))) (ELit (LString "Vector"))))))
(DTypeSig true "isSetIndexMethod" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isSetIndexMethod" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "isSetIndexMethod") (EVar "f")))
(DFunDef false "isSetIndexMethod" ((PCon "EMethodRef" (PVar "n"))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "setIndex"))) (EVar "n")))
(DFunDef false "isSetIndexMethod" ((PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "setIndex"))) (EVar "n")))
(DFunDef false "isSetIndexMethod" ((PCon "EVar" (PVar "n"))) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" ((PCon "ERef" (PVar "n") PWild)) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" ((PCon "EVarAt" (PVar "n") PWild)) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" (PWild) (EVar "False"))
(DTypeSig false "pushDiscardedValueError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "pushDiscardedValueError" ((PVar "mctx") (PVar "nt") (PVar "e")) (EBlock (DoLet false false (PTuple (PVar "help") (PVar "fix")) (EMatch (EApp (EVar "headTyconNameMono") (EVar "nt")) (arm (PCon "Some" (PLit (LString "Result"))) () (ETuple (ELit (LString "propagate the error, or name the discard with `bestEffort \"<reason>\"`")) (EVar "None"))) (arm (PCon "Some" (PLit (LString "Option"))) () (ETuple (ELit (LString "handle the `None` case, rather than discarding the value")) (EVar "None"))) (arm PWild () (EApp (EApp (EVar "otherDiscardHelp") (EVar "nt")) (EVar "e"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TDiscardedValue")) (EApp (EVar "exprSpanLoc") (EVar "e"))) (EApp (EVar "discardedValueMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "nt")))) (ELit (LString "`"))))) (EVar "help")) (EVar "fix")))))
(DTypeSig false "otherDiscardHelp" (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))
(DFunDef false "otherDiscardHelp" ((PVar "nt") (PVar "e")) (EIf (EApp (EVar "isTestExpectation") (EVar "nt")) (ETuple (ELit (LString "a test has one expectation, its value, so this check would be skipped; combine the checks with `expectAll [...]`")) (EVar "None")) (EIf (EBinOp "&&" (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EVar "isNone") (EApp (EVar "headTyconMono") (EVar "nt")))) (ETuple (ELit (LString "the container's type is not known here, and assigning to an index of one that is not changed in place loses the update; annotate it, as in `(c : Array Int)`")) (EVar "None")) (EIf (EApp (EVar "isSetIndexMethod") (EVar "e")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "assigning to an index returns the updated `")) (EApp (EVar "$core.display") (EApp (EVar "ppMono") (EVar "nt")))) (ELit (LString "`; bind it, as in `let updated = c[k] := v`"))) (EVar "None")) (EIf (EBinOp "==" (EApp (EVar "ppMono") (EVar "nt")) (ELit (LString "List Unit"))) (ETuple (ELit (LString "to run a function on each element for its effect, write `each f xs`, which has type Unit")) (EVar "None")) (EIf (EVar "otherwise") (ETuple (ELit (LString "bind it with `let _ = ...` if dropping the value is intentional")) (EApp (EVar "discardedValueFix") (EApp (EVar "exprLoc") (EVar "e")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "isTestExpectation" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isTestExpectation" ((PVar "t")) (EMatch (EApp (EVar "headMonoNode") (EVar "t")) (arm (PCon "TCon" (PLit (LString "Expectation")) (PCon "OriginModule" (PLit (LString "test")))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "pushDiscardedValueDesc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "pushDiscardedValueDesc" ((PVar "mctx") (PVar "desc") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TDiscardedValue")) (EApp (EVar "exprSpanLoc") (EVar "e"))) (EApp (EVar "discardedValueMsg") (EVar "desc"))) (ELit (LString "bind it with `let _ = ...` if dropping the value is intentional"))) (EApp (EVar "discardedValueFix") (EApp (EVar "exprLoc") (EVar "e")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_num_default") ((mem "numConstrainedIds" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "discardedValueFix" false) (mem "discardedValueMsg" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorHelpFixAt" false) (mem "ppTypeHere" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "exprLoc" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "containsI" false) (mem "headMonoNode" false) (mem "headTyconMono" false) (mem "headTyconNameMono" false) (mem "tconBuiltin" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyOfCon" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "Loc" true) (mem "TyConOrigin" true) (mem "isPreludeSpelling" false) (mem "preludeQualified" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false) (mem "ppMono" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "reverseL" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DTypeSig true "checkStmtNotDiscarded" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "checkStmtNotDiscarded" ((PVar "dyn") (PVar "stmtObls") (PVar "t") (PVar "e")) (EIf (EApp (EApp (EVar "isInPlaceIndexAssign") (EVar "t")) (EVar "e")) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TCon" (PLit (LString "Unit")) PWild) () (ELit LUnit)) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") PWild) () (EIf (EApp (EApp (EVar "containsI") (EVar "id")) (EApp (EVar "numConstrainedIds") (EVar "stmtObls"))) (EApp (EApp (EApp (EVar "pushDiscardedValueDesc") (EFieldAccess (EVar "dyn") "dcModule")) (ELit (LString "a number"))) (EVar "e")) (EIf (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "indexDiscardsHeld")) (EBinOp "::" (ETuple (EVar "t") (EFieldAccess (EVar "dyn") "dcModule") (EVar "e")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "indexDiscardsHeld") "value"))) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))) (arm (PCon "Link" PWild) () (EApp (EVar "panic") (ELit (LString "checkStmtNotDiscarded: normalize left a Link")))))) (arm (PVar "nt") () (EApp (EApp (EApp (EVar "pushDiscardedValueError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "nt")) (EVar "e")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "settleIndexDiscards" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "Unit"))))
(DFunDef false "settleIndexDiscards" ((PVar "mctx") (PVar "final")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoLet false false (PTuple (PVar "due") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "container") PWild PWild)) (EBinOp "||" (EVar "final") (EApp (EVar "isSome") (EApp (EVar "headTyconMono") (EApp (EVar "normalize") (EVar "container"))))))) (EVar "held"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld")) (EVar "kept"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "judgeIndexDiscard")) (EApp (EVar "reverseL") (EVar "due"))))))))
(DTypeSig false "judgeIndexDiscard" (TyFun (TyTuple (TyCon "Mono") (TyCon "ModuleCtx") (TyCon "Expr")) (TyCon "Unit")))
(DFunDef false "judgeIndexDiscard" ((PTuple (PVar "container") (PVar "at") (PVar "e"))) (EMatch (EApp (EVar "normalize") (EVar "container")) (arm (PCon "TCon" (PLit (LString "Unit")) PWild) () (ELit LUnit)) (arm (PVar "nt") () (EIf (EApp (EVar "not") (EApp (EApp (EVar "isInPlaceIndexAssign") (EVar "nt")) (EVar "e"))) (EApp (EApp (EApp (EVar "pushDiscardedValueError") (EVar "at")) (EVar "nt")) (EVar "e")) (ELit LUnit)))))
(DTypeSig false "isInPlaceIndexAssign" (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isInPlaceIndexAssign" ((PVar "t") (PVar "e")) (EBinOp "&&" (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "headTyconMono") (EVar "t"))))) (EVar "inPlaceIndexMutTypes"))))
(DTypeSig false "inPlaceIndexMutTypes" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "HeadKey"))))
(DFunDef false "inPlaceIndexMutTypes" () (EListLit (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EVar "OriginBuiltin")) (ELit (LString "Array")))) (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EApp (EVar "OriginModule") (ELit (LString "vector")))) (ELit (LString "Vector"))))))
(DTypeSig true "isSetIndexMethod" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isSetIndexMethod" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "isSetIndexMethod") (EVar "f")))
(DFunDef false "isSetIndexMethod" ((PCon "EMethodRef" (PVar "n"))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "setIndex"))) (EVar "n")))
(DFunDef false "isSetIndexMethod" ((PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "setIndex"))) (EVar "n")))
(DFunDef false "isSetIndexMethod" ((PCon "EVar" (PVar "n"))) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" ((PCon "ERef" (PVar "n") PWild)) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" ((PCon "EVarAt" (PVar "n") PWild)) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" (PWild) (EVar "False"))
(DTypeSig false "pushDiscardedValueError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "pushDiscardedValueError" ((PVar "mctx") (PVar "nt") (PVar "e")) (EBlock (DoLet false false (PTuple (PVar "help") (PVar "fix")) (EMatch (EApp (EVar "headTyconNameMono") (EVar "nt")) (arm (PCon "Some" (PLit (LString "Result"))) () (ETuple (ELit (LString "propagate the error, or name the discard with `bestEffort \"<reason>\"`")) (EVar "None"))) (arm (PCon "Some" (PLit (LString "Option"))) () (ETuple (ELit (LString "handle the `None` case, rather than discarding the value")) (EVar "None"))) (arm PWild () (EApp (EApp (EVar "otherDiscardHelp") (EVar "nt")) (EVar "e"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TDiscardedValue")) (EApp (EVar "exprSpanLoc") (EVar "e"))) (EApp (EVar "discardedValueMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "nt")))) (ELit (LString "`"))))) (EVar "help")) (EVar "fix")))))
(DTypeSig false "otherDiscardHelp" (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))
(DFunDef false "otherDiscardHelp" ((PVar "nt") (PVar "e")) (EIf (EApp (EVar "isTestExpectation") (EVar "nt")) (ETuple (ELit (LString "a test has one expectation, its value, so this check would be skipped; combine the checks with `expectAll [...]`")) (EVar "None")) (EIf (EBinOp "&&" (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EVar "isNone") (EApp (EVar "headTyconMono") (EVar "nt")))) (ETuple (ELit (LString "the container's type is not known here, and assigning to an index of one that is not changed in place loses the update; annotate it, as in `(c : Array Int)`")) (EVar "None")) (EIf (EApp (EVar "isSetIndexMethod") (EVar "e")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "assigning to an index returns the updated `")) (EApp (EVar "$core.display") (EApp (EVar "ppMono") (EVar "nt")))) (ELit (LString "`; bind it, as in `let updated = c[k] := v`"))) (EVar "None")) (EIf (EBinOp "==" (EApp (EVar "ppMono") (EVar "nt")) (ELit (LString "List Unit"))) (ETuple (ELit (LString "to run a function on each element for its effect, write `each f xs`, which has type Unit")) (EVar "None")) (EIf (EVar "otherwise") (ETuple (ELit (LString "bind it with `let _ = ...` if dropping the value is intentional")) (EApp (EVar "discardedValueFix") (EApp (EVar "exprLoc") (EVar "e")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "isTestExpectation" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isTestExpectation" ((PVar "t")) (EMatch (EApp (EVar "headMonoNode") (EVar "t")) (arm (PCon "TCon" (PLit (LString "Expectation")) (PCon "OriginModule" (PLit (LString "test")))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "pushDiscardedValueDesc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "pushDiscardedValueDesc" ((PVar "mctx") (PVar "desc") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TDiscardedValue")) (EApp (EVar "exprSpanLoc") (EVar "e"))) (EApp (EVar "discardedValueMsg") (EVar "desc"))) (ELit (LString "bind it with `let _ = ...` if dropping the value is intentional"))) (EApp (EVar "discardedValueFix") (EApp (EVar "exprLoc") (EVar "e")))))
