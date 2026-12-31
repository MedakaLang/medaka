# META
source_lines=193
stages=DESUGAR,MARK
# SOURCE
-- The functions a Wasm module imports: the signature of each host function, and the
-- name and wire types of each `js` binding.

import backend.wasm_symbols.{WasmSymbol(..)}
import backend.wasm_symbol_names as WN
import support.util.{filterList, listLen, joinWith}

-- A reached user extern's `js` binding (docs/spec/WASM-SEMANTICS.md section
-- 3.1): its Medaka name, the JS name it binds, and its declared parameter and
-- result heads (`Array` is `Array Int`).
public export data JsImport = JsImport {
  medakaName : String,
  jsName : String,
  params : List String,
  result : String,
} deriving (Eq, Debug)

public export data PlannedImport = PlannedImport {
  namespace : String,
  field : String,
  watSymbol : String,
  signature : String,
  parameterCount : Int,
} deriving (Eq, Debug)

-- Each parameter crosses through its own conversion, including repeated heads.
-- Array copy-back and String channel packing add uses beyond the wire value.
export
jsWrapperUses : JsImport -> List (WasmSymbol, Int)
jsWrapperUses imp = flatMap jsParamUses imp.params ++ jsResultUses imp.result

jsParamUses : String -> List (WasmSymbol, Int)
jsParamUses "Array" = [(WasmType "arr", 3)]
jsParamUses "String" = [(WasmType "str", 3)]
jsParamUses "Float" = [(WasmType "float", 2)]
jsParamUses "U64" = [(WasmType "u64", 2)]
jsParamUses "I64" = [(WasmType "i64", 2)]
jsParamUses _ = []

jsResultUses : String -> List (WasmSymbol, Int)
jsResultUses "Float" = [(WasmType "float", 1)]
jsResultUses "U64" = [(WasmType "u64", 1)]
jsResultUses "I64" = [(WasmType "i64", 1)]
jsResultUses _ = []

export
plannedEnv : String -> PlannedImport
plannedEnv key =
  let (params, result) = optionOr ([], None) (hostImportAbiOf key)
  PlannedImport {
    namespace = "env",
    field = key,
    watSymbol = key,
    signature = wireSignature params result,
    parameterCount = listLen params,
  }

export
plannedJs : JsImport -> PlannedImport
plannedJs imp =
  let params = filterList (/= "") (map jsWireParam imp.params)
  PlannedImport {
    namespace = "jsffi",
    field = jsImportField imp,
    watSymbol = WN.wasmName (WN.WJSImport imp.medakaName),
    signature = joinWith "" params ++ jsWireResult imp.result,
    parameterCount = listLen params,
  }

wireSignature : List String -> Option String -> String
wireSignature params result =
  joinWith "" (map (p => " (param \{p})") params)
    ++ (match result
      Some r => " (result \{r})"
      None => "")

-- `<jsName>:<P1>,...,<Pn>-><R>`, each head as declared.
export
jsImportField : JsImport -> String
jsImportField imp = "\{imp.jsName}:\{joinWith "," imp.params}->\{imp.result}"

-- the signature the host function [key] is imported with, or `None` for no such function
export
hostImportSigOf : String -> Option String
hostImportSigOf key =
  map ((params, result) => wireSignature params result) (hostImportAbiOf key)

-- `mdk_exit` does not return, so its call is followed by `unreachable`.  A clock is read
-- in seconds and a sleep given in milliseconds.  Wasm has no trigonometric, exponential
-- or power instruction, so those Float functions are the host's `Math.*`; a last-digit
-- difference from libm is a row of `test/engine_divergence.txt`.
hostImportAbiOf : String -> Option (List String, Option String)
hostImportAbiOf "mdk_write_byte" = Some (["i32"], None)
hostImportAbiOf "mdk_write_words" =
  Some (["i32", "i32", "i32", "i32", "i32"], None)
hostImportAbiOf "mdk_write_err_byte" = Some (["i32"], None)
hostImportAbiOf "mdk_float_fmt" = Some (["f64"], Some "i32")
hostImportAbiOf "mdk_float_fmt_byte" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_exit" = Some (["i32"], None)
hostImportAbiOf "mdk_wall_time_sec" = Some ([], Some "f64")
hostImportAbiOf "mdk_monotonic_sec" = Some ([], Some "f64")
hostImportAbiOf "mdk_sleep_ms" = Some (["i64"], None)
hostImportAbiOf "mdk_fetch_text" = Some ([], Some "i32")
hostImportAbiOf "mdk_cbrt" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_exp" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_log" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_log2" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_log10" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_sin" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_cos" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_tan" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_asin" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_acos" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_atan" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_sinh" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_cosh" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_tanh" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_pow" = Some (["f64", "f64"], Some "f64")
hostImportAbiOf "mdk_atan2" = Some (["f64", "f64"], Some "f64")
hostImportAbiOf "mdk_hypot" = Some (["f64", "f64"], Some "f64")
hostImportAbiOf "mdk_path_reset" = Some ([], None)
hostImportAbiOf "mdk_path_push" = Some (["i32"], None)
hostImportAbiOf "mdk_read_file" = Some ([], Some "i32")
hostImportAbiOf "mdk_file_exists" = Some ([], Some "i32")
hostImportAbiOf "mdk_path_entry_exists" = Some ([], Some "i32")
hostImportAbiOf "mdk_get_env" = Some ([], Some "i32")
hostImportAbiOf "mdk_read_line" = Some ([], Some "i32")
hostImportAbiOf "mdk_read_all" = Some ([], None)
hostImportAbiOf "mdk_read_exactly" = Some (["i64"], Some "i32")
hostImportAbiOf "mdk_os_entropy" = Some (["i64"], Some "i32")
hostImportAbiOf "mdk_rng_seed" = Some ([], Some "i64")
hostImportAbiOf "mdk_executable_path" = Some ([], Some "i32")
hostImportAbiOf "mdk_args_count" = Some ([], Some "i32")
hostImportAbiOf "mdk_arg_len" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_arg_byte" = Some (["i32", "i32"], Some "i32")
hostImportAbiOf "mdk_result_len" = Some ([], Some "i32")
hostImportAbiOf "mdk_result_word" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_write_file_reset" = Some ([], None)
hostImportAbiOf "mdk_write_file_push" = Some (["i32"], None)
hostImportAbiOf "mdk_write_file_commit" = Some ([], Some "i32")
hostImportAbiOf "mdk_float_fixed" = Some (["i32", "f64"], Some "i32")
hostImportAbiOf "mdk_float_fixed_byte" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_float_sig" = Some (["i32", "f64"], Some "i32")
hostImportAbiOf "mdk_float_sig_byte" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_str_to_float" = Some ([], Some "f64")
hostImportAbiOf "mdk_str_to_float_ok" = Some ([], Some "i32")
hostImportAbiOf "mdk_grant_reset" = Some ([], None)
hostImportAbiOf "mdk_grant_push" = Some (["i32"], None)
hostImportAbiOf "mdk_canonicalize_path" = Some ([], Some "i32")
hostImportAbiOf "mdk_write_file" = Some ([], Some "i32")
hostImportAbiOf "mdk_append_file" = Some ([], Some "i32")
hostImportAbiOf "mdk_create_private_entry" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_make_dir" = Some ([], Some "i32")
hostImportAbiOf "mdk_remove_file" = Some ([], Some "i32")
hostImportAbiOf "mdk_remove_dir" = Some ([], Some "i32")
hostImportAbiOf "mdk_fsync" = Some ([], Some "i32")
hostImportAbiOf "mdk_file_mode" = Some ([], Some "i32")
hostImportAbiOf "mdk_write_file_mode" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_is_symlink" = Some ([], Some "i32")
hostImportAbiOf "mdk_set_file_mode" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_make_temp_dir" = Some ([], Some "i32")
hostImportAbiOf "mdk_read_link" = Some ([], Some "i32")
hostImportAbiOf "mdk_create_symlink" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_set_modified_time" = Some (["f64"], Some "i32")
hostImportAbiOf "mdk_rename" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_list_dir" = Some ([], Some "i32")
hostImportAbiOf "mdk_stat_file" = Some ([], Some "i32")
hostImportAbiOf "mdk_stat_field" = Some (["i32"], Some "f64")
hostImportAbiOf "mdk_file_bound_enter" = Some (["i32", "i32"], Some "i32")
hostImportAbiOf "mdk_file_bound_exit" = Some ([], None)
hostImportAbiOf _ = None

export
jsWireParam : String -> String
jsWireParam "Unit" = ""
jsWireParam head = " (param \{jsWireTy head})"

-- The wasm result a head comes back as; a `String` comes back on the result
-- channel and a `Unit` as nothing.
export
jsWireResult : String -> String
jsWireResult "Unit" = ""
jsWireResult "String" = ""
jsWireResult head = " (result \{jsWireTy head})"

-- the wasm type a head crosses as
export
jsWireTy : String -> String
jsWireTy "Int" = "i64"
jsWireTy "U64" = "i64"
jsWireTy "I64" = "i64"
jsWireTy "Float" = "f64"
jsWireTy _ = "i32"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmSymbol" true))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false) (mem "joinWith" false))))
(DData Public "JsImport" () ((variant "JsImport" (ConNamed (field "medakaName" (TyCon "String")) (field "jsName" (TyCon "String")) (field "params" (TyApp (TyCon "List") (TyCon "String"))) (field "result" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "JsImport")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "JsImport" ((rf "medakaName" (PVar "$der$a0")) (rf "jsName" (PVar "$der$a1")) (rf "params" (PVar "$der$a2")) (rf "result" (PVar "$der$a3"))) false) (PRec "JsImport" ((rf "medakaName" (PVar "$der$b0")) (rf "jsName" (PVar "$der$b1")) (rf "params" (PVar "$der$b2")) (rf "result" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "JsImport")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "JsImport" ((rf "medakaName" (PVar "$der$a0")) (rf "jsName" (PVar "$der$a1")) (rf "params" (PVar "$der$a2")) (rf "result" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "JsImport {")) (ELit (LString " medakaName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", jsName = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", params = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", result = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Public "PlannedImport" () ((variant "PlannedImport" (ConNamed (field "namespace" (TyCon "String")) (field "field" (TyCon "String")) (field "watSymbol" (TyCon "String")) (field "signature" (TyCon "String")) (field "parameterCount" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PlannedImport")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PlannedImport" ((rf "namespace" (PVar "$der$a0")) (rf "field" (PVar "$der$a1")) (rf "watSymbol" (PVar "$der$a2")) (rf "signature" (PVar "$der$a3")) (rf "parameterCount" (PVar "$der$a4"))) false) (PRec "PlannedImport" ((rf "namespace" (PVar "$der$b0")) (rf "field" (PVar "$der$b1")) (rf "watSymbol" (PVar "$der$b2")) (rf "signature" (PVar "$der$b3")) (rf "parameterCount" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "PlannedImport")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PlannedImport" ((rf "namespace" (PVar "$der$a0")) (rf "field" (PVar "$der$a1")) (rf "watSymbol" (PVar "$der$a2")) (rf "signature" (PVar "$der$a3")) (rf "parameterCount" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PlannedImport {")) (ELit (LString " namespace = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", field = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", watSymbol = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", signature = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", parameterCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DTypeSig true "jsWrapperUses" (TyFun (TyCon "JsImport") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsWrapperUses" ((PVar "imp")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "jsParamUses")) (EFieldAccess (EVar "imp") "params")) (EApp (EVar "jsResultUses") (EFieldAccess (EVar "imp") "result"))))
(DTypeSig false "jsParamUses" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsParamUses" ((PLit (LString "Array"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3)))))
(DFunDef false "jsParamUses" ((PLit (LString "String"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "jsParamUses" ((PLit (LString "Float"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" ((PLit (LString "U64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" ((PLit (LString "I64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" (PWild) (EListLit))
(DTypeSig false "jsResultUses" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsResultUses" ((PLit (LString "Float"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" ((PLit (LString "U64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" ((PLit (LString "I64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" (PWild) (EListLit))
(DTypeSig true "plannedEnv" (TyFun (TyCon "String") (TyCon "PlannedImport")))
(DFunDef false "plannedEnv" ((PVar "key")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "result")) (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EVar "None"))) (EApp (EVar "hostImportAbiOf") (EVar "key")))) (DoExpr (ERecordCreate "PlannedImport" ((fa "namespace" (ELit (LString "env"))) (fa "field" (EVar "key")) (fa "watSymbol" (EVar "key")) (fa "signature" (EApp (EApp (EVar "wireSignature") (EVar "params")) (EVar "result"))) (fa "parameterCount" (EApp (EVar "listLen") (EVar "params"))))))))
(DTypeSig true "plannedJs" (TyFun (TyCon "JsImport") (TyCon "PlannedImport")))
(DFunDef false "plannedJs" ((PVar "imp")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "map") (EVar "jsWireParam")) (EFieldAccess (EVar "imp") "params")))) (DoExpr (ERecordCreate "PlannedImport" ((fa "namespace" (ELit (LString "jsffi"))) (fa "field" (EApp (EVar "jsImportField") (EVar "imp"))) (fa "watSymbol" (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WJSImport") (EFieldAccess (EVar "imp") "medakaName")))) (fa "signature" (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EVar "params")) (EApp (EVar "jsWireResult") (EFieldAccess (EVar "imp") "result")))) (fa "parameterCount" (EApp (EVar "listLen") (EVar "params"))))))))
(DTypeSig false "wireSignature" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "wireSignature" ((PVar "params") (PVar "result")) (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ")"))))) (EVar "params"))) (EMatch (EVar "result") (arm (PCon "Some" (PVar "r")) () (EBinOp "++" (EBinOp "++" (ELit (LString " (result ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ")")))) (arm (PCon "None") () (ELit (LString ""))))))
(DTypeSig true "jsImportField" (TyFun (TyCon "JsImport") (TyCon "String")))
(DFunDef false "jsImportField" ((PVar "imp")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "jsName"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "imp") "params")))) (ELit (LString "->"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "result"))) (ELit (LString ""))))
(DTypeSig true "hostImportSigOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "hostImportSigOf" ((PVar "key")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "params") (PVar "result"))) (EApp (EApp (EVar "wireSignature") (EVar "params")) (EVar "result")))) (EApp (EVar "hostImportAbiOf") (EVar "key"))))
(DTypeSig false "hostImportAbiOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_words"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_err_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fmt"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fmt_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_exit"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_wall_time_sec"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_monotonic_sec"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sleep_ms"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_fetch_text"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cbrt"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_exp"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log2"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log10"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sin"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cos"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_tan"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_asin"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_acos"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_atan"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sinh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cosh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_tanh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_pow"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_atan2"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_hypot"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_exists"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_entry_exists"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_get_env"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_line"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_all"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_exactly"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_os_entropy"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_rng_seed"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_executable_path"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_args_count"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_arg_len"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_arg_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_result_len"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_result_word"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_commit"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fixed"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fixed_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_sig"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_sig_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_str_to_float"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_str_to_float_ok"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_grant_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_grant_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_canonicalize_path"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_append_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_create_private_entry"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_make_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_remove_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_remove_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_fsync"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_is_symlink"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_set_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_make_temp_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_link"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_create_symlink"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_set_modified_time"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_rename"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_list_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_stat_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_stat_field"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_bound_enter"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_bound_exit"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" (PWild) (EVar "None"))
(DTypeSig true "jsWireParam" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireParam" ((PLit (LString "Unit"))) (ELit (LString "")))
(DFunDef false "jsWireParam" ((PVar "head")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param ")) (EApp (EVar "$core.display") (EApp (EVar "jsWireTy") (EVar "head")))) (ELit (LString ")"))))
(DTypeSig true "jsWireResult" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireResult" ((PLit (LString "Unit"))) (ELit (LString "")))
(DFunDef false "jsWireResult" ((PLit (LString "String"))) (ELit (LString "")))
(DFunDef false "jsWireResult" ((PVar "head")) (EBinOp "++" (EBinOp "++" (ELit (LString " (result ")) (EApp (EVar "$core.display") (EApp (EVar "jsWireTy") (EVar "head")))) (ELit (LString ")"))))
(DTypeSig true "jsWireTy" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireTy" ((PLit (LString "Int"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "U64"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "I64"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "Float"))) (ELit (LString "f64")))
(DFunDef false "jsWireTy" (PWild) (ELit (LString "i32")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmSymbol" true))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false) (mem "joinWith" false))))
(DData Public "JsImport" () ((variant "JsImport" (ConNamed (field "medakaName" (TyCon "String")) (field "jsName" (TyCon "String")) (field "params" (TyApp (TyCon "List") (TyCon "String"))) (field "result" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "JsImport")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "JsImport" ((rf "medakaName" (PVar "$der$a0")) (rf "jsName" (PVar "$der$a1")) (rf "params" (PVar "$der$a2")) (rf "result" (PVar "$der$a3"))) false) (PRec "JsImport" ((rf "medakaName" (PVar "$der$b0")) (rf "jsName" (PVar "$der$b1")) (rf "params" (PVar "$der$b2")) (rf "result" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "JsImport")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "JsImport" ((rf "medakaName" (PVar "$der$a0")) (rf "jsName" (PVar "$der$a1")) (rf "params" (PVar "$der$a2")) (rf "result" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "JsImport {")) (ELit (LString " medakaName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", jsName = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", params = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", result = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Public "PlannedImport" () ((variant "PlannedImport" (ConNamed (field "namespace" (TyCon "String")) (field "field" (TyCon "String")) (field "watSymbol" (TyCon "String")) (field "signature" (TyCon "String")) (field "parameterCount" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PlannedImport")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PlannedImport" ((rf "namespace" (PVar "$der$a0")) (rf "field" (PVar "$der$a1")) (rf "watSymbol" (PVar "$der$a2")) (rf "signature" (PVar "$der$a3")) (rf "parameterCount" (PVar "$der$a4"))) false) (PRec "PlannedImport" ((rf "namespace" (PVar "$der$b0")) (rf "field" (PVar "$der$b1")) (rf "watSymbol" (PVar "$der$b2")) (rf "signature" (PVar "$der$b3")) (rf "parameterCount" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "PlannedImport")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PlannedImport" ((rf "namespace" (PVar "$der$a0")) (rf "field" (PVar "$der$a1")) (rf "watSymbol" (PVar "$der$a2")) (rf "signature" (PVar "$der$a3")) (rf "parameterCount" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PlannedImport {")) (ELit (LString " namespace = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", field = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", watSymbol = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", signature = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", parameterCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DTypeSig true "jsWrapperUses" (TyFun (TyCon "JsImport") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsWrapperUses" ((PVar "imp")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "jsParamUses")) (EFieldAccess (EVar "imp") "params")) (EApp (EVar "jsResultUses") (EFieldAccess (EVar "imp") "result"))))
(DTypeSig false "jsParamUses" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsParamUses" ((PLit (LString "Array"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3)))))
(DFunDef false "jsParamUses" ((PLit (LString "String"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "jsParamUses" ((PLit (LString "Float"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" ((PLit (LString "U64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" ((PLit (LString "I64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" (PWild) (EListLit))
(DTypeSig false "jsResultUses" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsResultUses" ((PLit (LString "Float"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" ((PLit (LString "U64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" ((PLit (LString "I64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" (PWild) (EListLit))
(DTypeSig true "plannedEnv" (TyFun (TyCon "String") (TyCon "PlannedImport")))
(DFunDef false "plannedEnv" ((PVar "key")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "result")) (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EVar "None"))) (EApp (EVar "hostImportAbiOf") (EVar "key")))) (DoExpr (ERecordCreate "PlannedImport" ((fa "namespace" (ELit (LString "env"))) (fa "field" (EVar "key")) (fa "watSymbol" (EVar "key")) (fa "signature" (EApp (EApp (EVar "wireSignature") (EVar "params")) (EVar "result"))) (fa "parameterCount" (EApp (EVar "listLen") (EVar "params"))))))))
(DTypeSig true "plannedJs" (TyFun (TyCon "JsImport") (TyCon "PlannedImport")))
(DFunDef false "plannedJs" ((PVar "imp")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EMethodRef "map") (EVar "jsWireParam")) (EFieldAccess (EVar "imp") "params")))) (DoExpr (ERecordCreate "PlannedImport" ((fa "namespace" (ELit (LString "jsffi"))) (fa "field" (EApp (EVar "jsImportField") (EVar "imp"))) (fa "watSymbol" (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WJSImport") (EFieldAccess (EVar "imp") "medakaName")))) (fa "signature" (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EVar "params")) (EApp (EVar "jsWireResult") (EFieldAccess (EVar "imp") "result")))) (fa "parameterCount" (EApp (EVar "listLen") (EVar "params"))))))))
(DTypeSig false "wireSignature" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "wireSignature" ((PVar "params") (PVar "result")) (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ")"))))) (EVar "params"))) (EMatch (EVar "result") (arm (PCon "Some" (PVar "r")) () (EBinOp "++" (EBinOp "++" (ELit (LString " (result ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ")")))) (arm (PCon "None") () (ELit (LString ""))))))
(DTypeSig true "jsImportField" (TyFun (TyCon "JsImport") (TyCon "String")))
(DFunDef false "jsImportField" ((PVar "imp")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "jsName"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "imp") "params")))) (ELit (LString "->"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "result"))) (ELit (LString ""))))
(DTypeSig true "hostImportSigOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "hostImportSigOf" ((PVar "key")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "params") (PVar "result"))) (EApp (EApp (EVar "wireSignature") (EVar "params")) (EVar "result")))) (EApp (EVar "hostImportAbiOf") (EVar "key"))))
(DTypeSig false "hostImportAbiOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_words"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_err_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fmt"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fmt_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_exit"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_wall_time_sec"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_monotonic_sec"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sleep_ms"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_fetch_text"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cbrt"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_exp"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log2"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log10"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sin"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cos"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_tan"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_asin"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_acos"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_atan"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sinh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cosh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_tanh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_pow"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_atan2"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_hypot"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_exists"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_entry_exists"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_get_env"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_line"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_all"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_exactly"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_os_entropy"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_rng_seed"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_executable_path"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_args_count"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_arg_len"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_arg_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_result_len"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_result_word"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_commit"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fixed"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fixed_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_sig"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_sig_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_str_to_float"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_str_to_float_ok"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_grant_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_grant_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_canonicalize_path"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_append_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_create_private_entry"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_make_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_remove_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_remove_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_fsync"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_is_symlink"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_set_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_make_temp_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_link"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_create_symlink"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_set_modified_time"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_rename"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_list_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_stat_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_stat_field"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_bound_enter"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_bound_exit"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" (PWild) (EVar "None"))
(DTypeSig true "jsWireParam" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireParam" ((PLit (LString "Unit"))) (ELit (LString "")))
(DFunDef false "jsWireParam" ((PVar "head")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param ")) (EApp (EVar "$core.display") (EApp (EVar "jsWireTy") (EVar "head")))) (ELit (LString ")"))))
(DTypeSig true "jsWireResult" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireResult" ((PLit (LString "Unit"))) (ELit (LString "")))
(DFunDef false "jsWireResult" ((PLit (LString "String"))) (ELit (LString "")))
(DFunDef false "jsWireResult" ((PVar "head")) (EBinOp "++" (EBinOp "++" (ELit (LString " (result ")) (EApp (EVar "$core.display") (EApp (EVar "jsWireTy") (EVar "head")))) (ELit (LString ")"))))
(DTypeSig true "jsWireTy" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireTy" ((PLit (LString "Int"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "U64"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "I64"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "Float"))) (ELit (LString "f64")))
(DFunDef false "jsWireTy" (PWild) (ELit (LString "i32")))
