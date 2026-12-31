# META
source_lines=536
stages=DESUGAR,MARK
# SOURCE
-- The record a finished emission leaves in the store: every unit's source digest, key
-- and interface digest, the digest of each thing besides those that its key and its
-- closure are computed from (its imports, the modules it sees, its surface), the names
-- the program-wide identity was planned over, and the entry's IR.  A later run of the
-- program plans from it: which modules it need not hold the bodies of
-- (`tools.unit_bodies`), and which units alone it has to lower (`tools.part_plan`).
--
-- A record is filed under the path of its entry, so the first emission of a tree finds
-- none and emits the whole program, though its sources may be, but for an edit, those
-- another tree emitted.  So every emission that leaves a record also leaves it, with
-- the entry's IR, in its unit directory, under a name that says the compiler, the
-- configuration and the modules and holds no path (`writeBase`).  A build keeps the
-- pair with the binary it made, and hands the pair of the binary a tree was given to
-- that tree's emissions (`MEDAKA_UNIT_BASE`, a directory), which plan against it when
-- the store holds no record of their own (`baseRecord`).

import support.replace_file.{writeAllAtomically}
import frontend.ast.{Decl(..)}
import frontend.observed_decls.{ObservedParts, observedParts}
import frontend.visibility.{useModuleIds}
import list.{findMap, take}
import string.{endsWith, join, lines, split}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omInsert,
  omKeys,
  omLookup,
}
import support.util.{joinNl}
import types.interface_frame.{sha256Hex}
import frontend.decl_heads.{hasHeadBody}

import tools.unit_run.{
  importClosures, KeyConfig(..), unconfined, UnitRun(..), UnitState(..)
}
import tools.unit_store.{
  UnitStore(..), sealed, readSealed, attempted, plainField
}

-- One unit of a program record.
public export data UnitRecord = UnitRecord {
  recMid : String,
  recSource : String,
  recKey : String,
  recIface : String,
  -- The digest of the modules the module's source imports (`importsDigest`).
  recImports : String,
  -- The digest of the modules the unit sees (`seesDigest`).
  recSees : String,
  -- The digest of the module's surface (`surfaceDigest`); empty for the
  -- prelude's unit, which the loader does not hand over.
  recSurface : String,
}

-- A program record: the type names and the files the identity was planned
-- over, every unit but the entry in the program's order, and the entry's
-- module, source digest, the digest of its IR and the names its lowering
-- read.
public export data ProgramRecord = ProgramRecord {
  prTypes : List String,
  prFiles : List (String, String),
  prUnits : List UnitRecord,
  prEntry : String,
  prEntrySource : String,
  prEntryIr : String,
  prEntryReads : List String,
}

recordMagic : String
recordMagic = "mdk-prog-7"

-- The record file and the entry's IR file of the program whose units are
-- [mids], in order, under the configuration [keyConfig], whose entry the
-- emitter was handed as [srcName] and whose modules' trap sites carry [files].
-- One program has one record: the latest emission's.
export
recordFiles : UnitStore ->
  KeyConfig ->
  String ->
  List (String, String) ->
  List String ->
  (String, String)
recordFiles store keyConfig srcName files mids =
  let id =
    sha256Hex
      (joinNl
        ([recordMagic, store.storeCompiler, keyConfig.kcProgram, srcName]
          ++ map ((mid, file) => "\{mid}=\{file}") files
          ++ mids))
  ("\{store.storeDir}/prog-\{id}.rec", "\{store.storeDir}/prog-\{id}.ll")

-- The file that names the modules, in order, of the last emission of the
-- entry [srcName] under [keyConfig], whatever they were: what a run whose
-- modules have no record says of them is read from it.
export
lastPath : UnitStore -> KeyConfig -> String -> String
lastPath store keyConfig srcName =
  let id =
    sha256Hex
      (joinNl [recordMagic, store.storeCompiler, keyConfig.kcProgram, srcName])
  "\{store.storeDir}/prog-last-\{id}.mids"

-- The record file and the entry's IR file of such a pair in [dir].
baseFiles : String ->
  UnitStore ->
  KeyConfig ->
  List (String, String) ->
  List String ->
  (String, String)
baseFiles dir store keyConfig files mids =
  let id =
    sha256Hex
      (joinNl
        ([recordMagic, "base", store.storeCompiler, keyConfig.kcProgram]
          ++ map ((mid, file) => "\{mid}=\{file}") files
          ++ mids))
  ("\{dir}/base-\{id}.rec", "\{dir}/base-\{id}.ll")

-- The modules of [record], in order, entry last.
recordMids : ProgramRecord -> List String
recordMids record =
  map (u => (u : UnitRecord).recMid) record.prUnits ++ [record.prEntry]

-- Leave [record] and the entry's IR [entryIr] in the unit directory [dir] for
-- another tree.  It is a shortcut, as the record is: nothing here fails the
-- emission.
export
writeBase : String ->
  UnitStore ->
  KeyConfig ->
  ProgramRecord ->
  String ->
  <IO> Unit
writeBase dir store keyConfig record entryIr = match encodeRecord record
  None => ()
  Some body =>
    let (recPath, llPath) =
      baseFiles dir store keyConfig record.prFiles (recordMids record)
    attempted (writeAllAtomically [(llPath, entryIr), (recPath, sealed body)])

-- The record and entry IR at [paths], when both read and the record is of the
-- trap-site [files].
export
recordAt : (String, String) ->
  List (String, String) ->
  <IO> Option (ProgramRecord, String)
recordAt (recPath, llPath) files = match (
  andThen (readSealed recPath) decodeRecord,
  readFile llPath,
)
  (Some record, Ok entryText) if record.prFiles == files =>
    Some (record, entryText)
  _ => None

-- The pair the tree was handed for the modules [mids], when it holds one whose
-- entry IR is the text the record says: the two files were copied one by one.
export
baseRecord : UnitStore ->
  KeyConfig ->
  List (String, String) ->
  List String ->
  <IO> Option (ProgramRecord, String)
baseRecord store keyConfig files mids =
  let dir = optionOr "" (getEnv "MEDAKA_UNIT_BASE")
  let handed =
    if dir == "" then
      None
    else
      recordAt (baseFiles dir store keyConfig files mids) files
  match handed
    Some (record, entryText) if wholePair mids record entryText =>
      ePutStrLn
        "units: this tree has no record of an emission, and plans from the one handed to it"
      handed
    _ => None

-- The record the tree was handed (`MEDAKA_UNIT_BASE`), whatever its modules
-- are, when this compiler left it for units keyed as [keyConfig] keys them and
-- an entry with no profile, as a tree's build emits its own: its name says
-- so.  A program with no record of its own is forecast from it
-- (`bodiesWanted`): the scratch program of a `medaka test` run is mostly the
-- modules of the program the tree's build emitted, and so is another program
-- of the tree's project.  Only the units of the record are read, which a
-- profile is no part of.
handedRecord : UnitStore -> KeyConfig -> <IO> Option ProgramRecord
handedRecord store keyConfig =
  let dir = optionOr "" (getEnv "MEDAKA_UNIT_BASE")
  let named name = do
    record <- andThen (readSealed "\{dir}/\{name}") decodeRecord
    let (recPath, _) =
      baseFiles
        dir
        store
        (unconfined keyConfig)
        record.prFiles
        (recordMids record)
    if recPath == "\{dir}/\{name}" then Some record else None
  if dir == "" then
    None
  else
    findMap
      named
      (filter (endsWith ".rec") (optionOr [] (toOption (listDir dir))))

-- Whether [record] is of the modules [mids] and [entryText] the IR it names.
wholePair : List String -> ProgramRecord -> String -> Bool
wholePair mids record entryText =
  recordMids record == mids && sha256Hex entryText == record.prEntryIr

-- The digest of what another module reads of the declarations [decls] of
-- [mid] as the loader parsed them, without the signatures and the
-- constructors that stand alone (`frontend.observed_decls.observedParts`):
-- every declaration but the body of a function that has a signature, and but
-- what a reader is keyed on by its name.  [brought] is over the modules as
-- parsed too (`broughtNames`).  A module whose surface changed hands on something else in
-- its interface digest, so a run that finds one emits the whole program
-- without first trying a part.
export
surfaceDigest : OrdMap (List String) ->
  OrdMap Unit ->
  String ->
  List Decl ->
  String
surfaceDigest brought among mid decls =
  let parts : ObservedParts = observedParts brought among mid decls
  sha256Hex parts.opRest

-- The digest of the modules [decls] imports.
export
importsDigest : List Decl -> String
importsDigest decls = sha256Hex (joinNl (useModuleIds decls))

-- The digest of the modules [mid] sees among [closures] (`importClosures`).
export
seesDigest : OrdMap (OrdMap Unit) -> String -> String
seesDigest closures mid =
  sha256Hex (joinNl (omKeys (optionOr omEmpty (omLookup mid closures))))

-- A record as text, a row a line and a tab between fields; none when a field
-- holds a tab or a line break.
encodeRecord : ProgramRecord -> Option String
encodeRecord record =
  let rows =
    [[recordMagic]]
      ++ [["E", record.prEntry, record.prEntrySource, record.prEntryIr]]
      ++ map (name => ["T", name]) record.prTypes
      ++ map (name => ["R", name]) record.prEntryReads
      ++ map ((mid, file) => ["F", mid, file]) record.prFiles
      ++ map
        (u => [
          "U",
          u.recMid,
          u.recSource,
          u.recKey,
          u.recIface,
          u.recImports,
          u.recSees,
          u.recSurface,
        ])
        record.prUnits
  if all (all plainField) rows then
    Some (joinNl (map (join "\t") rows) ++ "\n")
  else
    None

decodeRecord : String -> Option ProgramRecord
decodeRecord text = match map (split "\t") (filter (/= "") (lines text))
  [magic] :: ["E", entry, source, ir] :: rest if magic == recordMagic =>
    let types =
      flatMap
        (row => match row
          ["T", name] => [name]
          _ => [])
        rest
    let files =
      flatMap
        (row => match row
          ["F", mid, file] => [(mid, file)]
          _ => [])
        rest
    let reads =
      flatMap
        (row => match row
          ["R", name] => [name]
          _ => [])
        rest
    let units =
      flatMap
        (row => match row
          ["U", mid, src, key, iface, imports, sees, surface] => [
            UnitRecord {
              recMid = mid,
              recSource = src,
              recKey = key,
              recIface = iface,
              recImports = imports,
              recSees = sees,
              recSurface = surface,
            },
          ]
          _ => [])
        rest
    if length types + length files + length reads + length units
      == length rest then
      Some ProgramRecord {
        prTypes = types,
        prFiles = files,
        prUnits = units,
        prEntry = entry,
        prEntrySource = source,
        prEntryIr = ir,
        prEntryReads = reads,
      }
    else
      None
  _ => None

-- Leave the record of the emission [state] ends, when the store holds every
-- unit but the entry's.  The record is a shortcut for a later run and its
-- absence costs that run its time, so nothing here fails the emission.
export
saveRecord : UnitRun -> UnitState -> <IO> Unit
saveRecord run state = match run.runStore
  None => ()
  Some store =>
    let others = filter ((mid, _) => mid /= run.runEntry) run.runUnits
    let (recPath, _) =
      recordFiles
        store
        run.runKeyConfig
        run.runSource
        run.runFileList
        (map fst run.runUnits)
    let last = match andThen (readSealed recPath) decodeRecord
      Some earlier => earlier.prUnits
      None => []
    -- The surface of a module whose source is the one last recorded is the
    -- one recorded with it.  A program with no record of its own, one whose
    -- modules are not those of the last emission, reads the record of that
    -- emission, whose modules are all but a few of this one's.
    let known =
      fold
        (acc (u : UnitRecord) =>
          omInsert "\{u.recMid}=\{u.recSource}" u.recSurface acc)
        omEmpty
        (lastSurfaces store run ++ last)
    let parsed =
      fold (acc (mid, decls) => omInsert mid decls acc) omEmpty run.runParsed
    let sees = importClosures run.runEntry run.runParsed
    let rows = filterMap (unitRecordOf run store state known parsed sees) others
    match movedSince last rows
      Some said => ePutStrLn said
      None => ()
    match omLookup run.runEntry store.storeSources
      Some source if state.stEntry /= "" && length rows == length others =>
        let record = ProgramRecord {
          prTypes = run.runTypeNames,
          prFiles = run.runFileList,
          prUnits = rows,
          prEntry = run.runEntry,
          prEntrySource = source,
          prEntryIr = sha256Hex state.stEntry,
          prEntryReads = state.stEntryReads,
        }
        writeRecord
          store
          run.runKeyConfig
          run.runSource
          record
          (Some state.stEntry)
        writeBase run.runDir store run.runKeyConfig record state.stEntry
      _ => ()

-- What an emission of the whole program says of its units [rows] against
-- those the last emission of the same modules recorded ([last]): how many have
-- another key, and which modules have another source or hand on another
-- interface digest.  A unit with another key was lowered again unless the
-- store held it, so this names what an emission's lowering was owed to.
-- Nothing when every key stands or nothing was recorded.
movedSince : List UnitRecord -> List UnitRecord -> Option String
movedSince last rows =
  let before =
    fold (acc (u : UnitRecord) => omInsert u.recMid u acc) omEmpty last
  let differing =
    pick =>
      filterMap
        ((u : UnitRecord) => match omLookup u.recMid before
          Some was if pick was /= pick u => Some u.recMid
          _ => None)
        rows
  let keys = differing ((u : UnitRecord) => u.recKey)
  if isEmpty keys then
    None
  else
    Some
      "units: \{debug (length keys)} of \{debug (length rows)} have another key than at the last emission; another source: \{someOf (differing ((u : UnitRecord) => u.recSource))}; another interface digest: \{someOf (differing ((u : UnitRecord) => u.recIface))}"

-- The first few of [names], and how many more there are.
export
someOf : List String -> String
someOf names =
  if isEmpty names then
    "none"
  else if length names <= 8 then
    join ", " names
  else
    "\{join ", " (take 8 names)} and \{debug (length names - 8)} more"

unitRecordOf : UnitRun ->
  UnitStore ->
  UnitState ->
  OrdMap String ->
  OrdMap (List Decl) ->
  OrdMap (OrdMap Unit) ->
  (String, List Decl) ->
  Option UnitRecord
unitRecordOf run store state known parsed sees (mid, decls) = match (
  omLookup mid store.storeSources,
  omLookup mid state.stStored,
  omLookup mid state.stIfaces,
)
  (Some source, Some key, Some iface) => Some
    UnitRecord {
      recMid = mid,
      recSource = source,
      recKey = key,
      recIface = iface,
      recImports = importsDigest (optionOr decls (omLookup mid parsed)),
      recSees = seesDigest sees mid,
      -- A module handed on as its heads is one the record that forecast it
      -- holds under this source (`lastSurfaces`), and its heads say nothing of
      -- its surface: no surface is recorded for it otherwise, and a plan that
      -- reads the record then emits the whole program.
      recSurface = match (
        omLookup "\{mid}=\{source}" known,
        omLookup mid parsed,
      )
        (Some surface, _) => surface
        (None, Some written) if not (any hasHeadBody written) =>
          surfaceDigest run.runBroughtParsed omEmpty mid written
        _ => "",
    }
  _ => None

-- Write [record], with the entry's IR when it is [entryIr] and not the file
-- already there.
export
writeRecord : UnitStore ->
  KeyConfig ->
  String ->
  ProgramRecord ->
  Option String ->
  <IO> Unit
writeRecord store keyConfig srcName record entryIr =
  let mids = recordMids record
  let (recPath, llPath) =
    recordFiles store keyConfig srcName record.prFiles mids
  match encodeRecord record
    None => ()
    Some body =>
      attempted
        (writeAllAtomically
          ((match entryIr
              Some text => [(llPath, text)]
              None => [])
            ++ [
              (recPath, sealed body),
              (lastPath store keyConfig srcName, joinNl mids ++ "\n"),
              (lastRecordPath store keyConfig srcName, sealed body),
              (sharedRecordPath store keyConfig record.prEntry, sealed body),
            ]))

-- A copy of the record of the last emission of the entry [srcName] under
-- [keyConfig], whatever its modules were: an emission of other modules has no
-- record of its own, and reads which units the store holds from this one
-- (`bodiesWanted`).
lastRecordPath : UnitStore -> KeyConfig -> String -> String
lastRecordPath store keyConfig srcName =
  let id =
    sha256Hex
      (joinNl [recordMagic, store.storeCompiler, keyConfig.kcProgram, srcName])
  "\{store.storeDir}/prog-last-\{id}.units"

-- `lastRecordPath` for a tree that has emitted nothing yet: the record of the
-- last emission, by any tree, of a program whose entry is the module [entry].
-- What is read from either is a forecast, or is taken for a module whose source
-- digest is the recorded one, so a record of another program costs time and
-- nothing else.
sharedRecordPath : UnitStore -> KeyConfig -> String -> String
sharedRecordPath store keyConfig entry =
  let id =
    sha256Hex
      (joinNl [
        recordMagic,
        "any tree",
        store.storeCompiler,
        keyConfig.kcProgram,
        entry,
      ])
  "\{store.storeDir}/prog-last-\{id}.units"

-- The record of the last emission of the entry [srcName], the module [entry]:
-- this tree's, or else any tree's.
lastRecordOf : UnitStore ->
  KeyConfig ->
  String ->
  String ->
  <IO> Option ProgramRecord
lastRecordOf store keyConfig srcName entry =
  match readSealed (lastRecordPath store keyConfig srcName)
    Some text => decodeRecord text
    None =>
      andThen (readSealed (sharedRecordPath store keyConfig entry)) decodeRecord

-- The units of the record an emission of [run]'s program is forecast from
-- (`forecastRecord`): the surface of each is the one a module of the same
-- source has in the program of [run].
lastSurfaces : UnitStore -> UnitRun -> <IO> List UnitRecord
lastSurfaces store run =
  match forecastRecord store run.runKeyConfig run.runSource run.runEntry
    Some earlier => earlier.prUnits
    None => []

-- The record `bodiesWanted` reads which units the store holds from: that of
-- the last emission of the entry, or else the one the tree was handed.
export
forecastRecord : UnitStore ->
  KeyConfig ->
  String ->
  String ->
  <IO> Option ProgramRecord
forecastRecord store keyConfig srcName entry =
  orElse
    (lastRecordOf store keyConfig srcName entry)
    (handedRecord store keyConfig)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "ObservedParts" false) (mem "observedParts" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "join" false) (mem "lines" false) (mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "importClosures" false) (mem "KeyConfig" true) (mem "unconfined" false) (mem "UnitRun" true) (mem "UnitState" true))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true) (mem "sealed" false) (mem "readSealed" false) (mem "attempted" false) (mem "plainField" false))))
(DData Public "UnitRecord" () ((variant "UnitRecord" (ConNamed (field "recMid" (TyCon "String")) (field "recSource" (TyCon "String")) (field "recKey" (TyCon "String")) (field "recIface" (TyCon "String")) (field "recImports" (TyCon "String")) (field "recSees" (TyCon "String")) (field "recSurface" (TyCon "String"))))) ())
(DData Public "ProgramRecord" () ((variant "ProgramRecord" (ConNamed (field "prTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "prFiles" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "prUnits" (TyApp (TyCon "List") (TyCon "UnitRecord"))) (field "prEntry" (TyCon "String")) (field "prEntrySource" (TyCon "String")) (field "prEntryIr" (TyCon "String")) (field "prEntryReads" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "recordMagic" (TyCon "String"))
(DFunDef false "recordMagic" () (ELit (LString "mdk-prog-7")))
(DTypeSig true "recordFiles" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "recordFiles" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (EVar "files"))) (EVar "mids"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".rec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".ll")))))))
(DTypeSig true "lastPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "lastPath" ((PVar "store") (PVar "keyConfig") (PVar "srcName")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".mids"))))))
(DTypeSig false "baseFiles" (TyFun (TyCon "String") (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "baseFiles" ((PVar "dir") (PVar "store") (PVar "keyConfig") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (EVar "recordMagic") (ELit (LString "base")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (EVar "files"))) (EVar "mids"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/base-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".rec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/base-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".ll")))))))
(DTypeSig false "recordMids" (TyFun (TyCon "ProgramRecord") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recordMids" ((PVar "record")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EVar "record") "prUnits")) (EListLit (EFieldAccess (EVar "record") "prEntry"))))
(DTypeSig true "writeBase" (TyFun (TyCon "String") (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "writeBase" ((PVar "dir") (PVar "store") (PVar "keyConfig") (PVar "record") (PVar "entryIr")) (EMatch (EApp (EVar "encodeRecord") (EVar "record")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "body")) () (EBlock (DoLet false false (PTuple (PVar "recPath") (PVar "llPath")) (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EVar "keyConfig")) (EFieldAccess (EVar "record") "prFiles")) (EApp (EVar "recordMids") (EVar "record")))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EVar "llPath") (EVar "entryIr")) (ETuple (EVar "recPath") (EApp (EVar "sealed") (EVar "body")))))))))))
(DTypeSig true "recordAt" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ProgramRecord") (TyCon "String")))))))
(DFunDef false "recordAt" ((PTuple (PVar "recPath") (PVar "llPath")) (PVar "files")) (EMatch (ETuple (EApp (EApp (EVar "andThen") (EApp (EVar "readSealed") (EVar "recPath"))) (EVar "decodeRecord")) (EApp (EVar "readFile") (EVar "llPath"))) (arm (PTuple (PCon "Some" (PVar "record")) (PCon "Ok" (PVar "entryText"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "record") "prFiles") (EVar "files")))) (EApp (EVar "Some") (ETuple (EVar "record") (EVar "entryText")))) (arm PWild () (EVar "None"))))
(DTypeSig true "baseRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ProgramRecord") (TyCon "String")))))))))
(DFunDef false "baseRecord" ((PVar "store") (PVar "keyConfig") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BASE"))))) (DoLet false false (PVar "handed") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "recordAt") (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EVar "keyConfig")) (EVar "files")) (EVar "mids"))) (EVar "files")))) (DoExpr (EMatch (EVar "handed") (arm (PCon "Some" (PTuple (PVar "record") (PVar "entryText"))) ((GBool (EApp (EApp (EApp (EVar "wholePair") (EVar "mids")) (EVar "record")) (EVar "entryText")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "units: this tree has no record of an emission, and plans from the one handed to it")))) (DoExpr (EVar "handed")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "handedRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))
(DFunDef false "handedRecord" ((PVar "store") (PVar "keyConfig")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BASE"))))) (DoLet false true (PVar "named") (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThen") (EApp (EVar "readSealed") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EVar "decodeRecord"))) (ELam ((PVar "record")) (ELet false (PTuple (PVar "recPath") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EApp (EVar "unconfined") (EVar "keyConfig"))) (EFieldAccess (EVar "record") "prFiles")) (EApp (EVar "recordMids") (EVar "record"))) (EIf (EBinOp "==" (EVar "recPath") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EApp (EVar "Some") (EVar "record")) (EVar "None"))))))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "findMap") (EVar "named")) (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".rec")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "toOption") (EApp (EVar "listDir") (EVar "dir"))))))))))
(DTypeSig false "wholePair" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "wholePair" ((PVar "mids") (PVar "record") (PVar "entryText")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "recordMids") (EVar "record")) (EVar "mids")) (EBinOp "==" (EApp (EVar "sha256Hex") (EVar "entryText")) (EFieldAccess (EVar "record") "prEntryIr"))))
(DTypeSig true "surfaceDigest" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "surfaceDigest" ((PVar "brought") (PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "parts") (EAnnot (EApp (EApp (EApp (EApp (EVar "observedParts") (EVar "brought")) (EVar "among")) (EVar "mid")) (EVar "decls")) (TyCon "ObservedParts"))) (DoExpr (EApp (EVar "sha256Hex") (EFieldAccess (EVar "parts") "opRest")))))
(DTypeSig true "importsDigest" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "importsDigest" ((PVar "decls")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "useModuleIds") (EVar "decls")))))
(DTypeSig true "seesDigest" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "seesDigest" ((PVar "closures") (PVar "mid")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))))))
(DTypeSig false "encodeRecord" (TyFun (TyCon "ProgramRecord") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "encodeRecord" ((PVar "record")) (EBlock (DoLet false false (PVar "rows") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EListLit (EVar "recordMagic"))) (EListLit (EListLit (ELit (LString "E")) (EFieldAccess (EVar "record") "prEntry") (EFieldAccess (EVar "record") "prEntrySource") (EFieldAccess (EVar "record") "prEntryIr")))) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EListLit (ELit (LString "T")) (EVar "name")))) (EFieldAccess (EVar "record") "prTypes"))) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EListLit (ELit (LString "R")) (EVar "name")))) (EFieldAccess (EVar "record") "prEntryReads"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EListLit (ELit (LString "F")) (EVar "mid") (EVar "file")))) (EFieldAccess (EVar "record") "prFiles"))) (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EListLit (ELit (LString "U")) (EFieldAccess (EVar "u") "recMid") (EFieldAccess (EVar "u") "recSource") (EFieldAccess (EVar "u") "recKey") (EFieldAccess (EVar "u") "recIface") (EFieldAccess (EVar "u") "recImports") (EFieldAccess (EVar "u") "recSees") (EFieldAccess (EVar "u") "recSurface")))) (EFieldAccess (EVar "record") "prUnits")))) (DoExpr (EIf (EApp (EApp (EVar "all") (EApp (EVar "all") (EVar "plainField"))) (EVar "rows")) (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EVar "join") (ELit (LString "\t")))) (EVar "rows"))) (ELit (LString "\n")))) (EVar "None")))))
(DTypeSig false "decodeRecord" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))
(DFunDef false "decodeRecord" ((PVar "text")) (EMatch (EApp (EApp (EVar "map") (EApp (EVar "split") (ELit (LString "\t")))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "lines") (EVar "text")))) (arm (PCons (PList (PVar "magic")) (PCons (PList (PLit (LString "E")) (PVar "entry") (PVar "source") (PVar "ir")) (PVar "rest"))) ((GBool (EBinOp "==" (EVar "magic") (EVar "recordMagic")))) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "T")) (PVar "name")) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "F")) (PVar "mid") (PVar "file")) () (EListLit (ETuple (EVar "mid") (EVar "file")))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "reads") (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "R")) (PVar "name")) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "units") (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "U")) (PVar "mid") (PVar "src") (PVar "key") (PVar "iface") (PVar "imports") (PVar "sees") (PVar "surface")) () (EListLit (ERecordCreate "UnitRecord" ((fa "recMid" (EVar "mid")) (fa "recSource" (EVar "src")) (fa "recKey" (EVar "key")) (fa "recIface" (EVar "iface")) (fa "recImports" (EVar "imports")) (fa "recSees" (EVar "sees")) (fa "recSurface" (EVar "surface")))))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "length") (EVar "types")) (EApp (EVar "length") (EVar "files"))) (EApp (EVar "length") (EVar "reads"))) (EApp (EVar "length") (EVar "units"))) (EApp (EVar "length") (EVar "rest"))) (EApp (EVar "Some") (ERecordCreate "ProgramRecord" ((fa "prTypes" (EVar "types")) (fa "prFiles" (EVar "files")) (fa "prUnits" (EVar "units")) (fa "prEntry" (EVar "entry")) (fa "prEntrySource" (EVar "source")) (fa "prEntryIr" (EVar "ir")) (fa "prEntryReads" (EVar "reads"))))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "saveRecord" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "saveRecord" ((PVar "run") (PVar "state")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "store")) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")))) (EFieldAccess (EVar "run") "runUnits"))) (DoLet false false (PTuple (PVar "recPath") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EFieldAccess (EVar "run") "runFileList")) (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "run") "runUnits")))) (DoLet false false (PVar "last") (EMatch (EApp (EApp (EVar "andThen") (EApp (EVar "readSealed") (EVar "recPath"))) (EVar "decodeRecord")) (arm (PCon "Some" (PVar "earlier")) () (EFieldAccess (EVar "earlier") "prUnits")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "recMid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "recSource"))) (ELit (LString "")))) (EFieldAccess (EVar "u") "recSurface")) (EVar "acc"))))) (EVar "omEmpty")) (EBinOp "++" (EApp (EApp (EVar "lastSurfaces") (EVar "store")) (EVar "run")) (EVar "last")))) (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "decls")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "run") "runParsed"))) (DoLet false false (PVar "sees") (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "run") "runEntry")) (EFieldAccess (EVar "run") "runParsed"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unitRecordOf") (EVar "run")) (EVar "store")) (EVar "state")) (EVar "known")) (EVar "parsed")) (EVar "sees"))) (EVar "others"))) (DoExpr (EMatch (EApp (EApp (EVar "movedSince") (EVar "last")) (EVar "rows")) (arm (PCon "Some" (PVar "said")) () (EApp (EVar "ePutStrLn") (EVar "said"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "run") "runEntry")) (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "Some" (PVar "source")) ((GBool (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "state") "stEntry") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "length") (EVar "rows")) (EApp (EVar "length") (EVar "others")))))) (EBlock (DoLet false false (PVar "record") (ERecordCreate "ProgramRecord" ((fa "prTypes" (EFieldAccess (EVar "run") "runTypeNames")) (fa "prFiles" (EFieldAccess (EVar "run") "runFileList")) (fa "prUnits" (EVar "rows")) (fa "prEntry" (EFieldAccess (EVar "run") "runEntry")) (fa "prEntrySource" (EVar "source")) (fa "prEntryIr" (EApp (EVar "sha256Hex") (EFieldAccess (EVar "state") "stEntry"))) (fa "prEntryReads" (EFieldAccess (EVar "state") "stEntryReads"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeRecord") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EVar "record")) (EApp (EVar "Some") (EFieldAccess (EVar "state") "stEntry")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EFieldAccess (EVar "run") "runDir")) (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EVar "record")) (EFieldAccess (EVar "state") "stEntry"))))) (arm PWild () (ELit LUnit))))))))
(DTypeSig false "movedSince" (TyFun (TyApp (TyCon "List") (TyCon "UnitRecord")) (TyFun (TyApp (TyCon "List") (TyCon "UnitRecord")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "movedSince" ((PVar "last") (PVar "rows")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EVar "u")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "last"))) (DoLet false false (PVar "differing") (ELam ((PVar "pick")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "before")) (arm (PCon "Some" (PVar "was")) ((GBool (EBinOp "/=" (EApp (EVar "pick") (EVar "was")) (EApp (EVar "pick") (EVar "u"))))) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid"))) (arm PWild () (EVar "None")))))) (EVar "rows")))) (DoLet false false (PVar "keys") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recKey"))))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "keys")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "length") (EVar "keys"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "length") (EVar "rows"))))) (ELit (LString " have another key than at the last emission; another source: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recSource"))))))) (ELit (LString "; another interface digest: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recIface"))))))) (ELit (LString ""))))))))
(DTypeSig true "someOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "someOf" ((PVar "names")) (EIf (EApp (EVar "isEmpty") (EVar "names")) (ELit (LString "none")) (EIf (EBinOp "<=" (EApp (EVar "length") (EVar "names")) (ELit (LInt 8))) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (ELit (LInt 8))) (EVar "names"))))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EBinOp "-" (EApp (EVar "length") (EVar "names")) (ELit (LInt 8)))))) (ELit (LString " more"))))))
(DTypeSig false "unitRecordOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitStore") (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "Option") (TyCon "UnitRecord"))))))))))
(DFunDef false "unitRecordOf" ((PVar "run") (PVar "store") (PVar "state") (PVar "known") (PVar "parsed") (PVar "sees") (PTuple (PVar "mid") (PVar "decls"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stIfaces"))) (arm (PTuple (PCon "Some" (PVar "source")) (PCon "Some" (PVar "key")) (PCon "Some" (PVar "iface"))) () (EApp (EVar "Some") (ERecordCreate "UnitRecord" ((fa "recMid" (EVar "mid")) (fa "recSource" (EVar "source")) (fa "recKey" (EVar "key")) (fa "recIface" (EVar "iface")) (fa "recImports" (EApp (EVar "importsDigest") (EApp (EApp (EVar "optionOr") (EVar "decls")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "parsed"))))) (fa "recSees" (EApp (EApp (EVar "seesDigest") (EVar "sees")) (EVar "mid"))) (fa "recSurface" (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString "")))) (EVar "known")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "parsed"))) (arm (PTuple (PCon "Some" (PVar "surface")) PWild) () (EVar "surface")) (arm (PTuple (PCon "None") (PCon "Some" (PVar "written"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "hasHeadBody")) (EVar "written"))))) (EApp (EApp (EApp (EApp (EVar "surfaceDigest") (EFieldAccess (EVar "run") "runBroughtParsed")) (EVar "omEmpty")) (EVar "mid")) (EVar "written"))) (arm PWild () (ELit (LString ""))))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "writeRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "ProgramRecord") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "writeRecord" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "record") (PVar "entryIr")) (EBlock (DoLet false false (PVar "mids") (EApp (EVar "recordMids") (EVar "record"))) (DoLet false false (PTuple (PVar "recPath") (PVar "llPath")) (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EFieldAccess (EVar "record") "prFiles")) (EVar "mids"))) (DoExpr (EMatch (EApp (EVar "encodeRecord") (EVar "record")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "body")) () (EApp (EVar "attempted") (EApp (EVar "writeAllAtomically") (EBinOp "++" (EMatch (EVar "entryIr") (arm (PCon "Some" (PVar "text")) () (EListLit (ETuple (EVar "llPath") (EVar "text")))) (arm (PCon "None") () (EListLit))) (EListLit (ETuple (EVar "recPath") (EApp (EVar "sealed") (EVar "body"))) (ETuple (EApp (EApp (EApp (EVar "lastPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EBinOp "++" (EApp (EVar "joinNl") (EVar "mids")) (ELit (LString "\n")))) (ETuple (EApp (EApp (EApp (EVar "lastRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EApp (EVar "sealed") (EVar "body"))) (ETuple (EApp (EApp (EApp (EVar "sharedRecordPath") (EVar "store")) (EVar "keyConfig")) (EFieldAccess (EVar "record") "prEntry")) (EApp (EVar "sealed") (EVar "body"))))))))))))
(DTypeSig false "lastRecordPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "lastRecordPath" ((PVar "store") (PVar "keyConfig") (PVar "srcName")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".units"))))))
(DTypeSig false "sharedRecordPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "sharedRecordPath" ((PVar "store") (PVar "keyConfig") (PVar "entry")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (ELit (LString "any tree")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "entry"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".units"))))))
(DTypeSig false "lastRecordOf" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))))
(DFunDef false "lastRecordOf" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "entry")) (EMatch (EApp (EVar "readSealed") (EApp (EApp (EApp (EVar "lastRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "decodeRecord") (EVar "text"))) (arm (PCon "None") () (EApp (EApp (EVar "andThen") (EApp (EVar "readSealed") (EApp (EApp (EApp (EVar "sharedRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "entry")))) (EVar "decodeRecord")))))
(DTypeSig false "lastSurfaces" (TyFun (TyCon "UnitStore") (TyFun (TyCon "UnitRun") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "UnitRecord"))))))
(DFunDef false "lastSurfaces" ((PVar "store") (PVar "run")) (EMatch (EApp (EApp (EApp (EApp (EVar "forecastRecord") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EFieldAccess (EVar "run") "runEntry")) (arm (PCon "Some" (PVar "earlier")) () (EFieldAccess (EVar "earlier") "prUnits")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "forecastRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))))
(DFunDef false "forecastRecord" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "entry")) (EApp (EApp (EVar "orElse") (EApp (EApp (EApp (EApp (EVar "lastRecordOf") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "entry"))) (EApp (EApp (EVar "handedRecord") (EVar "store")) (EVar "keyConfig"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "ObservedParts" false) (mem "observedParts" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "join" false) (mem "lines" false) (mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "importClosures" false) (mem "KeyConfig" true) (mem "unconfined" false) (mem "UnitRun" true) (mem "UnitState" true))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true) (mem "sealed" false) (mem "readSealed" false) (mem "attempted" false) (mem "plainField" false))))
(DData Public "UnitRecord" () ((variant "UnitRecord" (ConNamed (field "recMid" (TyCon "String")) (field "recSource" (TyCon "String")) (field "recKey" (TyCon "String")) (field "recIface" (TyCon "String")) (field "recImports" (TyCon "String")) (field "recSees" (TyCon "String")) (field "recSurface" (TyCon "String"))))) ())
(DData Public "ProgramRecord" () ((variant "ProgramRecord" (ConNamed (field "prTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "prFiles" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "prUnits" (TyApp (TyCon "List") (TyCon "UnitRecord"))) (field "prEntry" (TyCon "String")) (field "prEntrySource" (TyCon "String")) (field "prEntryIr" (TyCon "String")) (field "prEntryReads" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "recordMagic" (TyCon "String"))
(DFunDef false "recordMagic" () (ELit (LString "mdk-prog-7")))
(DTypeSig true "recordFiles" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "recordFiles" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (EVar "files"))) (EVar "mids"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".rec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".ll")))))))
(DTypeSig true "lastPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "lastPath" ((PVar "store") (PVar "keyConfig") (PVar "srcName")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".mids"))))))
(DTypeSig false "baseFiles" (TyFun (TyCon "String") (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "baseFiles" ((PVar "dir") (PVar "store") (PVar "keyConfig") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (EVar "recordMagic") (ELit (LString "base")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (EVar "files"))) (EVar "mids"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/base-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".rec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/base-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".ll")))))))
(DTypeSig false "recordMids" (TyFun (TyCon "ProgramRecord") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recordMids" ((PVar "record")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EVar "record") "prUnits")) (EListLit (EFieldAccess (EVar "record") "prEntry"))))
(DTypeSig true "writeBase" (TyFun (TyCon "String") (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "writeBase" ((PVar "dir") (PVar "store") (PVar "keyConfig") (PVar "record") (PVar "entryIr")) (EMatch (EApp (EVar "encodeRecord") (EVar "record")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "body")) () (EBlock (DoLet false false (PTuple (PVar "recPath") (PVar "llPath")) (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EVar "keyConfig")) (EFieldAccess (EVar "record") "prFiles")) (EApp (EVar "recordMids") (EVar "record")))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EVar "llPath") (EVar "entryIr")) (ETuple (EVar "recPath") (EApp (EVar "sealed") (EVar "body")))))))))))
(DTypeSig true "recordAt" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ProgramRecord") (TyCon "String")))))))
(DFunDef false "recordAt" ((PTuple (PVar "recPath") (PVar "llPath")) (PVar "files")) (EMatch (ETuple (EApp (EApp (EMethodRef "andThen") (EApp (EVar "readSealed") (EVar "recPath"))) (EVar "decodeRecord")) (EApp (EVar "readFile") (EVar "llPath"))) (arm (PTuple (PCon "Some" (PVar "record")) (PCon "Ok" (PVar "entryText"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "record") "prFiles") (EVar "files")))) (EApp (EVar "Some") (ETuple (EVar "record") (EVar "entryText")))) (arm PWild () (EVar "None"))))
(DTypeSig true "baseRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ProgramRecord") (TyCon "String")))))))))
(DFunDef false "baseRecord" ((PVar "store") (PVar "keyConfig") (PVar "files") (PVar "mids")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BASE"))))) (DoLet false false (PVar "handed") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "recordAt") (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EVar "keyConfig")) (EVar "files")) (EVar "mids"))) (EVar "files")))) (DoExpr (EMatch (EVar "handed") (arm (PCon "Some" (PTuple (PVar "record") (PVar "entryText"))) ((GBool (EApp (EApp (EApp (EVar "wholePair") (EVar "mids")) (EVar "record")) (EVar "entryText")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "units: this tree has no record of an emission, and plans from the one handed to it")))) (DoExpr (EVar "handed")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "handedRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))
(DFunDef false "handedRecord" ((PVar "store") (PVar "keyConfig")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BASE"))))) (DoLet false true (PVar "named") (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "readSealed") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EVar "decodeRecord"))) (ELam ((PVar "record")) (ELet false (PTuple (PVar "recPath") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "baseFiles") (EVar "dir")) (EVar "store")) (EApp (EVar "unconfined") (EVar "keyConfig"))) (EFieldAccess (EVar "record") "prFiles")) (EApp (EVar "recordMids") (EVar "record"))) (EIf (EBinOp "==" (EVar "recPath") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EApp (EVar "Some") (EVar "record")) (EVar "None"))))))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "findMap") (EVar "named")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".rec")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "toOption") (EApp (EVar "listDir") (EVar "dir"))))))))))
(DTypeSig false "wholePair" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "wholePair" ((PVar "mids") (PVar "record") (PVar "entryText")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "recordMids") (EVar "record")) (EVar "mids")) (EBinOp "==" (EApp (EVar "sha256Hex") (EVar "entryText")) (EFieldAccess (EVar "record") "prEntryIr"))))
(DTypeSig true "surfaceDigest" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "surfaceDigest" ((PVar "brought") (PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "parts") (EAnnot (EApp (EApp (EApp (EApp (EVar "observedParts") (EVar "brought")) (EVar "among")) (EVar "mid")) (EVar "decls")) (TyCon "ObservedParts"))) (DoExpr (EApp (EVar "sha256Hex") (EFieldAccess (EVar "parts") "opRest")))))
(DTypeSig true "importsDigest" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "importsDigest" ((PVar "decls")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "useModuleIds") (EVar "decls")))))
(DTypeSig true "seesDigest" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "seesDigest" ((PVar "closures") (PVar "mid")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))))))
(DTypeSig false "encodeRecord" (TyFun (TyCon "ProgramRecord") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "encodeRecord" ((PVar "record")) (EBlock (DoLet false false (PVar "rows") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EListLit (EVar "recordMagic"))) (EListLit (EListLit (ELit (LString "E")) (EFieldAccess (EVar "record") "prEntry") (EFieldAccess (EVar "record") "prEntrySource") (EFieldAccess (EVar "record") "prEntryIr")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EListLit (ELit (LString "T")) (EVar "name")))) (EFieldAccess (EVar "record") "prTypes"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EListLit (ELit (LString "R")) (EVar "name")))) (EFieldAccess (EVar "record") "prEntryReads"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "file"))) (EListLit (ELit (LString "F")) (EVar "mid") (EVar "file")))) (EFieldAccess (EVar "record") "prFiles"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EListLit (ELit (LString "U")) (EFieldAccess (EVar "u") "recMid") (EFieldAccess (EVar "u") "recSource") (EFieldAccess (EVar "u") "recKey") (EFieldAccess (EVar "u") "recIface") (EFieldAccess (EVar "u") "recImports") (EFieldAccess (EVar "u") "recSees") (EFieldAccess (EVar "u") "recSurface")))) (EFieldAccess (EVar "record") "prUnits")))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (EApp (EDictApp "all") (EVar "plainField"))) (EVar "rows")) (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EVar "join") (ELit (LString "\t")))) (EVar "rows"))) (ELit (LString "\n")))) (EVar "None")))))
(DTypeSig false "decodeRecord" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))
(DFunDef false "decodeRecord" ((PVar "text")) (EMatch (EApp (EApp (EMethodRef "map") (EApp (EVar "split") (ELit (LString "\t")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "lines") (EVar "text")))) (arm (PCons (PList (PVar "magic")) (PCons (PList (PLit (LString "E")) (PVar "entry") (PVar "source") (PVar "ir")) (PVar "rest"))) ((GBool (EBinOp "==" (EVar "magic") (EVar "recordMagic")))) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "T")) (PVar "name")) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "files") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "F")) (PVar "mid") (PVar "file")) () (EListLit (ETuple (EVar "mid") (EVar "file")))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "reads") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "R")) (PVar "name")) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoLet false false (PVar "units") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PList (PLit (LString "U")) (PVar "mid") (PVar "src") (PVar "key") (PVar "iface") (PVar "imports") (PVar "sees") (PVar "surface")) () (EListLit (ERecordCreate "UnitRecord" ((fa "recMid" (EVar "mid")) (fa "recSource" (EVar "src")) (fa "recKey" (EVar "key")) (fa "recIface" (EVar "iface")) (fa "recImports" (EVar "imports")) (fa "recSees" (EVar "sees")) (fa "recSurface" (EVar "surface")))))) (arm PWild () (EListLit))))) (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EMethodRef "length") (EVar "types")) (EApp (EMethodRef "length") (EVar "files"))) (EApp (EMethodRef "length") (EVar "reads"))) (EApp (EMethodRef "length") (EVar "units"))) (EApp (EMethodRef "length") (EVar "rest"))) (EApp (EVar "Some") (ERecordCreate "ProgramRecord" ((fa "prTypes" (EVar "types")) (fa "prFiles" (EVar "files")) (fa "prUnits" (EVar "units")) (fa "prEntry" (EVar "entry")) (fa "prEntrySource" (EVar "source")) (fa "prEntryIr" (EVar "ir")) (fa "prEntryReads" (EVar "reads"))))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "saveRecord" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "saveRecord" ((PVar "run") (PVar "state")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "store")) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")))) (EFieldAccess (EVar "run") "runUnits"))) (DoLet false false (PTuple (PVar "recPath") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EFieldAccess (EVar "run") "runFileList")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "run") "runUnits")))) (DoLet false false (PVar "last") (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EVar "readSealed") (EVar "recPath"))) (EVar "decodeRecord")) (arm (PCon "Some" (PVar "earlier")) () (EFieldAccess (EVar "earlier") "prUnits")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "recMid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "recSource"))) (ELit (LString "")))) (EFieldAccess (EVar "u") "recSurface")) (EVar "acc"))))) (EVar "omEmpty")) (EBinOp "++" (EApp (EApp (EVar "lastSurfaces") (EVar "store")) (EVar "run")) (EVar "last")))) (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "decls")) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EVar "run") "runParsed"))) (DoLet false false (PVar "sees") (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "run") "runEntry")) (EFieldAccess (EVar "run") "runParsed"))) (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unitRecordOf") (EVar "run")) (EVar "store")) (EVar "state")) (EVar "known")) (EVar "parsed")) (EVar "sees"))) (EVar "others"))) (DoExpr (EMatch (EApp (EApp (EVar "movedSince") (EVar "last")) (EVar "rows")) (arm (PCon "Some" (PVar "said")) () (EApp (EVar "ePutStrLn") (EVar "said"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "run") "runEntry")) (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "Some" (PVar "source")) ((GBool (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "state") "stEntry") (ELit (LString ""))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "rows")) (EApp (EMethodRef "length") (EVar "others")))))) (EBlock (DoLet false false (PVar "record") (ERecordCreate "ProgramRecord" ((fa "prTypes" (EFieldAccess (EVar "run") "runTypeNames")) (fa "prFiles" (EFieldAccess (EVar "run") "runFileList")) (fa "prUnits" (EVar "rows")) (fa "prEntry" (EFieldAccess (EVar "run") "runEntry")) (fa "prEntrySource" (EVar "source")) (fa "prEntryIr" (EApp (EVar "sha256Hex") (EFieldAccess (EVar "state") "stEntry"))) (fa "prEntryReads" (EFieldAccess (EVar "state") "stEntryReads"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeRecord") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EVar "record")) (EApp (EVar "Some") (EFieldAccess (EVar "state") "stEntry")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "writeBase") (EFieldAccess (EVar "run") "runDir")) (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EVar "record")) (EFieldAccess (EVar "state") "stEntry"))))) (arm PWild () (ELit LUnit))))))))
(DTypeSig false "movedSince" (TyFun (TyApp (TyCon "List") (TyCon "UnitRecord")) (TyFun (TyApp (TyCon "List") (TyCon "UnitRecord")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "movedSince" ((PVar "last") (PVar "rows")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EVar "u")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "last"))) (DoLet false false (PVar "differing") (ELam ((PVar "pick")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "before")) (arm (PCon "Some" (PVar "was")) ((GBool (EBinOp "/=" (EApp (EVar "pick") (EVar "was")) (EApp (EVar "pick") (EVar "u"))))) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid"))) (arm PWild () (EVar "None")))))) (EVar "rows")))) (DoLet false false (PVar "keys") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recKey"))))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "keys")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "length") (EVar "keys"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "length") (EVar "rows"))))) (ELit (LString " have another key than at the last emission; another source: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recSource"))))))) (ELit (LString "; another interface digest: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EVar "differing") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EFieldAccess (EVar "u") "recIface"))))))) (ELit (LString ""))))))))
(DTypeSig true "someOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "someOf" ((PVar "names")) (EIf (EApp (EMethodRef "isEmpty") (EVar "names")) (ELit (LString "none")) (EIf (EBinOp "<=" (EApp (EMethodRef "length") (EVar "names")) (ELit (LInt 8))) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (ELit (LInt 8))) (EVar "names"))))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EBinOp "-" (EApp (EMethodRef "length") (EVar "names")) (ELit (LInt 8)))))) (ELit (LString " more"))))))
(DTypeSig false "unitRecordOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitStore") (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "Option") (TyCon "UnitRecord"))))))))))
(DFunDef false "unitRecordOf" ((PVar "run") (PVar "store") (PVar "state") (PVar "known") (PVar "parsed") (PVar "sees") (PTuple (PVar "mid") (PVar "decls"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stIfaces"))) (arm (PTuple (PCon "Some" (PVar "source")) (PCon "Some" (PVar "key")) (PCon "Some" (PVar "iface"))) () (EApp (EVar "Some") (ERecordCreate "UnitRecord" ((fa "recMid" (EVar "mid")) (fa "recSource" (EVar "source")) (fa "recKey" (EVar "key")) (fa "recIface" (EVar "iface")) (fa "recImports" (EApp (EVar "importsDigest") (EApp (EApp (EVar "optionOr") (EVar "decls")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "parsed"))))) (fa "recSees" (EApp (EApp (EVar "seesDigest") (EVar "sees")) (EVar "mid"))) (fa "recSurface" (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString "")))) (EVar "known")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "parsed"))) (arm (PTuple (PCon "Some" (PVar "surface")) PWild) () (EVar "surface")) (arm (PTuple (PCon "None") (PCon "Some" (PVar "written"))) ((GBool (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "hasHeadBody")) (EVar "written"))))) (EApp (EApp (EApp (EApp (EVar "surfaceDigest") (EFieldAccess (EVar "run") "runBroughtParsed")) (EVar "omEmpty")) (EVar "mid")) (EVar "written"))) (arm PWild () (ELit (LString ""))))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "writeRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "ProgramRecord") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "writeRecord" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "record") (PVar "entryIr")) (EBlock (DoLet false false (PVar "mids") (EApp (EVar "recordMids") (EVar "record"))) (DoLet false false (PTuple (PVar "recPath") (PVar "llPath")) (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EFieldAccess (EVar "record") "prFiles")) (EVar "mids"))) (DoExpr (EMatch (EApp (EVar "encodeRecord") (EVar "record")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "body")) () (EApp (EVar "attempted") (EApp (EVar "writeAllAtomically") (EBinOp "++" (EMatch (EVar "entryIr") (arm (PCon "Some" (PVar "text")) () (EListLit (ETuple (EVar "llPath") (EVar "text")))) (arm (PCon "None") () (EListLit))) (EListLit (ETuple (EVar "recPath") (EApp (EVar "sealed") (EVar "body"))) (ETuple (EApp (EApp (EApp (EVar "lastPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EBinOp "++" (EApp (EVar "joinNl") (EVar "mids")) (ELit (LString "\n")))) (ETuple (EApp (EApp (EApp (EVar "lastRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EApp (EVar "sealed") (EVar "body"))) (ETuple (EApp (EApp (EApp (EVar "sharedRecordPath") (EVar "store")) (EVar "keyConfig")) (EFieldAccess (EVar "record") "prEntry")) (EApp (EVar "sealed") (EVar "body"))))))))))))
(DTypeSig false "lastRecordPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "lastRecordPath" ((PVar "store") (PVar "keyConfig") (PVar "srcName")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "srcName"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".units"))))))
(DTypeSig false "sharedRecordPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "sharedRecordPath" ((PVar "store") (PVar "keyConfig") (PVar "entry")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EVar "recordMagic") (ELit (LString "any tree")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "keyConfig") "kcProgram") (EVar "entry"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/prog-last-"))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ".units"))))))
(DTypeSig false "lastRecordOf" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))))
(DFunDef false "lastRecordOf" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "entry")) (EMatch (EApp (EVar "readSealed") (EApp (EApp (EApp (EVar "lastRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "decodeRecord") (EVar "text"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "andThen") (EApp (EVar "readSealed") (EApp (EApp (EApp (EVar "sharedRecordPath") (EVar "store")) (EVar "keyConfig")) (EVar "entry")))) (EVar "decodeRecord")))))
(DTypeSig false "lastSurfaces" (TyFun (TyCon "UnitStore") (TyFun (TyCon "UnitRun") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "UnitRecord"))))))
(DFunDef false "lastSurfaces" ((PVar "store") (PVar "run")) (EMatch (EApp (EApp (EApp (EApp (EVar "forecastRecord") (EVar "store")) (EFieldAccess (EVar "run") "runKeyConfig")) (EFieldAccess (EVar "run") "runSource")) (EFieldAccess (EVar "run") "runEntry")) (arm (PCon "Some" (PVar "earlier")) () (EFieldAccess (EVar "earlier") "prUnits")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "forecastRecord" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ProgramRecord"))))))))
(DFunDef false "forecastRecord" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "entry")) (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EApp (EApp (EVar "lastRecordOf") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "entry"))) (EApp (EApp (EVar "handedRecord") (EVar "store")) (EVar "keyConfig"))))
