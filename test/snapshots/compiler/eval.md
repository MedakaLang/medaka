# META
source_lines=370
stages=DESUGAR,MARK
# SOURCE
-- The evaluator's drivers.  Each builds the environment of a program's modules, runs
-- their initialisers in order and answers `main`, the captured output or the root
-- module's environment.

import eval.abort.{runtimePanic}
import eval.clauses.{SitedClause}
import eval.constructors.{
  ctorToTypeRef, installCtorFieldOrders, collectCtors, boolSeeds
}
import eval.dict_params.{installDispatchTables}
import eval.env.{
  indexedFrame, envFrameCells, ffiExternNamesRef, externDeclNamesOfDecls,
  cellResult, evalFileTagName, installFrameConsts, runtimeCellsOf, lookupBinding
}
import eval.externs.{externBindings, ioExternBindings}
import eval.impls.{declImplEntries, coalesceImpls, implMethodNames}
import eval.module_frames.{
  preludeShadowNames, globalFramesWith, moduleGlobalFrames, coreImportExports,
  CoreSurface, moduleCoreExports, moduleExports, importsMapFor, withSubjectFull,
  foreignCells, importFrameOf
}
import eval.output.{readOutput, resetOutput}
import eval.performed_log.{performedLog, markPerformed}
import eval.render.{ppValue}
import eval.top_groups.{
  groupInits, initScope, installGroups, funNamesOf, dropShadowed, groupsOf,
  oneModuleFacts
}
import eval.value.{Value(..), EvalEnv(..), EnvFrame(..), force}
import frontend.ast.{Decl, SiblingPair}
import frontend.visibility.{ExportView(..)}
import list.{partition}
import support.diag_codes.{DiagCode(..)}
import support.util.{preludeModuleId, contains, lookupAssoc}
import types.dispatch_keys.{MethodPositions, buildCtorToType}
import types.private_mangle.{mangleCtorCollisions}
import types.program_facts.{ProgramFacts, emptyFacts}

-- The file each module id was loaded from, set by the drivers that know it.  An
-- error at run time is reported in the file of the module it happened in, as the
-- resolver's errors are.  Read only while the environments are built.
export
modulePathMap : Ref (List (String, String))
modulePathMap = Ref []

-- The file of module [mid], or "" when no driver named one, which `runtimePanic`
-- reads as no file known.
moduleFileOf : String -> String
moduleFileOf mid = optionOr "" (lookupAssoc mid !modulePathMap)

-- The message of the "no `main`" abort, which each site raises through
-- runtimePanic (E-NO-MAIN).  A plain String constant, not a nullary
-- `= runtimePanic …` binding: an initialiser runs at startup, so an aborting
-- nullary would fire on every `medaka` invocation.
export
noMainMsg : String
noMainMsg = "no `main` in this file; add `main = ...`"

-- The pretty-printed value of [prog]'s `main`.  Untyped programs only: no
-- evidence, no dispositions, no binders.  A typed program uses `evalOneFacts`.
export
evalMain : List Decl -> String
evalMain prog =
  ppValue (runMain (evalOneFacts emptyFacts [] ("__main__", prog)))

-- The output of a flat program.  A prelude function the program defines again is left
-- out, for the two definitions would otherwise be clauses of one function.
export
evalOutputWithFacts : ProgramFacts -> List Decl -> List Decl -> String
evalOutputWithFacts facts preludeDecls userDecls =
  let prelude = dropShadowed (funNamesOf userDecls) preludeDecls
  evalOneOutputFacts facts [] ("__main__", prelude ++ userDecls)

runMain : List (String, Value e) -> <e> Value e
runMain binds = match lookupBinding "main" binds
  Some v => force v
  None => runtimePanic ENoMain noMainMsg

-- One module: its id, its declarations, its top-level clauses by name, its cells and
-- its environment.
--
-- A module's functions are its own, so two modules may use one name; constructors and
-- impl methods are shared by the whole program.  Modules arrive dependencies first,
-- and every one is installed before any value is initialised, so an initialiser sees
-- the impls of all of them.
data ModInfo v =
  ModInfo String (List Decl) (List (String, List SitedClause)) (List (String, Ref v)) (EvalEnv v)

-- The root module's names after the program is installed and initialised.
-- [extraExterns] are installed after `externBindings` and win over it; [facts] gives
-- the dispositions that select the inherited defaults and the evidence that answers
-- every method and dictionary site.  `cevalModules` (ir/core_ir_eval.mdk) is the same
-- driver over Core IR, and a fix to one belongs in the other.
evalModulesWith : ProgramFacts ->
  List (String, Value e) ->
  List Decl ->
  List (String, List Decl) ->
  <e> List (String, Value e)
evalModulesWith facts extraExterns preludeDecls modules =
  let (mods, _) =
    buildRootModuleStateWith facts extraExterns preludeDecls modules
  rootLocals mods

-- Each module's cells and environment, its imports read from the modules before it.
--
-- [globalFrame] (the frame every module shares) and [coreSurface] (what an import of
-- `core` binds) disagree on exactly the names `preludeShadowNames` moved into
-- [privateCells]: in the global frame such a name is the user's method dispatcher,
-- while `import core as C` and `import core.{n as p}` reach the prelude's function.
-- A module's bare occurrence reads the frames `moduleGlobalFrames` puts under its
-- imports.
buildModInfos : ProgramFacts ->
  EnvFrame (Value e) ->
  List (String, Ref (Value e)) ->
  EnvFrame (Value e) ->
  CoreSurface (Value e) ->
  List SiblingPair ->
  List (String, List Decl) ->
  List (ModInfo (Value e))
buildModInfos facts globalFrame privateCells runtimeFrame coreSurface sibling mods =
  let go fullsSoFar exportsSoFar pending = match pending
    [] => []
    (mid, decls) :: rest =>
      let grps = groupsOf decls
      -- A module's own constructors also stand in its local frame, ahead of the shared
      -- one, where the first of a name wins: `map` and `set` each declare a `Bin`, with
      -- five fields and with four.
      let modCtors = collectCtors decls
      let localCells =
        map (n => (n, Ref VUnit)) (map fst grps ++ map fst modCtors)
          ++ foreignCells mid decls
      -- Bound: [fullsSoFar] holds one entry per subject module of the graph (a module
      -- that has a test sibling), and the lookup inside importsMapFor runs only for a
      -- test sibling.
      -- lint-disable-next-line rule-list-as-set
      let importsByModule = importsMapFor sibling mid fullsSoFar exportsSoFar
      let coreExports = moduleCoreExports coreSurface localCells decls
      let imports = importFrameOf coreExports importsByModule decls
      -- The module's file, last but one in the frame list, so that only the lookup a
      -- call makes for it (`withCallFile`) reaches that far.
      let fileTagFrame =
        ScanFrame [(evalFileTagName, Ref (VString (moduleFileOf mid)))]
      let menv =
        EvalEnv
          facts
          ([indexedFrame localCells, indexedFrame imports]
            ++ moduleGlobalFrames privateCells globalFrame decls
            ++ [fileTagFrame, runtimeFrame])
      let exportsUnder =
        v =>
          moduleExports v coreExports exportsSoFar globalFrame localCells decls
      ModInfo mid decls grps localCells menv
        :: go
          (withSubjectFull sibling mid (exportsUnder FullView) fullsSoFar)
          ((mid, exportsUnder ExportedView) :: exportsSoFar)
          rest
  go [] [] mods

-- Each module's functions and constructors, installed into its cells.
installModGroups : List (ModInfo (Value e)) -> <e> Unit
installModGroups [] = ()
installModGroups ((ModInfo _ decls grps cells menv) :: rest) =
  installGroups menv cells grps
  let _ = match menv
    EvalEnv _ (localFrame :: _) =>
      installFrameConsts localFrame (collectCtors decls)
    _ => panic "module environment has no local frame"
  installModGroups rest

-- A module's impl methods and interface defaults, which close over its environment and
-- join the dispatchers all modules share.
modImplEntries : ProgramFacts ->
  List MethodPositions ->
  ModInfo (Value e) ->
  List (String, (Int, Value e))
modImplEntries facts disp (ModInfo _ decls _ _ menv) =
  flatMap (declImplEntries facts.pfDispositions menv disp) decls

-- Initialise the prelude's values, then each module's, in arrival order.
initProgramValues : ProgramFacts ->
  List (String, (Ref (Value e), Unit -> <e> Value e)) ->
  List (ModInfo (Value e)) ->
  <e> Unit
initProgramValues facts preludeInits mods =
  initScope facts True preludeModuleId preludeInits
  each
    ((ModInfo mid _ grps cells menv) =>
      initScope facts False mid (groupInits menv cells grps))
    mods

-- the root module is last in dependency order; its locals hold `main`
rootLocals : List (ModInfo (Value e)) -> <e> List (String, Value e)
rootLocals [] = []
rootLocals [ModInfo _ _ _ cells _] = map cellResult cells
rootLocals (_ :: rest) = rootLocals rest

-- `evalModulesWith`, answering every name the root module can read: its own, then its
-- imports', then the global ones.  A prop or test body is evaluated against these, and
-- it may name a prelude method such as `eq`.
export
evalModulesRootEnvFacts : ProgramFacts ->
  List (String, Value e) ->
  List Decl ->
  List (String, List Decl) ->
  <e> List (String, Value e)
evalModulesRootEnvFacts facts extraExterns preludeDecls modules =
  let (mods, globalCells) =
    buildRootModuleStateWith facts extraExterns preludeDecls modules
  rootFullEnv facts mods globalCells

-- `evalModulesRootEnvFacts` returning the root environment itself.
export
evalModulesRootEvalEnvFacts : ProgramFacts ->
  List (String, Value e) ->
  List Decl ->
  List (String, List Decl) ->
  <e> EvalEnv (Value e)
evalModulesRootEvalEnvFacts facts extraExterns preludeDecls modules =
  let (mods, globalCells) =
    buildRootModuleStateWith facts extraExterns preludeDecls modules
  rootFullEvalEnv facts mods globalCells

-- Every module installed and initialised over [facts].
buildRootModuleStateWith : ProgramFacts ->
  List (String, Value e) ->
  List Decl ->
  List (String, List Decl) ->
  <e> (List (ModInfo (Value e)), List (String, Ref (Value e)))
buildRootModuleStateWith facts extraExterns preludeDecls0 modules0 =
  -- Two modules may declare constructors of one name, and `ctorToTypeRef` has one entry
  -- for a name: an entry they shared would give one type's values the other's impls.
  -- So such constructors are renamed first.  Renaming twice changes nothing, which
  -- tools/test_trees.mdk relies on.
  let (preludeDecls, modules) =
    mangleCtorCollisions facts.pfSibling preludeDecls0 modules0
  let externs = externBindings () ++ extraExterns
  let moduleDecls = flatMap snd modules
  let allDecls = preludeDecls ++ moduleDecls
  let dispositions = facts.pfDispositions
  ctorToTypeRef := buildCtorToType allDecls
  installCtorFieldOrders allDecls
  ffiExternNamesRef := externDeclNamesOfDecls allDecls
  let disp = installDispatchTables dispositions allDecls
  let ctors = collectCtors allDecls
  let preludeGroups = groupsOf preludeDecls
  let shadowNames = preludeShadowNames moduleDecls
  let (preludePrivate, preludeShared) =
    partition (g => contains (fst g) shadowNames) preludeGroups
  let globalNames =
    map fst boolSeeds
      ++ map fst externs
      ++ map fst ctors
      ++ implMethodNames allDecls
      ++ map fst preludeShared
  let globalCells = map (n => (n, Ref VUnit)) globalNames
  let globalFrame = indexedFrame globalCells
  let runtimeFrame = indexedFrame (runtimeCellsOf externs)
  let privateCells = map (fst >> (n => (n, Ref VUnit))) preludePrivate
  let globalEnv =
    EvalEnv facts (globalFramesWith privateCells globalFrame ++ [runtimeFrame])
  let mods =
    buildModInfos
      facts
      globalFrame
      privateCells
      runtimeFrame
      (coreImportExports privateCells globalCells preludeDecls)
      facts.pfSibling
      modules
  let implEntries =
    flatMap (declImplEntries dispositions globalEnv disp) preludeDecls
      ++ flatMap (modImplEntries facts disp) mods
  installFrameConsts globalFrame boolSeeds
  installFrameConsts globalFrame externs
  installFrameConsts globalFrame ctors
  installFrameConsts globalFrame (coalesceImpls implEntries)
  installGroups globalEnv globalCells preludeShared
  installGroups globalEnv privateCells preludePrivate
  installModGroups mods
  initProgramValues
    facts
    (groupInits globalEnv globalCells preludeShared
      ++ groupInits globalEnv privateCells preludePrivate)
    mods
  (mods, globalCells)

-- The root environment's names in the order a lookup reads them.
rootFullEnv : ProgramFacts ->
  List (ModInfo (Value e)) ->
  List (String, Ref (Value e)) ->
  <e> List (String, Value e)
rootFullEnv facts mods globalCells =
  flattenEnv (rootFullEvalEnv facts mods globalCells)

rootFullEvalEnv : ProgramFacts ->
  List (ModInfo (Value e)) ->
  List (String, Ref (Value e)) ->
  EvalEnv (Value e)
rootFullEvalEnv facts xs0 globalCells = go xs0
  where
    go [] = EvalEnv facts [ScanFrame globalCells]
    go [ModInfo _ _ _ _ menv] = menv
    go (_ :: rest) = go rest

flattenEnv : EvalEnv (Value e) -> <e> List (String, Value e)
flattenEnv env = flatMap (map cellResult) (envFrameCells env)

export
evalModulesOutputFacts : ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  String
evalModulesOutputFacts facts preludeDecls modules =
  resetOutput ()
  let binds = evalModulesWith facts [] preludeDecls modules
  let _ = runMain binds
  readOutput ()

-- `medaka run --engine eval`'s driver: `evalModulesOutputFacts` with the externs that
-- reach the host.  `IO` stands for every host label the target grants.
export
evalModulesOutputRunFacts : ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  <IO> String
evalModulesOutputRunFacts facts preludeDecls modules =
  resetOutput ()
  -- Only `medaka run` reaches this function, and only it may write the captured output
  -- to the host when a program aborts.
  enableRunStdoutFlush ()
  performedLog := optionOr "" (getEnv "MEDAKA_PERFORMED_LOG")
  markPerformed "begin"
  let binds = evalModulesWith facts (ioExternBindings ()) preludeDecls modules
  let _ = runMain binds
  let output = readOutput ()
  -- The caller prints [output] after the program has ended, so the program's
  -- write to stdout is logged here.
  markPerformed (if output == "" then "end" else "call\tputStr\nend")
  -- The text is the caller's from here. Left in the runtime's list as well, it would
  -- be written twice by a signal that ends the process while the caller prints it.
  resetOutput ()
  output

-- The three functions below run one program as the only module of its graph: the
-- prelude is global and the program's functions are the module's own.
export
evalOneFacts : ProgramFacts ->
  List Decl ->
  (String, List Decl) ->
  <e> List (String, Value e)
evalOneFacts facts preludeDecls (rootId, prog) =
  let rootFacts = oneModuleFacts facts preludeDecls rootId
  evalModulesWith rootFacts [] preludeDecls [(rootId, prog)]

export
evalOneOutputFacts : ProgramFacts -> List Decl -> (String, List Decl) -> String
evalOneOutputFacts facts preludeDecls (rootId, prog) =
  let rootFacts = oneModuleFacts facts preludeDecls rootId
  evalModulesOutputFacts rootFacts preludeDecls [(rootId, prog)]

-- [extraExterns] as `evalModulesWith` takes them: the REPL passes `testCapableExterns`.
export
evalOneRootEnvFacts : ProgramFacts ->
  List (String, Value e) ->
  List Decl ->
  (String, List Decl) ->
  <e> List (String, Value e)
evalOneRootEnvFacts facts extraExterns preludeDecls (rootId, prog) =
  let rootFacts = oneModuleFacts facts preludeDecls rootId
  evalModulesRootEnvFacts rootFacts extraExterns preludeDecls [(rootId, prog)]
# DESUGAR
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "clauses") ((mem "SitedClause" false))))
(DUse false (UseGroup ("eval" "constructors") ((mem "ctorToTypeRef" false) (mem "installCtorFieldOrders" false) (mem "collectCtors" false) (mem "boolSeeds" false))))
(DUse false (UseGroup ("eval" "dict_params") ((mem "installDispatchTables" false))))
(DUse false (UseGroup ("eval" "env") ((mem "indexedFrame" false) (mem "envFrameCells" false) (mem "ffiExternNamesRef" false) (mem "externDeclNamesOfDecls" false) (mem "cellResult" false) (mem "evalFileTagName" false) (mem "installFrameConsts" false) (mem "runtimeCellsOf" false) (mem "lookupBinding" false))))
(DUse false (UseGroup ("eval" "externs") ((mem "externBindings" false) (mem "ioExternBindings" false))))
(DUse false (UseGroup ("eval" "impls") ((mem "declImplEntries" false) (mem "coalesceImpls" false) (mem "implMethodNames" false))))
(DUse false (UseGroup ("eval" "module_frames") ((mem "preludeShadowNames" false) (mem "globalFramesWith" false) (mem "moduleGlobalFrames" false) (mem "coreImportExports" false) (mem "CoreSurface" false) (mem "moduleCoreExports" false) (mem "moduleExports" false) (mem "importsMapFor" false) (mem "withSubjectFull" false) (mem "foreignCells" false) (mem "importFrameOf" false))))
(DUse false (UseGroup ("eval" "output") ((mem "readOutput" false) (mem "resetOutput" false))))
(DUse false (UseGroup ("eval" "performed_log") ((mem "performedLog" false) (mem "markPerformed" false))))
(DUse false (UseGroup ("eval" "render") ((mem "ppValue" false))))
(DUse false (UseGroup ("eval" "top_groups") ((mem "groupInits" false) (mem "initScope" false) (mem "installGroups" false) (mem "funNamesOf" false) (mem "dropShadowed" false) (mem "groupsOf" false) (mem "oneModuleFacts" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" true) (mem "EnvFrame" true) (mem "force" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "SiblingPair" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false) (mem "contains" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "MethodPositions" false) (mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisions" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false) (mem "emptyFacts" false))))
(DTypeSig true "modulePathMap" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "modulePathMap" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "moduleFileOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleFileOf" ((PVar "mid")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EUnOp "!" (EVar "modulePathMap")))))
(DTypeSig true "noMainMsg" (TyCon "String"))
(DFunDef false "noMainMsg" () (ELit (LString "no `main` in this file; add `main = ...`")))
(DTypeSig true "evalMain" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "evalMain" ((PVar "prog")) (EApp (EVar "ppValue") (EApp (EVar "runMain") (EApp (EApp (EApp (EVar "evalOneFacts") (EVar "emptyFacts")) (EListLit)) (ETuple (ELit (LString "__main__")) (EVar "prog"))))))
(DTypeSig true "evalOutputWithFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "evalOutputWithFacts" ((PVar "facts") (PVar "preludeDecls") (PVar "userDecls")) (EBlock (DoLet false false (PVar "prelude") (EApp (EApp (EVar "dropShadowed") (EApp (EVar "funNamesOf") (EVar "userDecls"))) (EVar "preludeDecls"))) (DoExpr (EApp (EApp (EApp (EVar "evalOneOutputFacts") (EVar "facts")) (EListLit)) (ETuple (ELit (LString "__main__")) (EBinOp "++" (EVar "prelude") (EVar "userDecls")))))))
(DTypeSig false "runMain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "runMain" ((PVar "binds")) (EMatch (EApp (EApp (EVar "lookupBinding") (ELit (LString "main"))) (EVar "binds")) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "force") (EVar "v"))) (arm (PCon "None") () (EApp (EApp (EVar "runtimePanic") (EVar "ENoMain")) (EVar "noMainMsg")))))
(DData Private "ModInfo" ("v") ((variant "ModInfo" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))) (TyApp (TyCon "EvalEnv") (TyVar "v"))))) ())
(DTypeSig false "evalModulesWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "evalModulesWith" ((PVar "facts") (PVar "extraExterns") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "mods") PWild) (EApp (EApp (EApp (EApp (EVar "buildRootModuleStateWith") (EVar "facts")) (EVar "extraExterns")) (EVar "preludeDecls")) (EVar "modules"))) (DoExpr (EApp (EVar "rootLocals") (EVar "mods")))))
(DTypeSig false "buildModInfos" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "CoreSurface") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "buildModInfos" ((PVar "facts") (PVar "globalFrame") (PVar "privateCells") (PVar "runtimeFrame") (PVar "coreSurface") (PVar "sibling") (PVar "mods")) (EBlock (DoLet false true (PVar "go") (ELam ((PVar "fullsSoFar")) (ELam ((PVar "exportsSoFar")) (ELam ((PVar "pending")) (EMatch (EVar "pending") (arm (PList) () (EListLit)) (arm (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) () (EBlock (DoLet false false (PVar "grps") (EApp (EVar "groupsOf") (EVar "decls"))) (DoLet false false (PVar "modCtors") (EApp (EVar "collectCtors") (EVar "decls"))) (DoLet false false (PVar "localCells") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit"))))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "grps")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "modCtors")))) (EApp (EApp (EVar "foreignCells") (EVar "mid")) (EVar "decls")))) (DoLet false false (PVar "importsByModule") (EApp (EApp (EApp (EApp (EVar "importsMapFor") (EVar "sibling")) (EVar "mid")) (EVar "fullsSoFar")) (EVar "exportsSoFar"))) (DoLet false false (PVar "coreExports") (EApp (EApp (EApp (EVar "moduleCoreExports") (EVar "coreSurface")) (EVar "localCells")) (EVar "decls"))) (DoLet false false (PVar "imports") (EApp (EApp (EApp (EVar "importFrameOf") (EVar "coreExports")) (EVar "importsByModule")) (EVar "decls"))) (DoLet false false (PVar "fileTagFrame") (EApp (EVar "ScanFrame") (EListLit (ETuple (EVar "evalFileTagName") (EApp (EVar "Ref") (EApp (EVar "VString") (EApp (EVar "moduleFileOf") (EVar "mid")))))))) (DoLet false false (PVar "menv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "indexedFrame") (EVar "localCells")) (EApp (EVar "indexedFrame") (EVar "imports"))) (EApp (EApp (EApp (EVar "moduleGlobalFrames") (EVar "privateCells")) (EVar "globalFrame")) (EVar "decls"))) (EListLit (EVar "fileTagFrame") (EVar "runtimeFrame"))))) (DoLet false false (PVar "exportsUnder") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "moduleExports") (EVar "v")) (EVar "coreExports")) (EVar "exportsSoFar")) (EVar "globalFrame")) (EVar "localCells")) (EVar "decls")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "ModInfo") (EVar "mid")) (EVar "decls")) (EVar "grps")) (EVar "localCells")) (EVar "menv")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "withSubjectFull") (EVar "sibling")) (EVar "mid")) (EApp (EVar "exportsUnder") (EVar "FullView"))) (EVar "fullsSoFar"))) (EBinOp "::" (ETuple (EVar "mid") (EApp (EVar "exportsUnder") (EVar "ExportedView"))) (EVar "exportsSoFar"))) (EVar "rest"))))))))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EListLit)) (EListLit)) (EVar "mods")))))
(DTypeSig false "installModGroups" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "installModGroups" ((PList)) (ELit LUnit))
(DFunDef false "installModGroups" ((PCons (PCon "ModInfo" PWild (PVar "decls") (PVar "grps") (PVar "cells") (PVar "menv")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "installGroups") (EVar "menv")) (EVar "cells")) (EVar "grps"))) (DoLet false false PWild (EMatch (EVar "menv") (arm (PCon "EvalEnv" PWild (PCons (PVar "localFrame") PWild)) () (EApp (EApp (EVar "installFrameConsts") (EVar "localFrame")) (EApp (EVar "collectCtors") (EVar "decls")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "module environment has no local frame")))))) (DoExpr (EApp (EVar "installModGroups") (EVar "rest")))))
(DTypeSig false "modImplEntries" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyFun (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "modImplEntries" ((PVar "facts") (PVar "disp") (PCon "ModInfo" PWild (PVar "decls") PWild PWild (PVar "menv"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "declImplEntries") (EFieldAccess (EVar "facts") "pfDispositions")) (EVar "menv")) (EVar "disp"))) (EVar "decls")))
(DTypeSig false "initProgramValues" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "initProgramValues" ((PVar "facts") (PVar "preludeInits") (PVar "mods")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "initScope") (EVar "facts")) (EVar "True")) (EVar "preludeModuleId")) (EVar "preludeInits"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "ModInfo" (PVar "mid") PWild (PVar "grps") (PVar "cells") (PVar "menv"))) (EApp (EApp (EApp (EApp (EVar "initScope") (EVar "facts")) (EVar "False")) (EVar "mid")) (EApp (EApp (EApp (EVar "groupInits") (EVar "menv")) (EVar "cells")) (EVar "grps"))))) (EVar "mods")))))
(DTypeSig false "rootLocals" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "rootLocals" ((PList)) (EListLit))
(DFunDef false "rootLocals" ((PList (PCon "ModInfo" PWild PWild PWild (PVar "cells") PWild))) (EApp (EApp (EVar "map") (EVar "cellResult")) (EVar "cells")))
(DFunDef false "rootLocals" ((PCons PWild (PVar "rest"))) (EApp (EVar "rootLocals") (EVar "rest")))
(DTypeSig true "evalModulesRootEnvFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "evalModulesRootEnvFacts" ((PVar "facts") (PVar "extraExterns") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "mods") (PVar "globalCells")) (EApp (EApp (EApp (EApp (EVar "buildRootModuleStateWith") (EVar "facts")) (EVar "extraExterns")) (EVar "preludeDecls")) (EVar "modules"))) (DoExpr (EApp (EApp (EApp (EVar "rootFullEnv") (EVar "facts")) (EVar "mods")) (EVar "globalCells")))))
(DTypeSig true "evalModulesRootEvalEnvFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "evalModulesRootEvalEnvFacts" ((PVar "facts") (PVar "extraExterns") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "mods") (PVar "globalCells")) (EApp (EApp (EApp (EApp (EVar "buildRootModuleStateWith") (EVar "facts")) (EVar "extraExterns")) (EVar "preludeDecls")) (EVar "modules"))) (DoExpr (EApp (EApp (EApp (EVar "rootFullEvalEnv") (EVar "facts")) (EVar "mods")) (EVar "globalCells")))))
(DTypeSig false "buildRootModuleStateWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "buildRootModuleStateWith" ((PVar "facts") (PVar "extraExterns") (PVar "preludeDecls0") (PVar "modules0")) (EBlock (DoLet false false (PTuple (PVar "preludeDecls") (PVar "modules")) (EApp (EApp (EApp (EVar "mangleCtorCollisions") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "preludeDecls0")) (EVar "modules0"))) (DoLet false false (PVar "externs") (EBinOp "++" (EApp (EVar "externBindings") (ELit LUnit)) (EVar "extraExterns"))) (DoLet false false (PVar "moduleDecls") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modules"))) (DoLet false false (PVar "allDecls") (EBinOp "++" (EVar "preludeDecls") (EVar "moduleDecls"))) (DoLet false false (PVar "dispositions") (EFieldAccess (EVar "facts") "pfDispositions")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctorToTypeRef")) (EApp (EVar "buildCtorToType") (EVar "allDecls")))) (DoExpr (EApp (EVar "installCtorFieldOrders") (EVar "allDecls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ffiExternNamesRef")) (EApp (EVar "externDeclNamesOfDecls") (EVar "allDecls")))) (DoLet false false (PVar "disp") (EApp (EApp (EVar "installDispatchTables") (EVar "dispositions")) (EVar "allDecls"))) (DoLet false false (PVar "ctors") (EApp (EVar "collectCtors") (EVar "allDecls"))) (DoLet false false (PVar "preludeGroups") (EApp (EVar "groupsOf") (EVar "preludeDecls"))) (DoLet false false (PVar "shadowNames") (EApp (EVar "preludeShadowNames") (EVar "moduleDecls"))) (DoLet false false (PTuple (PVar "preludePrivate") (PVar "preludeShared")) (EApp (EApp (EVar "partition") (ELam ((PVar "g")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "g"))) (EVar "shadowNames")))) (EVar "preludeGroups"))) (DoLet false false (PVar "globalNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "boolSeeds")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "externs"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ctors"))) (EApp (EVar "implMethodNames") (EVar "allDecls"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "preludeShared")))) (DoLet false false (PVar "globalCells") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit"))))) (EVar "globalNames"))) (DoLet false false (PVar "globalFrame") (EApp (EVar "indexedFrame") (EVar "globalCells"))) (DoLet false false (PVar "runtimeFrame") (EApp (EVar "indexedFrame") (EApp (EVar "runtimeCellsOf") (EVar "externs")))) (DoLet false false (PVar "privateCells") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "fst") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit")))))) (EVar "preludePrivate"))) (DoLet false false (PVar "globalEnv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "++" (EApp (EApp (EVar "globalFramesWith") (EVar "privateCells")) (EVar "globalFrame")) (EListLit (EVar "runtimeFrame"))))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildModInfos") (EVar "facts")) (EVar "globalFrame")) (EVar "privateCells")) (EVar "runtimeFrame")) (EApp (EApp (EApp (EVar "coreImportExports") (EVar "privateCells")) (EVar "globalCells")) (EVar "preludeDecls"))) (EFieldAccess (EVar "facts") "pfSibling")) (EVar "modules"))) (DoLet false false (PVar "implEntries") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "declImplEntries") (EVar "dispositions")) (EVar "globalEnv")) (EVar "disp"))) (EVar "preludeDecls")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "modImplEntries") (EVar "facts")) (EVar "disp"))) (EVar "mods")))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "boolSeeds"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "externs"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "ctors"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EApp (EVar "coalesceImpls") (EVar "implEntries")))) (DoExpr (EApp (EApp (EApp (EVar "installGroups") (EVar "globalEnv")) (EVar "globalCells")) (EVar "preludeShared"))) (DoExpr (EApp (EApp (EApp (EVar "installGroups") (EVar "globalEnv")) (EVar "privateCells")) (EVar "preludePrivate"))) (DoExpr (EApp (EVar "installModGroups") (EVar "mods"))) (DoExpr (EApp (EApp (EApp (EVar "initProgramValues") (EVar "facts")) (EBinOp "++" (EApp (EApp (EApp (EVar "groupInits") (EVar "globalEnv")) (EVar "globalCells")) (EVar "preludeShared")) (EApp (EApp (EApp (EVar "groupInits") (EVar "globalEnv")) (EVar "privateCells")) (EVar "preludePrivate")))) (EVar "mods"))) (DoExpr (ETuple (EVar "mods") (EVar "globalCells")))))
(DTypeSig false "rootFullEnv" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "rootFullEnv" ((PVar "facts") (PVar "mods") (PVar "globalCells")) (EApp (EVar "flattenEnv") (EApp (EApp (EApp (EVar "rootFullEvalEnv") (EVar "facts")) (EVar "mods")) (EVar "globalCells"))))
(DTypeSig false "rootFullEvalEnv" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "rootFullEvalEnv" ((PVar "facts") (PVar "xs0") (PVar "globalCells")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EListLit (EApp (EVar "ScanFrame") (EVar "globalCells"))))) (clause ((PList (PCon "ModInfo" PWild PWild PWild PWild (PVar "menv")))) (EVar "menv")) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "flattenEnv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "flattenEnv" ((PVar "env")) (EApp (EApp (EVar "flatMap") (EApp (EVar "map") (EVar "cellResult"))) (EApp (EVar "envFrameCells") (EVar "env"))))
(DTypeSig true "evalModulesOutputFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))))
(DFunDef false "evalModulesOutputFacts" ((PVar "facts") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "binds") (EApp (EApp (EApp (EApp (EVar "evalModulesWith") (EVar "facts")) (EListLit)) (EVar "preludeDecls")) (EVar "modules"))) (DoLet false false PWild (EApp (EVar "runMain") (EVar "binds"))) (DoExpr (EApp (EVar "readOutput") (ELit LUnit)))))
(DTypeSig true "evalModulesOutputRunFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "evalModulesOutputRunFacts" ((PVar "facts") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoExpr (EApp (EVar "enableRunStdoutFlush") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "performedLog")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_PERFORMED_LOG")))))) (DoExpr (EApp (EVar "markPerformed") (ELit (LString "begin")))) (DoLet false false (PVar "binds") (EApp (EApp (EApp (EApp (EVar "evalModulesWith") (EVar "facts")) (EApp (EVar "ioExternBindings") (ELit LUnit))) (EVar "preludeDecls")) (EVar "modules"))) (DoLet false false PWild (EApp (EVar "runMain") (EVar "binds"))) (DoLet false false (PVar "output") (EApp (EVar "readOutput") (ELit LUnit))) (DoExpr (EApp (EVar "markPerformed") (EIf (EBinOp "==" (EVar "output") (ELit (LString ""))) (ELit (LString "end")) (ELit (LString "call\tputStr\nend"))))) (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoExpr (EVar "output"))))
(DTypeSig true "evalOneFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "evalOneFacts" ((PVar "facts") (PVar "preludeDecls") (PTuple (PVar "rootId") (PVar "prog"))) (EBlock (DoLet false false (PVar "rootFacts") (EApp (EApp (EApp (EVar "oneModuleFacts") (EVar "facts")) (EVar "preludeDecls")) (EVar "rootId"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "evalModulesWith") (EVar "rootFacts")) (EListLit)) (EVar "preludeDecls")) (EListLit (ETuple (EVar "rootId") (EVar "prog")))))))
(DTypeSig true "evalOneOutputFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyCon "String")))))
(DFunDef false "evalOneOutputFacts" ((PVar "facts") (PVar "preludeDecls") (PTuple (PVar "rootId") (PVar "prog"))) (EBlock (DoLet false false (PVar "rootFacts") (EApp (EApp (EApp (EVar "oneModuleFacts") (EVar "facts")) (EVar "preludeDecls")) (EVar "rootId"))) (DoExpr (EApp (EApp (EApp (EVar "evalModulesOutputFacts") (EVar "rootFacts")) (EVar "preludeDecls")) (EListLit (ETuple (EVar "rootId") (EVar "prog")))))))
(DTypeSig true "evalOneRootEnvFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "evalOneRootEnvFacts" ((PVar "facts") (PVar "extraExterns") (PVar "preludeDecls") (PTuple (PVar "rootId") (PVar "prog"))) (EBlock (DoLet false false (PVar "rootFacts") (EApp (EApp (EApp (EVar "oneModuleFacts") (EVar "facts")) (EVar "preludeDecls")) (EVar "rootId"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EVar "rootFacts")) (EVar "extraExterns")) (EVar "preludeDecls")) (EListLit (ETuple (EVar "rootId") (EVar "prog")))))))
# MARK
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "clauses") ((mem "SitedClause" false))))
(DUse false (UseGroup ("eval" "constructors") ((mem "ctorToTypeRef" false) (mem "installCtorFieldOrders" false) (mem "collectCtors" false) (mem "boolSeeds" false))))
(DUse false (UseGroup ("eval" "dict_params") ((mem "installDispatchTables" false))))
(DUse false (UseGroup ("eval" "env") ((mem "indexedFrame" false) (mem "envFrameCells" false) (mem "ffiExternNamesRef" false) (mem "externDeclNamesOfDecls" false) (mem "cellResult" false) (mem "evalFileTagName" false) (mem "installFrameConsts" false) (mem "runtimeCellsOf" false) (mem "lookupBinding" false))))
(DUse false (UseGroup ("eval" "externs") ((mem "externBindings" false) (mem "ioExternBindings" false))))
(DUse false (UseGroup ("eval" "impls") ((mem "declImplEntries" false) (mem "coalesceImpls" false) (mem "implMethodNames" false))))
(DUse false (UseGroup ("eval" "module_frames") ((mem "preludeShadowNames" false) (mem "globalFramesWith" false) (mem "moduleGlobalFrames" false) (mem "coreImportExports" false) (mem "CoreSurface" false) (mem "moduleCoreExports" false) (mem "moduleExports" false) (mem "importsMapFor" false) (mem "withSubjectFull" false) (mem "foreignCells" false) (mem "importFrameOf" false))))
(DUse false (UseGroup ("eval" "output") ((mem "readOutput" false) (mem "resetOutput" false))))
(DUse false (UseGroup ("eval" "performed_log") ((mem "performedLog" false) (mem "markPerformed" false))))
(DUse false (UseGroup ("eval" "render") ((mem "ppValue" false))))
(DUse false (UseGroup ("eval" "top_groups") ((mem "groupInits" false) (mem "initScope" false) (mem "installGroups" false) (mem "funNamesOf" false) (mem "dropShadowed" false) (mem "groupsOf" false) (mem "oneModuleFacts" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" true) (mem "EnvFrame" true) (mem "force" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "SiblingPair" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false) (mem "contains" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "MethodPositions" false) (mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisions" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false) (mem "emptyFacts" false))))
(DTypeSig true "modulePathMap" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "modulePathMap" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "moduleFileOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleFileOf" ((PVar "mid")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EUnOp "!" (EVar "modulePathMap")))))
(DTypeSig true "noMainMsg" (TyCon "String"))
(DFunDef false "noMainMsg" () (ELit (LString "no `main` in this file; add `main = ...`")))
(DTypeSig true "evalMain" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "evalMain" ((PVar "prog")) (EApp (EVar "ppValue") (EApp (EVar "runMain") (EApp (EApp (EApp (EVar "evalOneFacts") (EVar "emptyFacts")) (EListLit)) (ETuple (ELit (LString "__main__")) (EVar "prog"))))))
(DTypeSig true "evalOutputWithFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "evalOutputWithFacts" ((PVar "facts") (PVar "preludeDecls") (PVar "userDecls")) (EBlock (DoLet false false (PVar "prelude") (EApp (EApp (EVar "dropShadowed") (EApp (EVar "funNamesOf") (EVar "userDecls"))) (EVar "preludeDecls"))) (DoExpr (EApp (EApp (EApp (EVar "evalOneOutputFacts") (EVar "facts")) (EListLit)) (ETuple (ELit (LString "__main__")) (EBinOp "++" (EVar "prelude") (EVar "userDecls")))))))
(DTypeSig false "runMain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "runMain" ((PVar "binds")) (EMatch (EApp (EApp (EVar "lookupBinding") (ELit (LString "main"))) (EVar "binds")) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "force") (EVar "v"))) (arm (PCon "None") () (EApp (EApp (EVar "runtimePanic") (EVar "ENoMain")) (EVar "noMainMsg")))))
(DData Private "ModInfo" ("v") ((variant "ModInfo" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "SitedClause")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))) (TyApp (TyCon "EvalEnv") (TyVar "v"))))) ())
(DTypeSig false "evalModulesWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "evalModulesWith" ((PVar "facts") (PVar "extraExterns") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "mods") PWild) (EApp (EApp (EApp (EApp (EVar "buildRootModuleStateWith") (EVar "facts")) (EVar "extraExterns")) (EVar "preludeDecls")) (EVar "modules"))) (DoExpr (EApp (EVar "rootLocals") (EVar "mods")))))
(DTypeSig false "buildModInfos" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "CoreSurface") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "buildModInfos" ((PVar "facts") (PVar "globalFrame") (PVar "privateCells") (PVar "runtimeFrame") (PVar "coreSurface") (PVar "sibling") (PVar "mods")) (EBlock (DoLet false true (PVar "go") (ELam ((PVar "fullsSoFar")) (ELam ((PVar "exportsSoFar")) (ELam ((PVar "pending")) (EMatch (EVar "pending") (arm (PList) () (EListLit)) (arm (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) () (EBlock (DoLet false false (PVar "grps") (EApp (EVar "groupsOf") (EVar "decls"))) (DoLet false false (PVar "modCtors") (EApp (EVar "collectCtors") (EVar "decls"))) (DoLet false false (PVar "localCells") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit"))))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "grps")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "modCtors")))) (EApp (EApp (EVar "foreignCells") (EVar "mid")) (EVar "decls")))) (DoLet false false (PVar "importsByModule") (EApp (EApp (EApp (EApp (EVar "importsMapFor") (EVar "sibling")) (EVar "mid")) (EVar "fullsSoFar")) (EVar "exportsSoFar"))) (DoLet false false (PVar "coreExports") (EApp (EApp (EApp (EVar "moduleCoreExports") (EVar "coreSurface")) (EVar "localCells")) (EVar "decls"))) (DoLet false false (PVar "imports") (EApp (EApp (EApp (EVar "importFrameOf") (EVar "coreExports")) (EVar "importsByModule")) (EVar "decls"))) (DoLet false false (PVar "fileTagFrame") (EApp (EVar "ScanFrame") (EListLit (ETuple (EVar "evalFileTagName") (EApp (EVar "Ref") (EApp (EVar "VString") (EApp (EVar "moduleFileOf") (EVar "mid")))))))) (DoLet false false (PVar "menv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "indexedFrame") (EVar "localCells")) (EApp (EVar "indexedFrame") (EVar "imports"))) (EApp (EApp (EApp (EVar "moduleGlobalFrames") (EVar "privateCells")) (EVar "globalFrame")) (EVar "decls"))) (EListLit (EVar "fileTagFrame") (EVar "runtimeFrame"))))) (DoLet false false (PVar "exportsUnder") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "moduleExports") (EVar "v")) (EVar "coreExports")) (EVar "exportsSoFar")) (EVar "globalFrame")) (EVar "localCells")) (EVar "decls")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "ModInfo") (EVar "mid")) (EVar "decls")) (EVar "grps")) (EVar "localCells")) (EVar "menv")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "withSubjectFull") (EVar "sibling")) (EVar "mid")) (EApp (EVar "exportsUnder") (EVar "FullView"))) (EVar "fullsSoFar"))) (EBinOp "::" (ETuple (EVar "mid") (EApp (EVar "exportsUnder") (EVar "ExportedView"))) (EVar "exportsSoFar"))) (EVar "rest"))))))))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EListLit)) (EListLit)) (EVar "mods")))))
(DTypeSig false "installModGroups" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "installModGroups" ((PList)) (ELit LUnit))
(DFunDef false "installModGroups" ((PCons (PCon "ModInfo" PWild (PVar "decls") (PVar "grps") (PVar "cells") (PVar "menv")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "installGroups") (EVar "menv")) (EVar "cells")) (EVar "grps"))) (DoLet false false PWild (EMatch (EVar "menv") (arm (PCon "EvalEnv" PWild (PCons (PVar "localFrame") PWild)) () (EApp (EApp (EVar "installFrameConsts") (EVar "localFrame")) (EApp (EVar "collectCtors") (EVar "decls")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "module environment has no local frame")))))) (DoExpr (EApp (EVar "installModGroups") (EVar "rest")))))
(DTypeSig false "modImplEntries" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyFun (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "modImplEntries" ((PVar "facts") (PVar "disp") (PCon "ModInfo" PWild (PVar "decls") PWild PWild (PVar "menv"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "declImplEntries") (EFieldAccess (EVar "facts") "pfDispositions")) (EVar "menv")) (EVar "disp"))) (EVar "decls")))
(DTypeSig false "initProgramValues" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "initProgramValues" ((PVar "facts") (PVar "preludeInits") (PVar "mods")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "initScope") (EVar "facts")) (EVar "True")) (EVar "preludeModuleId")) (EVar "preludeInits"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "ModInfo" (PVar "mid") PWild (PVar "grps") (PVar "cells") (PVar "menv"))) (EApp (EApp (EApp (EApp (EVar "initScope") (EVar "facts")) (EVar "False")) (EVar "mid")) (EApp (EApp (EApp (EVar "groupInits") (EVar "menv")) (EVar "cells")) (EVar "grps"))))) (EVar "mods")))))
(DTypeSig false "rootLocals" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "rootLocals" ((PList)) (EListLit))
(DFunDef false "rootLocals" ((PList (PCon "ModInfo" PWild PWild PWild (PVar "cells") PWild))) (EApp (EApp (EMethodRef "map") (EVar "cellResult")) (EVar "cells")))
(DFunDef false "rootLocals" ((PCons PWild (PVar "rest"))) (EApp (EVar "rootLocals") (EVar "rest")))
(DTypeSig true "evalModulesRootEnvFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "evalModulesRootEnvFacts" ((PVar "facts") (PVar "extraExterns") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "mods") (PVar "globalCells")) (EApp (EApp (EApp (EApp (EVar "buildRootModuleStateWith") (EVar "facts")) (EVar "extraExterns")) (EVar "preludeDecls")) (EVar "modules"))) (DoExpr (EApp (EApp (EApp (EVar "rootFullEnv") (EVar "facts")) (EVar "mods")) (EVar "globalCells")))))
(DTypeSig true "evalModulesRootEvalEnvFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "evalModulesRootEvalEnvFacts" ((PVar "facts") (PVar "extraExterns") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "mods") (PVar "globalCells")) (EApp (EApp (EApp (EApp (EVar "buildRootModuleStateWith") (EVar "facts")) (EVar "extraExterns")) (EVar "preludeDecls")) (EVar "modules"))) (DoExpr (EApp (EApp (EApp (EVar "rootFullEvalEnv") (EVar "facts")) (EVar "mods")) (EVar "globalCells")))))
(DTypeSig false "buildRootModuleStateWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "buildRootModuleStateWith" ((PVar "facts") (PVar "extraExterns") (PVar "preludeDecls0") (PVar "modules0")) (EBlock (DoLet false false (PTuple (PVar "preludeDecls") (PVar "modules")) (EApp (EApp (EApp (EVar "mangleCtorCollisions") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "preludeDecls0")) (EVar "modules0"))) (DoLet false false (PVar "externs") (EBinOp "++" (EApp (EVar "externBindings") (ELit LUnit)) (EVar "extraExterns"))) (DoLet false false (PVar "moduleDecls") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modules"))) (DoLet false false (PVar "allDecls") (EBinOp "++" (EVar "preludeDecls") (EVar "moduleDecls"))) (DoLet false false (PVar "dispositions") (EFieldAccess (EVar "facts") "pfDispositions")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctorToTypeRef")) (EApp (EVar "buildCtorToType") (EVar "allDecls")))) (DoExpr (EApp (EVar "installCtorFieldOrders") (EVar "allDecls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ffiExternNamesRef")) (EApp (EVar "externDeclNamesOfDecls") (EVar "allDecls")))) (DoLet false false (PVar "disp") (EApp (EApp (EVar "installDispatchTables") (EVar "dispositions")) (EVar "allDecls"))) (DoLet false false (PVar "ctors") (EApp (EVar "collectCtors") (EVar "allDecls"))) (DoLet false false (PVar "preludeGroups") (EApp (EVar "groupsOf") (EVar "preludeDecls"))) (DoLet false false (PVar "shadowNames") (EApp (EVar "preludeShadowNames") (EVar "moduleDecls"))) (DoLet false false (PTuple (PVar "preludePrivate") (PVar "preludeShared")) (EApp (EApp (EVar "partition") (ELam ((PVar "g")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "g"))) (EVar "shadowNames")))) (EVar "preludeGroups"))) (DoLet false false (PVar "globalNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "boolSeeds")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "externs"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ctors"))) (EApp (EVar "implMethodNames") (EVar "allDecls"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "preludeShared")))) (DoLet false false (PVar "globalCells") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit"))))) (EVar "globalNames"))) (DoLet false false (PVar "globalFrame") (EApp (EVar "indexedFrame") (EVar "globalCells"))) (DoLet false false (PVar "runtimeFrame") (EApp (EVar "indexedFrame") (EApp (EVar "runtimeCellsOf") (EVar "externs")))) (DoLet false false (PVar "privateCells") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "fst") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit")))))) (EVar "preludePrivate"))) (DoLet false false (PVar "globalEnv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "++" (EApp (EApp (EVar "globalFramesWith") (EVar "privateCells")) (EVar "globalFrame")) (EListLit (EVar "runtimeFrame"))))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildModInfos") (EVar "facts")) (EVar "globalFrame")) (EVar "privateCells")) (EVar "runtimeFrame")) (EApp (EApp (EApp (EVar "coreImportExports") (EVar "privateCells")) (EVar "globalCells")) (EVar "preludeDecls"))) (EFieldAccess (EVar "facts") "pfSibling")) (EVar "modules"))) (DoLet false false (PVar "implEntries") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "declImplEntries") (EVar "dispositions")) (EVar "globalEnv")) (EVar "disp"))) (EVar "preludeDecls")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "modImplEntries") (EVar "facts")) (EVar "disp"))) (EVar "mods")))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "boolSeeds"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "externs"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EVar "ctors"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EVar "globalFrame")) (EApp (EVar "coalesceImpls") (EVar "implEntries")))) (DoExpr (EApp (EApp (EApp (EVar "installGroups") (EVar "globalEnv")) (EVar "globalCells")) (EVar "preludeShared"))) (DoExpr (EApp (EApp (EApp (EVar "installGroups") (EVar "globalEnv")) (EVar "privateCells")) (EVar "preludePrivate"))) (DoExpr (EApp (EVar "installModGroups") (EVar "mods"))) (DoExpr (EApp (EApp (EApp (EVar "initProgramValues") (EVar "facts")) (EBinOp "++" (EApp (EApp (EApp (EVar "groupInits") (EVar "globalEnv")) (EVar "globalCells")) (EVar "preludeShared")) (EApp (EApp (EApp (EVar "groupInits") (EVar "globalEnv")) (EVar "privateCells")) (EVar "preludePrivate")))) (EVar "mods"))) (DoExpr (ETuple (EVar "mods") (EVar "globalCells")))))
(DTypeSig false "rootFullEnv" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "rootFullEnv" ((PVar "facts") (PVar "mods") (PVar "globalCells")) (EApp (EVar "flattenEnv") (EApp (EApp (EApp (EVar "rootFullEvalEnv") (EVar "facts")) (EVar "mods")) (EVar "globalCells"))))
(DTypeSig false "rootFullEvalEnv" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "ModInfo") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "rootFullEvalEnv" ((PVar "facts") (PVar "xs0") (PVar "globalCells")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EListLit (EApp (EVar "ScanFrame") (EVar "globalCells"))))) (clause ((PList (PCon "ModInfo" PWild PWild PWild PWild (PVar "menv")))) (EVar "menv")) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "flattenEnv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "flattenEnv" ((PVar "env")) (EApp (EApp (EDictApp "flatMap") (EApp (EMethodRef "map") (EVar "cellResult"))) (EApp (EVar "envFrameCells") (EVar "env"))))
(DTypeSig true "evalModulesOutputFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))))
(DFunDef false "evalModulesOutputFacts" ((PVar "facts") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "binds") (EApp (EApp (EApp (EApp (EVar "evalModulesWith") (EVar "facts")) (EListLit)) (EVar "preludeDecls")) (EVar "modules"))) (DoLet false false PWild (EApp (EVar "runMain") (EVar "binds"))) (DoExpr (EApp (EVar "readOutput") (ELit LUnit)))))
(DTypeSig true "evalModulesOutputRunFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "evalModulesOutputRunFacts" ((PVar "facts") (PVar "preludeDecls") (PVar "modules")) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoExpr (EApp (EVar "enableRunStdoutFlush") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "performedLog")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_PERFORMED_LOG")))))) (DoExpr (EApp (EVar "markPerformed") (ELit (LString "begin")))) (DoLet false false (PVar "binds") (EApp (EApp (EApp (EApp (EVar "evalModulesWith") (EVar "facts")) (EApp (EVar "ioExternBindings") (ELit LUnit))) (EVar "preludeDecls")) (EVar "modules"))) (DoLet false false PWild (EApp (EVar "runMain") (EVar "binds"))) (DoLet false false (PVar "output") (EApp (EVar "readOutput") (ELit LUnit))) (DoExpr (EApp (EVar "markPerformed") (EIf (EBinOp "==" (EVar "output") (ELit (LString ""))) (ELit (LString "end")) (ELit (LString "call\tputStr\nend"))))) (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoExpr (EVar "output"))))
(DTypeSig true "evalOneFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "evalOneFacts" ((PVar "facts") (PVar "preludeDecls") (PTuple (PVar "rootId") (PVar "prog"))) (EBlock (DoLet false false (PVar "rootFacts") (EApp (EApp (EApp (EVar "oneModuleFacts") (EVar "facts")) (EVar "preludeDecls")) (EVar "rootId"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "evalModulesWith") (EVar "rootFacts")) (EListLit)) (EVar "preludeDecls")) (EListLit (ETuple (EVar "rootId") (EVar "prog")))))))
(DTypeSig true "evalOneOutputFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyCon "String")))))
(DFunDef false "evalOneOutputFacts" ((PVar "facts") (PVar "preludeDecls") (PTuple (PVar "rootId") (PVar "prog"))) (EBlock (DoLet false false (PVar "rootFacts") (EApp (EApp (EApp (EVar "oneModuleFacts") (EVar "facts")) (EVar "preludeDecls")) (EVar "rootId"))) (DoExpr (EApp (EApp (EApp (EVar "evalModulesOutputFacts") (EVar "rootFacts")) (EVar "preludeDecls")) (EListLit (ETuple (EVar "rootId") (EVar "prog")))))))
(DTypeSig true "evalOneRootEnvFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "evalOneRootEnvFacts" ((PVar "facts") (PVar "extraExterns") (PVar "preludeDecls") (PTuple (PVar "rootId") (PVar "prog"))) (EBlock (DoLet false false (PVar "rootFacts") (EApp (EApp (EApp (EVar "oneModuleFacts") (EVar "facts")) (EVar "preludeDecls")) (EVar "rootId"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EVar "rootFacts")) (EVar "extraExterns")) (EVar "preludeDecls")) (EListLit (ETuple (EVar "rootId") (EVar "prog")))))))
