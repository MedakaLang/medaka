# META
source_lines=44
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/linked_manifest.mdk — the C libraries a program's capability
-- manifest states: those a native build of it links (`link_libraries`).
--
-- `medaka manifest` and `check-policy` judge the project's own profile and
-- take no `--target`.  Under a profile of another backend the program is
-- linked with nothing, so the manifest names none, and a note says what
-- `build --target native` of the same file would link.
import driver.build_cmd.{linkedLibraries}
import driver.link_libraries.{ForeignLib(..)}
import tools.check_policy.{LinkedLibrary(..)}
import types.target_profile.{
  Backend(..), profileBackend, profileName, selectedProfile
}
import support.display_text.{displayText}
import support.util.{joinWith}

-- The libraries the manifest of the program at [target] states, read under
-- the profile the verb carries, or the fault of the program's packages.
export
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
              "note: judged for this project's profile `\{profileName profile}`, which links no C library; a native build of it (`medaka build --target native`) is linked with \{joinWith ", " (map nativeOnly linked)}, and this verdict does not cover that binary")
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
(DUse false (UseGroup ("driver" "build_cmd") ((mem "linkedLibraries" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "LinkedLibrary" true))))
(DUse false (UseGroup ("types" "target_profile") ((mem "Backend" true) (mem "profileBackend" false) (mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DTypeSig true "linkedFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "LinkedLibrary")))))))
(DFunDef false "linkedFor" ((PVar "stdlibDir") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedLibraries") (EVar "stdlibDir")) (EVar "target"))) (ELam ((PVar "libs")) (ELet false (PVar "linked") (EApp (EApp (EVar "map") (EVar "asLinked")) (EVar "libs")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "Some" (PVar "profile")) ((GBool (EBinOp "/=" (EApp (EVar "profileBackend") (EVar "profile")) (EVar "BackendLlvm")))) (EBlock (DoLet false false PWild (EMatch (EVar "linked") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EVar "ePutStrLn") (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: judged for this project's profile `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "`, which links no C library; a native build of it (`medaka build --target native`) is linked with "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "nativeOnly")) (EVar "linked"))))) (ELit (LString ", and this verdict does not cover that binary")))))))) (DoExpr (EApp (EVar "Ok") (EListLit))))) (arm PWild () (EApp (EVar "Ok") (EVar "linked"))))))))
(DTypeSig false "asLinked" (TyFun (TyCon "ForeignLib") (TyCon "LinkedLibrary")))
(DFunDef false "asLinked" ((PVar "lib")) (ERecordCreate "LinkedLibrary" ((fa "llName" (EFieldAccess (EVar "lib") "flName")) (fa "llDir" (EFieldAccess (EVar "lib") "flDir")) (fa "llManifest" (EFieldAccess (EVar "lib") "flManifest")) (fa "llLine" (EFieldAccess (EVar "lib") "flLine")))))
(DTypeSig false "nativeOnly" (TyFun (TyCon "LinkedLibrary") (TyCon "String")))
(DFunDef false "nativeOnly" ((PVar "lib")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "llLine")))) (ELit (LString ")"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "linkedLibraries" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "LinkedLibrary" true))))
(DUse false (UseGroup ("types" "target_profile") ((mem "Backend" true) (mem "profileBackend" false) (mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DTypeSig true "linkedFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "LinkedLibrary")))))))
(DFunDef false "linkedFor" ((PVar "stdlibDir") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedLibraries") (EVar "stdlibDir")) (EVar "target"))) (ELam ((PVar "libs")) (ELet false (PVar "linked") (EApp (EApp (EMethodRef "map") (EVar "asLinked")) (EVar "libs")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "Some" (PVar "profile")) ((GBool (EBinOp "/=" (EApp (EVar "profileBackend") (EVar "profile")) (EVar "BackendLlvm")))) (EBlock (DoLet false false PWild (EMatch (EVar "linked") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EVar "ePutStrLn") (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: judged for this project's profile `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "`, which links no C library; a native build of it (`medaka build --target native`) is linked with "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "nativeOnly")) (EVar "linked"))))) (ELit (LString ", and this verdict does not cover that binary")))))))) (DoExpr (EApp (EVar "Ok") (EListLit))))) (arm PWild () (EApp (EVar "Ok") (EVar "linked"))))))))
(DTypeSig false "asLinked" (TyFun (TyCon "ForeignLib") (TyCon "LinkedLibrary")))
(DFunDef false "asLinked" ((PVar "lib")) (ERecordCreate "LinkedLibrary" ((fa "llName" (EFieldAccess (EVar "lib") "flName")) (fa "llDir" (EFieldAccess (EVar "lib") "flDir")) (fa "llManifest" (EFieldAccess (EVar "lib") "flManifest")) (fa "llLine" (EFieldAccess (EVar "lib") "flLine")))))
(DTypeSig false "nativeOnly" (TyFun (TyCon "LinkedLibrary") (TyCon "String")))
(DFunDef false "nativeOnly" ((PVar "lib")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "llManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "llLine")))) (ELit (LString ")"))))
