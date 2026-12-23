# META
source_lines=154
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Addr(..), Pat(..), Route(..)}
import ir.core_ir.{
  CBind(..),
  CClause(..),
  CExpr(..),
  CImplEntry,
  CProgram(..),
  DeclFacts(..),
  LinkedRows(..),
  LinkedTables(..),
  MethodEvidence(..),
  entryArityKey,
  entryKey,
  entryMethod,
  entryParts,
  isGivenRooted,
  leadingDictParams,
}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import support.util.{anyList}
import types.route_key.{numFloatWord}
-- Whether evaluating an occurrence of a method or a constrained function runs
-- code.  A definition with a value parameter is a function: naming it runs
-- nothing.  A definition with none is a function of its dictionaries alone
-- (`docs/spec/DICT-SEMANTICS.md` §4.1 G3, `docs/spec/language-design.md` I6), so
-- each evaluation of an occurrence runs its body once.  A pass that would
-- evaluate an occurrence more often than it is written, or later, asks here
-- first.

-- The bodies of a program's definitions that take no value parameter: impl
-- entries by group key (`entryArityKey`) and by method, constrained bindings by
-- name.  A linked library's rows hold arities and no bodies.  A program that
-- is one unit of several (`LinkedRows.linkedUnit`) does not hold every impl of
-- an interface: a unit after it may declare one.
export data OccurrenceWork = OccurrenceWork {
  owEntries : OrdMap CExpr,
  owMethods : OrdMap (List CExpr),
  owBinds : OrdMap CExpr,
  owLinked : LinkedTables,
  owOpen : Bool,
}

export
occurrenceWork : CProgram -> OccurrenceWork
occurrenceWork (CProgram binds _ _ impls _ facts) =
  let bare = flatMap bareEntry impls
  OccurrenceWork {
    owEntries =
      fold
        (acc (method, key, body) =>
          omInsert (entryArityKey method key) body acc)
        omEmpty
        bare,
    owMethods =
      fold
        (acc (method, _, body) =>
          omInsert method (body :: optionOr [] (omLookup method acc)) acc)
        omEmpty
        bare,
    owBinds =
      fold
        (acc (name, body) => omInsert name body acc)
        omEmpty
        (flatMap bareBind binds),
    owLinked = facts.factLinked.linkedTables,
    owOpen = isSome facts.factLinked.linkedUnit,
  }

bareEntry : CImplEntry -> List (String, String, CExpr)
bareEntry ent =
  let (pats, body) = entryParts ent
  if onlyDicts pats then [(entryMethod ent, entryKey ent, body)] else []

bareBind : CBind -> List (String, CExpr)
bareBind (CBind name [CClause pats body] _ _) =
  if onlyDicts pats && not (isEmpty pats) then [(name, body)] else []
bareBind _ = []

onlyDicts : List Pat -> Bool
onlyDicts pats = leadingDictParams pats == length pats

-- Whether evaluating [occurrence], a `CMethod` or a `CDict` of a top-level
-- function, runs a body.  A body that is a constant, a read or a lambda counts
-- as none, and one that names a further definition is judged by that
-- definition.  A linked definition with no value parameter counts as running,
-- as its body is not known here, and so does a method reached through a
-- dictionary parameter in a unit, as the impl may be one the unit cannot see.
export
occurrenceRuns : OccurrenceWork -> CExpr -> Bool
occurrenceRuns work occurrence = runsWithin maxForwards work occurrence

-- How many definitions a chain of forwarding bodies is followed through.  A
-- longer chain, and a cyclic one, counts as running.
maxForwards : Int
maxForwards = 8

runsWithin : Int -> OccurrenceWork -> CExpr -> Bool
runsWithin 0 _ _ = True
runsWithin fuel work (CMethod name ev) = match ev.meDispatch
  RKey key _ _ => match omLookup (entryArityKey name key) work.owEntries
    Some body => bodyRuns fuel work body
    None => omLookup (entryArityKey name key) work.owLinked.ltEntries == Some 0
  route if isGivenRooted route =>
    work.owOpen
      || anyList
        (bodyRuns fuel work)
        (optionOr [] (omLookup name work.owMethods))
      || omLookup name work.owLinked.ltLeast == Some 0
  _ => False
runsWithin fuel work (CDict name _) = match omLookup name work.owBinds
  Some body => bodyRuns fuel work body
  None => linkedBindRuns work.owLinked name
runsWithin _ _ _ = False

linkedBindRuns : LinkedTables -> String -> Bool
linkedBindRuns tables name = match (
  omLookup name tables.ltArities,
  omLookup name tables.ltDicts,
)
  (Some arity, Some dicts) => arity <= dicts
  _ => False

bodyRuns : Int -> OccurrenceWork -> CExpr -> Bool
bodyRuns _ _ (CLit _ | CVar _ _ | CLam _ _ | CList [] | CStatic _) = False
bodyRuns fuel work (e@(CMethod _ _ | CDict _ _)) = runsWithin (fuel - 1) work e
bodyRuns _ _ _ = True

-- An argument whose evaluation has no effect and does no work worth delaying.
-- [scope] is the local binders, each with its parameter count where it is a known
-- function.  A method or constrained function whose definition takes no value
-- parameter runs its body where it is named, so it is not one.  A
-- literal's `fromInt` is one only through the prelude's `Num` at `Float`, whose
-- conversion cannot fail: any other impl may panic (a range check), and delaying it
-- would move or drop the panic.  `Num Int`'s `fromInt` is not atomic here.  In
-- `emitPasses` both are already unfolded by `inline-trivial-calls` (`Num Int`'s
-- to its argument, `Num Float`'s to `intToFloat`), which runs before
-- `eta-saturate` reads this; `interpPasses` does not inline, so there a partial
-- application with such an argument stays unsaturated (a partial call) instead
-- of being eta-expanded.
export
isAtomicArg : OccurrenceWork -> OrdMap (Option Int) -> CExpr -> Bool
isAtomicArg work scope arg = go arg
  where
    go (CVar _ _) = True
    go (CLit _) = True
    go (CLam _ _) = True
    go (CStatic e) = go e
    go (e@(CMethod _ _)) = not (occurrenceRuns work e)
    go (e@(CDict name routes)) = match omLookup name scope
      Some arity => optionOr 0 arity > length routes
      None => not (occurrenceRuns work e)
    go (CApp (CMethod "fromInt" (MethodEvidence _ _ (RKey key _ _) _ _)) [CLit _] _) =
      key == numFloatWord
    go _ = False
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CImplEntry" false) (mem "CProgram" true) (mem "DeclFacts" true) (mem "LinkedRows" true) (mem "LinkedTables" true) (mem "MethodEvidence" true) (mem "entryArityKey" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "isGivenRooted" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "numFloatWord" false))))
(DData Abstract "OccurrenceWork" () ((variant "OccurrenceWork" (ConNamed (field "owEntries" (TyApp (TyCon "OrdMap") (TyCon "CExpr"))) (field "owMethods" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CExpr")))) (field "owBinds" (TyApp (TyCon "OrdMap") (TyCon "CExpr"))) (field "owLinked" (TyCon "LinkedTables")) (field "owOpen" (TyCon "Bool"))))) ())
(DTypeSig true "occurrenceWork" (TyFun (TyCon "CProgram") (TyCon "OccurrenceWork")))
(DFunDef false "occurrenceWork" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "flatMap") (EVar "bareEntry")) (EVar "impls"))) (DoExpr (ERecordCreate "OccurrenceWork" ((fa "owEntries" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "method") (PVar "key") (PVar "body"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "entryArityKey") (EVar "method")) (EVar "key"))) (EVar "body")) (EVar "acc")))) (EVar "omEmpty")) (EVar "bare"))) (fa "owMethods" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "method") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "method")) (EBinOp "::" (EVar "body") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "bare"))) (fa "owBinds" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "body"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "body")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EVar "flatMap") (EVar "bareBind")) (EVar "binds")))) (fa "owLinked" (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedTables")) (fa "owOpen" (EApp (EVar "isSome") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedUnit"))))))))
(DTypeSig false "bareEntry" (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "CExpr")))))
(DFunDef false "bareEntry" ((PVar "ent")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "ent"))) (DoExpr (EIf (EApp (EVar "onlyDicts") (EVar "pats")) (EListLit (ETuple (EApp (EVar "entryMethod") (EVar "ent")) (EApp (EVar "entryKey") (EVar "ent")) (EVar "body"))) (EListLit)))))
(DTypeSig false "bareBind" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CExpr")))))
(DFunDef false "bareBind" ((PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) PWild PWild)) (EIf (EBinOp "&&" (EApp (EVar "onlyDicts") (EVar "pats")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "pats")))) (EListLit (ETuple (EVar "name") (EVar "body"))) (EListLit)))
(DFunDef false "bareBind" (PWild) (EListLit))
(DTypeSig false "onlyDicts" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "onlyDicts" ((PVar "pats")) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EApp (EVar "length") (EVar "pats"))))
(DTypeSig true "occurrenceRuns" (TyFun (TyCon "OccurrenceWork") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "occurrenceRuns" ((PVar "work") (PVar "occurrence")) (EApp (EApp (EApp (EVar "runsWithin") (EVar "maxForwards")) (EVar "work")) (EVar "occurrence")))
(DTypeSig false "maxForwards" (TyCon "Int"))
(DFunDef false "maxForwards" () (ELit (LInt 8)))
(DTypeSig false "runsWithin" (TyFun (TyCon "Int") (TyFun (TyCon "OccurrenceWork") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "runsWithin" ((PLit (LInt 0)) PWild PWild) (EVar "True"))
(DFunDef false "runsWithin" ((PVar "fuel") (PVar "work") (PCon "CMethod" (PVar "name") (PVar "ev"))) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" (PVar "key") PWild PWild) () (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "entryArityKey") (EVar "name")) (EVar "key"))) (EFieldAccess (EVar "work") "owEntries")) (arm (PCon "Some" (PVar "body")) () (EApp (EApp (EApp (EVar "bodyRuns") (EVar "fuel")) (EVar "work")) (EVar "body"))) (arm (PCon "None") () (EBinOp "==" (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "entryArityKey") (EVar "name")) (EVar "key"))) (EFieldAccess (EFieldAccess (EVar "work") "owLinked") "ltEntries")) (EApp (EVar "Some") (ELit (LInt 0))))))) (arm (PVar "route") ((GBool (EApp (EVar "isGivenRooted") (EVar "route")))) (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "work") "owOpen") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "bodyRuns") (EVar "fuel")) (EVar "work"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "work") "owMethods"))))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "work") "owLinked") "ltLeast")) (EApp (EVar "Some") (ELit (LInt 0)))))) (arm PWild () (EVar "False"))))
(DFunDef false "runsWithin" ((PVar "fuel") (PVar "work") (PCon "CDict" (PVar "name") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "work") "owBinds")) (arm (PCon "Some" (PVar "body")) () (EApp (EApp (EApp (EVar "bodyRuns") (EVar "fuel")) (EVar "work")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EVar "linkedBindRuns") (EFieldAccess (EVar "work") "owLinked")) (EVar "name")))))
(DFunDef false "runsWithin" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "linkedBindRuns" (TyFun (TyCon "LinkedTables") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "linkedBindRuns" ((PVar "tables") (PVar "name")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "tables") "ltArities")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "tables") "ltDicts"))) (arm (PTuple (PCon "Some" (PVar "arity")) (PCon "Some" (PVar "dicts"))) () (EBinOp "<=" (EVar "arity") (EVar "dicts"))) (arm PWild () (EVar "False"))))
(DTypeSig false "bodyRuns" (TyFun (TyCon "Int") (TyFun (TyCon "OccurrenceWork") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "bodyRuns" (PWild PWild (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild) (PCon "CList" (PList)) (PCon "CStatic" PWild))) (EVar "False"))
(DFunDef false "bodyRuns" ((PVar "fuel") (PVar "work") (PAs "e" (POr (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild)))) (EApp (EApp (EApp (EVar "runsWithin") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "work")) (EVar "e")))
(DFunDef false "bodyRuns" (PWild PWild PWild) (EVar "True"))
(DTypeSig true "isAtomicArg" (TyFun (TyCon "OccurrenceWork") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isAtomicArg" ((PVar "work") (PVar "scope") (PVar "arg")) (ELetGroup ((lgb "go" (clause ((PCon "CVar" PWild PWild)) (EVar "True")) (clause ((PCon "CLit" PWild)) (EVar "True")) (clause ((PCon "CLam" PWild PWild)) (EVar "True")) (clause ((PCon "CStatic" (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PAs "e" (PCon "CMethod" PWild PWild))) (EApp (EVar "not") (EApp (EApp (EVar "occurrenceRuns") (EVar "work")) (EVar "e")))) (clause ((PAs "e" (PCon "CDict" (PVar "name") (PVar "routes")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "scope")) (arm (PCon "Some" (PVar "arity")) () (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "arity")) (EApp (EVar "length") (EVar "routes")))) (arm (PCon "None") () (EApp (EVar "not") (EApp (EApp (EVar "occurrenceRuns") (EVar "work")) (EVar "e")))))) (clause ((PCon "CApp" (PCon "CMethod" (PLit (LString "fromInt")) (PCon "MethodEvidence" PWild PWild (PCon "RKey" (PVar "key") PWild PWild) PWild PWild)) (PList (PCon "CLit" PWild)) PWild)) (EBinOp "==" (EVar "key") (EVar "numFloatWord"))) (clause (PWild) (EVar "False")))) (EApp (EVar "go") (EVar "arg"))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CImplEntry" false) (mem "CProgram" true) (mem "DeclFacts" true) (mem "LinkedRows" true) (mem "LinkedTables" true) (mem "MethodEvidence" true) (mem "entryArityKey" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "isGivenRooted" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "numFloatWord" false))))
(DData Abstract "OccurrenceWork" () ((variant "OccurrenceWork" (ConNamed (field "owEntries" (TyApp (TyCon "OrdMap") (TyCon "CExpr"))) (field "owMethods" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CExpr")))) (field "owBinds" (TyApp (TyCon "OrdMap") (TyCon "CExpr"))) (field "owLinked" (TyCon "LinkedTables")) (field "owOpen" (TyCon "Bool"))))) ())
(DTypeSig true "occurrenceWork" (TyFun (TyCon "CProgram") (TyCon "OccurrenceWork")))
(DFunDef false "occurrenceWork" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EDictApp "flatMap") (EVar "bareEntry")) (EVar "impls"))) (DoExpr (ERecordCreate "OccurrenceWork" ((fa "owEntries" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "method") (PVar "key") (PVar "body"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "entryArityKey") (EVar "method")) (EVar "key"))) (EVar "body")) (EVar "acc")))) (EVar "omEmpty")) (EVar "bare"))) (fa "owMethods" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "method") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "method")) (EBinOp "::" (EVar "body") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "bare"))) (fa "owBinds" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "body"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "body")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EDictApp "flatMap") (EVar "bareBind")) (EVar "binds")))) (fa "owLinked" (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedTables")) (fa "owOpen" (EApp (EVar "isSome") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedUnit"))))))))
(DTypeSig false "bareEntry" (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "CExpr")))))
(DFunDef false "bareEntry" ((PVar "ent")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "ent"))) (DoExpr (EIf (EApp (EVar "onlyDicts") (EVar "pats")) (EListLit (ETuple (EApp (EVar "entryMethod") (EVar "ent")) (EApp (EVar "entryKey") (EVar "ent")) (EVar "body"))) (EListLit)))))
(DTypeSig false "bareBind" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CExpr")))))
(DFunDef false "bareBind" ((PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) PWild PWild)) (EIf (EBinOp "&&" (EApp (EVar "onlyDicts") (EVar "pats")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "pats")))) (EListLit (ETuple (EVar "name") (EVar "body"))) (EListLit)))
(DFunDef false "bareBind" (PWild) (EListLit))
(DTypeSig false "onlyDicts" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "onlyDicts" ((PVar "pats")) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EApp (EMethodRef "length") (EVar "pats"))))
(DTypeSig true "occurrenceRuns" (TyFun (TyCon "OccurrenceWork") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "occurrenceRuns" ((PVar "work") (PVar "occurrence")) (EApp (EApp (EApp (EVar "runsWithin") (EVar "maxForwards")) (EVar "work")) (EVar "occurrence")))
(DTypeSig false "maxForwards" (TyCon "Int"))
(DFunDef false "maxForwards" () (ELit (LInt 8)))
(DTypeSig false "runsWithin" (TyFun (TyCon "Int") (TyFun (TyCon "OccurrenceWork") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "runsWithin" ((PLit (LInt 0)) PWild PWild) (EVar "True"))
(DFunDef false "runsWithin" ((PVar "fuel") (PVar "work") (PCon "CMethod" (PVar "name") (PVar "ev"))) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" (PVar "key") PWild PWild) () (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "entryArityKey") (EVar "name")) (EVar "key"))) (EFieldAccess (EVar "work") "owEntries")) (arm (PCon "Some" (PVar "body")) () (EApp (EApp (EApp (EVar "bodyRuns") (EVar "fuel")) (EVar "work")) (EVar "body"))) (arm (PCon "None") () (EBinOp "==" (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "entryArityKey") (EVar "name")) (EVar "key"))) (EFieldAccess (EFieldAccess (EVar "work") "owLinked") "ltEntries")) (EApp (EVar "Some") (ELit (LInt 0))))))) (arm (PVar "route") ((GBool (EApp (EVar "isGivenRooted") (EVar "route")))) (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "work") "owOpen") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "bodyRuns") (EVar "fuel")) (EVar "work"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "work") "owMethods"))))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "work") "owLinked") "ltLeast")) (EApp (EVar "Some") (ELit (LInt 0)))))) (arm PWild () (EVar "False"))))
(DFunDef false "runsWithin" ((PVar "fuel") (PVar "work") (PCon "CDict" (PVar "name") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "work") "owBinds")) (arm (PCon "Some" (PVar "body")) () (EApp (EApp (EApp (EVar "bodyRuns") (EVar "fuel")) (EVar "work")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EVar "linkedBindRuns") (EFieldAccess (EVar "work") "owLinked")) (EVar "name")))))
(DFunDef false "runsWithin" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "linkedBindRuns" (TyFun (TyCon "LinkedTables") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "linkedBindRuns" ((PVar "tables") (PVar "name")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "tables") "ltArities")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "tables") "ltDicts"))) (arm (PTuple (PCon "Some" (PVar "arity")) (PCon "Some" (PVar "dicts"))) () (EBinOp "<=" (EVar "arity") (EVar "dicts"))) (arm PWild () (EVar "False"))))
(DTypeSig false "bodyRuns" (TyFun (TyCon "Int") (TyFun (TyCon "OccurrenceWork") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "bodyRuns" (PWild PWild (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild) (PCon "CList" (PList)) (PCon "CStatic" PWild))) (EVar "False"))
(DFunDef false "bodyRuns" ((PVar "fuel") (PVar "work") (PAs "e" (POr (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild)))) (EApp (EApp (EApp (EVar "runsWithin") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "work")) (EVar "e")))
(DFunDef false "bodyRuns" (PWild PWild PWild) (EVar "True"))
(DTypeSig true "isAtomicArg" (TyFun (TyCon "OccurrenceWork") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isAtomicArg" ((PVar "work") (PVar "scope") (PVar "arg")) (ELetGroup ((lgb "go" (clause ((PCon "CVar" PWild PWild)) (EVar "True")) (clause ((PCon "CLit" PWild)) (EVar "True")) (clause ((PCon "CLam" PWild PWild)) (EVar "True")) (clause ((PCon "CStatic" (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PAs "e" (PCon "CMethod" PWild PWild))) (EApp (EVar "not") (EApp (EApp (EVar "occurrenceRuns") (EVar "work")) (EVar "e")))) (clause ((PAs "e" (PCon "CDict" (PVar "name") (PVar "routes")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "scope")) (arm (PCon "Some" (PVar "arity")) () (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "arity")) (EApp (EMethodRef "length") (EVar "routes")))) (arm (PCon "None") () (EApp (EVar "not") (EApp (EApp (EVar "occurrenceRuns") (EVar "work")) (EVar "e")))))) (clause ((PCon "CApp" (PCon "CMethod" (PLit (LString "fromInt")) (PCon "MethodEvidence" PWild PWild (PCon "RKey" (PVar "key") PWild PWild) PWild PWild)) (PList (PCon "CLit" PWild)) PWild)) (EBinOp "==" (EVar "key") (EVar "numFloatWord"))) (clause (PWild) (EVar "False")))) (EApp (EVar "go") (EVar "arg"))))
