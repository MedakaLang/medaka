# META
source_lines=367
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/module_store.mdk: the per-module store of an emitter drive.
--
-- `MEDAKA_MODULE_STORE=<absolute directory>` names it.  A drive with a store
-- seeds every module of its graph whose stored files carry the key the module
-- has now, serves those and checks the rest, and after a drive with no error
-- writes what it checked.  The files are the ones `medaka interface write`
-- produces (`.mdki`, `.mdke`, `.mdkd`), under the same `FileKey`, whose compiler
-- identity is this process's own build fingerprint; nothing is read from beside
-- the sources.  Layout below the directory, each <key> a digest of what the
-- files under it are read by:
--   modules/<key>/<module id>.mdk{i,e}    the module's `FileKey`
--   decls/<key>.mdkd                      the header of a parse
--   prelude/<key>/core.mdk{i,e}           the prelude interface's key
-- No name holds a source path, so trees of equal sources share entries and two
-- versions of a module each keep their own.  A name is only an address: a file
-- found is still judged by the key it holds.  The drive's IO join is in no
-- name, and a module's file holds the section of one join, so a drive under
-- another misses and replaces it.  Nothing here deletes an entry.
-- A write replaces its target by rename, so builds may share a store: a reader
-- sees one writer's whole file, and a pair from two writers fails the digest the
-- trees file holds of its interface.

import string as S
import support.path.{dirOf, joinPath}
import support.ordmap.{OrdMap, omEmpty, omFromPairs, omLookup}
import support.stage_count.{stageBump}
import driver.loader.{LoadedDecls, ModuleParser, loadedSourceDigest}
import driver.prelude_write.{elaborateCore, writeAllAtomically}
import driver.interface_files.{
  PreludeInputs(..), LoadedModule(..), FileVerdict(..), driveJoin,
  encodeObserved, observedPath, highWaterOfSections, interfacesDisabled,
  loadPreludeElab, preludeInterfaceKey, seedStoredTreeFiles, shippedInputsFor
}
import frontend.ast.{Decl}
import frontend.desugar_cache.{desugaredPrelude, preludeGeneration}
import frontend.parser.{parseLocatedResult}
import frontend.resolve.{keyedWalk, resolveGraph}
import types.effect_rows.{Atom}
import types.interface_frame.{keyFields, sha256Hex}
import types.module_interface.{
  FileKey(..), ModuleInterface(..), ModuleKey(..), currentModuleInterfaces,
  fileKeyText, moduleInterfaceIdentity, retainModuleInterfaces
}
import types.module_interface_sexp.{
  ModuleSection(..), encodeModuleFileCarrying, encodeModuleFileWith,
  factsFileCodec
}
import types.module_tree_sexp.{treeFileCodec}
import types.interface_sexp.{
  PreludeInterfaceFile(..), encodeInterface, mergeSections
}
import types.prelude_elab.{
  PreludeElab, elabKeyOf, encodeElabFile, seedPreludeElab
}
import types.prelude_decls.{
  encodeModuleDecls, moduleDeclsGate, moduleDeclsKey, readModuleDecls
}
import types.prelude_interface.{
  InterfaceKey(..), currentPreludeInterface, preludeCacheHit
}
import support.sexp_value.{SExp(..), renderSExp}
import types.target_profile.{selectedProfile}
import types.tc_state.{interfaceHighWater}
import types.tc_types.{StepKeys(..)}
import types.typecheck.{checkModulesDiagsChain, driveInputsFor}

-- ── the store ────────────────────────────────────────────────────────────────

export
moduleStoreEnv : String
moduleStoreEnv = "MEDAKA_MODULE_STORE"

-- `MEDAKA_STORE_CUTOFF=1`: a module's stored files are found by its source and
-- the declarations its importers read of its imports, and served when its
-- imports are what it was checked against, whatever their sources
-- (`interface_files.seedStoredTreeFiles`).
storeCutoffEnv : String
storeCutoffEnv = "MEDAKA_STORE_CUTOFF"

-- A store: its directory and the identity its files are keyed by.
public export data ModuleStore = ModuleStore {
  stDir : String,
  stCompiler : String,
}

-- What the environment's value [named] asks of a binary whose build fingerprint
-- is [compiler]: no store when unset or empty, and none for an unstamped binary,
-- whose files could not be told from another unstamped compiler's.
export
storeAsked : Option String -> String -> Result String (Option ModuleStore)
storeAsked None _ = Ok None
storeAsked (Some "") _ = Ok None
storeAsked (Some dir) compiler
  | not (S.startsWith "/" dir) =
    Err "error: \{moduleStoreEnv} must be an absolute directory, not `\{dir}`"
  | compiler == "" = Ok None
  | otherwise = Ok (Some ModuleStore { stDir = dir, stCompiler = compiler })

-- `storeAsked` of this process.  `MEDAKA_NO_INTERFACE` turns the store off with
-- every other saved file.
export
moduleStoreOfEnv : Unit -> <IO> Result String (Option ModuleStore)
moduleStoreOfEnv () =
  if interfacesDisabled () then
    Ok None
  else
    storeAsked (getEnv moduleStoreEnv) (buildFingerprint ())

-- The path the stored files of the module keyed [key] hang off, spelled as a
-- source path so that its `.mdki` and `.mdke` are named as the files beside a
-- source are.
export
storedModulePath : ModuleStore -> FileKey -> String
storedModulePath store key =
  joinPath
    (joinPath (joinPath store.stDir "modules") (shortDigest (fileKeyText key)))
    "\{key.fkModule}.mdk"

-- The file of the parse of a source of digest [digest].
export
storedDeclsPath : ModuleStore -> String -> String
storedDeclsPath store digest =
  let name = keyDigest (moduleDeclsKey "" digest store.stCompiler)
  joinPath (joinPath store.stDir "decls") "\{name}.mdkd"

shortDigest : String -> String
shortDigest s = S.take 32 (sha256Hex s)

keyDigest : InterfaceKey -> String
keyDigest key =
  shortDigest
    (renderSExp (SList (SAtom (intToString key.ikFormat) :: keyFields key)))

-- A directory that exists is the ordinary case, and one that cannot be made
-- shows as the failed write below it.
ensureDirs : List String -> <IO> Unit
ensureDirs [] = ()
ensureDirs (d :: rest) =
  bestEffort "the directory may exist" (makeDir d)
  ensureDirs rest

-- Write [files] when [writable], and answer whether the store can still be
-- written.  A store that cannot be written costs the next build its time and
-- nothing else, so the first failure is said and the caller stops trying;
-- [files] is a thunk so that nothing is encoded after that.
storeWrite : Bool -> (Unit -> List (String, String)) -> <IO> Bool
storeWrite writable files =
  if not writable then
    False
  else match writeAllAtomically (files ())
    Ok _ =>
      stageBump "modstore.write"
      True
    Err e =>
      ePutStrLn "module store: \{e}"
      False

-- ── parsed declarations ──────────────────────────────────────────────────────

-- A parse the store did not hold: its file, the source digest and the parser's
-- own result, taken before the loader rewrites imports per package.
public export data ParsedMiss = ParsedMiss String String (List Decl)

-- The loader's parser over [store].  A module's declarations are a function of
-- its text and the compiler, so their key names no module.
export
storeModuleParser : ModuleStore -> Ref (List ParsedMiss) -> ModuleParser
storeModuleParser store misses =
  path src =>
    let digest = loadedSourceDigest path src
    let file = storedDeclsPath store digest
    match storedDecls file digest store.stCompiler
      Some decls =>
        stageBump "modstore.parsed.served"
        Ok decls
      None => do
        decls <- parseLocatedResult src
        let _ = misses := ParsedMiss file digest decls :: !misses
        Ok decls

storedDecls : String -> String -> String -> <IO> Option (List Decl)
storedDecls file digest compiler = match readFile file
  Err _ => None
  Ok text => match readModuleDecls (moduleDeclsGate "" digest compiler) text
    Ok (_, decls) => Some decls
    Err _ => None

-- ── the prelude ──────────────────────────────────────────────────────────────

export
storePreludeInputs : ModuleStore -> String -> String -> PreludeInputs
storePreludeInputs store rsrc csrc =
  let unplaced = shippedInputsFor store.stCompiler "" rsrc csrc
  let name = keyDigest (preludeInterfaceKey "core.mdk" unplaced)
  { unplaced | pnStdlibDir = joinPath (joinPath store.stDir "prelude") name }

-- Hold the prelude's interface and elaborated trees for [inputs] in this
-- process, from the store when it has them for the selected profile's IO join,
-- else made here and written.  A make runs the elaboration, so it must come
-- before every other drive of the process (`driver/prelude_write.mdk`); the
-- caller has selected its profile.
export
holdStorePrelude : PreludeInputs -> <IO> Unit
holdStorePrelude inputs =
  let generation = preludeGeneration inputs.pnRuntimeSrc inputs.pnCoreSrc
  match loadPreludeElab inputs
    FileLoaded if isSome (preludeCacheHit generation (driveJoin ())) => ()
    _ => makeStorePrelude inputs generation

makeStorePrelude : PreludeInputs -> (Int, Int) -> <IO> Unit
makeStorePrelude inputs generation =
  match elaborateCore inputs.pnRuntimeSrc inputs.pnCoreSrc
    Err e => ePutStrLn "module store: \{e}"
    Ok elab =>
      stageBump "modstore.prelude.made"
      seedPreludeElab generation elab
      let _ =
        checkModulesDiagsChain
          (driveInputsFor !selectedProfile False [])
          ""
          (Recording [])
          (resolveGraph
            (keyedWalk
              (desugaredPrelude inputs.pnRuntimeSrc)
              (desugaredPrelude inputs.pnCoreSrc)
              generation)
            [])
      writeStorePrelude inputs elab

writeStorePrelude : PreludeInputs -> PreludeElab -> <IO> Unit
writeStorePrelude inputs elab = match currentPreludeInterface ()
  [] => ePutStrLn "module store: the check left no prelude interface"
  sections =>
    let key = preludeInterfaceKey "core.mdk" inputs
    let file = PreludeInterfaceFile {
      ifKey = key,
      ifSections =
        mergeSections (flatMap (s => map (j => (j, snd s)) (fst s)) sections),
    }
    let preludes = dirOf inputs.pnStdlibDir
    ensureDirs [dirOf preludes, preludes, inputs.pnStdlibDir]
    let _ = storeWrite True (_ => [
      (
        joinPath inputs.pnStdlibDir "core.mdke",
        encodeElabFile (elabKeyOf key) elab,
      ),
      (joinPath inputs.pnStdlibDir "core.mdki", encodeInterface file),
    ])
    ()

-- ── modules ──────────────────────────────────────────────────────────────────

-- What a drive owes the store when it ends without error: each module of the
-- graph before the entry with its key and the path its files hang off, the
-- identity each seeded one was given, and the parses the store did not hold.
public export data StorePending = StorePending {
  spStore : ModuleStore,
  spModules : List (LoadedModule, FileKey, String),
  spSeeded : OrdMap String,
  spContent : OrdMap String,
  spParsed : List ParsedMiss,
}

-- Seed the module cache from [store] for the modules of [loaded] (the loader's
-- triples, entry last), [desugared] being their desugared trees.  The keys are
-- computed for [inputs], the store's prelude inputs.
export
seedStore : ModuleStore ->
  PreludeInputs ->
  List LoadedDecls ->
  List (String, List Decl) ->
  List ParsedMiss ->
  <IO> StorePending
seedStore store inputs loaded desugared parsed =
  let (seeded, content, keyed) =
    seedStoredTreeFiles
      (getEnv storeCutoffEnv == Some "1")
      (storedModulePath store)
      inputs
      loaded
      desugared
  StorePending {
    spStore = store,
    spModules = map ((m, key) => (m, key, storedModulePath store key)) keyed,
    spSeeded = seeded,
    spContent = content,
    spParsed = parsed,
  }

-- Write what the drive just run checked and recorded, and the parses it made.  A
-- module still under the identity it was seeded with was not checked; one the
-- drive left unrecorded has no interface in the cache.  The cache is emptied: this
-- process drives no second time.
export
persistStore : StorePending -> <IO> Unit
persistStore pending =
  let store = pending.spStore
  let recorded =
    omFromPairs
      (map (mi => (mi.miKey.mkModule, mi)) (currentModuleInterfaces ()))
      omEmpty
  retainModuleInterfaces []
  ensureDirs [
    store.stDir,
    joinPath store.stDir "modules",
    joinPath store.stDir "decls",
  ]
  let join = driveJoin ()
  let writable =
    fold
      (ok row => persistModule join recorded pending.spSeeded ok row)
      True
      pending.spModules
  let _ = fold (persistParse store) writable pending.spParsed
  ()

-- Both writers take whether the store is still writable and answer it.
persistModule : List Atom ->
  OrdMap ModuleInterface ->
  OrdMap String ->
  Bool ->
  (LoadedModule, FileKey, String) ->
  <IO> Bool
persistModule join recorded seeded writable (m, key, base) =
  match omLookup m.lmId recorded
    None =>
      stageBump "modstore.unrecorded"
      writable
    Some mi if omLookup m.lmId seeded == Some (moduleInterfaceIdentity mi)
      || isNone mi.miTrees => writable
    Some mi =>
      ensureDirs [dirOf base]
      storeWrite
        writable
        (_ =>
          let sections = [ModuleSection { msJoins = [join], msInterface = mi }]
          -- every id this process minted or read is below its counters, so a
          -- later process that reads the files mints none of them again
          let high = max (highWaterOfSections sections) (interfaceHighWater ())
          let facts =
            encodeModuleFileCarrying factsFileCodec key high [] sections
          let trees =
            encodeModuleFileWith (treeFileCodec facts) key high sections
          let observed =
            if mi.miContent == "" then
              []
            else
              [
                (
                  observedPath base,
                  encodeObserved
                    mi.miContent
                    (filter ((_, ident) => ident /= "") mi.miKey.mkImports)
                    facts,
                ),
              ]
          [("\{base}i", facts), ("\{base}e", trees)] ++ observed)

persistParse : ModuleStore -> Bool -> ParsedMiss -> <IO> Bool
persistParse store writable (ParsedMiss file digest decls) = storeWrite
  writable
  (_ => [
    (
      file,
      encodeModuleDecls (moduleDeclsKey "" digest store.stCompiler) decls,
    ),
  ])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadedDecls" false) (mem "ModuleParser" false) (mem "loadedSourceDigest" false))))
(DUse false (UseGroup ("driver" "prelude_write") ((mem "elaborateCore" false) (mem "writeAllAtomically" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "LoadedModule" true) (mem "FileVerdict" true) (mem "driveJoin" false) (mem "encodeObserved" false) (mem "observedPath" false) (mem "highWaterOfSections" false) (mem "interfacesDisabled" false) (mem "loadPreludeElab" false) (mem "preludeInterfaceKey" false) (mem "seedStoredTreeFiles" false) (mem "shippedInputsFor" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "keyedWalk" false) (mem "resolveGraph" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "keyFields" false) (mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "FileKey" true) (mem "ModuleInterface" true) (mem "ModuleKey" true) (mem "currentModuleInterfaces" false) (mem "fileKeyText" false) (mem "moduleInterfaceIdentity" false) (mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "ModuleSection" true) (mem "encodeModuleFileCarrying" false) (mem "encodeModuleFileWith" false) (mem "factsFileCodec" false))))
(DUse false (UseGroup ("types" "module_tree_sexp") ((mem "treeFileCodec" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "PreludeInterfaceFile" true) (mem "encodeInterface" false) (mem "mergeSections" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "elabKeyOf" false) (mem "encodeElabFile" false) (mem "seedPreludeElab" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "encodeModuleDecls" false) (mem "moduleDeclsGate" false) (mem "moduleDeclsKey" false) (mem "readModuleDecls" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" true) (mem "currentPreludeInterface" false) (mem "preludeCacheHit" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "interfaceHighWater" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "StepKeys" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkModulesDiagsChain" false) (mem "driveInputsFor" false))))
(DTypeSig true "moduleStoreEnv" (TyCon "String"))
(DFunDef false "moduleStoreEnv" () (ELit (LString "MEDAKA_MODULE_STORE")))
(DTypeSig false "storeCutoffEnv" (TyCon "String"))
(DFunDef false "storeCutoffEnv" () (ELit (LString "MEDAKA_STORE_CUTOFF")))
(DData Public "ModuleStore" () ((variant "ModuleStore" (ConNamed (field "stDir" (TyCon "String")) (field "stCompiler" (TyCon "String"))))) ())
(DTypeSig true "storeAsked" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore"))))))
(DFunDef false "storeAsked" ((PCon "None") PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "storeAsked" ((PCon "Some" (PLit (LString ""))) PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "storeAsked" ((PCon "Some" (PVar "dir")) (PVar "compiler")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "S.startsWith") (ELit (LString "/"))) (EVar "dir"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "moduleStoreEnv"))) (ELit (LString " must be an absolute directory, not `"))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "`")))) (EIf (EBinOp "==" (EVar "compiler") (ELit (LString ""))) (EApp (EVar "Ok") (EVar "None")) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EApp (EVar "Some") (ERecordCreate "ModuleStore" ((fa "stDir" (EVar "dir")) (fa "stCompiler" (EVar "compiler")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "moduleStoreOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore"))))))
(DFunDef false "moduleStoreOfEnv" ((PLit LUnit)) (EIf (EApp (EVar "interfacesDisabled") (ELit LUnit)) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EVar "storeAsked") (EApp (EVar "getEnv") (EVar "moduleStoreEnv"))) (EApp (EVar "buildFingerprint") (ELit LUnit)))))
(DTypeSig true "storedModulePath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "FileKey") (TyCon "String"))))
(DFunDef false "storedModulePath" ((PVar "store") (PVar "key")) (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "modules")))) (EApp (EVar "shortDigest") (EApp (EVar "fileKeyText") (EVar "key"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkModule"))) (ELit (LString ".mdk")))))
(DTypeSig true "storedDeclsPath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "storedDeclsPath" ((PVar "store") (PVar "digest")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "keyDigest") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler")))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "decls")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdkd")))))))
(DTypeSig false "shortDigest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shortDigest" ((PVar "s")) (EApp (EApp (EVar "S.take") (ELit (LInt 32))) (EApp (EVar "sha256Hex") (EVar "s"))))
(DTypeSig false "keyDigest" (TyFun (TyCon "InterfaceKey") (TyCon "String")))
(DFunDef false "keyDigest" ((PVar "key")) (EApp (EVar "shortDigest") (EApp (EVar "renderSExp") (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EVar "key") "ikFormat"))) (EApp (EVar "keyFields") (EVar "key")))))))
(DTypeSig false "ensureDirs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "ensureDirs" ((PList)) (ELit LUnit))
(DFunDef false "ensureDirs" ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the directory may exist"))) (EApp (EVar "makeDir") (EVar "d")))) (DoExpr (EApp (EVar "ensureDirs") (EVar "rest")))))
(DTypeSig false "storeWrite" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "storeWrite" ((PVar "writable") (PVar "files")) (EIf (EApp (EVar "not") (EVar "writable")) (EVar "False") (EMatch (EApp (EVar "writeAllAtomically") (EApp (EVar "files") (ELit LUnit))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.write")))) (DoExpr (EVar "True")))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "module store: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EVar "False")))))))
(DData Public "ParsedMiss" () ((variant "ParsedMiss" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) ())
(DTypeSig true "storeModuleParser" (TyFun (TyCon "ModuleStore") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ParsedMiss"))) (TyCon "ModuleParser"))))
(DFunDef false "storeModuleParser" ((PVar "store") (PVar "misses")) (ELam ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "digest") (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (DoLet false false (PVar "file") (EApp (EApp (EVar "storedDeclsPath") (EVar "store")) (EVar "digest"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "storedDecls") (EVar "file")) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler")) (arm (PCon "Some" (PVar "decls")) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.parsed.served")))) (DoExpr (EApp (EVar "Ok") (EVar "decls"))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseLocatedResult") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "misses")) (EBinOp "::" (EApp (EApp (EApp (EVar "ParsedMiss") (EVar "file")) (EVar "digest")) (EVar "decls")) (EUnOp "!" (EVar "misses")))) (EApp (EVar "Ok") (EVar "decls")))))))))))
(DTypeSig false "storedDecls" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "storedDecls" ((PVar "file") (PVar "digest") (PVar "compiler")) (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readModuleDecls") (EApp (EApp (EApp (EVar "moduleDeclsGate") (ELit (LString ""))) (EVar "digest")) (EVar "compiler"))) (EVar "text")) (arm (PCon "Ok" (PTuple PWild (PVar "decls"))) () (EApp (EVar "Some") (EVar "decls"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig true "storePreludeInputs" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs")))))
(DFunDef false "storePreludeInputs" ((PVar "store") (PVar "rsrc") (PVar "csrc")) (EBlock (DoLet false false (PVar "unplaced") (EApp (EApp (EApp (EApp (EVar "shippedInputsFor") (EFieldAccess (EVar "store") "stCompiler")) (ELit (LString ""))) (EVar "rsrc")) (EVar "csrc"))) (DoLet false false (PVar "name") (EApp (EVar "keyDigest") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "unplaced")))) (DoExpr (ERecordUpdate (EVar "unplaced") ((fa "pnStdlibDir" (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "prelude")))) (EVar "name"))))))))
(DTypeSig true "holdStorePrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "holdStorePrelude" ((PVar "inputs")) (EBlock (DoLet false false (PVar "generation") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (DoExpr (EMatch (EApp (EVar "loadPreludeElab") (EVar "inputs")) (arm (PCon "FileLoaded") ((GBool (EApp (EVar "isSome") (EApp (EApp (EVar "preludeCacheHit") (EVar "generation")) (EApp (EVar "driveJoin") (ELit LUnit)))))) (ELit LUnit)) (arm PWild () (EApp (EApp (EVar "makeStorePrelude") (EVar "inputs")) (EVar "generation")))))))
(DTypeSig false "makeStorePrelude" (TyFun (TyCon "PreludeInputs") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "makeStorePrelude" ((PVar "inputs") (PVar "generation")) (EMatch (EApp (EApp (EVar "elaborateCore") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "module store: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "elab")) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.prelude.made")))) (DoExpr (EApp (EApp (EVar "seedPreludeElab") (EVar "generation")) (EVar "elab"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "checkModulesDiagsChain") (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit))) (ELit (LString ""))) (EApp (EVar "Recording") (EListLit))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EApp (EVar "keyedWalk") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "generation"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "writeStorePrelude") (EVar "inputs")) (EVar "elab")))))))
(DTypeSig false "writeStorePrelude" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "PreludeElab") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeStorePrelude" ((PVar "inputs") (PVar "elab")) (EMatch (EApp (EVar "currentPreludeInterface") (ELit LUnit)) (arm (PList) () (EApp (EVar "ePutStrLn") (ELit (LString "module store: the check left no prelude interface")))) (arm (PVar "sections") () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs"))) (DoLet false false (PVar "file") (ERecordCreate "PreludeInterfaceFile" ((fa "ifKey" (EVar "key")) (fa "ifSections" (EApp (EVar "mergeSections") (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "j")) (ETuple (EVar "j") (EApp (EVar "snd") (EVar "s"))))) (EApp (EVar "fst") (EVar "s"))))) (EVar "sections"))))))) (DoLet false false (PVar "preludes") (EApp (EVar "dirOf") (EFieldAccess (EVar "inputs") "pnStdlibDir"))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EVar "preludes")) (EVar "preludes") (EFieldAccess (EVar "inputs") "pnStdlibDir")))) (DoLet false false PWild (EApp (EApp (EVar "storeWrite") (EVar "True")) (ELam (PWild) (EListLit (ETuple (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdke"))) (EApp (EApp (EVar "encodeElabFile") (EApp (EVar "elabKeyOf") (EVar "key"))) (EVar "elab"))) (ETuple (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdki"))) (EApp (EVar "encodeInterface") (EVar "file"))))))) (DoExpr (ELit LUnit))))))
(DData Public "StorePending" () ((variant "StorePending" (ConNamed (field "spStore" (TyCon "ModuleStore")) (field "spModules" (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")))) (field "spSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "spContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "spParsed" (TyApp (TyCon "List") (TyCon "ParsedMiss")))))) ())
(DTypeSig true "seedStore" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "ParsedMiss")) (TyEffect ("IO") None (TyCon "StorePending"))))))))
(DFunDef false "seedStore" ((PVar "store") (PVar "inputs") (PVar "loaded") (PVar "desugared") (PVar "parsed")) (EBlock (DoLet false false (PTuple (PVar "seeded") (PVar "content") (PVar "keyed")) (EApp (EApp (EApp (EApp (EApp (EVar "seedStoredTreeFiles") (EBinOp "==" (EApp (EVar "getEnv") (EVar "storeCutoffEnv")) (EApp (EVar "Some") (ELit (LString "1"))))) (EApp (EVar "storedModulePath") (EVar "store"))) (EVar "inputs")) (EVar "loaded")) (EVar "desugared"))) (DoExpr (ERecordCreate "StorePending" ((fa "spStore" (EVar "store")) (fa "spModules" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "key"))) (ETuple (EVar "m") (EVar "key") (EApp (EApp (EVar "storedModulePath") (EVar "store")) (EVar "key"))))) (EVar "keyed"))) (fa "spSeeded" (EVar "seeded")) (fa "spContent" (EVar "content")) (fa "spParsed" (EVar "parsed")))))))
(DTypeSig true "persistStore" (TyFun (TyCon "StorePending") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "persistStore" ((PVar "pending")) (EBlock (DoLet false false (PVar "store") (EFieldAccess (EVar "pending") "spStore")) (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "mi")) (ETuple (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule") (EVar "mi")))) (EApp (EVar "currentModuleInterfaces") (ELit LUnit)))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "retainModuleInterfaces") (EListLit))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EFieldAccess (EVar "store") "stDir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "modules"))) (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "decls")))))) (DoLet false false (PVar "join") (EApp (EVar "driveJoin") (ELit LUnit))) (DoLet false false (PVar "writable") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ok") (PVar "row")) (EApp (EApp (EApp (EApp (EApp (EVar "persistModule") (EVar "join")) (EVar "recorded")) (EFieldAccess (EVar "pending") "spSeeded")) (EVar "ok")) (EVar "row")))) (EVar "True")) (EFieldAccess (EVar "pending") "spModules"))) (DoLet false false PWild (EApp (EApp (EApp (EVar "fold") (EApp (EVar "persistParse") (EVar "store"))) (EVar "writable")) (EFieldAccess (EVar "pending") "spParsed"))) (DoExpr (ELit LUnit))))
(DTypeSig false "persistModule" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleInterface")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "persistModule" ((PVar "join") (PVar "recorded") (PVar "seeded") (PVar "writable") (PTuple (PVar "m") (PVar "key") (PVar "base"))) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "recorded")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.unrecorded")))) (DoExpr (EVar "writable")))) (arm (PCon "Some" (PVar "mi")) ((GBool (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "seeded")) (EApp (EVar "Some") (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))) (EApp (EVar "isNone") (EFieldAccess (EVar "mi") "miTrees"))))) (EVar "writable")) (arm (PCon "Some" (PVar "mi")) () (EBlock (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EVar "base"))))) (DoExpr (EApp (EApp (EVar "storeWrite") (EVar "writable")) (ELam (PWild) (EBlock (DoLet false false (PVar "sections") (EListLit (ERecordCreate "ModuleSection" ((fa "msJoins" (EListLit (EVar "join"))) (fa "msInterface" (EVar "mi")))))) (DoLet false false (PVar "high") (EApp (EApp (EVar "max") (EApp (EVar "highWaterOfSections") (EVar "sections"))) (EApp (EVar "interfaceHighWater") (ELit LUnit)))) (DoLet false false (PVar "facts") (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileCarrying") (EVar "factsFileCodec")) (EVar "key")) (EVar "high")) (EListLit)) (EVar "sections"))) (DoLet false false (PVar "trees") (EApp (EApp (EApp (EApp (EVar "encodeModuleFileWith") (EApp (EVar "treeFileCodec") (EVar "facts"))) (EVar "key")) (EVar "high")) (EVar "sections"))) (DoLet false false (PVar "observed") (EIf (EBinOp "==" (EFieldAccess (EVar "mi") "miContent") (ELit (LString ""))) (EListLit) (EListLit (ETuple (EApp (EVar "observedPath") (EVar "base")) (EApp (EApp (EApp (EVar "encodeObserved") (EFieldAccess (EVar "mi") "miContent")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "ident"))) (EBinOp "/=" (EVar "ident") (ELit (LString ""))))) (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkImports"))) (EVar "facts")))))) (DoExpr (EBinOp "++" (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "i"))) (EVar "facts")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "e"))) (EVar "trees"))) (EVar "observed")))))))))))
(DTypeSig false "persistParse" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "Bool") (TyFun (TyCon "ParsedMiss") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "persistParse" ((PVar "store") (PVar "writable") (PCon "ParsedMiss" (PVar "file") (PVar "digest") (PVar "decls"))) (EApp (EApp (EVar "storeWrite") (EVar "writable")) (ELam (PWild) (EListLit (ETuple (EVar "file") (EApp (EApp (EVar "encodeModuleDecls") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler"))) (EVar "decls")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadedDecls" false) (mem "ModuleParser" false) (mem "loadedSourceDigest" false))))
(DUse false (UseGroup ("driver" "prelude_write") ((mem "elaborateCore" false) (mem "writeAllAtomically" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "LoadedModule" true) (mem "FileVerdict" true) (mem "driveJoin" false) (mem "encodeObserved" false) (mem "observedPath" false) (mem "highWaterOfSections" false) (mem "interfacesDisabled" false) (mem "loadPreludeElab" false) (mem "preludeInterfaceKey" false) (mem "seedStoredTreeFiles" false) (mem "shippedInputsFor" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "keyedWalk" false) (mem "resolveGraph" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "keyFields" false) (mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "FileKey" true) (mem "ModuleInterface" true) (mem "ModuleKey" true) (mem "currentModuleInterfaces" false) (mem "fileKeyText" false) (mem "moduleInterfaceIdentity" false) (mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "ModuleSection" true) (mem "encodeModuleFileCarrying" false) (mem "encodeModuleFileWith" false) (mem "factsFileCodec" false))))
(DUse false (UseGroup ("types" "module_tree_sexp") ((mem "treeFileCodec" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "PreludeInterfaceFile" true) (mem "encodeInterface" false) (mem "mergeSections" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "elabKeyOf" false) (mem "encodeElabFile" false) (mem "seedPreludeElab" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "encodeModuleDecls" false) (mem "moduleDeclsGate" false) (mem "moduleDeclsKey" false) (mem "readModuleDecls" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" true) (mem "currentPreludeInterface" false) (mem "preludeCacheHit" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "interfaceHighWater" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "StepKeys" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkModulesDiagsChain" false) (mem "driveInputsFor" false))))
(DTypeSig true "moduleStoreEnv" (TyCon "String"))
(DFunDef false "moduleStoreEnv" () (ELit (LString "MEDAKA_MODULE_STORE")))
(DTypeSig false "storeCutoffEnv" (TyCon "String"))
(DFunDef false "storeCutoffEnv" () (ELit (LString "MEDAKA_STORE_CUTOFF")))
(DData Public "ModuleStore" () ((variant "ModuleStore" (ConNamed (field "stDir" (TyCon "String")) (field "stCompiler" (TyCon "String"))))) ())
(DTypeSig true "storeAsked" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore"))))))
(DFunDef false "storeAsked" ((PCon "None") PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "storeAsked" ((PCon "Some" (PLit (LString ""))) PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "storeAsked" ((PCon "Some" (PVar "dir")) (PVar "compiler")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "S.startsWith") (ELit (LString "/"))) (EVar "dir"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "moduleStoreEnv"))) (ELit (LString " must be an absolute directory, not `"))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "`")))) (EIf (EBinOp "==" (EVar "compiler") (ELit (LString ""))) (EApp (EVar "Ok") (EVar "None")) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EApp (EVar "Some") (ERecordCreate "ModuleStore" ((fa "stDir" (EVar "dir")) (fa "stCompiler" (EVar "compiler")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "moduleStoreOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore"))))))
(DFunDef false "moduleStoreOfEnv" ((PLit LUnit)) (EIf (EApp (EVar "interfacesDisabled") (ELit LUnit)) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EVar "storeAsked") (EApp (EVar "getEnv") (EVar "moduleStoreEnv"))) (EApp (EVar "buildFingerprint") (ELit LUnit)))))
(DTypeSig true "storedModulePath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "FileKey") (TyCon "String"))))
(DFunDef false "storedModulePath" ((PVar "store") (PVar "key")) (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "modules")))) (EApp (EVar "shortDigest") (EApp (EVar "fileKeyText") (EVar "key"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkModule"))) (ELit (LString ".mdk")))))
(DTypeSig true "storedDeclsPath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "storedDeclsPath" ((PVar "store") (PVar "digest")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "keyDigest") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler")))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "decls")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdkd")))))))
(DTypeSig false "shortDigest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shortDigest" ((PVar "s")) (EApp (EApp (EVar "S.take") (ELit (LInt 32))) (EApp (EVar "sha256Hex") (EVar "s"))))
(DTypeSig false "keyDigest" (TyFun (TyCon "InterfaceKey") (TyCon "String")))
(DFunDef false "keyDigest" ((PVar "key")) (EApp (EVar "shortDigest") (EApp (EVar "renderSExp") (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EVar "key") "ikFormat"))) (EApp (EVar "keyFields") (EVar "key")))))))
(DTypeSig false "ensureDirs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "ensureDirs" ((PList)) (ELit LUnit))
(DFunDef false "ensureDirs" ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the directory may exist"))) (EApp (EVar "makeDir") (EVar "d")))) (DoExpr (EApp (EVar "ensureDirs") (EVar "rest")))))
(DTypeSig false "storeWrite" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "storeWrite" ((PVar "writable") (PVar "files")) (EIf (EApp (EVar "not") (EVar "writable")) (EVar "False") (EMatch (EApp (EVar "writeAllAtomically") (EApp (EVar "files") (ELit LUnit))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.write")))) (DoExpr (EVar "True")))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "module store: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EVar "False")))))))
(DData Public "ParsedMiss" () ((variant "ParsedMiss" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) ())
(DTypeSig true "storeModuleParser" (TyFun (TyCon "ModuleStore") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ParsedMiss"))) (TyCon "ModuleParser"))))
(DFunDef false "storeModuleParser" ((PVar "store") (PVar "misses")) (ELam ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "digest") (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (DoLet false false (PVar "file") (EApp (EApp (EVar "storedDeclsPath") (EVar "store")) (EVar "digest"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "storedDecls") (EVar "file")) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler")) (arm (PCon "Some" (PVar "decls")) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.parsed.served")))) (DoExpr (EApp (EVar "Ok") (EVar "decls"))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseLocatedResult") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "misses")) (EBinOp "::" (EApp (EApp (EApp (EVar "ParsedMiss") (EVar "file")) (EVar "digest")) (EVar "decls")) (EUnOp "!" (EVar "misses")))) (EApp (EVar "Ok") (EVar "decls")))))))))))
(DTypeSig false "storedDecls" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "storedDecls" ((PVar "file") (PVar "digest") (PVar "compiler")) (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readModuleDecls") (EApp (EApp (EApp (EVar "moduleDeclsGate") (ELit (LString ""))) (EVar "digest")) (EVar "compiler"))) (EVar "text")) (arm (PCon "Ok" (PTuple PWild (PVar "decls"))) () (EApp (EVar "Some") (EVar "decls"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig true "storePreludeInputs" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs")))))
(DFunDef false "storePreludeInputs" ((PVar "store") (PVar "rsrc") (PVar "csrc")) (EBlock (DoLet false false (PVar "unplaced") (EApp (EApp (EApp (EApp (EVar "shippedInputsFor") (EFieldAccess (EVar "store") "stCompiler")) (ELit (LString ""))) (EVar "rsrc")) (EVar "csrc"))) (DoLet false false (PVar "name") (EApp (EVar "keyDigest") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "unplaced")))) (DoExpr (ERecordUpdate (EVar "unplaced") ((fa "pnStdlibDir" (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "prelude")))) (EVar "name"))))))))
(DTypeSig true "holdStorePrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "holdStorePrelude" ((PVar "inputs")) (EBlock (DoLet false false (PVar "generation") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (DoExpr (EMatch (EApp (EVar "loadPreludeElab") (EVar "inputs")) (arm (PCon "FileLoaded") ((GBool (EApp (EVar "isSome") (EApp (EApp (EVar "preludeCacheHit") (EVar "generation")) (EApp (EVar "driveJoin") (ELit LUnit)))))) (ELit LUnit)) (arm PWild () (EApp (EApp (EVar "makeStorePrelude") (EVar "inputs")) (EVar "generation")))))))
(DTypeSig false "makeStorePrelude" (TyFun (TyCon "PreludeInputs") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "makeStorePrelude" ((PVar "inputs") (PVar "generation")) (EMatch (EApp (EApp (EVar "elaborateCore") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "module store: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "elab")) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.prelude.made")))) (DoExpr (EApp (EApp (EVar "seedPreludeElab") (EVar "generation")) (EVar "elab"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "checkModulesDiagsChain") (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit))) (ELit (LString ""))) (EApp (EVar "Recording") (EListLit))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EApp (EVar "keyedWalk") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "generation"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "writeStorePrelude") (EVar "inputs")) (EVar "elab")))))))
(DTypeSig false "writeStorePrelude" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "PreludeElab") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeStorePrelude" ((PVar "inputs") (PVar "elab")) (EMatch (EApp (EVar "currentPreludeInterface") (ELit LUnit)) (arm (PList) () (EApp (EVar "ePutStrLn") (ELit (LString "module store: the check left no prelude interface")))) (arm (PVar "sections") () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs"))) (DoLet false false (PVar "file") (ERecordCreate "PreludeInterfaceFile" ((fa "ifKey" (EVar "key")) (fa "ifSections" (EApp (EVar "mergeSections") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (ETuple (EVar "j") (EApp (EVar "snd") (EVar "s"))))) (EApp (EVar "fst") (EVar "s"))))) (EVar "sections"))))))) (DoLet false false (PVar "preludes") (EApp (EVar "dirOf") (EFieldAccess (EVar "inputs") "pnStdlibDir"))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EVar "preludes")) (EVar "preludes") (EFieldAccess (EVar "inputs") "pnStdlibDir")))) (DoLet false false PWild (EApp (EApp (EVar "storeWrite") (EVar "True")) (ELam (PWild) (EListLit (ETuple (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdke"))) (EApp (EApp (EVar "encodeElabFile") (EApp (EVar "elabKeyOf") (EVar "key"))) (EVar "elab"))) (ETuple (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdki"))) (EApp (EVar "encodeInterface") (EVar "file"))))))) (DoExpr (ELit LUnit))))))
(DData Public "StorePending" () ((variant "StorePending" (ConNamed (field "spStore" (TyCon "ModuleStore")) (field "spModules" (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")))) (field "spSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "spContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "spParsed" (TyApp (TyCon "List") (TyCon "ParsedMiss")))))) ())
(DTypeSig true "seedStore" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "ParsedMiss")) (TyEffect ("IO") None (TyCon "StorePending"))))))))
(DFunDef false "seedStore" ((PVar "store") (PVar "inputs") (PVar "loaded") (PVar "desugared") (PVar "parsed")) (EBlock (DoLet false false (PTuple (PVar "seeded") (PVar "content") (PVar "keyed")) (EApp (EApp (EApp (EApp (EApp (EVar "seedStoredTreeFiles") (EBinOp "==" (EApp (EVar "getEnv") (EVar "storeCutoffEnv")) (EApp (EVar "Some") (ELit (LString "1"))))) (EApp (EVar "storedModulePath") (EVar "store"))) (EVar "inputs")) (EVar "loaded")) (EVar "desugared"))) (DoExpr (ERecordCreate "StorePending" ((fa "spStore" (EVar "store")) (fa "spModules" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "key"))) (ETuple (EVar "m") (EVar "key") (EApp (EApp (EVar "storedModulePath") (EVar "store")) (EVar "key"))))) (EVar "keyed"))) (fa "spSeeded" (EVar "seeded")) (fa "spContent" (EVar "content")) (fa "spParsed" (EVar "parsed")))))))
(DTypeSig true "persistStore" (TyFun (TyCon "StorePending") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "persistStore" ((PVar "pending")) (EBlock (DoLet false false (PVar "store") (EFieldAccess (EVar "pending") "spStore")) (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "mi")) (ETuple (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule") (EVar "mi")))) (EApp (EVar "currentModuleInterfaces") (ELit LUnit)))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "retainModuleInterfaces") (EListLit))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EFieldAccess (EVar "store") "stDir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "modules"))) (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "decls")))))) (DoLet false false (PVar "join") (EApp (EVar "driveJoin") (ELit LUnit))) (DoLet false false (PVar "writable") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ok") (PVar "row")) (EApp (EApp (EApp (EApp (EApp (EVar "persistModule") (EVar "join")) (EVar "recorded")) (EFieldAccess (EVar "pending") "spSeeded")) (EVar "ok")) (EVar "row")))) (EVar "True")) (EFieldAccess (EVar "pending") "spModules"))) (DoLet false false PWild (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "persistParse") (EVar "store"))) (EVar "writable")) (EFieldAccess (EVar "pending") "spParsed"))) (DoExpr (ELit LUnit))))
(DTypeSig false "persistModule" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleInterface")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "persistModule" ((PVar "join") (PVar "recorded") (PVar "seeded") (PVar "writable") (PTuple (PVar "m") (PVar "key") (PVar "base"))) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "recorded")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.unrecorded")))) (DoExpr (EVar "writable")))) (arm (PCon "Some" (PVar "mi")) ((GBool (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "seeded")) (EApp (EVar "Some") (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))) (EApp (EVar "isNone") (EFieldAccess (EVar "mi") "miTrees"))))) (EVar "writable")) (arm (PCon "Some" (PVar "mi")) () (EBlock (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EVar "base"))))) (DoExpr (EApp (EApp (EVar "storeWrite") (EVar "writable")) (ELam (PWild) (EBlock (DoLet false false (PVar "sections") (EListLit (ERecordCreate "ModuleSection" ((fa "msJoins" (EListLit (EVar "join"))) (fa "msInterface" (EVar "mi")))))) (DoLet false false (PVar "high") (EApp (EApp (EMethodRef "max") (EApp (EVar "highWaterOfSections") (EVar "sections"))) (EApp (EVar "interfaceHighWater") (ELit LUnit)))) (DoLet false false (PVar "facts") (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileCarrying") (EVar "factsFileCodec")) (EVar "key")) (EVar "high")) (EListLit)) (EVar "sections"))) (DoLet false false (PVar "trees") (EApp (EApp (EApp (EApp (EVar "encodeModuleFileWith") (EApp (EVar "treeFileCodec") (EVar "facts"))) (EVar "key")) (EVar "high")) (EVar "sections"))) (DoLet false false (PVar "observed") (EIf (EBinOp "==" (EFieldAccess (EVar "mi") "miContent") (ELit (LString ""))) (EListLit) (EListLit (ETuple (EApp (EVar "observedPath") (EVar "base")) (EApp (EApp (EApp (EVar "encodeObserved") (EFieldAccess (EVar "mi") "miContent")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "ident"))) (EBinOp "/=" (EVar "ident") (ELit (LString ""))))) (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkImports"))) (EVar "facts")))))) (DoExpr (EBinOp "++" (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "i"))) (EVar "facts")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "e"))) (EVar "trees"))) (EVar "observed")))))))))))
(DTypeSig false "persistParse" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "Bool") (TyFun (TyCon "ParsedMiss") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "persistParse" ((PVar "store") (PVar "writable") (PCon "ParsedMiss" (PVar "file") (PVar "digest") (PVar "decls"))) (EApp (EApp (EVar "storeWrite") (EVar "writable")) (ELam (PWild) (EListLit (ETuple (EVar "file") (EApp (EApp (EVar "encodeModuleDecls") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler"))) (EVar "decls")))))))
