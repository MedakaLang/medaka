# META
source_lines=81
stages=DESUGAR,MARK
# SOURCE
-- What the closures of a `where`/`let` group hold on the Wasm backend, decided for the
-- whole group before any of it is emitted (`wasm_emit_expr.bindLgFunctions`).

import ir.core_ir.{CBind(..)}
import ir.core_walk.{bindName}
import ir.let_group.{byCycle}
import list.{partition, reverse}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omFromPairs, omHasKey, omInsert, omLookup
}
import backend.trmc_analysis.{clauseArityOf}

-- A name a closure's `$env` holds.  A [late] one is a function of the same cycle whose
-- closure is built after this one, so its slot is filled once they all exist.
public export data LgCapture = LgCapture { name : String, late : Bool }

-- One function of a group.  Its body reads its [captures] from the `$env`, its own name
-- when it [readsSelf], and the [constants], siblings whose closures are module globals,
-- each with its arity.
public export data LgMember = LgMember {
  bind : CBind,
  captures : List LgCapture,
  readsSelf : Bool,
  constants : List (String, Int),
}

-- The functions that reach one another, and whether their closures are constants.
public export data LgCycle = LgCycle {
  members : List LgMember,
  constant : Bool,
}

-- The functions of a group in the order their closures are built.  Each comes with the
-- names it reads, once each, and [isLocal] says which other names are locals where the
-- group stands.
export
planLgCycles : (String -> Bool) -> List (CBind, List String) -> List LgCycle
planLgCycles isLocal rows =
  let arities =
    omFromPairs (map ((b, _) => (bindName b, arityOf b)) rows) omEmpty
  let step (done, constants) cycle =
    let planned = planCycle isLocal arities constants cycle
    let more =
      if planned.constant then
        omFromNames (map ((b, _) => bindName b) cycle) constants
      else
        constants
    (planned :: done, more)
  let (cycles, _) = fold step ([], omEmpty) (byCycle identity rows)
  reverse cycles

arityOf : CBind -> Int
arityOf (CBind _ clauses _ _) = clauseArityOf clauses

-- One cycle, given the arity of every function of the group and the names of the
-- constant ones planned before it.
planCycle : (String -> Bool) ->
  OrdMap Int ->
  OrdMap Unit ->
  List (CBind, List String) ->
  LgCycle
planCycle isLocal arities constants cycle =
  let inCycle = omFromNames (map ((b, _) => bindName b) cycle) omEmpty
  let isHeld b x = x /= bindName b && (omHasKey x arities || isLocal x)
  let held = map ((b, reads) => (b, reads, filter (isHeld b) reads)) cycle
  let isConstant x = omHasKey x constants || omHasKey x inCycle
  let constant = all ((_, _, names) => all isConstant names) held
  let inGlobal x = constant || omHasKey x constants
  let member (built, done) (b, reads, names) =
    let (global, own) = partition inGlobal names
    let late x = omHasKey x inCycle && not (omHasKey x built)
    let planned = LgMember {
      bind = b,
      captures = map (x => LgCapture { name = x, late = late x }) own,
      readsSelf = elem (bindName b) reads,
      constants =
        filterMap (x => map (arity => (x, arity)) (omLookup x arities)) global,
    }
    (omInsert (bindName b) () built, planned :: done)
  let (_, planned) = fold member (omEmpty, []) held
  LgCycle { members = reverse planned, constant = constant }
# DESUGAR
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "byCycle" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "reverse" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "clauseArityOf" false))))
(DData Public "LgCapture" () ((variant "LgCapture" (ConNamed (field "name" (TyCon "String")) (field "late" (TyCon "Bool"))))) ())
(DData Public "LgMember" () ((variant "LgMember" (ConNamed (field "bind" (TyCon "CBind")) (field "captures" (TyApp (TyCon "List") (TyCon "LgCapture"))) (field "readsSelf" (TyCon "Bool")) (field "constants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))) ())
(DData Public "LgCycle" () ((variant "LgCycle" (ConNamed (field "members" (TyApp (TyCon "List") (TyCon "LgMember"))) (field "constant" (TyCon "Bool"))))) ())
(DTypeSig true "planLgCycles" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "LgCycle")))))
(DFunDef false "planLgCycles" ((PVar "isLocal") (PVar "rows")) (EBlock (DoLet false false (PVar "arities") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "b") PWild)) (ETuple (EApp (EVar "bindName") (EVar "b")) (EApp (EVar "arityOf") (EVar "b"))))) (EVar "rows"))) (EVar "omEmpty"))) (DoLet false true (PVar "step") (ELam ((PTuple (PVar "done") (PVar "constants"))) (ELam ((PVar "cycle")) (EBlock (DoLet false false (PVar "planned") (EApp (EApp (EApp (EApp (EVar "planCycle") (EVar "isLocal")) (EVar "arities")) (EVar "constants")) (EVar "cycle"))) (DoLet false false (PVar "more") (EIf (EFieldAccess (EVar "planned") "constant") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "b") PWild)) (EApp (EVar "bindName") (EVar "b")))) (EVar "cycle"))) (EVar "constants")) (EVar "constants"))) (DoExpr (ETuple (EBinOp "::" (EVar "planned") (EVar "done")) (EVar "more"))))))) (DoLet false false (PTuple (PVar "cycles") PWild) (EApp (EApp (EApp (EVar "fold") (EVar "step")) (ETuple (EListLit) (EVar "omEmpty"))) (EApp (EApp (EVar "byCycle") (EVar "identity")) (EVar "rows")))) (DoExpr (EApp (EVar "reverse") (EVar "cycles")))))
(DTypeSig false "arityOf" (TyFun (TyCon "CBind") (TyCon "Int")))
(DFunDef false "arityOf" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EVar "clauseArityOf") (EVar "clauses")))
(DTypeSig false "planCycle" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "LgCycle"))))))
(DFunDef false "planCycle" ((PVar "isLocal") (PVar "arities") (PVar "constants") (PVar "cycle")) (EBlock (DoLet false false (PVar "inCycle") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "b") PWild)) (EApp (EVar "bindName") (EVar "b")))) (EVar "cycle"))) (EVar "omEmpty"))) (DoLet false true (PVar "isHeld") (ELam ((PVar "b")) (ELam ((PVar "x")) (EBinOp "&&" (EBinOp "/=" (EVar "x") (EApp (EVar "bindName") (EVar "b"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "arities")) (EApp (EVar "isLocal") (EVar "x"))))))) (DoLet false false (PVar "held") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "b") (PVar "reads"))) (ETuple (EVar "b") (EVar "reads") (EApp (EApp (EVar "filter") (EApp (EVar "isHeld") (EVar "b"))) (EVar "reads"))))) (EVar "cycle"))) (DoLet false true (PVar "isConstant") (ELam ((PVar "x")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "constants")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "inCycle"))))) (DoLet false false (PVar "constant") (EApp (EApp (EVar "all") (ELam ((PTuple PWild PWild (PVar "names"))) (EApp (EApp (EVar "all") (EVar "isConstant")) (EVar "names")))) (EVar "held"))) (DoLet false true (PVar "inGlobal") (ELam ((PVar "x")) (EBinOp "||" (EVar "constant") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "constants"))))) (DoLet false true (PVar "member") (ELam ((PTuple (PVar "built") (PVar "done"))) (ELam ((PTuple (PVar "b") (PVar "reads") (PVar "names"))) (EBlock (DoLet false false (PTuple (PVar "global") (PVar "own")) (EApp (EApp (EVar "partition") (EVar "inGlobal")) (EVar "names"))) (DoLet false true (PVar "late") (ELam ((PVar "x")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "inCycle")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "built")))))) (DoLet false false (PVar "planned") (ERecordCreate "LgMember" ((fa "bind" (EVar "b")) (fa "captures" (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ERecordCreate "LgCapture" ((fa "name" (EVar "x")) (fa "late" (EApp (EVar "late") (EVar "x"))))))) (EVar "own"))) (fa "readsSelf" (EApp (EApp (EVar "elem") (EApp (EVar "bindName") (EVar "b"))) (EVar "reads"))) (fa "constants" (EApp (EApp (EVar "filterMap") (ELam ((PVar "x")) (EApp (EApp (EVar "map") (ELam ((PVar "arity")) (ETuple (EVar "x") (EVar "arity")))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "arities"))))) (EVar "global")))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "b"))) (ELit LUnit)) (EVar "built")) (EBinOp "::" (EVar "planned") (EVar "done")))))))) (DoLet false false (PTuple PWild (PVar "planned")) (EApp (EApp (EApp (EVar "fold") (EVar "member")) (ETuple (EVar "omEmpty") (EListLit))) (EVar "held"))) (DoExpr (ERecordCreate "LgCycle" ((fa "members" (EApp (EVar "reverse") (EVar "planned"))) (fa "constant" (EVar "constant")))))))
# MARK
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "byCycle" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "reverse" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "clauseArityOf" false))))
(DData Public "LgCapture" () ((variant "LgCapture" (ConNamed (field "name" (TyCon "String")) (field "late" (TyCon "Bool"))))) ())
(DData Public "LgMember" () ((variant "LgMember" (ConNamed (field "bind" (TyCon "CBind")) (field "captures" (TyApp (TyCon "List") (TyCon "LgCapture"))) (field "readsSelf" (TyCon "Bool")) (field "constants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))) ())
(DData Public "LgCycle" () ((variant "LgCycle" (ConNamed (field "members" (TyApp (TyCon "List") (TyCon "LgMember"))) (field "constant" (TyCon "Bool"))))) ())
(DTypeSig true "planLgCycles" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "LgCycle")))))
(DFunDef false "planLgCycles" ((PVar "isLocal") (PVar "rows")) (EBlock (DoLet false false (PVar "arities") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "b") PWild)) (ETuple (EApp (EVar "bindName") (EVar "b")) (EApp (EVar "arityOf") (EVar "b"))))) (EVar "rows"))) (EVar "omEmpty"))) (DoLet false true (PVar "step") (ELam ((PTuple (PVar "done") (PVar "constants"))) (ELam ((PVar "cycle")) (EBlock (DoLet false false (PVar "planned") (EApp (EApp (EApp (EApp (EVar "planCycle") (EVar "isLocal")) (EVar "arities")) (EVar "constants")) (EVar "cycle"))) (DoLet false false (PVar "more") (EIf (EFieldAccess (EVar "planned") "constant") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "b") PWild)) (EApp (EVar "bindName") (EVar "b")))) (EVar "cycle"))) (EVar "constants")) (EVar "constants"))) (DoExpr (ETuple (EBinOp "::" (EVar "planned") (EVar "done")) (EVar "more"))))))) (DoLet false false (PTuple (PVar "cycles") PWild) (EApp (EApp (EApp (EMethodRef "fold") (EVar "step")) (ETuple (EListLit) (EVar "omEmpty"))) (EApp (EApp (EVar "byCycle") (EVar "identity")) (EVar "rows")))) (DoExpr (EApp (EVar "reverse") (EVar "cycles")))))
(DTypeSig false "arityOf" (TyFun (TyCon "CBind") (TyCon "Int")))
(DFunDef false "arityOf" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EVar "clauseArityOf") (EVar "clauses")))
(DTypeSig false "planCycle" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "LgCycle"))))))
(DFunDef false "planCycle" ((PVar "isLocal") (PVar "arities") (PVar "constants") (PVar "cycle")) (EBlock (DoLet false false (PVar "inCycle") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "b") PWild)) (EApp (EVar "bindName") (EVar "b")))) (EVar "cycle"))) (EVar "omEmpty"))) (DoLet false true (PVar "isHeld") (ELam ((PVar "b")) (ELam ((PVar "x")) (EBinOp "&&" (EBinOp "/=" (EVar "x") (EApp (EVar "bindName") (EVar "b"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "arities")) (EApp (EVar "isLocal") (EVar "x"))))))) (DoLet false false (PVar "held") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "b") (PVar "reads"))) (ETuple (EVar "b") (EVar "reads") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isHeld") (EVar "b"))) (EVar "reads"))))) (EVar "cycle"))) (DoLet false true (PVar "isConstant") (ELam ((PVar "x")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "constants")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "inCycle"))))) (DoLet false false (PVar "constant") (EApp (EApp (EDictApp "all") (ELam ((PTuple PWild PWild (PVar "names"))) (EApp (EApp (EDictApp "all") (EVar "isConstant")) (EVar "names")))) (EVar "held"))) (DoLet false true (PVar "inGlobal") (ELam ((PVar "x")) (EBinOp "||" (EVar "constant") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "constants"))))) (DoLet false true (PVar "member") (ELam ((PTuple (PVar "built") (PVar "done"))) (ELam ((PTuple (PVar "b") (PVar "reads") (PVar "names"))) (EBlock (DoLet false false (PTuple (PVar "global") (PVar "own")) (EApp (EApp (EVar "partition") (EVar "inGlobal")) (EVar "names"))) (DoLet false true (PVar "late") (ELam ((PVar "x")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "inCycle")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "built")))))) (DoLet false false (PVar "planned") (ERecordCreate "LgMember" ((fa "bind" (EVar "b")) (fa "captures" (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ERecordCreate "LgCapture" ((fa "name" (EVar "x")) (fa "late" (EApp (EVar "late") (EVar "x"))))))) (EVar "own"))) (fa "readsSelf" (EApp (EApp (EDictApp "elem") (EApp (EVar "bindName") (EVar "b"))) (EVar "reads"))) (fa "constants" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "x")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "arity")) (ETuple (EVar "x") (EVar "arity")))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "arities"))))) (EVar "global")))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "b"))) (ELit LUnit)) (EVar "built")) (EBinOp "::" (EVar "planned") (EVar "done")))))))) (DoLet false false (PTuple PWild (PVar "planned")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "member")) (ETuple (EVar "omEmpty") (EListLit))) (EVar "held"))) (DoExpr (ERecordCreate "LgCycle" ((fa "members" (EApp (EVar "reverse") (EVar "planned"))) (fa "constant" (EVar "constant")))))))
