# META
source_lines=122
stages=DESUGAR,MARK
# SOURCE
-- The prelude as an object of its own: `--emit-prelude-obj`, and the variable that has a
-- build link one.

import driver.build_report.{BuildReport(..), buildErr, withBuildNotes}
import driver.install_root.{defaultMedakaEmitter}
import driver.scratch_dir.{makeTempDir, cleanupTempDir}
import driver.clang_flags.{
  gcSectionsCflags, probeClang, clangMissingError, clangOptFlag
}
import driver.find_libgc.{detectGC, libgcMissingError}
import driver.build_output.{outputFault, finishedAt, couldNotWrite}
import driver.emitter_call.{stripTrailingUnit, withEmitHalf}
import driver.native_abi.{nativeIrMatchesAbi, nativeAbiError}
import support.util.{envOr}
import support.stage_count.{forwardStageLines}
import io.{runCommandOk}
import support.path.{joinPath}

-- The prelude object that MEDAKA_PRELUDE_OBJ names, or "" when it names no file.  The emit step,
-- which must then emit the program alone, and the link, which must then take the object, both
-- ask here, so they cannot disagree.
export
preludeObjOf : Unit -> <IO> String
preludeObjOf _ =
  let p = envOr "MEDAKA_PRELUDE_OBJ" ""
  if p /= "" && fileExists p then p else ""

-- `medaka build --emit-prelude-obj <path>`: emits stdlib/core.mdk alone and compiles it to an
-- object, under the flags a link compiles the program with.  The emitter takes an entry, so it
-- is handed a stub `main = ()`, of which nothing is emitted.  Dead-code elimination is off for
-- this emission: the object holds the whole prelude.
export
emitPreludeObj : String ->
  String ->
  String ->
  String ->
  <IO> Result BuildReport BuildReport
emitPreludeObj cc root medaka outObjPath =
  match outputFault "--emit-prelude-obj" outObjPath
    Some why => buildErr why
    None => match probeClang cc
      None => buildErr (clangMissingError cc)
      Some _ => match makeTempDir ()
        Err e =>
          buildErr
            "error: could not create a scratch directory for the prelude compile: \{e}"
        Ok tmpDir =>
          let res = emitPreludeObjIn cc root medaka outObjPath tmpDir
          cleanupTempDir tmpDir
          res

emitPreludeObjIn : String ->
  String ->
  String ->
  String ->
  String ->
  <IO> Result BuildReport BuildReport
emitPreludeObjIn cc root medaka outObjPath tmpDir =
  match detectGC cc (joinPath root "runtime") tmpDir
    None => buildErr (libgcMissingError ())
    Some (gcCflags, _gcLibs) =>
      let stubPath = joinPath tmpDir "prelude_entry.mdk"
      let llPath = joinPath tmpDir "prelude.ll"
      match writeFile stubPath "main = ()\n"
        Err e => buildErr (couldNotWrite "the prelude-object entry stub" e)
        Ok _ =>
          let emitter =
            joinPath root "compiler/entries/llvm_emit_modules_main.mdk"
          let emitArgsBase = [
            joinPath root "stdlib/runtime.mdk",
            joinPath root "stdlib/core.mdk",
            stubPath,
            tmpDir,
            joinPath root "compiler",
            joinPath root "stdlib",
          ]
          let emitter2 = envOr "MEDAKA_EMITTER" (defaultMedakaEmitter ())
          let useNative = emitter2 /= ""
          let emitProg0 = if useNative then emitter2 else medaka
          let emitArgs0 =
            if useNative then emitArgsBase else "run" :: emitter :: emitArgsBase
          let (emitProg, emitArgs) = withEmitHalf "prelude" emitProg0 emitArgs0
          match runCommand emitProg emitArgs
            Err e =>
              buildErr "error: could not run the emitter `\{emitProg}`: \{e}"
            Ok (code, irRaw, emitRaw) =>
              let emitErr = forwardStageLines emitRaw
              if code /= 0 then
                buildErr
                  "error: emitter failed emitting the prelude object\n\{emitErr}"
              else
                let ir = stripTrailingUnit irRaw
                if stringLength ir == 0 then
                  buildErr
                    "error: emitter produced empty IR for the prelude object\n\{emitErr}"
                else if not (nativeIrMatchesAbi root ir) then
                  buildErr nativeAbiError
                else match writeFile llPath ir
                  Err e => buildErr (couldNotWrite "prelude IR" e)
                  Ok _ =>
                    -- A native object even under detectLto: the link accepts a
                    -- native input beside bitcode, and this opt-in object is
                    -- compared by program output, not bytes.
                    let optFlag = clangOptFlag ()
                    let ccArgs =
                      made =>
                        [optFlag, "-pthread"]
                          ++ gcSectionsCflags
                          ++ gcCflags
                          ++ ["-c", llPath, "-o", made]
                    let done = finishedAt
                      tmpDir
                      outObjPath
                      (made => match runCommandOk cc (ccArgs made)
                        Err e =>
                          Err
                            "error: clang failed compiling the prelude object\n\{e}"
                        Ok _ => Ok "compiled prelude object -> \{outObjPath}")
                    if isOk done then
                      withBuildNotes None emitErr [] done
                    else
                      done
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false) (mem "withBuildNotes" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "defaultMedakaEmitter" false))))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "makeTempDir" false) (mem "cleanupTempDir" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "gcSectionsCflags" false) (mem "probeClang" false) (mem "clangMissingError" false) (mem "clangOptFlag" false))))
(DUse false (UseGroup ("driver" "find_libgc") ((mem "detectGC" false) (mem "libgcMissingError" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "outputFault" false) (mem "finishedAt" false) (mem "couldNotWrite" false))))
(DUse false (UseGroup ("driver" "emitter_call") ((mem "stripTrailingUnit" false) (mem "withEmitHalf" false))))
(DUse false (UseGroup ("driver" "native_abi") ((mem "nativeIrMatchesAbi" false) (mem "nativeAbiError" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DTypeSig true "preludeObjOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "preludeObjOf" (PWild) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_PRELUDE_OBJ"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "p") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "p"))) (EVar "p") (ELit (LString ""))))))
(DTypeSig true "emitPreludeObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "emitPreludeObj" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath")) (EMatch (EApp (EApp (EVar "outputFault") (ELit (LString "--emit-prelude-obj"))) (EVar "outObjPath")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the prelude compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "emitPreludeObjIn") (EVar "cc")) (EVar "root")) (EVar "medaka")) (EVar "outObjPath")) (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))))))
(DTypeSig false "emitPreludeObjIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "emitPreludeObjIn" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath") (PVar "tmpDir")) (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime")))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "stubPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude_entry.mdk")))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude.ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "stubPath")) (ELit (LString "main = ()\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the prelude-object entry stub"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "emitArgsBase") (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk"))) (EVar "stubPath") (EVar "tmpDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib"))))) (DoLet false false (PVar "emitter2") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EVar "medaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "prelude"))) (EVar "emitProg0")) (EVar "emitArgs0"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoExpr (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed emitting the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EVar "ir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "prelude IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "ccArgs") (ELam ((PVar "made")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EListLit (ELit (LString "-c")) (EVar "llPath") (ELit (LString "-o")) (EVar "made"))))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outObjPath")) (ELam ((PVar "made")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "ccArgs") (EVar "made"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: clang failed compiling the prelude object\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled prelude object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString ""))))))))) (DoExpr (EIf (EApp (EVar "isOk") (EVar "done")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "None")) (EVar "emitErr")) (EListLit)) (EVar "done")) (EVar "done"))))))))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false) (mem "withBuildNotes" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "defaultMedakaEmitter" false))))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "makeTempDir" false) (mem "cleanupTempDir" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "gcSectionsCflags" false) (mem "probeClang" false) (mem "clangMissingError" false) (mem "clangOptFlag" false))))
(DUse false (UseGroup ("driver" "find_libgc") ((mem "detectGC" false) (mem "libgcMissingError" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "outputFault" false) (mem "finishedAt" false) (mem "couldNotWrite" false))))
(DUse false (UseGroup ("driver" "emitter_call") ((mem "stripTrailingUnit" false) (mem "withEmitHalf" false))))
(DUse false (UseGroup ("driver" "native_abi") ((mem "nativeIrMatchesAbi" false) (mem "nativeAbiError" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DTypeSig true "preludeObjOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "preludeObjOf" (PWild) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_PRELUDE_OBJ"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "p") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "p"))) (EVar "p") (ELit (LString ""))))))
(DTypeSig true "emitPreludeObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "emitPreludeObj" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath")) (EMatch (EApp (EApp (EVar "outputFault") (ELit (LString "--emit-prelude-obj"))) (EVar "outObjPath")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the prelude compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "emitPreludeObjIn") (EVar "cc")) (EVar "root")) (EVar "medaka")) (EVar "outObjPath")) (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))))))
(DTypeSig false "emitPreludeObjIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "emitPreludeObjIn" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath") (PVar "tmpDir")) (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime")))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "stubPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude_entry.mdk")))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude.ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "stubPath")) (ELit (LString "main = ()\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the prelude-object entry stub"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "emitArgsBase") (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk"))) (EVar "stubPath") (EVar "tmpDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib"))))) (DoLet false false (PVar "emitter2") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EVar "medaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "prelude"))) (EVar "emitProg0")) (EVar "emitArgs0"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoExpr (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed emitting the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EVar "ir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "prelude IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "ccArgs") (ELam ((PVar "made")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EListLit (ELit (LString "-c")) (EVar "llPath") (ELit (LString "-o")) (EVar "made"))))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outObjPath")) (ELam ((PVar "made")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "ccArgs") (EVar "made"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: clang failed compiling the prelude object\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled prelude object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString ""))))))))) (DoExpr (EIf (EApp (EVar "isOk") (EVar "done")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "None")) (EVar "emitErr")) (EListLit)) (EVar "done")) (EVar "done"))))))))))))))))))))))))
