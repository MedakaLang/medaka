# META
source_lines=909
stages=DESUGAR,MARK
# SOURCE
-- The runtime helper blocks: their order in a module, and what each defines, calls,
-- depends on and names.

import backend.wasm_symbols.{WasmSymbol(..)}
import backend.wasm_closures.{
  ClosureReach(..), ClosureUse, appliesArray, ascending, closureReach,
  closureTypes, everyClosureUse, isDirectArity, partialCodes, partialCounts
}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omFromPairs, omHasKey, omLookup
}
import support.util.{contains, filterList, isEmptyL}
import backend.wasm_demand_plan.{WasmDemandPlan(..), hasWasmHelper}

-- The types every program with closures declares for them.  The rest depend on the
-- closures it makes (`closureTypes`).
export
closPhysicalTypes : List String
closPhysicalTypes = ["argarr", "clos"]

export
helperOrder : List String
helperOrder = [
  "closApplyLines",
  "ioRuntimeLines",
  "ioStrRuntimeLines",
  "strLeafRuntimeLines",
  "strConcatRuntimeLines",
  "appendRuntimeLines",
  "valueEqRuntimeLines",
  "valueAddRuntimeLines",
  "valueSubRuntimeLines",
  "valueMulRuntimeLines",
  "valueDivRuntimeLines",
  "valueModRuntimeLines",
  "valueCmpNumRuntimeLines",
  "u64RuntimeLines",
  "i64RuntimeLines",
  "stderrRuntimeLines",
  "rngRuntimeLines",
  "hashRuntimeLines",
  "hashStringRuntimeLines",
  "floatRemRuntimeLines",
  "floatRuntimeLines",
  "hashFloatRuntimeLines",
  "randomFloatRuntimeLines",
  "strSearchRuntimeLines",
  "strToIntRuntimeLines",
  "strReverseRuntimeLines",
  "strJoinRuntimeLines",
  "utf8LossyRuntimeLines",
  "strCodecRuntimeLines",
  "byteBlockRuntimeLines",
  "charFromCodeRuntimeLines",
  "charClassRuntimeLines",
  "readJobRuntimeLines",
  "ioPushPathLines",
  "ioPushPathMoreLines",
  "ioPushGrantLines",
  "ioPushGrantMoreLines",
  "ioResultLines",
  "ioRefusedPanicLines",
  "ioReadFileLines",
  "ioFetchTextLines",
  "ioFileExistsLines",
  "ioPathEntryExistsLines",
  "ioCanonicalizeLines",
  "ioWriteFileLines",
  "ioAppendFileLines",
  "ioRenameLines",
  "ioListDirLines",
  "ioStatFileLines",
  "ioMakeDirLines",
  "ioCreatePrivateEntryLines",
  "ioRemoveFileLines",
  "ioRemoveDirLines",
  "ioFsyncLines",
  "ioFileModeLines",
  "ioWriteFileModeLines",
  "ioIsSymlinkLines",
  "ioSetFileModeLines",
  "ioMakeTempDirLines",
  "ioReadLinkLines",
  "ioCreateSymlinkLines",
  "ioSetModifiedTimeLines",
  "ioGetEnvLines",
  "ioReadLineLines",
  "ioReadAllLines",
  "ioReadAllBytesLines",
  "ioReadExactlyLines",
  "ioExecutablePathLines",
  "jsffiArrayLines",
  "jsffiResultStrLines",
  "ioArgsLines",
  "writeFileBytesLines",
  "osEntropyLines",
  "readFileBytesLines",
  "copyFileLines",
  "floatStrLines",
  "floatFixedLines",
  "floatSigLines",
  "stderrWordLines",
  "trapIntRuntimeLines",
  "intRuntimeLines",
  "siteRuntimeLines",
  "strSliceAtRuntimeLines",
  "argCheckRuntimeLines",
  "intI32RuntimeLines",
]

-- What a helper block's text holds that another part of the module can name: the
-- functions it defines, each with the operand count a call of it supplies, the
-- functions outside the block it calls, and the types and globals it names, each with
-- how often.  The emitter declares the functions before any body
-- (`declarePlannedHelpers`, wasm_preamble.mdk); `wasm_preamble_test.mdk` holds each
-- row to the text the block renders.
public export data HelperManifest = HelperManifest {
  defines : List (String, Int),
  calls : List String,
  namedUses : List (WasmSymbol, Int),
} deriving (Eq, Debug)

-- the functions a block defines, each with its operand count, and those it calls
data HelperFunctions = HelperFunctions (List (String, Int)) (List String)

-- What selects between the forms the text of a helper block has: whether the module
-- has the `I64` and the `U64` kernels, the `Int` operators and shifts it checks,
-- whether a failed match writes its own message, and the closures it holds.
data HelperForm = HelperForm {
  i64 : Bool,
  u64 : Bool,
  ints : List String,
  nonexhaustive : Bool,
  closures : ClosureUse,
}

-- the form that defines, calls and names the most
widestForm : HelperForm
widestForm = HelperForm {
  i64 = True,
  u64 = True,
  ints = ["add", "sub", "mul", "div", "neg", "left", "right"],
  nonexhaustive = True,
  closures = everyClosureUse,
}

-- the form [plan] selects
plannedForm : WasmDemandPlan -> HelperForm
plannedForm plan = HelperForm {
  i64 = hasWasmHelper plan "i64RuntimeLines",
  u64 = hasWasmHelper plan "u64RuntimeLines",
  ints = plan.intHelpers,
  nonexhaustive = plan.nonexhaustiveRuntime,
  closures = plan.closureUse,
}

-- [name]'s manifest as [plan] selects its text.
export
helperManifest : WasmDemandPlan -> String -> HelperManifest
helperManifest plan name =
  let form = plannedForm plan
  let (HelperFunctions defines calls) = functionsIn form name
  HelperManifest {
    defines = defines,
    calls = calls,
    namedUses = namedUsesIn form name,
  }

closApplyFunctions : ClosureReach -> HelperFunctions
closApplyFunctions reach =
  let codes = partialCodes reach
  let applied = ascending reach.use.applied
  HelperFunctions
    (map (n => (n, 2)) (filterList (== "mdk_pap") codes)
      ++ (if appliesArray reach then [("__mdk_apply", 2)] else [])
      ++ map (n => ("mdk_ap" ++ intToString n, n + 1)) applied
      ++ map
        (n => ("mdk_pap" ++ intToString n, n + 1))
        (filterList isDirectArity (partialCounts reach)))
    []

-- the functions the block [name] defines in [form], and those it calls
functionsIn : HelperForm -> String -> HelperFunctions
functionsIn form "closApplyLines" =
  closApplyFunctions (closureReach form.closures)
functionsIn _ "ioRuntimeLines" =
  HelperFunctions
    [
      ("mdk_unbox_int", 1),
      ("mdk_box_int", 1),
      ("mdk_box_wide_int", 1),
      ("mdk_write_digits", 1),
      ("mdk_print_int", 1),
      ("mdk_print_bool", 1),
    ]
    ["mdk_write_byte"]
functionsIn _ "ioStrRuntimeLines" =
  HelperFunctions
    [
      ("mdk_u8_word", 2),
      ("mdk_print_bytes", 1),
      ("mdk_print_str", 1),
      ("mdk_print_strln", 1),
      ("mdk_int_to_str", 1),
    ]
    ["mdk_write_words", "mdk_write_byte"]
functionsIn _ "strLeafRuntimeLines" =
  HelperFunctions
    [
      ("mdk_cp_count", 2),
      ("mdk_byte_off", 3),
      ("mdk_str_append", 2),
      ("mdk_char_to_str", 1),
      ("mdk_str_slice", 3),
      ("mdk_str_cp_at_byte", 2),
      ("mdk_str_slice_bytes", 3),
      ("mdk_str_upper", 1),
      ("mdk_str_lower", 1),
      ("mdk_dbg_esc_byte", 4),
      ("mdk_dbg_quote", 2),
      ("mdk_debug_string_lit", 1),
      ("mdk_debug_char_lit", 1),
      ("mdk_bytes_match_at", 3),
      ("mdk_str_starts_with", 2),
      ("mdk_str_ends_with", 2),
    ]
    []
functionsIn _ "strConcatRuntimeLines" =
  HelperFunctions [("mdk_str_concat", 1)] []
functionsIn _ "appendRuntimeLines" =
  HelperFunctions [("mdk_append", 2)] ["mdk_str_append"]
functionsIn _ "valueEqRuntimeLines" =
  HelperFunctions
    [
      ("mdk_value_eq", 2),
      ("mdk_value_cmp", 2),
      ("mdk_value_lt", 2),
      ("mdk_value_le", 2),
      ("mdk_value_gt", 2),
      ("mdk_value_ge", 2),
    ]
    ["mdk_str_cmp", "mdk_str_eq", "mdk_unbox_int"]
functionsIn _ "valueAddRuntimeLines" = valueArithFunctions "add" ["mdk_int_add"]
functionsIn _ "valueSubRuntimeLines" = valueArithFunctions "sub" ["mdk_int_sub"]
functionsIn _ "valueMulRuntimeLines" = valueArithFunctions "mul" ["mdk_int_mul"]
functionsIn form "valueDivRuntimeLines" =
  valueArithFunctions
    "div"
    (["mdk_int_div", "mdk_write_err_word"]
      ++ (if form.i64 then ["mdk_i64_div"] else []))
functionsIn _ "valueModRuntimeLines" =
  valueArithFunctions "mod" ["mdk_float_rem", "mdk_write_err_word"]
functionsIn _ "valueCmpNumRuntimeLines" =
  HelperFunctions
    [
      ("mdk_value_eq_num", 2),
      ("mdk_value_cmp_num", 2),
      ("mdk_value_lt_num", 2),
      ("mdk_value_le_num", 2),
      ("mdk_value_gt_num", 2),
      ("mdk_value_ge_num", 2),
    ]
    ["mdk_unbox_int"]
functionsIn _ "u64RuntimeLines" =
  HelperFunctions
    [("mdk_u64_shl", 2), ("mdk_u64_shr", 2), ("mdk_u64_mulhi", 2)]
    []
functionsIn _ "i64RuntimeLines" = HelperFunctions [("mdk_i64_div", 2)] []
functionsIn _ "stderrRuntimeLines" =
  HelperFunctions
    [("mdk_eprint_str", 1), ("mdk_eprint_strln", 1), ("mdk_eprint_bytes", 1)]
    ["mdk_write_err_byte"]
functionsIn _ "rngRuntimeLines" =
  HelperFunctions
    [
      ("mdk_rng_ensure", 0),
      ("mdk_next_u64", 0),
      ("mdk_random_int", 2),
      ("mdk_random_bool", 0),
      ("mdk_random_char", 0),
    ]
    ["mdk_rng_seed"]
functionsIn _ "hashRuntimeLines" =
  HelperFunctions
    [("mdk_hash_mix64", 1), ("mdk_hash_int", 1), ("mdk_hash_bool", 1)]
    []
functionsIn _ "hashStringRuntimeLines" =
  HelperFunctions [("mdk_hash_string", 1)] []
functionsIn _ "floatRemRuntimeLines" = HelperFunctions [("mdk_float_rem", 2)] []
functionsIn _ "floatRuntimeLines" =
  HelperFunctions
    [
      ("mdk_int_to_float", 1),
      ("mdk_float_to_int", 1),
      ("mdk_round", 1),
      ("mdk_float_to_str", 1),
    ]
    ["mdk_float_fmt", "mdk_float_fmt_byte"]
functionsIn _ "hashFloatRuntimeLines" =
  HelperFunctions [("mdk_hash_float", 1)] ["mdk_hash_mix64"]
functionsIn _ "randomFloatRuntimeLines" =
  HelperFunctions [("mdk_random_float", 0)] ["mdk_next_u64"]
functionsIn _ "strSearchRuntimeLines" =
  HelperFunctions
    [
      ("mdk_str_index_of", 2),
      ("mdk_str_count_occ", 2),
      ("mdk_str_find_from", 3),
      ("mdk_str_last_index_of", 2),
      ("mdk_str_eq", 2),
      ("mdk_str_cmp", 2),
      ("mdk_str_compare", 2),
    ]
    ["mdk_cp_count", "mdk_bytes_match_at"]
functionsIn _ "strToIntRuntimeLines" =
  HelperFunctions [("mdk_str_to_int", 1)] ["mdk_box_int"]
functionsIn _ "strReverseRuntimeLines" =
  HelperFunctions [("mdk_str_reverse", 1)] []
functionsIn _ "strJoinRuntimeLines" = HelperFunctions [("mdk_str_join", 2)] []
functionsIn _ "utf8LossyRuntimeLines" =
  HelperFunctions
    [
      ("mdk_utf8_step", 3),
      ("mdk_utf8_valid_count", 1),
      ("mdk_u8_to_str_lossy", 1),
    ]
    []
functionsIn _ "strCodecRuntimeLines" =
  HelperFunctions
    [
      ("mdk_str_to_chars", 1),
      ("mdk_utf8_nbytes", 1),
      ("mdk_utf8_emit_at", 3),
      ("mdk_chars_to_str", 1),
      ("mdk_str_to_utf8_bytes", 1),
      ("mdk_utf8_bytes_to_str", 1),
    ]
    ["mdk_unbox_int", "mdk_u8_to_str_lossy"]
functionsIn _ "byteBlockRuntimeLines" =
  HelperFunctions
    [
      ("mdk_bb_copy", 2),
      ("mdk_bb_from_int_array", 1),
      ("mdk_bb_to_int_array", 1),
      ("mdk_bb_from_string", 1),
      ("mdk_bb_to_string", 1),
      ("mdk_bb_write_stdout", 1),
      ("mdk_sha_get", 2),
      ("mdk_sha_set", 3),
      ("mdk_sha_k", 1),
      ("mdk_sha_block", 4),
      ("mdk_sha256", 1),
    ]
    ["mdk_unbox_int", "mdk_u8_to_str_lossy", "mdk_print_bytes"]
functionsIn _ "charFromCodeRuntimeLines" =
  HelperFunctions [("mdk_char_from_code", 1)] []
functionsIn _ "charClassRuntimeLines" =
  HelperFunctions
    [
      ("mdk_char_is_alpha", 1),
      ("mdk_char_is_space", 1),
      ("mdk_char_is_upper", 1),
      ("mdk_char_is_lower", 1),
      ("mdk_char_is_punct", 1),
      ("mdk_char_to_upper", 1),
      ("mdk_char_to_lower", 1),
    ]
    []
functionsIn _ "readJobRuntimeLines" =
  HelperFunctions [("mdk_read_job_take", 1), ("mdk_read_job_cancel", 1)] []
functionsIn _ "ioPushPathLines" =
  HelperFunctions [("mdk_push_path", 1)] ["mdk_path_reset", "mdk_path_push"]
functionsIn _ "ioPushPathMoreLines" =
  HelperFunctions [("mdk_push_path_more", 1)] ["mdk_path_push"]
functionsIn _ "ioPushGrantLines" =
  HelperFunctions [("mdk_push_grant", 1)] ["mdk_grant_reset", "mdk_grant_push"]
functionsIn _ "ioPushGrantMoreLines" =
  HelperFunctions [("mdk_push_grant_more", 1)] ["mdk_grant_push"]
functionsIn _ "ioResultLines" =
  HelperFunctions
    [("mdk_io_result_bytes", 1), ("mdk_io_result_to_str", 0)]
    ["mdk_result_len", "mdk_result_word", "mdk_u8_to_str_lossy"]
functionsIn _ "ioRefusedPanicLines" =
  HelperFunctions
    [("mdk_refused_panic", 0), ("mdk_err_u8arr", 1)]
    ["mdk_io_result_bytes", "mdk_write_err_byte"]
functionsIn _ "ioReadFileLines" =
  HelperFunctions
    [("mdk_str_not_utf8", 1), ("mdk_read_file_io", 2)]
    (grantedPathCalls [
      "mdk_read_file", "mdk_io_result_bytes", "mdk_utf8_valid_count"
    ])
functionsIn _ "ioFetchTextLines" =
  HelperFunctions
    [("mdk_fetch_text_io", 2)]
    (grantedPathCalls ["mdk_fetch_text"])
functionsIn _ "ioFileExistsLines" =
  HelperFunctions
    [("mdk_file_exists_io", 2)]
    ["mdk_push_grant", "mdk_push_path", "mdk_file_exists", "mdk_refused_panic"]
functionsIn _ "ioPathEntryExistsLines" =
  HelperFunctions
    [("mdk_path_entry_exists_io", 2)]
    [
      "mdk_push_grant", "mdk_push_path", "mdk_path_entry_exists",
      "mdk_refused_panic"
    ]
functionsIn _ "ioCanonicalizeLines" =
  HelperFunctions
    [("mdk_canonicalize_path_io", 2)]
    (grantedPathCalls ["mdk_canonicalize_path"])
functionsIn _ "ioWriteFileLines" =
  HelperFunctions [("mdk_write_file_io", 3)] (writtenPathCalls "mdk_write_file")
functionsIn _ "ioAppendFileLines" =
  HelperFunctions
    [("mdk_append_file_io", 3)]
    (writtenPathCalls "mdk_append_file")
functionsIn _ "ioRenameLines" =
  HelperFunctions
    [("mdk_rename_io", 4)]
    (grantedPathCalls [
      "mdk_grant_push", "mdk_push_grant_more", "mdk_push_path_more",
      "mdk_rename"
    ])
functionsIn _ "ioListDirLines" =
  HelperFunctions
    [("mdk_list_dir_io", 2)]
    (grantedPathCalls [
      "mdk_list_dir", "mdk_io_result_bytes", "mdk_u8_to_str_lossy"
    ])
functionsIn _ "ioStatFileLines" =
  HelperFunctions
    [("mdk_stat_file_io", 2)]
    (grantedPathCalls ["mdk_stat_file", "mdk_box_int", "mdk_stat_field"])
functionsIn _ "ioCreatePrivateEntryLines" =
  HelperFunctions
    [("mdk_create_private_entry_io", 3)]
    (grantedPathCalls ["mdk_create_private_entry"])
functionsIn _ "ioMakeDirLines" =
  HelperFunctions [("mdk_make_dir_io", 2)] (grantedPathCalls ["mdk_make_dir"])
functionsIn _ "ioRemoveFileLines" =
  HelperFunctions
    [("mdk_remove_file_io", 2)]
    (grantedPathCalls ["mdk_remove_file"])
functionsIn _ "ioRemoveDirLines" =
  HelperFunctions
    [("mdk_remove_dir_io", 2)]
    (grantedPathCalls ["mdk_remove_dir"])
functionsIn _ "ioFsyncLines" =
  HelperFunctions [("mdk_fsync_io", 2)] (grantedPathCalls ["mdk_fsync"])
functionsIn _ "ioFileModeLines" =
  HelperFunctions
    [("mdk_file_mode_io", 2)]
    (grantedPathCalls ["mdk_file_mode", "mdk_box_int", "mdk_stat_field"])
functionsIn _ "ioWriteFileModeLines" =
  HelperFunctions
    [("mdk_write_file_mode_io", 4)]
    ("mdk_unbox_int" :: writtenPathCalls "mdk_write_file_mode")
functionsIn _ "ioIsSymlinkLines" =
  HelperFunctions
    [("mdk_is_symlink_io", 2)]
    (grantedPathCalls ["mdk_is_symlink"])
functionsIn _ "ioSetFileModeLines" =
  HelperFunctions
    [("mdk_set_file_mode_io", 3)]
    ("mdk_unbox_int" :: grantedPathCalls ["mdk_set_file_mode"])
functionsIn _ "ioMakeTempDirLines" =
  HelperFunctions
    [("mdk_make_temp_dir_io", 1)]
    ["mdk_push_path", "mdk_make_temp_dir", "mdk_io_result_to_str"]
functionsIn _ "ioReadLinkLines" =
  HelperFunctions [("mdk_read_link_io", 2)] (grantedPathCalls ["mdk_read_link"])
functionsIn _ "ioCreateSymlinkLines" =
  HelperFunctions
    [("mdk_create_symlink_io", 3)]
    (grantedPathCalls ["mdk_push_path_more", "mdk_create_symlink"])
functionsIn _ "ioSetModifiedTimeLines" =
  HelperFunctions
    [("mdk_set_modified_time_io", 3)]
    (grantedPathCalls ["mdk_set_modified_time"])
functionsIn _ "ioGetEnvLines" =
  HelperFunctions
    [("mdk_get_env_io", 1)]
    ["mdk_push_path", "mdk_get_env", "mdk_io_result_to_str"]
functionsIn _ "ioReadLineLines" =
  HelperFunctions
    [("mdk_read_line_io", 0), ("mdk_read_line_opt_io", 0)]
    ["mdk_read_line", "mdk_io_result_to_str"]
functionsIn _ "ioReadAllLines" =
  HelperFunctions
    [("mdk_read_all_io", 0)]
    ["mdk_read_all", "mdk_io_result_to_str"]
functionsIn _ "ioReadAllBytesLines" =
  HelperFunctions
    [("mdk_read_all_bytes_io", 0)]
    ["mdk_read_all", "mdk_io_result_bytes"]
functionsIn _ "ioReadExactlyLines" =
  HelperFunctions
    [("mdk_read_exactly_io", 1)]
    ["mdk_read_exactly", "mdk_io_result_to_str"]
functionsIn _ "ioExecutablePathLines" =
  HelperFunctions
    [("mdk_executable_path_io", 0)]
    ["mdk_executable_path", "mdk_io_result_to_str"]
functionsIn _ "jsffiArrayLines" =
  HelperFunctions
    [
      ("mdk_jsffi_push_ints", 1),
      ("mdk_jsffi_result_i64", 1),
      ("mdk_jsffi_copy_back", 2),
    ]
    ["mdk_unbox_int", "mdk_path_push", "mdk_result_word", "mdk_box_int"]
functionsIn _ "jsffiResultStrLines" =
  HelperFunctions
    [("mdk_jsffi_result_str", 1)]
    ["mdk_io_result_bytes", "mdk_u8_to_str_lossy"]
functionsIn _ "ioArgsLines" =
  HelperFunctions
    [("mdk_arg_to_str", 1), ("mdk_args_io", 0)]
    ["mdk_arg_len", "mdk_arg_byte", "mdk_u8_to_str_lossy", "mdk_args_count"]
functionsIn _ "writeFileBytesLines" =
  HelperFunctions
    [("mdk_write_file_bytes_io", 3)]
    ("mdk_unbox_int" :: writtenPathCalls "mdk_write_file_commit")
functionsIn _ "osEntropyLines" =
  HelperFunctions
    [("mdk_os_entropy_io", 1)]
    ["mdk_os_entropy", "mdk_refused_panic", "mdk_io_result_bytes"]
functionsIn _ "copyFileLines" =
  HelperFunctions
    [("mdk_copy_file_io", 4)]
    [
      "mdk_read_file_bytes_io",
      "mdk_write_file_bytes_io",
      "mdk_u8_to_str_lossy",
    ]
functionsIn _ "readFileBytesLines" =
  HelperFunctions
    [("mdk_read_file_bytes_io", 2)]
    (grantedPathCalls ["mdk_read_file", "mdk_io_result_bytes"])
functionsIn _ "floatStrLines" =
  HelperFunctions
    [("mdk_string_to_float", 1)]
    [
      "mdk_path_reset", "mdk_path_push", "mdk_str_to_float",
      "mdk_str_to_float_ok"
    ]
functionsIn _ "floatFixedLines" =
  HelperFunctions
    [("mdk_float_to_fixed", 2)]
    ["mdk_float_fixed", "mdk_float_fixed_byte"]
functionsIn _ "floatSigLines" =
  HelperFunctions
    [("mdk_float_to_significant", 2)]
    ["mdk_float_sig", "mdk_float_sig_byte"]
functionsIn _ "stderrWordLines" =
  HelperFunctions [("mdk_write_err_word", 1)] ["mdk_write_err_byte"]
functionsIn _ "trapIntRuntimeLines" =
  HelperFunctions
    [("mdk_write_err_digits", 1), ("mdk_write_err_int", 1)]
    ["mdk_write_err_byte"]
functionsIn form "intRuntimeLines" = intFunctions form.ints
functionsIn form "siteRuntimeLines" = HelperFunctions
  (("mdk_write_err_loc", 1)
    :: (if form.nonexhaustive then [("mdk_trap_nonexh", 1)] else []))
  ["mdk_write_err_byte", "mdk_write_err_int", "mdk_write_err_word"]
functionsIn _ "strSliceAtRuntimeLines" =
  HelperFunctions
    [("mdk_str_slice_bytes_at", 4)]
    ["mdk_str_slice_bytes", "mdk_write_err_loc", "mdk_write_err_word"]
functionsIn _ "argCheckRuntimeLines" =
  HelperFunctions
    [("mdk_array_size", 1), ("mdk_bb_size", 1), ("mdk_float64_offset", 2)]
    ["mdk_unbox_int", "mdk_write_err_word", "mdk_write_err_int"]
functionsIn _ "intI32RuntimeLines" =
  HelperFunctions [("mdk_int_i32", 1)] ["mdk_unbox_int"]
functionsIn _ name =
  panic ("internal error: unknown-wasm-helper-manifest: " ++ name)

export
helperFunctionNames : List String
helperFunctionNames = map fst helperFunctionBlocks

-- every function a helper block defines, with the block's name
helperFunctionBlocks : List (String, String)
helperFunctionBlocks =
  flatMap
    (block =>
      let (HelperFunctions defines _) = functionsIn widestForm block
      map ((f, _) => (f, block)) defines)
    helperOrder

-- The blocks that hold no text: each stands for host functions the core runtime
-- writes through, which a module declares whether or not its source names them.
importBlocks : List (String, List String)
importBlocks = [
  ("ioByteImportLines", ["mdk_write_byte"]),
  ("floatFmtImportLines", ["mdk_float_fmt", "mdk_float_fmt_byte"]),
  ("stderrByteImportLines", ["mdk_write_err_byte"]),
]

-- the functions the block [name] calls outside itself in [form]; a block of
-- `importBlocks` holds no text, so it calls none
callsIn : HelperForm -> String -> List String
callsIn form name =
  if isImportBlock name then
    []
  else
    let (HelperFunctions _ calls) = functionsIn form name
    calls

isImportBlock : String -> Bool
isImportBlock name = any ((block, _) => block == name) importBlocks

-- The block that defines each helper function, or that stands for the host function.
export
helperBlockIndex : Unit -> OrdMap String
helperBlockIndex () =
  let imported =
    flatMap ((block, keys) => map (key => (key, block)) keys) importBlocks
  omFromPairs (imported ++ helperFunctionBlocks) omEmpty

-- The blocks the block [name] calls into, found in [blocks] (`helperBlockIndex`), in a
-- module that uses `I64` where [wide]
export
helperDependencies : OrdMap String -> Bool -> String -> List String
helperDependencies blocks wide name =
  filterMap (f => omLookup f blocks) (callsIn { widestForm | i64 = wide } name)

-- the host functions the blocks [names] call
export
helperHostKeys : List String -> List String
helperHostKeys names =
  let defined = omFromNames helperFunctionNames omEmpty
  filterList
    (f => not (omHasKey f defined))
    (flatMap (callsIn widestForm) names)

-- the types the block [name] names, in its widest form
export
helperTypes : String -> List String
helperTypes name =
  if isImportBlock name then
    []
  else
    filterMap
      ((symbol, _) => match symbol
        WasmType ty => Some ty
        _ => None)
      (namedUsesIn widestForm name)

-- a `$mdk_value_<op>` helper: the Int arm through the box seam and [more]
valueArithFunctions : String -> List String -> HelperFunctions
valueArithFunctions op more =
  HelperFunctions
    [("mdk_value_" ++ op, 2)]
    (["mdk_box_int", "mdk_unbox_int"] ++ more)

-- an IO helper that pushes its grant and path, calls [rest], and returns its
-- result as a String
grantedPathCalls : List String -> List String
grantedPathCalls rest =
  ["mdk_push_grant", "mdk_push_path", "mdk_io_result_to_str"] ++ rest

-- an IO helper that also pushes the bytes it writes, then calls [commit]
writtenPathCalls : String -> List String
writtenPathCalls commit =
  grantedPathCalls ["mdk_write_file_reset", "mdk_write_file_push", commit]

-- `intRuntimeLines`' functions for the operators in [used]: the overflow writer
-- every checked operator calls, then the operators and the shifts, each in its
-- own fixed order.
intFunctions : List String -> HelperFunctions
intFunctions used =
  let arith =
    filterList (op => contains op used) ["add", "sub", "mul", "div", "neg"]
  let shifts = filterList (dir => contains dir used) ["left", "right"]
  let core =
    if isEmptyL arith then
      []
    else
      [("mdk_int_operand", 1), ("mdk_int_overflow", 4)]
  let traps =
    if isEmptyL arith && isEmptyL shifts then
      []
    else
      ["mdk_write_err_byte", "mdk_write_err_int", "mdk_write_err_word"]
  HelperFunctions
    (core
      ++ map intOpFunc arith
      ++ map (dir => ("mdk_shift_" ++ dir, 2)) shifts)
    (traps ++ (if isEmptyL arith then [] else ["mdk_write_err_loc"]))

intOpFunc : String -> (String, Int)
intOpFunc "neg" = ("mdk_int_neg", 2)
intOpFunc op = ("mdk_int_" ++ op, 3)

-- The types a helper that returns `Ok`/`Err` over one string uses once each.
resultStrUses : List (WasmSymbol, Int)
resultStrUses =
  [(WasmType "C_Err", 1), (WasmType "C_Ok", 1), (WasmType "str", 1)]

-- Counts include signatures, locals and instructions, so repeated uses cannot
-- disappear behind a set-valued dependency. These rows never read rendered text.
namedUsesIn : HelperForm -> String -> List (WasmSymbol, Int)
-- The counts are those of `everyClosureUse`; a narrower one names fewer types.
namedUsesIn form "closApplyLines" =
  let declared = closPhysicalTypes ++ closureTypes (closureReach form.closures)
  map
    ((name, count) => (WasmType name, count))
    (filterList
      ((name, _) => contains name declared)
      [
        ("argarr", 78),
        ("clos", 8),
        ("clos1", 8),
        ("clos2", 10),
        ("clos3", 12),
        ("clos4", 14),
        ("closn", 3),
        ("codety", 2),
        ("slot2", 3),
        ("slot3", 4),
        ("slot4", 5),
        ("slot5", 6),
      ])
namedUsesIn _ "ioRuntimeLines" = [(WasmType "boxint", 3)]
namedUsesIn _ "ioStrRuntimeLines" = [(WasmType "str", 5), (WasmType "u8arr", 7)]
namedUsesIn _ "strLeafRuntimeLines" =
  [(WasmType "str", 52), (WasmType "u8arr", 81)]
namedUsesIn _ "strConcatRuntimeLines" =
  [(WasmType "C_Cons", 9), (WasmType "str", 8), (WasmType "u8arr", 5)]
namedUsesIn _ "appendRuntimeLines" =
  [(WasmType "C_Cons", 15), (WasmType "str", 3)]
namedUsesIn _ "stderrRuntimeLines" =
  [(WasmType "str", 3), (WasmType "u8arr", 4)]
namedUsesIn _ "hashStringRuntimeLines" =
  [(WasmType "str", 2), (WasmType "u8arr", 2)]
namedUsesIn _ "floatRuntimeLines" =
  [(WasmType "float", 4), (WasmType "str", 2), (WasmType "u8arr", 3)]
namedUsesIn _ "hashFloatRuntimeLines" = [(WasmType "float", 2)]
namedUsesIn _ "randomFloatRuntimeLines" = [(WasmType "float", 2)]
namedUsesIn _ "strSearchRuntimeLines" =
  [(WasmType "C_Some", 4), (WasmType "str", 27), (WasmType "u8arr", 18)]
namedUsesIn _ "strToIntRuntimeLines" =
  [(WasmType "C_Some", 1), (WasmType "str", 2), (WasmType "u8arr", 3)]
namedUsesIn _ "strReverseRuntimeLines" =
  [(WasmType "str", 5), (WasmType "u8arr", 6)]
namedUsesIn _ "strJoinRuntimeLines" =
  [(WasmType "C_Cons", 9), (WasmType "str", 11), (WasmType "u8arr", 8)]
namedUsesIn _ "utf8LossyRuntimeLines" =
  [(WasmType "str", 3), (WasmType "u8arr", 15)]
namedUsesIn _ "strCodecRuntimeLines" =
  [(WasmType "arr", 13), (WasmType "str", 8), (WasmType "u8arr", 21)]
namedUsesIn _ "byteBlockRuntimeLines" =
  [(WasmType "arr", 6), (WasmType "str", 3), (WasmType "u8arr", 59)]
namedUsesIn _ "charFromCodeRuntimeLines" = [(WasmType "C_Some", 1)]
namedUsesIn _ "readJobRuntimeLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Some", 1),
  (WasmType "refbox", 6),
  (WasmType "str", 3),
  (WasmType "u8arr", 2),
]
namedUsesIn _ "ioPushPathLines" = [(WasmType "str", 2), (WasmType "u8arr", 2)]
namedUsesIn _ "ioPushPathMoreLines" =
  [(WasmType "str", 2), (WasmType "u8arr", 2)]
namedUsesIn _ "ioPushGrantLines" =
  [(WasmType "C_Cons", 5), (WasmType "str", 2), (WasmType "u8arr", 2)]
namedUsesIn _ "ioPushGrantMoreLines" =
  [(WasmType "C_Cons", 5), (WasmType "str", 2), (WasmType "u8arr", 2)]
namedUsesIn _ "ioResultLines" = [(WasmType "str", 1), (WasmType "u8arr", 4)]
namedUsesIn _ "ioRefusedPanicLines" = [(WasmType "u8arr", 3)]
namedUsesIn _ "ioReadFileLines" = [
  (WasmType "C_Err", 2),
  (WasmType "C_Ok", 1),
  (WasmType "str", 7),
  (WasmType "u8arr", 14),
]
namedUsesIn _ "ioFetchTextLines" = resultStrUses
namedUsesIn _ "ioFileExistsLines" = [(WasmType "str", 1)]
namedUsesIn _ "ioPathEntryExistsLines" = [(WasmType "str", 1)]
namedUsesIn _ "ioCanonicalizeLines" = resultStrUses
namedUsesIn _ "ioWriteFileLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "str", 3),
  (WasmType "u8arr", 2),
]
namedUsesIn _ "ioAppendFileLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "str", 3),
  (WasmType "u8arr", 2),
]
namedUsesIn _ "ioRenameLines" =
  [(WasmType "C_Err", 1), (WasmType "C_Ok", 1), (WasmType "str", 3)]
namedUsesIn _ "ioListDirLines" = [
  (WasmType "C_Cons", 1),
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "str", 1),
  (WasmType "u8arr", 6),
]
namedUsesIn _ "ioStatFileLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "C_Tup4", 1),
  (WasmType "float", 1),
  (WasmType "str", 1),
]
namedUsesIn _ "ioCreatePrivateEntryLines" = resultStrUses
namedUsesIn _ "ioMakeDirLines" = resultStrUses
namedUsesIn _ "ioRemoveFileLines" = resultStrUses
namedUsesIn _ "ioRemoveDirLines" = resultStrUses
namedUsesIn _ "ioFsyncLines" = resultStrUses
namedUsesIn _ "ioFileModeLines" = resultStrUses
namedUsesIn _ "ioWriteFileModeLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "str", 3),
  (WasmType "u8arr", 2),
]
namedUsesIn _ "ioIsSymlinkLines" = resultStrUses
namedUsesIn _ "ioSetFileModeLines" = resultStrUses
namedUsesIn _ "ioMakeTempDirLines" = resultStrUses
namedUsesIn _ "ioReadLinkLines" = resultStrUses
namedUsesIn _ "ioCreateSymlinkLines" =
  [(WasmType "C_Err", 1), (WasmType "C_Ok", 1), (WasmType "str", 3)]
namedUsesIn _ "ioSetModifiedTimeLines" = resultStrUses
namedUsesIn _ "ioGetEnvLines" = [(WasmType "C_Some", 1), (WasmType "str", 1)]
namedUsesIn _ "ioReadLineLines" = [(WasmType "C_Some", 1)]
namedUsesIn _ "ioReadExactlyLines" = [(WasmType "C_Some", 1)]
namedUsesIn _ "jsffiArrayLines" = [(WasmType "arr", 4)]
namedUsesIn _ "jsffiResultStrLines" = [(WasmType "str", 1)]
namedUsesIn _ "ioArgsLines" =
  [(WasmType "C_Cons", 1), (WasmType "str", 1), (WasmType "u8arr", 3)]
namedUsesIn _ "writeFileBytesLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "arr", 2),
  (WasmType "str", 1),
]
namedUsesIn _ "osEntropyLines" = [(WasmType "arr", 3), (WasmType "u8arr", 2)]
namedUsesIn _ "copyFileLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 2),
  (WasmType "T_Result", 2),
  (WasmType "arr", 1),
  (WasmType "str", 3),
  (WasmType "u8arr", 3),
]
namedUsesIn _ "readFileBytesLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "arr", 3),
  (WasmType "str", 1),
  (WasmType "u8arr", 2),
]
namedUsesIn _ "floatStrLines" = [
  (WasmType "C_Some", 1),
  (WasmType "float", 1),
  (WasmType "str", 2),
  (WasmType "u8arr", 2),
]
namedUsesIn _ "floatFixedLines" = [(WasmType "str", 2), (WasmType "u8arr", 3)]
namedUsesIn _ "floatSigLines" = [(WasmType "str", 2), (WasmType "u8arr", 3)]
namedUsesIn _ "rngRuntimeLines" =
  [(WasmGlobal "mdk_rng_seeded", 2), (WasmGlobal "mdk_rng_state", 4)]
namedUsesIn form "valueEqRuntimeLines" =
  [(WasmType "boxint", 2), (WasmType "float", 31)]
    ++ wideNamedUses form 10
    ++ [(WasmType "str", 8)]
namedUsesIn form "valueCmpNumRuntimeLines" =
  [(WasmType "float", 30)] ++ wideNamedUses form 10
namedUsesIn form "valueAddRuntimeLines" =
  [(WasmType "float", 6)] ++ wideNamedUses form 6
namedUsesIn form "valueSubRuntimeLines" =
  [(WasmType "float", 6)] ++ wideNamedUses form 6
namedUsesIn form "valueMulRuntimeLines" =
  [(WasmType "float", 6)] ++ wideNamedUses form 6
namedUsesIn form "valueDivRuntimeLines" =
  [(WasmType "float", 6)] ++ wideNamedUses form 6
namedUsesIn form "valueModRuntimeLines" =
  [(WasmType "float", 6)] ++ wideNamedUses form 6
namedUsesIn _ "u64RuntimeLines" = []
namedUsesIn _ "i64RuntimeLines" = []
namedUsesIn _ "hashRuntimeLines" = []
namedUsesIn _ "floatRemRuntimeLines" = []
namedUsesIn _ "charClassRuntimeLines" = []
namedUsesIn _ "ioReadAllLines" = []
namedUsesIn _ "ioReadAllBytesLines" =
  [(WasmType "arr", 3), (WasmType "u8arr", 2)]
namedUsesIn _ "ioExecutablePathLines" = []
namedUsesIn _ "stderrWordLines" = []
namedUsesIn _ "trapIntRuntimeLines" = []
namedUsesIn _ "intRuntimeLines" = []
namedUsesIn _ "siteRuntimeLines" = []
namedUsesIn _ "strSliceAtRuntimeLines" =
  [(WasmType "str", 3), (WasmType "u8arr", 3)]
namedUsesIn _ "argCheckRuntimeLines" = []
namedUsesIn _ "intI32RuntimeLines" = []
namedUsesIn _ name =
  panic ("internal error: unknown-wasm-helper-uses: " ++ name)

wideNamedUses : HelperForm -> Int -> List (WasmSymbol, Int)
wideNamedUses form count =
  (if form.i64 then [(WasmType "i64", count)] else [])
    ++ (if form.u64 then [(WasmType "u64", count)] else [])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmSymbol" true))))
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "ClosureReach" true) (mem "ClosureUse" false) (mem "appliesArray" false) (mem "ascending" false) (mem "closureReach" false) (mem "closureTypes" false) (mem "everyClosureUse" false) (mem "isDirectArity" false) (mem "partialCodes" false) (mem "partialCounts" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("backend" "wasm_demand_plan") ((mem "WasmDemandPlan" true) (mem "hasWasmHelper" false))))
(DTypeSig true "closPhysicalTypes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "closPhysicalTypes" () (EListLit (ELit (LString "argarr")) (ELit (LString "clos"))))
(DTypeSig true "helperOrder" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "helperOrder" () (EListLit (ELit (LString "closApplyLines")) (ELit (LString "ioRuntimeLines")) (ELit (LString "ioStrRuntimeLines")) (ELit (LString "strLeafRuntimeLines")) (ELit (LString "strConcatRuntimeLines")) (ELit (LString "appendRuntimeLines")) (ELit (LString "valueEqRuntimeLines")) (ELit (LString "valueAddRuntimeLines")) (ELit (LString "valueSubRuntimeLines")) (ELit (LString "valueMulRuntimeLines")) (ELit (LString "valueDivRuntimeLines")) (ELit (LString "valueModRuntimeLines")) (ELit (LString "valueCmpNumRuntimeLines")) (ELit (LString "u64RuntimeLines")) (ELit (LString "i64RuntimeLines")) (ELit (LString "stderrRuntimeLines")) (ELit (LString "rngRuntimeLines")) (ELit (LString "hashRuntimeLines")) (ELit (LString "hashStringRuntimeLines")) (ELit (LString "floatRemRuntimeLines")) (ELit (LString "floatRuntimeLines")) (ELit (LString "hashFloatRuntimeLines")) (ELit (LString "randomFloatRuntimeLines")) (ELit (LString "strSearchRuntimeLines")) (ELit (LString "strToIntRuntimeLines")) (ELit (LString "strReverseRuntimeLines")) (ELit (LString "strJoinRuntimeLines")) (ELit (LString "utf8LossyRuntimeLines")) (ELit (LString "strCodecRuntimeLines")) (ELit (LString "byteBlockRuntimeLines")) (ELit (LString "charFromCodeRuntimeLines")) (ELit (LString "charClassRuntimeLines")) (ELit (LString "readJobRuntimeLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioPushPathMoreLines")) (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushGrantMoreLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRefusedPanicLines")) (ELit (LString "ioReadFileLines")) (ELit (LString "ioFetchTextLines")) (ELit (LString "ioFileExistsLines")) (ELit (LString "ioPathEntryExistsLines")) (ELit (LString "ioCanonicalizeLines")) (ELit (LString "ioWriteFileLines")) (ELit (LString "ioAppendFileLines")) (ELit (LString "ioRenameLines")) (ELit (LString "ioListDirLines")) (ELit (LString "ioStatFileLines")) (ELit (LString "ioMakeDirLines")) (ELit (LString "ioCreatePrivateEntryLines")) (ELit (LString "ioRemoveFileLines")) (ELit (LString "ioRemoveDirLines")) (ELit (LString "ioFsyncLines")) (ELit (LString "ioFileModeLines")) (ELit (LString "ioWriteFileModeLines")) (ELit (LString "ioIsSymlinkLines")) (ELit (LString "ioSetFileModeLines")) (ELit (LString "ioMakeTempDirLines")) (ELit (LString "ioReadLinkLines")) (ELit (LString "ioCreateSymlinkLines")) (ELit (LString "ioSetModifiedTimeLines")) (ELit (LString "ioGetEnvLines")) (ELit (LString "ioReadLineLines")) (ELit (LString "ioReadAllLines")) (ELit (LString "ioReadAllBytesLines")) (ELit (LString "ioReadExactlyLines")) (ELit (LString "ioExecutablePathLines")) (ELit (LString "jsffiArrayLines")) (ELit (LString "jsffiResultStrLines")) (ELit (LString "ioArgsLines")) (ELit (LString "writeFileBytesLines")) (ELit (LString "osEntropyLines")) (ELit (LString "readFileBytesLines")) (ELit (LString "copyFileLines")) (ELit (LString "floatStrLines")) (ELit (LString "floatFixedLines")) (ELit (LString "floatSigLines")) (ELit (LString "stderrWordLines")) (ELit (LString "trapIntRuntimeLines")) (ELit (LString "intRuntimeLines")) (ELit (LString "siteRuntimeLines")) (ELit (LString "strSliceAtRuntimeLines")) (ELit (LString "argCheckRuntimeLines")) (ELit (LString "intI32RuntimeLines"))))
(DData Public "HelperManifest" () ((variant "HelperManifest" (ConNamed (field "defines" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "calls" (TyApp (TyCon "List") (TyCon "String"))) (field "namedUses" (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))))) ())
(DImpl true "Eq" ((TyCon "HelperManifest")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "HelperManifest" ((rf "defines" (PVar "$der$a0")) (rf "calls" (PVar "$der$a1")) (rf "namedUses" (PVar "$der$a2"))) false) (PRec "HelperManifest" ((rf "defines" (PVar "$der$b0")) (rf "calls" (PVar "$der$b1")) (rf "namedUses" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "HelperManifest")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "HelperManifest" ((rf "defines" (PVar "$der$a0")) (rf "calls" (PVar "$der$a1")) (rf "namedUses" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "HelperManifest {")) (ELit (LString " defines = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", calls = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", namedUses = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Private "HelperFunctions" () ((variant "HelperFunctions" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DData Private "HelperForm" () ((variant "HelperForm" (ConNamed (field "i64" (TyCon "Bool")) (field "u64" (TyCon "Bool")) (field "ints" (TyApp (TyCon "List") (TyCon "String"))) (field "nonexhaustive" (TyCon "Bool")) (field "closures" (TyCon "ClosureUse"))))) ())
(DTypeSig false "widestForm" (TyCon "HelperForm"))
(DFunDef false "widestForm" () (ERecordCreate "HelperForm" ((fa "i64" (EVar "True")) (fa "u64" (EVar "True")) (fa "ints" (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "neg")) (ELit (LString "left")) (ELit (LString "right")))) (fa "nonexhaustive" (EVar "True")) (fa "closures" (EVar "everyClosureUse")))))
(DTypeSig false "plannedForm" (TyFun (TyCon "WasmDemandPlan") (TyCon "HelperForm")))
(DFunDef false "plannedForm" ((PVar "plan")) (ERecordCreate "HelperForm" ((fa "i64" (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "i64RuntimeLines")))) (fa "u64" (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "u64RuntimeLines")))) (fa "ints" (EFieldAccess (EVar "plan") "intHelpers")) (fa "nonexhaustive" (EFieldAccess (EVar "plan") "nonexhaustiveRuntime")) (fa "closures" (EFieldAccess (EVar "plan") "closureUse")))))
(DTypeSig true "helperManifest" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyCon "HelperManifest"))))
(DFunDef false "helperManifest" ((PVar "plan") (PVar "name")) (EBlock (DoLet false false (PVar "form") (EApp (EVar "plannedForm") (EVar "plan"))) (DoLet false false (PCon "HelperFunctions" (PVar "defines") (PVar "calls")) (EApp (EApp (EVar "functionsIn") (EVar "form")) (EVar "name"))) (DoExpr (ERecordCreate "HelperManifest" ((fa "defines" (EVar "defines")) (fa "calls" (EVar "calls")) (fa "namedUses" (EApp (EApp (EVar "namedUsesIn") (EVar "form")) (EVar "name"))))))))
(DTypeSig false "closApplyFunctions" (TyFun (TyCon "ClosureReach") (TyCon "HelperFunctions")))
(DFunDef false "closApplyFunctions" ((PVar "reach")) (EBlock (DoLet false false (PVar "codes") (EApp (EVar "partialCodes") (EVar "reach"))) (DoLet false false (PVar "applied") (EApp (EVar "ascending") (EFieldAccess (EFieldAccess (EVar "reach") "use") "applied"))) (DoExpr (EApp (EApp (EVar "HelperFunctions") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ELit (LInt 2))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "mdk_pap"))))) (EVar "codes"))) (EIf (EApp (EVar "appliesArray") (EVar "reach")) (EListLit (ETuple (ELit (LString "__mdk_apply")) (ELit (LInt 2)))) (EListLit))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (ELit (LString "mdk_ap")) (EApp (EVar "intToString") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EVar "applied"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (ELit (LString "mdk_pap")) (EApp (EVar "intToString") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EApp (EApp (EVar "filterList") (EVar "isDirectArity")) (EApp (EVar "partialCounts") (EVar "reach")))))) (EListLit)))))
(DTypeSig false "functionsIn" (TyFun (TyCon "HelperForm") (TyFun (TyCon "String") (TyCon "HelperFunctions"))))
(DFunDef false "functionsIn" ((PVar "form") (PLit (LString "closApplyLines"))) (EApp (EVar "closApplyFunctions") (EApp (EVar "closureReach") (EFieldAccess (EVar "form") "closures"))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_unbox_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_box_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_box_wide_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_write_digits")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_bool")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioStrRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_u8_word")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_print_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_strln")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_int_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_words")) (ELit (LString "mdk_write_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "strLeafRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_cp_count")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_byte_off")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_append")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_char_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_slice")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_cp_at_byte")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_slice_bytes")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_lower")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_dbg_esc_byte")) (ELit (LInt 4))) (ETuple (ELit (LString "mdk_dbg_quote")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_debug_string_lit")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_debug_char_lit")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bytes_match_at")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_starts_with")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_ends_with")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "strConcatRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_concat")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "appendRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_append")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_str_append")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueEqRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_value_eq")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_cmp")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_lt")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_le")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_gt")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_ge")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_str_cmp")) (ELit (LString "mdk_str_eq")) (ELit (LString "mdk_unbox_int")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueAddRuntimeLines"))) (EApp (EApp (EVar "valueArithFunctions") (ELit (LString "add"))) (EListLit (ELit (LString "mdk_int_add")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueSubRuntimeLines"))) (EApp (EApp (EVar "valueArithFunctions") (ELit (LString "sub"))) (EListLit (ELit (LString "mdk_int_sub")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueMulRuntimeLines"))) (EApp (EApp (EVar "valueArithFunctions") (ELit (LString "mul"))) (EListLit (ELit (LString "mdk_int_mul")))))
(DFunDef false "functionsIn" ((PVar "form") (PLit (LString "valueDivRuntimeLines"))) (EApp (EApp (EVar "valueArithFunctions") (ELit (LString "div"))) (EBinOp "++" (EListLit (ELit (LString "mdk_int_div")) (ELit (LString "mdk_write_err_word"))) (EIf (EFieldAccess (EVar "form") "i64") (EListLit (ELit (LString "mdk_i64_div"))) (EListLit)))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueModRuntimeLines"))) (EApp (EApp (EVar "valueArithFunctions") (ELit (LString "mod"))) (EListLit (ELit (LString "mdk_float_rem")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueCmpNumRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_value_eq_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_cmp_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_lt_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_le_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_gt_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_ge_num")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "u64RuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_u64_shl")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_u64_shr")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_u64_mulhi")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "i64RuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_i64_div")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "stderrRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_eprint_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_eprint_strln")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_eprint_bytes")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "rngRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_rng_ensure")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_next_u64")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_random_int")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_random_bool")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_random_char")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_rng_seed")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "hashRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_mix64")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_hash_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_hash_bool")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "hashStringRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_string")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "floatRemRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_rem")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "floatRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_int_to_float")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float_to_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_round")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "hashFloatRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_float")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_hash_mix64")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "randomFloatRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_random_float")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_next_u64")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "strSearchRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_index_of")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_count_occ")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_find_from")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_last_index_of")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_eq")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_cmp")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_compare")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_cp_count")) (ELit (LString "mdk_bytes_match_at")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "strToIntRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_to_int")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_box_int")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "strReverseRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_reverse")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "strJoinRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_join")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "utf8LossyRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_utf8_step")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_utf8_valid_count")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "strCodecRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_to_chars")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_nbytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_emit_at")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_chars_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_to_utf8_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_bytes_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "byteBlockRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_bb_copy")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_bb_from_int_array")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_to_int_array")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_from_string")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_to_string")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_write_stdout")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_sha_get")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_sha_set")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_sha_k")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_sha_block")) (ELit (LInt 4))) (ETuple (ELit (LString "mdk_sha256")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LString "mdk_print_bytes")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "charFromCodeRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_char_from_code")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "charClassRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_char_is_alpha")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_space")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_lower")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_punct")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_to_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_to_lower")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "readJobRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_job_take")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_read_job_cancel")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioPushPathLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_path")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioPushPathMoreLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_path_more")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_push")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioPushGrantLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_grant")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_grant_reset")) (ELit (LString "mdk_grant_push")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioPushGrantMoreLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_grant_more")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_grant_push")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioResultLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_io_result_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_io_result_to_str")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_result_len")) (ELit (LString "mdk_result_word")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioRefusedPanicLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_refused_panic")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_err_u8arr")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_not_utf8")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_read_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_file")) (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_utf8_valid_count"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioFetchTextLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_fetch_text_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_fetch_text"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioFileExistsLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_file_exists_io")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_file_exists")) (ELit (LString "mdk_refused_panic")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioPathEntryExistsLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_path_entry_exists_io")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_path_entry_exists")) (ELit (LString "mdk_refused_panic")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioCanonicalizeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_canonicalize_path_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_canonicalize_path"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioWriteFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_io")) (ELit (LInt 3))))) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioAppendFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_append_file_io")) (ELit (LInt 3))))) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_append_file")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioRenameLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_rename_io")) (ELit (LInt 4))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_grant_push")) (ELit (LString "mdk_push_grant_more")) (ELit (LString "mdk_push_path_more")) (ELit (LString "mdk_rename"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioListDirLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_list_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_list_dir")) (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_u8_to_str_lossy"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioStatFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_stat_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_stat_file")) (ELit (LString "mdk_box_int")) (ELit (LString "mdk_stat_field"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioCreatePrivateEntryLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_create_private_entry_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_create_private_entry"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioMakeDirLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_make_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_make_dir"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioRemoveFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_remove_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_remove_file"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioRemoveDirLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_remove_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_remove_dir"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioFsyncLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_fsync_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_fsync"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioFileModeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_file_mode_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_file_mode")) (ELit (LString "mdk_box_int")) (ELit (LString "mdk_stat_field"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioWriteFileModeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_mode_io")) (ELit (LInt 4))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file_mode"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioIsSymlinkLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_is_symlink_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_is_symlink"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioSetFileModeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_set_file_mode_io")) (ELit (LInt 3))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_set_file_mode")))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioMakeTempDirLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_make_temp_dir_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_push_path")) (ELit (LString "mdk_make_temp_dir")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadLinkLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_link_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_link"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioCreateSymlinkLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_create_symlink_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_push_path_more")) (ELit (LString "mdk_create_symlink"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioSetModifiedTimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_set_modified_time_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_set_modified_time"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioGetEnvLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_get_env_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_push_path")) (ELit (LString "mdk_get_env")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadLineLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_line_io")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_read_line_opt_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_line")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadAllLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_all_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_all")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadAllBytesLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_all_bytes_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_all")) (ELit (LString "mdk_io_result_bytes")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadExactlyLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_exactly_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_read_exactly")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioExecutablePathLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_executable_path_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_executable_path")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "jsffiArrayLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_jsffi_push_ints")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_jsffi_result_i64")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_jsffi_copy_back")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_path_push")) (ELit (LString "mdk_result_word")) (ELit (LString "mdk_box_int")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "jsffiResultStrLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_jsffi_result_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioArgsLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_arg_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_args_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_arg_len")) (ELit (LString "mdk_arg_byte")) (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LString "mdk_args_count")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "writeFileBytesLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_bytes_io")) (ELit (LInt 3))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file_commit"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "osEntropyLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_os_entropy_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_os_entropy")) (ELit (LString "mdk_refused_panic")) (ELit (LString "mdk_io_result_bytes")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "copyFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_copy_file_io")) (ELit (LInt 4))))) (EListLit (ELit (LString "mdk_read_file_bytes_io")) (ELit (LString "mdk_write_file_bytes_io")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "readFileBytesLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_file_bytes_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_file")) (ELit (LString "mdk_io_result_bytes"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "floatStrLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_string_to_float")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push")) (ELit (LString "mdk_str_to_float")) (ELit (LString "mdk_str_to_float_ok")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "floatFixedLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_to_fixed")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_float_fixed")) (ELit (LString "mdk_float_fixed_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "floatSigLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_to_significant")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_float_sig")) (ELit (LString "mdk_float_sig_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "stderrWordLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_err_word")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "trapIntRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_err_digits")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_write_err_int")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "functionsIn" ((PVar "form") (PLit (LString "intRuntimeLines"))) (EApp (EVar "intFunctions") (EFieldAccess (EVar "form") "ints")))
(DFunDef false "functionsIn" ((PVar "form") (PLit (LString "siteRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EBinOp "::" (ETuple (ELit (LString "mdk_write_err_loc")) (ELit (LInt 1))) (EIf (EFieldAccess (EVar "form") "nonexhaustive") (EListLit (ETuple (ELit (LString "mdk_trap_nonexh")) (ELit (LInt 1)))) (EListLit)))) (EListLit (ELit (LString "mdk_write_err_byte")) (ELit (LString "mdk_write_err_int")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "strSliceAtRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_slice_bytes_at")) (ELit (LInt 4))))) (EListLit (ELit (LString "mdk_str_slice_bytes")) (ELit (LString "mdk_write_err_loc")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "argCheckRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_array_size")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_size")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float64_offset")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_write_err_word")) (ELit (LString "mdk_write_err_int")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "intI32RuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_int_i32")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")))))
(DFunDef false "functionsIn" (PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: unknown-wasm-helper-manifest: ")) (EVar "name"))))
(DTypeSig true "helperFunctionNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "helperFunctionNames" () (EApp (EApp (EVar "map") (EVar "fst")) (EVar "helperFunctionBlocks")))
(DTypeSig false "helperFunctionBlocks" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "helperFunctionBlocks" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "block")) (EBlock (DoLet false false (PCon "HelperFunctions" (PVar "defines") PWild) (EApp (EApp (EVar "functionsIn") (EVar "widestForm")) (EVar "block"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "f") PWild)) (ETuple (EVar "f") (EVar "block")))) (EVar "defines")))))) (EVar "helperOrder")))
(DTypeSig false "importBlocks" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importBlocks" () (EListLit (ETuple (ELit (LString "ioByteImportLines")) (EListLit (ELit (LString "mdk_write_byte")))) (ETuple (ELit (LString "floatFmtImportLines")) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte")))) (ETuple (ELit (LString "stderrByteImportLines")) (EListLit (ELit (LString "mdk_write_err_byte"))))))
(DTypeSig false "callsIn" (TyFun (TyCon "HelperForm") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "callsIn" ((PVar "form") (PVar "name")) (EIf (EApp (EVar "isImportBlock") (EVar "name")) (EListLit) (EBlock (DoLet false false (PCon "HelperFunctions" PWild (PVar "calls")) (EApp (EApp (EVar "functionsIn") (EVar "form")) (EVar "name"))) (DoExpr (EVar "calls")))))
(DTypeSig false "isImportBlock" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportBlock" ((PVar "name")) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "block") PWild)) (EBinOp "==" (EVar "block") (EVar "name")))) (EVar "importBlocks")))
(DTypeSig true "helperBlockIndex" (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "helperBlockIndex" ((PLit LUnit)) (EBlock (DoLet false false (PVar "imported") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "block") (PVar "keys"))) (EApp (EApp (EVar "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EVar "block")))) (EVar "keys")))) (EVar "importBlocks"))) (DoExpr (EApp (EApp (EVar "omFromPairs") (EBinOp "++" (EVar "imported") (EVar "helperFunctionBlocks"))) (EVar "omEmpty")))))
(DTypeSig true "helperDependencies" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "helperDependencies" ((PVar "blocks") (PVar "wide") (PVar "name")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "f")) (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "blocks")))) (EApp (EApp (EVar "callsIn") (ERecordUpdate (EVar "widestForm") ((fa "i64" (EVar "wide"))))) (EVar "name"))))
(DTypeSig true "helperHostKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "helperHostKeys" ((PVar "names")) (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EVar "helperFunctionNames")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "defined"))))) (EApp (EApp (EVar "flatMap") (EApp (EVar "callsIn") (EVar "widestForm"))) (EVar "names"))))))
(DTypeSig true "helperTypes" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "helperTypes" ((PVar "name")) (EIf (EApp (EVar "isImportBlock") (EVar "name")) (EListLit) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "symbol") PWild)) (EMatch (EVar "symbol") (arm (PCon "WasmType" (PVar "ty")) () (EApp (EVar "Some") (EVar "ty"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "namedUsesIn") (EVar "widestForm")) (EVar "name")))))
(DTypeSig false "valueArithFunctions" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperFunctions"))))
(DFunDef false "valueArithFunctions" ((PVar "op") (PVar "more")) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (EBinOp "++" (ELit (LString "mdk_value_")) (EVar "op")) (ELit (LInt 2))))) (EBinOp "++" (EListLit (ELit (LString "mdk_box_int")) (ELit (LString "mdk_unbox_int"))) (EVar "more"))))
(DTypeSig false "grantedPathCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "grantedPathCalls" ((PVar "rest")) (EBinOp "++" (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_io_result_to_str"))) (EVar "rest")))
(DTypeSig false "writtenPathCalls" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "writtenPathCalls" ((PVar "commit")) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_write_file_reset")) (ELit (LString "mdk_write_file_push")) (EVar "commit"))))
(DTypeSig false "intFunctions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperFunctions")))
(DFunDef false "intFunctions" ((PVar "used")) (EBlock (DoLet false false (PVar "arith") (EApp (EApp (EVar "filterList") (ELam ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EVar "used")))) (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "neg"))))) (DoLet false false (PVar "shifts") (EApp (EApp (EVar "filterList") (ELam ((PVar "dir")) (EApp (EApp (EVar "contains") (EVar "dir")) (EVar "used")))) (EListLit (ELit (LString "left")) (ELit (LString "right"))))) (DoLet false false (PVar "core") (EIf (EApp (EVar "isEmptyL") (EVar "arith")) (EListLit) (EListLit (ETuple (ELit (LString "mdk_int_operand")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_int_overflow")) (ELit (LInt 4)))))) (DoLet false false (PVar "traps") (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "arith")) (EApp (EVar "isEmptyL") (EVar "shifts"))) (EListLit) (EListLit (ELit (LString "mdk_write_err_byte")) (ELit (LString "mdk_write_err_int")) (ELit (LString "mdk_write_err_word"))))) (DoExpr (EApp (EApp (EVar "HelperFunctions") (EBinOp "++" (EBinOp "++" (EVar "core") (EApp (EApp (EVar "map") (EVar "intOpFunc")) (EVar "arith"))) (EApp (EApp (EVar "map") (ELam ((PVar "dir")) (ETuple (EBinOp "++" (ELit (LString "mdk_shift_")) (EVar "dir")) (ELit (LInt 2))))) (EVar "shifts")))) (EBinOp "++" (EVar "traps") (EIf (EApp (EVar "isEmptyL") (EVar "arith")) (EListLit) (EListLit (ELit (LString "mdk_write_err_loc")))))))))
(DTypeSig false "intOpFunc" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "intOpFunc" ((PLit (LString "neg"))) (ETuple (ELit (LString "mdk_int_neg")) (ELit (LInt 2))))
(DFunDef false "intOpFunc" ((PVar "op")) (ETuple (EBinOp "++" (ELit (LString "mdk_int_")) (EVar "op")) (ELit (LInt 3))))
(DTypeSig false "resultStrUses" (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))
(DFunDef false "resultStrUses" () (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DTypeSig false "namedUsesIn" (TyFun (TyCon "HelperForm") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "closApplyLines"))) (EBlock (DoLet false false (PVar "declared") (EBinOp "++" (EVar "closPhysicalTypes") (EApp (EVar "closureTypes") (EApp (EVar "closureReach") (EFieldAccess (EVar "form") "closures"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "count"))) (ETuple (EApp (EVar "WasmType") (EVar "name")) (EVar "count")))) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "declared")))) (EListLit (ETuple (ELit (LString "argarr")) (ELit (LInt 78))) (ETuple (ELit (LString "clos")) (ELit (LInt 8))) (ETuple (ELit (LString "clos1")) (ELit (LInt 8))) (ETuple (ELit (LString "clos2")) (ELit (LInt 10))) (ETuple (ELit (LString "clos3")) (ELit (LInt 12))) (ETuple (ELit (LString "clos4")) (ELit (LInt 14))) (ETuple (ELit (LString "closn")) (ELit (LInt 3))) (ETuple (ELit (LString "codety")) (ELit (LInt 2))) (ETuple (ELit (LString "slot2")) (ELit (LInt 3))) (ETuple (ELit (LString "slot3")) (ELit (LInt 4))) (ETuple (ELit (LString "slot4")) (ELit (LInt 5))) (ETuple (ELit (LString "slot5")) (ELit (LInt 6)))))))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "boxint"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioStrRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 7)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strLeafRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 52))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 81)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strConcatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 9))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 5)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "appendRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 15))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "stderrRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 4)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "hashStringRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "floatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 4))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "hashFloatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "randomFloatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strSearchRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 4))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 27))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 18)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strToIntRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strReverseRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strJoinRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 9))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 11))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 8)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "utf8LossyRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 15)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strCodecRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 13))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 21)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "byteBlockRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 6))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 59)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "charFromCodeRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "readJobRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "refbox"))) (ELit (LInt 6))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioPushPathLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioPushPathMoreLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioPushGrantLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioPushGrantMoreLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioResultLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 4)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioRefusedPanicLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 7))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 14)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioFetchTextLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioFileExistsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioPathEntryExistsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioCanonicalizeLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioWriteFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioAppendFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioRenameLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioListDirLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioStatFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Tup4"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioCreatePrivateEntryLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioMakeDirLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioRemoveFileLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioRemoveDirLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioFsyncLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioFileModeLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioWriteFileModeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioIsSymlinkLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioSetFileModeLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioMakeTempDirLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadLinkLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioCreateSymlinkLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioSetModifiedTimeLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioGetEnvLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadLineLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadExactlyLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "jsffiArrayLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 4)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "jsffiResultStrLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioArgsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "writeFileBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "osEntropyLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "copyFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "T_Result"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "readFileBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "floatStrLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "floatFixedLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "floatSigLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "rngRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmGlobal") (ELit (LString "mdk_rng_seeded"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmGlobal") (ELit (LString "mdk_rng_state"))) (ELit (LInt 4)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueEqRuntimeLines"))) (EBinOp "++" (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "boxint"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 31)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 10)))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueCmpNumRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 30)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 10)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueAddRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueSubRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueMulRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueDivRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueModRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "u64RuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "i64RuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "hashRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "floatRemRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "charClassRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadAllLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadAllBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioExecutablePathLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "stderrWordLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "trapIntRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "intRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "siteRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strSliceAtRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "argCheckRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "intI32RuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: unknown-wasm-helper-uses: ")) (EVar "name"))))
(DTypeSig false "wideNamedUses" (TyFun (TyCon "HelperForm") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))))
(DFunDef false "wideNamedUses" ((PVar "form") (PVar "count")) (EBinOp "++" (EIf (EFieldAccess (EVar "form") "i64") (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (EVar "count"))) (EListLit)) (EIf (EFieldAccess (EVar "form") "u64") (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (EVar "count"))) (EListLit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmSymbol" true))))
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "ClosureReach" true) (mem "ClosureUse" false) (mem "appliesArray" false) (mem "ascending" false) (mem "closureReach" false) (mem "closureTypes" false) (mem "everyClosureUse" false) (mem "isDirectArity" false) (mem "partialCodes" false) (mem "partialCounts" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("backend" "wasm_demand_plan") ((mem "WasmDemandPlan" true) (mem "hasWasmHelper" false))))
(DTypeSig true "closPhysicalTypes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "closPhysicalTypes" () (EListLit (ELit (LString "argarr")) (ELit (LString "clos"))))
(DTypeSig true "helperOrder" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "helperOrder" () (EListLit (ELit (LString "closApplyLines")) (ELit (LString "ioRuntimeLines")) (ELit (LString "ioStrRuntimeLines")) (ELit (LString "strLeafRuntimeLines")) (ELit (LString "strConcatRuntimeLines")) (ELit (LString "appendRuntimeLines")) (ELit (LString "valueEqRuntimeLines")) (ELit (LString "valueAddRuntimeLines")) (ELit (LString "valueSubRuntimeLines")) (ELit (LString "valueMulRuntimeLines")) (ELit (LString "valueDivRuntimeLines")) (ELit (LString "valueModRuntimeLines")) (ELit (LString "valueCmpNumRuntimeLines")) (ELit (LString "u64RuntimeLines")) (ELit (LString "i64RuntimeLines")) (ELit (LString "stderrRuntimeLines")) (ELit (LString "rngRuntimeLines")) (ELit (LString "hashRuntimeLines")) (ELit (LString "hashStringRuntimeLines")) (ELit (LString "floatRemRuntimeLines")) (ELit (LString "floatRuntimeLines")) (ELit (LString "hashFloatRuntimeLines")) (ELit (LString "randomFloatRuntimeLines")) (ELit (LString "strSearchRuntimeLines")) (ELit (LString "strToIntRuntimeLines")) (ELit (LString "strReverseRuntimeLines")) (ELit (LString "strJoinRuntimeLines")) (ELit (LString "utf8LossyRuntimeLines")) (ELit (LString "strCodecRuntimeLines")) (ELit (LString "byteBlockRuntimeLines")) (ELit (LString "charFromCodeRuntimeLines")) (ELit (LString "charClassRuntimeLines")) (ELit (LString "readJobRuntimeLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioPushPathMoreLines")) (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushGrantMoreLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRefusedPanicLines")) (ELit (LString "ioReadFileLines")) (ELit (LString "ioFetchTextLines")) (ELit (LString "ioFileExistsLines")) (ELit (LString "ioPathEntryExistsLines")) (ELit (LString "ioCanonicalizeLines")) (ELit (LString "ioWriteFileLines")) (ELit (LString "ioAppendFileLines")) (ELit (LString "ioRenameLines")) (ELit (LString "ioListDirLines")) (ELit (LString "ioStatFileLines")) (ELit (LString "ioMakeDirLines")) (ELit (LString "ioCreatePrivateEntryLines")) (ELit (LString "ioRemoveFileLines")) (ELit (LString "ioRemoveDirLines")) (ELit (LString "ioFsyncLines")) (ELit (LString "ioFileModeLines")) (ELit (LString "ioWriteFileModeLines")) (ELit (LString "ioIsSymlinkLines")) (ELit (LString "ioSetFileModeLines")) (ELit (LString "ioMakeTempDirLines")) (ELit (LString "ioReadLinkLines")) (ELit (LString "ioCreateSymlinkLines")) (ELit (LString "ioSetModifiedTimeLines")) (ELit (LString "ioGetEnvLines")) (ELit (LString "ioReadLineLines")) (ELit (LString "ioReadAllLines")) (ELit (LString "ioReadAllBytesLines")) (ELit (LString "ioReadExactlyLines")) (ELit (LString "ioExecutablePathLines")) (ELit (LString "jsffiArrayLines")) (ELit (LString "jsffiResultStrLines")) (ELit (LString "ioArgsLines")) (ELit (LString "writeFileBytesLines")) (ELit (LString "osEntropyLines")) (ELit (LString "readFileBytesLines")) (ELit (LString "copyFileLines")) (ELit (LString "floatStrLines")) (ELit (LString "floatFixedLines")) (ELit (LString "floatSigLines")) (ELit (LString "stderrWordLines")) (ELit (LString "trapIntRuntimeLines")) (ELit (LString "intRuntimeLines")) (ELit (LString "siteRuntimeLines")) (ELit (LString "strSliceAtRuntimeLines")) (ELit (LString "argCheckRuntimeLines")) (ELit (LString "intI32RuntimeLines"))))
(DData Public "HelperManifest" () ((variant "HelperManifest" (ConNamed (field "defines" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "calls" (TyApp (TyCon "List") (TyCon "String"))) (field "namedUses" (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))))) ())
(DImpl true "Eq" ((TyCon "HelperManifest")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "HelperManifest" ((rf "defines" (PVar "$der$a0")) (rf "calls" (PVar "$der$a1")) (rf "namedUses" (PVar "$der$a2"))) false) (PRec "HelperManifest" ((rf "defines" (PVar "$der$b0")) (rf "calls" (PVar "$der$b1")) (rf "namedUses" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "HelperManifest")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "HelperManifest" ((rf "defines" (PVar "$der$a0")) (rf "calls" (PVar "$der$a1")) (rf "namedUses" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "HelperManifest {")) (ELit (LString " defines = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", calls = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", namedUses = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Private "HelperFunctions" () ((variant "HelperFunctions" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DData Private "HelperForm" () ((variant "HelperForm" (ConNamed (field "i64" (TyCon "Bool")) (field "u64" (TyCon "Bool")) (field "ints" (TyApp (TyCon "List") (TyCon "String"))) (field "nonexhaustive" (TyCon "Bool")) (field "closures" (TyCon "ClosureUse"))))) ())
(DTypeSig false "widestForm" (TyCon "HelperForm"))
(DFunDef false "widestForm" () (ERecordCreate "HelperForm" ((fa "i64" (EVar "True")) (fa "u64" (EVar "True")) (fa "ints" (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "neg")) (ELit (LString "left")) (ELit (LString "right")))) (fa "nonexhaustive" (EVar "True")) (fa "closures" (EVar "everyClosureUse")))))
(DTypeSig false "plannedForm" (TyFun (TyCon "WasmDemandPlan") (TyCon "HelperForm")))
(DFunDef false "plannedForm" ((PVar "plan")) (ERecordCreate "HelperForm" ((fa "i64" (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "i64RuntimeLines")))) (fa "u64" (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "u64RuntimeLines")))) (fa "ints" (EFieldAccess (EVar "plan") "intHelpers")) (fa "nonexhaustive" (EFieldAccess (EVar "plan") "nonexhaustiveRuntime")) (fa "closures" (EFieldAccess (EVar "plan") "closureUse")))))
(DTypeSig true "helperManifest" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyCon "HelperManifest"))))
(DFunDef false "helperManifest" ((PVar "plan") (PVar "name")) (EBlock (DoLet false false (PVar "form") (EApp (EVar "plannedForm") (EVar "plan"))) (DoLet false false (PCon "HelperFunctions" (PVar "defines") (PVar "calls")) (EApp (EApp (EVar "functionsIn") (EVar "form")) (EVar "name"))) (DoExpr (ERecordCreate "HelperManifest" ((fa "defines" (EVar "defines")) (fa "calls" (EVar "calls")) (fa "namedUses" (EApp (EApp (EVar "namedUsesIn") (EVar "form")) (EVar "name"))))))))
(DTypeSig false "closApplyFunctions" (TyFun (TyCon "ClosureReach") (TyCon "HelperFunctions")))
(DFunDef false "closApplyFunctions" ((PVar "reach")) (EBlock (DoLet false false (PVar "codes") (EApp (EVar "partialCodes") (EVar "reach"))) (DoLet false false (PVar "applied") (EApp (EVar "ascending") (EFieldAccess (EFieldAccess (EVar "reach") "use") "applied"))) (DoExpr (EApp (EApp (EVar "HelperFunctions") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ELit (LInt 2))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "mdk_pap"))))) (EVar "codes"))) (EIf (EApp (EVar "appliesArray") (EVar "reach")) (EListLit (ETuple (ELit (LString "__mdk_apply")) (ELit (LInt 2)))) (EListLit))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (ELit (LString "mdk_ap")) (EApp (EVar "intToString") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EVar "applied"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (ELit (LString "mdk_pap")) (EApp (EVar "intToString") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EApp (EApp (EVar "filterList") (EVar "isDirectArity")) (EApp (EVar "partialCounts") (EVar "reach")))))) (EListLit)))))
(DTypeSig false "functionsIn" (TyFun (TyCon "HelperForm") (TyFun (TyCon "String") (TyCon "HelperFunctions"))))
(DFunDef false "functionsIn" ((PVar "form") (PLit (LString "closApplyLines"))) (EApp (EVar "closApplyFunctions") (EApp (EVar "closureReach") (EFieldAccess (EVar "form") "closures"))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_unbox_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_box_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_box_wide_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_write_digits")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_bool")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioStrRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_u8_word")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_print_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_strln")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_int_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_words")) (ELit (LString "mdk_write_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "strLeafRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_cp_count")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_byte_off")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_append")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_char_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_slice")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_cp_at_byte")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_slice_bytes")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_lower")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_dbg_esc_byte")) (ELit (LInt 4))) (ETuple (ELit (LString "mdk_dbg_quote")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_debug_string_lit")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_debug_char_lit")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bytes_match_at")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_starts_with")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_ends_with")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "strConcatRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_concat")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "appendRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_append")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_str_append")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueEqRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_value_eq")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_cmp")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_lt")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_le")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_gt")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_ge")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_str_cmp")) (ELit (LString "mdk_str_eq")) (ELit (LString "mdk_unbox_int")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueAddRuntimeLines"))) (EApp (EApp (EVar "valueArithFunctions") (ELit (LString "add"))) (EListLit (ELit (LString "mdk_int_add")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueSubRuntimeLines"))) (EApp (EApp (EVar "valueArithFunctions") (ELit (LString "sub"))) (EListLit (ELit (LString "mdk_int_sub")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueMulRuntimeLines"))) (EApp (EApp (EVar "valueArithFunctions") (ELit (LString "mul"))) (EListLit (ELit (LString "mdk_int_mul")))))
(DFunDef false "functionsIn" ((PVar "form") (PLit (LString "valueDivRuntimeLines"))) (EApp (EApp (EVar "valueArithFunctions") (ELit (LString "div"))) (EBinOp "++" (EListLit (ELit (LString "mdk_int_div")) (ELit (LString "mdk_write_err_word"))) (EIf (EFieldAccess (EVar "form") "i64") (EListLit (ELit (LString "mdk_i64_div"))) (EListLit)))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueModRuntimeLines"))) (EApp (EApp (EVar "valueArithFunctions") (ELit (LString "mod"))) (EListLit (ELit (LString "mdk_float_rem")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "valueCmpNumRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_value_eq_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_cmp_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_lt_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_le_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_gt_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_ge_num")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "u64RuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_u64_shl")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_u64_shr")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_u64_mulhi")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "i64RuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_i64_div")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "stderrRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_eprint_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_eprint_strln")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_eprint_bytes")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "rngRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_rng_ensure")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_next_u64")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_random_int")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_random_bool")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_random_char")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_rng_seed")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "hashRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_mix64")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_hash_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_hash_bool")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "hashStringRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_string")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "floatRemRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_rem")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "floatRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_int_to_float")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float_to_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_round")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "hashFloatRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_float")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_hash_mix64")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "randomFloatRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_random_float")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_next_u64")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "strSearchRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_index_of")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_count_occ")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_find_from")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_last_index_of")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_eq")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_cmp")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_compare")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_cp_count")) (ELit (LString "mdk_bytes_match_at")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "strToIntRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_to_int")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_box_int")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "strReverseRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_reverse")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "strJoinRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_join")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "utf8LossyRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_utf8_step")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_utf8_valid_count")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "strCodecRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_to_chars")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_nbytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_emit_at")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_chars_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_to_utf8_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_bytes_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "byteBlockRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_bb_copy")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_bb_from_int_array")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_to_int_array")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_from_string")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_to_string")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_write_stdout")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_sha_get")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_sha_set")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_sha_k")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_sha_block")) (ELit (LInt 4))) (ETuple (ELit (LString "mdk_sha256")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LString "mdk_print_bytes")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "charFromCodeRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_char_from_code")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "charClassRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_char_is_alpha")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_space")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_lower")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_punct")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_to_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_to_lower")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "readJobRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_job_take")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_read_job_cancel")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioPushPathLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_path")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioPushPathMoreLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_path_more")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_push")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioPushGrantLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_grant")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_grant_reset")) (ELit (LString "mdk_grant_push")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioPushGrantMoreLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_grant_more")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_grant_push")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioResultLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_io_result_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_io_result_to_str")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_result_len")) (ELit (LString "mdk_result_word")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioRefusedPanicLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_refused_panic")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_err_u8arr")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_not_utf8")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_read_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_file")) (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_utf8_valid_count"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioFetchTextLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_fetch_text_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_fetch_text"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioFileExistsLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_file_exists_io")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_file_exists")) (ELit (LString "mdk_refused_panic")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioPathEntryExistsLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_path_entry_exists_io")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_path_entry_exists")) (ELit (LString "mdk_refused_panic")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioCanonicalizeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_canonicalize_path_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_canonicalize_path"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioWriteFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_io")) (ELit (LInt 3))))) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioAppendFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_append_file_io")) (ELit (LInt 3))))) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_append_file")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioRenameLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_rename_io")) (ELit (LInt 4))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_grant_push")) (ELit (LString "mdk_push_grant_more")) (ELit (LString "mdk_push_path_more")) (ELit (LString "mdk_rename"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioListDirLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_list_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_list_dir")) (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_u8_to_str_lossy"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioStatFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_stat_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_stat_file")) (ELit (LString "mdk_box_int")) (ELit (LString "mdk_stat_field"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioCreatePrivateEntryLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_create_private_entry_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_create_private_entry"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioMakeDirLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_make_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_make_dir"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioRemoveFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_remove_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_remove_file"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioRemoveDirLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_remove_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_remove_dir"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioFsyncLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_fsync_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_fsync"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioFileModeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_file_mode_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_file_mode")) (ELit (LString "mdk_box_int")) (ELit (LString "mdk_stat_field"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioWriteFileModeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_mode_io")) (ELit (LInt 4))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file_mode"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioIsSymlinkLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_is_symlink_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_is_symlink"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioSetFileModeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_set_file_mode_io")) (ELit (LInt 3))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_set_file_mode")))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioMakeTempDirLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_make_temp_dir_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_push_path")) (ELit (LString "mdk_make_temp_dir")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadLinkLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_link_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_link"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioCreateSymlinkLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_create_symlink_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_push_path_more")) (ELit (LString "mdk_create_symlink"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioSetModifiedTimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_set_modified_time_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_set_modified_time"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioGetEnvLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_get_env_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_push_path")) (ELit (LString "mdk_get_env")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadLineLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_line_io")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_read_line_opt_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_line")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadAllLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_all_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_all")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadAllBytesLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_all_bytes_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_all")) (ELit (LString "mdk_io_result_bytes")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioReadExactlyLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_exactly_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_read_exactly")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioExecutablePathLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_executable_path_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_executable_path")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "jsffiArrayLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_jsffi_push_ints")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_jsffi_result_i64")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_jsffi_copy_back")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_path_push")) (ELit (LString "mdk_result_word")) (ELit (LString "mdk_box_int")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "jsffiResultStrLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_jsffi_result_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "ioArgsLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_arg_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_args_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_arg_len")) (ELit (LString "mdk_arg_byte")) (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LString "mdk_args_count")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "writeFileBytesLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_bytes_io")) (ELit (LInt 3))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file_commit"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "osEntropyLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_os_entropy_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_os_entropy")) (ELit (LString "mdk_refused_panic")) (ELit (LString "mdk_io_result_bytes")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "copyFileLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_copy_file_io")) (ELit (LInt 4))))) (EListLit (ELit (LString "mdk_read_file_bytes_io")) (ELit (LString "mdk_write_file_bytes_io")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "readFileBytesLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_file_bytes_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_file")) (ELit (LString "mdk_io_result_bytes"))))))
(DFunDef false "functionsIn" (PWild (PLit (LString "floatStrLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_string_to_float")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push")) (ELit (LString "mdk_str_to_float")) (ELit (LString "mdk_str_to_float_ok")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "floatFixedLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_to_fixed")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_float_fixed")) (ELit (LString "mdk_float_fixed_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "floatSigLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_to_significant")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_float_sig")) (ELit (LString "mdk_float_sig_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "stderrWordLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_err_word")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "trapIntRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_err_digits")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_write_err_int")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "functionsIn" ((PVar "form") (PLit (LString "intRuntimeLines"))) (EApp (EVar "intFunctions") (EFieldAccess (EVar "form") "ints")))
(DFunDef false "functionsIn" ((PVar "form") (PLit (LString "siteRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EBinOp "::" (ETuple (ELit (LString "mdk_write_err_loc")) (ELit (LInt 1))) (EIf (EFieldAccess (EVar "form") "nonexhaustive") (EListLit (ETuple (ELit (LString "mdk_trap_nonexh")) (ELit (LInt 1)))) (EListLit)))) (EListLit (ELit (LString "mdk_write_err_byte")) (ELit (LString "mdk_write_err_int")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "strSliceAtRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_slice_bytes_at")) (ELit (LInt 4))))) (EListLit (ELit (LString "mdk_str_slice_bytes")) (ELit (LString "mdk_write_err_loc")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "argCheckRuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_array_size")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_size")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float64_offset")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_write_err_word")) (ELit (LString "mdk_write_err_int")))))
(DFunDef false "functionsIn" (PWild (PLit (LString "intI32RuntimeLines"))) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (ELit (LString "mdk_int_i32")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")))))
(DFunDef false "functionsIn" (PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: unknown-wasm-helper-manifest: ")) (EVar "name"))))
(DTypeSig true "helperFunctionNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "helperFunctionNames" () (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "helperFunctionBlocks")))
(DTypeSig false "helperFunctionBlocks" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "helperFunctionBlocks" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "block")) (EBlock (DoLet false false (PCon "HelperFunctions" (PVar "defines") PWild) (EApp (EApp (EVar "functionsIn") (EVar "widestForm")) (EVar "block"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "f") PWild)) (ETuple (EVar "f") (EVar "block")))) (EVar "defines")))))) (EVar "helperOrder")))
(DTypeSig false "importBlocks" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importBlocks" () (EListLit (ETuple (ELit (LString "ioByteImportLines")) (EListLit (ELit (LString "mdk_write_byte")))) (ETuple (ELit (LString "floatFmtImportLines")) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte")))) (ETuple (ELit (LString "stderrByteImportLines")) (EListLit (ELit (LString "mdk_write_err_byte"))))))
(DTypeSig false "callsIn" (TyFun (TyCon "HelperForm") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "callsIn" ((PVar "form") (PVar "name")) (EIf (EApp (EVar "isImportBlock") (EVar "name")) (EListLit) (EBlock (DoLet false false (PCon "HelperFunctions" PWild (PVar "calls")) (EApp (EApp (EVar "functionsIn") (EVar "form")) (EVar "name"))) (DoExpr (EVar "calls")))))
(DTypeSig false "isImportBlock" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportBlock" ((PVar "name")) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "block") PWild)) (EBinOp "==" (EVar "block") (EVar "name")))) (EVar "importBlocks")))
(DTypeSig true "helperBlockIndex" (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "helperBlockIndex" ((PLit LUnit)) (EBlock (DoLet false false (PVar "imported") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "block") (PVar "keys"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EVar "block")))) (EVar "keys")))) (EVar "importBlocks"))) (DoExpr (EApp (EApp (EVar "omFromPairs") (EBinOp "++" (EVar "imported") (EVar "helperFunctionBlocks"))) (EVar "omEmpty")))))
(DTypeSig true "helperDependencies" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "helperDependencies" ((PVar "blocks") (PVar "wide") (PVar "name")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "f")) (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "blocks")))) (EApp (EApp (EVar "callsIn") (ERecordUpdate (EVar "widestForm") ((fa "i64" (EVar "wide"))))) (EVar "name"))))
(DTypeSig true "helperHostKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "helperHostKeys" ((PVar "names")) (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EVar "helperFunctionNames")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "defined"))))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "callsIn") (EVar "widestForm"))) (EVar "names"))))))
(DTypeSig true "helperTypes" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "helperTypes" ((PVar "name")) (EIf (EApp (EVar "isImportBlock") (EVar "name")) (EListLit) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "symbol") PWild)) (EMatch (EVar "symbol") (arm (PCon "WasmType" (PVar "ty")) () (EApp (EVar "Some") (EVar "ty"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "namedUsesIn") (EVar "widestForm")) (EVar "name")))))
(DTypeSig false "valueArithFunctions" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperFunctions"))))
(DFunDef false "valueArithFunctions" ((PVar "op") (PVar "more")) (EApp (EApp (EVar "HelperFunctions") (EListLit (ETuple (EBinOp "++" (ELit (LString "mdk_value_")) (EVar "op")) (ELit (LInt 2))))) (EBinOp "++" (EListLit (ELit (LString "mdk_box_int")) (ELit (LString "mdk_unbox_int"))) (EVar "more"))))
(DTypeSig false "grantedPathCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "grantedPathCalls" ((PVar "rest")) (EBinOp "++" (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_io_result_to_str"))) (EVar "rest")))
(DTypeSig false "writtenPathCalls" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "writtenPathCalls" ((PVar "commit")) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_write_file_reset")) (ELit (LString "mdk_write_file_push")) (EVar "commit"))))
(DTypeSig false "intFunctions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperFunctions")))
(DFunDef false "intFunctions" ((PVar "used")) (EBlock (DoLet false false (PVar "arith") (EApp (EApp (EVar "filterList") (ELam ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EVar "used")))) (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "neg"))))) (DoLet false false (PVar "shifts") (EApp (EApp (EVar "filterList") (ELam ((PVar "dir")) (EApp (EApp (EVar "contains") (EVar "dir")) (EVar "used")))) (EListLit (ELit (LString "left")) (ELit (LString "right"))))) (DoLet false false (PVar "core") (EIf (EApp (EVar "isEmptyL") (EVar "arith")) (EListLit) (EListLit (ETuple (ELit (LString "mdk_int_operand")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_int_overflow")) (ELit (LInt 4)))))) (DoLet false false (PVar "traps") (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "arith")) (EApp (EVar "isEmptyL") (EVar "shifts"))) (EListLit) (EListLit (ELit (LString "mdk_write_err_byte")) (ELit (LString "mdk_write_err_int")) (ELit (LString "mdk_write_err_word"))))) (DoExpr (EApp (EApp (EVar "HelperFunctions") (EBinOp "++" (EBinOp "++" (EVar "core") (EApp (EApp (EMethodRef "map") (EVar "intOpFunc")) (EVar "arith"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "dir")) (ETuple (EBinOp "++" (ELit (LString "mdk_shift_")) (EVar "dir")) (ELit (LInt 2))))) (EVar "shifts")))) (EBinOp "++" (EVar "traps") (EIf (EApp (EVar "isEmptyL") (EVar "arith")) (EListLit) (EListLit (ELit (LString "mdk_write_err_loc")))))))))
(DTypeSig false "intOpFunc" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "intOpFunc" ((PLit (LString "neg"))) (ETuple (ELit (LString "mdk_int_neg")) (ELit (LInt 2))))
(DFunDef false "intOpFunc" ((PVar "op")) (ETuple (EBinOp "++" (ELit (LString "mdk_int_")) (EVar "op")) (ELit (LInt 3))))
(DTypeSig false "resultStrUses" (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))
(DFunDef false "resultStrUses" () (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DTypeSig false "namedUsesIn" (TyFun (TyCon "HelperForm") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "closApplyLines"))) (EBlock (DoLet false false (PVar "declared") (EBinOp "++" (EVar "closPhysicalTypes") (EApp (EVar "closureTypes") (EApp (EVar "closureReach") (EFieldAccess (EVar "form") "closures"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "count"))) (ETuple (EApp (EVar "WasmType") (EVar "name")) (EDictApp "count")))) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "declared")))) (EListLit (ETuple (ELit (LString "argarr")) (ELit (LInt 78))) (ETuple (ELit (LString "clos")) (ELit (LInt 8))) (ETuple (ELit (LString "clos1")) (ELit (LInt 8))) (ETuple (ELit (LString "clos2")) (ELit (LInt 10))) (ETuple (ELit (LString "clos3")) (ELit (LInt 12))) (ETuple (ELit (LString "clos4")) (ELit (LInt 14))) (ETuple (ELit (LString "closn")) (ELit (LInt 3))) (ETuple (ELit (LString "codety")) (ELit (LInt 2))) (ETuple (ELit (LString "slot2")) (ELit (LInt 3))) (ETuple (ELit (LString "slot3")) (ELit (LInt 4))) (ETuple (ELit (LString "slot4")) (ELit (LInt 5))) (ETuple (ELit (LString "slot5")) (ELit (LInt 6)))))))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "boxint"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioStrRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 7)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strLeafRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 52))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 81)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strConcatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 9))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 5)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "appendRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 15))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "stderrRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 4)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "hashStringRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "floatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 4))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "hashFloatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "randomFloatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strSearchRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 4))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 27))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 18)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strToIntRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strReverseRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strJoinRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 9))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 11))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 8)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "utf8LossyRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 15)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strCodecRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 13))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 21)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "byteBlockRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 6))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 59)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "charFromCodeRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "readJobRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "refbox"))) (ELit (LInt 6))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioPushPathLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioPushPathMoreLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioPushGrantLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioPushGrantMoreLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioResultLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 4)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioRefusedPanicLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 7))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 14)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioFetchTextLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioFileExistsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioPathEntryExistsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioCanonicalizeLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioWriteFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioAppendFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioRenameLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioListDirLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioStatFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Tup4"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioCreatePrivateEntryLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioMakeDirLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioRemoveFileLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioRemoveDirLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioFsyncLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioFileModeLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioWriteFileModeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioIsSymlinkLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioSetFileModeLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioMakeTempDirLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadLinkLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioCreateSymlinkLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioSetModifiedTimeLines"))) (EVar "resultStrUses"))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioGetEnvLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadLineLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadExactlyLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "jsffiArrayLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 4)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "jsffiResultStrLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioArgsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "writeFileBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "osEntropyLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "copyFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "T_Result"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "readFileBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "floatStrLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "floatFixedLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "floatSigLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "rngRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmGlobal") (ELit (LString "mdk_rng_seeded"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmGlobal") (ELit (LString "mdk_rng_state"))) (ELit (LInt 4)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueEqRuntimeLines"))) (EBinOp "++" (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "boxint"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 31)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 10)))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueCmpNumRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 30)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 10)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueAddRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueSubRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueMulRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueDivRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" ((PVar "form") (PLit (LString "valueModRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "form")) (ELit (LInt 6)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "u64RuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "i64RuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "hashRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "floatRemRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "charClassRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadAllLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioReadAllBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "ioExecutablePathLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "stderrWordLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "trapIntRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "intRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "siteRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "strSliceAtRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "argCheckRuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PLit (LString "intI32RuntimeLines"))) (EListLit))
(DFunDef false "namedUsesIn" (PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: unknown-wasm-helper-uses: ")) (EVar "name"))))
(DTypeSig false "wideNamedUses" (TyFun (TyCon "HelperForm") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))))
(DFunDef false "wideNamedUses" ((PVar "form") (PVar "count")) (EBinOp "++" (EIf (EFieldAccess (EVar "form") "i64") (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (EDictApp "count"))) (EListLit)) (EIf (EFieldAccess (EVar "form") "u64") (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (EDictApp "count"))) (EListLit))))
