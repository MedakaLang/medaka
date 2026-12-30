# META
source_lines=105
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/binder_stamps.mdk - the pass that gives every Core binder an id and a
-- row that says what it holds.

import frontend.ast.{BinderId(..)}
import ir.core_ir.{
  CClause(..), CProgram(..), mapProgramBinders, BinderSite(..),
  obviousRuntimeType, withBinderRows
}
import frontend.desugar.{freshBinderId}
import types.runtime_types.{
  BinderRow(..), RuntimeType(..), binderOrdinal, binderRowIn, BinderTypeTable
}
import map as BM
import types.program_facts.{ProgramFacts(..)}
import support.util.{allList}
import ir.call_modes.{clauseHasParams}

-- ── binder stamps: every binder says what it holds ───────────────────────────
-- Run last, so no later pass can mint a binder it has not stamped.  A binder that
-- carries a source id is stamped from the binder table the lowering's facts carry
-- (`pfBinders`).  In a typed lowering a row the table lacks stays absent, which
-- `core_validate.validateBinderStamps` refuses; an untyped lowering has no table
-- to read, so its source binders are stamped `RTValue`, the answer "no static
-- fact", and a backend takes its generic path for them.  A binder with no id is
-- synthesized, by the typechecker or by an earlier lowering pass: it gets a fresh
-- id and a row of the type its right-hand side states, else `RTValue`.  A
-- synthesized function returns what its one clause's body states, else
-- `RTValue`.  The rows are snapshotted into the program's `DeclFacts`, so a
-- consumer never reads the typechecker's table, which the next elaboration
-- replaces.
export
stampBinders : Lowering -> Option BinderTypeTable -> CProgram -> CProgram
stampBinders lowering table prog =
  let rows = Ref BM.empty
  let stamped = mapProgramBinders (stampVisit lowering table rows) prog
  withBinderRows (BM.values !rows) stamped

-- [prog] with every binder stamped as an untyped lowering stamps it, for a driver
-- that builds Core by hand.
export
stampUntypedBindersWith : ProgramFacts -> CProgram -> CProgram
stampUntypedBindersWith facts prog =
  stampBinders UntypedLowering facts.pfBinders prog

-- Whether the program being lowered was elaborated, so that its source binders
-- have rows in the typechecker's table.
public export data Lowering = TypedLowering | UntypedLowering

stampVisit : Lowering ->
  Option BinderTypeTable ->
  Ref (BM.Map Int BinderRow) ->
  BinderSite ->
  String ->
  BinderId ->
  BinderId
stampVisit lowering table rows site x (bid@(BinderId _ n)) =
  if n >= 0 then
    match binderRowIn table bid
      Some row => rows := BM.insert n row !rows
      None => match lowering
        TypedLowering => ()
        UntypedLowering => rows := BM.insert n (untypedRow bid x site) !rows
    bid
  else
    let fresh = freshBinderId ""
    let ord = binderOrdinal fresh
    rows := BM.insert ord (mintedRow fresh x site) !rows
    fresh

mintedRow : BinderId -> String -> BinderSite -> BinderRow
mintedRow bid x (PatternBinder hint) = BinderRow {
  brId = bid,
  brName = x,
  brType = match hint
    Some rhs => optionOr RTValue (obviousRuntimeType rhs)
    None => RTValue,
  brReturns = None,
  brSigned = False,
}
mintedRow bid x (FunctionBinder clauses) =
  let ret = match clauses
    [CClause _ body] => optionOr RTValue (obviousRuntimeType body)
    _ => RTValue
  -- A function that takes parameters is itself a closure value.
  let self = if allList clauseHasParams clauses then RTValue else ret
  BinderRow {
    brId = bid,
    brName = x,
    brType = self,
    brReturns = Some ret,
    brSigned = False,
  }

-- A source binder of an untyped lowering: nothing is known of what it holds, nor
-- of what a function returns.
untypedRow : BinderId -> String -> BinderSite -> BinderRow
untypedRow bid x site = BinderRow {
  brId = bid,
  brName = x,
  brType = RTValue,
  brReturns = match site
    FunctionBinder _ => Some RTValue
    PatternBinder _ => None,
  brSigned = False,
}
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CClause" true) (mem "CProgram" true) (mem "mapProgramBinders" false) (mem "BinderSite" true) (mem "obviousRuntimeType" false) (mem "withBinderRows" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "freshBinderId" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true) (mem "binderOrdinal" false) (mem "binderRowIn" false) (mem "BinderTypeTable" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "clauseHasParams" false))))
(DTypeSig true "stampBinders" (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "stampBinders" ((PVar "lowering") (PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "Ref") (EVar "BM.empty"))) (DoLet false false (PVar "stamped") (EApp (EApp (EVar "mapProgramBinders") (EApp (EApp (EApp (EVar "stampVisit") (EVar "lowering")) (EVar "table")) (EVar "rows"))) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "withBinderRows") (EApp (EVar "BM.values") (EUnOp "!" (EVar "rows")))) (EVar "stamped")))))
(DTypeSig true "stampUntypedBindersWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "stampUntypedBindersWith" ((PVar "facts") (PVar "prog")) (EApp (EApp (EApp (EVar "stampBinders") (EVar "UntypedLowering")) (EFieldAccess (EVar "facts") "pfBinders")) (EVar "prog")))
(DData Public "Lowering" () ((variant "TypedLowering" (ConPos)) (variant "UntypedLowering" (ConPos))) ())
(DTypeSig false "stampVisit" (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "BinderRow"))) (TyFun (TyCon "BinderSite") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyCon "BinderId"))))))))
(DFunDef false "stampVisit" ((PVar "lowering") (PVar "table") (PVar "rows") (PVar "site") (PVar "x") (PAs "bid" (PCon "BinderId" PWild (PVar "n")))) (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "row")) (EUnOp "!" (EVar "rows"))))) (arm (PCon "None") () (EMatch (EVar "lowering") (arm (PCon "TypedLowering") () (ELit LUnit)) (arm (PCon "UntypedLowering") () (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EApp (EApp (EApp (EVar "untypedRow") (EVar "bid")) (EVar "x")) (EVar "site"))) (EUnOp "!" (EVar "rows"))))))))) (DoExpr (EVar "bid"))) (EBlock (DoLet false false (PVar "fresh") (EApp (EVar "freshBinderId") (ELit (LString "")))) (DoLet false false (PVar "ord") (EApp (EVar "binderOrdinal") (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "ord")) (EApp (EApp (EApp (EVar "mintedRow") (EVar "fresh")) (EVar "x")) (EVar "site"))) (EUnOp "!" (EVar "rows"))))) (DoExpr (EVar "fresh")))))
(DTypeSig false "mintedRow" (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "BinderSite") (TyCon "BinderRow")))))
(DFunDef false "mintedRow" ((PVar "bid") (PVar "x") (PCon "PatternBinder" (PVar "hint"))) (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EMatch (EVar "hint") (arm (PCon "Some" (PVar "rhs")) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EApp (EVar "obviousRuntimeType") (EVar "rhs")))) (arm (PCon "None") () (EVar "RTValue")))) (fa "brReturns" (EVar "None")) (fa "brSigned" (EVar "False")))))
(DFunDef false "mintedRow" ((PVar "bid") (PVar "x") (PCon "FunctionBinder" (PVar "clauses"))) (EBlock (DoLet false false (PVar "ret") (EMatch (EVar "clauses") (arm (PList (PCon "CClause" PWild (PVar "body"))) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EApp (EVar "obviousRuntimeType") (EVar "body")))) (arm PWild () (EVar "RTValue")))) (DoLet false false (PVar "self") (EIf (EApp (EApp (EVar "allList") (EVar "clauseHasParams")) (EVar "clauses")) (EVar "RTValue") (EVar "ret"))) (DoExpr (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EVar "self")) (fa "brReturns" (EApp (EVar "Some") (EVar "ret"))) (fa "brSigned" (EVar "False")))))))
(DTypeSig false "untypedRow" (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "BinderSite") (TyCon "BinderRow")))))
(DFunDef false "untypedRow" ((PVar "bid") (PVar "x") (PVar "site")) (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EVar "RTValue")) (fa "brReturns" (EMatch (EVar "site") (arm (PCon "FunctionBinder" PWild) () (EApp (EVar "Some") (EVar "RTValue"))) (arm (PCon "PatternBinder" PWild) () (EVar "None")))) (fa "brSigned" (EVar "False")))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CClause" true) (mem "CProgram" true) (mem "mapProgramBinders" false) (mem "BinderSite" true) (mem "obviousRuntimeType" false) (mem "withBinderRows" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "freshBinderId" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true) (mem "binderOrdinal" false) (mem "binderRowIn" false) (mem "BinderTypeTable" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "clauseHasParams" false))))
(DTypeSig true "stampBinders" (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "stampBinders" ((PVar "lowering") (PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "Ref") (EVar "BM.empty"))) (DoLet false false (PVar "stamped") (EApp (EApp (EVar "mapProgramBinders") (EApp (EApp (EApp (EVar "stampVisit") (EVar "lowering")) (EVar "table")) (EVar "rows"))) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "withBinderRows") (EApp (EVar "BM.values") (EUnOp "!" (EVar "rows")))) (EVar "stamped")))))
(DTypeSig true "stampUntypedBindersWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "stampUntypedBindersWith" ((PVar "facts") (PVar "prog")) (EApp (EApp (EApp (EVar "stampBinders") (EVar "UntypedLowering")) (EFieldAccess (EVar "facts") "pfBinders")) (EVar "prog")))
(DData Public "Lowering" () ((variant "TypedLowering" (ConPos)) (variant "UntypedLowering" (ConPos))) ())
(DTypeSig false "stampVisit" (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "BinderRow"))) (TyFun (TyCon "BinderSite") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyCon "BinderId"))))))))
(DFunDef false "stampVisit" ((PVar "lowering") (PVar "table") (PVar "rows") (PVar "site") (PVar "x") (PAs "bid" (PCon "BinderId" PWild (PVar "n")))) (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "row")) (EUnOp "!" (EVar "rows"))))) (arm (PCon "None") () (EMatch (EVar "lowering") (arm (PCon "TypedLowering") () (ELit LUnit)) (arm (PCon "UntypedLowering") () (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EApp (EApp (EApp (EVar "untypedRow") (EVar "bid")) (EVar "x")) (EVar "site"))) (EUnOp "!" (EVar "rows"))))))))) (DoExpr (EVar "bid"))) (EBlock (DoLet false false (PVar "fresh") (EApp (EVar "freshBinderId") (ELit (LString "")))) (DoLet false false (PVar "ord") (EApp (EVar "binderOrdinal") (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "ord")) (EApp (EApp (EApp (EVar "mintedRow") (EVar "fresh")) (EVar "x")) (EVar "site"))) (EUnOp "!" (EVar "rows"))))) (DoExpr (EVar "fresh")))))
(DTypeSig false "mintedRow" (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "BinderSite") (TyCon "BinderRow")))))
(DFunDef false "mintedRow" ((PVar "bid") (PVar "x") (PCon "PatternBinder" (PVar "hint"))) (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EMatch (EVar "hint") (arm (PCon "Some" (PVar "rhs")) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EApp (EVar "obviousRuntimeType") (EVar "rhs")))) (arm (PCon "None") () (EVar "RTValue")))) (fa "brReturns" (EVar "None")) (fa "brSigned" (EVar "False")))))
(DFunDef false "mintedRow" ((PVar "bid") (PVar "x") (PCon "FunctionBinder" (PVar "clauses"))) (EBlock (DoLet false false (PVar "ret") (EMatch (EVar "clauses") (arm (PList (PCon "CClause" PWild (PVar "body"))) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EApp (EVar "obviousRuntimeType") (EVar "body")))) (arm PWild () (EVar "RTValue")))) (DoLet false false (PVar "self") (EIf (EApp (EApp (EVar "allList") (EVar "clauseHasParams")) (EVar "clauses")) (EVar "RTValue") (EVar "ret"))) (DoExpr (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EVar "self")) (fa "brReturns" (EApp (EVar "Some") (EVar "ret"))) (fa "brSigned" (EVar "False")))))))
(DTypeSig false "untypedRow" (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "BinderSite") (TyCon "BinderRow")))))
(DFunDef false "untypedRow" ((PVar "bid") (PVar "x") (PVar "site")) (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EVar "RTValue")) (fa "brReturns" (EMatch (EVar "site") (arm (PCon "FunctionBinder" PWild) () (EApp (EVar "Some") (EVar "RTValue"))) (arm (PCon "PatternBinder" PWild) () (EVar "None")))) (fa "brSigned" (EVar "False")))))
