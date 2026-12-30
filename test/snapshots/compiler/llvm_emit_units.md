# META
source_lines=165
stages=DESUGAR,MARK
# SOURCE
-- Emitting one module of a program as a unit of its own, and the facts it hands to
-- the units that use it.

import backend.emit_plan.{EmitPlan}
import backend.global_plan.{initialisedModules}
import backend.llvm_emit.{
  runStrictEmission, unprovidedExterns, noteUnprovidedExterns
}
import backend.llvm_emit_impls.{foreignImplKey}
import backend.llvm_emit_input.{EmitInput}
import backend.llvm_emit_setup.{programEmitConfig, buildEmitState}
import backend.llvm_emit_shapes.{fnBinds, valBinds}
import backend.llvm_emit_sigs.{sigLookup}
import backend.llvm_emit_state.{GapMode(..), Emit, toldBinding, unitMode}
import backend.llvm_emit_text.{unitLinkage}
import backend.llvm_emit_types.{LTy(..), FnSig(..), runtimeLTy}
import backend.llvm_emit_unit_facts.{ForeignFn(..), UnitFacts, noUnitFacts}
import backend.llvm_symbols.{SymbolDefect}
import backend.trmc_analysis.{lengthS, bindName}
import frontend.ast.{Lit(..), noDeclLoc}
import ir.core_ir.{
  CExpr(..), CBind(..), CClause(..), CProgram(..), CImplEntry(..),
  CImplBody(..), entryKey, entryMethod
}
import ir.core_locs.{mapEntryLocs}
import ir.unit_rows.{binderlessEntry}
import list.{head}
import support.ordmap.{omInsert, omLookup, omHasKey, omEmpty}
import support.util.{reverseL, contains}
import types.runtime_types.{RuntimeType(..)}

-- What the unit just emitted tells the units after it.
unitFactsOf : Emit -> EmitPlan -> List CBind -> List CImplEntry -> UnitFacts
unitFactsOf e plan groups implEntries =
  let bindings = bindingFactsOf e (toldBinding e.input) groups
  { bindings |
    ufSymbols = !e.exported,
    ufImpls =
      map
        implHead
        (filter
          (ent =>
            not
              (omHasKey
                (foreignImplKey (entryMethod ent) (entryKey ent))
                e.foreignImpls))
          implEntries),
    ufInits = map (row => row.module) (initialisedModules plan.globalInit),
  }

-- What the unit just emitted holds of the bindings it hides: the facts a unit
-- that may name them is lowered against, which is a test sibling of the
-- unit's module and whatever takes a body from the sibling.  The define of a
-- hidden binding has the linkage of any other.
keptFactsOf : Emit -> List CBind -> UnitFacts
keptFactsOf e groups =
  let kept = name => unitMode e.input && not (toldBinding e.input name)
  let bindings = bindingFactsOf e kept groups
  { bindings | ufSymbols = !e.keptSymbols }

-- The facts of the functions and values of [groups] whose names [told] holds.
bindingFactsOf : Emit -> (String -> Bool) -> List CBind -> UnitFacts
bindingFactsOf e told groups = { noUnitFacts |
  ufFunctions =
    fold
      (acc b =>
        let name = bindName b
        omInsert
          name
          ForeignFn {
            ffArity = bindClauseArity b,
            ffSig = foreignSigOf e name,
            ffRaw = omLookup name !e.rawWorkers,
            ffFloatClosure = contains name !e.floatClosureFns,
          }
          acc)
      omEmpty
      (filter
        (b => not (internalBind e (bindName b)) && told (bindName b))
        (fnBinds groups)),
  ufValues =
    fold
      (acc b =>
        let name = bindName b
        let ty = match omLookup name !e.globalsReg
          Some (True, known) => known
          _ => LTInt
        omInsert name (ty, omLookup name e.globalTys) acc)
      omEmpty
      (filter (b => told (bindName b)) (valBinds groups)),
}

-- whether a unit keeps the function [name] to itself (`unitLinkage`)
internalBind : Emit -> String -> Bool
internalBind e name = match e.symbolOrigins
  Some origins => match omLookup name origins.functions
    Some origin => unitLinkage e.input origin == "define internal"
    None => False
  None => False

foreignSigOf : Emit -> String -> FnSig
foreignSigOf e name = match sigLookup e name
  Some sig => sig
  None => FnSig [] (runtimeLTy RTValue)

bindClauseArity : CBind -> Int
bindClauseArity (CBind _ ((CClause pats _) :: _) _ _) = lengthS pats
bindClauseArity (CBind _ [] _ _) = 0

-- An impl entry as the units after its own read it: no body, no binder and no
-- location, so that the text does not change when the lines of its module do.
implHead : CImplEntry -> CImplEntry
implHead (CImplEntry method a b (CImplTagged iface head key sym positions pats _)) =
  unlocatedHead
    (CImplEntry
      method
      a
      b
      (CImplTagged iface head key sym positions pats (CLit (LInt 0))))
implHead (CImplEntry method a b (CImplDefault iface head key sym positions pats _)) =
  unlocatedHead
    (CImplEntry
      method
      a
      b
      (CImplDefault iface head key sym positions pats (CLit (LInt 0))))

unlocatedHead : CImplEntry -> CImplEntry
unlocatedHead entry = mapEntryLocs (_ => noDeclLoc) (binderlessEntry entry)

-- One unit as emitted.
public export data UnitEmitted = UnitEmitted {
  emText : String,
  -- what it tells the units after it
  emTold : UnitFacts,
  -- the facts of the bindings it hides (`keptFactsOf`)
  emKept : UnitFacts,
  -- The symbols of the units before it that its text declares, in name order:
  -- the one way a unit reads a symbol another unit told it of
  -- (`UnitFacts.ufSymbols`).
  emDeclared : List String,
  -- The constructors it read by their type (`Emit.rostersAsked`): every other
  -- constructor fact is read by a constructor the program names.
  emRosters : List String,
}

export
emitUnit : EmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) UnitEmitted
emitUnit input plan (cp@(CProgram groups ctorArs ctorTypes implEntries _ facts)) =
  let found = unprovidedExterns Strict input plan cp
  let cfg = programEmitConfig Strict input plan groups
  let e = buildEmitState cfg input groups ctorArs ctorTypes implEntries facts
  noteUnprovidedExterns e found
  map
    (text => UnitEmitted {
      emText = text,
      emTold = unitFactsOf e plan groups implEntries,
      emKept = keptFactsOf e groups,
      emDeclared = reverseL !e.declaredForeign,
      emRosters = !e.rostersAsked,
    })
    (runStrictEmission e input plan groups implEntries)
# DESUGAR
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "initialisedModules" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "runStrictEmission" false) (mem "unprovidedExterns" false) (mem "noteUnprovidedExterns" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "foreignImplKey" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false))))
(DUse false (UseGroup ("backend" "llvm_emit_setup") ((mem "programEmitConfig" false) (mem "buildEmitState" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "fnBinds" false) (mem "valBinds" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "sigLookup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "GapMode" true) (mem "Emit" false) (mem "toldBinding" false) (mem "unitMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "unitLinkage" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" true) (mem "runtimeLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "ForeignFn" true) (mem "UnitFacts" false) (mem "noUnitFacts" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "SymbolDefect" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false) (mem "bindName" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CBind" true) (mem "CClause" true) (mem "CProgram" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false) (mem "entryMethod" false))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapEntryLocs" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "binderlessEntry" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "contains" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig false "unitFactsOf" (TyFun (TyCon "Emit") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "UnitFacts"))))))
(DFunDef false "unitFactsOf" ((PVar "e") (PVar "plan") (PVar "groups") (PVar "implEntries")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EVar "bindingFactsOf") (EVar "e")) (EApp (EVar "toldBinding") (EFieldAccess (EVar "e") "input"))) (EVar "groups"))) (DoExpr (ERecordUpdate (EVar "bindings") ((fa "ufSymbols" (EUnOp "!" (EFieldAccess (EVar "e") "exported"))) (fa "ufImpls" (EApp (EApp (EVar "map") (EVar "implHead")) (EApp (EApp (EVar "filter") (ELam ((PVar "ent")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "foreignImplKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent")))) (EFieldAccess (EVar "e") "foreignImpls"))))) (EVar "implEntries")))) (fa "ufInits" (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit")))))))))
(DTypeSig false "keptFactsOf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "UnitFacts"))))
(DFunDef false "keptFactsOf" ((PVar "e") (PVar "groups")) (EBlock (DoLet false false (PVar "kept") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")) (EApp (EVar "not") (EApp (EApp (EVar "toldBinding") (EFieldAccess (EVar "e") "input")) (EVar "name")))))) (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EVar "bindingFactsOf") (EVar "e")) (EVar "kept")) (EVar "groups"))) (DoExpr (ERecordUpdate (EVar "bindings") ((fa "ufSymbols" (EUnOp "!" (EFieldAccess (EVar "e") "keptSymbols"))))))))
(DTypeSig false "bindingFactsOf" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "UnitFacts")))))
(DFunDef false "bindingFactsOf" ((PVar "e") (PVar "told") (PVar "groups")) (ERecordUpdate (EVar "noUnitFacts") ((fa "ufFunctions" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ERecordCreate "ForeignFn" ((fa "ffArity" (EApp (EVar "bindClauseArity") (EVar "b"))) (fa "ffSig" (EApp (EApp (EVar "foreignSigOf") (EVar "e")) (EVar "name"))) (fa "ffRaw" (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers")))) (fa "ffFloatClosure" (EApp (EApp (EVar "contains") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "floatClosureFns"))))))) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "internalBind") (EVar "e")) (EApp (EVar "bindName") (EVar "b")))) (EApp (EVar "told") (EApp (EVar "bindName") (EVar "b")))))) (EApp (EVar "fnBinds") (EVar "groups"))))) (fa "ufValues" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "b"))) (DoLet false false (PVar "ty") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "globalsReg"))) (arm (PCon "Some" (PTuple (PCon "True") (PVar "known"))) () (EVar "known")) (arm PWild () (EVar "LTInt")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "ty") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "e") "globalTys")))) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EApp (EVar "told") (EApp (EVar "bindName") (EVar "b"))))) (EApp (EVar "valBinds") (EVar "groups"))))))))
(DTypeSig false "internalBind" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "internalBind" ((PVar "e") (PVar "name")) (EMatch (EFieldAccess (EVar "e") "symbolOrigins") (arm (PCon "Some" (PVar "origins")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "origins") "functions")) (arm (PCon "Some" (PVar "origin")) () (EBinOp "==" (EApp (EApp (EVar "unitLinkage") (EFieldAccess (EVar "e") "input")) (EVar "origin")) (ELit (LString "define internal")))) (arm (PCon "None") () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "foreignSigOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "FnSig"))))
(DFunDef false "foreignSigOf" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PVar "sig")) () (EVar "sig")) (arm (PCon "None") () (EApp (EApp (EVar "FnSig") (EListLit)) (EApp (EVar "runtimeLTy") (EVar "RTValue"))))))
(DTypeSig false "bindClauseArity" (TyFun (TyCon "CBind") (TyCon "Int")))
(DFunDef false "bindClauseArity" ((PCon "CBind" PWild (PCons (PCon "CClause" (PVar "pats") PWild) PWild) PWild PWild)) (EApp (EVar "lengthS") (EVar "pats")))
(DFunDef false "bindClauseArity" ((PCon "CBind" PWild (PList) PWild PWild)) (ELit (LInt 0)))
(DTypeSig false "implHead" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "implHead" ((PCon "CImplEntry" (PVar "method") (PVar "a") (PVar "b") (PCon "CImplTagged" (PVar "iface") (PVar "head") (PVar "key") (PVar "sym") (PVar "positions") (PVar "pats") PWild))) (EApp (EVar "unlocatedHead") (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "method")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "iface")) (EVar "head")) (EVar "key")) (EVar "sym")) (EVar "positions")) (EVar "pats")) (EApp (EVar "CLit") (EApp (EVar "LInt") (ELit (LInt 0))))))))
(DFunDef false "implHead" ((PCon "CImplEntry" (PVar "method") (PVar "a") (PVar "b") (PCon "CImplDefault" (PVar "iface") (PVar "head") (PVar "key") (PVar "sym") (PVar "positions") (PVar "pats") PWild))) (EApp (EVar "unlocatedHead") (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "method")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "iface")) (EVar "head")) (EVar "key")) (EVar "sym")) (EVar "positions")) (EVar "pats")) (EApp (EVar "CLit") (EApp (EVar "LInt") (ELit (LInt 0))))))))
(DTypeSig false "unlocatedHead" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "unlocatedHead" ((PVar "entry")) (EApp (EApp (EVar "mapEntryLocs") (ELam (PWild) (EVar "noDeclLoc"))) (EApp (EVar "binderlessEntry") (EVar "entry"))))
(DData Public "UnitEmitted" () ((variant "UnitEmitted" (ConNamed (field "emText" (TyCon "String")) (field "emTold" (TyCon "UnitFacts")) (field "emKept" (TyCon "UnitFacts")) (field "emDeclared" (TyApp (TyCon "List") (TyCon "String"))) (field "emRosters" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "emitUnit" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "UnitEmitted"))))))
(DFunDef false "emitUnit" ((PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "unprovidedExterns") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoLet false false (PVar "cfg") (EApp (EApp (EApp (EApp (EVar "programEmitConfig") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "groups"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitState") (EVar "cfg")) (EVar "input")) (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EVar "facts"))) (DoExpr (EApp (EApp (EVar "noteUnprovidedExterns") (EVar "e")) (EVar "found"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "text")) (ERecordCreate "UnitEmitted" ((fa "emText" (EVar "text")) (fa "emTold" (EApp (EApp (EApp (EApp (EVar "unitFactsOf") (EVar "e")) (EVar "plan")) (EVar "groups")) (EVar "implEntries"))) (fa "emKept" (EApp (EApp (EVar "keptFactsOf") (EVar "e")) (EVar "groups"))) (fa "emDeclared" (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "declaredForeign")))) (fa "emRosters" (EUnOp "!" (EFieldAccess (EVar "e") "rostersAsked"))))))) (EApp (EApp (EApp (EApp (EApp (EVar "runStrictEmission") (EVar "e")) (EVar "input")) (EVar "plan")) (EVar "groups")) (EVar "implEntries"))))))
# MARK
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "initialisedModules" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "runStrictEmission" false) (mem "unprovidedExterns" false) (mem "noteUnprovidedExterns" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "foreignImplKey" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false))))
(DUse false (UseGroup ("backend" "llvm_emit_setup") ((mem "programEmitConfig" false) (mem "buildEmitState" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "fnBinds" false) (mem "valBinds" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "sigLookup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "GapMode" true) (mem "Emit" false) (mem "toldBinding" false) (mem "unitMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "unitLinkage" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" true) (mem "runtimeLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "ForeignFn" true) (mem "UnitFacts" false) (mem "noUnitFacts" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "SymbolDefect" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false) (mem "bindName" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CBind" true) (mem "CClause" true) (mem "CProgram" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false) (mem "entryMethod" false))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapEntryLocs" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "binderlessEntry" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "contains" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig false "unitFactsOf" (TyFun (TyCon "Emit") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "UnitFacts"))))))
(DFunDef false "unitFactsOf" ((PVar "e") (PVar "plan") (PVar "groups") (PVar "implEntries")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EVar "bindingFactsOf") (EVar "e")) (EApp (EVar "toldBinding") (EFieldAccess (EVar "e") "input"))) (EVar "groups"))) (DoExpr (ERecordUpdate (EVar "bindings") ((fa "ufSymbols" (EUnOp "!" (EFieldAccess (EVar "e") "exported"))) (fa "ufImpls" (EApp (EApp (EMethodRef "map") (EVar "implHead")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "ent")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "foreignImplKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent")))) (EFieldAccess (EVar "e") "foreignImpls"))))) (EVar "implEntries")))) (fa "ufInits" (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit")))))))))
(DTypeSig false "keptFactsOf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "UnitFacts"))))
(DFunDef false "keptFactsOf" ((PVar "e") (PVar "groups")) (EBlock (DoLet false false (PVar "kept") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")) (EApp (EVar "not") (EApp (EApp (EVar "toldBinding") (EFieldAccess (EVar "e") "input")) (EVar "name")))))) (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EVar "bindingFactsOf") (EVar "e")) (EVar "kept")) (EVar "groups"))) (DoExpr (ERecordUpdate (EVar "bindings") ((fa "ufSymbols" (EUnOp "!" (EFieldAccess (EVar "e") "keptSymbols"))))))))
(DTypeSig false "bindingFactsOf" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "UnitFacts")))))
(DFunDef false "bindingFactsOf" ((PVar "e") (PVar "told") (PVar "groups")) (ERecordUpdate (EVar "noUnitFacts") ((fa "ufFunctions" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ERecordCreate "ForeignFn" ((fa "ffArity" (EApp (EVar "bindClauseArity") (EVar "b"))) (fa "ffSig" (EApp (EApp (EVar "foreignSigOf") (EVar "e")) (EVar "name"))) (fa "ffRaw" (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "rawWorkers")))) (fa "ffFloatClosure" (EApp (EApp (EVar "contains") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "floatClosureFns"))))))) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "internalBind") (EVar "e")) (EApp (EVar "bindName") (EVar "b")))) (EApp (EVar "told") (EApp (EVar "bindName") (EVar "b")))))) (EApp (EVar "fnBinds") (EVar "groups"))))) (fa "ufValues" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "b"))) (DoLet false false (PVar "ty") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "globalsReg"))) (arm (PCon "Some" (PTuple (PCon "True") (PVar "known"))) () (EVar "known")) (arm PWild () (EVar "LTInt")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "ty") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "e") "globalTys")))) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EApp (EVar "told") (EApp (EVar "bindName") (EVar "b"))))) (EApp (EVar "valBinds") (EVar "groups"))))))))
(DTypeSig false "internalBind" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "internalBind" ((PVar "e") (PVar "name")) (EMatch (EFieldAccess (EVar "e") "symbolOrigins") (arm (PCon "Some" (PVar "origins")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "origins") "functions")) (arm (PCon "Some" (PVar "origin")) () (EBinOp "==" (EApp (EApp (EVar "unitLinkage") (EFieldAccess (EVar "e") "input")) (EVar "origin")) (ELit (LString "define internal")))) (arm (PCon "None") () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "foreignSigOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "FnSig"))))
(DFunDef false "foreignSigOf" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PVar "sig")) () (EVar "sig")) (arm (PCon "None") () (EApp (EApp (EVar "FnSig") (EListLit)) (EApp (EVar "runtimeLTy") (EVar "RTValue"))))))
(DTypeSig false "bindClauseArity" (TyFun (TyCon "CBind") (TyCon "Int")))
(DFunDef false "bindClauseArity" ((PCon "CBind" PWild (PCons (PCon "CClause" (PVar "pats") PWild) PWild) PWild PWild)) (EApp (EVar "lengthS") (EVar "pats")))
(DFunDef false "bindClauseArity" ((PCon "CBind" PWild (PList) PWild PWild)) (ELit (LInt 0)))
(DTypeSig false "implHead" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "implHead" ((PCon "CImplEntry" (PVar "method") (PVar "a") (PVar "b") (PCon "CImplTagged" (PVar "iface") (PVar "head") (PVar "key") (PVar "sym") (PVar "positions") (PVar "pats") PWild))) (EApp (EVar "unlocatedHead") (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "method")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "iface")) (EVar "head")) (EVar "key")) (EVar "sym")) (EVar "positions")) (EVar "pats")) (EApp (EVar "CLit") (EApp (EVar "LInt") (ELit (LInt 0))))))))
(DFunDef false "implHead" ((PCon "CImplEntry" (PVar "method") (PVar "a") (PVar "b") (PCon "CImplDefault" (PVar "iface") (PVar "head") (PVar "key") (PVar "sym") (PVar "positions") (PVar "pats") PWild))) (EApp (EVar "unlocatedHead") (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "method")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "iface")) (EVar "head")) (EVar "key")) (EVar "sym")) (EVar "positions")) (EVar "pats")) (EApp (EVar "CLit") (EApp (EVar "LInt") (ELit (LInt 0))))))))
(DTypeSig false "unlocatedHead" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "unlocatedHead" ((PVar "entry")) (EApp (EApp (EVar "mapEntryLocs") (ELam (PWild) (EVar "noDeclLoc"))) (EApp (EVar "binderlessEntry") (EVar "entry"))))
(DData Public "UnitEmitted" () ((variant "UnitEmitted" (ConNamed (field "emText" (TyCon "String")) (field "emTold" (TyCon "UnitFacts")) (field "emKept" (TyCon "UnitFacts")) (field "emDeclared" (TyApp (TyCon "List") (TyCon "String"))) (field "emRosters" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "emitUnit" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "UnitEmitted"))))))
(DFunDef false "emitUnit" ((PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "unprovidedExterns") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoLet false false (PVar "cfg") (EApp (EApp (EApp (EApp (EVar "programEmitConfig") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "groups"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitState") (EVar "cfg")) (EVar "input")) (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EVar "facts"))) (DoExpr (EApp (EApp (EVar "noteUnprovidedExterns") (EVar "e")) (EVar "found"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (ERecordCreate "UnitEmitted" ((fa "emText" (EVar "text")) (fa "emTold" (EApp (EApp (EApp (EApp (EVar "unitFactsOf") (EVar "e")) (EVar "plan")) (EVar "groups")) (EVar "implEntries"))) (fa "emKept" (EApp (EApp (EVar "keptFactsOf") (EVar "e")) (EVar "groups"))) (fa "emDeclared" (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "declaredForeign")))) (fa "emRosters" (EUnOp "!" (EFieldAccess (EVar "e") "rostersAsked"))))))) (EApp (EApp (EApp (EApp (EApp (EVar "runStrictEmission") (EVar "e")) (EVar "input")) (EVar "plan")) (EVar "groups")) (EVar "implEntries"))))))
