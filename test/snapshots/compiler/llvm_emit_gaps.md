# META
source_lines=102
stages=DESUGAR,MARK
# SOURCE
-- The gap census: which constructs of a program the LLVM emitter does not support.

import backend.emit_plan.{EmitPlan}
import backend.llvm_emit.{unprovidedExterns, noteUnprovidedExterns}
import backend.llvm_emit_expr.{emitExpr}
import backend.llvm_emit_ffi.{emitFfiDeclares}
import backend.llvm_emit_fns.{emitFn}
import backend.llvm_emit_globals.{initGlobalsRegReady, emitGlobalDecls}
import backend.llvm_emit_impl_groups.{emitGroup}
import backend.llvm_emit_impls.{groupTag, groupMethodOf, implGroupOrigin}
import backend.llvm_emit_input.{EmitInput}
import backend.llvm_emit_main.{emitPreamble}
import backend.llvm_emit_setup.{EmitStateConfig(..), buildEmitState}
import backend.llvm_emit_shapes.{fnBinds, valBinds}
import backend.llvm_emit_sites.{siteTrapDeclares, siteFileTable}
import backend.llvm_emit_state.{GapMode(..), setGapBind, gapU, Emit, ImplGroup}
import backend.llvm_emit_text.{setSymOrigin, symbolDefectsL}
import backend.llvm_emit_types.{LTy}
import backend.llvm_symbols.{SymbolDefect}
import backend.llvm_text_coverage.{CoveragePolicy(..), finishCheckedText}
import backend.runtime_layout.{abiVersion}
import ir.core_ir.{CBind(..), CClause(..), CProgram(..), CImplEntry}
import support.ordmap.{OrdMap, omInsert, omEmpty}
import support.util.{reverseL, joinNl}

-- Every construct of a program the emitter has no lowering for, as
-- "<binding>\t<reason>" lines: the program is emitted in `Record` mode, without its
-- `main`, and its text is discarded.
export
emitProgramGaps : EmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) (List String)
emitProgramGaps input plan (cp@(CProgram groups ctorArs ctorTypes implEntries _ facts)) =
  -- Without dispatch groups every member is emitted, and counted, on its own.
  let cfg = EmitStateConfig {
    counter0 = 0,
    globalsReg0 = initGlobalsRegReady (valBinds groups),
    gapMode = Record,
    trmc = plan.trmc,
    methodResults = plan.methodResults,
    constructorFacts = plan.constructorFacts,
    identity = plan.identity,
    externRequirements = plan.externRequirements,
    dispGroups = None,
    implGroups = plan.implGroups,
    methodTables = plan.methodTables,
  }
  let found = unprovidedExterns Record input plan cp
  let e = buildEmitState cfg input groups ctorArs ctorTypes implEntries facts
  noteUnprovidedExterns e found
  emitPreamble e
  emitFfiDeclares e
  emitGlobalDecls e (valBinds groups)
  emitFnsGaps e (fnBinds groups)
  emitImplsGaps e implEntries
  emitTopBindsGaps e omEmpty (valBinds groups)
  match symbolDefectsL e False
    [] =>
      map
        (_ => reverseL !e.gapLog)
        (finishCheckedText
          (RecordedGaps !e.excusedCalls)
          !e.symbols
          !e.coverage
          (joinNl
            (["; mdk-abi-version \{intToString abiVersion}"]
              ++ siteTrapDeclares e
              ++ (reverseL !e.buf ++ reverseL !e.lams)
              ++ siteFileTable e)))
    defects => Err defects

emitFnsGaps : Emit -> List CBind -> Unit
emitFnsGaps _ [] = ()
emitFnsGaps e ((CBind name cs site bid) :: rest) =
  setGapBind e ("fn " ++ name)
  setSymOrigin e name site
  emitFn e (CBind name cs site bid)
  emitFnsGaps e rest

emitImplsGaps : Emit -> List CImplEntry -> Unit
emitImplsGaps e _ = emitGroupsGaps e !e.implGroups

emitGroupsGaps : Emit -> List ImplGroup -> Unit
emitGroupsGaps _ [] = ()
emitGroupsGaps e (g :: rest) =
  setGapBind e "impl \{groupMethodOf g}@\{groupTag g}"
  e.symOrigin := implGroupOrigin g
  emitGroup e g
  emitGroupsGaps e rest

emitTopBindsGaps : Emit -> OrdMap (String, LTy) -> List CBind -> Unit
emitTopBindsGaps _ _ [] = ()
emitTopBindsGaps e env ((CBind name [CClause [] body] site _) :: rest) =
  setGapBind e ("val " ++ name)
  setSymOrigin e name site
  let (v, ty) = emitExpr e env body
  emitTopBindsGaps e (omInsert name (v, ty) env) rest
emitTopBindsGaps e env ((CBind name _ _ _) :: rest) =
  setGapBind e ("val " ++ name)
  gapU e "non-nullary / multi-clause value binding"
  emitTopBindsGaps e env rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "unprovidedExterns" false) (mem "noteUnprovidedExterns" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitExpr" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ffi") ((mem "emitFfiDeclares" false))))
(DUse false (UseGroup ("backend" "llvm_emit_fns") ((mem "emitFn" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "initGlobalsRegReady" false) (mem "emitGlobalDecls" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impl_groups") ((mem "emitGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "groupTag" false) (mem "groupMethodOf" false) (mem "implGroupOrigin" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false))))
(DUse false (UseGroup ("backend" "llvm_emit_main") ((mem "emitPreamble" false))))
(DUse false (UseGroup ("backend" "llvm_emit_setup") ((mem "EmitStateConfig" true) (mem "buildEmitState" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "fnBinds" false) (mem "valBinds" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "siteTrapDeclares" false) (mem "siteFileTable" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "GapMode" true) (mem "setGapBind" false) (mem "gapU" false) (mem "Emit" false) (mem "ImplGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "setSymOrigin" false) (mem "symbolDefectsL" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "SymbolDefect" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CoveragePolicy" true) (mem "finishCheckedText" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CProgram" true) (mem "CImplEntry" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinNl" false))))
(DTypeSig true "emitProgramGaps" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitProgramGaps" ((PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "cfg") (ERecordCreate "EmitStateConfig" ((fa "counter0" (ELit (LInt 0))) (fa "globalsReg0" (EApp (EVar "initGlobalsRegReady") (EApp (EVar "valBinds") (EVar "groups")))) (fa "gapMode" (EVar "Record")) (fa "trmc" (EFieldAccess (EVar "plan") "trmc")) (fa "methodResults" (EFieldAccess (EVar "plan") "methodResults")) (fa "constructorFacts" (EFieldAccess (EVar "plan") "constructorFacts")) (fa "identity" (EFieldAccess (EVar "plan") "identity")) (fa "externRequirements" (EFieldAccess (EVar "plan") "externRequirements")) (fa "dispGroups" (EVar "None")) (fa "implGroups" (EFieldAccess (EVar "plan") "implGroups")) (fa "methodTables" (EFieldAccess (EVar "plan") "methodTables"))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "unprovidedExterns") (EVar "Record")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitState") (EVar "cfg")) (EVar "input")) (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EVar "facts"))) (DoExpr (EApp (EApp (EVar "noteUnprovidedExterns") (EVar "e")) (EVar "found"))) (DoExpr (EApp (EVar "emitPreamble") (EVar "e"))) (DoExpr (EApp (EVar "emitFfiDeclares") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emitGlobalDecls") (EVar "e")) (EApp (EVar "valBinds") (EVar "groups")))) (DoExpr (EApp (EApp (EVar "emitFnsGaps") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups")))) (DoExpr (EApp (EApp (EVar "emitImplsGaps") (EVar "e")) (EVar "implEntries"))) (DoExpr (EApp (EApp (EApp (EVar "emitTopBindsGaps") (EVar "e")) (EVar "omEmpty")) (EApp (EVar "valBinds") (EVar "groups")))) (DoExpr (EMatch (EApp (EApp (EVar "symbolDefectsL") (EVar "e")) (EVar "False")) (arm (PList) () (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "gapLog"))))) (EApp (EApp (EApp (EApp (EVar "finishCheckedText") (EApp (EVar "RecordedGaps") (EUnOp "!" (EFieldAccess (EVar "e") "excusedCalls")))) (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))) (EUnOp "!" (EFieldAccess (EVar "e") "coverage"))) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-abi-version ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "")))) (EApp (EVar "siteTrapDeclares") (EVar "e"))) (EBinOp "++" (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "buf"))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "lams"))))) (EApp (EVar "siteFileTable") (EVar "e"))))))) (arm (PVar "defects") () (EApp (EVar "Err") (EVar "defects")))))))
(DTypeSig false "emitFnsGaps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit"))))
(DFunDef false "emitFnsGaps" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitFnsGaps" ((PVar "e") (PCons (PCon "CBind" (PVar "name") (PVar "cs") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setGapBind") (EVar "e")) (EBinOp "++" (ELit (LString "fn ")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EVar "name")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "emitFn") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "cs")) (EVar "site")) (EVar "bid")))) (DoExpr (EApp (EApp (EVar "emitFnsGaps") (EVar "e")) (EVar "rest")))))
(DTypeSig false "emitImplsGaps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "Unit"))))
(DFunDef false "emitImplsGaps" ((PVar "e") PWild) (EApp (EApp (EVar "emitGroupsGaps") (EVar "e")) (EUnOp "!" (EFieldAccess (EVar "e") "implGroups"))))
(DTypeSig false "emitGroupsGaps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyCon "Unit"))))
(DFunDef false "emitGroupsGaps" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitGroupsGaps" ((PVar "e") (PCons (PVar "g") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setGapBind") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EApp (EVar "groupMethodOf") (EVar "g")))) (ELit (LString "@"))) (EApp (EVar "$core.display") (EApp (EVar "groupTag") (EVar "g")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symOrigin")) (EApp (EVar "implGroupOrigin") (EVar "g")))) (DoExpr (EApp (EApp (EVar "emitGroup") (EVar "e")) (EVar "g"))) (DoExpr (EApp (EApp (EVar "emitGroupsGaps") (EVar "e")) (EVar "rest")))))
(DTypeSig false "emitTopBindsGaps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "emitTopBindsGaps" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "emitTopBindsGaps" ((PVar "e") (PVar "env") (PCons (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) (PVar "site") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setGapBind") (EVar "e")) (EBinOp "++" (ELit (LString "val ")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EVar "name")) (EVar "site"))) (DoLet false false (PTuple (PVar "v") (PVar "ty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "emitTopBindsGaps") (EVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "v") (EVar "ty"))) (EVar "env"))) (EVar "rest")))))
(DFunDef false "emitTopBindsGaps" ((PVar "e") (PVar "env") (PCons (PCon "CBind" (PVar "name") PWild PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setGapBind") (EVar "e")) (EBinOp "++" (ELit (LString "val ")) (EVar "name")))) (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "non-nullary / multi-clause value binding")))) (DoExpr (EApp (EApp (EApp (EVar "emitTopBindsGaps") (EVar "e")) (EVar "env")) (EVar "rest")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "unprovidedExterns" false) (mem "noteUnprovidedExterns" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitExpr" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ffi") ((mem "emitFfiDeclares" false))))
(DUse false (UseGroup ("backend" "llvm_emit_fns") ((mem "emitFn" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "initGlobalsRegReady" false) (mem "emitGlobalDecls" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impl_groups") ((mem "emitGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "groupTag" false) (mem "groupMethodOf" false) (mem "implGroupOrigin" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false))))
(DUse false (UseGroup ("backend" "llvm_emit_main") ((mem "emitPreamble" false))))
(DUse false (UseGroup ("backend" "llvm_emit_setup") ((mem "EmitStateConfig" true) (mem "buildEmitState" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "fnBinds" false) (mem "valBinds" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "siteTrapDeclares" false) (mem "siteFileTable" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "GapMode" true) (mem "setGapBind" false) (mem "gapU" false) (mem "Emit" false) (mem "ImplGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "setSymOrigin" false) (mem "symbolDefectsL" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "SymbolDefect" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CoveragePolicy" true) (mem "finishCheckedText" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CProgram" true) (mem "CImplEntry" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinNl" false))))
(DTypeSig true "emitProgramGaps" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitProgramGaps" ((PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "cfg") (ERecordCreate "EmitStateConfig" ((fa "counter0" (ELit (LInt 0))) (fa "globalsReg0" (EApp (EVar "initGlobalsRegReady") (EApp (EVar "valBinds") (EVar "groups")))) (fa "gapMode" (EVar "Record")) (fa "trmc" (EFieldAccess (EVar "plan") "trmc")) (fa "methodResults" (EFieldAccess (EVar "plan") "methodResults")) (fa "constructorFacts" (EFieldAccess (EVar "plan") "constructorFacts")) (fa "identity" (EFieldAccess (EVar "plan") "identity")) (fa "externRequirements" (EFieldAccess (EVar "plan") "externRequirements")) (fa "dispGroups" (EVar "None")) (fa "implGroups" (EFieldAccess (EVar "plan") "implGroups")) (fa "methodTables" (EFieldAccess (EVar "plan") "methodTables"))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "unprovidedExterns") (EVar "Record")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitState") (EVar "cfg")) (EVar "input")) (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EVar "facts"))) (DoExpr (EApp (EApp (EVar "noteUnprovidedExterns") (EVar "e")) (EVar "found"))) (DoExpr (EApp (EVar "emitPreamble") (EVar "e"))) (DoExpr (EApp (EVar "emitFfiDeclares") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emitGlobalDecls") (EVar "e")) (EApp (EVar "valBinds") (EVar "groups")))) (DoExpr (EApp (EApp (EVar "emitFnsGaps") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups")))) (DoExpr (EApp (EApp (EVar "emitImplsGaps") (EVar "e")) (EVar "implEntries"))) (DoExpr (EApp (EApp (EApp (EVar "emitTopBindsGaps") (EVar "e")) (EVar "omEmpty")) (EApp (EVar "valBinds") (EVar "groups")))) (DoExpr (EMatch (EApp (EApp (EVar "symbolDefectsL") (EVar "e")) (EVar "False")) (arm (PList) () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "gapLog"))))) (EApp (EApp (EApp (EApp (EVar "finishCheckedText") (EApp (EVar "RecordedGaps") (EUnOp "!" (EFieldAccess (EVar "e") "excusedCalls")))) (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))) (EUnOp "!" (EFieldAccess (EVar "e") "coverage"))) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-abi-version ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "")))) (EApp (EVar "siteTrapDeclares") (EVar "e"))) (EBinOp "++" (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "buf"))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "lams"))))) (EApp (EVar "siteFileTable") (EVar "e"))))))) (arm (PVar "defects") () (EApp (EVar "Err") (EVar "defects")))))))
(DTypeSig false "emitFnsGaps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit"))))
(DFunDef false "emitFnsGaps" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitFnsGaps" ((PVar "e") (PCons (PCon "CBind" (PVar "name") (PVar "cs") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setGapBind") (EVar "e")) (EBinOp "++" (ELit (LString "fn ")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EVar "name")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "emitFn") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "cs")) (EVar "site")) (EVar "bid")))) (DoExpr (EApp (EApp (EVar "emitFnsGaps") (EVar "e")) (EVar "rest")))))
(DTypeSig false "emitImplsGaps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "Unit"))))
(DFunDef false "emitImplsGaps" ((PVar "e") PWild) (EApp (EApp (EVar "emitGroupsGaps") (EVar "e")) (EUnOp "!" (EFieldAccess (EVar "e") "implGroups"))))
(DTypeSig false "emitGroupsGaps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyCon "Unit"))))
(DFunDef false "emitGroupsGaps" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitGroupsGaps" ((PVar "e") (PCons (PVar "g") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setGapBind") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EApp (EVar "groupMethodOf") (EVar "g")))) (ELit (LString "@"))) (EApp (EVar "$core.display") (EApp (EVar "groupTag") (EVar "g")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symOrigin")) (EApp (EVar "implGroupOrigin") (EVar "g")))) (DoExpr (EApp (EApp (EVar "emitGroup") (EVar "e")) (EVar "g"))) (DoExpr (EApp (EApp (EVar "emitGroupsGaps") (EVar "e")) (EVar "rest")))))
(DTypeSig false "emitTopBindsGaps" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "emitTopBindsGaps" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "emitTopBindsGaps" ((PVar "e") (PVar "env") (PCons (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) (PVar "site") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setGapBind") (EVar "e")) (EBinOp "++" (ELit (LString "val ")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EVar "name")) (EVar "site"))) (DoLet false false (PTuple (PVar "v") (PVar "ty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "emitTopBindsGaps") (EVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "v") (EVar "ty"))) (EVar "env"))) (EVar "rest")))))
(DFunDef false "emitTopBindsGaps" ((PVar "e") (PVar "env") (PCons (PCon "CBind" (PVar "name") PWild PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setGapBind") (EVar "e")) (EBinOp "++" (ELit (LString "val ")) (EVar "name")))) (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "non-nullary / multi-clause value binding")))) (DoExpr (EApp (EApp (EApp (EVar "emitTopBindsGaps") (EVar "e")) (EVar "env")) (EVar "rest")))))
