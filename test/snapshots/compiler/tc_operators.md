# META
source_lines=288
stages=DESUGAR,MARK
# SOURCE
-- The typing rules of the operators, over operand types already inferred, and the spans their
-- reports point at.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_infer` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_effects.{notePerformSite}
import types.tc_diag_text.{bangOnBoolHelp, bangOnBoolMsg}
import types.tc_unify.{calleeArrow, noteNumlitCtx, refStored, unifyIn}
import types.tc_types.{DynCtx(..), TcEnv(..), ModuleCtx}
import types.tc_diag.{noteExprPart, pushTypeErrorHelpFixAt, wholeExprOf}
import types.tc_grants.{
  recordCallFileBound, recordCompositionFileBound, rowMayBoundCall
}
import types.tc_recording.{performEffect}
import types.tc_unify_into.{applicationRowTyped, operandSlot}
import types.tc_decl_envs.{BuiltinClass(..)}
import types.tc_groups.{exprLoc}
import types.tc_state.{envAtIfSome}
import types.tc_mono.{joinCellOf, monoIsBool, peelQual, tconBuiltin}
import types.tc_application.{applicationRow}
import types.tc_joins.{joinValueTypes}
import types.tc_occurrence.{
  OperatorSite(..), markNumlitOpTaint, recordBinopGoals, recordIfaceObligation
}
import types.tc_held.{JoinContext(..)}
import types.tc_vars.{freshVar}
import types.tc_value_slots.{resultStoredAt, storedAtHead}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{
  OpPlace(..), noDeclLoc, EvId(..), Expr(..), Loc(..), Route(..)
}
import types.effect_rows.{joinRows}
import types.repr.{Mono(..), normalize}
import frontend.desugar.{exprSpanLoc, joinLocs}

-- `l <op> r` with its operands' types [lt] and [rt] already inferred.
export
binopOf : TcEnv ->
  EvId ->
  String ->
  Expr ->
  Expr ->
  Ref Route ->
  Mono ->
  Mono ->
  Mono
binopOf env ev op l r dref lt rt =
  -- The binop node carries no `ELoc`, so its own checks name the whole
  -- `l <op> r` span (l's start .. r's end): the Num-obligation errors and the
  -- comparison/Eq/Ord `typeMismatch` binop errors squiggle the operator
  -- expression rather than a lone operand.
  let span = binopSpanLoc l r
  noteChainedOp env.teDyn.dcModule span l
  let at = envAtIfSome span env
  recordBinopGoals at.teDyn.dcModule OperatorSite {
    opNode = ev,
    opSpelling = op,
    opRoute = dref,
    opOperand = lt,
  }
  if op == "|>" then
    pipeOp at l r lt rt
  else
    let passed = composedSlot op l r lt rt
    let result = inferBinop at.teDyn op lt rt
    if op == "::" then storedAtHead at l lt result
    match passed
      Some (first, firstType, slot) => resultStoredAt at first firstType slot
      None => ()
    if op == ">>" || op == "<<" then
      composedCallAt at l lt
      composedCallAt at r rt
      recordCompositionFileBound
        at.teDyn.dcModule
        (EBinOp op l r (OpPlace noDeclLoc ev))
        [lt, rt]
        result
    result

-- The composite calls each operand, at the row of that operand's own arrow, from
-- inside the function it is.
composedCallAt : TcEnv -> Expr -> Mono -> Unit
composedCallAt env operand ty = match normalize ty
  TFun _ row _ if rowMayBoundCall row =>
    recordCallFileBound env.teDyn.dcModule False None operand row
  _ => ()

-- The operand of a composition that runs first, its type, and the parameter
-- its result is passed to: `g` and `h`'s parameter in `g >> h` and `h << g`.
-- Read before the operator is typed, as an argument's slot is: a second
-- operand that is not yet an arrow has no parameter to bind by.
composedSlot : String ->
  Expr ->
  Expr ->
  Mono ->
  Mono ->
  Option (Expr, Mono, Mono)
composedSlot ">>" g _ gt ht = map (slot => (g, gt, slot)) (parameterOf ht)
composedSlot "<<" _ g ht gt = map (slot => (g, gt, slot)) (parameterOf ht)
composedSlot _ _ _ _ _ = None

parameterOf : Mono -> Option Mono
parameterOf t = match normalize t
  TFun dom _ _ => Some dom
  _ => None

-- The operators of a chain (`a + b + c`) pose one goal between them, and the span of one
-- after the first leaves out the operands before it (`operandSpan`).  [span] is an
-- operator's, and [left] its left operand.
noteChainedOp : ModuleCtx -> Option Loc -> Expr -> Unit
noteChainedOp mctx (Some at) (EBinOp _ l r _) =
  each
    (before => noteExprPart mctx at (wholeExprOf mctx before))
    (binopSpanLoc l r)
noteChainedOp _ _ _ = ()

-- Synthesize the whole-binop span from its operand Exprs: file + start of the
-- left operand, end of the right operand.  An operand the parser leaves
-- unwrapped, such as an application, spans its located parts.  Falls back to
-- whichever single operand span is available (None only when neither has one).
binopSpanLoc : Expr -> Expr -> Option Loc
binopSpanLoc l r = match (operandSpan l, operandSpan r)
  (Some (Loc f sl sc _ _), Some (Loc _ _ _ el ec)) => Some (Loc f sl sc el ec)
  (Some ll, None) => Some ll
  (None, Some rr) => Some rr
  (None, None) => None

-- An operand's span: its own `ELoc`, or the span of an application's located
-- parts.  An unwrapped operator operand is not walked: in `a + b + c + ...`
-- the left operand is the whole chain so far, so walking it at every operator
-- is quadratic in the chain's length.
operandSpan : Expr -> Option Loc
operandSpan (e@(EApp _ _)) = exprSpanLoc e
operandSpan e = exprLoc e

-- The span of the operator written at [at] with its operand [e], or [e]'s when the
-- source writes no operator.
export
unopSpanLoc : Loc -> Expr -> Option Loc
unopSpanLoc at e
  | at == noDeclLoc = exprSpanLoc e
  | otherwise = joinLocs (at :: toList (exprSpanLoc e))

inferBinop : DynCtx -> String -> Mono -> Mono -> Mono
inferBinop dyn "+" lt rt = numArithOp dyn lt rt
inferBinop dyn "-" lt rt = numArithOp dyn lt rt
inferBinop dyn "*" lt rt = numArithOp dyn lt rt
inferBinop dyn "/" lt rt = numArithOp dyn lt rt
inferBinop dyn "%" lt rt = numArithOp dyn lt rt
inferBinop dyn "++" lt rt = appendOp dyn lt rt
inferBinop dyn "==" lt rt = eqCompareOp dyn lt rt
inferBinop dyn "/=" lt rt = eqCompareOp dyn lt rt
inferBinop dyn "<" lt rt = ordCompareOp dyn lt rt
inferBinop dyn ">" lt rt = ordCompareOp dyn lt rt
inferBinop dyn "<=" lt rt = ordCompareOp dyn lt rt
inferBinop dyn ">=" lt rt = ordCompareOp dyn lt rt
inferBinop dyn "&&" lt rt = boolOp dyn lt rt
inferBinop dyn "||" lt rt = boolOp dyn lt rt
inferBinop dyn "::" lt rt = consOp dyn lt rt
inferBinop dyn ">>" lt rt = composeOp dyn lt rt False
inferBinop dyn "<<" lt rt = composeOp dyn lt rt True
inferBinop _dyn op _ _ = panic ("typecheck: unsupported operator " ++ op)

-- `++` carries a `Semigroup` obligation on the type of its operands, as the other operators
-- carry `Num`, `Eq` and `Ord`: `recordIfaceObligation` records it where the prelude's
-- interface is present, a concrete operand without the `impl` is rejected after inference,
-- and a type variable leaves the obligation to the caller.  A declared `Monoid a =>`
-- satisfies it, because `Monoid` requires `Semigroup`.
--
-- The result is a new value of the operands' value type; what it may reach
-- is the abstraction's business (`alphaOf`), never inherited from an operand.
appendOp : DynCtx -> Mono -> Mono -> Mono
appendOp dyn lt rt =
  noteNumlitCtx dyn.dcModule lt rt JoinAppend
  let operands = { dyn | dcJoin = Some JoinAppend }
  let slot = operandSlot operands (peelQual lt) rt
  recordIfaceObligation dyn.dcModule BSemigroup slot
  slot

-- Arithmetic, `+ - * / %`, carries a `Num` obligation on the type of its operands.
numArithOp : DynCtx -> Mono -> Mono -> Mono
numArithOp dyn lt rt =
  -- Taint any literal operand BEFORE the unify grounds it — so a literal
  -- fed to an arithmetic op (`1 + "x"`, `x + 1`, `1 + x`) keeps `No impl of Num for
  -- T` (the `+` is the culprit) rather than being reframed as a bare mismatch.
  markNumlitOpTaint dyn.dcModule lt
  markNumlitOpTaint dyn.dcModule rt
  let slot = operandSlot dyn lt rt
  recordIfaceObligation dyn.dcModule BNum slot
  slot

-- `==` and `/=` carry an `Eq` obligation.  `/=` lowers to a negated `eq` when dictionaries
-- are passed (`binopMethodApp`), so it has none of its own.
eqCompareOp : DynCtx -> Mono -> Mono -> Mono
eqCompareOp dyn lt rt =
  recordIfaceObligation dyn.dcModule BEq (operandSlot dyn lt rt)
  tconBuiltin "Bool"

-- `<`, `>`, `<=` and `>=` carry an `Ord` obligation.  `Ord` requires `Eq`, so a declared
-- `Ord a =>` satisfies a sibling `==` too; `Eq a =>` does not satisfy `<`.
ordCompareOp : DynCtx -> Mono -> Mono -> Mono
ordCompareOp dyn lt rt =
  recordIfaceObligation dyn.dcModule BOrd (operandSlot dyn lt rt)
  tconBuiltin "Bool"

boolOp : DynCtx -> Mono -> Mono -> Mono
boolOp dyn lt rt =
  unifyIn dyn lt (tconBuiltin "Bool")
  unifyIn dyn rt (tconBuiltin "Bool")
  tconBuiltin "Bool"

consOp : DynCtx -> Mono -> Mono -> Mono
consOp dyn lt rt =
  let tailElem = freshVar dyn.dcModule ()
  noteNumlitCtx dyn.dcModule lt rt JoinCons  -- tag cons head-vs-list Num mismatch
  unifyIn dyn rt (TApp (tconBuiltin "List") tailElem)
  TApp
    (tconBuiltin "List")
    (joinValueTypes dyn JoinCons [
      (dyn.dcModule.mcLoc, lt),
      (dyn.dcModule.mcLoc, tailElem),
    ])

-- `x |> f` is `f x` spelled backwards, and the argument's syntax reaches the
-- abstraction the same way.
pipeOp : TcEnv -> Expr -> Expr -> Mono -> Mono -> Mono
pipeOp env l r lt rt =
  let res = freshVar env.teDyn.dcModule ()
  let eff = applicationRow env (EApp r l) rt lt res
  performEffect env.teDyn.dcModule env.teDyn.dcModule.mcCells.curEffect eff
  notePerformSite env eff
  res

-- g >> h : (a->b) -> (b->c) -> (a->c)  [flipped=False]
-- g << h : (a->b) -> (c->a) -> (c->b)  [flipped=True]
-- The composite takes g's own domain, qualifier included: nothing is applied
-- to g here, so there is no argument to abstract.  g's result then flows into
-- h as an ordinary argument.
composeOp : DynCtx -> Mono -> Mono -> Bool -> Mono
composeOp dyn gt ht False =
  let (a, first, b) = calleeArrow dyn gt
  let c = freshVar dyn.dcModule ()
  let second = applicationRowTyped dyn ht b c
  TFun a (joinRows (joinCellOf dyn.dcModule.mcGraph) first second) c
composeOp dyn gt ht True = composeOp dyn ht gt False

export
inferUnop : DynCtx -> String -> Mono -> Mono
inferUnop dyn "-" t = negateOp dyn t
inferUnop dyn "!" t = derefOp dyn t
inferUnop _dyn op _ = panic ("typecheck: unsupported unary op " ++ op)

-- `!x` dereferences a `Ref`; `not` is the boolean negation.  It is typed as
-- `inferValueField` types `x.value` on a `Ref`, since lowering sends both to one
-- unstamped `CFieldAccess _ "value"`.  Unification, not a match on the type, so that it
-- also types an operand whose type is not known yet.
--
-- `!aBool` is answered before the unification, which would only say `Ref a vs Bool`: the
-- report names `not`, and the result is `Bool`, the type the surrounding expression was
-- written to expect, so the one report brings no others.
derefOp : DynCtx -> Mono -> Mono
derefOp dyn t =
  if monoIsBool (normalize t) then
    pushTypeErrorHelpFixAt
      dyn.dcModule
      TBangOnBool
      None
      bangOnBoolMsg
      bangOnBoolHelp
      None
    tconBuiltin "Bool"
  else
    refStored dyn t

-- Unary minus `-x` carries a `Num` obligation on its operand type —
-- a verbatim mirror of `numArithOp`/`recordIfaceObligation` for binary `+`/`-`/…,
-- and the reason `-"x"` is a located `No impl of Num for String` reject at
-- CHECK time rather than an eval-time `panic "unary minus on non-number"`.
-- markNumlitOpTaint keeps the same literal-provenance error framing as
-- the binary arithmetic operators (`-"x"` blames the operator, not a bare
-- literal-vs-String mismatch).
negateOp : DynCtx -> Mono -> Mono
negateOp dyn t =
  markNumlitOpTaint dyn.dcModule t
  let slot = operandSlot dyn t t
  recordIfaceObligation dyn.dcModule BNum slot
  slot
# DESUGAR
(DUse false (UseGroup ("types" "tc_effects") ((mem "notePerformSite" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "bangOnBoolHelp" false) (mem "bangOnBoolMsg" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "calleeArrow" false) (mem "noteNumlitCtx" false) (mem "refStored" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "TcEnv" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "noteExprPart" false) (mem "pushTypeErrorHelpFixAt" false) (mem "wholeExprOf" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "recordCallFileBound" false) (mem "recordCompositionFileBound" false) (mem "rowMayBoundCall" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "performEffect" false))))
(DUse false (UseGroup ("types" "tc_unify_into") ((mem "applicationRowTyped" false) (mem "operandSlot" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "BuiltinClass" true))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "exprLoc" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "envAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "joinCellOf" false) (mem "monoIsBool" false) (mem "peelQual" false) (mem "tconBuiltin" false))))
(DUse false (UseGroup ("types" "tc_application") ((mem "applicationRow" false))))
(DUse false (UseGroup ("types" "tc_joins") ((mem "joinValueTypes" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "OperatorSite" true) (mem "markNumlitOpTaint" false) (mem "recordBinopGoals" false) (mem "recordIfaceObligation" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshVar" false))))
(DUse false (UseGroup ("types" "tc_value_slots") ((mem "resultStoredAt" false) (mem "storedAtHead" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "OpPlace" true) (mem "noDeclLoc" false) (mem "EvId" true) (mem "Expr" true) (mem "Loc" true) (mem "Route" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "joinRows" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false) (mem "joinLocs" false))))
(DTypeSig true "binopOf" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EvId") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Ref") (TyCon "Route")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))))))
(DFunDef false "binopOf" ((PVar "env") (PVar "ev") (PVar "op") (PVar "l") (PVar "r") (PVar "dref") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "span") (EApp (EApp (EVar "binopSpanLoc") (EVar "l")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "noteChainedOp") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "span")) (EVar "l"))) (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EVar "span")) (EVar "env"))) (DoExpr (EApp (EApp (EVar "recordBinopGoals") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (ERecordCreate "OperatorSite" ((fa "opNode" (EVar "ev")) (fa "opSpelling" (EVar "op")) (fa "opRoute" (EVar "dref")) (fa "opOperand" (EVar "lt")))))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "|>"))) (EApp (EApp (EApp (EApp (EApp (EVar "pipeOp") (EVar "at")) (EVar "l")) (EVar "r")) (EVar "lt")) (EVar "rt")) (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EApp (EApp (EApp (EVar "composedSlot") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "lt")) (EVar "rt"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EVar "inferBinop") (EFieldAccess (EVar "at") "teDyn")) (EVar "op")) (EVar "lt")) (EVar "rt"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EApp (EVar "storedAtHead") (EVar "at")) (EVar "l")) (EVar "lt")) (EVar "result")) (ELit LUnit))) (DoExpr (EMatch (EVar "passed") (arm (PCon "Some" (PTuple (PVar "first") (PVar "firstType") (PVar "slot"))) () (EApp (EApp (EApp (EApp (EVar "resultStoredAt") (EVar "at")) (EVar "first")) (EVar "firstType")) (EVar "slot"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString ">>"))) (EBinOp "==" (EVar "op") (ELit (LString "<<")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "composedCallAt") (EVar "at")) (EVar "l")) (EVar "lt"))) (DoExpr (EApp (EApp (EApp (EVar "composedCallAt") (EVar "at")) (EVar "r")) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordCompositionFileBound") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EApp (EApp (EVar "OpPlace") (EVar "noDeclLoc")) (EVar "ev")))) (EListLit (EVar "lt") (EVar "rt"))) (EVar "result")))) (ELit LUnit))) (DoExpr (EVar "result")))))))
(DTypeSig false "composedCallAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "composedCallAt" ((PVar "env") (PVar "operand") (PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TFun" PWild (PVar "row") PWild) ((GBool (EApp (EVar "rowMayBoundCall") (EVar "row")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordCallFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False")) (EVar "None")) (EVar "operand")) (EVar "row"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "composedSlot" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "Expr") (TyCon "Mono") (TyCon "Mono")))))))))
(DFunDef false "composedSlot" ((PLit (LString ">>")) (PVar "g") PWild (PVar "gt") (PVar "ht")) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (ETuple (EVar "g") (EVar "gt") (EVar "slot")))) (EApp (EVar "parameterOf") (EVar "ht"))))
(DFunDef false "composedSlot" ((PLit (LString "<<")) PWild (PVar "g") (PVar "ht") (PVar "gt")) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (ETuple (EVar "g") (EVar "gt") (EVar "slot")))) (EApp (EVar "parameterOf") (EVar "ht"))))
(DFunDef false "composedSlot" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "parameterOf" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono"))))
(DFunDef false "parameterOf" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EApp (EVar "Some") (EVar "dom"))) (arm PWild () (EVar "None"))))
(DTypeSig false "noteChainedOp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "noteChainedOp" ((PVar "mctx") (PCon "Some" (PVar "at")) (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild)) (EApp (EApp (EVar "each") (ELam ((PVar "before")) (EApp (EApp (EApp (EVar "noteExprPart") (EVar "mctx")) (EVar "at")) (EApp (EApp (EVar "wholeExprOf") (EVar "mctx")) (EVar "before"))))) (EApp (EApp (EVar "binopSpanLoc") (EVar "l")) (EVar "r"))))
(DFunDef false "noteChainedOp" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "binopSpanLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "binopSpanLoc" ((PVar "l") (PVar "r")) (EMatch (ETuple (EApp (EVar "operandSpan") (EVar "l")) (EApp (EVar "operandSpan") (EVar "r"))) (arm (PTuple (PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild)) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (arm (PTuple (PCon "Some" (PVar "ll")) (PCon "None")) () (EApp (EVar "Some") (EVar "ll"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "rr"))) () (EApp (EVar "Some") (EVar "rr"))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "None"))))
(DTypeSig false "operandSpan" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "operandSpan" ((PAs "e" (PCon "EApp" PWild PWild))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "operandSpan" ((PVar "e")) (EApp (EVar "exprLoc") (EVar "e")))
(DTypeSig true "unopSpanLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "unopSpanLoc" ((PVar "at") (PVar "e")) (EIf (EBinOp "==" (EVar "at") (EVar "noDeclLoc")) (EApp (EVar "exprSpanLoc") (EVar "e")) (EIf (EVar "otherwise") (EApp (EVar "joinLocs") (EBinOp "::" (EVar "at") (EApp (EVar "toList") (EApp (EVar "exprSpanLoc") (EVar "e"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferBinop" (TyFun (TyCon "DynCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "+")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "-")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "*")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "/")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "%")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "++")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "appendOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "==")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "eqCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "/=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "eqCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "&&")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "boolOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "||")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "boolOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "::")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "consOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">>")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")) (EVar "False")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<<")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")) (EVar "True")))
(DFunDef false "inferBinop" ((PVar "_dyn") (PVar "op") PWild PWild) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "typecheck: unsupported operator ")) (EVar "op"))))
(DTypeSig false "appendOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "appendOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "lt")) (EVar "rt")) (EVar "JoinAppend"))) (DoLet false false (PVar "operands") (ERecordUpdate (EVar "dyn") ((fa "dcJoin" (EApp (EVar "Some") (EVar "JoinAppend")))))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "operands")) (EApp (EVar "peelQual") (EVar "lt"))) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BSemigroup")) (EVar "slot"))) (DoExpr (EVar "slot"))))
(DTypeSig false "numArithOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "numArithOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "lt"))) (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "rt"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EVar "lt")) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BNum")) (EVar "slot"))) (DoExpr (EVar "slot"))))
(DTypeSig false "eqCompareOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "eqCompareOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BEq")) (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EVar "lt")) (EVar "rt")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "ordCompareOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "ordCompareOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BOrd")) (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EVar "lt")) (EVar "rt")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "boolOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "boolOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "lt")) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "rt")) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "consOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "consOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "tailElem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "lt")) (EVar "rt")) (EVar "JoinCons"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "rt")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "tailElem")))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EApp (EApp (EApp (EVar "joinValueTypes") (EVar "dyn")) (EVar "JoinCons")) (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EVar "lt")) (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EVar "tailElem"))))))))
(DTypeSig false "pipeOp" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "pipeOp" ((PVar "env") (PVar "l") (PVar "r") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "res") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "eff") (EApp (EApp (EApp (EApp (EApp (EVar "applicationRow") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "r")) (EVar "l"))) (EVar "rt")) (EVar "lt")) (EVar "res"))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "notePerformSite") (EVar "env")) (EVar "eff"))) (DoExpr (EVar "res"))))
(DTypeSig false "composeOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Bool") (TyCon "Mono"))))))
(DFunDef false "composeOp" ((PVar "dyn") (PVar "gt") (PVar "ht") (PCon "False")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "first") (PVar "b")) (EApp (EApp (EVar "calleeArrow") (EVar "dyn")) (EVar "gt"))) (DoLet false false (PVar "c") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "second") (EApp (EApp (EApp (EApp (EVar "applicationRowTyped") (EVar "dyn")) (EVar "ht")) (EVar "b")) (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EApp (EApp (EApp (EVar "joinRows") (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph"))) (EVar "first")) (EVar "second"))) (EVar "c")))))
(DFunDef false "composeOp" ((PVar "dyn") (PVar "gt") (PVar "ht") (PCon "True")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EVar "ht")) (EVar "gt")) (EVar "False")))
(DTypeSig true "inferUnop" (TyFun (TyCon "DynCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferUnop" ((PVar "dyn") (PLit (LString "-")) (PVar "t")) (EApp (EApp (EVar "negateOp") (EVar "dyn")) (EVar "t")))
(DFunDef false "inferUnop" ((PVar "dyn") (PLit (LString "!")) (PVar "t")) (EApp (EApp (EVar "derefOp") (EVar "dyn")) (EVar "t")))
(DFunDef false "inferUnop" ((PVar "_dyn") (PVar "op") PWild) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "typecheck: unsupported unary op ")) (EVar "op"))))
(DTypeSig false "derefOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "derefOp" ((PVar "dyn") (PVar "t")) (EIf (EApp (EVar "monoIsBool") (EApp (EVar "normalize") (EVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TBangOnBool")) (EVar "None")) (EVar "bangOnBoolMsg")) (EVar "bangOnBoolHelp")) (EVar "None"))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (EApp (EApp (EVar "refStored") (EVar "dyn")) (EVar "t"))))
(DTypeSig false "negateOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "negateOp" ((PVar "dyn") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "t"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EVar "t")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BNum")) (EVar "slot"))) (DoExpr (EVar "slot"))))
# MARK
(DUse false (UseGroup ("types" "tc_effects") ((mem "notePerformSite" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "bangOnBoolHelp" false) (mem "bangOnBoolMsg" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "calleeArrow" false) (mem "noteNumlitCtx" false) (mem "refStored" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "TcEnv" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "noteExprPart" false) (mem "pushTypeErrorHelpFixAt" false) (mem "wholeExprOf" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "recordCallFileBound" false) (mem "recordCompositionFileBound" false) (mem "rowMayBoundCall" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "performEffect" false))))
(DUse false (UseGroup ("types" "tc_unify_into") ((mem "applicationRowTyped" false) (mem "operandSlot" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "BuiltinClass" true))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "exprLoc" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "envAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "joinCellOf" false) (mem "monoIsBool" false) (mem "peelQual" false) (mem "tconBuiltin" false))))
(DUse false (UseGroup ("types" "tc_application") ((mem "applicationRow" false))))
(DUse false (UseGroup ("types" "tc_joins") ((mem "joinValueTypes" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "OperatorSite" true) (mem "markNumlitOpTaint" false) (mem "recordBinopGoals" false) (mem "recordIfaceObligation" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshVar" false))))
(DUse false (UseGroup ("types" "tc_value_slots") ((mem "resultStoredAt" false) (mem "storedAtHead" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "OpPlace" true) (mem "noDeclLoc" false) (mem "EvId" true) (mem "Expr" true) (mem "Loc" true) (mem "Route" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "joinRows" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false) (mem "joinLocs" false))))
(DTypeSig true "binopOf" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EvId") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Ref") (TyCon "Route")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))))))
(DFunDef false "binopOf" ((PVar "env") (PVar "ev") (PVar "op") (PVar "l") (PVar "r") (PVar "dref") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "span") (EApp (EApp (EVar "binopSpanLoc") (EVar "l")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "noteChainedOp") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "span")) (EVar "l"))) (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EVar "span")) (EVar "env"))) (DoExpr (EApp (EApp (EVar "recordBinopGoals") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (ERecordCreate "OperatorSite" ((fa "opNode" (EVar "ev")) (fa "opSpelling" (EVar "op")) (fa "opRoute" (EVar "dref")) (fa "opOperand" (EMethodRef "lt")))))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "|>"))) (EApp (EApp (EApp (EApp (EApp (EVar "pipeOp") (EVar "at")) (EVar "l")) (EVar "r")) (EMethodRef "lt")) (EVar "rt")) (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EApp (EApp (EApp (EVar "composedSlot") (EVar "op")) (EVar "l")) (EVar "r")) (EMethodRef "lt")) (EVar "rt"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EVar "inferBinop") (EFieldAccess (EVar "at") "teDyn")) (EVar "op")) (EMethodRef "lt")) (EVar "rt"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EApp (EVar "storedAtHead") (EVar "at")) (EVar "l")) (EMethodRef "lt")) (EVar "result")) (ELit LUnit))) (DoExpr (EMatch (EVar "passed") (arm (PCon "Some" (PTuple (PVar "first") (PVar "firstType") (PVar "slot"))) () (EApp (EApp (EApp (EApp (EVar "resultStoredAt") (EVar "at")) (EVar "first")) (EVar "firstType")) (EVar "slot"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString ">>"))) (EBinOp "==" (EVar "op") (ELit (LString "<<")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "composedCallAt") (EVar "at")) (EVar "l")) (EMethodRef "lt"))) (DoExpr (EApp (EApp (EApp (EVar "composedCallAt") (EVar "at")) (EVar "r")) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordCompositionFileBound") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EApp (EApp (EVar "OpPlace") (EVar "noDeclLoc")) (EVar "ev")))) (EListLit (EMethodRef "lt") (EVar "rt"))) (EVar "result")))) (ELit LUnit))) (DoExpr (EVar "result")))))))
(DTypeSig false "composedCallAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "composedCallAt" ((PVar "env") (PVar "operand") (PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TFun" PWild (PVar "row") PWild) ((GBool (EApp (EVar "rowMayBoundCall") (EVar "row")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordCallFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False")) (EVar "None")) (EVar "operand")) (EVar "row"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "composedSlot" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "Expr") (TyCon "Mono") (TyCon "Mono")))))))))
(DFunDef false "composedSlot" ((PLit (LString ">>")) (PVar "g") PWild (PVar "gt") (PVar "ht")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (ETuple (EVar "g") (EMethodRef "gt") (EVar "slot")))) (EApp (EVar "parameterOf") (EVar "ht"))))
(DFunDef false "composedSlot" ((PLit (LString "<<")) PWild (PVar "g") (PVar "ht") (PVar "gt")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (ETuple (EVar "g") (EMethodRef "gt") (EVar "slot")))) (EApp (EVar "parameterOf") (EVar "ht"))))
(DFunDef false "composedSlot" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "parameterOf" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono"))))
(DFunDef false "parameterOf" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EApp (EVar "Some") (EVar "dom"))) (arm PWild () (EVar "None"))))
(DTypeSig false "noteChainedOp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "noteChainedOp" ((PVar "mctx") (PCon "Some" (PVar "at")) (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild)) (EApp (EApp (EDictApp "each") (ELam ((PVar "before")) (EApp (EApp (EApp (EVar "noteExprPart") (EVar "mctx")) (EVar "at")) (EApp (EApp (EVar "wholeExprOf") (EVar "mctx")) (EVar "before"))))) (EApp (EApp (EVar "binopSpanLoc") (EVar "l")) (EVar "r"))))
(DFunDef false "noteChainedOp" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "binopSpanLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "binopSpanLoc" ((PVar "l") (PVar "r")) (EMatch (ETuple (EApp (EVar "operandSpan") (EVar "l")) (EApp (EVar "operandSpan") (EVar "r"))) (arm (PTuple (PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild)) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (arm (PTuple (PCon "Some" (PVar "ll")) (PCon "None")) () (EApp (EVar "Some") (EVar "ll"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "rr"))) () (EApp (EVar "Some") (EVar "rr"))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "None"))))
(DTypeSig false "operandSpan" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "operandSpan" ((PAs "e" (PCon "EApp" PWild PWild))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "operandSpan" ((PVar "e")) (EApp (EVar "exprLoc") (EVar "e")))
(DTypeSig true "unopSpanLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "unopSpanLoc" ((PVar "at") (PVar "e")) (EIf (EBinOp "==" (EVar "at") (EVar "noDeclLoc")) (EApp (EVar "exprSpanLoc") (EVar "e")) (EIf (EVar "otherwise") (EApp (EVar "joinLocs") (EBinOp "::" (EVar "at") (EApp (EMethodRef "toList") (EApp (EVar "exprSpanLoc") (EVar "e"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferBinop" (TyFun (TyCon "DynCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "+")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "-")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "*")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "/")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "%")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "++")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "appendOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "==")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "eqCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "/=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "eqCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "&&")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "boolOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "||")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "boolOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "::")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "consOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">>")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")) (EVar "False")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<<")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")) (EVar "True")))
(DFunDef false "inferBinop" ((PVar "_dyn") (PVar "op") PWild PWild) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "typecheck: unsupported operator ")) (EVar "op"))))
(DTypeSig false "appendOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "appendOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EMethodRef "lt")) (EVar "rt")) (EVar "JoinAppend"))) (DoLet false false (PVar "operands") (ERecordUpdate (EVar "dyn") ((fa "dcJoin" (EApp (EVar "Some") (EVar "JoinAppend")))))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "operands")) (EApp (EVar "peelQual") (EMethodRef "lt"))) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BSemigroup")) (EVar "slot"))) (DoExpr (EVar "slot"))))
(DTypeSig false "numArithOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "numArithOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EMethodRef "lt"))) (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "rt"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BNum")) (EVar "slot"))) (DoExpr (EVar "slot"))))
(DTypeSig false "eqCompareOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "eqCompareOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BEq")) (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "ordCompareOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "ordCompareOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BOrd")) (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "boolOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "boolOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EMethodRef "lt")) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "rt")) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "consOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "consOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "tailElem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EMethodRef "lt")) (EVar "rt")) (EVar "JoinCons"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "rt")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "tailElem")))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EApp (EApp (EApp (EVar "joinValueTypes") (EVar "dyn")) (EVar "JoinCons")) (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EMethodRef "lt")) (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EVar "tailElem"))))))))
(DTypeSig false "pipeOp" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "pipeOp" ((PVar "env") (PVar "l") (PVar "r") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "res") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "eff") (EApp (EApp (EApp (EApp (EApp (EVar "applicationRow") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "r")) (EVar "l"))) (EVar "rt")) (EMethodRef "lt")) (EVar "res"))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "notePerformSite") (EVar "env")) (EVar "eff"))) (DoExpr (EVar "res"))))
(DTypeSig false "composeOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Bool") (TyCon "Mono"))))))
(DFunDef false "composeOp" ((PVar "dyn") (PVar "gt") (PVar "ht") (PCon "False")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "first") (PVar "b")) (EApp (EApp (EVar "calleeArrow") (EVar "dyn")) (EMethodRef "gt"))) (DoLet false false (PVar "c") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "second") (EApp (EApp (EApp (EApp (EVar "applicationRowTyped") (EVar "dyn")) (EVar "ht")) (EVar "b")) (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EApp (EApp (EApp (EVar "joinRows") (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph"))) (EVar "first")) (EVar "second"))) (EVar "c")))))
(DFunDef false "composeOp" ((PVar "dyn") (PVar "gt") (PVar "ht") (PCon "True")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EVar "ht")) (EMethodRef "gt")) (EVar "False")))
(DTypeSig true "inferUnop" (TyFun (TyCon "DynCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferUnop" ((PVar "dyn") (PLit (LString "-")) (PVar "t")) (EApp (EApp (EVar "negateOp") (EVar "dyn")) (EVar "t")))
(DFunDef false "inferUnop" ((PVar "dyn") (PLit (LString "!")) (PVar "t")) (EApp (EApp (EVar "derefOp") (EVar "dyn")) (EVar "t")))
(DFunDef false "inferUnop" ((PVar "_dyn") (PVar "op") PWild) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "typecheck: unsupported unary op ")) (EVar "op"))))
(DTypeSig false "derefOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "derefOp" ((PVar "dyn") (PVar "t")) (EIf (EApp (EVar "monoIsBool") (EApp (EVar "normalize") (EVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TBangOnBool")) (EVar "None")) (EVar "bangOnBoolMsg")) (EVar "bangOnBoolHelp")) (EVar "None"))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (EApp (EApp (EVar "refStored") (EVar "dyn")) (EVar "t"))))
(DTypeSig false "negateOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "negateOp" ((PVar "dyn") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "t"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EVar "t")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BNum")) (EVar "slot"))) (DoExpr (EVar "slot"))))
