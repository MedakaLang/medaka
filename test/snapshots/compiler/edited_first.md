# META
source_lines=137
stages=DESUGAR,MARK
# SOURCE
-- A check that checks the modules edited since its store saw them first, in a
-- process of its own.
--
-- A module before the entry that the store holds no heads of has been edited
-- since it was checked.  Whether its importers are served is known only once it
-- is checked, and a load chooses between a module's heads and its source before
-- any check runs, so `check_plan.storePlan` reads each importer whole, however
-- far up it is.  `checkEditedFirst` starts a second `medaka check` of the
-- edited modules alone, which is an ordinary check and keeps what it finds as
-- one does (`driver.module_store`): the plan then finds the edited modules
-- seeded and hands their importers on as heads when what they read of them
-- stands.  Nothing is predicted.  When the second check keeps nothing (an
-- edited module has an error), or the edit changed what importers read, the
-- first goes on as it would have.
--
-- The second check runs under the first one's entry, so that the project, its
-- roots and its answer on internal externs are the first one's, with the
-- entry's text replaced by imports of the edited modules.  It says nothing of
-- the entry, so it prints no report and never exits 0 (`endEditedFirst`): a
-- variable left set in a shell cannot pass for a check.
import types.tc_drive.{DriveInputs(..)}
import driver.load_records.{LoadedDecls(..)}
import driver.interface_files.{PartLoad, partialPaths}
import frontend.visibility.{useModuleIds}
import list.{zipWith}
import string.{split}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omSize}
import support.stage_count.{stageBump, stageExit}
import support.util.{endsWith, initList, joinWith, listLen, reverseL}

-- Set by `checkEditedFirst` for the check it starts, to the ids of the modules
-- to check with a comma between.
editedFirstEnv : String
editedFirstEnv = "MEDAKA_CHECK_EDITED_FIRST"

-- Whether this process is a check `checkEditedFirst` started, and the text it
-- reads for the entry [target], whose own text is [read]: in such a check, an
-- import of each module named that brings in no name.  It says so on standard
-- error first, which explains whatever it prints next to a reader who did not
-- start it.
export
editedFirstEntry : String -> String -> <IO> (Bool, String)
editedFirstEntry target read = match getEnv editedFirstEnv
  Some ids if ids /= "" =>
    ePutStrLn
      "medaka check: \{editedFirstEnv} is set, so this checks the modules it names in place of \{target} and reports nothing of that file; a check sets it for a process it starts, unset it to check \{target}"
    (
      True,
      joinWith
        ""
        (zipWith
          (n mid => "import \{mid} as EditedFirst\{intToString n}\n")
          [0..=listLen (split "," ids)]
          (filter (/= "") (split "," ids))),
    )
  _ => (False, read)

-- The end of a check `checkEditedFirst` started, once it has kept what it
-- found: no report, and an exit status no check of a file gives.
export
endEditedFirst : Bool -> <IO> Unit
endEditedFirst started = if started then stageExit 2

-- What the second check costs beyond the modules it loads, in modules read
-- whole: it runs only when twice the importers it spares outnumber what the
-- edited modules import by this much.  Measured on the compiler, a module read
-- whole and resolved costs 32 M instructions and one served as its heads 14 M
-- (`archive/perf/2026-12-26-check-edited-first.dU9SSK/REPORT.md`).
editedFirstMargin : Int
editedFirstMargin = 16

-- Start the second check for the program [first], imports first and the entry
-- [target] last, when it pays: [missed] holds the paths the store had no heads
-- of, [parts] the modules read as their heads, [named] the stdlib modules
-- served from the files beside their sources.  A module the stdlib owns is
-- served from a store whole, and no module may import a test sibling, so
-- neither is checked first.  The second check's output is dropped; one that
-- cannot be started leaves this check as it was.
export
checkEditedFirst : Bool ->
  String ->
  OrdMap String ->
  DriveInputs ->
  PartLoad ->
  OrdMap Unit ->
  List LoadedDecls ->
  <IO> Unit
checkEditedFirst allowInternal target named inputs parts missed first =
  let before = initList first
  let part = omFromNames (partialPaths parts) omEmpty
  let edited =
    filterMap
      ((LoadedDecls { modId = mid, path, ... }) =>
        if omHasKey path missed
          && not (omHasKey mid named)
          && not (omHasKey mid inputs.diStdlibOwned)
          && not (endsWith "_test" mid) then
          Some mid
        else
          None)
      before
  let own = omFromNames edited omEmpty
  let (_, importers) =
    fold
      ((reach, n) (LoadedDecls { modId = mid, path, decls }) =>
        if any (i => omHasKey i reach) (useModuleIds decls) then
          (omInsert mid () reach, if omHasKey path part then n + 1 else n)
        else
          (reach, n))
      (own, 0)
      before
  let imported =
    fold
      (reach (LoadedDecls { modId = mid, decls, ... }) =>
        if omHasKey mid reach then
          omFromNames (useModuleIds decls) reach
        else
          reach)
      own
      (reverseL before)
  if not (isEmpty edited)
    && importers >= listLen edited
    && 2 * importers >= omSize imported + editedFirstMargin then
    stageBump "check.edited.first"
    let started =
      runCommand
        "env"
        ([
            "\{editedFirstEnv}=\{joinWith "," edited}",
            executablePath (),
            "check",
          ]
          ++ (if allowInternal then ["--allow-internal"] else [])
          ++ [target])
    match started
      Ok _ => ()
      Err _ => ()
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PartLoad" false) (mem "partialPaths" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false) (mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "initList" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DTypeSig false "editedFirstEnv" (TyCon "String"))
(DFunDef false "editedFirstEnv" () (ELit (LString "MEDAKA_CHECK_EDITED_FIRST")))
(DTypeSig true "editedFirstEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "String"))))))
(DFunDef false "editedFirstEntry" ((PVar "target") (PVar "read")) (EMatch (EApp (EVar "getEnv") (EVar "editedFirstEnv")) (arm (PCon "Some" (PVar "ids")) ((GBool (EBinOp "/=" (EVar "ids") (ELit (LString ""))))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: ")) (EApp (EVar "$core.display") (EVar "editedFirstEnv"))) (ELit (LString " is set, so this checks the modules it names in place of "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " and reports nothing of that file; a check sets it for a process it starts, unset it to check "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "True") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "n") (PVar "mid")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " as EditedFirst"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 0)) (EApp (EVar "listLen") (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "ids"))) true)) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "ids"))))))))) (arm PWild () (ETuple (EVar "False") (EVar "read")))))
(DTypeSig true "endEditedFirst" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "endEditedFirst" ((PVar "started")) (EIf (EVar "started") (EApp (EVar "stageExit") (ELit (LInt 2))) (ELit LUnit)))
(DTypeSig false "editedFirstMargin" (TyCon "Int"))
(DFunDef false "editedFirstMargin" () (ELit (LInt 16)))
(DTypeSig true "checkEditedFirst" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "DriveInputs") (TyFun (TyCon "PartLoad") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "checkEditedFirst" ((PVar "allowInternal") (PVar "target") (PVar "named") (PVar "inputs") (PVar "parts") (PVar "missed") (PVar "first")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "initList") (EVar "first"))) (DoLet false false (PVar "part") (EApp (EApp (EVar "omFromNames") (EApp (EVar "partialPaths") (EVar "parts"))) (EVar "omEmpty"))) (DoLet false false (PVar "edited") (EApp (EApp (EVar "filterMap") (ELam ((PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "path" None)) true)) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "missed")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned")))) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "mid")))) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "before"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EVar "edited")) (EVar "omEmpty"))) (DoLet false false (PTuple PWild (PVar "importers")) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "reach") (PVar "n")) (PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "path" None) (rf "decls" None)) false)) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "reach")))) (EApp (EVar "useModuleIds") (EVar "decls"))) (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "reach")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")) (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n"))) (ETuple (EVar "reach") (EVar "n"))))) (ETuple (EVar "own") (ELit (LInt 0)))) (EVar "before"))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "reach") (PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "decls" None)) true)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "reach")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "useModuleIds") (EVar "decls"))) (EVar "reach")) (EVar "reach")))) (EVar "own")) (EApp (EVar "reverseL") (EVar "before")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "edited"))) (EBinOp ">=" (EVar "importers") (EApp (EVar "listLen") (EVar "edited")))) (EBinOp ">=" (EBinOp "*" (ELit (LInt 2)) (EVar "importers")) (EBinOp "+" (EApp (EVar "omSize") (EVar "imported")) (EVar "editedFirstMargin")))) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "check.edited.first")))) (DoLet false false (PVar "started") (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "editedFirstEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "edited")))) (ELit (LString ""))) (EApp (EVar "executablePath") (ELit LUnit)) (ELit (LString "check"))) (EIf (EVar "allowInternal") (EListLit (ELit (LString "--allow-internal"))) (EListLit))) (EListLit (EVar "target"))))) (DoExpr (EMatch (EVar "started") (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))) (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PartLoad" false) (mem "partialPaths" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false) (mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "initList" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DTypeSig false "editedFirstEnv" (TyCon "String"))
(DFunDef false "editedFirstEnv" () (ELit (LString "MEDAKA_CHECK_EDITED_FIRST")))
(DTypeSig true "editedFirstEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "String"))))))
(DFunDef false "editedFirstEntry" ((PVar "target") (PVar "read")) (EMatch (EApp (EVar "getEnv") (EVar "editedFirstEnv")) (arm (PCon "Some" (PVar "ids")) ((GBool (EBinOp "/=" (EVar "ids") (ELit (LString ""))))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: ")) (EApp (EVar "$core.display") (EVar "editedFirstEnv"))) (ELit (LString " is set, so this checks the modules it names in place of "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " and reports nothing of that file; a check sets it for a process it starts, unset it to check "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "True") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "n") (PVar "mid")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " as EditedFirst"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 0)) (EApp (EVar "listLen") (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "ids"))) true)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "ids"))))))))) (arm PWild () (ETuple (EVar "False") (EVar "read")))))
(DTypeSig true "endEditedFirst" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "endEditedFirst" ((PVar "started")) (EIf (EVar "started") (EApp (EVar "stageExit") (ELit (LInt 2))) (ELit LUnit)))
(DTypeSig false "editedFirstMargin" (TyCon "Int"))
(DFunDef false "editedFirstMargin" () (ELit (LInt 16)))
(DTypeSig true "checkEditedFirst" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "DriveInputs") (TyFun (TyCon "PartLoad") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "checkEditedFirst" ((PVar "allowInternal") (PVar "target") (PVar "named") (PVar "inputs") (PVar "parts") (PVar "missed") (PVar "first")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "initList") (EVar "first"))) (DoLet false false (PVar "part") (EApp (EApp (EVar "omFromNames") (EApp (EVar "partialPaths") (EVar "parts"))) (EVar "omEmpty"))) (DoLet false false (PVar "edited") (EApp (EApp (EMethodRef "filterMap") (ELam ((PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "path" None)) true)) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "missed")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned")))) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "mid")))) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "before"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EVar "edited")) (EVar "omEmpty"))) (DoLet false false (PTuple PWild (PVar "importers")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "reach") (PVar "n")) (PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "path" None) (rf "decls" None)) false)) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "reach")))) (EApp (EVar "useModuleIds") (EVar "decls"))) (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "reach")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")) (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n"))) (ETuple (EVar "reach") (EVar "n"))))) (ETuple (EVar "own") (ELit (LInt 0)))) (EVar "before"))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "reach") (PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "decls" None)) true)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "reach")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "useModuleIds") (EVar "decls"))) (EVar "reach")) (EVar "reach")))) (EVar "own")) (EApp (EVar "reverseL") (EVar "before")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "edited"))) (EBinOp ">=" (EVar "importers") (EApp (EVar "listLen") (EVar "edited")))) (EBinOp ">=" (EBinOp "*" (ELit (LInt 2)) (EVar "importers")) (EBinOp "+" (EApp (EVar "omSize") (EVar "imported")) (EVar "editedFirstMargin")))) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "check.edited.first")))) (DoLet false false (PVar "started") (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "editedFirstEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "edited")))) (ELit (LString ""))) (EApp (EVar "executablePath") (ELit LUnit)) (ELit (LString "check"))) (EIf (EVar "allowInternal") (EListLit (ELit (LString "--allow-internal"))) (EListLit))) (EListLit (EVar "target"))))) (DoExpr (EMatch (EVar "started") (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))) (ELit LUnit)))))
