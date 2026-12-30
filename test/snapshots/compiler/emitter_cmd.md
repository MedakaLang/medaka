# META
source_lines=370
stages=DESUGAR,MARK
# SOURCE
-- The multi-module LLVM emitter as a program: the body of
-- compiler/entries/llvm_emit_modules_main.mdk, which `medaka` also runs when it
-- is started as the emitter.
--
--   <emitter> <runtime.mdk> <core.mdk> <entry.mdk> [root ...]
--
-- loads <entry.mdk> and its transitive imports dependency-first, elaborates them,
-- lowers the result to Core IR and writes textual LLVM IR to stdout.  Every
-- top-level function is emitted as `<mid>__<name>` (`mangleUnitsEv`, which runs
-- after `elaborateModules`, over its output), so two modules' same-named
-- functions never share a symbol.  Elaboration's own tables are keyed by the
-- author's spellings.

import support.symbol_encoding.{encodePair}
import types.capability_manifest.{ManifestRequirement(..)}
import types.extern_source.{externSourceHeadRows}
import frontend.ast.{externDecls}
import backend.extern_catalog.{runtimeDomain}
import backend.emit_target.{Backend(..)}
import frontend.ast.{Decl(..), SiblingPair(..)}
import types.tc_types.{DriveOutputs}
import ir.core_ir.{CProgram(..), CBind(..)}
import ir.core_pass.{PassConfig}
import ir.instance_symbols.{ifaceImplHeadTable}
import ir.core_ir_lower.{lowerProgramEmitChecked}
import ir.method_facts.{ctorFieldTypeNames, validateFfiExternTypeNames}
import ir.lower_passes.{noInlineFnNames}
import backend.emit_plan.{buildEmitPlan, buildEmitPlanWithIdentity}
import backend.package_identity.{planPackageIdentity}
import backend.llvm_emit.{
  emitProgram,
  emitProgramWithStats,
  makeEmitInput,
  withNoInlineFns,
  withProgramProfile,
  withSelfChecks,
}
import backend.llvm_emit_impls.{preludeImplSymbols}
import ir.dce.{dceFilter, valueRoots}
import driver.emit_diagnostics.{refuseLlvmSymbolDefects}
import driver.emitter_stamp.{sayEmitterStamp}
import entries.entry_support.{
  driveEmitLocatedFirst,
  failWith,
  passConfigOfEnv,
  emitAuditOfEnv,
  lowerForEmit,
  stampSiteFiles,
  siteFilesOf,
  emitPreludeSources,
  EmitHeads(..),
  FirstLook(..),
  PartAsk(..),
}
import support.timer.{statsEnabled, emitStats, perfEnabled}
import support.util.{filterList}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey}
import driver.main_autoprint.{autoPrintPinName}
import tools.package_build.{buildPackageAt}
import tools.emit_units.{
  PartPlan,
  againUnserved,
  attemptPart,
  bodiesWanted,
  emitPart,
  emitRecorded,
  emitUnits,
  loadedDigests,
  nothingChanged,
  partEntryText,
  partUnserved,
  partWithout,
  partPlanOf,
  standsIn,
  unitStoreOfEnv,
}
import support.stage_count.{stageCountInit, stageDump}
import types.program_facts.{ProgramFacts(..)}
import driver.confine_profile.{confineEmitEnv, programProfile}

-- The emitter is the process `medaka build` typechecks in, so it counts its own
-- stages; its stderr reaches the user through the parent's
-- `forwardEmitterStderr`.  A caller must run nothing that prints before this.
export
runEmitter : Unit -> <IO, FileRead, FFI "c"> Unit
runEmitter () =
  stageCountInit ()
  sayEmitterStamp ()
  match getEnv "MEDAKA_EMIT_HALF"
    Some "package" => packageMain ()
    _ => emitModulesProgram ()
  stageDump ()

-- One whole program, or one half of it, from the command line.
export
emitModulesProgram : Unit -> <IO, FFI "c"> Unit
emitModulesProgram () = driveEmitLocatedFirst emitFirst emitTail

-- Emit the program from the record of an earlier emission of its modules, when
-- the unit store holds one and few of them changed since: nothing is lowered
-- when none did, and otherwise the changed units are, from a front end run
-- over their import closures alone (`tools.emit_units`, "the program record").
-- When it is not so emitted the whole of it is driven, without the bodies of
-- the modules `withoutBodiesOf` names.
emitFirst : (String, String) ->
  List (String, String, List Decl) ->
  (PartAsk -> (List (String, String, List Decl) -> ManifestRequirement -> DriveOutputs -> ProgramFacts -> List Decl -> List Decl -> List (String, List Decl) -> <IO, FFI "c"> Unit) -> <IO, FFI "c"> Unit) ->
  <IO, FFI "c"> FirstLook
emitFirst texts mods part =
  let dir = optionOr "." (getEnv "MEDAKA_UNIT_DIR")
  -- A scratch program of `medaka test` leaves no record: its own modules have
  -- no key.  So it has no part to emit from, and is forecast from the record
  -- the tree was handed (`tools.emit_units.handedRecord`).
  let plan =
    if standsIn () then
      None
    else
      partPlanOf
        (passConfigOfEnv ())
        (Some texts)
        (srcNameFromArgs (args ()))
        (siteFilesOf mods)
        mods
  let emitted = match plan
    None => False
    Some found if nothingChanged found =>
      emitRecorded dir found
      True
    Some found => attemptPart dir found (wider =>
      part
        PartAsk {
          paEntry = partEntryText wider,
          paHeads = EmitHeads {
            ehWithout = partWithout wider mods,
            ehCaptured = [],
            ehAgain = partUnserved dir,
          },
        }
        (partTail dir wider))
  if emitted then
    EmittedAlready
  else
    DriveWhole EmitHeads {
      ehWithout = withoutBodiesOf texts mods,
      ehCaptured = [],
      ehAgain = againUnserved,
    }

-- The modules of [mods] the drive of the whole program need not hold the
-- bodies of (`tools.emit_units.bodiesWanted`), said on standard error when
-- there are any.  The emission of a test's probe says so only under
-- `MEDAKA_PERF`: a test run prints nothing else of its probe's build.
withoutBodiesOf : (String, String) ->
  List (String, String, List Decl) ->
  <IO> OrdMap Unit
withoutBodiesOf texts mods =
  let forecast =
    bodiesWanted
      (passConfigOfEnv ())
      (Some texts)
      (srcNameFromArgs (args ()))
      (siteFilesOf mods)
      mods
  match forecast
    None => omEmpty
    Some wanted =>
      let without =
        filter
          (mid => not (omHasKey mid wanted))
          (map ((mid, _, _) => mid) mods)
      if not (standsIn ()) || perfEnabled () then
        ePutStrLn
          "units: \{debug (length without)} of \{debug (length mods)} modules are handed on without their bodies: the store holds their units"
      omFromNames without omEmpty

-- The emit tail of the part of [plan]: its changed units, lowered against the
-- record.
partTail : String ->
  PartPlan ->
  List (String, String, List Decl) ->
  ManifestRequirement ->
  DriveOutputs ->
  ProgramFacts ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  <IO, FFI "c"> Unit
partTail dir plan mods _ _ facts runtimeDecls coreD modules1 =
  emitPart
    dir
    plan
    (passConfigOfEnv ())
    (runtimeDomain (externDecls runtimeDecls))
    facts
    (loadedDigests (emitPreludeSources ()) mods)
    (siteFilesOf mods)
    (("core", coreD) :: stampSiteFiles mods modules1)

-- The entry module's path is the third argument; a program with no `main` is
-- diagnosed against it.
srcNameFromArgs : List String -> String
srcNameFromArgs (_ :: _ :: entry :: _) = entry
srcNameFromArgs _ = ""

-- Which half of the module to emit.  `MEDAKA_EMIT_HALF` is set by `medaka build`
-- (compiler/driver/emitter_call.mdk), never by a user:
--   unset      0, the whole module
--   "prelude"  1, core.mdk alone, as the shared `prelude.o`
--   "program"  2, this program only, declaring what `prelude.o` defines
-- compiler/backend/llvm_emit.mdk describes the halves.
emitHalfOfEnv : Unit -> <IO> Int
emitHalfOfEnv () = match getEnv "MEDAKA_EMIT_HALF"
  Some "prelude" => 1
  Some "program" => 2
  _ => 0

-- The prelude-owned symbols the program half declares rather than defines.
-- Lowering core.mdk's decls on their own decides ownership by where a decl was
-- defined, not by its emitted name.  Only mode 2 runs it.
--
-- The auto-print pin is excluded: [coreD] is this build's elaborated core, which
-- carries the pin when the wrap fired for this program's `main`, while
-- `prelude.o` is compiled from stdlib/core.mdk alone and never holds it.  The
-- program half therefore always defines it.
preludeSymsOf : PassConfig ->
  ProgramFacts ->
  List Decl ->
  (List String, List (String, String, String))
preludeSymsOf config facts coreD = match preludeProgram config facts coreD
  CProgram groups _ _ impls _ _ => (
    filterList (/= encodePair "core" autoPrintPinName) (map cbindNameOf groups),
    preludeImplSymbols (ifaceImplHeadTable coreD) impls,
  )

preludeProgram : PassConfig -> ProgramFacts -> List Decl -> CProgram
preludeProgram config facts coreD =
  lowerProgramEmitChecked config facts [] coreD

cbindNameOf : CBind -> String
cbindNameOf (CBind n _ _ _) = n

-- Install the emitter side tables and emit, from an already elaborated program.
-- [mods] is the loader's (module, path, decls), whose paths name each module's
-- trap sites.
emitTail : List (String, String, List Decl) ->
  ManifestRequirement ->
  DriveOutputs ->
  ProgramFacts ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  <IO, FFI "c"> Unit
emitTail mods requirement outputs facts runtimeDecls coreD modules1 =
  let profile = profileAsked requirement outputs
  match getEnv "MEDAKA_EMIT_UNITS"
    Some "1" =>
      emitUnits
        (optionOr "." (getEnv "MEDAKA_UNIT_DIR"))
        (unitStoreOfEnv (emitPreludeSources ()) mods)
        requirement
        profile
        (passConfigOfEnv ())
        (runtimeDomain (externDecls runtimeDecls))
        facts
        (srcNameFromArgs (args ()))
        (siteFilesOf mods)
        (map ((mid, _, decls) => (mid, decls)) mods)
        (("core", coreD) :: stampSiteFiles mods modules1)
    _ => emitWhole mods requirement profile facts runtimeDecls coreD modules1

-- The profile the program is baked with: its own, when `medaka build` asked
-- for a binary that holds itself, and none for every other emission.  A build
-- that asked and has no checked manifest of `main` to hold the program to is
-- refused, since it would make a binary that holds itself to nothing.
profileAsked : ManifestRequirement -> DriveOutputs -> <IO> Option String
profileAsked requirement outputs = match getEnv confineEmitEnv
  Some "1" if emitHalfOfEnv () /= 1 => match programProfile requirement outputs
    Some profile => Some profile
    None =>
      failWith
        "internal error: \{confineEmitEnv} is set and the program has no checked manifest of `main`"
      None
  _ => None

emitWhole : List (String, String, List Decl) ->
  ManifestRequirement ->
  Option String ->
  ProgramFacts ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  <IO> Unit
emitWhole mods requirement profile facts runtimeDecls coreD modules1 =
  let half = emitHalfOfEnv ()
  let modules2 = stampSiteFiles mods modules1
  let allDecls0 = coreD ++ flatMap snd modules2
  -- Source DCE is off in the prelude-object modes.  It is per program, so it
  -- would shrink `prelude.o` to what the stub entry reaches, and make the
  -- program half walk fewer prelude bodies than `prelude.o` was built from, so
  -- it would fail to define a dispatcher `prelude.o` declares.  The linker's
  -- `--gc-sections` recovers the size from the relocation graph.
  --
  -- Both modes run the same observable initialisers: whole-mode DCE roots every
  -- top-level value whose initialiser can fail or run an effect (spec rules I1,
  -- I5), and drops only an unreferenced value whose initialiser is total and
  -- effect-free.  They still differ in functions and impls: whole mode drops an
  -- unreached plain function before lowering and an unreached instance in it
  -- (`closedRoots`), and the halves lower every one and leave the drop to the
  -- linker (#4929).
  let allDecls = if half == 0 then dceFilter allDecls0 else allDecls0
  let envConfig = passConfigOfEnv ()
  let config = { envConfig |
    wholeProgram = half == 0,
    closedRoots =
      if half == 0 then Some ("main" :: valueRoots allDecls0) else None,
  }
  let (preludeBinds, preludeImpls) =
    if half == 2 then preludeSymsOf config facts coreD else ([], [])
  let _ =
    validateFfiExternTypeNames
      (externSourceHeadRows (optionOr [] facts.pfExternSources))
  let base =
    makeEmitInput
      (if half == 1 then RawUnchecked else requirement)
      (runtimeDomain (externDecls runtimeDecls))
      (ctorFieldTypeNames allDecls)
      half
      preludeBinds
      preludeImpls
      (srcNameFromArgs (args ()))

  let input =
    withSelfChecks
      (emitAuditOfEnv ())
      (withNoInlineFns
        (noInlineFnNames allDecls)
        (withProgramProfile profile base))
  let statsOn = statsEnabled ()
  let cp = lowerForEmit config facts preludeImpls allDecls
  let domain = runtimeDomain (externDecls runtimeDecls)
  let plan =
    if half == 0 then
      buildEmitPlan LlvmBackend domain cp
    else match planPackageIdentity "prelude" (preludeProgram config facts coreD)
      Ok package => buildEmitPlanWithIdentity LlvmBackend domain package cp
      Err _ => panic "invalid prelude identity"
  if statsOn then match emitProgramWithStats input plan cp
    Ok (text, stats) =>
      emitStats statsOn stats
      putStr text
    Err defects => refuseLlvmSymbolDefects "" defects
  else match emitProgram input plan cp
    Ok text => putStr text
    Err defects => refuseLlvmSymbolDefects "" defects

-- `MEDAKA_EMIT_HALF=package` (set by test/build_native_medaka.sh, never by a
-- user) emits the stdlib package instead of a program:
--
--   MEDAKA_EMIT_HALF=package <emitter> <runtime.mdk> <core.mdk> <stdlib-root>
--
-- writes the package's native module to stdout, the form the stage-B link
-- compiles once per distinct text and links beside the CLI's own stdlib copy.
-- The interface it names travels inside the module, as the record's field.
packageMain : Unit -> <IO, FileRead> Unit
packageMain () = match args ()
  [runtimeP, coreP, stdlibRoot] =>
    match buildPackageAt runtimeP coreP stdlibRoot
      Ok artifact => putStr artifact.nativeText
      Err reason => failWith reason
  _ => failWith "usage: <runtime.mdk> <core.mdk> <stdlib-root>"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "extern_source") ((mem "externSourceHeadRows" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "externDecls" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "SiblingPair" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false))))
(DUse false (UseGroup ("ir" "instance_symbols") ((mem "ifaceImplHeadTable" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "ctorFieldTypeNames" false) (mem "validateFfiExternTypeNames" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "noInlineFnNames" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "planPackageIdentity" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "emitProgram" false) (mem "emitProgramWithStats" false) (mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "withProgramProfile" false) (mem "withSelfChecks" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "preludeImplSymbols" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseGroup ("driver" "emit_diagnostics") ((mem "refuseLlvmSymbolDefects" false))))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "sayEmitterStamp" false))))
(DUse false (UseGroup ("entries" "entry_support") ((mem "driveEmitLocatedFirst" false) (mem "failWith" false) (mem "passConfigOfEnv" false) (mem "emitAuditOfEnv" false) (mem "lowerForEmit" false) (mem "stampSiteFiles" false) (mem "siteFilesOf" false) (mem "emitPreludeSources" false) (mem "EmitHeads" true) (mem "FirstLook" true) (mem "PartAsk" true))))
(DUse false (UseGroup ("support" "timer") ((mem "statsEnabled" false) (mem "emitStats" false) (mem "perfEnabled" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "autoPrintPinName" false))))
(DUse false (UseGroup ("tools" "package_build") ((mem "buildPackageAt" false))))
(DUse false (UseGroup ("tools" "emit_units") ((mem "PartPlan" false) (mem "againUnserved" false) (mem "attemptPart" false) (mem "bodiesWanted" false) (mem "emitPart" false) (mem "emitRecorded" false) (mem "emitUnits" false) (mem "loadedDigests" false) (mem "nothingChanged" false) (mem "partEntryText" false) (mem "partUnserved" false) (mem "partWithout" false) (mem "partPlanOf" false) (mem "standsIn" false) (mem "unitStoreOfEnv" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageCountInit" false) (mem "stageDump" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false) (mem "programProfile" false))))
(DTypeSig true "runEmitter" (TyFun (TyCon "Unit") (TyEffect ("IO" "FileRead" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runEmitter" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "stageCountInit") (ELit LUnit))) (DoExpr (EApp (EVar "sayEmitterStamp") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_HALF"))) (arm (PCon "Some" (PLit (LString "package"))) () (EApp (EVar "packageMain") (ELit LUnit))) (arm PWild () (EApp (EVar "emitModulesProgram") (ELit LUnit))))) (DoExpr (EApp (EVar "stageDump") (ELit LUnit)))))
(DTypeSig true "emitModulesProgram" (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "emitModulesProgram" ((PLit LUnit)) (EApp (EApp (EVar "driveEmitLocatedFirst") (EVar "emitFirst")) (EVar "emitTail")))
(DTypeSig false "emitFirst" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "PartAsk") (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "FirstLook"))))))
(DFunDef false "emitFirst" ((PVar "texts") (PVar "mods") (PVar "part")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_DIR"))))) (DoLet false false (PVar "plan") (EIf (EApp (EVar "standsIn") (ELit LUnit)) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "partPlanOf") (EApp (EVar "passConfigOfEnv") (ELit LUnit))) (EApp (EVar "Some") (EVar "texts"))) (EApp (EVar "srcNameFromArgs") (EApp (EVar "args") (ELit LUnit)))) (EApp (EVar "siteFilesOf") (EVar "mods"))) (EVar "mods")))) (DoLet false false (PVar "emitted") (EMatch (EVar "plan") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "found")) ((GBool (EApp (EVar "nothingChanged") (EVar "found")))) (EBlock (DoExpr (EApp (EApp (EVar "emitRecorded") (EVar "dir")) (EVar "found"))) (DoExpr (EVar "True")))) (arm (PCon "Some" (PVar "found")) () (EApp (EApp (EApp (EVar "attemptPart") (EVar "dir")) (EVar "found")) (ELam ((PVar "wider")) (EApp (EApp (EVar "part") (ERecordCreate "PartAsk" ((fa "paEntry" (EApp (EVar "partEntryText") (EVar "wider"))) (fa "paHeads" (ERecordCreate "EmitHeads" ((fa "ehWithout" (EApp (EApp (EVar "partWithout") (EVar "wider")) (EVar "mods"))) (fa "ehCaptured" (EListLit)) (fa "ehAgain" (EApp (EVar "partUnserved") (EVar "dir"))))))))) (EApp (EApp (EVar "partTail") (EVar "dir")) (EVar "wider")))))))) (DoExpr (EIf (EVar "emitted") (EVar "EmittedAlready") (EApp (EVar "DriveWhole") (ERecordCreate "EmitHeads" ((fa "ehWithout" (EApp (EApp (EVar "withoutBodiesOf") (EVar "texts")) (EVar "mods"))) (fa "ehCaptured" (EListLit)) (fa "ehAgain" (EVar "againUnserved")))))))))
(DTypeSig false "withoutBodiesOf" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "withoutBodiesOf" ((PVar "texts") (PVar "mods")) (EBlock (DoLet false false (PVar "forecast") (EApp (EApp (EApp (EApp (EApp (EVar "bodiesWanted") (EApp (EVar "passConfigOfEnv") (ELit LUnit))) (EApp (EVar "Some") (EVar "texts"))) (EApp (EVar "srcNameFromArgs") (EApp (EVar "args") (ELit LUnit)))) (EApp (EVar "siteFilesOf") (EVar "mods"))) (EVar "mods"))) (DoExpr (EMatch (EVar "forecast") (arm (PCon "None") () (EVar "omEmpty")) (arm (PCon "Some" (PVar "wanted")) () (EBlock (DoLet false false (PVar "without") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "wanted"))))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "mods")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "standsIn") (ELit LUnit))) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "length") (EVar "without"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "length") (EVar "mods"))))) (ELit (LString " modules are handed on without their bodies: the store holds their units")))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "omFromNames") (EVar "without")) (EVar "omEmpty")))))))))
(DTypeSig false "partTail" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))))
(DFunDef false "partTail" ((PVar "dir") (PVar "plan") (PVar "mods") PWild PWild (PVar "facts") (PVar "runtimeDecls") (PVar "coreD") (PVar "modules1")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPart") (EVar "dir")) (EVar "plan")) (EApp (EVar "passConfigOfEnv") (ELit LUnit))) (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtimeDecls")))) (EVar "facts")) (EApp (EApp (EVar "loadedDigests") (EApp (EVar "emitPreludeSources") (ELit LUnit))) (EVar "mods"))) (EApp (EVar "siteFilesOf") (EVar "mods"))) (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "coreD")) (EApp (EApp (EVar "stampSiteFiles") (EVar "mods")) (EVar "modules1")))))
(DTypeSig false "srcNameFromArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "srcNameFromArgs" ((PCons PWild (PCons PWild (PCons (PVar "entry") PWild)))) (EVar "entry"))
(DFunDef false "srcNameFromArgs" (PWild) (ELit (LString "")))
(DTypeSig false "emitHalfOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "emitHalfOfEnv" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_HALF"))) (arm (PCon "Some" (PLit (LString "prelude"))) () (ELit (LInt 1))) (arm (PCon "Some" (PLit (LString "program"))) () (ELit (LInt 2))) (arm PWild () (ELit (LInt 0)))))
(DTypeSig false "preludeSymsOf" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "preludeSymsOf" ((PVar "config") (PVar "facts") (PVar "coreD")) (EMatch (EApp (EApp (EApp (EVar "preludeProgram") (EVar "config")) (EVar "facts")) (EVar "coreD")) (arm (PCon "CProgram" (PVar "groups") PWild PWild (PVar "impls") PWild PWild) () (ETuple (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "autoPrintPinName"))))) (EApp (EApp (EVar "map") (EVar "cbindNameOf")) (EVar "groups"))) (EApp (EApp (EVar "preludeImplSymbols") (EApp (EVar "ifaceImplHeadTable") (EVar "coreD"))) (EVar "impls"))))))
(DTypeSig false "preludeProgram" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram")))))
(DFunDef false "preludeProgram" ((PVar "config") (PVar "facts") (PVar "coreD")) (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "config")) (EVar "facts")) (EListLit)) (EVar "coreD")))
(DTypeSig false "cbindNameOf" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "cbindNameOf" ((PCon "CBind" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig false "emitTail" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))
(DFunDef false "emitTail" ((PVar "mods") (PVar "requirement") (PVar "outputs") (PVar "facts") (PVar "runtimeDecls") (PVar "coreD") (PVar "modules1")) (EBlock (DoLet false false (PVar "profile") (EApp (EApp (EVar "profileAsked") (EVar "requirement")) (EVar "outputs"))) (DoExpr (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_UNITS"))) (arm (PCon "Some" (PLit (LString "1"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUnits") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_DIR"))))) (EApp (EApp (EVar "unitStoreOfEnv") (EApp (EVar "emitPreludeSources") (ELit LUnit))) (EVar "mods"))) (EVar "requirement")) (EVar "profile")) (EApp (EVar "passConfigOfEnv") (ELit LUnit))) (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtimeDecls")))) (EVar "facts")) (EApp (EVar "srcNameFromArgs") (EApp (EVar "args") (ELit LUnit)))) (EApp (EVar "siteFilesOf") (EVar "mods"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))) (EVar "mods"))) (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "coreD")) (EApp (EApp (EVar "stampSiteFiles") (EVar "mods")) (EVar "modules1"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWhole") (EVar "mods")) (EVar "requirement")) (EVar "profile")) (EVar "facts")) (EVar "runtimeDecls")) (EVar "coreD")) (EVar "modules1")))))))
(DTypeSig false "profileAsked" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "DriveOutputs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "profileAsked" ((PVar "requirement") (PVar "outputs")) (EMatch (EApp (EVar "getEnv") (EVar "confineEmitEnv")) (arm (PCon "Some" (PLit (LString "1"))) ((GBool (EBinOp "/=" (EApp (EVar "emitHalfOfEnv") (ELit LUnit)) (ELit (LInt 1))))) (EMatch (EApp (EApp (EVar "programProfile") (EVar "requirement")) (EVar "outputs")) (arm (PCon "Some" (PVar "profile")) () (EApp (EVar "Some") (EVar "profile"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: ")) (EApp (EVar "$core.display") (EVar "confineEmitEnv"))) (ELit (LString " is set and the program has no checked manifest of `main`"))))) (DoExpr (EVar "None")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "emitWhole" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ManifestRequirement") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "emitWhole" ((PVar "mods") (PVar "requirement") (PVar "profile") (PVar "facts") (PVar "runtimeDecls") (PVar "coreD") (PVar "modules1")) (EBlock (DoLet false false (PVar "half") (EApp (EVar "emitHalfOfEnv") (ELit LUnit))) (DoLet false false (PVar "modules2") (EApp (EApp (EVar "stampSiteFiles") (EVar "mods")) (EVar "modules1"))) (DoLet false false (PVar "allDecls0") (EBinOp "++" (EVar "coreD") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modules2")))) (DoLet false false (PVar "allDecls") (EIf (EBinOp "==" (EVar "half") (ELit (LInt 0))) (EApp (EVar "dceFilter") (EVar "allDecls0")) (EVar "allDecls0"))) (DoLet false false (PVar "envConfig") (EApp (EVar "passConfigOfEnv") (ELit LUnit))) (DoLet false false (PVar "config") (ERecordUpdate (EVar "envConfig") ((fa "wholeProgram" (EBinOp "==" (EVar "half") (ELit (LInt 0)))) (fa "closedRoots" (EIf (EBinOp "==" (EVar "half") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "::" (ELit (LString "main")) (EApp (EVar "valueRoots") (EVar "allDecls0")))) (EVar "None")))))) (DoLet false false (PTuple (PVar "preludeBinds") (PVar "preludeImpls")) (EIf (EBinOp "==" (EVar "half") (ELit (LInt 2))) (EApp (EApp (EApp (EVar "preludeSymsOf") (EVar "config")) (EVar "facts")) (EVar "coreD")) (ETuple (EListLit) (EListLit)))) (DoLet false false PWild (EApp (EVar "validateFfiExternTypeNames") (EApp (EVar "externSourceHeadRows") (EApp (EApp (EVar "optionOr") (EListLit)) (EFieldAccess (EVar "facts") "pfExternSources"))))) (DoLet false false (PVar "base") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EIf (EBinOp "==" (EVar "half") (ELit (LInt 1))) (EVar "RawUnchecked") (EVar "requirement"))) (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtimeDecls")))) (EApp (EVar "ctorFieldTypeNames") (EVar "allDecls"))) (EVar "half")) (EVar "preludeBinds")) (EVar "preludeImpls")) (EApp (EVar "srcNameFromArgs") (EApp (EVar "args") (ELit LUnit))))) (DoLet false false (PVar "input") (EApp (EApp (EVar "withSelfChecks") (EApp (EVar "emitAuditOfEnv") (ELit LUnit))) (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "allDecls"))) (EApp (EApp (EVar "withProgramProfile") (EVar "profile")) (EVar "base"))))) (DoLet false false (PVar "statsOn") (EApp (EVar "statsEnabled") (ELit LUnit))) (DoLet false false (PVar "cp") (EApp (EApp (EApp (EApp (EVar "lowerForEmit") (EVar "config")) (EVar "facts")) (EVar "preludeImpls")) (EVar "allDecls"))) (DoLet false false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtimeDecls")))) (DoLet false false (PVar "plan") (EIf (EBinOp "==" (EVar "half") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "cp")) (EMatch (EApp (EApp (EVar "planPackageIdentity") (ELit (LString "prelude"))) (EApp (EApp (EApp (EVar "preludeProgram") (EVar "config")) (EVar "facts")) (EVar "coreD"))) (arm (PCon "Ok" (PVar "package")) () (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EVar "domain")) (EVar "package")) (EVar "cp"))) (arm (PCon "Err" PWild) () (EApp (EVar "panic") (ELit (LString "invalid prelude identity"))))))) (DoExpr (EIf (EVar "statsOn") (EMatch (EApp (EApp (EApp (EVar "emitProgramWithStats") (EVar "input")) (EVar "plan")) (EVar "cp")) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "stats"))) () (EBlock (DoExpr (EApp (EApp (EVar "emitStats") (EVar "statsOn")) (EVar "stats"))) (DoExpr (EApp (EVar "putStr") (EVar "text"))))) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EVar "refuseLlvmSymbolDefects") (ELit (LString ""))) (EVar "defects")))) (EMatch (EApp (EApp (EApp (EVar "emitProgram") (EVar "input")) (EVar "plan")) (EVar "cp")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "putStr") (EVar "text"))) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EVar "refuseLlvmSymbolDefects") (ELit (LString ""))) (EVar "defects"))))))))
(DTypeSig false "packageMain" (TyFun (TyCon "Unit") (TyEffect ("IO" "FileRead") None (TyCon "Unit"))))
(DFunDef false "packageMain" ((PLit LUnit)) (EMatch (EApp (EVar "args") (ELit LUnit)) (arm (PList (PVar "runtimeP") (PVar "coreP") (PVar "stdlibRoot")) () (EMatch (EApp (EApp (EApp (EVar "buildPackageAt") (EVar "runtimeP")) (EVar "coreP")) (EVar "stdlibRoot")) (arm (PCon "Ok" (PVar "artifact")) () (EApp (EVar "putStr") (EFieldAccess (EVar "artifact") "nativeText"))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "failWith") (EVar "reason"))))) (arm PWild () (EApp (EVar "failWith") (ELit (LString "usage: <runtime.mdk> <core.mdk> <stdlib-root>"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "extern_source") ((mem "externSourceHeadRows" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "externDecls" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "SiblingPair" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false))))
(DUse false (UseGroup ("ir" "instance_symbols") ((mem "ifaceImplHeadTable" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "ctorFieldTypeNames" false) (mem "validateFfiExternTypeNames" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "noInlineFnNames" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "planPackageIdentity" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "emitProgram" false) (mem "emitProgramWithStats" false) (mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "withProgramProfile" false) (mem "withSelfChecks" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "preludeImplSymbols" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseGroup ("driver" "emit_diagnostics") ((mem "refuseLlvmSymbolDefects" false))))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "sayEmitterStamp" false))))
(DUse false (UseGroup ("entries" "entry_support") ((mem "driveEmitLocatedFirst" false) (mem "failWith" false) (mem "passConfigOfEnv" false) (mem "emitAuditOfEnv" false) (mem "lowerForEmit" false) (mem "stampSiteFiles" false) (mem "siteFilesOf" false) (mem "emitPreludeSources" false) (mem "EmitHeads" true) (mem "FirstLook" true) (mem "PartAsk" true))))
(DUse false (UseGroup ("support" "timer") ((mem "statsEnabled" false) (mem "emitStats" false) (mem "perfEnabled" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "autoPrintPinName" false))))
(DUse false (UseGroup ("tools" "package_build") ((mem "buildPackageAt" false))))
(DUse false (UseGroup ("tools" "emit_units") ((mem "PartPlan" false) (mem "againUnserved" false) (mem "attemptPart" false) (mem "bodiesWanted" false) (mem "emitPart" false) (mem "emitRecorded" false) (mem "emitUnits" false) (mem "loadedDigests" false) (mem "nothingChanged" false) (mem "partEntryText" false) (mem "partUnserved" false) (mem "partWithout" false) (mem "partPlanOf" false) (mem "standsIn" false) (mem "unitStoreOfEnv" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageCountInit" false) (mem "stageDump" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false) (mem "programProfile" false))))
(DTypeSig true "runEmitter" (TyFun (TyCon "Unit") (TyEffect ("IO" "FileRead" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runEmitter" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "stageCountInit") (ELit LUnit))) (DoExpr (EApp (EVar "sayEmitterStamp") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_HALF"))) (arm (PCon "Some" (PLit (LString "package"))) () (EApp (EVar "packageMain") (ELit LUnit))) (arm PWild () (EApp (EVar "emitModulesProgram") (ELit LUnit))))) (DoExpr (EApp (EVar "stageDump") (ELit LUnit)))))
(DTypeSig true "emitModulesProgram" (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "emitModulesProgram" ((PLit LUnit)) (EApp (EApp (EVar "driveEmitLocatedFirst") (EVar "emitFirst")) (EVar "emitTail")))
(DTypeSig false "emitFirst" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "PartAsk") (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "FirstLook"))))))
(DFunDef false "emitFirst" ((PVar "texts") (PVar "mods") (PVar "part")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_DIR"))))) (DoLet false false (PVar "plan") (EIf (EApp (EVar "standsIn") (ELit LUnit)) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "partPlanOf") (EApp (EVar "passConfigOfEnv") (ELit LUnit))) (EApp (EVar "Some") (EVar "texts"))) (EApp (EVar "srcNameFromArgs") (EApp (EVar "args") (ELit LUnit)))) (EApp (EVar "siteFilesOf") (EVar "mods"))) (EVar "mods")))) (DoLet false false (PVar "emitted") (EMatch (EVar "plan") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "found")) ((GBool (EApp (EVar "nothingChanged") (EVar "found")))) (EBlock (DoExpr (EApp (EApp (EVar "emitRecorded") (EVar "dir")) (EVar "found"))) (DoExpr (EVar "True")))) (arm (PCon "Some" (PVar "found")) () (EApp (EApp (EApp (EVar "attemptPart") (EVar "dir")) (EVar "found")) (ELam ((PVar "wider")) (EApp (EApp (EVar "part") (ERecordCreate "PartAsk" ((fa "paEntry" (EApp (EVar "partEntryText") (EVar "wider"))) (fa "paHeads" (ERecordCreate "EmitHeads" ((fa "ehWithout" (EApp (EApp (EVar "partWithout") (EVar "wider")) (EVar "mods"))) (fa "ehCaptured" (EListLit)) (fa "ehAgain" (EApp (EVar "partUnserved") (EVar "dir"))))))))) (EApp (EApp (EVar "partTail") (EVar "dir")) (EVar "wider")))))))) (DoExpr (EIf (EVar "emitted") (EVar "EmittedAlready") (EApp (EVar "DriveWhole") (ERecordCreate "EmitHeads" ((fa "ehWithout" (EApp (EApp (EVar "withoutBodiesOf") (EVar "texts")) (EVar "mods"))) (fa "ehCaptured" (EListLit)) (fa "ehAgain" (EVar "againUnserved")))))))))
(DTypeSig false "withoutBodiesOf" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "withoutBodiesOf" ((PVar "texts") (PVar "mods")) (EBlock (DoLet false false (PVar "forecast") (EApp (EApp (EApp (EApp (EApp (EVar "bodiesWanted") (EApp (EVar "passConfigOfEnv") (ELit LUnit))) (EApp (EVar "Some") (EVar "texts"))) (EApp (EVar "srcNameFromArgs") (EApp (EVar "args") (ELit LUnit)))) (EApp (EVar "siteFilesOf") (EVar "mods"))) (EVar "mods"))) (DoExpr (EMatch (EVar "forecast") (arm (PCon "None") () (EVar "omEmpty")) (arm (PCon "Some" (PVar "wanted")) () (EBlock (DoLet false false (PVar "without") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "wanted"))))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "mods")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "standsIn") (ELit LUnit))) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "length") (EVar "without"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "length") (EVar "mods"))))) (ELit (LString " modules are handed on without their bodies: the store holds their units")))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "omFromNames") (EVar "without")) (EVar "omEmpty")))))))))
(DTypeSig false "partTail" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))))
(DFunDef false "partTail" ((PVar "dir") (PVar "plan") (PVar "mods") PWild PWild (PVar "facts") (PVar "runtimeDecls") (PVar "coreD") (PVar "modules1")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPart") (EVar "dir")) (EVar "plan")) (EApp (EVar "passConfigOfEnv") (ELit LUnit))) (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtimeDecls")))) (EVar "facts")) (EApp (EApp (EVar "loadedDigests") (EApp (EVar "emitPreludeSources") (ELit LUnit))) (EVar "mods"))) (EApp (EVar "siteFilesOf") (EVar "mods"))) (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "coreD")) (EApp (EApp (EVar "stampSiteFiles") (EVar "mods")) (EVar "modules1")))))
(DTypeSig false "srcNameFromArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "srcNameFromArgs" ((PCons PWild (PCons PWild (PCons (PVar "entry") PWild)))) (EVar "entry"))
(DFunDef false "srcNameFromArgs" (PWild) (ELit (LString "")))
(DTypeSig false "emitHalfOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "emitHalfOfEnv" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_HALF"))) (arm (PCon "Some" (PLit (LString "prelude"))) () (ELit (LInt 1))) (arm (PCon "Some" (PLit (LString "program"))) () (ELit (LInt 2))) (arm PWild () (ELit (LInt 0)))))
(DTypeSig false "preludeSymsOf" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "preludeSymsOf" ((PVar "config") (PVar "facts") (PVar "coreD")) (EMatch (EApp (EApp (EApp (EVar "preludeProgram") (EVar "config")) (EVar "facts")) (EVar "coreD")) (arm (PCon "CProgram" (PVar "groups") PWild PWild (PVar "impls") PWild PWild) () (ETuple (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "autoPrintPinName"))))) (EApp (EApp (EMethodRef "map") (EVar "cbindNameOf")) (EVar "groups"))) (EApp (EApp (EVar "preludeImplSymbols") (EApp (EVar "ifaceImplHeadTable") (EVar "coreD"))) (EVar "impls"))))))
(DTypeSig false "preludeProgram" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram")))))
(DFunDef false "preludeProgram" ((PVar "config") (PVar "facts") (PVar "coreD")) (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "config")) (EVar "facts")) (EListLit)) (EVar "coreD")))
(DTypeSig false "cbindNameOf" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "cbindNameOf" ((PCon "CBind" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig false "emitTail" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))
(DFunDef false "emitTail" ((PVar "mods") (PVar "requirement") (PVar "outputs") (PVar "facts") (PVar "runtimeDecls") (PVar "coreD") (PVar "modules1")) (EBlock (DoLet false false (PVar "profile") (EApp (EApp (EVar "profileAsked") (EVar "requirement")) (EVar "outputs"))) (DoExpr (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_UNITS"))) (arm (PCon "Some" (PLit (LString "1"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUnits") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_DIR"))))) (EApp (EApp (EVar "unitStoreOfEnv") (EApp (EVar "emitPreludeSources") (ELit LUnit))) (EVar "mods"))) (EVar "requirement")) (EVar "profile")) (EApp (EVar "passConfigOfEnv") (ELit LUnit))) (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtimeDecls")))) (EVar "facts")) (EApp (EVar "srcNameFromArgs") (EApp (EVar "args") (ELit LUnit)))) (EApp (EVar "siteFilesOf") (EVar "mods"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))) (EVar "mods"))) (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "coreD")) (EApp (EApp (EVar "stampSiteFiles") (EVar "mods")) (EVar "modules1"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWhole") (EVar "mods")) (EVar "requirement")) (EVar "profile")) (EVar "facts")) (EVar "runtimeDecls")) (EVar "coreD")) (EVar "modules1")))))))
(DTypeSig false "profileAsked" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "DriveOutputs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "profileAsked" ((PVar "requirement") (PVar "outputs")) (EMatch (EApp (EVar "getEnv") (EVar "confineEmitEnv")) (arm (PCon "Some" (PLit (LString "1"))) ((GBool (EBinOp "/=" (EApp (EVar "emitHalfOfEnv") (ELit LUnit)) (ELit (LInt 1))))) (EMatch (EApp (EApp (EVar "programProfile") (EVar "requirement")) (EVar "outputs")) (arm (PCon "Some" (PVar "profile")) () (EApp (EVar "Some") (EVar "profile"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: ")) (EApp (EVar "$core.display") (EVar "confineEmitEnv"))) (ELit (LString " is set and the program has no checked manifest of `main`"))))) (DoExpr (EVar "None")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "emitWhole" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ManifestRequirement") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "emitWhole" ((PVar "mods") (PVar "requirement") (PVar "profile") (PVar "facts") (PVar "runtimeDecls") (PVar "coreD") (PVar "modules1")) (EBlock (DoLet false false (PVar "half") (EApp (EVar "emitHalfOfEnv") (ELit LUnit))) (DoLet false false (PVar "modules2") (EApp (EApp (EVar "stampSiteFiles") (EVar "mods")) (EVar "modules1"))) (DoLet false false (PVar "allDecls0") (EBinOp "++" (EVar "coreD") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modules2")))) (DoLet false false (PVar "allDecls") (EIf (EBinOp "==" (EVar "half") (ELit (LInt 0))) (EApp (EVar "dceFilter") (EVar "allDecls0")) (EVar "allDecls0"))) (DoLet false false (PVar "envConfig") (EApp (EVar "passConfigOfEnv") (ELit LUnit))) (DoLet false false (PVar "config") (ERecordUpdate (EVar "envConfig") ((fa "wholeProgram" (EBinOp "==" (EVar "half") (ELit (LInt 0)))) (fa "closedRoots" (EIf (EBinOp "==" (EVar "half") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "::" (ELit (LString "main")) (EApp (EVar "valueRoots") (EVar "allDecls0")))) (EVar "None")))))) (DoLet false false (PTuple (PVar "preludeBinds") (PVar "preludeImpls")) (EIf (EBinOp "==" (EVar "half") (ELit (LInt 2))) (EApp (EApp (EApp (EVar "preludeSymsOf") (EVar "config")) (EVar "facts")) (EVar "coreD")) (ETuple (EListLit) (EListLit)))) (DoLet false false PWild (EApp (EVar "validateFfiExternTypeNames") (EApp (EVar "externSourceHeadRows") (EApp (EApp (EVar "optionOr") (EListLit)) (EFieldAccess (EVar "facts") "pfExternSources"))))) (DoLet false false (PVar "base") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EIf (EBinOp "==" (EVar "half") (ELit (LInt 1))) (EVar "RawUnchecked") (EVar "requirement"))) (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtimeDecls")))) (EApp (EVar "ctorFieldTypeNames") (EVar "allDecls"))) (EVar "half")) (EVar "preludeBinds")) (EVar "preludeImpls")) (EApp (EVar "srcNameFromArgs") (EApp (EVar "args") (ELit LUnit))))) (DoLet false false (PVar "input") (EApp (EApp (EVar "withSelfChecks") (EApp (EVar "emitAuditOfEnv") (ELit LUnit))) (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "allDecls"))) (EApp (EApp (EVar "withProgramProfile") (EVar "profile")) (EVar "base"))))) (DoLet false false (PVar "statsOn") (EApp (EVar "statsEnabled") (ELit LUnit))) (DoLet false false (PVar "cp") (EApp (EApp (EApp (EApp (EVar "lowerForEmit") (EVar "config")) (EVar "facts")) (EVar "preludeImpls")) (EVar "allDecls"))) (DoLet false false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtimeDecls")))) (DoLet false false (PVar "plan") (EIf (EBinOp "==" (EVar "half") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "cp")) (EMatch (EApp (EApp (EVar "planPackageIdentity") (ELit (LString "prelude"))) (EApp (EApp (EApp (EVar "preludeProgram") (EVar "config")) (EVar "facts")) (EVar "coreD"))) (arm (PCon "Ok" (PVar "package")) () (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EVar "domain")) (EVar "package")) (EVar "cp"))) (arm (PCon "Err" PWild) () (EApp (EVar "panic") (ELit (LString "invalid prelude identity"))))))) (DoExpr (EIf (EVar "statsOn") (EMatch (EApp (EApp (EApp (EVar "emitProgramWithStats") (EVar "input")) (EVar "plan")) (EVar "cp")) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "stats"))) () (EBlock (DoExpr (EApp (EApp (EVar "emitStats") (EVar "statsOn")) (EVar "stats"))) (DoExpr (EApp (EVar "putStr") (EVar "text"))))) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EVar "refuseLlvmSymbolDefects") (ELit (LString ""))) (EVar "defects")))) (EMatch (EApp (EApp (EApp (EVar "emitProgram") (EVar "input")) (EVar "plan")) (EVar "cp")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "putStr") (EVar "text"))) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EVar "refuseLlvmSymbolDefects") (ELit (LString ""))) (EVar "defects"))))))))
(DTypeSig false "packageMain" (TyFun (TyCon "Unit") (TyEffect ("IO" "FileRead") None (TyCon "Unit"))))
(DFunDef false "packageMain" ((PLit LUnit)) (EMatch (EApp (EVar "args") (ELit LUnit)) (arm (PList (PVar "runtimeP") (PVar "coreP") (PVar "stdlibRoot")) () (EMatch (EApp (EApp (EApp (EVar "buildPackageAt") (EVar "runtimeP")) (EVar "coreP")) (EVar "stdlibRoot")) (arm (PCon "Ok" (PVar "artifact")) () (EApp (EVar "putStr") (EFieldAccess (EVar "artifact") "nativeText"))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "failWith") (EVar "reason"))))) (arm PWild () (EApp (EVar "failWith") (ELit (LString "usage: <runtime.mdk> <core.mdk> <stdlib-root>"))))))
