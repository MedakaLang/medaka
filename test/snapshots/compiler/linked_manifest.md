# META
source_lines=63
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/linked_manifest.mdk — the C libraries a program's capability
-- manifest states: those a native build of it links (`link_libraries`).
--
-- `medaka manifest` and `check-policy` judge one profile, the project's or
-- the one `--target` names.  Under a profile of another backend the program
-- is linked with nothing, so the manifest names none, and a note says what a
-- native build of the same file would link.
import driver.link_inputs.{linkedLibraries}
import driver.link_libraries.{ForeignLib(..)}
import tools.check_policy.{EntryAnalysis(..), LinkedLibrary(..), linkedRemarks}
import types.target_profile.{
  Backend(..), profileBackend, profileName, selectedProfile
}
import support.display_text.{displayText}
import support.util.{joinWith}

-- [analysis] of the program at [target], with the libraries its manifest
-- states, or the fault of the program's packages.
export
withLinkedLibraries : String ->
  String ->
  EntryAnalysis ->
  <IO> Result String EntryAnalysis
withLinkedLibraries stdlibDir target analysis = do
  linked <- linkedFor stdlibDir target
  Ok ({ analysis | eaLinked = linked })

-- A note on standard error for each library [analysis] holds, saying where
-- its `FFI` element comes from.
export
noteLinked : EntryAnalysis -> <IO> Unit
noteLinked analysis =
  each
    (remark => ePutStrLn (displayText "note: \{remark}"))
    (linkedRemarks analysis.eaLinked)

-- The libraries the manifest of the program at [target] states, read under
-- the profile the verb carries, or the fault of the program's packages.
linkedFor : String -> String -> <IO> Result String (List LinkedLibrary)
linkedFor stdlibDir target = do
  libs <- linkedLibraries stdlibDir target
  let linked = map asLinked libs
  match !selectedProfile
    Some profile if profileBackend profile /= BackendLlvm =>
      let _ = match linked
        [] => ()
        _ =>
          ePutStrLn
            (displayText
              "note: judged for the profile `\{profileName profile}`, which links no C library; a native build of it is linked with \{joinWith ", " (map nativeOnly linked)}, and this verdict does not cover that binary: ask with `--target native`")
      Ok []
    _ => Ok linked

asLinked : ForeignLib -> LinkedLibrary
asLinked lib = LinkedLibrary {
  llName = lib.flName,
  llDir = lib.flDir,
  llManifest = lib.flManifest,
  llLine = lib.flLine,
}

nativeOnly : LinkedLibrary -> String
nativeOnly lib = "`\{lib.llName}` (\{lib.llManifest}:\{intToString lib.llLine})"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "link_inputs") ((mem "linkedLibraries" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "EntryAnalysis" true) (mem "LinkedLibrary" true) (mem "linkedRemarks" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "Backend" true) (mem "profileBackend" false) (mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DTypeSig true "withLinkedLibraries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "EntryAnalysis") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis")))))))
(DFunDef false "withLinkedLibraries" ((PVar "stdlibDir") (PVar "target") (PVar "analysis")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedFor") (EVar "stdlibDir")) (EVar "target"))) (ELam ((PVar "linked")) (EApp (EVar "Ok") (ERecordUpdate (EVar "analysis") ((fa "eaLinked" (EVar "linked"))))))))
(DTypeSig true "noteLinked" (TyFun (TyCon "EntryAnalysis") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteLinked" ((PVar "analysis")) (EApp (EApp (EVar "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (ELit (LString "note: ")) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString ""))))))) (EApp (EVar "linkedRemarks") (EFieldAccess (EVar "analysis") "eaLinked"))))
(DTypeSig false "linkedFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "LinkedLibrary")))))))
(DFunDef false "linkedFor" ((PVar "stdlibDir") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedLibraries") (EVar "stdlibDir")) (EVar "target"))) (ELam ((PVar "libs")) (ELet false (PVar "linked") (EApp (EApp (EVar "map") (EVar "asLinked")) (EVar "libs")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "Some" (PVar "profile")) ((GBool (EBinOp "/=" (EApp (EVar "profileBackend") (EVar "profile")) (EVar "BackendLlvm")))) (EBlock (DoLet false false PWild (EMatch (EVar "linked") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EVar "ePutStrLn") (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: judged for the profile `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "`, which links no C library; a native build of it is linked with "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "nativeOnly")) (EVar "linked"))))) (ELit (LString ", and this verdict does not cover that binary: ask with `--target native`")))))))) (DoExpr (EApp (EVar "Ok") (EListLit))))) (arm PWild () (EApp (EVar "Ok") (EVar "linked"))))))))
(DTypeSig false "asLinked" (TyFun (TyCon "ForeignLib") (TyCon "LinkedLibrary")))
(DFunDef false "asLinked" ((PVar "lib")) (ERecordCreate "LinkedLibrary" ((fa "llName" (EFieldAccess (EVar "lib") "flName")) (fa "llDir" (EFieldAccess (EVar "lib") "flDir")) (fa "llManifest" (EFieldAccess (EVar "lib") "flManifest")) (fa "llLine" (EFieldAccess (EVar "lib") "flLine")))))
(DTypeSig false "nativeOnly" (TyFun (TyCon "LinkedLibrary") (TyCon "String")))
(DFunDef false "nativeOnly" ((PVar "lib")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "llLine")))) (ELit (LString ")"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "link_inputs") ((mem "linkedLibraries" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "EntryAnalysis" true) (mem "LinkedLibrary" true) (mem "linkedRemarks" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "Backend" true) (mem "profileBackend" false) (mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DTypeSig true "withLinkedLibraries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "EntryAnalysis") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis")))))))
(DFunDef false "withLinkedLibraries" ((PVar "stdlibDir") (PVar "target") (PVar "analysis")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedFor") (EVar "stdlibDir")) (EVar "target"))) (ELam ((PVar "linked")) (EApp (EVar "Ok") (ERecordUpdate (EVar "analysis") ((fa "eaLinked" (EVar "linked"))))))))
(DTypeSig true "noteLinked" (TyFun (TyCon "EntryAnalysis") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteLinked" ((PVar "analysis")) (EApp (EApp (EDictApp "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (ELit (LString "note: ")) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString ""))))))) (EApp (EVar "linkedRemarks") (EFieldAccess (EVar "analysis") "eaLinked"))))
(DTypeSig false "linkedFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "LinkedLibrary")))))))
(DFunDef false "linkedFor" ((PVar "stdlibDir") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedLibraries") (EVar "stdlibDir")) (EVar "target"))) (ELam ((PVar "libs")) (ELet false (PVar "linked") (EApp (EApp (EMethodRef "map") (EVar "asLinked")) (EVar "libs")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "Some" (PVar "profile")) ((GBool (EBinOp "/=" (EApp (EVar "profileBackend") (EVar "profile")) (EVar "BackendLlvm")))) (EBlock (DoLet false false PWild (EMatch (EVar "linked") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EVar "ePutStrLn") (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: judged for the profile `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "`, which links no C library; a native build of it is linked with "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "nativeOnly")) (EVar "linked"))))) (ELit (LString ", and this verdict does not cover that binary: ask with `--target native`")))))))) (DoExpr (EApp (EVar "Ok") (EListLit))))) (arm PWild () (EApp (EVar "Ok") (EVar "linked"))))))))
(DTypeSig false "asLinked" (TyFun (TyCon "ForeignLib") (TyCon "LinkedLibrary")))
(DFunDef false "asLinked" ((PVar "lib")) (ERecordCreate "LinkedLibrary" ((fa "llName" (EFieldAccess (EVar "lib") "flName")) (fa "llDir" (EFieldAccess (EVar "lib") "flDir")) (fa "llManifest" (EFieldAccess (EVar "lib") "flManifest")) (fa "llLine" (EFieldAccess (EVar "lib") "flLine")))))
(DTypeSig false "nativeOnly" (TyFun (TyCon "LinkedLibrary") (TyCon "String")))
(DFunDef false "nativeOnly" ((PVar "lib")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "llLine")))) (ELit (LString ")"))))
