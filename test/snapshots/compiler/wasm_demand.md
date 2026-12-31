# META
source_lines=370
stages=DESUGAR,MARK
# SOURCE
-- What a program needs of the Wasm module it becomes: the making of its plan
-- (`planWasmDemand`) and the check that a plan still fits its program
-- (`validateWasmDemand`).

import backend.wasm_closures.{everyClosureUse, slotTypeName}
import backend.wasm_fn_values.{fnValueUses}
import ir.constructor_facts.{
  ConstructorFacts, declaredCtorArity, declaredRuntimeType
}
import backend.wasm_symbol_names as WN
import ir.core_ir.{
  CProgram(..), CBind(..), CExpr(..), ifaceMethodArityKey, MethodResultFact(..)
}
import backend.extern_requirements.{
  ExternRequirements, RequirementBinding(..), requirementHostRows,
  requirementFacts
}
import backend.extern_catalog.{WasmUse(..), WasmFamily(..), wasmFamily}
import backend.trmc_analysis.{TrmcVerdicts, DispGroup}
import ir.core_walk as CW
import types.private_mangle.{injectiveIdent}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omLookup, omHasKey, omKeys, omFromNames,
  omFromPairs
}
import support.util.{
  reverseL, filterList, contains, isEmptyL, isNonEmptyL, anyList
}
import backend.wasm_demand_plan.{WasmDemandPlan(..), wasmFamilyTag}
import backend.wasm_helper_demand.{
  HelperAcc(..), HelperWalk(..), bodyHelpers, closeHelpers, emptyHelpers, need,
  programHelpers, sourceRoots
}
import backend.wasm_helper_manifest.{
  closPhysicalTypes, helperHostKeys, helperTypes
}
import backend.wasm_host_imports.{
  JsImport(..), PlannedImport(..), plannedEnv, plannedJs
}
import backend.wasm_program_modes.{
  bindUsesClosures, programUsesAdt, programUsesStr
}
import backend.wasm_scope.{envEmpty}
import backend.wasm_source_demand.{WasmDemand(..), hasUse, wasmDemandOf}
import backend.wasm_static_types.{wasmTypeContext}

public export data WasmDemandInputs = WasmDemandInputs {
  ctorFloatFields : OrdMap (List Int),
  trmcVerdicts : TrmcVerdicts,
  dispatchGroups : List DispGroup,
}

catalogFamilies : ExternRequirements -> List (String, WasmFamily)
catalogFamilies req =
  filterMap
    (row => match row.selectedBinding
      RuntimeRequirement key => map (family => (key, family)) (wasmFamily key)
      _ => None)
    req.rows

selectedFallthroughSymbols : ExternRequirements ->
  List (String, WasmFamily) ->
  OrdMap Unit
selectedFallthroughSymbols requirements families =
  let index = omFromPairs families omEmpty
  fold
    (selected row => match row.selectedBinding
      RuntimeRequirement key => match omLookup key index
        Some WasmFallthrough => omInsert row.declaration.symbol () selected
        _ => selected
      ForeignRequirement _ _ => selected)
    omEmpty
    requirements.rows

export
planWasmDemand : ConstructorFacts ->
  WasmDemandInputs ->
  CProgram ->
  ExternRequirements ->
  WasmDemandPlan
planWasmDemand constructors inputs (cp@(CProgram groups ctorArs _ impls _ facts)) req =
  let (source, hostKeys, _) =
    wasmDemandOf
      (requirementFacts req)
      (omFromPairs (reverseL (requirementHostRows req)) omEmpty)
      groups
      impls
  let js = map jsImportOf (requirementHostRows req)
  let str =
    programUsesStr facts.factExterns groups
      || hasUse source UseStr
      || hasUse source UseFloat
  let ctx = wasmTypeContext inputs.ctorFloatFields cp
  let clos = anyList (bindUsesClosures ctx.fnNames ctorArs) groups
  let refMode =
    clos
      || str
      || holdsReferences source cp
      || isNonEmptyL hostKeys
      || isNonEmptyL js
  let walk = HelperWalk { types = ctx, refMode = refMode, strings = str }
  let wide = hasUse source UseI64
  let roots = need emptyHelpers "ioRuntimeLines"
  let roots = if clos then need roots "closApplyLines" else roots
  let roots =
    if refMode then sourceRoots source str hostKeys js roots else roots
  let closed = closeHelpers wide (programHelpers walk cp roots)
  -- the census walks a scalar program's bodies as if its values were references
  let census =
    if refMode then
      closed
    else
      closeHelpers wide (bodyHelpers { walk | refMode = True } cp closed)
  let families = catalogFamilies req
  let renderClos = omHasKey "closApplyLines" closed.helpers
  let representation = representationOf source str closed
  WasmDemandPlan {
    sourceDemand = source,
    sourceHostKeys = hostKeys,
    jsImports = js,
    useRef = refMode,
    useClos = renderClos,
    stringOps = str,
    representation = representation,
    representationTypes =
      if refMode then
        physicalTypes constructors cp renderClos representation
      else
        ["boxint", "float"],
    helpers = omKeys closed.helpers,
    intHelpers = omKeys closed.ints,
    censusHelpers = omKeys census.helpers,
    censusIntHelpers = omKeys census.ints,
    siteRuntime = closed.site,
    nonexhaustiveRuntime = closed.nonexh,
    imports = physicalImports closed hostKeys js,
    catalogFamilies = families,
    fnValues = fnValueUses (selectedFallthroughSymbols req families) cp,
    methodSlotTypes = map slotTypeName (slotTypeArities cp),
    closureUse = everyClosureUse,
  }

jsImportOf : (String, (String, (List String, String))) -> JsImport
jsImportOf (symbol, (host, (params, result))) = JsImport {
  medakaName = symbol,
  jsName = host,
  params = params,
  result = result,
}

-- whether some value of the program is a reference whatever its strings and closures:
-- heap data, a dictionary, or a cell the source demand names
holdsReferences : WasmDemand -> CProgram -> Bool
holdsReferences source (CProgram groups ctorArs _ impls _ _) =
  programUsesAdt groups ctorArs
    || isNonEmptyL impls
    || source.refBox
    || isNonEmptyL source.tupleArities
    || any (hasUse source) [
      UseList, UseArray, UseRng, UseHash, UseFloat, UseU64, UseI64,
      UseStrSearch, UseCharClass, UseReadJob
    ]
    || any bindCallsMethod groups

-- The gap census walks reference bodies even for a scalar module. Its checks
-- use this planned allowance only after the ordinary module gateway succeeds.
export
censusWasmDemand : WasmDemandPlan -> WasmDemandPlan
censusWasmDemand plan = { plan |
  helpers = plan.censusHelpers,
  intHelpers = plan.censusIntHelpers,
}

representationOf : WasmDemand -> Bool -> HelperAcc -> WasmDemand
representationOf source str acc =
  let types = flatMap helperTypes (omKeys acc.helpers)
  let uses =
    if str || contains "str" types || contains "u8arr" types then
      addUse source.uses UseStr
    else
      source.uses
  let uses = if contains "arr" types then addUse uses UseArray else uses
  let uses =
    if acc.patternList || contains "C_Cons" types then
      addUse uses UseList
    else
      uses
  let seen = omFromNames (map intToString source.tupleArities) omEmpty
  let extraTuples =
    filterMap
      (k => if omHasKey k seen then None else omLookup k acc.patternTuples)
      (omKeys acc.patternTuples)
  { source |
    uses = uses,
    refBox = source.refBox || acc.refRead || contains "refbox" types,
    tupleArities = source.tupleArities ++ extraTuples,
  }

export
reservedTypeRootName : String -> String
reservedTypeRootName name = "T_" ++ injectiveIdent name

physicalTypes : ConstructorFacts ->
  CProgram ->
  Bool ->
  WasmDemand ->
  List String
physicalTypes constructors (cp@(CProgram _ _ ctorTypes _ _ _)) clos rep =
  omKeys
    (omFromNames
      ([
          "boxint", "float", "dictarr", "slotarr", "dict", "T_Option", "C_Some",
          "T_Result", "C_Ok", "C_Err", "T_Ordering"
        ]
        ++ map slotTypeName (slotTypeArities cp)
        ++ (if clos then closPhysicalTypes else [])
        ++ (if hasUse rep UseStr then ["str", "u8arr"] else [])
        ++ (if hasUse rep UseList then ["T_List", "C_Cons"] else [])
        ++ flatMap
          (n => [
            reservedTypeRootName ("$Tuple" ++ intToString n),
            "C_Tup" ++ intToString n,
          ])
          rep.tupleArities
        ++ (if hasUse rep UseArray then ["arr"] else [])
        ++ (if rep.refBox then ["refbox"] else [])
        ++ (if hasUse rep UseU64 then ["u64"] else [])
        ++ (if hasUse rep UseI64 then ["i64"] else [])
        ++ flatMap
          ((ctor, ty) =>
            if contains ty ["Option", "Result", "Ordering"]
              || isSome (declaredRuntimeType constructors ty) then
              []
            else
              [WN.wasmName (WN.WUserType ty)]
                ++ (if optionOr 0 (declaredCtorArity constructors ctor) > 0 then
                  [WN.wasmName (WN.WConstructorType ctor)]
                else
                  []))
          ctorTypes)
      omEmpty)

-- The widest slot function type the type section declares.
export
slotTypeMax : Int
slotTypeMax = 64

-- The distinct slot arities of the program's interface methods, ascending, for
-- a program that fills a slot, which only an impl does, or calls one: a function
-- that takes a dictionary can outlive every impl.
slotTypeArities : CProgram -> List Int
slotTypeArities (CProgram binds _ _ impls mctx facts) =
  if isEmptyL impls && not (any bindCallsMethod binds) then
    []
  else
    let contexts = omFromPairs mctx omEmpty
    let arities = map (slotArityOfFact contexts) facts.factMethodResults
    filterList (n => anyList (== n) arities) [1..=slotTypeMax]

bindCallsMethod : CBind -> Bool
bindCallsMethod = CW.foldBindBodies (seen e => seen || isMethodRef e) False

isMethodRef : CExpr -> Bool
isMethodRef (CMethod _ _) = True
isMethodRef _ = False

slotArityOfFact : OrdMap Int -> MethodResultFact -> Int
slotArityOfFact contexts row =
  1
    + optionOr 0 (omLookup (ifaceMethodArityKey row.iface row.method) contexts)
    + row.valueArity

addUse : List WasmUse -> WasmUse -> List WasmUse
addUse uses use = if any (== use) uses then uses else use :: uses

physicalImports : HelperAcc ->
  List String ->
  List JsImport ->
  List PlannedImport
physicalImports acc sourceKeys js =
  let keys =
    omKeys
      (omFromNames (sourceKeys ++ helperHostKeys (omKeys acc.helpers)) omEmpty)
  let first =
    ["mdk_write_byte"]
      ++ (if contains "mdk_float_fmt" keys then
        ["mdk_float_fmt", "mdk_float_fmt_byte"]
      else
        [])
  let rest =
    filterList
      (k =>
        not
          (contains k [
            "mdk_write_byte", "mdk_float_fmt", "mdk_float_fmt_byte",
            "mdk_write_err_byte"
          ]))
      keys
  map plannedEnv (first ++ rest)
    ++ map plannedJs js
    ++ (if contains "mdk_write_err_byte" keys then
      [plannedEnv "mdk_write_err_byte"]
    else
      [])

export
validateWasmDemand : ConstructorFacts ->
  WasmDemandInputs ->
  CProgram ->
  ExternRequirements ->
  WasmDemandPlan ->
  List String
validateWasmDemand constructors inputs cp requirements actual =
  let expected = planWasmDemand constructors inputs cp requirements
  let importKeys plan = map (i => "\{i.namespace}:\{i.field}") plan.imports
  let families plan =
    map ((key, family) => (key, wasmFamilyTag family)) plan.catalogFamilies
  let missingHelpers = notIn actual.helpers expected.helpers
  mismatch
      (omKeys expected.fnValues /= omKeys actual.fnValues)
      "wasm-function-value-demand-mismatch"
    ++ mismatch
      (expected.useRef /= actual.useRef
        || expected.useClos /= actual.useClos
        || expected.stringOps /= actual.stringOps)
      "wasm-mode-mismatch"
    ++ mismatch
      (expected.sourceDemand /= actual.sourceDemand
        || expected.representation /= actual.representation
        || expected.intHelpers /= actual.intHelpers
        || expected.siteRuntime /= actual.siteRuntime
        || expected.nonexhaustiveRuntime /= actual.nonexhaustiveRuntime)
      "missing-wasm-helper-prerequisite: physical branches"
    ++ mismatch
      (expected.censusHelpers /= actual.censusHelpers
        || expected.censusIntHelpers /= actual.censusIntHelpers)
      "wasm-census-demand-mismatch"
    ++ map
      ("missing-wasm-type-prerequisite: " ++ _)
      (notIn actual.representationTypes expected.representationTypes)
    ++ mismatch
      (expected.representationTypes /= actual.representationTypes)
      "wasm-representation-types-mismatch"
    ++ map ("missing-wasm-helper-prerequisite: " ++ _) missingHelpers
    ++ mismatch
      (isEmptyL missingHelpers && expected.helpers /= actual.helpers)
      "unexpected-wasm-helper"
    ++ mismatch
      (families expected /= families actual)
      "wasm-catalog-disposition-mismatch"
    ++ map
      ("missing-wasm-host-key: " ++ _)
      (notIn (importKeys actual) (importKeys expected))
    ++ map
      ("unexpected-wasm-host-key: " ++ _)
      (notIn (importKeys expected) (importKeys actual))
    ++ mismatch (expected.imports /= actual.imports) "wasm-import-order"
    ++ mismatch
      (expected.sourceHostKeys /= actual.sourceHostKeys
        || expected.jsImports /= actual.jsImports)
      "wasm-source-demand-mismatch"

mismatch : Bool -> String -> List String
mismatch differs code = if differs then [code] else []

-- the names of [wanted] that [held] does not have
notIn : List String -> List String -> List String
notIn held wanted =
  let heldNames = omFromNames held omEmpty
  filterList (name => not (omHasKey name heldNames)) wanted
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "everyClosureUse" false) (mem "slotTypeName" false))))
(DUse false (UseGroup ("backend" "wasm_fn_values") ((mem "fnValueUses" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "declaredRuntimeType" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CExpr" true) (mem "ifaceMethodArityKey" false) (mem "MethodResultFact" true))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "ExternRequirements" false) (mem "RequirementBinding" true) (mem "requirementHostRows" false) (mem "requirementFacts" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmUse" true) (mem "WasmFamily" true) (mem "wasmFamily" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "TrmcVerdicts" false) (mem "DispGroup" false))))
(DUse false (UseAlias ("ir" "core_walk") "CW"))
(DUse false (UseGroup ("types" "private_mangle") ((mem "injectiveIdent" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omFromNames" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "contains" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "anyList" false))))
(DUse false (UseGroup ("backend" "wasm_demand_plan") ((mem "WasmDemandPlan" true) (mem "wasmFamilyTag" false))))
(DUse false (UseGroup ("backend" "wasm_helper_demand") ((mem "HelperAcc" true) (mem "HelperWalk" true) (mem "bodyHelpers" false) (mem "closeHelpers" false) (mem "emptyHelpers" false) (mem "need" false) (mem "programHelpers" false) (mem "sourceRoots" false))))
(DUse false (UseGroup ("backend" "wasm_helper_manifest") ((mem "closPhysicalTypes" false) (mem "helperHostKeys" false) (mem "helperTypes" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true) (mem "PlannedImport" true) (mem "plannedEnv" false) (mem "plannedJs" false))))
(DUse false (UseGroup ("backend" "wasm_program_modes") ((mem "bindUsesClosures" false) (mem "programUsesAdt" false) (mem "programUsesStr" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "envEmpty" false))))
(DUse false (UseGroup ("backend" "wasm_source_demand") ((mem "WasmDemand" true) (mem "hasUse" false) (mem "wasmDemandOf" false))))
(DUse false (UseGroup ("backend" "wasm_static_types") ((mem "wasmTypeContext" false))))
(DData Public "WasmDemandInputs" () ((variant "WasmDemandInputs" (ConNamed (field "ctorFloatFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "trmcVerdicts" (TyCon "TrmcVerdicts")) (field "dispatchGroups" (TyApp (TyCon "List") (TyCon "DispGroup")))))) ())
(DTypeSig false "catalogFamilies" (TyFun (TyCon "ExternRequirements") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily")))))
(DFunDef false "catalogFamilies" ((PVar "req")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "selectedBinding") (arm (PCon "RuntimeRequirement" (PVar "key")) () (EApp (EApp (EVar "map") (ELam ((PVar "family")) (ETuple (EVar "key") (EVar "family")))) (EApp (EVar "wasmFamily") (EVar "key")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "req") "rows")))
(DTypeSig false "selectedFallthroughSymbols" (TyFun (TyCon "ExternRequirements") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "selectedFallthroughSymbols" ((PVar "requirements") (PVar "families")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "omFromPairs") (EVar "families")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "selected") (PVar "row")) (EMatch (EFieldAccess (EVar "row") "selectedBinding") (arm (PCon "RuntimeRequirement" (PVar "key")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "index")) (arm (PCon "Some" (PCon "WasmFallthrough")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EFieldAccess (EVar "row") "declaration") "symbol")) (ELit LUnit)) (EVar "selected"))) (arm PWild () (EVar "selected")))) (arm (PCon "ForeignRequirement" PWild PWild) () (EVar "selected"))))) (EVar "omEmpty")) (EFieldAccess (EVar "requirements") "rows")))))
(DTypeSig true "planWasmDemand" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "WasmDemandInputs") (TyFun (TyCon "CProgram") (TyFun (TyCon "ExternRequirements") (TyCon "WasmDemandPlan"))))))
(DFunDef false "planWasmDemand" ((PVar "constructors") (PVar "inputs") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") PWild (PVar "impls") PWild (PVar "facts"))) (PVar "req")) (EBlock (DoLet false false (PTuple (PVar "source") (PVar "hostKeys") PWild) (EApp (EApp (EApp (EApp (EVar "wasmDemandOf") (EApp (EVar "requirementFacts") (EVar "req"))) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "requirementHostRows") (EVar "req")))) (EVar "omEmpty"))) (EVar "groups")) (EVar "impls"))) (DoLet false false (PVar "js") (EApp (EApp (EVar "map") (EVar "jsImportOf")) (EApp (EVar "requirementHostRows") (EVar "req")))) (DoLet false false (PVar "str") (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "programUsesStr") (EFieldAccess (EVar "facts") "factExterns")) (EVar "groups")) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseStr"))) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseFloat")))) (DoLet false false (PVar "ctx") (EApp (EApp (EVar "wasmTypeContext") (EFieldAccess (EVar "inputs") "ctorFloatFields")) (EVar "cp"))) (DoLet false false (PVar "clos") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "bindUsesClosures") (EFieldAccess (EVar "ctx") "fnNames")) (EVar "ctorArs"))) (EVar "groups"))) (DoLet false false (PVar "refMode") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "clos") (EVar "str")) (EApp (EApp (EVar "holdsReferences") (EVar "source")) (EVar "cp"))) (EApp (EVar "isNonEmptyL") (EVar "hostKeys"))) (EApp (EVar "isNonEmptyL") (EVar "js")))) (DoLet false false (PVar "walk") (ERecordCreate "HelperWalk" ((fa "types" (EVar "ctx")) (fa "refMode" (EVar "refMode")) (fa "strings" (EVar "str"))))) (DoLet false false (PVar "wide") (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseI64"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "need") (EVar "emptyHelpers")) (ELit (LString "ioRuntimeLines")))) (DoLet false false (PVar "roots") (EIf (EVar "clos") (EApp (EApp (EVar "need") (EVar "roots")) (ELit (LString "closApplyLines"))) (EVar "roots"))) (DoLet false false (PVar "roots") (EIf (EVar "refMode") (EApp (EApp (EApp (EApp (EApp (EVar "sourceRoots") (EVar "source")) (EVar "str")) (EVar "hostKeys")) (EVar "js")) (EVar "roots")) (EVar "roots"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "closeHelpers") (EVar "wide")) (EApp (EApp (EApp (EVar "programHelpers") (EVar "walk")) (EVar "cp")) (EVar "roots")))) (DoLet false false (PVar "census") (EIf (EVar "refMode") (EVar "closed") (EApp (EApp (EVar "closeHelpers") (EVar "wide")) (EApp (EApp (EApp (EVar "bodyHelpers") (ERecordUpdate (EVar "walk") ((fa "refMode" (EVar "True"))))) (EVar "cp")) (EVar "closed"))))) (DoLet false false (PVar "families") (EApp (EVar "catalogFamilies") (EVar "req"))) (DoLet false false (PVar "renderClos") (EApp (EApp (EVar "omHasKey") (ELit (LString "closApplyLines"))) (EFieldAccess (EVar "closed") "helpers"))) (DoLet false false (PVar "representation") (EApp (EApp (EApp (EVar "representationOf") (EVar "source")) (EVar "str")) (EVar "closed"))) (DoExpr (ERecordCreate "WasmDemandPlan" ((fa "sourceDemand" (EVar "source")) (fa "sourceHostKeys" (EVar "hostKeys")) (fa "jsImports" (EVar "js")) (fa "useRef" (EVar "refMode")) (fa "useClos" (EVar "renderClos")) (fa "stringOps" (EVar "str")) (fa "representation" (EVar "representation")) (fa "representationTypes" (EIf (EVar "refMode") (EApp (EApp (EApp (EApp (EVar "physicalTypes") (EVar "constructors")) (EVar "cp")) (EVar "renderClos")) (EVar "representation")) (EListLit (ELit (LString "boxint")) (ELit (LString "float"))))) (fa "helpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "closed") "helpers"))) (fa "intHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "closed") "ints"))) (fa "censusHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "census") "helpers"))) (fa "censusIntHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "census") "ints"))) (fa "siteRuntime" (EFieldAccess (EVar "closed") "site")) (fa "nonexhaustiveRuntime" (EFieldAccess (EVar "closed") "nonexh")) (fa "imports" (EApp (EApp (EApp (EVar "physicalImports") (EVar "closed")) (EVar "hostKeys")) (EVar "js"))) (fa "catalogFamilies" (EVar "families")) (fa "fnValues" (EApp (EApp (EVar "fnValueUses") (EApp (EApp (EVar "selectedFallthroughSymbols") (EVar "req")) (EVar "families"))) (EVar "cp"))) (fa "methodSlotTypes" (EApp (EApp (EVar "map") (EVar "slotTypeName")) (EApp (EVar "slotTypeArities") (EVar "cp")))) (fa "closureUse" (EVar "everyClosureUse")))))))
(DTypeSig false "jsImportOf" (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))) (TyCon "JsImport")))
(DFunDef false "jsImportOf" ((PTuple (PVar "symbol") (PTuple (PVar "host") (PTuple (PVar "params") (PVar "result"))))) (ERecordCreate "JsImport" ((fa "medakaName" (EVar "symbol")) (fa "jsName" (EVar "host")) (fa "params" (EVar "params")) (fa "result" (EVar "result")))))
(DTypeSig false "holdsReferences" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "CProgram") (TyCon "Bool"))))
(DFunDef false "holdsReferences" ((PVar "source") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") PWild (PVar "impls") PWild PWild)) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "programUsesAdt") (EVar "groups")) (EVar "ctorArs")) (EApp (EVar "isNonEmptyL") (EVar "impls"))) (EFieldAccess (EVar "source") "refBox")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "source") "tupleArities"))) (EApp (EApp (EVar "any") (EApp (EVar "hasUse") (EVar "source"))) (EListLit (EVar "UseList") (EVar "UseArray") (EVar "UseRng") (EVar "UseHash") (EVar "UseFloat") (EVar "UseU64") (EVar "UseI64") (EVar "UseStrSearch") (EVar "UseCharClass") (EVar "UseReadJob")))) (EApp (EApp (EVar "any") (EVar "bindCallsMethod")) (EVar "groups"))))
(DTypeSig true "censusWasmDemand" (TyFun (TyCon "WasmDemandPlan") (TyCon "WasmDemandPlan")))
(DFunDef false "censusWasmDemand" ((PVar "plan")) (ERecordUpdate (EVar "plan") ((fa "helpers" (EFieldAccess (EVar "plan") "censusHelpers")) (fa "intHelpers" (EFieldAccess (EVar "plan") "censusIntHelpers")))))
(DTypeSig false "representationOf" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyCon "WasmDemand")))))
(DFunDef false "representationOf" ((PVar "source") (PVar "str") (PVar "acc")) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EVar "flatMap") (EVar "helperTypes")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers")))) (DoLet false false (PVar "uses") (EIf (EBinOp "||" (EBinOp "||" (EVar "str") (EApp (EApp (EVar "contains") (ELit (LString "str"))) (EVar "types"))) (EApp (EApp (EVar "contains") (ELit (LString "u8arr"))) (EVar "types"))) (EApp (EApp (EVar "addUse") (EFieldAccess (EVar "source") "uses")) (EVar "UseStr")) (EFieldAccess (EVar "source") "uses"))) (DoLet false false (PVar "uses") (EIf (EApp (EApp (EVar "contains") (ELit (LString "arr"))) (EVar "types")) (EApp (EApp (EVar "addUse") (EVar "uses")) (EVar "UseArray")) (EVar "uses"))) (DoLet false false (PVar "uses") (EIf (EBinOp "||" (EFieldAccess (EVar "acc") "patternList") (EApp (EApp (EVar "contains") (ELit (LString "C_Cons"))) (EVar "types"))) (EApp (EApp (EVar "addUse") (EVar "uses")) (EVar "UseList")) (EVar "uses"))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EFieldAccess (EVar "source") "tupleArities"))) (EVar "omEmpty"))) (DoLet false false (PVar "extraTuples") (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "acc") "patternTuples"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "patternTuples")))) (DoExpr (ERecordUpdate (EVar "source") ((fa "uses" (EVar "uses")) (fa "refBox" (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "source") "refBox") (EFieldAccess (EVar "acc") "refRead")) (EApp (EApp (EVar "contains") (ELit (LString "refbox"))) (EVar "types")))) (fa "tupleArities" (EBinOp "++" (EFieldAccess (EVar "source") "tupleArities") (EVar "extraTuples"))))))))
(DTypeSig true "reservedTypeRootName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "reservedTypeRootName" ((PVar "name")) (EBinOp "++" (ELit (LString "T_")) (EApp (EVar "injectiveIdent") (EVar "name"))))
(DTypeSig false "physicalTypes" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyFun (TyCon "Bool") (TyFun (TyCon "WasmDemand") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "physicalTypes" ((PVar "constructors") (PAs "cp" (PCon "CProgram" PWild PWild (PVar "ctorTypes") PWild PWild PWild)) (PVar "clos") (PVar "rep")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "boxint")) (ELit (LString "float")) (ELit (LString "dictarr")) (ELit (LString "slotarr")) (ELit (LString "dict")) (ELit (LString "T_Option")) (ELit (LString "C_Some")) (ELit (LString "T_Result")) (ELit (LString "C_Ok")) (ELit (LString "C_Err")) (ELit (LString "T_Ordering"))) (EApp (EApp (EVar "map") (EVar "slotTypeName")) (EApp (EVar "slotTypeArities") (EVar "cp")))) (EIf (EVar "clos") (EVar "closPhysicalTypes") (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseStr")) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseList")) (EListLit (ELit (LString "T_List")) (ELit (LString "C_Cons"))) (EListLit))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EListLit (EApp (EVar "reservedTypeRootName") (EBinOp "++" (ELit (LString "$Tuple")) (EApp (EVar "intToString") (EVar "n")))) (EBinOp "++" (ELit (LString "C_Tup")) (EApp (EVar "intToString") (EVar "n")))))) (EFieldAccess (EVar "rep") "tupleArities"))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseArray")) (EListLit (ELit (LString "arr"))) (EListLit))) (EIf (EFieldAccess (EVar "rep") "refBox") (EListLit (ELit (LString "refbox"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseU64")) (EListLit (ELit (LString "u64"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseI64")) (EListLit (ELit (LString "i64"))) (EListLit))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "ctor") (PVar "ty"))) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "ty")) (EListLit (ELit (LString "Option")) (ELit (LString "Result")) (ELit (LString "Ordering")))) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredRuntimeType") (EVar "constructors")) (EVar "ty")))) (EListLit) (EBinOp "++" (EListLit (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserType") (EVar "ty")))) (EIf (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "declaredCtorArity") (EVar "constructors")) (EVar "ctor"))) (ELit (LInt 0))) (EListLit (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WConstructorType") (EVar "ctor")))) (EListLit)))))) (EVar "ctorTypes")))) (EVar "omEmpty"))))
(DTypeSig true "slotTypeMax" (TyCon "Int"))
(DFunDef false "slotTypeMax" () (ELit (LInt 64)))
(DTypeSig false "slotTypeArities" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "slotTypeArities" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") (PVar "mctx") (PVar "facts"))) (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "impls")) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "bindCallsMethod")) (EVar "binds")))) (EListLit) (EBlock (DoLet false false (PVar "contexts") (EApp (EApp (EVar "omFromPairs") (EVar "mctx")) (EVar "omEmpty"))) (DoLet false false (PVar "arities") (EApp (EApp (EVar "map") (EApp (EVar "slotArityOfFact") (EVar "contexts"))) (EFieldAccess (EVar "facts") "factMethodResults"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "n")))) (EVar "arities")))) (ERangeList (ELit (LInt 1)) (EVar "slotTypeMax") true))))))
(DTypeSig false "bindCallsMethod" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "bindCallsMethod" () (EApp (EApp (EVar "CW.foldBindBodies") (ELam ((PVar "seen") (PVar "e")) (EBinOp "||" (EVar "seen") (EApp (EVar "isMethodRef") (EVar "e"))))) (EVar "False")))
(DTypeSig false "isMethodRef" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isMethodRef" ((PCon "CMethod" PWild PWild)) (EVar "True"))
(DFunDef false "isMethodRef" (PWild) (EVar "False"))
(DTypeSig false "slotArityOfFact" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "MethodResultFact") (TyCon "Int"))))
(DFunDef false "slotArityOfFact" ((PVar "contexts") (PVar "row")) (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "ifaceMethodArityKey") (EFieldAccess (EVar "row") "iface")) (EFieldAccess (EVar "row") "method"))) (EVar "contexts")))) (EFieldAccess (EVar "row") "valueArity")))
(DTypeSig false "addUse" (TyFun (TyApp (TyCon "List") (TyCon "WasmUse")) (TyFun (TyCon "WasmUse") (TyApp (TyCon "List") (TyCon "WasmUse")))))
(DFunDef false "addUse" ((PVar "uses") (PVar "use")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "use")))) (EVar "uses")) (EVar "uses") (EBinOp "::" (EVar "use") (EVar "uses"))))
(DTypeSig false "physicalImports" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "JsImport")) (TyApp (TyCon "List") (TyCon "PlannedImport"))))))
(DFunDef false "physicalImports" ((PVar "acc") (PVar "sourceKeys") (PVar "js")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "sourceKeys") (EApp (EVar "helperHostKeys") (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers"))))) (EVar "omEmpty")))) (DoLet false false (PVar "first") (EBinOp "++" (EListLit (ELit (LString "mdk_write_byte"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_float_fmt"))) (EVar "keys")) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte"))) (EListLit)))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "filterList") (ELam ((PVar "k")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "k")) (EListLit (ELit (LString "mdk_write_byte")) (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte")) (ELit (LString "mdk_write_err_byte"))))))) (EVar "keys"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "plannedEnv")) (EBinOp "++" (EVar "first") (EVar "rest"))) (EApp (EApp (EVar "map") (EVar "plannedJs")) (EVar "js"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_write_err_byte"))) (EVar "keys")) (EListLit (EApp (EVar "plannedEnv") (ELit (LString "mdk_write_err_byte")))) (EListLit))))))
(DTypeSig true "validateWasmDemand" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "WasmDemandInputs") (TyFun (TyCon "CProgram") (TyFun (TyCon "ExternRequirements") (TyFun (TyCon "WasmDemandPlan") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "validateWasmDemand" ((PVar "constructors") (PVar "inputs") (PVar "cp") (PVar "requirements") (PVar "actual")) (EBlock (DoLet false false (PVar "expected") (EApp (EApp (EApp (EApp (EVar "planWasmDemand") (EVar "constructors")) (EVar "inputs")) (EVar "cp")) (EVar "requirements"))) (DoLet false true (PVar "importKeys") (ELam ((PVar "plan")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "namespace"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "field"))) (ELit (LString ""))))) (EFieldAccess (EVar "plan") "imports")))) (DoLet false true (PVar "families") (ELam ((PVar "plan")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "family"))) (ETuple (EVar "key") (EApp (EVar "wasmFamilyTag") (EVar "family"))))) (EFieldAccess (EVar "plan") "catalogFamilies")))) (DoLet false false (PVar "missingHelpers") (EApp (EApp (EVar "notIn") (EFieldAccess (EVar "actual") "helpers")) (EFieldAccess (EVar "expected") "helpers"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "mismatch") (EBinOp "/=" (EApp (EVar "omKeys") (EFieldAccess (EVar "expected") "fnValues")) (EApp (EVar "omKeys") (EFieldAccess (EVar "actual") "fnValues")))) (ELit (LString "wasm-function-value-demand-mismatch"))) (EApp (EApp (EVar "mismatch") (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "useRef") (EFieldAccess (EVar "actual") "useRef")) (EBinOp "/=" (EFieldAccess (EVar "expected") "useClos") (EFieldAccess (EVar "actual") "useClos"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "stringOps") (EFieldAccess (EVar "actual") "stringOps")))) (ELit (LString "wasm-mode-mismatch")))) (EApp (EApp (EVar "mismatch") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "sourceDemand") (EFieldAccess (EVar "actual") "sourceDemand")) (EBinOp "/=" (EFieldAccess (EVar "expected") "representation") (EFieldAccess (EVar "actual") "representation"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "intHelpers") (EFieldAccess (EVar "actual") "intHelpers"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "siteRuntime") (EFieldAccess (EVar "actual") "siteRuntime"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "nonexhaustiveRuntime") (EFieldAccess (EVar "actual") "nonexhaustiveRuntime")))) (ELit (LString "missing-wasm-helper-prerequisite: physical branches")))) (EApp (EApp (EVar "mismatch") (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "censusHelpers") (EFieldAccess (EVar "actual") "censusHelpers")) (EBinOp "/=" (EFieldAccess (EVar "expected") "censusIntHelpers") (EFieldAccess (EVar "actual") "censusIntHelpers")))) (ELit (LString "wasm-census-demand-mismatch")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "missing-wasm-type-prerequisite: ")) (EVar "$sec$s")))) (EApp (EApp (EVar "notIn") (EFieldAccess (EVar "actual") "representationTypes")) (EFieldAccess (EVar "expected") "representationTypes")))) (EApp (EApp (EVar "mismatch") (EBinOp "/=" (EFieldAccess (EVar "expected") "representationTypes") (EFieldAccess (EVar "actual") "representationTypes"))) (ELit (LString "wasm-representation-types-mismatch")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "missing-wasm-helper-prerequisite: ")) (EVar "$sec$s")))) (EVar "missingHelpers"))) (EApp (EApp (EVar "mismatch") (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "missingHelpers")) (EBinOp "/=" (EFieldAccess (EVar "expected") "helpers") (EFieldAccess (EVar "actual") "helpers")))) (ELit (LString "unexpected-wasm-helper")))) (EApp (EApp (EVar "mismatch") (EBinOp "/=" (EApp (EVar "families") (EVar "expected")) (EApp (EVar "families") (EVar "actual")))) (ELit (LString "wasm-catalog-disposition-mismatch")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "missing-wasm-host-key: ")) (EVar "$sec$s")))) (EApp (EApp (EVar "notIn") (EApp (EVar "importKeys") (EVar "actual"))) (EApp (EVar "importKeys") (EVar "expected"))))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "unexpected-wasm-host-key: ")) (EVar "$sec$s")))) (EApp (EApp (EVar "notIn") (EApp (EVar "importKeys") (EVar "expected"))) (EApp (EVar "importKeys") (EVar "actual"))))) (EApp (EApp (EVar "mismatch") (EBinOp "/=" (EFieldAccess (EVar "expected") "imports") (EFieldAccess (EVar "actual") "imports"))) (ELit (LString "wasm-import-order")))) (EApp (EApp (EVar "mismatch") (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "sourceHostKeys") (EFieldAccess (EVar "actual") "sourceHostKeys")) (EBinOp "/=" (EFieldAccess (EVar "expected") "jsImports") (EFieldAccess (EVar "actual") "jsImports")))) (ELit (LString "wasm-source-demand-mismatch")))))))
(DTypeSig false "mismatch" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mismatch" ((PVar "differs") (PVar "code")) (EIf (EVar "differs") (EListLit (EVar "code")) (EListLit)))
(DTypeSig false "notIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "notIn" ((PVar "held") (PVar "wanted")) (EBlock (DoLet false false (PVar "heldNames") (EApp (EApp (EVar "omFromNames") (EVar "held")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "heldNames"))))) (EVar "wanted")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "everyClosureUse" false) (mem "slotTypeName" false))))
(DUse false (UseGroup ("backend" "wasm_fn_values") ((mem "fnValueUses" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "declaredRuntimeType" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CExpr" true) (mem "ifaceMethodArityKey" false) (mem "MethodResultFact" true))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "ExternRequirements" false) (mem "RequirementBinding" true) (mem "requirementHostRows" false) (mem "requirementFacts" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmUse" true) (mem "WasmFamily" true) (mem "wasmFamily" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "TrmcVerdicts" false) (mem "DispGroup" false))))
(DUse false (UseAlias ("ir" "core_walk") "CW"))
(DUse false (UseGroup ("types" "private_mangle") ((mem "injectiveIdent" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omFromNames" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "contains" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "anyList" false))))
(DUse false (UseGroup ("backend" "wasm_demand_plan") ((mem "WasmDemandPlan" true) (mem "wasmFamilyTag" false))))
(DUse false (UseGroup ("backend" "wasm_helper_demand") ((mem "HelperAcc" true) (mem "HelperWalk" true) (mem "bodyHelpers" false) (mem "closeHelpers" false) (mem "emptyHelpers" false) (mem "need" false) (mem "programHelpers" false) (mem "sourceRoots" false))))
(DUse false (UseGroup ("backend" "wasm_helper_manifest") ((mem "closPhysicalTypes" false) (mem "helperHostKeys" false) (mem "helperTypes" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true) (mem "PlannedImport" true) (mem "plannedEnv" false) (mem "plannedJs" false))))
(DUse false (UseGroup ("backend" "wasm_program_modes") ((mem "bindUsesClosures" false) (mem "programUsesAdt" false) (mem "programUsesStr" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "envEmpty" false))))
(DUse false (UseGroup ("backend" "wasm_source_demand") ((mem "WasmDemand" true) (mem "hasUse" false) (mem "wasmDemandOf" false))))
(DUse false (UseGroup ("backend" "wasm_static_types") ((mem "wasmTypeContext" false))))
(DData Public "WasmDemandInputs" () ((variant "WasmDemandInputs" (ConNamed (field "ctorFloatFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "trmcVerdicts" (TyCon "TrmcVerdicts")) (field "dispatchGroups" (TyApp (TyCon "List") (TyCon "DispGroup")))))) ())
(DTypeSig false "catalogFamilies" (TyFun (TyCon "ExternRequirements") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily")))))
(DFunDef false "catalogFamilies" ((PVar "req")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "selectedBinding") (arm (PCon "RuntimeRequirement" (PVar "key")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "family")) (ETuple (EVar "key") (EVar "family")))) (EApp (EVar "wasmFamily") (EVar "key")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "req") "rows")))
(DTypeSig false "selectedFallthroughSymbols" (TyFun (TyCon "ExternRequirements") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "selectedFallthroughSymbols" ((PVar "requirements") (PVar "families")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "omFromPairs") (EVar "families")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "selected") (PVar "row")) (EMatch (EFieldAccess (EVar "row") "selectedBinding") (arm (PCon "RuntimeRequirement" (PVar "key")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EMethodRef "index")) (arm (PCon "Some" (PCon "WasmFallthrough")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EFieldAccess (EVar "row") "declaration") "symbol")) (ELit LUnit)) (EVar "selected"))) (arm PWild () (EVar "selected")))) (arm (PCon "ForeignRequirement" PWild PWild) () (EVar "selected"))))) (EVar "omEmpty")) (EFieldAccess (EVar "requirements") "rows")))))
(DTypeSig true "planWasmDemand" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "WasmDemandInputs") (TyFun (TyCon "CProgram") (TyFun (TyCon "ExternRequirements") (TyCon "WasmDemandPlan"))))))
(DFunDef false "planWasmDemand" ((PVar "constructors") (PVar "inputs") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") PWild (PVar "impls") PWild (PVar "facts"))) (PVar "req")) (EBlock (DoLet false false (PTuple (PVar "source") (PVar "hostKeys") PWild) (EApp (EApp (EApp (EApp (EVar "wasmDemandOf") (EApp (EVar "requirementFacts") (EVar "req"))) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "requirementHostRows") (EVar "req")))) (EVar "omEmpty"))) (EVar "groups")) (EVar "impls"))) (DoLet false false (PVar "js") (EApp (EApp (EMethodRef "map") (EVar "jsImportOf")) (EApp (EVar "requirementHostRows") (EVar "req")))) (DoLet false false (PVar "str") (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "programUsesStr") (EFieldAccess (EVar "facts") "factExterns")) (EVar "groups")) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseStr"))) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseFloat")))) (DoLet false false (PVar "ctx") (EApp (EApp (EVar "wasmTypeContext") (EFieldAccess (EVar "inputs") "ctorFloatFields")) (EVar "cp"))) (DoLet false false (PVar "clos") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "bindUsesClosures") (EFieldAccess (EVar "ctx") "fnNames")) (EVar "ctorArs"))) (EVar "groups"))) (DoLet false false (PVar "refMode") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "clos") (EVar "str")) (EApp (EApp (EVar "holdsReferences") (EVar "source")) (EVar "cp"))) (EApp (EVar "isNonEmptyL") (EVar "hostKeys"))) (EApp (EVar "isNonEmptyL") (EVar "js")))) (DoLet false false (PVar "walk") (ERecordCreate "HelperWalk" ((fa "types" (EVar "ctx")) (fa "refMode" (EVar "refMode")) (fa "strings" (EVar "str"))))) (DoLet false false (PVar "wide") (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseI64"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "need") (EVar "emptyHelpers")) (ELit (LString "ioRuntimeLines")))) (DoLet false false (PVar "roots") (EIf (EVar "clos") (EApp (EApp (EVar "need") (EVar "roots")) (ELit (LString "closApplyLines"))) (EVar "roots"))) (DoLet false false (PVar "roots") (EIf (EVar "refMode") (EApp (EApp (EApp (EApp (EApp (EVar "sourceRoots") (EVar "source")) (EVar "str")) (EVar "hostKeys")) (EVar "js")) (EVar "roots")) (EVar "roots"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "closeHelpers") (EVar "wide")) (EApp (EApp (EApp (EVar "programHelpers") (EVar "walk")) (EVar "cp")) (EVar "roots")))) (DoLet false false (PVar "census") (EIf (EVar "refMode") (EVar "closed") (EApp (EApp (EVar "closeHelpers") (EVar "wide")) (EApp (EApp (EApp (EVar "bodyHelpers") (ERecordUpdate (EVar "walk") ((fa "refMode" (EVar "True"))))) (EVar "cp")) (EVar "closed"))))) (DoLet false false (PVar "families") (EApp (EVar "catalogFamilies") (EVar "req"))) (DoLet false false (PVar "renderClos") (EApp (EApp (EVar "omHasKey") (ELit (LString "closApplyLines"))) (EFieldAccess (EVar "closed") "helpers"))) (DoLet false false (PVar "representation") (EApp (EApp (EApp (EVar "representationOf") (EVar "source")) (EVar "str")) (EVar "closed"))) (DoExpr (ERecordCreate "WasmDemandPlan" ((fa "sourceDemand" (EVar "source")) (fa "sourceHostKeys" (EVar "hostKeys")) (fa "jsImports" (EVar "js")) (fa "useRef" (EVar "refMode")) (fa "useClos" (EVar "renderClos")) (fa "stringOps" (EVar "str")) (fa "representation" (EVar "representation")) (fa "representationTypes" (EIf (EVar "refMode") (EApp (EApp (EApp (EApp (EVar "physicalTypes") (EVar "constructors")) (EVar "cp")) (EVar "renderClos")) (EVar "representation")) (EListLit (ELit (LString "boxint")) (ELit (LString "float"))))) (fa "helpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "closed") "helpers"))) (fa "intHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "closed") "ints"))) (fa "censusHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "census") "helpers"))) (fa "censusIntHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "census") "ints"))) (fa "siteRuntime" (EFieldAccess (EVar "closed") "site")) (fa "nonexhaustiveRuntime" (EFieldAccess (EVar "closed") "nonexh")) (fa "imports" (EApp (EApp (EApp (EVar "physicalImports") (EVar "closed")) (EVar "hostKeys")) (EVar "js"))) (fa "catalogFamilies" (EVar "families")) (fa "fnValues" (EApp (EApp (EVar "fnValueUses") (EApp (EApp (EVar "selectedFallthroughSymbols") (EVar "req")) (EVar "families"))) (EVar "cp"))) (fa "methodSlotTypes" (EApp (EApp (EMethodRef "map") (EVar "slotTypeName")) (EApp (EVar "slotTypeArities") (EVar "cp")))) (fa "closureUse" (EVar "everyClosureUse")))))))
(DTypeSig false "jsImportOf" (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))) (TyCon "JsImport")))
(DFunDef false "jsImportOf" ((PTuple (PVar "symbol") (PTuple (PVar "host") (PTuple (PVar "params") (PVar "result"))))) (ERecordCreate "JsImport" ((fa "medakaName" (EVar "symbol")) (fa "jsName" (EVar "host")) (fa "params" (EVar "params")) (fa "result" (EVar "result")))))
(DTypeSig false "holdsReferences" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "CProgram") (TyCon "Bool"))))
(DFunDef false "holdsReferences" ((PVar "source") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") PWild (PVar "impls") PWild PWild)) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "programUsesAdt") (EVar "groups")) (EVar "ctorArs")) (EApp (EVar "isNonEmptyL") (EVar "impls"))) (EFieldAccess (EVar "source") "refBox")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "source") "tupleArities"))) (EApp (EApp (EDictApp "any") (EApp (EVar "hasUse") (EVar "source"))) (EListLit (EVar "UseList") (EVar "UseArray") (EVar "UseRng") (EVar "UseHash") (EVar "UseFloat") (EVar "UseU64") (EVar "UseI64") (EVar "UseStrSearch") (EVar "UseCharClass") (EVar "UseReadJob")))) (EApp (EApp (EDictApp "any") (EVar "bindCallsMethod")) (EVar "groups"))))
(DTypeSig true "censusWasmDemand" (TyFun (TyCon "WasmDemandPlan") (TyCon "WasmDemandPlan")))
(DFunDef false "censusWasmDemand" ((PVar "plan")) (ERecordUpdate (EVar "plan") ((fa "helpers" (EFieldAccess (EVar "plan") "censusHelpers")) (fa "intHelpers" (EFieldAccess (EVar "plan") "censusIntHelpers")))))
(DTypeSig false "representationOf" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyCon "WasmDemand")))))
(DFunDef false "representationOf" ((PVar "source") (PVar "str") (PVar "acc")) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EDictApp "flatMap") (EVar "helperTypes")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers")))) (DoLet false false (PVar "uses") (EIf (EBinOp "||" (EBinOp "||" (EVar "str") (EApp (EApp (EVar "contains") (ELit (LString "str"))) (EVar "types"))) (EApp (EApp (EVar "contains") (ELit (LString "u8arr"))) (EVar "types"))) (EApp (EApp (EVar "addUse") (EFieldAccess (EVar "source") "uses")) (EVar "UseStr")) (EFieldAccess (EVar "source") "uses"))) (DoLet false false (PVar "uses") (EIf (EApp (EApp (EVar "contains") (ELit (LString "arr"))) (EVar "types")) (EApp (EApp (EVar "addUse") (EVar "uses")) (EVar "UseArray")) (EVar "uses"))) (DoLet false false (PVar "uses") (EIf (EBinOp "||" (EFieldAccess (EVar "acc") "patternList") (EApp (EApp (EVar "contains") (ELit (LString "C_Cons"))) (EVar "types"))) (EApp (EApp (EVar "addUse") (EVar "uses")) (EVar "UseList")) (EVar "uses"))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EFieldAccess (EVar "source") "tupleArities"))) (EVar "omEmpty"))) (DoLet false false (PVar "extraTuples") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "acc") "patternTuples"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "patternTuples")))) (DoExpr (ERecordUpdate (EVar "source") ((fa "uses" (EVar "uses")) (fa "refBox" (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "source") "refBox") (EFieldAccess (EVar "acc") "refRead")) (EApp (EApp (EVar "contains") (ELit (LString "refbox"))) (EVar "types")))) (fa "tupleArities" (EBinOp "++" (EFieldAccess (EVar "source") "tupleArities") (EVar "extraTuples"))))))))
(DTypeSig true "reservedTypeRootName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "reservedTypeRootName" ((PVar "name")) (EBinOp "++" (ELit (LString "T_")) (EApp (EVar "injectiveIdent") (EVar "name"))))
(DTypeSig false "physicalTypes" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyFun (TyCon "Bool") (TyFun (TyCon "WasmDemand") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "physicalTypes" ((PVar "constructors") (PAs "cp" (PCon "CProgram" PWild PWild (PVar "ctorTypes") PWild PWild PWild)) (PVar "clos") (PVar "rep")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "boxint")) (ELit (LString "float")) (ELit (LString "dictarr")) (ELit (LString "slotarr")) (ELit (LString "dict")) (ELit (LString "T_Option")) (ELit (LString "C_Some")) (ELit (LString "T_Result")) (ELit (LString "C_Ok")) (ELit (LString "C_Err")) (ELit (LString "T_Ordering"))) (EApp (EApp (EMethodRef "map") (EVar "slotTypeName")) (EApp (EVar "slotTypeArities") (EVar "cp")))) (EIf (EVar "clos") (EVar "closPhysicalTypes") (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseStr")) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseList")) (EListLit (ELit (LString "T_List")) (ELit (LString "C_Cons"))) (EListLit))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EListLit (EApp (EVar "reservedTypeRootName") (EBinOp "++" (ELit (LString "$Tuple")) (EApp (EVar "intToString") (EVar "n")))) (EBinOp "++" (ELit (LString "C_Tup")) (EApp (EVar "intToString") (EVar "n")))))) (EFieldAccess (EVar "rep") "tupleArities"))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseArray")) (EListLit (ELit (LString "arr"))) (EListLit))) (EIf (EFieldAccess (EVar "rep") "refBox") (EListLit (ELit (LString "refbox"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseU64")) (EListLit (ELit (LString "u64"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseI64")) (EListLit (ELit (LString "i64"))) (EListLit))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "ctor") (PVar "ty"))) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "ty")) (EListLit (ELit (LString "Option")) (ELit (LString "Result")) (ELit (LString "Ordering")))) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredRuntimeType") (EVar "constructors")) (EVar "ty")))) (EListLit) (EBinOp "++" (EListLit (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserType") (EVar "ty")))) (EIf (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "declaredCtorArity") (EVar "constructors")) (EVar "ctor"))) (ELit (LInt 0))) (EListLit (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WConstructorType") (EVar "ctor")))) (EListLit)))))) (EVar "ctorTypes")))) (EVar "omEmpty"))))
(DTypeSig true "slotTypeMax" (TyCon "Int"))
(DFunDef false "slotTypeMax" () (ELit (LInt 64)))
(DTypeSig false "slotTypeArities" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "slotTypeArities" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") (PVar "mctx") (PVar "facts"))) (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "impls")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "bindCallsMethod")) (EVar "binds")))) (EListLit) (EBlock (DoLet false false (PVar "contexts") (EApp (EApp (EVar "omFromPairs") (EVar "mctx")) (EVar "omEmpty"))) (DoLet false false (PVar "arities") (EApp (EApp (EMethodRef "map") (EApp (EVar "slotArityOfFact") (EVar "contexts"))) (EFieldAccess (EVar "facts") "factMethodResults"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "n")))) (EVar "arities")))) (ERangeList (ELit (LInt 1)) (EVar "slotTypeMax") true))))))
(DTypeSig false "bindCallsMethod" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "bindCallsMethod" () (EApp (EApp (EVar "CW.foldBindBodies") (ELam ((PVar "seen") (PVar "e")) (EBinOp "||" (EVar "seen") (EApp (EVar "isMethodRef") (EVar "e"))))) (EVar "False")))
(DTypeSig false "isMethodRef" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isMethodRef" ((PCon "CMethod" PWild PWild)) (EVar "True"))
(DFunDef false "isMethodRef" (PWild) (EVar "False"))
(DTypeSig false "slotArityOfFact" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "MethodResultFact") (TyCon "Int"))))
(DFunDef false "slotArityOfFact" ((PVar "contexts") (PVar "row")) (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "ifaceMethodArityKey") (EFieldAccess (EVar "row") "iface")) (EFieldAccess (EVar "row") "method"))) (EVar "contexts")))) (EFieldAccess (EVar "row") "valueArity")))
(DTypeSig false "addUse" (TyFun (TyApp (TyCon "List") (TyCon "WasmUse")) (TyFun (TyCon "WasmUse") (TyApp (TyCon "List") (TyCon "WasmUse")))))
(DFunDef false "addUse" ((PVar "uses") (PVar "use")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "use")))) (EVar "uses")) (EVar "uses") (EBinOp "::" (EVar "use") (EVar "uses"))))
(DTypeSig false "physicalImports" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "JsImport")) (TyApp (TyCon "List") (TyCon "PlannedImport"))))))
(DFunDef false "physicalImports" ((PVar "acc") (PVar "sourceKeys") (PVar "js")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "sourceKeys") (EApp (EVar "helperHostKeys") (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers"))))) (EVar "omEmpty")))) (DoLet false false (PVar "first") (EBinOp "++" (EListLit (ELit (LString "mdk_write_byte"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_float_fmt"))) (EVar "keys")) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte"))) (EListLit)))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "filterList") (ELam ((PVar "k")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "k")) (EListLit (ELit (LString "mdk_write_byte")) (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte")) (ELit (LString "mdk_write_err_byte"))))))) (EVar "keys"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "plannedEnv")) (EBinOp "++" (EVar "first") (EVar "rest"))) (EApp (EApp (EMethodRef "map") (EVar "plannedJs")) (EVar "js"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_write_err_byte"))) (EVar "keys")) (EListLit (EApp (EVar "plannedEnv") (ELit (LString "mdk_write_err_byte")))) (EListLit))))))
(DTypeSig true "validateWasmDemand" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "WasmDemandInputs") (TyFun (TyCon "CProgram") (TyFun (TyCon "ExternRequirements") (TyFun (TyCon "WasmDemandPlan") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "validateWasmDemand" ((PVar "constructors") (PVar "inputs") (PVar "cp") (PVar "requirements") (PVar "actual")) (EBlock (DoLet false false (PVar "expected") (EApp (EApp (EApp (EApp (EVar "planWasmDemand") (EVar "constructors")) (EVar "inputs")) (EVar "cp")) (EVar "requirements"))) (DoLet false true (PVar "importKeys") (ELam ((PVar "plan")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "namespace"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "field"))) (ELit (LString ""))))) (EFieldAccess (EVar "plan") "imports")))) (DoLet false true (PVar "families") (ELam ((PVar "plan")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "family"))) (ETuple (EVar "key") (EApp (EVar "wasmFamilyTag") (EVar "family"))))) (EFieldAccess (EVar "plan") "catalogFamilies")))) (DoLet false false (PVar "missingHelpers") (EApp (EApp (EVar "notIn") (EFieldAccess (EVar "actual") "helpers")) (EFieldAccess (EVar "expected") "helpers"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "mismatch") (EBinOp "/=" (EApp (EVar "omKeys") (EFieldAccess (EVar "expected") "fnValues")) (EApp (EVar "omKeys") (EFieldAccess (EVar "actual") "fnValues")))) (ELit (LString "wasm-function-value-demand-mismatch"))) (EApp (EApp (EVar "mismatch") (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "useRef") (EFieldAccess (EVar "actual") "useRef")) (EBinOp "/=" (EFieldAccess (EVar "expected") "useClos") (EFieldAccess (EVar "actual") "useClos"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "stringOps") (EFieldAccess (EVar "actual") "stringOps")))) (ELit (LString "wasm-mode-mismatch")))) (EApp (EApp (EVar "mismatch") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "sourceDemand") (EFieldAccess (EVar "actual") "sourceDemand")) (EBinOp "/=" (EFieldAccess (EVar "expected") "representation") (EFieldAccess (EVar "actual") "representation"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "intHelpers") (EFieldAccess (EVar "actual") "intHelpers"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "siteRuntime") (EFieldAccess (EVar "actual") "siteRuntime"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "nonexhaustiveRuntime") (EFieldAccess (EVar "actual") "nonexhaustiveRuntime")))) (ELit (LString "missing-wasm-helper-prerequisite: physical branches")))) (EApp (EApp (EVar "mismatch") (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "censusHelpers") (EFieldAccess (EVar "actual") "censusHelpers")) (EBinOp "/=" (EFieldAccess (EVar "expected") "censusIntHelpers") (EFieldAccess (EVar "actual") "censusIntHelpers")))) (ELit (LString "wasm-census-demand-mismatch")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "missing-wasm-type-prerequisite: ")) (EVar "$sec$s")))) (EApp (EApp (EVar "notIn") (EFieldAccess (EVar "actual") "representationTypes")) (EFieldAccess (EVar "expected") "representationTypes")))) (EApp (EApp (EVar "mismatch") (EBinOp "/=" (EFieldAccess (EVar "expected") "representationTypes") (EFieldAccess (EVar "actual") "representationTypes"))) (ELit (LString "wasm-representation-types-mismatch")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "missing-wasm-helper-prerequisite: ")) (EVar "$sec$s")))) (EVar "missingHelpers"))) (EApp (EApp (EVar "mismatch") (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "missingHelpers")) (EBinOp "/=" (EFieldAccess (EVar "expected") "helpers") (EFieldAccess (EVar "actual") "helpers")))) (ELit (LString "unexpected-wasm-helper")))) (EApp (EApp (EVar "mismatch") (EBinOp "/=" (EApp (EVar "families") (EVar "expected")) (EApp (EVar "families") (EVar "actual")))) (ELit (LString "wasm-catalog-disposition-mismatch")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "missing-wasm-host-key: ")) (EVar "$sec$s")))) (EApp (EApp (EVar "notIn") (EApp (EVar "importKeys") (EVar "actual"))) (EApp (EVar "importKeys") (EVar "expected"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "unexpected-wasm-host-key: ")) (EVar "$sec$s")))) (EApp (EApp (EVar "notIn") (EApp (EVar "importKeys") (EVar "expected"))) (EApp (EVar "importKeys") (EVar "actual"))))) (EApp (EApp (EVar "mismatch") (EBinOp "/=" (EFieldAccess (EVar "expected") "imports") (EFieldAccess (EVar "actual") "imports"))) (ELit (LString "wasm-import-order")))) (EApp (EApp (EVar "mismatch") (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "sourceHostKeys") (EFieldAccess (EVar "actual") "sourceHostKeys")) (EBinOp "/=" (EFieldAccess (EVar "expected") "jsImports") (EFieldAccess (EVar "actual") "jsImports")))) (ELit (LString "wasm-source-demand-mismatch")))))))
(DTypeSig false "mismatch" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mismatch" ((PVar "differs") (PVar "code")) (EIf (EVar "differs") (EListLit (EVar "code")) (EListLit)))
(DTypeSig false "notIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "notIn" ((PVar "held") (PVar "wanted")) (EBlock (DoLet false false (PVar "heldNames") (EApp (EApp (EVar "omFromNames") (EVar "held")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "heldNames"))))) (EVar "wanted")))))
