# META
source_lines=169
stages=DESUGAR,MARK
# SOURCE
-- The externs a module asks its host for (files, the environment, the standard
-- streams, the clock, the exit) and those that stop it with a coded error.
--
-- An extern whose path is an authority takes its grant last (EFFECTS-SEMANTICS.md §8),
-- and hands both to the host, which confines the path.

import backend.wasm_emit_calls.{rtCallW}
import backend.wasm_emit_extern_call.{
  ExternCallW(..), OperandW(..), asArray, asRef, asStoredFloat, asStr, inlineW,
  runtimeW, unitW
}
import backend.wasm_emit_literals.{emitLitRef}
import backend.wasm_emit_prog.{Prog(..), progEmit}
import backend.wasm_emit_traps.{
  siteLocInstrs, sitePackedW, trapWordInstr, wasmTrap, wasmTrapBytes,
  wasmTrapNum
}
import list.{replicate}
import frontend.ast.{Lit(..), Loc(..)}
import support.diag_codes.{DiagCode(..)}

export
hostExternW : Prog -> Loc -> String -> Option ExternCallW
hostExternW prog loc = row
  where
    -- ── files ──
    row "readFile" = pathW prog "mdk_read_file_io"
    row "readFileBytes" = pathW prog "mdk_read_file_bytes_io"
    row "canonicalizePath" = pathW prog "mdk_canonicalize_path_io"
    row "fileExists" = pathW prog "mdk_file_exists_io"
    row "pathEntryExists" = pathW prog "mdk_path_entry_exists_io"
    row "listDir" = pathW prog "mdk_list_dir_io"
    row "statFile" = pathW prog "mdk_stat_file_io"
    row "makeDir" = pathW prog "mdk_make_dir_io"
    row "removeFile" = pathW prog "mdk_remove_file_io"
    row "removeDir" = pathW prog "mdk_remove_dir_io"
    row "fsync" = pathW prog "mdk_fsync_io"
    row "fileMode" = pathW prog "mdk_file_mode_io"
    row "isSymlink" = pathW prog "mdk_is_symlink_io"
    row "readLink" = pathW prog "mdk_read_link_io"
    -- This target has no threads: a started read runs the blocking read here and
    -- answers a finished job, whose cell holds that read's `Result`.
    row "readFileStartRaw" =
      runtimeW prog [jobTags, asStr, asRef] "mdk_read_file_io" startedReadW
    -- A `ByteBlock` is the bare `$u8arr` the host's result channel gives.  The
    -- grant is on top of the path, so it is sent first.
    row "readFileBlockStartRaw" =
      inlineW
        [jobTags, asStr, asRef]
        (_ =>
          [
              rtCallW prog "mdk_push_grant" 1,
              rtCallW prog "mdk_push_path" 1,
              rtCallW prog "mdk_read_file" 0,
              "if (result (ref eq))",
              "i32.const 0",
              "i32.const 0",
              rtCallW prog "mdk_io_result_bytes" 1,
              "struct.new $C_Ok",
              "else",
              "i32.const 1",
              rtCallW prog "mdk_io_result_to_str" 0,
              "struct.new $C_Err",
              "end",
            ]
            ++ startedReadW)
    row "readJobTakeRaw" = runtimeW prog [asRef] "mdk_read_job_take" []
    row "readJobCancelRaw" = runtimeW prog [asRef] "mdk_read_job_cancel" []
    -- A job is finished when it is made and the pool is never full, so neither
    -- number is waited on.
    row ("readJobWaitRaw" | "poolRoomWaitRaw") =
      inlineW [Discarded] (_ => emitLitRef prog (LInt 0))
    row "writeFile" = runtimeW prog [asStr, asStr, asRef] "mdk_write_file_io" []
    row "writeFileBytes" =
      runtimeW prog [asStr, asArray, asRef] "mdk_write_file_bytes_io" []
    row "writeFileMode" =
      runtimeW prog [asStr, asRef, asStr, asRef] "mdk_write_file_mode_io" []
    row "appendFile" =
      runtimeW prog [asStr, asStr, asRef] "mdk_append_file_io" []
    row "createSymlink" =
      runtimeW prog [asStr, asStr, asRef] "mdk_create_symlink_io" []
    row "createPrivateEntryRaw" =
      runtimeW prog [asStr, asRef, asRef] "mdk_create_private_entry_io" []
    row "setFileMode" =
      runtimeW prog [asStr, asRef, asRef] "mdk_set_file_mode_io" []
    row "setModifiedTime" =
      runtimeW prog [asStr, asStoredFloat, asRef] "mdk_set_modified_time_io" []
    row "copyFileRaw" =
      runtimeW prog [asStr, asStr, asRef, asRef] "mdk_copy_file_io" []
    row "rename" = runtimeW prog [asStr, asStr, asRef, asRef] "mdk_rename_io" []
    row "makeTempDir" = runtimeW prog [asStr] "mdk_make_temp_dir_io" []
    -- ── the process and its streams ──
    row "args" = runtimeW prog [Discarded] "mdk_args_io" []
    row "getEnv" = runtimeW prog [asStr] "mdk_get_env_io" []
    row "executablePath" = runtimeW prog [Discarded] "mdk_executable_path_io" []
    row "readLine" = runtimeW prog [Discarded] "mdk_read_line_io" []
    row "readLineOpt" = runtimeW prog [Discarded] "mdk_read_line_opt_io" []
    row "readAll" = runtimeW prog [Discarded] "mdk_read_all_io" []
    row "readAllBytes" = runtimeW prog [Discarded] "mdk_read_all_bytes_io" []
    row "readExactly" = runtimeW prog [AsInt] "mdk_read_exactly_io" []
    row "osEntropyBytes" = runtimeW prog [AsInt] "mdk_os_entropy_io" []
    row "fetchText" = pathW prog "mdk_fetch_text_io"
    -- the host takes the code's low 32 bits, as C's `exit(int)` does
    row "exit" =
      inlineW
        [AsInt]
        (_ => ["i32.wrap_i64", rtCallW prog "mdk_exit" 1, "unreachable"])
    -- ── the clock ──
    row "wallTimeSec" =
      runtimeW prog [Discarded] "mdk_wall_time_sec" ["struct.new $float"]
    row "monotonicSec" =
      runtimeW prog [Discarded] "mdk_monotonic_sec" ["struct.new $float"]
    row "sleepMs" = runtimeW prog [AsInt] "mdk_sleep_ms" unitW
    -- ── answered by the module itself ──
    row "buildTarget" =
      inlineW [Discarded] (_ => emitLitRef prog (LString "wasm32-wasm"))
    -- a module's streams are no terminal, of no size
    row "isTerminalFd" = inlineW [Discarded] (_ => unitW)
    row ("terminalWidthFd" | "terminalHeightFd") =
      inlineW [Discarded] (_ => emitLitRef prog (LInt 0))
    -- The host collects, so a region is only its value: `regionEnter` answers a token
    -- that `regionLeave` does not read, and `regionLeave` its second argument.
    row "regionEnter" = inlineW [Discarded] (_ => emitLitRef prog (LInt (-1)))
    row "regionLeave" = inlineW [Discarded, asRef] (_ => [])
    -- No host binds descriptor readiness.  The call traps when it runs and not when it
    -- is built, since the scheduler of a program that only waits on the clock names it.
    row ("ioPoll" | "ioWatch") = noReadinessW prog 3
    row "ioWatchEnd" = noReadinessW prog 1
    -- ── coded errors ──
    row "panic" = inlineW [asRef] (_ => located () ++ messageTrapW prog EPanic)
    row "indexError" =
      inlineW [asRef] (_ => located () ++ messageTrapW prog EIndexOob)
    row "indexErrorAt" = inlineW [asRef] (_ => indexTrapW prog (located ()))
    row _ = None
    located () = siteLocInstrs (progEmit prog) (sitePackedW (progEmit prog) loc)

pathW : Prog -> String -> Option ExternCallW
pathW prog fn = runtimeW prog [asStr, asRef] fn []

-- `Ok (Some job)` around a read's `Result`: the two tags go under it, and the job
-- is a `$refbox` cell holding it.
jobTags : OperandW
jobTags = Constant ["i32.const 0", "i32.const 0"]

startedReadW : List String
startedReadW = ["struct.new $refbox", "struct.new $C_Some", "struct.new $C_Ok"]

noReadinessW : Prog -> Int -> Option ExternCallW
noReadinessW prog n = inlineW (replicate n Discarded) (_ =>
  wasmTrap
    (progEmit prog)
    EWasmNoBinding
    "ioPoll: descriptor readiness has no wasm binding (Net and Stdin bindings: #3666); build for a native target")

-- the coded error [code] whose message is the String on the stack
export
messageTrapW : Prog -> DiagCode -> List String
messageTrapW prog code =
  let emit = progEmit prog
  wasmTrapBytes emit "runtime error [\{code}]: "
    ++ ["ref.cast (ref $str)", rtCallW prog "mdk_eprint_str" 1]
    ++ trapWordInstr emit 10
    ++ ["unreachable"]

-- the out-of-bounds error of the index that [index] leaves on the stack
export
indexTrapW : Prog -> List String -> List String
indexTrapW prog index =
  wasmTrapNum (progEmit prog) EIndexOob "index " index " out of bounds"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "rtCallW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_call") ((mem "ExternCallW" true) (mem "OperandW" true) (mem "asArray" false) (mem "asRef" false) (mem "asStoredFloat" false) (mem "asStr" false) (mem "inlineW" false) (mem "runtimeW" false) (mem "unitW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_literals") ((mem "emitLitRef" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "progEmit" false))))
(DUse false (UseGroup ("backend" "wasm_emit_traps") ((mem "siteLocInstrs" false) (mem "sitePackedW" false) (mem "trapWordInstr" false) (mem "wasmTrap" false) (mem "wasmTrapBytes" false) (mem "wasmTrapNum" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DTypeSig true "hostExternW" (TyFun (TyCon "Prog") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW"))))))
(DFunDef false "hostExternW" ((PVar "prog") (PVar "loc")) (ELetGroup ((lgb "row" (clause ((PLit (LString "readFile"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_read_file_io")))) (clause ((PLit (LString "readFileBytes"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_read_file_bytes_io")))) (clause ((PLit (LString "canonicalizePath"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_canonicalize_path_io")))) (clause ((PLit (LString "fileExists"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_file_exists_io")))) (clause ((PLit (LString "pathEntryExists"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_path_entry_exists_io")))) (clause ((PLit (LString "listDir"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_list_dir_io")))) (clause ((PLit (LString "statFile"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_stat_file_io")))) (clause ((PLit (LString "makeDir"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_make_dir_io")))) (clause ((PLit (LString "removeFile"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_remove_file_io")))) (clause ((PLit (LString "removeDir"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_remove_dir_io")))) (clause ((PLit (LString "fsync"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_fsync_io")))) (clause ((PLit (LString "fileMode"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_file_mode_io")))) (clause ((PLit (LString "isSymlink"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_is_symlink_io")))) (clause ((PLit (LString "readLink"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_read_link_io")))) (clause ((PLit (LString "readFileStartRaw"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "jobTags") (EVar "asStr") (EVar "asRef"))) (ELit (LString "mdk_read_file_io"))) (EVar "startedReadW"))) (clause ((PLit (LString "readFileBlockStartRaw"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "jobTags") (EVar "asStr") (EVar "asRef"))) (ELam (PWild) (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_push_path"))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_read_file"))) (ELit (LInt 0))) (ELit (LString "if (result (ref eq))")) (ELit (LString "i32.const 0")) (ELit (LString "i32.const 0")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))) (ELit (LString "struct.new $C_Ok")) (ELit (LString "else")) (ELit (LString "i32.const 1")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))) (ELit (LString "struct.new $C_Err")) (ELit (LString "end"))) (EVar "startedReadW"))))) (clause ((PLit (LString "readJobTakeRaw"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asRef"))) (ELit (LString "mdk_read_job_take"))) (EListLit))) (clause ((PLit (LString "readJobCancelRaw"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asRef"))) (ELit (LString "mdk_read_job_cancel"))) (EListLit))) (clause ((POr (PLit (LString "readJobWaitRaw")) (PLit (LString "poolRoomWaitRaw")))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LInt") (ELit (LInt 0))))))) (clause ((PLit (LString "writeFile"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStr") (EVar "asRef"))) (ELit (LString "mdk_write_file_io"))) (EListLit))) (clause ((PLit (LString "writeFileBytes"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asArray") (EVar "asRef"))) (ELit (LString "mdk_write_file_bytes_io"))) (EListLit))) (clause ((PLit (LString "writeFileMode"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asRef") (EVar "asStr") (EVar "asRef"))) (ELit (LString "mdk_write_file_mode_io"))) (EListLit))) (clause ((PLit (LString "appendFile"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStr") (EVar "asRef"))) (ELit (LString "mdk_append_file_io"))) (EListLit))) (clause ((PLit (LString "createSymlink"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStr") (EVar "asRef"))) (ELit (LString "mdk_create_symlink_io"))) (EListLit))) (clause ((PLit (LString "createPrivateEntryRaw"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asRef") (EVar "asRef"))) (ELit (LString "mdk_create_private_entry_io"))) (EListLit))) (clause ((PLit (LString "setFileMode"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asRef") (EVar "asRef"))) (ELit (LString "mdk_set_file_mode_io"))) (EListLit))) (clause ((PLit (LString "setModifiedTime"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStoredFloat") (EVar "asRef"))) (ELit (LString "mdk_set_modified_time_io"))) (EListLit))) (clause ((PLit (LString "copyFileRaw"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStr") (EVar "asRef") (EVar "asRef"))) (ELit (LString "mdk_copy_file_io"))) (EListLit))) (clause ((PLit (LString "rename"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStr") (EVar "asRef") (EVar "asRef"))) (ELit (LString "mdk_rename_io"))) (EListLit))) (clause ((PLit (LString "makeTempDir"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr"))) (ELit (LString "mdk_make_temp_dir_io"))) (EListLit))) (clause ((PLit (LString "args"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_args_io"))) (EListLit))) (clause ((PLit (LString "getEnv"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr"))) (ELit (LString "mdk_get_env_io"))) (EListLit))) (clause ((PLit (LString "executablePath"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_executable_path_io"))) (EListLit))) (clause ((PLit (LString "readLine"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_read_line_io"))) (EListLit))) (clause ((PLit (LString "readLineOpt"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_read_line_opt_io"))) (EListLit))) (clause ((PLit (LString "readAll"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_read_all_io"))) (EListLit))) (clause ((PLit (LString "readAllBytes"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_read_all_bytes_io"))) (EListLit))) (clause ((PLit (LString "readExactly"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELit (LString "mdk_read_exactly_io"))) (EListLit))) (clause ((PLit (LString "osEntropyBytes"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELit (LString "mdk_os_entropy_io"))) (EListLit))) (clause ((PLit (LString "fetchText"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_fetch_text_io")))) (clause ((PLit (LString "exit"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i32.wrap_i64")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_exit"))) (ELit (LInt 1))) (ELit (LString "unreachable")))))) (clause ((PLit (LString "wallTimeSec"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_wall_time_sec"))) (EListLit (ELit (LString "struct.new $float"))))) (clause ((PLit (LString "monotonicSec"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_monotonic_sec"))) (EListLit (ELit (LString "struct.new $float"))))) (clause ((PLit (LString "sleepMs"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELit (LString "mdk_sleep_ms"))) (EVar "unitW"))) (clause ((PLit (LString "buildTarget"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LString") (ELit (LString "wasm32-wasm"))))))) (clause ((PLit (LString "isTerminalFd"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EVar "unitW")))) (clause ((POr (PLit (LString "terminalWidthFd")) (PLit (LString "terminalHeightFd")))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LInt") (ELit (LInt 0))))))) (clause ((PLit (LString "regionEnter"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LInt") (EUnOp "-" (ELit (LInt 1)))))))) (clause ((PLit (LString "regionLeave"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded") (EVar "asRef"))) (ELam (PWild) (EListLit)))) (clause ((POr (PLit (LString "ioPoll")) (PLit (LString "ioWatch")))) (EApp (EApp (EVar "noReadinessW") (EVar "prog")) (ELit (LInt 3)))) (clause ((PLit (LString "ioWatchEnd"))) (EApp (EApp (EVar "noReadinessW") (EVar "prog")) (ELit (LInt 1)))) (clause ((PLit (LString "panic"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef"))) (ELam (PWild) (EBinOp "++" (EApp (EVar "located") (ELit LUnit)) (EApp (EApp (EVar "messageTrapW") (EVar "prog")) (EVar "EPanic")))))) (clause ((PLit (LString "indexError"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef"))) (ELam (PWild) (EBinOp "++" (EApp (EVar "located") (ELit LUnit)) (EApp (EApp (EVar "messageTrapW") (EVar "prog")) (EVar "EIndexOob")))))) (clause ((PLit (LString "indexErrorAt"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "indexTrapW") (EVar "prog")) (EApp (EVar "located") (ELit LUnit)))))) (clause (PWild) (EVar "None"))) (lgb "located" (clause ((PLit LUnit)) (EApp (EApp (EVar "siteLocInstrs") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "loc")))))) (EVar "row")))
(DTypeSig false "pathW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "pathW" ((PVar "prog") (PVar "fn")) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asRef"))) (EVar "fn")) (EListLit)))
(DTypeSig false "jobTags" (TyCon "OperandW"))
(DFunDef false "jobTags" () (EApp (EVar "Constant") (EListLit (ELit (LString "i32.const 0")) (ELit (LString "i32.const 0")))))
(DTypeSig false "startedReadW" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "startedReadW" () (EListLit (ELit (LString "struct.new $refbox")) (ELit (LString "struct.new $C_Some")) (ELit (LString "struct.new $C_Ok"))))
(DTypeSig false "noReadinessW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "noReadinessW" ((PVar "prog") (PVar "n")) (EApp (EApp (EVar "inlineW") (EApp (EApp (EVar "replicate") (EVar "n")) (EVar "Discarded"))) (ELam (PWild) (EApp (EApp (EApp (EVar "wasmTrap") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "EWasmNoBinding")) (ELit (LString "ioPoll: descriptor readiness has no wasm binding (Net and Stdin bindings: #3666); build for a native target"))))))
(DTypeSig true "messageTrapW" (TyFun (TyCon "Prog") (TyFun (TyCon "DiagCode") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "messageTrapW" ((PVar "prog") (PVar "code")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "]: ")))) (EListLit (ELit (LString "ref.cast (ref $str)")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_eprint_str"))) (ELit (LInt 1))))) (EApp (EApp (EVar "trapWordInstr") (EVar "emit")) (ELit (LInt 10)))) (EListLit (ELit (LString "unreachable")))))))
(DTypeSig true "indexTrapW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "indexTrapW" ((PVar "prog") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EVar "wasmTrapNum") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "EIndexOob")) (ELit (LString "index "))) (EVar "index")) (ELit (LString " out of bounds"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "rtCallW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_call") ((mem "ExternCallW" true) (mem "OperandW" true) (mem "asArray" false) (mem "asRef" false) (mem "asStoredFloat" false) (mem "asStr" false) (mem "inlineW" false) (mem "runtimeW" false) (mem "unitW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_literals") ((mem "emitLitRef" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "progEmit" false))))
(DUse false (UseGroup ("backend" "wasm_emit_traps") ((mem "siteLocInstrs" false) (mem "sitePackedW" false) (mem "trapWordInstr" false) (mem "wasmTrap" false) (mem "wasmTrapBytes" false) (mem "wasmTrapNum" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DTypeSig true "hostExternW" (TyFun (TyCon "Prog") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW"))))))
(DFunDef false "hostExternW" ((PVar "prog") (PVar "loc")) (ELetGroup ((lgb "row" (clause ((PLit (LString "readFile"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_read_file_io")))) (clause ((PLit (LString "readFileBytes"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_read_file_bytes_io")))) (clause ((PLit (LString "canonicalizePath"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_canonicalize_path_io")))) (clause ((PLit (LString "fileExists"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_file_exists_io")))) (clause ((PLit (LString "pathEntryExists"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_path_entry_exists_io")))) (clause ((PLit (LString "listDir"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_list_dir_io")))) (clause ((PLit (LString "statFile"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_stat_file_io")))) (clause ((PLit (LString "makeDir"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_make_dir_io")))) (clause ((PLit (LString "removeFile"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_remove_file_io")))) (clause ((PLit (LString "removeDir"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_remove_dir_io")))) (clause ((PLit (LString "fsync"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_fsync_io")))) (clause ((PLit (LString "fileMode"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_file_mode_io")))) (clause ((PLit (LString "isSymlink"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_is_symlink_io")))) (clause ((PLit (LString "readLink"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_read_link_io")))) (clause ((PLit (LString "readFileStartRaw"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "jobTags") (EVar "asStr") (EVar "asRef"))) (ELit (LString "mdk_read_file_io"))) (EVar "startedReadW"))) (clause ((PLit (LString "readFileBlockStartRaw"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "jobTags") (EVar "asStr") (EVar "asRef"))) (ELam (PWild) (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_push_path"))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_read_file"))) (ELit (LInt 0))) (ELit (LString "if (result (ref eq))")) (ELit (LString "i32.const 0")) (ELit (LString "i32.const 0")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))) (ELit (LString "struct.new $C_Ok")) (ELit (LString "else")) (ELit (LString "i32.const 1")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_io_result_to_str"))) (ELit (LInt 0))) (ELit (LString "struct.new $C_Err")) (ELit (LString "end"))) (EVar "startedReadW"))))) (clause ((PLit (LString "readJobTakeRaw"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asRef"))) (ELit (LString "mdk_read_job_take"))) (EListLit))) (clause ((PLit (LString "readJobCancelRaw"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asRef"))) (ELit (LString "mdk_read_job_cancel"))) (EListLit))) (clause ((POr (PLit (LString "readJobWaitRaw")) (PLit (LString "poolRoomWaitRaw")))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LInt") (ELit (LInt 0))))))) (clause ((PLit (LString "writeFile"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStr") (EVar "asRef"))) (ELit (LString "mdk_write_file_io"))) (EListLit))) (clause ((PLit (LString "writeFileBytes"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asArray") (EVar "asRef"))) (ELit (LString "mdk_write_file_bytes_io"))) (EListLit))) (clause ((PLit (LString "writeFileMode"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asRef") (EVar "asStr") (EVar "asRef"))) (ELit (LString "mdk_write_file_mode_io"))) (EListLit))) (clause ((PLit (LString "appendFile"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStr") (EVar "asRef"))) (ELit (LString "mdk_append_file_io"))) (EListLit))) (clause ((PLit (LString "createSymlink"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStr") (EVar "asRef"))) (ELit (LString "mdk_create_symlink_io"))) (EListLit))) (clause ((PLit (LString "createPrivateEntryRaw"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asRef") (EVar "asRef"))) (ELit (LString "mdk_create_private_entry_io"))) (EListLit))) (clause ((PLit (LString "setFileMode"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asRef") (EVar "asRef"))) (ELit (LString "mdk_set_file_mode_io"))) (EListLit))) (clause ((PLit (LString "setModifiedTime"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStoredFloat") (EVar "asRef"))) (ELit (LString "mdk_set_modified_time_io"))) (EListLit))) (clause ((PLit (LString "copyFileRaw"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStr") (EVar "asRef") (EVar "asRef"))) (ELit (LString "mdk_copy_file_io"))) (EListLit))) (clause ((PLit (LString "rename"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asStr") (EVar "asRef") (EVar "asRef"))) (ELit (LString "mdk_rename_io"))) (EListLit))) (clause ((PLit (LString "makeTempDir"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr"))) (ELit (LString "mdk_make_temp_dir_io"))) (EListLit))) (clause ((PLit (LString "args"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_args_io"))) (EListLit))) (clause ((PLit (LString "getEnv"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr"))) (ELit (LString "mdk_get_env_io"))) (EListLit))) (clause ((PLit (LString "executablePath"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_executable_path_io"))) (EListLit))) (clause ((PLit (LString "readLine"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_read_line_io"))) (EListLit))) (clause ((PLit (LString "readLineOpt"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_read_line_opt_io"))) (EListLit))) (clause ((PLit (LString "readAll"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_read_all_io"))) (EListLit))) (clause ((PLit (LString "readAllBytes"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_read_all_bytes_io"))) (EListLit))) (clause ((PLit (LString "readExactly"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELit (LString "mdk_read_exactly_io"))) (EListLit))) (clause ((PLit (LString "osEntropyBytes"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELit (LString "mdk_os_entropy_io"))) (EListLit))) (clause ((PLit (LString "fetchText"))) (EApp (EApp (EVar "pathW") (EVar "prog")) (ELit (LString "mdk_fetch_text_io")))) (clause ((PLit (LString "exit"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i32.wrap_i64")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_exit"))) (ELit (LInt 1))) (ELit (LString "unreachable")))))) (clause ((PLit (LString "wallTimeSec"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_wall_time_sec"))) (EListLit (ELit (LString "struct.new $float"))))) (clause ((PLit (LString "monotonicSec"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_monotonic_sec"))) (EListLit (ELit (LString "struct.new $float"))))) (clause ((PLit (LString "sleepMs"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELit (LString "mdk_sleep_ms"))) (EVar "unitW"))) (clause ((PLit (LString "buildTarget"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LString") (ELit (LString "wasm32-wasm"))))))) (clause ((PLit (LString "isTerminalFd"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EVar "unitW")))) (clause ((POr (PLit (LString "terminalWidthFd")) (PLit (LString "terminalHeightFd")))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LInt") (ELit (LInt 0))))))) (clause ((PLit (LString "regionEnter"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LInt") (EUnOp "-" (ELit (LInt 1)))))))) (clause ((PLit (LString "regionLeave"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded") (EVar "asRef"))) (ELam (PWild) (EListLit)))) (clause ((POr (PLit (LString "ioPoll")) (PLit (LString "ioWatch")))) (EApp (EApp (EVar "noReadinessW") (EVar "prog")) (ELit (LInt 3)))) (clause ((PLit (LString "ioWatchEnd"))) (EApp (EApp (EVar "noReadinessW") (EVar "prog")) (ELit (LInt 1)))) (clause ((PLit (LString "panic"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef"))) (ELam (PWild) (EBinOp "++" (EApp (EVar "located") (ELit LUnit)) (EApp (EApp (EVar "messageTrapW") (EVar "prog")) (EVar "EPanic")))))) (clause ((PLit (LString "indexError"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef"))) (ELam (PWild) (EBinOp "++" (EApp (EVar "located") (ELit LUnit)) (EApp (EApp (EVar "messageTrapW") (EVar "prog")) (EVar "EIndexOob")))))) (clause ((PLit (LString "indexErrorAt"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "indexTrapW") (EVar "prog")) (EApp (EVar "located") (ELit LUnit)))))) (clause (PWild) (EVar "None"))) (lgb "located" (clause ((PLit LUnit)) (EApp (EApp (EVar "siteLocInstrs") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "loc")))))) (EVar "row")))
(DTypeSig false "pathW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "pathW" ((PVar "prog") (PVar "fn")) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr") (EVar "asRef"))) (EVar "fn")) (EListLit)))
(DTypeSig false "jobTags" (TyCon "OperandW"))
(DFunDef false "jobTags" () (EApp (EVar "Constant") (EListLit (ELit (LString "i32.const 0")) (ELit (LString "i32.const 0")))))
(DTypeSig false "startedReadW" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "startedReadW" () (EListLit (ELit (LString "struct.new $refbox")) (ELit (LString "struct.new $C_Some")) (ELit (LString "struct.new $C_Ok"))))
(DTypeSig false "noReadinessW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "noReadinessW" ((PVar "prog") (PVar "n")) (EApp (EApp (EVar "inlineW") (EApp (EApp (EVar "replicate") (EVar "n")) (EVar "Discarded"))) (ELam (PWild) (EApp (EApp (EApp (EVar "wasmTrap") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "EWasmNoBinding")) (ELit (LString "ioPoll: descriptor readiness has no wasm binding (Net and Stdin bindings: #3666); build for a native target"))))))
(DTypeSig true "messageTrapW" (TyFun (TyCon "Prog") (TyFun (TyCon "DiagCode") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "messageTrapW" ((PVar "prog") (PVar "code")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "]: ")))) (EListLit (ELit (LString "ref.cast (ref $str)")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_eprint_str"))) (ELit (LInt 1))))) (EApp (EApp (EVar "trapWordInstr") (EVar "emit")) (ELit (LInt 10)))) (EListLit (ELit (LString "unreachable")))))))
(DTypeSig true "indexTrapW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "indexTrapW" ((PVar "prog") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EVar "wasmTrapNum") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "EIndexOob")) (ELit (LString "index "))) (EMethodRef "index")) (ELit (LString " out of bounds"))))
