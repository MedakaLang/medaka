# META
source_lines=229
stages=DESUGAR,MARK
# SOURCE
-- The head of a WAT module, and the runtime helpers its plan selects: each a block of
-- fixed text.  `helperManifest` (`wasm_helper_manifest.mdk`) states what every block
-- defines and calls, so the registry judges a call of a helper without reading its text.
--
-- The text is assembled as it stands and compared whole, so the order of the lines of a
-- block, and of the blocks (`helperOrder`), is part of the output.

import backend.wasm_demand_plan.{WasmDemandPlan, hasWasmHelper}
import backend.wasm_helper_manifest.{
  HelperManifest(..), helperManifest, helperOrder
}
import backend.wasm_host_imports.{PlannedImport}
import backend.wasm_closures.{closureReach}
import backend.wasm_symbols.{
  SymbolDefect, SymbolRegistry, WasmShape(..), WasmSymbol(..), checkRef,
  defineSymbol
}
import support.symbol_origin.{SymbolOrigin(..)}
import support.util.{filterList}
import backend.wasm_preamble_text.{WatCall}
import backend.wasm_preamble_closures.{closApplyLines}
import backend.wasm_preamble_traps.{
  argCheckRuntimeLines, siteRuntimeLines, stderrWordLines,
  strSliceAtRuntimeLines, trapIntRuntimeLines
}
import backend.wasm_preamble_ints.{
  i64RuntimeLines, intI32RuntimeLines, intRuntimeLines, ioRuntimeLines,
  u64RuntimeLines
}
import backend.wasm_preamble_values.{
  Wide64W(..), appendRuntimeLines, valueAddRuntimeLines,
  valueCmpNumRuntimeLines, valueDivRuntimeLines, valueEqRuntimeLines,
  valueModRuntimeLines, valueMulRuntimeLines, valueSubRuntimeLines
}
import backend.wasm_preamble_strings.{
  ioStrRuntimeLines, stderrRuntimeLines, strConcatRuntimeLines,
  strJoinRuntimeLines, strLeafRuntimeLines, strReverseRuntimeLines,
  strSearchRuntimeLines, strToIntRuntimeLines
}
import backend.wasm_preamble_chars.{
  charClassRuntimeLines, charFromCodeRuntimeLines, strCodecRuntimeLines,
  utf8LossyRuntimeLines
}
import backend.wasm_preamble_floats.{
  floatFixedLines, floatRemRuntimeLines, floatRuntimeLines, floatSigLines,
  floatStrLines
}
import backend.wasm_preamble_random.{
  hashFloatRuntimeLines, hashRuntimeLines, hashStringRuntimeLines,
  randomFloatRuntimeLines, rngRuntimeLines
}
import backend.wasm_preamble_bytes.{byteBlockRuntimeLines}
import backend.wasm_preamble_host.{
  copyFileLines, ioAppendFileLines, ioArgsLines, ioCanonicalizeLines,
  ioCreatePrivateEntryLines, ioCreateSymlinkLines, ioExecutablePathLines,
  ioFetchTextLines, ioFileModeLines, ioFsyncLines, ioGetEnvLines,
  ioIsSymlinkLines, ioListDirLines, ioMakeDirLines, ioMakeTempDirLines,
  ioPathPresenceLines, ioPushGrantLines, ioPushGrantMoreLines, ioPushPathLines,
  ioPushPathMoreLines, ioReadAllBytesLines, ioReadAllLines, ioReadExactlyLines,
  ioReadFileLines, ioReadLineLines, ioReadLinkLines, ioRefusedPanicLines,
  ioRemoveDirLines, ioRemoveFileLines, ioRenameLines, ioResultLines,
  ioSetFileModeLines, ioSetModifiedTimeLines, ioStatFileLines, ioWriteFileLines,
  ioWriteFileModeLines, osEntropyLines, readFileBytesLines, readJobRuntimeLines,
  writeFileBytesLines
}
import backend.wasm_preamble_js.{jsffiArrayLines, jsffiResultStrLines}

export
preambleHeadLines : List String
preambleHeadLines = [
  ";; Medaka WasmGC backend (Stage 2.4c) — emitted WAT.",
  ";; Value rep: WASMGC-DESIGN.md §3 / §8.6.  W2 = scalar i32; W3 = (ref eq) + i31/structs.",
  "(module",
]

export
plannedImportLines : List PlannedImport -> List String
plannedImportLines = map (imp =>
  "  (import \"\{imp.namespace}\" \"\{imp.field}\" (func $\{imp.watSymbol}\{imp.signature}))")

export
plannedHelperLines : WatCall ->
  WatCall ->
  WasmDemandPlan ->
  List (Int, List Int) ->
  List String
plannedHelperLines callW tailW plan files =
  flatMap (plannedHelperBlock callW tailW plan files) (plannedHelpers plan)

-- the helper blocks [plan] selects, in module order
plannedHelpers : WasmDemandPlan -> List String
plannedHelpers plan = filterList (hasWasmHelper plan) helperOrder

-- The registry steps that declare the planned helper blocks' identities: each
-- function a selected block defines, then a reference to each function it
-- calls outside itself, from its manifest row.
export
declarePlannedHelpers : WasmDemandPlan ->
  List (SymbolRegistry -> Result SymbolDefect SymbolRegistry)
declarePlannedHelpers plan =
  flatMap (helperSymbolSteps plan) (plannedHelpers plan)

helperSymbolSteps : WasmDemandPlan ->
  String ->
  List (SymbolRegistry -> Result SymbolDefect SymbolRegistry)
helperSymbolSteps plan name =
  let origin = SymbolOrigin "runtime helper \{name}" "" 0 0
  let manifest = helperManifest plan name
  map
      ((f, params) => defineSymbol (WasmFunc f) (FuncParams params) origin)
      manifest.defines
    ++ map (f => checkRef (WasmFunc f) origin) manifest.calls

-- Complete output materializes these blocks. The census declares their function
-- domain only; it does not emit helper bodies, types or globals.
export
checkPlannedHelperUses : WasmDemandPlan ->
  List (SymbolRegistry -> Result SymbolDefect SymbolRegistry)
checkPlannedHelperUses plan =
  flatMap
    (name =>
      let origin = SymbolOrigin "runtime helper \{name}" "" 0 0
      map
        ((sym, _) => checkRef sym origin)
        (helperManifest plan name).namedUses)
    (plannedHelpers plan)

-- The text of helper block [name] as [plan] selects it.  `helperManifest`
-- (`wasm_helper_manifest.mdk`) states what this text defines and calls.
plannedHelperBlock : WatCall ->
  WatCall ->
  WasmDemandPlan ->
  List (Int, List Int) ->
  String ->
  List String
plannedHelperBlock callW tailW plan files name =
  let wide =
    Wide64W
      (hasWasmHelper plan "u64RuntimeLines")
      (hasWasmHelper plan "i64RuntimeLines")
  match name
    "closApplyLines" =>
      closApplyLines callW tailW (closureReach plan.closureUse)
    "ioRuntimeLines" => ioRuntimeLines callW
    "ioStrRuntimeLines" => ioStrRuntimeLines callW
    "strLeafRuntimeLines" => strLeafRuntimeLines callW
    "strConcatRuntimeLines" => strConcatRuntimeLines
    "appendRuntimeLines" => appendRuntimeLines callW
    "valueEqRuntimeLines" => valueEqRuntimeLines callW wide
    "valueAddRuntimeLines" => valueAddRuntimeLines callW wide
    "valueSubRuntimeLines" => valueSubRuntimeLines callW wide
    "valueMulRuntimeLines" => valueMulRuntimeLines callW wide
    "valueDivRuntimeLines" => valueDivRuntimeLines callW wide
    "valueModRuntimeLines" => valueModRuntimeLines callW wide
    "valueCmpNumRuntimeLines" => valueCmpNumRuntimeLines callW wide
    "u64RuntimeLines" => u64RuntimeLines
    "i64RuntimeLines" => i64RuntimeLines
    "stderrRuntimeLines" => stderrRuntimeLines callW
    "rngRuntimeLines" => rngRuntimeLines callW
    "hashRuntimeLines" => hashRuntimeLines callW
    "hashStringRuntimeLines" => hashStringRuntimeLines
    "floatRemRuntimeLines" => floatRemRuntimeLines
    "floatRuntimeLines" => floatRuntimeLines callW
    "hashFloatRuntimeLines" => hashFloatRuntimeLines callW
    "randomFloatRuntimeLines" => randomFloatRuntimeLines callW
    "floatStrLines" => floatStrLines callW
    "floatFixedLines" => floatFixedLines callW
    "floatSigLines" => floatSigLines callW
    "strSearchRuntimeLines" => strSearchRuntimeLines callW
    "strToIntRuntimeLines" => strToIntRuntimeLines callW
    "strReverseRuntimeLines" => strReverseRuntimeLines
    "strJoinRuntimeLines" => strJoinRuntimeLines
    "strCodecRuntimeLines" => strCodecRuntimeLines callW
    "byteBlockRuntimeLines" => byteBlockRuntimeLines callW
    "charFromCodeRuntimeLines" => charFromCodeRuntimeLines
    "charClassRuntimeLines" => charClassRuntimeLines
    "readJobRuntimeLines" => readJobRuntimeLines
    "ioPushPathLines" => ioPushPathLines callW
    "ioPushPathMoreLines" => ioPushPathMoreLines callW
    "ioPushGrantLines" => ioPushGrantLines callW
    "ioPushGrantMoreLines" => ioPushGrantMoreLines callW
    "ioResultLines" => ioResultLines callW
    "ioRefusedPanicLines" => ioRefusedPanicLines callW
    "ioReadFileLines" => ioReadFileLines callW
    "ioFetchTextLines" => ioFetchTextLines callW
    "ioFileExistsLines" => ioPathPresenceLines "mdk_file_exists" callW
    "ioPathEntryExistsLines" =>
      ioPathPresenceLines "mdk_path_entry_exists" callW
    "ioCanonicalizeLines" => ioCanonicalizeLines callW
    "ioWriteFileLines" => ioWriteFileLines callW
    "ioAppendFileLines" => ioAppendFileLines callW
    "ioRenameLines" => ioRenameLines callW
    "ioListDirLines" => ioListDirLines callW
    "ioStatFileLines" => ioStatFileLines callW
    "ioCreatePrivateEntryLines" => ioCreatePrivateEntryLines callW
    "ioMakeDirLines" => ioMakeDirLines callW
    "ioRemoveFileLines" => ioRemoveFileLines callW
    "ioRemoveDirLines" => ioRemoveDirLines callW
    "ioFsyncLines" => ioFsyncLines callW
    "ioFileModeLines" => ioFileModeLines callW
    "ioWriteFileModeLines" => ioWriteFileModeLines callW
    "ioIsSymlinkLines" => ioIsSymlinkLines callW
    "ioSetFileModeLines" => ioSetFileModeLines callW
    "ioMakeTempDirLines" => ioMakeTempDirLines callW
    "ioReadLinkLines" => ioReadLinkLines callW
    "ioCreateSymlinkLines" => ioCreateSymlinkLines callW
    "ioSetModifiedTimeLines" => ioSetModifiedTimeLines callW
    "ioGetEnvLines" => ioGetEnvLines callW
    "ioReadLineLines" => ioReadLineLines callW
    "ioReadAllLines" => ioReadAllLines callW
    "ioReadAllBytesLines" => ioReadAllBytesLines callW
    "ioReadExactlyLines" => ioReadExactlyLines callW
    "ioExecutablePathLines" => ioExecutablePathLines callW
    "jsffiArrayLines" => jsffiArrayLines callW
    "jsffiResultStrLines" => jsffiResultStrLines callW
    "ioArgsLines" => ioArgsLines callW
    "utf8LossyRuntimeLines" => utf8LossyRuntimeLines callW
    "writeFileBytesLines" => writeFileBytesLines callW
    "osEntropyLines" => osEntropyLines callW
    "copyFileLines" => copyFileLines callW
    "readFileBytesLines" => readFileBytesLines callW
    "stderrWordLines" => stderrWordLines callW
    "trapIntRuntimeLines" => trapIntRuntimeLines callW
    "intRuntimeLines" => intRuntimeLines callW plan.intHelpers
    "siteRuntimeLines" => siteRuntimeLines callW files plan.nonexhaustiveRuntime
    "strSliceAtRuntimeLines" => strSliceAtRuntimeLines callW
    "argCheckRuntimeLines" => argCheckRuntimeLines callW
    "intI32RuntimeLines" => intI32RuntimeLines callW
    _ => panic "internal error: unplanned-wasm-helper: \{name}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_demand_plan") ((mem "WasmDemandPlan" false) (mem "hasWasmHelper" false))))
(DUse false (UseGroup ("backend" "wasm_helper_manifest") ((mem "HelperManifest" true) (mem "helperManifest" false) (mem "helperOrder" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "PlannedImport" false))))
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "closureReach" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "SymbolRegistry" false) (mem "WasmShape" true) (mem "WasmSymbol" true) (mem "checkRef" false) (mem "defineSymbol" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_closures") ((mem "closApplyLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_traps") ((mem "argCheckRuntimeLines" false) (mem "siteRuntimeLines" false) (mem "stderrWordLines" false) (mem "strSliceAtRuntimeLines" false) (mem "trapIntRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_ints") ((mem "i64RuntimeLines" false) (mem "intI32RuntimeLines" false) (mem "intRuntimeLines" false) (mem "ioRuntimeLines" false) (mem "u64RuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_values") ((mem "Wide64W" true) (mem "appendRuntimeLines" false) (mem "valueAddRuntimeLines" false) (mem "valueCmpNumRuntimeLines" false) (mem "valueDivRuntimeLines" false) (mem "valueEqRuntimeLines" false) (mem "valueModRuntimeLines" false) (mem "valueMulRuntimeLines" false) (mem "valueSubRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_strings") ((mem "ioStrRuntimeLines" false) (mem "stderrRuntimeLines" false) (mem "strConcatRuntimeLines" false) (mem "strJoinRuntimeLines" false) (mem "strLeafRuntimeLines" false) (mem "strReverseRuntimeLines" false) (mem "strSearchRuntimeLines" false) (mem "strToIntRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_chars") ((mem "charClassRuntimeLines" false) (mem "charFromCodeRuntimeLines" false) (mem "strCodecRuntimeLines" false) (mem "utf8LossyRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_floats") ((mem "floatFixedLines" false) (mem "floatRemRuntimeLines" false) (mem "floatRuntimeLines" false) (mem "floatSigLines" false) (mem "floatStrLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_random") ((mem "hashFloatRuntimeLines" false) (mem "hashRuntimeLines" false) (mem "hashStringRuntimeLines" false) (mem "randomFloatRuntimeLines" false) (mem "rngRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_bytes") ((mem "byteBlockRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_host") ((mem "copyFileLines" false) (mem "ioAppendFileLines" false) (mem "ioArgsLines" false) (mem "ioCanonicalizeLines" false) (mem "ioCreatePrivateEntryLines" false) (mem "ioCreateSymlinkLines" false) (mem "ioExecutablePathLines" false) (mem "ioFetchTextLines" false) (mem "ioFileModeLines" false) (mem "ioFsyncLines" false) (mem "ioGetEnvLines" false) (mem "ioIsSymlinkLines" false) (mem "ioListDirLines" false) (mem "ioMakeDirLines" false) (mem "ioMakeTempDirLines" false) (mem "ioPathPresenceLines" false) (mem "ioPushGrantLines" false) (mem "ioPushGrantMoreLines" false) (mem "ioPushPathLines" false) (mem "ioPushPathMoreLines" false) (mem "ioReadAllBytesLines" false) (mem "ioReadAllLines" false) (mem "ioReadExactlyLines" false) (mem "ioReadFileLines" false) (mem "ioReadLineLines" false) (mem "ioReadLinkLines" false) (mem "ioRefusedPanicLines" false) (mem "ioRemoveDirLines" false) (mem "ioRemoveFileLines" false) (mem "ioRenameLines" false) (mem "ioResultLines" false) (mem "ioSetFileModeLines" false) (mem "ioSetModifiedTimeLines" false) (mem "ioStatFileLines" false) (mem "ioWriteFileLines" false) (mem "ioWriteFileModeLines" false) (mem "osEntropyLines" false) (mem "readFileBytesLines" false) (mem "readJobRuntimeLines" false) (mem "writeFileBytesLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_js") ((mem "jsffiArrayLines" false) (mem "jsffiResultStrLines" false))))
(DTypeSig true "preambleHeadLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "preambleHeadLines" () (EListLit (ELit (LString ";; Medaka WasmGC backend (Stage 2.4c) — emitted WAT.")) (ELit (LString ";; Value rep: WASMGC-DESIGN.md §3 / §8.6.  W2 = scalar i32; W3 = (ref eq) + i31/structs.")) (ELit (LString "(module"))))
(DTypeSig true "plannedImportLines" (TyFun (TyApp (TyCon "List") (TyCon "PlannedImport")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "plannedImportLines" () (EApp (EVar "map") (ELam ((PVar "imp")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (import \"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "namespace"))) (ELit (LString "\" \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "field"))) (ELit (LString "\" (func $"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "watSymbol"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "signature"))) (ELit (LString "))"))))))
(DTypeSig true "plannedHelperLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "WatCall") (TyFun (TyCon "WasmDemandPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "plannedHelperLines" ((PVar "callW") (PVar "tailW") (PVar "plan") (PVar "files")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "plannedHelperBlock") (EVar "callW")) (EVar "tailW")) (EVar "plan")) (EVar "files"))) (EApp (EVar "plannedHelpers") (EVar "plan"))))
(DTypeSig false "plannedHelpers" (TyFun (TyCon "WasmDemandPlan") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "plannedHelpers" ((PVar "plan")) (EApp (EApp (EVar "filterList") (EApp (EVar "hasWasmHelper") (EVar "plan"))) (EVar "helperOrder")))
(DTypeSig true "declarePlannedHelpers" (TyFun (TyCon "WasmDemandPlan") (TyApp (TyCon "List") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "declarePlannedHelpers" ((PVar "plan")) (EApp (EApp (EVar "flatMap") (EApp (EVar "helperSymbolSteps") (EVar "plan"))) (EApp (EVar "plannedHelpers") (EVar "plan"))))
(DTypeSig false "helperSymbolSteps" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "helperSymbolSteps" ((PVar "plan") (PVar "name")) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (EBinOp "++" (EBinOp "++" (ELit (LString "runtime helper ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoLet false false (PVar "manifest") (EApp (EApp (EVar "helperManifest") (EVar "plan")) (EVar "name"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "f") (PVar "params"))) (EApp (EApp (EApp (EVar "defineSymbol") (EApp (EVar "WasmFunc") (EVar "f"))) (EApp (EVar "FuncParams") (EVar "params"))) (EVar "origin")))) (EFieldAccess (EVar "manifest") "defines")) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmFunc") (EVar "f"))) (EVar "origin")))) (EFieldAccess (EVar "manifest") "calls"))))))
(DTypeSig true "checkPlannedHelperUses" (TyFun (TyCon "WasmDemandPlan") (TyApp (TyCon "List") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "checkPlannedHelperUses" ((PVar "plan")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (EBinOp "++" (EBinOp "++" (ELit (LString "runtime helper ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "sym") PWild)) (EApp (EApp (EVar "checkRef") (EVar "sym")) (EVar "origin")))) (EFieldAccess (EApp (EApp (EVar "helperManifest") (EVar "plan")) (EVar "name")) "namedUses")))))) (EApp (EVar "plannedHelpers") (EVar "plan"))))
(DTypeSig false "plannedHelperBlock" (TyFun (TyCon "WatCall") (TyFun (TyCon "WatCall") (TyFun (TyCon "WasmDemandPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "plannedHelperBlock" ((PVar "callW") (PVar "tailW") (PVar "plan") (PVar "files") (PVar "name")) (EBlock (DoLet false false (PVar "wide") (EApp (EApp (EVar "Wide64W") (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "u64RuntimeLines")))) (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "i64RuntimeLines"))))) (DoExpr (EMatch (EVar "name") (arm (PLit (LString "closApplyLines")) () (EApp (EApp (EApp (EVar "closApplyLines") (EVar "callW")) (EVar "tailW")) (EApp (EVar "closureReach") (EFieldAccess (EVar "plan") "closureUse")))) (arm (PLit (LString "ioRuntimeLines")) () (EApp (EVar "ioRuntimeLines") (EVar "callW"))) (arm (PLit (LString "ioStrRuntimeLines")) () (EApp (EVar "ioStrRuntimeLines") (EVar "callW"))) (arm (PLit (LString "strLeafRuntimeLines")) () (EApp (EVar "strLeafRuntimeLines") (EVar "callW"))) (arm (PLit (LString "strConcatRuntimeLines")) () (EVar "strConcatRuntimeLines")) (arm (PLit (LString "appendRuntimeLines")) () (EApp (EVar "appendRuntimeLines") (EVar "callW"))) (arm (PLit (LString "valueEqRuntimeLines")) () (EApp (EApp (EVar "valueEqRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueAddRuntimeLines")) () (EApp (EApp (EVar "valueAddRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueSubRuntimeLines")) () (EApp (EApp (EVar "valueSubRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueMulRuntimeLines")) () (EApp (EApp (EVar "valueMulRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueDivRuntimeLines")) () (EApp (EApp (EVar "valueDivRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueModRuntimeLines")) () (EApp (EApp (EVar "valueModRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueCmpNumRuntimeLines")) () (EApp (EApp (EVar "valueCmpNumRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "u64RuntimeLines")) () (EVar "u64RuntimeLines")) (arm (PLit (LString "i64RuntimeLines")) () (EVar "i64RuntimeLines")) (arm (PLit (LString "stderrRuntimeLines")) () (EApp (EVar "stderrRuntimeLines") (EVar "callW"))) (arm (PLit (LString "rngRuntimeLines")) () (EApp (EVar "rngRuntimeLines") (EVar "callW"))) (arm (PLit (LString "hashRuntimeLines")) () (EApp (EVar "hashRuntimeLines") (EVar "callW"))) (arm (PLit (LString "hashStringRuntimeLines")) () (EVar "hashStringRuntimeLines")) (arm (PLit (LString "floatRemRuntimeLines")) () (EVar "floatRemRuntimeLines")) (arm (PLit (LString "floatRuntimeLines")) () (EApp (EVar "floatRuntimeLines") (EVar "callW"))) (arm (PLit (LString "hashFloatRuntimeLines")) () (EApp (EVar "hashFloatRuntimeLines") (EVar "callW"))) (arm (PLit (LString "randomFloatRuntimeLines")) () (EApp (EVar "randomFloatRuntimeLines") (EVar "callW"))) (arm (PLit (LString "floatStrLines")) () (EApp (EVar "floatStrLines") (EVar "callW"))) (arm (PLit (LString "floatFixedLines")) () (EApp (EVar "floatFixedLines") (EVar "callW"))) (arm (PLit (LString "floatSigLines")) () (EApp (EVar "floatSigLines") (EVar "callW"))) (arm (PLit (LString "strSearchRuntimeLines")) () (EApp (EVar "strSearchRuntimeLines") (EVar "callW"))) (arm (PLit (LString "strToIntRuntimeLines")) () (EApp (EVar "strToIntRuntimeLines") (EVar "callW"))) (arm (PLit (LString "strReverseRuntimeLines")) () (EVar "strReverseRuntimeLines")) (arm (PLit (LString "strJoinRuntimeLines")) () (EVar "strJoinRuntimeLines")) (arm (PLit (LString "strCodecRuntimeLines")) () (EApp (EVar "strCodecRuntimeLines") (EVar "callW"))) (arm (PLit (LString "byteBlockRuntimeLines")) () (EApp (EVar "byteBlockRuntimeLines") (EVar "callW"))) (arm (PLit (LString "charFromCodeRuntimeLines")) () (EVar "charFromCodeRuntimeLines")) (arm (PLit (LString "charClassRuntimeLines")) () (EVar "charClassRuntimeLines")) (arm (PLit (LString "readJobRuntimeLines")) () (EVar "readJobRuntimeLines")) (arm (PLit (LString "ioPushPathLines")) () (EApp (EVar "ioPushPathLines") (EVar "callW"))) (arm (PLit (LString "ioPushPathMoreLines")) () (EApp (EVar "ioPushPathMoreLines") (EVar "callW"))) (arm (PLit (LString "ioPushGrantLines")) () (EApp (EVar "ioPushGrantLines") (EVar "callW"))) (arm (PLit (LString "ioPushGrantMoreLines")) () (EApp (EVar "ioPushGrantMoreLines") (EVar "callW"))) (arm (PLit (LString "ioResultLines")) () (EApp (EVar "ioResultLines") (EVar "callW"))) (arm (PLit (LString "ioRefusedPanicLines")) () (EApp (EVar "ioRefusedPanicLines") (EVar "callW"))) (arm (PLit (LString "ioReadFileLines")) () (EApp (EVar "ioReadFileLines") (EVar "callW"))) (arm (PLit (LString "ioFetchTextLines")) () (EApp (EVar "ioFetchTextLines") (EVar "callW"))) (arm (PLit (LString "ioFileExistsLines")) () (EApp (EApp (EVar "ioPathPresenceLines") (ELit (LString "mdk_file_exists"))) (EVar "callW"))) (arm (PLit (LString "ioPathEntryExistsLines")) () (EApp (EApp (EVar "ioPathPresenceLines") (ELit (LString "mdk_path_entry_exists"))) (EVar "callW"))) (arm (PLit (LString "ioCanonicalizeLines")) () (EApp (EVar "ioCanonicalizeLines") (EVar "callW"))) (arm (PLit (LString "ioWriteFileLines")) () (EApp (EVar "ioWriteFileLines") (EVar "callW"))) (arm (PLit (LString "ioAppendFileLines")) () (EApp (EVar "ioAppendFileLines") (EVar "callW"))) (arm (PLit (LString "ioRenameLines")) () (EApp (EVar "ioRenameLines") (EVar "callW"))) (arm (PLit (LString "ioListDirLines")) () (EApp (EVar "ioListDirLines") (EVar "callW"))) (arm (PLit (LString "ioStatFileLines")) () (EApp (EVar "ioStatFileLines") (EVar "callW"))) (arm (PLit (LString "ioCreatePrivateEntryLines")) () (EApp (EVar "ioCreatePrivateEntryLines") (EVar "callW"))) (arm (PLit (LString "ioMakeDirLines")) () (EApp (EVar "ioMakeDirLines") (EVar "callW"))) (arm (PLit (LString "ioRemoveFileLines")) () (EApp (EVar "ioRemoveFileLines") (EVar "callW"))) (arm (PLit (LString "ioRemoveDirLines")) () (EApp (EVar "ioRemoveDirLines") (EVar "callW"))) (arm (PLit (LString "ioFsyncLines")) () (EApp (EVar "ioFsyncLines") (EVar "callW"))) (arm (PLit (LString "ioFileModeLines")) () (EApp (EVar "ioFileModeLines") (EVar "callW"))) (arm (PLit (LString "ioWriteFileModeLines")) () (EApp (EVar "ioWriteFileModeLines") (EVar "callW"))) (arm (PLit (LString "ioIsSymlinkLines")) () (EApp (EVar "ioIsSymlinkLines") (EVar "callW"))) (arm (PLit (LString "ioSetFileModeLines")) () (EApp (EVar "ioSetFileModeLines") (EVar "callW"))) (arm (PLit (LString "ioMakeTempDirLines")) () (EApp (EVar "ioMakeTempDirLines") (EVar "callW"))) (arm (PLit (LString "ioReadLinkLines")) () (EApp (EVar "ioReadLinkLines") (EVar "callW"))) (arm (PLit (LString "ioCreateSymlinkLines")) () (EApp (EVar "ioCreateSymlinkLines") (EVar "callW"))) (arm (PLit (LString "ioSetModifiedTimeLines")) () (EApp (EVar "ioSetModifiedTimeLines") (EVar "callW"))) (arm (PLit (LString "ioGetEnvLines")) () (EApp (EVar "ioGetEnvLines") (EVar "callW"))) (arm (PLit (LString "ioReadLineLines")) () (EApp (EVar "ioReadLineLines") (EVar "callW"))) (arm (PLit (LString "ioReadAllLines")) () (EApp (EVar "ioReadAllLines") (EVar "callW"))) (arm (PLit (LString "ioReadAllBytesLines")) () (EApp (EVar "ioReadAllBytesLines") (EVar "callW"))) (arm (PLit (LString "ioReadExactlyLines")) () (EApp (EVar "ioReadExactlyLines") (EVar "callW"))) (arm (PLit (LString "ioExecutablePathLines")) () (EApp (EVar "ioExecutablePathLines") (EVar "callW"))) (arm (PLit (LString "jsffiArrayLines")) () (EApp (EVar "jsffiArrayLines") (EVar "callW"))) (arm (PLit (LString "jsffiResultStrLines")) () (EApp (EVar "jsffiResultStrLines") (EVar "callW"))) (arm (PLit (LString "ioArgsLines")) () (EApp (EVar "ioArgsLines") (EVar "callW"))) (arm (PLit (LString "utf8LossyRuntimeLines")) () (EApp (EVar "utf8LossyRuntimeLines") (EVar "callW"))) (arm (PLit (LString "writeFileBytesLines")) () (EApp (EVar "writeFileBytesLines") (EVar "callW"))) (arm (PLit (LString "osEntropyLines")) () (EApp (EVar "osEntropyLines") (EVar "callW"))) (arm (PLit (LString "copyFileLines")) () (EApp (EVar "copyFileLines") (EVar "callW"))) (arm (PLit (LString "readFileBytesLines")) () (EApp (EVar "readFileBytesLines") (EVar "callW"))) (arm (PLit (LString "stderrWordLines")) () (EApp (EVar "stderrWordLines") (EVar "callW"))) (arm (PLit (LString "trapIntRuntimeLines")) () (EApp (EVar "trapIntRuntimeLines") (EVar "callW"))) (arm (PLit (LString "intRuntimeLines")) () (EApp (EApp (EVar "intRuntimeLines") (EVar "callW")) (EFieldAccess (EVar "plan") "intHelpers"))) (arm (PLit (LString "siteRuntimeLines")) () (EApp (EApp (EApp (EVar "siteRuntimeLines") (EVar "callW")) (EVar "files")) (EFieldAccess (EVar "plan") "nonexhaustiveRuntime"))) (arm (PLit (LString "strSliceAtRuntimeLines")) () (EApp (EVar "strSliceAtRuntimeLines") (EVar "callW"))) (arm (PLit (LString "argCheckRuntimeLines")) () (EApp (EVar "argCheckRuntimeLines") (EVar "callW"))) (arm (PLit (LString "intI32RuntimeLines")) () (EApp (EVar "intI32RuntimeLines") (EVar "callW"))) (arm PWild () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: unplanned-wasm-helper: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_demand_plan") ((mem "WasmDemandPlan" false) (mem "hasWasmHelper" false))))
(DUse false (UseGroup ("backend" "wasm_helper_manifest") ((mem "HelperManifest" true) (mem "helperManifest" false) (mem "helperOrder" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "PlannedImport" false))))
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "closureReach" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "SymbolRegistry" false) (mem "WasmShape" true) (mem "WasmSymbol" true) (mem "checkRef" false) (mem "defineSymbol" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_closures") ((mem "closApplyLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_traps") ((mem "argCheckRuntimeLines" false) (mem "siteRuntimeLines" false) (mem "stderrWordLines" false) (mem "strSliceAtRuntimeLines" false) (mem "trapIntRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_ints") ((mem "i64RuntimeLines" false) (mem "intI32RuntimeLines" false) (mem "intRuntimeLines" false) (mem "ioRuntimeLines" false) (mem "u64RuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_values") ((mem "Wide64W" true) (mem "appendRuntimeLines" false) (mem "valueAddRuntimeLines" false) (mem "valueCmpNumRuntimeLines" false) (mem "valueDivRuntimeLines" false) (mem "valueEqRuntimeLines" false) (mem "valueModRuntimeLines" false) (mem "valueMulRuntimeLines" false) (mem "valueSubRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_strings") ((mem "ioStrRuntimeLines" false) (mem "stderrRuntimeLines" false) (mem "strConcatRuntimeLines" false) (mem "strJoinRuntimeLines" false) (mem "strLeafRuntimeLines" false) (mem "strReverseRuntimeLines" false) (mem "strSearchRuntimeLines" false) (mem "strToIntRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_chars") ((mem "charClassRuntimeLines" false) (mem "charFromCodeRuntimeLines" false) (mem "strCodecRuntimeLines" false) (mem "utf8LossyRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_floats") ((mem "floatFixedLines" false) (mem "floatRemRuntimeLines" false) (mem "floatRuntimeLines" false) (mem "floatSigLines" false) (mem "floatStrLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_random") ((mem "hashFloatRuntimeLines" false) (mem "hashRuntimeLines" false) (mem "hashStringRuntimeLines" false) (mem "randomFloatRuntimeLines" false) (mem "rngRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_bytes") ((mem "byteBlockRuntimeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_host") ((mem "copyFileLines" false) (mem "ioAppendFileLines" false) (mem "ioArgsLines" false) (mem "ioCanonicalizeLines" false) (mem "ioCreatePrivateEntryLines" false) (mem "ioCreateSymlinkLines" false) (mem "ioExecutablePathLines" false) (mem "ioFetchTextLines" false) (mem "ioFileModeLines" false) (mem "ioFsyncLines" false) (mem "ioGetEnvLines" false) (mem "ioIsSymlinkLines" false) (mem "ioListDirLines" false) (mem "ioMakeDirLines" false) (mem "ioMakeTempDirLines" false) (mem "ioPathPresenceLines" false) (mem "ioPushGrantLines" false) (mem "ioPushGrantMoreLines" false) (mem "ioPushPathLines" false) (mem "ioPushPathMoreLines" false) (mem "ioReadAllBytesLines" false) (mem "ioReadAllLines" false) (mem "ioReadExactlyLines" false) (mem "ioReadFileLines" false) (mem "ioReadLineLines" false) (mem "ioReadLinkLines" false) (mem "ioRefusedPanicLines" false) (mem "ioRemoveDirLines" false) (mem "ioRemoveFileLines" false) (mem "ioRenameLines" false) (mem "ioResultLines" false) (mem "ioSetFileModeLines" false) (mem "ioSetModifiedTimeLines" false) (mem "ioStatFileLines" false) (mem "ioWriteFileLines" false) (mem "ioWriteFileModeLines" false) (mem "osEntropyLines" false) (mem "readFileBytesLines" false) (mem "readJobRuntimeLines" false) (mem "writeFileBytesLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_js") ((mem "jsffiArrayLines" false) (mem "jsffiResultStrLines" false))))
(DTypeSig true "preambleHeadLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "preambleHeadLines" () (EListLit (ELit (LString ";; Medaka WasmGC backend (Stage 2.4c) — emitted WAT.")) (ELit (LString ";; Value rep: WASMGC-DESIGN.md §3 / §8.6.  W2 = scalar i32; W3 = (ref eq) + i31/structs.")) (ELit (LString "(module"))))
(DTypeSig true "plannedImportLines" (TyFun (TyApp (TyCon "List") (TyCon "PlannedImport")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "plannedImportLines" () (EApp (EMethodRef "map") (ELam ((PVar "imp")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (import \"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "namespace"))) (ELit (LString "\" \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "field"))) (ELit (LString "\" (func $"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "watSymbol"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "signature"))) (ELit (LString "))"))))))
(DTypeSig true "plannedHelperLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "WatCall") (TyFun (TyCon "WasmDemandPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "plannedHelperLines" ((PVar "callW") (PVar "tailW") (PVar "plan") (PVar "files")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "plannedHelperBlock") (EVar "callW")) (EVar "tailW")) (EVar "plan")) (EVar "files"))) (EApp (EVar "plannedHelpers") (EVar "plan"))))
(DTypeSig false "plannedHelpers" (TyFun (TyCon "WasmDemandPlan") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "plannedHelpers" ((PVar "plan")) (EApp (EApp (EVar "filterList") (EApp (EVar "hasWasmHelper") (EVar "plan"))) (EVar "helperOrder")))
(DTypeSig true "declarePlannedHelpers" (TyFun (TyCon "WasmDemandPlan") (TyApp (TyCon "List") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "declarePlannedHelpers" ((PVar "plan")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "helperSymbolSteps") (EVar "plan"))) (EApp (EVar "plannedHelpers") (EVar "plan"))))
(DTypeSig false "helperSymbolSteps" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "helperSymbolSteps" ((PVar "plan") (PVar "name")) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (EBinOp "++" (EBinOp "++" (ELit (LString "runtime helper ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoLet false false (PVar "manifest") (EApp (EApp (EVar "helperManifest") (EVar "plan")) (EVar "name"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "f") (PVar "params"))) (EApp (EApp (EApp (EVar "defineSymbol") (EApp (EVar "WasmFunc") (EVar "f"))) (EApp (EVar "FuncParams") (EVar "params"))) (EVar "origin")))) (EFieldAccess (EVar "manifest") "defines")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmFunc") (EVar "f"))) (EVar "origin")))) (EFieldAccess (EVar "manifest") "calls"))))))
(DTypeSig true "checkPlannedHelperUses" (TyFun (TyCon "WasmDemandPlan") (TyApp (TyCon "List") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "checkPlannedHelperUses" ((PVar "plan")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (EBinOp "++" (EBinOp "++" (ELit (LString "runtime helper ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "sym") PWild)) (EApp (EApp (EVar "checkRef") (EVar "sym")) (EVar "origin")))) (EFieldAccess (EApp (EApp (EVar "helperManifest") (EVar "plan")) (EVar "name")) "namedUses")))))) (EApp (EVar "plannedHelpers") (EVar "plan"))))
(DTypeSig false "plannedHelperBlock" (TyFun (TyCon "WatCall") (TyFun (TyCon "WatCall") (TyFun (TyCon "WasmDemandPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "plannedHelperBlock" ((PVar "callW") (PVar "tailW") (PVar "plan") (PVar "files") (PVar "name")) (EBlock (DoLet false false (PVar "wide") (EApp (EApp (EVar "Wide64W") (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "u64RuntimeLines")))) (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "i64RuntimeLines"))))) (DoExpr (EMatch (EVar "name") (arm (PLit (LString "closApplyLines")) () (EApp (EApp (EApp (EVar "closApplyLines") (EVar "callW")) (EVar "tailW")) (EApp (EVar "closureReach") (EFieldAccess (EVar "plan") "closureUse")))) (arm (PLit (LString "ioRuntimeLines")) () (EApp (EVar "ioRuntimeLines") (EVar "callW"))) (arm (PLit (LString "ioStrRuntimeLines")) () (EApp (EVar "ioStrRuntimeLines") (EVar "callW"))) (arm (PLit (LString "strLeafRuntimeLines")) () (EApp (EVar "strLeafRuntimeLines") (EVar "callW"))) (arm (PLit (LString "strConcatRuntimeLines")) () (EVar "strConcatRuntimeLines")) (arm (PLit (LString "appendRuntimeLines")) () (EApp (EVar "appendRuntimeLines") (EVar "callW"))) (arm (PLit (LString "valueEqRuntimeLines")) () (EApp (EApp (EVar "valueEqRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueAddRuntimeLines")) () (EApp (EApp (EVar "valueAddRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueSubRuntimeLines")) () (EApp (EApp (EVar "valueSubRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueMulRuntimeLines")) () (EApp (EApp (EVar "valueMulRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueDivRuntimeLines")) () (EApp (EApp (EVar "valueDivRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueModRuntimeLines")) () (EApp (EApp (EVar "valueModRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "valueCmpNumRuntimeLines")) () (EApp (EApp (EVar "valueCmpNumRuntimeLines") (EVar "callW")) (EVar "wide"))) (arm (PLit (LString "u64RuntimeLines")) () (EVar "u64RuntimeLines")) (arm (PLit (LString "i64RuntimeLines")) () (EVar "i64RuntimeLines")) (arm (PLit (LString "stderrRuntimeLines")) () (EApp (EVar "stderrRuntimeLines") (EVar "callW"))) (arm (PLit (LString "rngRuntimeLines")) () (EApp (EVar "rngRuntimeLines") (EVar "callW"))) (arm (PLit (LString "hashRuntimeLines")) () (EApp (EVar "hashRuntimeLines") (EVar "callW"))) (arm (PLit (LString "hashStringRuntimeLines")) () (EVar "hashStringRuntimeLines")) (arm (PLit (LString "floatRemRuntimeLines")) () (EVar "floatRemRuntimeLines")) (arm (PLit (LString "floatRuntimeLines")) () (EApp (EVar "floatRuntimeLines") (EVar "callW"))) (arm (PLit (LString "hashFloatRuntimeLines")) () (EApp (EVar "hashFloatRuntimeLines") (EVar "callW"))) (arm (PLit (LString "randomFloatRuntimeLines")) () (EApp (EVar "randomFloatRuntimeLines") (EVar "callW"))) (arm (PLit (LString "floatStrLines")) () (EApp (EVar "floatStrLines") (EVar "callW"))) (arm (PLit (LString "floatFixedLines")) () (EApp (EVar "floatFixedLines") (EVar "callW"))) (arm (PLit (LString "floatSigLines")) () (EApp (EVar "floatSigLines") (EVar "callW"))) (arm (PLit (LString "strSearchRuntimeLines")) () (EApp (EVar "strSearchRuntimeLines") (EVar "callW"))) (arm (PLit (LString "strToIntRuntimeLines")) () (EApp (EVar "strToIntRuntimeLines") (EVar "callW"))) (arm (PLit (LString "strReverseRuntimeLines")) () (EVar "strReverseRuntimeLines")) (arm (PLit (LString "strJoinRuntimeLines")) () (EVar "strJoinRuntimeLines")) (arm (PLit (LString "strCodecRuntimeLines")) () (EApp (EVar "strCodecRuntimeLines") (EVar "callW"))) (arm (PLit (LString "byteBlockRuntimeLines")) () (EApp (EVar "byteBlockRuntimeLines") (EVar "callW"))) (arm (PLit (LString "charFromCodeRuntimeLines")) () (EVar "charFromCodeRuntimeLines")) (arm (PLit (LString "charClassRuntimeLines")) () (EVar "charClassRuntimeLines")) (arm (PLit (LString "readJobRuntimeLines")) () (EVar "readJobRuntimeLines")) (arm (PLit (LString "ioPushPathLines")) () (EApp (EVar "ioPushPathLines") (EVar "callW"))) (arm (PLit (LString "ioPushPathMoreLines")) () (EApp (EVar "ioPushPathMoreLines") (EVar "callW"))) (arm (PLit (LString "ioPushGrantLines")) () (EApp (EVar "ioPushGrantLines") (EVar "callW"))) (arm (PLit (LString "ioPushGrantMoreLines")) () (EApp (EVar "ioPushGrantMoreLines") (EVar "callW"))) (arm (PLit (LString "ioResultLines")) () (EApp (EVar "ioResultLines") (EVar "callW"))) (arm (PLit (LString "ioRefusedPanicLines")) () (EApp (EVar "ioRefusedPanicLines") (EVar "callW"))) (arm (PLit (LString "ioReadFileLines")) () (EApp (EVar "ioReadFileLines") (EVar "callW"))) (arm (PLit (LString "ioFetchTextLines")) () (EApp (EVar "ioFetchTextLines") (EVar "callW"))) (arm (PLit (LString "ioFileExistsLines")) () (EApp (EApp (EVar "ioPathPresenceLines") (ELit (LString "mdk_file_exists"))) (EVar "callW"))) (arm (PLit (LString "ioPathEntryExistsLines")) () (EApp (EApp (EVar "ioPathPresenceLines") (ELit (LString "mdk_path_entry_exists"))) (EVar "callW"))) (arm (PLit (LString "ioCanonicalizeLines")) () (EApp (EVar "ioCanonicalizeLines") (EVar "callW"))) (arm (PLit (LString "ioWriteFileLines")) () (EApp (EVar "ioWriteFileLines") (EVar "callW"))) (arm (PLit (LString "ioAppendFileLines")) () (EApp (EVar "ioAppendFileLines") (EVar "callW"))) (arm (PLit (LString "ioRenameLines")) () (EApp (EVar "ioRenameLines") (EVar "callW"))) (arm (PLit (LString "ioListDirLines")) () (EApp (EVar "ioListDirLines") (EVar "callW"))) (arm (PLit (LString "ioStatFileLines")) () (EApp (EVar "ioStatFileLines") (EVar "callW"))) (arm (PLit (LString "ioCreatePrivateEntryLines")) () (EApp (EVar "ioCreatePrivateEntryLines") (EVar "callW"))) (arm (PLit (LString "ioMakeDirLines")) () (EApp (EVar "ioMakeDirLines") (EVar "callW"))) (arm (PLit (LString "ioRemoveFileLines")) () (EApp (EVar "ioRemoveFileLines") (EVar "callW"))) (arm (PLit (LString "ioRemoveDirLines")) () (EApp (EVar "ioRemoveDirLines") (EVar "callW"))) (arm (PLit (LString "ioFsyncLines")) () (EApp (EVar "ioFsyncLines") (EVar "callW"))) (arm (PLit (LString "ioFileModeLines")) () (EApp (EVar "ioFileModeLines") (EVar "callW"))) (arm (PLit (LString "ioWriteFileModeLines")) () (EApp (EVar "ioWriteFileModeLines") (EVar "callW"))) (arm (PLit (LString "ioIsSymlinkLines")) () (EApp (EVar "ioIsSymlinkLines") (EVar "callW"))) (arm (PLit (LString "ioSetFileModeLines")) () (EApp (EVar "ioSetFileModeLines") (EVar "callW"))) (arm (PLit (LString "ioMakeTempDirLines")) () (EApp (EVar "ioMakeTempDirLines") (EVar "callW"))) (arm (PLit (LString "ioReadLinkLines")) () (EApp (EVar "ioReadLinkLines") (EVar "callW"))) (arm (PLit (LString "ioCreateSymlinkLines")) () (EApp (EVar "ioCreateSymlinkLines") (EVar "callW"))) (arm (PLit (LString "ioSetModifiedTimeLines")) () (EApp (EVar "ioSetModifiedTimeLines") (EVar "callW"))) (arm (PLit (LString "ioGetEnvLines")) () (EApp (EVar "ioGetEnvLines") (EVar "callW"))) (arm (PLit (LString "ioReadLineLines")) () (EApp (EVar "ioReadLineLines") (EVar "callW"))) (arm (PLit (LString "ioReadAllLines")) () (EApp (EVar "ioReadAllLines") (EVar "callW"))) (arm (PLit (LString "ioReadAllBytesLines")) () (EApp (EVar "ioReadAllBytesLines") (EVar "callW"))) (arm (PLit (LString "ioReadExactlyLines")) () (EApp (EVar "ioReadExactlyLines") (EVar "callW"))) (arm (PLit (LString "ioExecutablePathLines")) () (EApp (EVar "ioExecutablePathLines") (EVar "callW"))) (arm (PLit (LString "jsffiArrayLines")) () (EApp (EVar "jsffiArrayLines") (EVar "callW"))) (arm (PLit (LString "jsffiResultStrLines")) () (EApp (EVar "jsffiResultStrLines") (EVar "callW"))) (arm (PLit (LString "ioArgsLines")) () (EApp (EVar "ioArgsLines") (EVar "callW"))) (arm (PLit (LString "utf8LossyRuntimeLines")) () (EApp (EVar "utf8LossyRuntimeLines") (EVar "callW"))) (arm (PLit (LString "writeFileBytesLines")) () (EApp (EVar "writeFileBytesLines") (EVar "callW"))) (arm (PLit (LString "osEntropyLines")) () (EApp (EVar "osEntropyLines") (EVar "callW"))) (arm (PLit (LString "copyFileLines")) () (EApp (EVar "copyFileLines") (EVar "callW"))) (arm (PLit (LString "readFileBytesLines")) () (EApp (EVar "readFileBytesLines") (EVar "callW"))) (arm (PLit (LString "stderrWordLines")) () (EApp (EVar "stderrWordLines") (EVar "callW"))) (arm (PLit (LString "trapIntRuntimeLines")) () (EApp (EVar "trapIntRuntimeLines") (EVar "callW"))) (arm (PLit (LString "intRuntimeLines")) () (EApp (EApp (EVar "intRuntimeLines") (EVar "callW")) (EFieldAccess (EVar "plan") "intHelpers"))) (arm (PLit (LString "siteRuntimeLines")) () (EApp (EApp (EApp (EVar "siteRuntimeLines") (EVar "callW")) (EVar "files")) (EFieldAccess (EVar "plan") "nonexhaustiveRuntime"))) (arm (PLit (LString "strSliceAtRuntimeLines")) () (EApp (EVar "strSliceAtRuntimeLines") (EVar "callW"))) (arm (PLit (LString "argCheckRuntimeLines")) () (EApp (EVar "argCheckRuntimeLines") (EVar "callW"))) (arm (PLit (LString "intI32RuntimeLines")) () (EApp (EVar "intI32RuntimeLines") (EVar "callW"))) (arm PWild () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: unplanned-wasm-helper: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))))))
