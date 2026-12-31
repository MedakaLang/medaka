# META
source_lines=509
stages=DESUGAR,MARK
# SOURCE
-- Emits a program from its record and the units of a part (`tools.part_plan`).
--
-- When each changed module imports what it did, declares the types it did, has the
-- interface digest it had and tells nothing otherwise under a name another unit read,
-- every other unit's key is the one recorded, because nothing a key holds has moved; and
-- the entry's IR is the one recorded, because the entry is lowered from its own source
-- and from what the units hand on.
--
-- A unit that did read such a name (`readersOf`) has another key, which only lowering it
-- gives.  The attempt leaves the names of those units and ends, and the run makes it
-- again with them in the part (`attemptPart`): each is lowered from its recorded source
-- under the same conditions, and may in turn tell something otherwise that a further unit
-- read.  The part grows that way up to `partWidest` units over `partRounds` attempts.
-- When a unit of the part does not meet the conditions, when the entry read what moved,
-- or when the part would grow past that, the run emits the program as a run with no
-- record does, finding the units the attempts lowered in the store.
--
-- No module but those of the part is checked on that path.  A module is checked against a
-- function of another by a name it writes, and against the constructors of a type by a
-- constructor or a field it writes, and a unit reads each under every such name of its
-- source (`tools.unit_reads.readsOf`), so a module no read of which moved checks as it did.

import backend.extern_catalog.{RuntimeExternDomain}
import backend.package_identity.{planNamedIdentity}
import frontend.ast.{Decl(..)}
import frontend.observed_decls.{broughtNames}
import ir.core_pass.{LintWhen(..), PassConfig}
import list.{reverse}
import string.{join}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omFromPairs,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
  omSize,
}
import support.stage_count.{stageExit}
import support.util.{joinNl}
import types.capability_manifest.{ManifestRequirement(..)}
import types.dispatch_keys.{buildCtorToType}
import types.program_facts.{ProgramFacts}

import tools.emit_again.{againUnserved}
import tools.part_plan.{PartPlan(..), wholeSaid}
import tools.program_record.{UnitRecord(..), writeBase, someOf, writeRecord}
import tools.unit_emit.{lowerOne}
import tools.unit_keys.{
  weakKey, heldKey, storedUnit, withStored, withBodiesOf, readFor
}
import tools.unit_run.{
  importClosures, bodyLimitOfEnv, privyTo, subjectsOf, UnitRun(..), startState,
  sortedByClosure, UnitState(..), refuse, visibleTo
}
import tools.unit_store.{
  readSealed, readsPath, fileLines, storedFiles, attempted
}
import tools.unit_told.{handedOf}

-- The runtime's process primitives for the driver (`runtime/medaka_rt.c`): a
-- fork for an attempt the maker can go on without, whose standard output goes
-- nowhere and whose standard error goes to the file named; the wait for it, 0
-- when it ended with status 0; and an exit that runs no handler.
extern medakaUnitTryTo : String -> <FFI "c"> Int
extern medakaUnitTried : Int -> <FFI "c"> Int
extern medakaUnitExit : Int -> <FFI "c"> Unit

-- The most units a part may hold once the units that read what a changed one
-- tells otherwise have joined it, and the most attempts a part is given to
-- find them.  A unit that joins is lowered from its recorded source, so what
-- it costs is its lowering and the front end over its import closure.
partWidest : Int
partWidest = 16

partRounds : Int
partRounds = 3

-- Where an attempt leaves the units that would have to join its part.
askedPath : String -> String
askedPath dir = "\{dir}/part.asked"

-- Where an attempt that ends without the part leaves the reason.
whyPath : String -> String
whyPath dir = "\{dir}/part.why"

-- Where an attempt's standard error goes: the warnings of the modules it
-- checked, which the run prints when the attempt emitted its part.
saidPath : String -> String
saidPath dir = "\{dir}/part.said"

-- End an attempt in [dir] that cannot emit its part, for the reason [why].
gaveUp : String -> String -> <IO> Unit
gaveUp dir why =
  attempted (writeFile (whyPath dir) why)
  stageExit 1

-- Where an attempt leaves the module it read as its heads and the module
-- store does not serve.
unservedPath : String -> String
unservedPath dir = "\{dir}/part.unserved"

-- End an attempt in [dir] whose drive read the module [mid] as its heads and
-- finds that the module store does not serve it: the drive would have to check
-- a module it holds no body of.  The run then starts again with every body
-- (`againUnserved`).
export
partUnserved : String -> String -> <IO> Unit
partUnserved dir mid =
  attempted (writeFile (unservedPath dir) mid)
  stageExit 1

-- Emit the program of [plan], none of whose units changed, into [dir]: the
-- recorded units' files in the manifest, and the recorded IR of the entry on
-- stdout.
export
emitRecorded : String -> PartPlan -> <IO> Unit
emitRecorded dir plan = match writePartManifest dir plan omEmpty
  Err why => refuse "units: no manifest written: \{why}"
  Ok _ =>
    ePutStrLn "units: no module changed since the last emission"
    -- The binary this build links may be the first of its name in the build
    -- cache (a new commit, a new day), and takes the pair with it.
    writeBase dir plan.ppStore plan.ppKeyConfig plan.ppRecord plan.ppEntryText
    putStr plan.ppEntryText

-- The manifest of [plan] with the units of [keys] under their new keys.
writePartManifest : String ->
  PartPlan ->
  OrdMap String ->
  <IO> Result String Unit
writePartManifest dir plan keys =
  let listed =
    map
      ((u : UnitRecord) =>
        let (ll, _, _, _) =
          storedFiles plan.ppStore (optionOr u.recKey (omLookup u.recMid keys))
        ll)
      plan.ppRecord.prUnits
  match writeFile "\{dir}/manifest" (joinNl listed ++ "\n")
    Err reason => Err (debug reason)
    Ok _ => Ok ()

-- The module a type's dispatch word names (`types.route_key.typeTagOf`), and
-- none for a word of the prelude.
typeModule : String -> String
typeModule word = match stringLastIndexOf "." word
  Some i => stringSlice 0 i word
  None => ""

-- Lower the changed units of [plan] from [units], the elaborated program
-- loaded from `partEntryText`, its made-up entry last, and leave the manifest
-- and the new record in place when each of them imports what it did, declares
-- the types it did and hands on what it did.  [sources] is the source digest
-- of each module as this load read it and [files] the trap-site file of each:
-- a changed unit that is not what the plan was made from, or not where the
-- record has it, ends the attempt.  The process ends here: with 0 when the
-- manifest is written, and otherwise with another status and nothing written
-- but units in the store, each under the key of what it was lowered from.
export
emitPart : String ->
  PartPlan ->
  PassConfig ->
  RuntimeExternDomain ->
  ProgramFacts ->
  OrdMap String ->
  List (String, String) ->
  List (String, List Decl) ->
  <IO> Unit
emitPart dir plan config domain facts sources files units =
  let record = plan.ppRecord
  let srcName = plan.ppSource
  let part = match reverse units
    _ :: others => reverse others
    [] => []
  let asPlanned =
    all
      (mid =>
        isSome (omLookup mid sources)
          && omLookup mid sources == omLookup mid plan.ppStore.storeSources
          && find ((m, _) => m == mid) files
            == find ((m, _) => m == mid) record.prFiles)
      plan.ppChanged
  -- A changed module may declare other types than the record was planned
  -- over.  An id is a function of the set of names
  -- (`backend.package_identity.assignIds`), so the part is planned over the
  -- names an emission of the program would be: those the record holds for the
  -- modules that are kept, and those the changed modules declare now.  It
  -- stands only while each name of a kept module keeps the id its unit was
  -- lowered with; a type of a changed module that takes another id tells its
  -- readers so (`toldDecls`), or moves its module's interface digest.
  let changed = omFromNames plan.ppChanged omEmpty
  let keptNames =
    filter (name => not (omHasKey (typeModule name) changed)) record.prTypes
  let typeNames =
    keptNames
      ++ omKeys
        (omFromNames
          (map
            snd
            (buildCtorToType
              (flatMap
                ((mid, decls) => if omHasKey mid changed then decls else [])
                part)))
          omEmpty)
  let files = map snd record.prFiles
  let planned = match (
    planNamedIdentity record.prTypes files,
    planNamedIdentity typeNames files,
  )
    (Some before, Some now) if all
      (name => omLookup name before.types == omLookup name now.types)
      keptNames => Some now
    _ => None
  match planned
    None if asPlanned =>
      gaveUp
        dir
        "the types of the changed modules move the id of a type another module declares"
    Some identity if asPlanned =>
      let closures = importClosures "" part
      let privy = privyTo facts.pfSibling closures (map fst part)
      let run = UnitRun {
        runDir = dir,
        runRequirement = RawUnchecked,
        runProfile = None,
        runConfig = { config | wholeProgram = False, lint = LintNever },
        runDomain = domain,
        runSource = srcName,
        runUnits = part,
        runEntry = "",
        runIdentity = identity,
        runClosures = closures,
        runSorted = sortedByClosure closures part,
        runStore = Some plan.ppStore,
        runKeyConfig = plan.ppKeyConfig,
        runFiles = omFromPairs record.prFiles omEmpty,
        runBodyLimit = bodyLimitOfEnv (),
        runTypeNames = typeNames,
        runFileList = record.prFiles,
        runParsed = [],
        runPrivy = privy,
        runSubjects = subjectsOf privy,
        runBrought = broughtNames part,
        runBroughtParsed = omEmpty,
      }
      let kept =
        filter
          ((u : UnitRecord) => not (any (== u.recMid) plan.ppChanged))
          record.prUnits
      let start = { startState facts |
        stStored =
          fold
            (acc (u : UnitRecord) => omInsert u.recMid u.recKey acc)
            omEmpty
            kept,
        stIfaces =
          fold
            (acc (u : UnitRecord) => omInsert u.recMid u.recIface acc)
            omEmpty
            kept,
        stEntryReads = record.prEntryReads,
      }
      partFrom
        run
        plan
        (filter ((mid, _) => any (== mid) plan.ppChanged) run.runSorted)
        start
    _ => gaveUp dir "a changed module is not the one the part was planned from"

-- Run [attempt] on [plan], which ends its process with 0 when it emitted the
-- units of the plan it is given, in a process of its own, and print what it
-- wrote to standard error and the entry's recorded IR when it did: an
-- attempt that did not emit says nothing, and the emission of the program
-- says it.  An attempt that found
-- units reading what a changed one tells otherwise leaves their names in [dir],
-- and is made again with them in the part.  Whether an attempt emitted: when
-- none did, nothing was printed and the caller emits the program.
export
attemptPart : String ->
  PartPlan ->
  (PartPlan -> <IO, FFI "c"> Unit) ->
  <IO, FFI "c"> Bool
attemptPart dir plan attempt = go partRounds plan
  where
    go rounds current =
      attempted (writeFile (askedPath dir) "")
      attempted (writeFile (whyPath dir) "")
      attempted (writeFile (unservedPath dir) "")
      let pid = medakaUnitTryTo (saidPath dir)
      if pid == 0 then
        attempt current
        medakaUnitExit 1
        False
      else if pid > 0 && medakaUnitTried pid == 0 then
        ePutStr (optionOr "" (toOption (readFile (saidPath dir))))
        ePutStrLn (partSaid plan current)
        putStr current.ppEntryText
        True
      else if pid <= 0 then
        False
      else match readFile (unservedPath dir)
        Ok mid if mid /= "" =>
          againUnserved mid
          False
        _ => widened rounds current
    widened rounds current = match joining current (askedPath dir)
      Ok (Some wider) if rounds > 1 => go (rounds - 1) wider
      Ok (Some _) =>
        whole "units still read what moved after \{debug partRounds} attempts"
      -- An attempt that left no reason ended at an error in its modules,
      -- which the emission of the whole program reports.
      Ok None => match readFile (whyPath dir)
        Ok why if why /= "" => whole why
        _ => False
      Err why => whole why
    whole why =
      wholeSaid why
      False

-- [plan] with the units the attempt on it asked for, named in the file [path]:
-- none when it asked for none, and the reason when one of them is no recorded
-- unit or the part would pass `partWidest`.
joining : PartPlan -> String -> <IO> Result String (Option PartPlan)
joining plan path = match readFile path
  Ok text =>
    let recorded =
      omFromNames
        (map (u => (u : UnitRecord).recMid) plan.ppRecord.prUnits)
        omEmpty
    let asked =
      filter
        (mid => not (any (== mid) plan.ppChanged))
        (omKeys (omFromNames (filter (/= "") (fileLines text)) omEmpty))
    if isEmpty asked then
      Ok None
    else if not (all (mid => omHasKey mid recorded) asked) then
      Err "a unit that read what moved is not in the record"
    else if length plan.ppChanged + length asked > partWidest then
      Err
        "\{debug (length asked)} more units read what moved (\{someOf asked}), and a part holds at most \{debug partWidest}"
    else
      Ok (Some ({ plan | ppChanged = plan.ppChanged ++ asked }))
  Err _ => Ok None

-- What an emission says of the part [lowered], which grew from [plan].
partSaid : PartPlan -> PartPlan -> String
partSaid plan lowered =
  let changed = join ", " plan.ppChanged
  match filter (mid => not (any (== mid) plan.ppChanged)) lowered.ppChanged
    [] =>
      "units: \{changed} changed since the last emission, and no other unit is lowered again"
    readers =>
      "units: \{changed} changed since the last emission; \{join ", " readers} read what moved and are lowered again, and no other unit is"

-- Lower the changed units left, each after the changed units it sees, and
-- finish the part when none is left.
partFrom : UnitRun ->
  PartPlan ->
  List (String, List Decl) ->
  UnitState ->
  <IO> Unit
partFrom run plan pending start = go pending start []
  where
    go [] state asked =
      if not (all (mid => omHasKey mid state.stStored) plan.ppChanged) then
        gaveUp run.runDir "a unit of the part took no key"
      else if isEmpty asked then
        finishPart run plan state
      else
        attempted (writeFile (askedPath run.runDir) (joinNl asked ++ "\n"))
        stageExit 1
    go ((mid, decls) :: rest) state0 asked =
      match find ((u : UnitRecord) => u.recMid == mid) plan.ppRecord.prUnits
        Some recorded =>
          let visible = visibleTo run mid
          -- The record gives a kept unit's key, and its file its bodies.
          let state =
            withBodiesOf run (filter (/= mid) (map fst visible)) state0
          let weak = weakKey run state mid decls
          let key = heldKey run state mid weak
          let next =
            after => match (
              omLookup mid after.stIfaces,
              omLookup mid after.stStored,
            )
              (Some digest, Some now) if digest
                == recorded.recIface =>
                match readersOf run plan mid recorded.recKey now
                  Ok readers => go rest after (readers ++ asked)
                  Err why => gaveUp run.runDir "\{why} \{mid} tells otherwise"
              _ =>
                gaveUp
                  run.runDir
                  "\{mid} hands every unit that sees it something else"
          match (storedUnit run key, key, weak)
            (Some (_, handed), Some k, _) =>
              next (withStored mid k handed state)
            (_, _, Some _) => match readFor run mid visible state
              Err _ =>
                gaveUp run.runDir "the store does not hold what \{mid} sees"
              Ok ready => lowerOne run None (mid, decls) visible weak next ready
            _ => gaveUp run.runDir "\{mid} is lowered under no key"
        None => gaveUp run.runDir "\{mid} is no unit of the last emission"

-- The units the part does not lower that see the changed unit [mid] and read
-- a name it tells otherwise under the key [was] than under [now]: the key of
-- every other such unit stands as recorded, and each of these is lowered again
-- for its own.  A unit that does not see [mid] has no answer of it in its key
-- (`answerTo`), whatever names it read.  An error when the entry read such a
-- name, whose IR the part does not print, or when the store does not hold
-- what a key handed on: the start of a sentence that ends with the unit.  A
-- unit whose reads the store does not hold is taken to have asked.
readersOf : UnitRun ->
  PartPlan ->
  String ->
  String ->
  String ->
  <IO> Result String (List String)
readersOf run plan mid was now = match run.runStore
  Some store if was /= now =>
    let (_, _, _, before) = storedFiles store was
    let (_, _, _, after) = storedFiles store now
    match (readSealed before, readSealed after)
      (Some a, Some b) =>
        let moved =
          movedBodies (handedOf a).handedBodies (handedOf b).handedBodies
        if omSize moved == 0 then
          Ok []
        else if any
          (name => omHasKey name moved)
          plan.ppRecord.prEntryReads then
          Err "the entry \{plan.ppRecord.prEntry} read what"
        else
          let asked =
            filterMap
              ((u : UnitRecord) =>
                if any (== u.recMid) plan.ppChanged then
                  None
                else match readSealed (readsPath store u.recKey)
                  Some text if not
                    (any (name => omHasKey name moved) (fileLines text)) => None
                  _ => Some u.recMid)
              plan.ppRecord.prUnits
          if isEmpty asked then
            Ok []
          else
            let sees = plan.ppSees ()
            Ok
              (filter
                (reader =>
                  omHasKey mid (optionOr omEmpty (omLookup reader sees)))
                asked)
      _ => Err "the store does not hold what"
  Some _ => Ok []
  None => Err "there is no store to say what"

-- The names whose digest differs between [was] and [now], or that one of them
-- lacks.
movedBodies : List (String, String) -> List (String, String) -> OrdMap Unit
movedBodies was now =
  let before = omFromPairs was omEmpty
  let after = omFromPairs now omEmpty
  omFromNames
    (filter
      (name => omLookup name before /= omLookup name after)
      (map fst was ++ map fst now))
    omEmpty

-- Write the manifest and the record of the program of [plan] with its changed
-- units as [state] holds them.
finishPart : UnitRun -> PartPlan -> UnitState -> <IO> Unit
finishPart run plan state =
  let record = plan.ppRecord
  let units =
    map
      ((u : UnitRecord) => match (
        omLookup u.recMid plan.ppStore.storeSources,
        omLookup u.recMid state.stStored,
      )
        (Some source, Some key) if any
          (== u.recMid)
          plan.ppChanged =>
          match find ((mid, _, _) => mid == u.recMid) plan.ppLinks
            Some (_, imports, sees) => { u |
              recSource = source,
              recKey = key,
              recImports = imports,
              recSees = sees,
            }
            None => { u | recSource = source, recKey = key }
        _ => u)
      record.prUnits
  match writePartManifest run.runDir plan state.stStored
    Err _ => stageExit 1
    Ok _ =>
      -- The entry's IR is written with the record: the plan may be from a
      -- pair the tree was handed, and the store then holds no file of it.
      let now = { record | prUnits = units, prTypes = run.runTypeNames }
      writeRecord
        plan.ppStore
        plan.ppKeyConfig
        plan.ppSource
        now
        (Some plan.ppEntryText)
      writeBase run.runDir plan.ppStore plan.ppKeyConfig now plan.ppEntryText
      stageExit 0
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "planNamedIdentity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "broughtNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "LintWhen" true) (mem "PassConfig" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("tools" "emit_again") ((mem "againUnserved" false))))
(DUse false (UseGroup ("tools" "part_plan") ((mem "PartPlan" true) (mem "wholeSaid" false))))
(DUse false (UseGroup ("tools" "program_record") ((mem "UnitRecord" true) (mem "writeBase" false) (mem "someOf" false) (mem "writeRecord" false))))
(DUse false (UseGroup ("tools" "unit_emit") ((mem "lowerOne" false))))
(DUse false (UseGroup ("tools" "unit_keys") ((mem "weakKey" false) (mem "heldKey" false) (mem "storedUnit" false) (mem "withStored" false) (mem "withBodiesOf" false) (mem "readFor" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "importClosures" false) (mem "bodyLimitOfEnv" false) (mem "privyTo" false) (mem "subjectsOf" false) (mem "UnitRun" true) (mem "startState" false) (mem "sortedByClosure" false) (mem "UnitState" true) (mem "refuse" false) (mem "visibleTo" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "readSealed" false) (mem "readsPath" false) (mem "fileLines" false) (mem "storedFiles" false) (mem "attempted" false))))
(DUse false (UseGroup ("tools" "unit_told") ((mem "handedOf" false))))
(DExtern false "medakaUnitTryTo" (TyFun (TyCon "String") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitTried" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitExit" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DTypeSig false "partWidest" (TyCon "Int"))
(DFunDef false "partWidest" () (ELit (LInt 16)))
(DTypeSig false "partRounds" (TyCon "Int"))
(DFunDef false "partRounds" () (ELit (LInt 3)))
(DTypeSig false "askedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "askedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.asked"))))
(DTypeSig false "whyPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "whyPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.why"))))
(DTypeSig false "saidPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "saidPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.said"))))
(DTypeSig false "gaveUp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "gaveUp" ((PVar "dir") (PVar "why")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "whyPath") (EVar "dir"))) (EVar "why")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig false "unservedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unservedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.unserved"))))
(DTypeSig true "partUnserved" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "partUnserved" ((PVar "dir") (PVar "mid")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "unservedPath") (EVar "dir"))) (EVar "mid")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig true "emitRecorded" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitRecorded" ((PVar "dir") (PVar "plan")) (EMatch (EApp (EApp (EApp (EVar "writePartManifest") (EVar "dir")) (EVar "plan")) (EVar "omEmpty")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: no manifest written: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "units: no module changed since the last emission")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EVar "dir")) (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EFieldAccess (EVar "plan") "ppRecord")) (EFieldAccess (EVar "plan") "ppEntryText"))) (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "plan") "ppEntryText")))))))
(DTypeSig false "writePartManifest" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "writePartManifest" ((PVar "dir") (PVar "plan") (PVar "keys")) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EFieldAccess (EVar "plan") "ppStore")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "u") "recKey")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "keys"))))) (DoExpr (EVar "ll")))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/manifest")))) (EBinOp "++" (EApp (EVar "joinNl") (EVar "listed")) (ELit (LString "\n")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EApp (EVar "debug") (EVar "reason")))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "typeModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typeModule" ((PVar "word")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "word")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "word"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "emitPart" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyCon "PassConfig") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "emitPart" ((PVar "dir") (PVar "plan") (PVar "config") (PVar "domain") (PVar "facts") (PVar "sources") (PVar "files") (PVar "units")) (EBlock (DoLet false false (PVar "record") (EFieldAccess (EVar "plan") "ppRecord")) (DoLet false false (PVar "srcName") (EFieldAccess (EVar "plan") "ppSource")) (DoLet false false (PVar "part") (EMatch (EApp (EVar "reverse") (EVar "units")) (arm (PCons PWild (PVar "others")) () (EApp (EVar "reverse") (EVar "others"))) (arm (PList) () (EListLit)))) (DoLet false false (PVar "asPlanned") (EApp (EApp (EVar "all") (ELam ((PVar "mid")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sources"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sources")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "plan") "ppStore") "storeSources")))) (EBinOp "==" (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "mid")))) (EVar "files")) (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "mid")))) (EFieldAccess (EVar "record") "prFiles")))))) (EFieldAccess (EVar "plan") "ppChanged"))) (DoLet false false (PVar "changed") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "plan") "ppChanged")) (EVar "omEmpty"))) (DoLet false false (PVar "keptNames") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "typeModule") (EVar "name"))) (EVar "changed"))))) (EFieldAccess (EVar "record") "prTypes"))) (DoLet false false (PVar "typeNames") (EBinOp "++" (EVar "keptNames") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "changed")) (EVar "decls") (EListLit)))) (EVar "part"))))) (EVar "omEmpty"))))) (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "record") "prFiles"))) (DoLet false false (PVar "planned") (EMatch (ETuple (EApp (EApp (EVar "planNamedIdentity") (EFieldAccess (EVar "record") "prTypes")) (EVar "files")) (EApp (EApp (EVar "planNamedIdentity") (EVar "typeNames")) (EVar "files"))) (arm (PTuple (PCon "Some" (PVar "before")) (PCon "Some" (PVar "now"))) ((GBool (EApp (EApp (EVar "all") (ELam ((PVar "name")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "before") "types")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "now") "types"))))) (EVar "keptNames")))) (EApp (EVar "Some") (EVar "now"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (EVar "planned") (arm (PCon "None") ((GBool (EVar "asPlanned"))) (EApp (EApp (EVar "gaveUp") (EVar "dir")) (ELit (LString "the types of the changed modules move the id of a type another module declares")))) (arm (PCon "Some" (PVar "identity")) ((GBool (EVar "asPlanned"))) (EBlock (DoLet false false (PVar "closures") (EApp (EApp (EVar "importClosures") (ELit (LString ""))) (EVar "part"))) (DoLet false false (PVar "privy") (EApp (EApp (EApp (EVar "privyTo") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "closures")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "part")))) (DoLet false false (PVar "run") (ERecordCreate "UnitRun" ((fa "runDir" (EVar "dir")) (fa "runRequirement" (EVar "RawUnchecked")) (fa "runProfile" (EVar "None")) (fa "runConfig" (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False")) (fa "lint" (EVar "LintNever"))))) (fa "runDomain" (EVar "domain")) (fa "runSource" (EVar "srcName")) (fa "runUnits" (EVar "part")) (fa "runEntry" (ELit (LString ""))) (fa "runIdentity" (EVar "identity")) (fa "runClosures" (EVar "closures")) (fa "runSorted" (EApp (EApp (EVar "sortedByClosure") (EVar "closures")) (EVar "part"))) (fa "runStore" (EApp (EVar "Some") (EFieldAccess (EVar "plan") "ppStore"))) (fa "runKeyConfig" (EFieldAccess (EVar "plan") "ppKeyConfig")) (fa "runFiles" (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "record") "prFiles")) (EVar "omEmpty"))) (fa "runBodyLimit" (EApp (EVar "bodyLimitOfEnv") (ELit LUnit))) (fa "runTypeNames" (EVar "typeNames")) (fa "runFileList" (EFieldAccess (EVar "record") "prFiles")) (fa "runParsed" (EListLit)) (fa "runPrivy" (EVar "privy")) (fa "runSubjects" (EApp (EVar "subjectsOf") (EVar "privy"))) (fa "runBrought" (EApp (EVar "broughtNames") (EVar "part"))) (fa "runBroughtParsed" (EVar "omEmpty"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "start") (ERecordUpdate (EApp (EVar "startState") (EVar "facts")) ((fa "stStored" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recKey")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "kept"))) (fa "stIfaces" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recIface")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "kept"))) (fa "stEntryReads" (EFieldAccess (EVar "record") "prEntryReads"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "partFrom") (EVar "run")) (EVar "plan")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged")))) (EFieldAccess (EVar "run") "runSorted"))) (EVar "start"))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EVar "dir")) (ELit (LString "a changed module is not the one the part was planned from"))))))))
(DTypeSig true "attemptPart" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyFun (TyCon "PartPlan") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Bool"))))))
(DFunDef false "attemptPart" ((PVar "dir") (PVar "plan") (PVar "attempt")) (ELetGroup ((lgb "go" (clause ((PVar "rounds") (PVar "current")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "askedPath") (EVar "dir"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "whyPath") (EVar "dir"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "unservedPath") (EVar "dir"))) (ELit (LString ""))))) (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitTryTo") (EApp (EVar "saidPath") (EVar "dir")))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EVar "attempt") (EVar "current"))) (DoExpr (EApp (EVar "medakaUnitExit") (ELit (LInt 1)))) (DoExpr (EVar "False"))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "pid") (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "medakaUnitTried") (EVar "pid")) (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "toOption") (EApp (EVar "readFile") (EApp (EVar "saidPath") (EVar "dir"))))))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "partSaid") (EVar "plan")) (EVar "current")))) (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "current") "ppEntryText"))) (DoExpr (EVar "True"))) (EIf (EBinOp "<=" (EVar "pid") (ELit (LInt 0))) (EVar "False") (EMatch (EApp (EVar "readFile") (EApp (EVar "unservedPath") (EVar "dir"))) (arm (PCon "Ok" (PVar "mid")) ((GBool (EBinOp "/=" (EVar "mid") (ELit (LString ""))))) (EBlock (DoExpr (EApp (EVar "againUnserved") (EVar "mid"))) (DoExpr (EVar "False")))) (arm PWild () (EApp (EApp (EVar "widened") (EVar "rounds")) (EVar "current"))))))))))) (lgb "widened" (clause ((PVar "rounds") (PVar "current")) (EMatch (EApp (EApp (EVar "joining") (EVar "current")) (EApp (EVar "askedPath") (EVar "dir"))) (arm (PCon "Ok" (PCon "Some" (PVar "wider"))) ((GBool (EBinOp ">" (EVar "rounds") (ELit (LInt 1))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "wider"))) (arm (PCon "Ok" (PCon "Some" PWild)) () (EApp (EVar "whole") (EBinOp "++" (EBinOp "++" (ELit (LString "units still read what moved after ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "partRounds")))) (ELit (LString " attempts"))))) (arm (PCon "Ok" (PCon "None")) () (EMatch (EApp (EVar "readFile") (EApp (EVar "whyPath") (EVar "dir"))) (arm (PCon "Ok" (PVar "why")) ((GBool (EBinOp "/=" (EVar "why") (ELit (LString ""))))) (EApp (EVar "whole") (EVar "why"))) (arm PWild () (EVar "False")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "whole") (EVar "why")))))) (lgb "whole" (clause ((PVar "why")) (EBlock (DoExpr (EApp (EVar "wholeSaid") (EVar "why"))) (DoExpr (EVar "False")))))) (EApp (EApp (EVar "go") (EVar "partRounds")) (EVar "plan"))))
(DTypeSig false "joining" (TyFun (TyCon "PartPlan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PartPlan")))))))
(DFunDef false "joining" ((PVar "plan") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (EVar "omEmpty"))) (DoLet false false (PVar "asked") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "fileLines") (EVar "text")))) (EVar "omEmpty"))))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "asked")) (EApp (EVar "Ok") (EVar "None")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "recorded")))) (EVar "asked"))) (EApp (EVar "Err") (ELit (LString "a unit that read what moved is not in the record"))) (EIf (EBinOp ">" (EBinOp "+" (EApp (EVar "length") (EFieldAccess (EVar "plan") "ppChanged")) (EApp (EVar "length") (EVar "asked"))) (EVar "partWidest")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "length") (EVar "asked"))))) (ELit (LString " more units read what moved ("))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "asked")))) (ELit (LString "), and a part holds at most "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "partWidest")))) (ELit (LString "")))) (EApp (EVar "Ok") (EApp (EVar "Some") (ERecordUpdate (EVar "plan") ((fa "ppChanged" (EBinOp "++" (EFieldAccess (EVar "plan") "ppChanged") (EVar "asked"))))))))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "None")))))
(DTypeSig false "partSaid" (TyFun (TyCon "PartPlan") (TyFun (TyCon "PartPlan") (TyCon "String"))))
(DFunDef false "partSaid" ((PVar "plan") (PVar "lowered")) (EBlock (DoLet false false (PVar "changed") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EFieldAccess (EVar "plan") "ppChanged"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged"))))) (EFieldAccess (EVar "lowered") "ppChanged")) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EVar "changed"))) (ELit (LString " changed since the last emission, and no other unit is lowered again")))) (arm (PVar "readers") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EVar "changed"))) (ELit (LString " changed since the last emission; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "readers")))) (ELit (LString " read what moved and are lowered again, and no other unit is"))))))))
(DTypeSig false "partFrom" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "partFrom" ((PVar "run") (PVar "plan") (PVar "pending") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "state") (PVar "asked")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stStored")))) (EFieldAccess (EVar "plan") "ppChanged"))) (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (ELit (LString "a unit of the part took no key"))) (EIf (EApp (EVar "isEmpty") (EVar "asked")) (EApp (EApp (EApp (EVar "finishPart") (EVar "run")) (EVar "plan")) (EVar "state")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "askedPath") (EFieldAccess (EVar "run") "runDir"))) (EBinOp "++" (EApp (EVar "joinNl") (EVar "asked")) (ELit (LString "\n")))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (clause ((PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) (PVar "state0") (PVar "asked")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "==" (EFieldAccess (EVar "u") "recMid") (EVar "mid"))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits")) (arm (PCon "Some" (PVar "recorded")) () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoLet false false (PVar "state") (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "visible")))) (EVar "state0"))) (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoLet false false (PVar "next") (ELam ((PVar "after")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "after") "stIfaces")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "after") "stStored"))) (arm (PTuple (PCon "Some" (PVar "digest")) (PCon "Some" (PVar "now"))) ((GBool (EBinOp "==" (EVar "digest") (EFieldAccess (EVar "recorded") "recIface")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "run")) (EVar "plan")) (EVar "mid")) (EFieldAccess (EVar "recorded") "recKey")) (EVar "now")) (arm (PCon "Ok" (PVar "readers")) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "after")) (EBinOp "++" (EVar "readers") (EVar "asked")))) (arm (PCon "Err" (PVar "why")) () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " tells otherwise"))))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " hands every unit that sees it something else")))))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key") (EVar "weak")) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "handed"))) (PCon "Some" (PVar "k")) PWild) () (EApp (EVar "next") (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state")))) (arm (PTuple PWild PWild (PCon "Some" PWild)) () (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "the store does not hold what ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " sees"))))) (arm (PCon "Ok" (PVar "ready")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EVar "None")) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (EVar "next")) (EVar "ready"))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is lowered under no key"))))))))) (arm (PCon "None") () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is no unit of the last emission"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "pending")) (EVar "start")) (EListLit))))
(DTypeSig false "readersOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "readersOf" ((PVar "run") (PVar "plan") (PVar "mid") (PVar "was") (PVar "now")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) ((GBool (EBinOp "/=" (EVar "was") (EVar "now")))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "before")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "was"))) (DoLet false false (PTuple PWild PWild PWild (PVar "after")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "now"))) (DoExpr (EMatch (ETuple (EApp (EVar "readSealed") (EVar "before")) (EApp (EVar "readSealed") (EVar "after"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EBlock (DoLet false false (PVar "moved") (EApp (EApp (EVar "movedBodies") (EFieldAccess (EApp (EVar "handedOf") (EVar "a")) "handedBodies")) (EFieldAccess (EApp (EVar "handedOf") (EVar "b")) "handedBodies"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "moved")) (ELit (LInt 0))) (EApp (EVar "Ok") (EListLit)) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "moved")))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prEntryReads")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the entry ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prEntry"))) (ELit (LString " read what")))) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")) (EVar "None") (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "readsPath") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "moved")))) (EApp (EVar "fileLines") (EVar "text")))))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "asked")) (EApp (EVar "Ok") (EListLit)) (EBlock (DoLet false false (PVar "sees") (EApp (EFieldAccess (EVar "plan") "ppSees") (ELit LUnit))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "filter") (ELam ((PVar "reader")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "reader")) (EVar "sees")))))) (EVar "asked"))))))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the store does not hold what")))))))) (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EListLit))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "there is no store to say what"))))))
(DTypeSig false "movedBodies" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "movedBodies" ((PVar "was") (PVar "now")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "omFromPairs") (EVar "was")) (EVar "omEmpty"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "omFromPairs") (EVar "now")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "before")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "after"))))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "was")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "now"))))) (EVar "omEmpty")))))
(DTypeSig false "finishPart" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "finishPart" ((PVar "run") (PVar "plan") (PVar "state")) (EBlock (DoLet false false (PVar "record") (EFieldAccess (EVar "plan") "ppRecord")) (DoLet false false (PVar "units") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EFieldAccess (EVar "plan") "ppStore") "storeSources")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "source")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")))) (EMatch (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "mid") PWild PWild)) (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppLinks")) (arm (PCon "Some" (PTuple PWild (PVar "imports") (PVar "sees"))) () (ERecordUpdate (EVar "u") ((fa "recSource" (EVar "source")) (fa "recKey" (EVar "key")) (fa "recImports" (EVar "imports")) (fa "recSees" (EVar "sees"))))) (arm (PCon "None") () (ERecordUpdate (EVar "u") ((fa "recSource" (EVar "source")) (fa "recKey" (EVar "key"))))))) (arm PWild () (EVar "u")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writePartManifest") (EFieldAccess (EVar "run") "runDir")) (EVar "plan")) (EFieldAccess (EVar "state") "stStored")) (arm (PCon "Err" PWild) () (EApp (EVar "stageExit") (ELit (LInt 1)))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "now") (ERecordUpdate (EVar "record") ((fa "prUnits" (EVar "units")) (fa "prTypes" (EFieldAccess (EVar "run") "runTypeNames"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeRecord") (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EFieldAccess (EVar "plan") "ppSource")) (EVar "now")) (EApp (EVar "Some") (EFieldAccess (EVar "plan") "ppEntryText")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EFieldAccess (EVar "run") "runDir")) (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EVar "now")) (EFieldAccess (EVar "plan") "ppEntryText"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "planNamedIdentity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "broughtNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "LintWhen" true) (mem "PassConfig" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("tools" "emit_again") ((mem "againUnserved" false))))
(DUse false (UseGroup ("tools" "part_plan") ((mem "PartPlan" true) (mem "wholeSaid" false))))
(DUse false (UseGroup ("tools" "program_record") ((mem "UnitRecord" true) (mem "writeBase" false) (mem "someOf" false) (mem "writeRecord" false))))
(DUse false (UseGroup ("tools" "unit_emit") ((mem "lowerOne" false))))
(DUse false (UseGroup ("tools" "unit_keys") ((mem "weakKey" false) (mem "heldKey" false) (mem "storedUnit" false) (mem "withStored" false) (mem "withBodiesOf" false) (mem "readFor" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "importClosures" false) (mem "bodyLimitOfEnv" false) (mem "privyTo" false) (mem "subjectsOf" false) (mem "UnitRun" true) (mem "startState" false) (mem "sortedByClosure" false) (mem "UnitState" true) (mem "refuse" false) (mem "visibleTo" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "readSealed" false) (mem "readsPath" false) (mem "fileLines" false) (mem "storedFiles" false) (mem "attempted" false))))
(DUse false (UseGroup ("tools" "unit_told") ((mem "handedOf" false))))
(DExtern false "medakaUnitTryTo" (TyFun (TyCon "String") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitTried" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitExit" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DTypeSig false "partWidest" (TyCon "Int"))
(DFunDef false "partWidest" () (ELit (LInt 16)))
(DTypeSig false "partRounds" (TyCon "Int"))
(DFunDef false "partRounds" () (ELit (LInt 3)))
(DTypeSig false "askedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "askedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.asked"))))
(DTypeSig false "whyPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "whyPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.why"))))
(DTypeSig false "saidPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "saidPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.said"))))
(DTypeSig false "gaveUp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "gaveUp" ((PVar "dir") (PVar "why")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "whyPath") (EVar "dir"))) (EVar "why")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig false "unservedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unservedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/part.unserved"))))
(DTypeSig true "partUnserved" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "partUnserved" ((PVar "dir") (PVar "mid")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "unservedPath") (EVar "dir"))) (EVar "mid")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig true "emitRecorded" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitRecorded" ((PVar "dir") (PVar "plan")) (EMatch (EApp (EApp (EApp (EVar "writePartManifest") (EVar "dir")) (EVar "plan")) (EVar "omEmpty")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: no manifest written: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "units: no module changed since the last emission")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EVar "dir")) (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EFieldAccess (EVar "plan") "ppRecord")) (EFieldAccess (EVar "plan") "ppEntryText"))) (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "plan") "ppEntryText")))))))
(DTypeSig false "writePartManifest" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "writePartManifest" ((PVar "dir") (PVar "plan") (PVar "keys")) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EFieldAccess (EVar "plan") "ppStore")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "u") "recKey")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "keys"))))) (DoExpr (EVar "ll")))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/manifest")))) (EBinOp "++" (EApp (EVar "joinNl") (EVar "listed")) (ELit (LString "\n")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EApp (EMethodRef "debug") (EVar "reason")))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "typeModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typeModule" ((PVar "word")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "word")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "word"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "emitPart" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyCon "PassConfig") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "emitPart" ((PVar "dir") (PVar "plan") (PVar "config") (PVar "domain") (PVar "facts") (PVar "sources") (PVar "files") (PVar "units")) (EBlock (DoLet false false (PVar "record") (EFieldAccess (EVar "plan") "ppRecord")) (DoLet false false (PVar "srcName") (EFieldAccess (EVar "plan") "ppSource")) (DoLet false false (PVar "part") (EMatch (EApp (EVar "reverse") (EVar "units")) (arm (PCons PWild (PVar "others")) () (EApp (EVar "reverse") (EVar "others"))) (arm (PList) () (EListLit)))) (DoLet false false (PVar "asPlanned") (EApp (EApp (EDictApp "all") (ELam ((PVar "mid")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sources"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sources")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "plan") "ppStore") "storeSources")))) (EBinOp "==" (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "mid")))) (EVar "files")) (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "mid")))) (EFieldAccess (EVar "record") "prFiles")))))) (EFieldAccess (EVar "plan") "ppChanged"))) (DoLet false false (PVar "changed") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "plan") "ppChanged")) (EVar "omEmpty"))) (DoLet false false (PVar "keptNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "typeModule") (EVar "name"))) (EVar "changed"))))) (EFieldAccess (EVar "record") "prTypes"))) (DoLet false false (PVar "typeNames") (EBinOp "++" (EVar "keptNames") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "changed")) (EVar "decls") (EListLit)))) (EVar "part"))))) (EVar "omEmpty"))))) (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "record") "prFiles"))) (DoLet false false (PVar "planned") (EMatch (ETuple (EApp (EApp (EVar "planNamedIdentity") (EFieldAccess (EVar "record") "prTypes")) (EVar "files")) (EApp (EApp (EVar "planNamedIdentity") (EVar "typeNames")) (EVar "files"))) (arm (PTuple (PCon "Some" (PVar "before")) (PCon "Some" (PVar "now"))) ((GBool (EApp (EApp (EDictApp "all") (ELam ((PVar "name")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "before") "types")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "now") "types"))))) (EVar "keptNames")))) (EApp (EVar "Some") (EVar "now"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (EVar "planned") (arm (PCon "None") ((GBool (EVar "asPlanned"))) (EApp (EApp (EVar "gaveUp") (EVar "dir")) (ELit (LString "the types of the changed modules move the id of a type another module declares")))) (arm (PCon "Some" (PVar "identity")) ((GBool (EVar "asPlanned"))) (EBlock (DoLet false false (PVar "closures") (EApp (EApp (EVar "importClosures") (ELit (LString ""))) (EVar "part"))) (DoLet false false (PVar "privy") (EApp (EApp (EApp (EVar "privyTo") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "closures")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "part")))) (DoLet false false (PVar "run") (ERecordCreate "UnitRun" ((fa "runDir" (EVar "dir")) (fa "runRequirement" (EVar "RawUnchecked")) (fa "runProfile" (EVar "None")) (fa "runConfig" (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False")) (fa "lint" (EVar "LintNever"))))) (fa "runDomain" (EVar "domain")) (fa "runSource" (EVar "srcName")) (fa "runUnits" (EVar "part")) (fa "runEntry" (ELit (LString ""))) (fa "runIdentity" (EVar "identity")) (fa "runClosures" (EVar "closures")) (fa "runSorted" (EApp (EApp (EVar "sortedByClosure") (EVar "closures")) (EVar "part"))) (fa "runStore" (EApp (EVar "Some") (EFieldAccess (EVar "plan") "ppStore"))) (fa "runKeyConfig" (EFieldAccess (EVar "plan") "ppKeyConfig")) (fa "runFiles" (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "record") "prFiles")) (EVar "omEmpty"))) (fa "runBodyLimit" (EApp (EVar "bodyLimitOfEnv") (ELit LUnit))) (fa "runTypeNames" (EVar "typeNames")) (fa "runFileList" (EFieldAccess (EVar "record") "prFiles")) (fa "runParsed" (EListLit)) (fa "runPrivy" (EVar "privy")) (fa "runSubjects" (EApp (EVar "subjectsOf") (EVar "privy"))) (fa "runBrought" (EApp (EVar "broughtNames") (EVar "part"))) (fa "runBroughtParsed" (EVar "omEmpty"))))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "start") (ERecordUpdate (EApp (EVar "startState") (EVar "facts")) ((fa "stStored" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recKey")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "kept"))) (fa "stIfaces" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recIface")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "kept"))) (fa "stEntryReads" (EFieldAccess (EVar "record") "prEntryReads"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "partFrom") (EVar "run")) (EVar "plan")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged")))) (EFieldAccess (EVar "run") "runSorted"))) (EVar "start"))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EVar "dir")) (ELit (LString "a changed module is not the one the part was planned from"))))))))
(DTypeSig true "attemptPart" (TyFun (TyCon "String") (TyFun (TyCon "PartPlan") (TyFun (TyFun (TyCon "PartPlan") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Bool"))))))
(DFunDef false "attemptPart" ((PVar "dir") (PVar "plan") (PVar "attempt")) (ELetGroup ((lgb "go" (clause ((PVar "rounds") (PVar "current")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "askedPath") (EVar "dir"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "whyPath") (EVar "dir"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "unservedPath") (EVar "dir"))) (ELit (LString ""))))) (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitTryTo") (EApp (EVar "saidPath") (EVar "dir")))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EVar "attempt") (EVar "current"))) (DoExpr (EApp (EVar "medakaUnitExit") (ELit (LInt 1)))) (DoExpr (EVar "False"))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "pid") (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "medakaUnitTried") (EVar "pid")) (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "toOption") (EApp (EVar "readFile") (EApp (EVar "saidPath") (EVar "dir"))))))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "partSaid") (EVar "plan")) (EVar "current")))) (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "current") "ppEntryText"))) (DoExpr (EVar "True"))) (EIf (EBinOp "<=" (EVar "pid") (ELit (LInt 0))) (EVar "False") (EMatch (EApp (EVar "readFile") (EApp (EVar "unservedPath") (EVar "dir"))) (arm (PCon "Ok" (PVar "mid")) ((GBool (EBinOp "/=" (EVar "mid") (ELit (LString ""))))) (EBlock (DoExpr (EApp (EVar "againUnserved") (EVar "mid"))) (DoExpr (EVar "False")))) (arm PWild () (EApp (EApp (EVar "widened") (EVar "rounds")) (EVar "current"))))))))))) (lgb "widened" (clause ((PVar "rounds") (PVar "current")) (EMatch (EApp (EApp (EVar "joining") (EVar "current")) (EApp (EVar "askedPath") (EVar "dir"))) (arm (PCon "Ok" (PCon "Some" (PVar "wider"))) ((GBool (EBinOp ">" (EVar "rounds") (ELit (LInt 1))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "rounds") (ELit (LInt 1)))) (EVar "wider"))) (arm (PCon "Ok" (PCon "Some" PWild)) () (EApp (EVar "whole") (EBinOp "++" (EBinOp "++" (ELit (LString "units still read what moved after ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "partRounds")))) (ELit (LString " attempts"))))) (arm (PCon "Ok" (PCon "None")) () (EMatch (EApp (EVar "readFile") (EApp (EVar "whyPath") (EVar "dir"))) (arm (PCon "Ok" (PVar "why")) ((GBool (EBinOp "/=" (EVar "why") (ELit (LString ""))))) (EApp (EVar "whole") (EVar "why"))) (arm PWild () (EVar "False")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "whole") (EVar "why")))))) (lgb "whole" (clause ((PVar "why")) (EBlock (DoExpr (EApp (EVar "wholeSaid") (EVar "why"))) (DoExpr (EVar "False")))))) (EApp (EApp (EVar "go") (EVar "partRounds")) (EVar "plan"))))
(DTypeSig false "joining" (TyFun (TyCon "PartPlan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PartPlan")))))))
(DFunDef false "joining" ((PVar "plan") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (EVar "omEmpty"))) (DoLet false false (PVar "asked") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "fileLines") (EVar "text")))) (EVar "omEmpty"))))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "asked")) (EApp (EVar "Ok") (EVar "None")) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "recorded")))) (EVar "asked"))) (EApp (EVar "Err") (ELit (LString "a unit that read what moved is not in the record"))) (EIf (EBinOp ">" (EBinOp "+" (EApp (EMethodRef "length") (EFieldAccess (EVar "plan") "ppChanged")) (EApp (EMethodRef "length") (EVar "asked"))) (EVar "partWidest")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "length") (EVar "asked"))))) (ELit (LString " more units read what moved ("))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "asked")))) (ELit (LString "), and a part holds at most "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "partWidest")))) (ELit (LString "")))) (EApp (EVar "Ok") (EApp (EVar "Some") (ERecordUpdate (EVar "plan") ((fa "ppChanged" (EBinOp "++" (EFieldAccess (EVar "plan") "ppChanged") (EVar "asked"))))))))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "None")))))
(DTypeSig false "partSaid" (TyFun (TyCon "PartPlan") (TyFun (TyCon "PartPlan") (TyCon "String"))))
(DFunDef false "partSaid" ((PVar "plan") (PVar "lowered")) (EBlock (DoLet false false (PVar "changed") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EFieldAccess (EVar "plan") "ppChanged"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EFieldAccess (EVar "plan") "ppChanged"))))) (EFieldAccess (EVar "lowered") "ppChanged")) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EVar "changed"))) (ELit (LString " changed since the last emission, and no other unit is lowered again")))) (arm (PVar "readers") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EVar "changed"))) (ELit (LString " changed since the last emission; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "readers")))) (ELit (LString " read what moved and are lowered again, and no other unit is"))))))))
(DTypeSig false "partFrom" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "partFrom" ((PVar "run") (PVar "plan") (PVar "pending") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "state") (PVar "asked")) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stStored")))) (EFieldAccess (EVar "plan") "ppChanged"))) (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (ELit (LString "a unit of the part took no key"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "asked")) (EApp (EApp (EApp (EVar "finishPart") (EVar "run")) (EVar "plan")) (EVar "state")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "askedPath") (EFieldAccess (EVar "run") "runDir"))) (EBinOp "++" (EApp (EVar "joinNl") (EVar "asked")) (ELit (LString "\n")))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (clause ((PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) (PVar "state0") (PVar "asked")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "==" (EFieldAccess (EVar "u") "recMid") (EVar "mid"))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits")) (arm (PCon "Some" (PVar "recorded")) () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoLet false false (PVar "state") (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "visible")))) (EVar "state0"))) (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoLet false false (PVar "next") (ELam ((PVar "after")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "after") "stIfaces")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "after") "stStored"))) (arm (PTuple (PCon "Some" (PVar "digest")) (PCon "Some" (PVar "now"))) ((GBool (EBinOp "==" (EVar "digest") (EFieldAccess (EVar "recorded") "recIface")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "run")) (EVar "plan")) (EVar "mid")) (EFieldAccess (EVar "recorded") "recKey")) (EVar "now")) (arm (PCon "Ok" (PVar "readers")) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "after")) (EBinOp "++" (EVar "readers") (EVar "asked")))) (arm (PCon "Err" (PVar "why")) () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " tells otherwise"))))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " hands every unit that sees it something else")))))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key") (EVar "weak")) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "handed"))) (PCon "Some" (PVar "k")) PWild) () (EApp (EVar "next") (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state")))) (arm (PTuple PWild PWild (PCon "Some" PWild)) () (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "the store does not hold what ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " sees"))))) (arm (PCon "Ok" (PVar "ready")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EVar "None")) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (EVar "next")) (EVar "ready"))))) (arm PWild () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is lowered under no key"))))))))) (arm (PCon "None") () (EApp (EApp (EVar "gaveUp") (EFieldAccess (EVar "run") "runDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is no unit of the last emission"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "pending")) (EVar "start")) (EListLit))))
(DTypeSig false "readersOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "readersOf" ((PVar "run") (PVar "plan") (PVar "mid") (PVar "was") (PVar "now")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) ((GBool (EBinOp "/=" (EVar "was") (EVar "now")))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "before")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "was"))) (DoLet false false (PTuple PWild PWild PWild (PVar "after")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "now"))) (DoExpr (EMatch (ETuple (EApp (EVar "readSealed") (EVar "before")) (EApp (EVar "readSealed") (EVar "after"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EBlock (DoLet false false (PVar "moved") (EApp (EApp (EVar "movedBodies") (EFieldAccess (EApp (EVar "handedOf") (EVar "a")) "handedBodies")) (EFieldAccess (EApp (EVar "handedOf") (EVar "b")) "handedBodies"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "moved")) (ELit (LInt 0))) (EApp (EVar "Ok") (EListLit)) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "moved")))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prEntryReads")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the entry ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prEntry"))) (ELit (LString " read what")))) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")) (EVar "None") (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "readsPath") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "moved")))) (EApp (EVar "fileLines") (EVar "text")))))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))))) (EFieldAccess (EFieldAccess (EVar "plan") "ppRecord") "prUnits"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "asked")) (EApp (EVar "Ok") (EListLit)) (EBlock (DoLet false false (PVar "sees") (EApp (EFieldAccess (EVar "plan") "ppSees") (ELit LUnit))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "reader")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "reader")) (EVar "sees")))))) (EVar "asked"))))))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the store does not hold what")))))))) (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EListLit))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "there is no store to say what"))))))
(DTypeSig false "movedBodies" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "movedBodies" ((PVar "was") (PVar "now")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "omFromPairs") (EVar "was")) (EVar "omEmpty"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "omFromPairs") (EVar "now")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "before")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "after"))))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "was")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "now"))))) (EVar "omEmpty")))))
(DTypeSig false "finishPart" (TyFun (TyCon "UnitRun") (TyFun (TyCon "PartPlan") (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "finishPart" ((PVar "run") (PVar "plan") (PVar "state")) (EBlock (DoLet false false (PVar "record") (EFieldAccess (EVar "plan") "ppRecord")) (DoLet false false (PVar "units") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EFieldAccess (EVar "plan") "ppStore") "storeSources")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "source")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppChanged")))) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "mid") PWild PWild)) (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "u") "recMid")))) (EFieldAccess (EVar "plan") "ppLinks")) (arm (PCon "Some" (PTuple PWild (PVar "imports") (PVar "sees"))) () (ERecordUpdate (EVar "u") ((fa "recSource" (EVar "source")) (fa "recKey" (EVar "key")) (fa "recImports" (EVar "imports")) (fa "recSees" (EVar "sees"))))) (arm (PCon "None") () (ERecordUpdate (EVar "u") ((fa "recSource" (EVar "source")) (fa "recKey" (EVar "key"))))))) (arm PWild () (EVar "u")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writePartManifest") (EFieldAccess (EVar "run") "runDir")) (EVar "plan")) (EFieldAccess (EVar "state") "stStored")) (arm (PCon "Err" PWild) () (EApp (EVar "stageExit") (ELit (LInt 1)))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "now") (ERecordUpdate (EVar "record") ((fa "prUnits" (EVar "units")) (fa "prTypes" (EFieldAccess (EVar "run") "runTypeNames"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeRecord") (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EFieldAccess (EVar "plan") "ppSource")) (EVar "now")) (EApp (EVar "Some") (EFieldAccess (EVar "plan") "ppEntryText")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EFieldAccess (EVar "run") "runDir")) (EFieldAccess (EVar "plan") "ppStore")) (EFieldAccess (EVar "plan") "ppKeyConfig")) (EVar "now")) (EFieldAccess (EVar "plan") "ppEntryText"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))))))
