# META
source_lines=268
stages=DESUGAR,MARK
# SOURCE
-- The state of one emission: what its plan demands and what its bodies have made so
-- far.  Every cell is a field of a `WasmEmit` made fresh for the emission.

import backend.package_identity.{IdentityPlan(..)}
import backend.wasm_demand_plan.{WasmDemandPlan, hasWasmHelper}
import backend.wasm_source_demand.{WasmDemand(..)}
import backend.wasm_closures as WC
import backend.trmc_analysis.{DispGroup(..)}
import ir.extern_types.{ExternDeclFact(..)}
import backend.extern_catalog.{WasmUse(..)}
import support.ordmap.{OrdMap, omEmpty}
import support.util.{reverseL}
import backend.emit_plan.{EmitPlan(..)}
import backend.wasm_symbols.{
  SymbolDefect, SymbolRegistry, WasmSymbol(..), emptyRegistry
}
import backend.wasm_text_coverage.{CallCoverage, emptyCoverage}

-- Per-emission gap lifecycle. Strict is the normal public path; record mode
-- continues with placeholders while preserving first-observed event order.
public export data WGapMode = WGapStrict | WGapRecord

-- a hoisted immutable global: its name, its reference type and its constant
-- initializer
public export data ConstCell = ConstCell {
  global : String,
  ty : String,
  init : String,
}

public export data WasmEmit = WasmEmit {
  physical : Option WasmDemandPlan,
  externFacts : OrdMap ExternDeclFact,
  gapMode : WGapMode,
  gapLog : Ref (List String),
  stringSegments : Ref (List (Int, List Int)),
  nextStringSegmentId : Ref Int,
  -- the segment of each distinct literal payload, keyed by `strSegKey` (an OrdMap,
  -- so a lookup is O(log n)).  `freshStrSeg` consults it before allocating.
  strSegIds : Ref (OrdMap Int),
  nextLambdaId : Ref Int,
  liftedDefinitions : Ref (List (List String)),
  liftedDefinitionNames : Ref (OrdMap Unit),
  -- The constant cells (`wasm_emit_constants.mdk`): the global of each initializer's
  -- text, and the cells in the order they were made.
  constClosIdx : Ref (OrdMap String),
  constClosCells : Ref (List ConstCell),
  nextConstClosId : Ref Int,
  -- the closures this emission made and applied, which the closure runtime serves
  closureUse : Ref WC.ClosureUse,
  -- True while a `CStatic` root is being emitted, so a string literal takes the
  -- constant `array.new_fixed` spelling (`array.new_data` is not a constant expression).
  inStatic : Ref Bool,
  -- the module's physical identities so far and the defects found against them,
  -- latest first (backend/wasm_symbols.mdk).  `closureChecked` is False for the
  -- gap census, which writes no module: there a use need not find its identity.
  -- `completionChecked` is False for the input-isolation harness
  -- (`emitProgramUnchecked`): its mismatched inputs can plan a call whose helper
  -- the plan leaves out, and its module is never assembled, so only the uses
  -- still waiting once it is complete go unjudged.
  symbols : Ref SymbolRegistry,
  symbolDefects : Ref (List SymbolDefect),
  callCoverage : Ref CallCoverage,
  gapSymbols : Ref (List WasmSymbol),
  closureChecked : Bool,
  completionChecked : Bool,
  trapImportNeeded : Ref Bool,
  trapIntNeeded : Ref Bool,
  identity : Option IdentityPlan,
  siteRtUsed : Ref Bool,
  siteNonexhUsed : Ref Bool,
  -- coded trap texts: one `$trapmsg_K` helper per DISTINCT text, numbered in
  -- first-use order.  `trapMsgIds` maps a text to its number (an OrdMap, so a
  -- lookup is O(log n)); `trapMsgFns` holds the helper definitions latest-first.
  -- See `trapMsgCall`.
  trapMsgIds : Ref (OrdMap Int),
  trapMsgFns : Ref (List String),
  -- the checked `Int` operators and `Int` shifts this emission called, by helper
  -- name (`add`, `left`, ...), for `intRuntimeLines` (wasm_preamble_ints.mdk).
  intRtUsed : Ref (List String),
  useEPut : Ref Bool,
  useDivGuard : Ref Bool,
  useRng : Ref Bool,
  useHash : Ref Bool,
  useFloatHash : Ref Bool,
  useFloatRng : Ref Bool,
  useFileBytes : Ref Bool,
  useStrCodec : Ref Bool,
  useByteBlock : Ref Bool,
  useValueCmp : Ref Bool,
  useCharFromCode : Ref Bool,
  useCharClass : Ref Bool,
  -- ── lifted from module-level ambient cells (X-W.H) ─────────────────────
  -- PROGRAM-lifetime: the representation / runtime demand the plan's
  -- `wasmDemand` seeds (`seedDemandW`), plus the tuple arities and the
  -- statically-Float top-level globals.  Body emission may turn more on; the
  -- type / import / runtime sections read them.
  useStr : Ref Bool,
  useList : Ref Bool,
  useArray : Ref Bool,
  useRefBox : Ref Bool,
  useStrLeaf : Ref Bool,
  useFloat : Ref Bool,
  useU64 : Ref Bool,
  useI64 : Ref Bool,
  useStrSearch : Ref Bool,
  useValueAdd : Ref Bool,
  useValueSub : Ref Bool,
  useValueMul : Ref Bool,
  useValueDiv : Ref Bool,
  useValueMod : Ref Bool,
  useValueCmpNum : Ref Bool,
  useStrToInt : Ref Bool,
  useStrReverse : Ref Bool,
  useStrJoin : Ref Bool,
  tupleArities : Ref (List Int),
  wDispGroups : Ref (List DispGroup),
}

export
freshWasmEmit : WGapMode -> WasmEmit
freshWasmEmit mode = WasmEmit {
  physical = None,
  externFacts = omEmpty,
  gapMode = mode,
  gapLog = Ref [],
  stringSegments = Ref [],
  nextStringSegmentId = Ref 0,
  strSegIds = Ref omEmpty,
  nextLambdaId = Ref 0,
  liftedDefinitions = Ref [],
  liftedDefinitionNames = Ref omEmpty,
  constClosIdx = Ref omEmpty,
  constClosCells = Ref [],
  closureUse = Ref WC.noClosureUse,
  nextConstClosId = Ref 0,
  inStatic = Ref False,
  symbols = Ref emptyRegistry,
  symbolDefects = Ref [],
  callCoverage = Ref emptyCoverage,
  gapSymbols = Ref [],
  closureChecked = True,
  completionChecked = True,
  trapImportNeeded = Ref False,
  trapIntNeeded = Ref False,
  identity = None,
  siteRtUsed = Ref False,
  siteNonexhUsed = Ref False,
  trapMsgIds = Ref omEmpty,
  trapMsgFns = Ref [],
  intRtUsed = Ref [],
  useEPut = Ref False,
  useDivGuard = Ref False,
  useRng = Ref False,
  useHash = Ref False,
  useFloatHash = Ref False,
  useFloatRng = Ref False,
  useFileBytes = Ref False,
  useStrCodec = Ref False,
  useByteBlock = Ref False,
  useValueCmp = Ref False,
  useCharFromCode = Ref False,
  useCharClass = Ref False,
  useStr = Ref False,
  useList = Ref False,
  useArray = Ref False,
  useRefBox = Ref False,
  useStrLeaf = Ref False,
  useFloat = Ref False,
  useU64 = Ref False,
  useI64 = Ref False,
  useStrSearch = Ref False,
  useValueAdd = Ref False,
  useValueSub = Ref False,
  useValueMul = Ref False,
  useValueDiv = Ref False,
  useValueMod = Ref False,
  useValueCmpNum = Ref False,
  useStrToInt = Ref False,
  useStrReverse = Ref False,
  useStrJoin = Ref False,
  tupleArities = Ref [],
  wDispGroups = Ref [],
}

export
physicalPlanW : EmitPlan -> WasmDemandPlan
physicalPlanW plan =
  optionOrPanic "internal error: missing-wasm-demand-plan" plan.wasmPhysical

export
emitDemandW : WasmEmit -> WasmDemandPlan
emitDemandW emit =
  optionOrPanic "internal error: missing-wasm-demand-plan" emit.physical

export
seedPhysicalW : WasmEmit -> WasmDemandPlan -> Unit
seedPhysicalW emit physical =
  seedDemandW emit physical.representation
  each
    ((name, cell) => cell := hasWasmHelper physical name)
    [
      ("strLeafRuntimeLines", emit.useStrLeaf),
      ("strSearchRuntimeLines", emit.useStrSearch),
      ("valueEqRuntimeLines", emit.useValueCmp),
      ("valueCmpNumRuntimeLines", emit.useValueCmpNum),
      ("valueAddRuntimeLines", emit.useValueAdd),
      ("valueSubRuntimeLines", emit.useValueSub),
      ("valueMulRuntimeLines", emit.useValueMul),
      ("valueDivRuntimeLines", emit.useValueDiv),
      ("valueModRuntimeLines", emit.useValueMod),
      ("floatRuntimeLines", emit.useFloat),
      ("stderrByteImportLines", emit.trapImportNeeded),
      ("trapIntRuntimeLines", emit.trapIntNeeded),
    ]
  emit.intRtUsed := physical.intHelpers
  emit.siteRtUsed := physical.siteRuntime
  emit.siteNonexhUsed := physical.nonexhaustiveRuntime

export
gapEventsOfW : WasmEmit -> List String
gapEventsOfW emit = reverseL !emit.gapLog

export
freshLamId : WasmEmit -> Int
freshLamId emit =
  let n = !emit.nextLambdaId
  emit.nextLambdaId := n + 1
  n

-- what the plan's demand asks of the module, before any body is emitted
seedDemandW : WasmEmit -> WasmDemand -> Unit
seedDemandW emit d =
  each (u => noteWasmUse emit u) d.uses
  if d.refBox then emit.useRefBox := True
  if d.divGuard then emit.useDivGuard := True
  emit.tupleArities := reverseL d.tupleArities

-- The `WasmEmit` flag that carries one catalog demand.
noteWasmUse : WasmEmit -> WasmUse -> Unit
noteWasmUse emit UseStr = emit.useStr := True
noteWasmUse emit UseStrLeaf = emit.useStrLeaf := True
noteWasmUse emit UseRng = emit.useRng := True
noteWasmUse emit UseHash = emit.useHash := True
noteWasmUse emit UseFloat = emit.useFloat := True
noteWasmUse emit UseU64 = emit.useU64 := True
noteWasmUse emit UseI64 = emit.useI64 := True
-- the libm and clock imports are the extern's own host keys (`EmitPlan.hostKeys`)
noteWasmUse _ UseMath = ()
noteWasmUse _ UseFloatStr = ()
noteWasmUse emit UseFloatHash = emit.useFloatHash := True
noteWasmUse emit UseFloatRng = emit.useFloatRng := True
noteWasmUse emit UseStrSearch = emit.useStrSearch := True
noteWasmUse emit UseStrCodec = emit.useStrCodec := True
noteWasmUse emit UseArray = emit.useArray := True
noteWasmUse emit UseList = emit.useList := True
noteWasmUse emit UseCharFromCode = emit.useCharFromCode := True
noteWasmUse emit UseCharClass = emit.useCharClass := True
noteWasmUse emit UseEPut = emit.useEPut := True
noteWasmUse emit UseByteBlock = emit.useByteBlock := True
noteWasmUse _ UseArgs = ()
noteWasmUse emit UseFileBytes = emit.useFileBytes := True
noteWasmUse _ UseStdinBytes = ()
noteWasmUse _ UseClock = ()
noteWasmUse emit UseStrToInt = emit.useStrToInt := True
noteWasmUse emit UseStrReverse = emit.useStrReverse := True
noteWasmUse emit UseStrJoin = emit.useStrJoin := True
noteWasmUse emit UseReadJob = emit.useRefBox := True
# DESUGAR
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" true))))
(DUse false (UseGroup ("backend" "wasm_demand_plan") ((mem "WasmDemandPlan" false) (mem "hasWasmHelper" false))))
(DUse false (UseGroup ("backend" "wasm_source_demand") ((mem "WasmDemand" true))))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "DispGroup" true))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmUse" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" true))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "SymbolRegistry" false) (mem "WasmSymbol" true) (mem "emptyRegistry" false))))
(DUse false (UseGroup ("backend" "wasm_text_coverage") ((mem "CallCoverage" false) (mem "emptyCoverage" false))))
(DData Public "WGapMode" () ((variant "WGapStrict" (ConPos)) (variant "WGapRecord" (ConPos))) ())
(DData Public "ConstCell" () ((variant "ConstCell" (ConNamed (field "global" (TyCon "String")) (field "ty" (TyCon "String")) (field "init" (TyCon "String"))))) ())
(DData Public "WasmEmit" () ((variant "WasmEmit" (ConNamed (field "physical" (TyApp (TyCon "Option") (TyCon "WasmDemandPlan"))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))) (field "gapMode" (TyCon "WGapMode")) (field "gapLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "stringSegments" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))) (field "nextStringSegmentId" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "strSegIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "nextLambdaId" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "liftedDefinitions" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))) (field "liftedDefinitionNames" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "constClosIdx" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "constClosCells" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ConstCell")))) (field "nextConstClosId" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "closureUse" (TyApp (TyCon "Ref") (TyCon "WC.ClosureUse"))) (field "inStatic" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "symbols" (TyApp (TyCon "Ref") (TyCon "SymbolRegistry"))) (field "symbolDefects" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "SymbolDefect")))) (field "callCoverage" (TyApp (TyCon "Ref") (TyCon "CallCoverage"))) (field "gapSymbols" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "WasmSymbol")))) (field "closureChecked" (TyCon "Bool")) (field "completionChecked" (TyCon "Bool")) (field "trapImportNeeded" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "trapIntNeeded" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "identity" (TyApp (TyCon "Option") (TyCon "IdentityPlan"))) (field "siteRtUsed" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "siteNonexhUsed" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "trapMsgIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "trapMsgFns" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "intRtUsed" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "useEPut" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useDivGuard" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useRng" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useHash" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useFloatHash" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useFloatRng" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useFileBytes" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrCodec" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useByteBlock" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueCmp" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useCharFromCode" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useCharClass" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStr" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useList" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useArray" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useRefBox" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrLeaf" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useFloat" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useU64" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useI64" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrSearch" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueAdd" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueSub" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueMul" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueDiv" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueMod" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueCmpNum" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrToInt" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrReverse" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrJoin" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "tupleArities" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "wDispGroups" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "DispGroup"))))))) ())
(DTypeSig true "freshWasmEmit" (TyFun (TyCon "WGapMode") (TyCon "WasmEmit")))
(DFunDef false "freshWasmEmit" ((PVar "mode")) (ERecordCreate "WasmEmit" ((fa "physical" (EVar "None")) (fa "externFacts" (EVar "omEmpty")) (fa "gapMode" (EVar "mode")) (fa "gapLog" (EApp (EVar "Ref") (EListLit))) (fa "stringSegments" (EApp (EVar "Ref") (EListLit))) (fa "nextStringSegmentId" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "strSegIds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "nextLambdaId" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "liftedDefinitions" (EApp (EVar "Ref") (EListLit))) (fa "liftedDefinitionNames" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "constClosIdx" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "constClosCells" (EApp (EVar "Ref") (EListLit))) (fa "closureUse" (EApp (EVar "Ref") (EVar "WC.noClosureUse"))) (fa "nextConstClosId" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "inStatic" (EApp (EVar "Ref") (EVar "False"))) (fa "symbols" (EApp (EVar "Ref") (EVar "emptyRegistry"))) (fa "symbolDefects" (EApp (EVar "Ref") (EListLit))) (fa "callCoverage" (EApp (EVar "Ref") (EVar "emptyCoverage"))) (fa "gapSymbols" (EApp (EVar "Ref") (EListLit))) (fa "closureChecked" (EVar "True")) (fa "completionChecked" (EVar "True")) (fa "trapImportNeeded" (EApp (EVar "Ref") (EVar "False"))) (fa "trapIntNeeded" (EApp (EVar "Ref") (EVar "False"))) (fa "identity" (EVar "None")) (fa "siteRtUsed" (EApp (EVar "Ref") (EVar "False"))) (fa "siteNonexhUsed" (EApp (EVar "Ref") (EVar "False"))) (fa "trapMsgIds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "trapMsgFns" (EApp (EVar "Ref") (EListLit))) (fa "intRtUsed" (EApp (EVar "Ref") (EListLit))) (fa "useEPut" (EApp (EVar "Ref") (EVar "False"))) (fa "useDivGuard" (EApp (EVar "Ref") (EVar "False"))) (fa "useRng" (EApp (EVar "Ref") (EVar "False"))) (fa "useHash" (EApp (EVar "Ref") (EVar "False"))) (fa "useFloatHash" (EApp (EVar "Ref") (EVar "False"))) (fa "useFloatRng" (EApp (EVar "Ref") (EVar "False"))) (fa "useFileBytes" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrCodec" (EApp (EVar "Ref") (EVar "False"))) (fa "useByteBlock" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueCmp" (EApp (EVar "Ref") (EVar "False"))) (fa "useCharFromCode" (EApp (EVar "Ref") (EVar "False"))) (fa "useCharClass" (EApp (EVar "Ref") (EVar "False"))) (fa "useStr" (EApp (EVar "Ref") (EVar "False"))) (fa "useList" (EApp (EVar "Ref") (EVar "False"))) (fa "useArray" (EApp (EVar "Ref") (EVar "False"))) (fa "useRefBox" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrLeaf" (EApp (EVar "Ref") (EVar "False"))) (fa "useFloat" (EApp (EVar "Ref") (EVar "False"))) (fa "useU64" (EApp (EVar "Ref") (EVar "False"))) (fa "useI64" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrSearch" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueAdd" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueSub" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueMul" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueDiv" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueMod" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueCmpNum" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrToInt" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrReverse" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrJoin" (EApp (EVar "Ref") (EVar "False"))) (fa "tupleArities" (EApp (EVar "Ref") (EListLit))) (fa "wDispGroups" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig true "physicalPlanW" (TyFun (TyCon "EmitPlan") (TyCon "WasmDemandPlan")))
(DFunDef false "physicalPlanW" ((PVar "plan")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "internal error: missing-wasm-demand-plan"))) (EFieldAccess (EVar "plan") "wasmPhysical")))
(DTypeSig true "emitDemandW" (TyFun (TyCon "WasmEmit") (TyCon "WasmDemandPlan")))
(DFunDef false "emitDemandW" ((PVar "emit")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "internal error: missing-wasm-demand-plan"))) (EFieldAccess (EVar "emit") "physical")))
(DTypeSig true "seedPhysicalW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmDemandPlan") (TyCon "Unit"))))
(DFunDef false "seedPhysicalW" ((PVar "emit") (PVar "physical")) (EBlock (DoExpr (EApp (EApp (EVar "seedDemandW") (EVar "emit")) (EFieldAccess (EVar "physical") "representation"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "name") (PVar "cell"))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "hasWasmHelper") (EVar "physical")) (EVar "name"))))) (EListLit (ETuple (ELit (LString "strLeafRuntimeLines")) (EFieldAccess (EVar "emit") "useStrLeaf")) (ETuple (ELit (LString "strSearchRuntimeLines")) (EFieldAccess (EVar "emit") "useStrSearch")) (ETuple (ELit (LString "valueEqRuntimeLines")) (EFieldAccess (EVar "emit") "useValueCmp")) (ETuple (ELit (LString "valueCmpNumRuntimeLines")) (EFieldAccess (EVar "emit") "useValueCmpNum")) (ETuple (ELit (LString "valueAddRuntimeLines")) (EFieldAccess (EVar "emit") "useValueAdd")) (ETuple (ELit (LString "valueSubRuntimeLines")) (EFieldAccess (EVar "emit") "useValueSub")) (ETuple (ELit (LString "valueMulRuntimeLines")) (EFieldAccess (EVar "emit") "useValueMul")) (ETuple (ELit (LString "valueDivRuntimeLines")) (EFieldAccess (EVar "emit") "useValueDiv")) (ETuple (ELit (LString "valueModRuntimeLines")) (EFieldAccess (EVar "emit") "useValueMod")) (ETuple (ELit (LString "floatRuntimeLines")) (EFieldAccess (EVar "emit") "useFloat")) (ETuple (ELit (LString "stderrByteImportLines")) (EFieldAccess (EVar "emit") "trapImportNeeded")) (ETuple (ELit (LString "trapIntRuntimeLines")) (EFieldAccess (EVar "emit") "trapIntNeeded"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "intRtUsed")) (EFieldAccess (EVar "physical") "intHelpers"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "siteRtUsed")) (EFieldAccess (EVar "physical") "siteRuntime"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "siteNonexhUsed")) (EFieldAccess (EVar "physical") "nonexhaustiveRuntime")))))
(DTypeSig true "gapEventsOfW" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gapEventsOfW" ((PVar "emit")) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "gapLog"))))
(DTypeSig true "freshLamId" (TyFun (TyCon "WasmEmit") (TyCon "Int")))
(DFunDef false "freshLamId" ((PVar "emit")) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EFieldAccess (EVar "emit") "nextLambdaId"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "nextLambdaId")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EVar "n"))))
(DTypeSig false "seedDemandW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmDemand") (TyCon "Unit"))))
(DFunDef false "seedDemandW" ((PVar "emit") (PVar "d")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "u")) (EApp (EApp (EVar "noteWasmUse") (EVar "emit")) (EVar "u")))) (EFieldAccess (EVar "d") "uses"))) (DoExpr (EIf (EFieldAccess (EVar "d") "refBox") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useRefBox")) (EVar "True")) (ELit LUnit))) (DoExpr (EIf (EFieldAccess (EVar "d") "divGuard") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useDivGuard")) (EVar "True")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "tupleArities")) (EApp (EVar "reverseL") (EFieldAccess (EVar "d") "tupleArities"))))))
(DTypeSig false "noteWasmUse" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmUse") (TyCon "Unit"))))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStr")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStr")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrLeaf")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrLeaf")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseRng")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useRng")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseHash")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useHash")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseFloat")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useFloat")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseU64")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useU64")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseI64")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useI64")) (EVar "True")))
(DFunDef false "noteWasmUse" (PWild (PCon "UseMath")) (ELit LUnit))
(DFunDef false "noteWasmUse" (PWild (PCon "UseFloatStr")) (ELit LUnit))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseFloatHash")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useFloatHash")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseFloatRng")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useFloatRng")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrSearch")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrSearch")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrCodec")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrCodec")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseArray")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useArray")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseList")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useList")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseCharFromCode")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useCharFromCode")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseCharClass")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useCharClass")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseEPut")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useEPut")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseByteBlock")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useByteBlock")) (EVar "True")))
(DFunDef false "noteWasmUse" (PWild (PCon "UseArgs")) (ELit LUnit))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseFileBytes")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useFileBytes")) (EVar "True")))
(DFunDef false "noteWasmUse" (PWild (PCon "UseStdinBytes")) (ELit LUnit))
(DFunDef false "noteWasmUse" (PWild (PCon "UseClock")) (ELit LUnit))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrToInt")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrToInt")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrReverse")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrReverse")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrJoin")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrJoin")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseReadJob")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useRefBox")) (EVar "True")))
# MARK
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" true))))
(DUse false (UseGroup ("backend" "wasm_demand_plan") ((mem "WasmDemandPlan" false) (mem "hasWasmHelper" false))))
(DUse false (UseGroup ("backend" "wasm_source_demand") ((mem "WasmDemand" true))))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "DispGroup" true))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmUse" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" true))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "SymbolRegistry" false) (mem "WasmSymbol" true) (mem "emptyRegistry" false))))
(DUse false (UseGroup ("backend" "wasm_text_coverage") ((mem "CallCoverage" false) (mem "emptyCoverage" false))))
(DData Public "WGapMode" () ((variant "WGapStrict" (ConPos)) (variant "WGapRecord" (ConPos))) ())
(DData Public "ConstCell" () ((variant "ConstCell" (ConNamed (field "global" (TyCon "String")) (field "ty" (TyCon "String")) (field "init" (TyCon "String"))))) ())
(DData Public "WasmEmit" () ((variant "WasmEmit" (ConNamed (field "physical" (TyApp (TyCon "Option") (TyCon "WasmDemandPlan"))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))) (field "gapMode" (TyCon "WGapMode")) (field "gapLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "stringSegments" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))) (field "nextStringSegmentId" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "strSegIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "nextLambdaId" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "liftedDefinitions" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))) (field "liftedDefinitionNames" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "constClosIdx" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "constClosCells" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ConstCell")))) (field "nextConstClosId" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "closureUse" (TyApp (TyCon "Ref") (TyCon "WC.ClosureUse"))) (field "inStatic" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "symbols" (TyApp (TyCon "Ref") (TyCon "SymbolRegistry"))) (field "symbolDefects" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "SymbolDefect")))) (field "callCoverage" (TyApp (TyCon "Ref") (TyCon "CallCoverage"))) (field "gapSymbols" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "WasmSymbol")))) (field "closureChecked" (TyCon "Bool")) (field "completionChecked" (TyCon "Bool")) (field "trapImportNeeded" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "trapIntNeeded" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "identity" (TyApp (TyCon "Option") (TyCon "IdentityPlan"))) (field "siteRtUsed" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "siteNonexhUsed" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "trapMsgIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "trapMsgFns" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "intRtUsed" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "useEPut" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useDivGuard" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useRng" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useHash" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useFloatHash" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useFloatRng" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useFileBytes" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrCodec" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useByteBlock" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueCmp" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useCharFromCode" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useCharClass" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStr" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useList" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useArray" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useRefBox" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrLeaf" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useFloat" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useU64" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useI64" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrSearch" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueAdd" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueSub" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueMul" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueDiv" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueMod" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useValueCmpNum" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrToInt" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrReverse" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "useStrJoin" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "tupleArities" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "wDispGroups" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "DispGroup"))))))) ())
(DTypeSig true "freshWasmEmit" (TyFun (TyCon "WGapMode") (TyCon "WasmEmit")))
(DFunDef false "freshWasmEmit" ((PVar "mode")) (ERecordCreate "WasmEmit" ((fa "physical" (EVar "None")) (fa "externFacts" (EVar "omEmpty")) (fa "gapMode" (EVar "mode")) (fa "gapLog" (EApp (EVar "Ref") (EListLit))) (fa "stringSegments" (EApp (EVar "Ref") (EListLit))) (fa "nextStringSegmentId" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "strSegIds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "nextLambdaId" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "liftedDefinitions" (EApp (EVar "Ref") (EListLit))) (fa "liftedDefinitionNames" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "constClosIdx" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "constClosCells" (EApp (EVar "Ref") (EListLit))) (fa "closureUse" (EApp (EVar "Ref") (EVar "WC.noClosureUse"))) (fa "nextConstClosId" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "inStatic" (EApp (EVar "Ref") (EVar "False"))) (fa "symbols" (EApp (EVar "Ref") (EVar "emptyRegistry"))) (fa "symbolDefects" (EApp (EVar "Ref") (EListLit))) (fa "callCoverage" (EApp (EVar "Ref") (EVar "emptyCoverage"))) (fa "gapSymbols" (EApp (EVar "Ref") (EListLit))) (fa "closureChecked" (EVar "True")) (fa "completionChecked" (EVar "True")) (fa "trapImportNeeded" (EApp (EVar "Ref") (EVar "False"))) (fa "trapIntNeeded" (EApp (EVar "Ref") (EVar "False"))) (fa "identity" (EVar "None")) (fa "siteRtUsed" (EApp (EVar "Ref") (EVar "False"))) (fa "siteNonexhUsed" (EApp (EVar "Ref") (EVar "False"))) (fa "trapMsgIds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "trapMsgFns" (EApp (EVar "Ref") (EListLit))) (fa "intRtUsed" (EApp (EVar "Ref") (EListLit))) (fa "useEPut" (EApp (EVar "Ref") (EVar "False"))) (fa "useDivGuard" (EApp (EVar "Ref") (EVar "False"))) (fa "useRng" (EApp (EVar "Ref") (EVar "False"))) (fa "useHash" (EApp (EVar "Ref") (EVar "False"))) (fa "useFloatHash" (EApp (EVar "Ref") (EVar "False"))) (fa "useFloatRng" (EApp (EVar "Ref") (EVar "False"))) (fa "useFileBytes" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrCodec" (EApp (EVar "Ref") (EVar "False"))) (fa "useByteBlock" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueCmp" (EApp (EVar "Ref") (EVar "False"))) (fa "useCharFromCode" (EApp (EVar "Ref") (EVar "False"))) (fa "useCharClass" (EApp (EVar "Ref") (EVar "False"))) (fa "useStr" (EApp (EVar "Ref") (EVar "False"))) (fa "useList" (EApp (EVar "Ref") (EVar "False"))) (fa "useArray" (EApp (EVar "Ref") (EVar "False"))) (fa "useRefBox" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrLeaf" (EApp (EVar "Ref") (EVar "False"))) (fa "useFloat" (EApp (EVar "Ref") (EVar "False"))) (fa "useU64" (EApp (EVar "Ref") (EVar "False"))) (fa "useI64" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrSearch" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueAdd" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueSub" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueMul" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueDiv" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueMod" (EApp (EVar "Ref") (EVar "False"))) (fa "useValueCmpNum" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrToInt" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrReverse" (EApp (EVar "Ref") (EVar "False"))) (fa "useStrJoin" (EApp (EVar "Ref") (EVar "False"))) (fa "tupleArities" (EApp (EVar "Ref") (EListLit))) (fa "wDispGroups" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig true "physicalPlanW" (TyFun (TyCon "EmitPlan") (TyCon "WasmDemandPlan")))
(DFunDef false "physicalPlanW" ((PVar "plan")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "internal error: missing-wasm-demand-plan"))) (EFieldAccess (EVar "plan") "wasmPhysical")))
(DTypeSig true "emitDemandW" (TyFun (TyCon "WasmEmit") (TyCon "WasmDemandPlan")))
(DFunDef false "emitDemandW" ((PVar "emit")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "internal error: missing-wasm-demand-plan"))) (EFieldAccess (EVar "emit") "physical")))
(DTypeSig true "seedPhysicalW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmDemandPlan") (TyCon "Unit"))))
(DFunDef false "seedPhysicalW" ((PVar "emit") (PVar "physical")) (EBlock (DoExpr (EApp (EApp (EVar "seedDemandW") (EVar "emit")) (EFieldAccess (EVar "physical") "representation"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "name") (PVar "cell"))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "hasWasmHelper") (EVar "physical")) (EVar "name"))))) (EListLit (ETuple (ELit (LString "strLeafRuntimeLines")) (EFieldAccess (EVar "emit") "useStrLeaf")) (ETuple (ELit (LString "strSearchRuntimeLines")) (EFieldAccess (EVar "emit") "useStrSearch")) (ETuple (ELit (LString "valueEqRuntimeLines")) (EFieldAccess (EVar "emit") "useValueCmp")) (ETuple (ELit (LString "valueCmpNumRuntimeLines")) (EFieldAccess (EVar "emit") "useValueCmpNum")) (ETuple (ELit (LString "valueAddRuntimeLines")) (EFieldAccess (EVar "emit") "useValueAdd")) (ETuple (ELit (LString "valueSubRuntimeLines")) (EFieldAccess (EVar "emit") "useValueSub")) (ETuple (ELit (LString "valueMulRuntimeLines")) (EFieldAccess (EVar "emit") "useValueMul")) (ETuple (ELit (LString "valueDivRuntimeLines")) (EFieldAccess (EVar "emit") "useValueDiv")) (ETuple (ELit (LString "valueModRuntimeLines")) (EFieldAccess (EVar "emit") "useValueMod")) (ETuple (ELit (LString "floatRuntimeLines")) (EFieldAccess (EVar "emit") "useFloat")) (ETuple (ELit (LString "stderrByteImportLines")) (EFieldAccess (EVar "emit") "trapImportNeeded")) (ETuple (ELit (LString "trapIntRuntimeLines")) (EFieldAccess (EVar "emit") "trapIntNeeded"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "intRtUsed")) (EFieldAccess (EVar "physical") "intHelpers"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "siteRtUsed")) (EFieldAccess (EVar "physical") "siteRuntime"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "siteNonexhUsed")) (EFieldAccess (EVar "physical") "nonexhaustiveRuntime")))))
(DTypeSig true "gapEventsOfW" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gapEventsOfW" ((PVar "emit")) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "gapLog"))))
(DTypeSig true "freshLamId" (TyFun (TyCon "WasmEmit") (TyCon "Int")))
(DFunDef false "freshLamId" ((PVar "emit")) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EFieldAccess (EVar "emit") "nextLambdaId"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "nextLambdaId")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EVar "n"))))
(DTypeSig false "seedDemandW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmDemand") (TyCon "Unit"))))
(DFunDef false "seedDemandW" ((PVar "emit") (PVar "d")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "u")) (EApp (EApp (EVar "noteWasmUse") (EVar "emit")) (EVar "u")))) (EFieldAccess (EVar "d") "uses"))) (DoExpr (EIf (EFieldAccess (EVar "d") "refBox") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useRefBox")) (EVar "True")) (ELit LUnit))) (DoExpr (EIf (EFieldAccess (EVar "d") "divGuard") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useDivGuard")) (EVar "True")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "tupleArities")) (EApp (EVar "reverseL") (EFieldAccess (EVar "d") "tupleArities"))))))
(DTypeSig false "noteWasmUse" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmUse") (TyCon "Unit"))))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStr")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStr")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrLeaf")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrLeaf")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseRng")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useRng")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseHash")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useHash")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseFloat")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useFloat")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseU64")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useU64")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseI64")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useI64")) (EVar "True")))
(DFunDef false "noteWasmUse" (PWild (PCon "UseMath")) (ELit LUnit))
(DFunDef false "noteWasmUse" (PWild (PCon "UseFloatStr")) (ELit LUnit))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseFloatHash")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useFloatHash")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseFloatRng")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useFloatRng")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrSearch")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrSearch")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrCodec")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrCodec")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseArray")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useArray")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseList")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useList")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseCharFromCode")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useCharFromCode")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseCharClass")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useCharClass")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseEPut")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useEPut")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseByteBlock")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useByteBlock")) (EVar "True")))
(DFunDef false "noteWasmUse" (PWild (PCon "UseArgs")) (ELit LUnit))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseFileBytes")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useFileBytes")) (EVar "True")))
(DFunDef false "noteWasmUse" (PWild (PCon "UseStdinBytes")) (ELit LUnit))
(DFunDef false "noteWasmUse" (PWild (PCon "UseClock")) (ELit LUnit))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrToInt")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrToInt")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrReverse")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrReverse")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseStrJoin")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useStrJoin")) (EVar "True")))
(DFunDef false "noteWasmUse" ((PVar "emit") (PCon "UseReadJob")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "useRefBox")) (EVar "True")))
