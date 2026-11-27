# META
source_lines=413
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/interface_files.mdk: which interface files a process reads for
-- its stdlib modules, their verdicts and stale lines, and the caches they seed.

import list.{take}
import support.path.{joinPath}
import support.util.{lookupAssoc, envOr}
import frontend.desugar_cache.{
  desugaredPrelude, preludeGeneration, registerPreludeDecls
}
import frontend.desugar.{reserveBinderOrdinals}
import frontend.ast.{Decl}
import types.tc_types.{DriveInputs(..)}
import types.interface_frame.{InterfaceFault(..), KeyGate, sha256Hex}
import types.interface_sexp.{
  InterfaceSection, readInterfaceGated, readInterfaceKey, cacheOfSections,
  interfaceFormatVersion
}
import types.prelude_interface.{
  InterfaceKey, interfaceKeyOf, keysMatch, seedPreludeInterface
}
import types.prelude_elab.{
  PreludeElab, elabKeyOf, readElabFileGated, readElabKeyGated, relocDecls,
  seedPreludeElab
}
import types.prelude_decls.{
  PreludeDecls(..), PreludeTree(..), acceptedDeclsBody, declsKeyOf,
  readDeclsFramedGated
}

-- ---- the prelude interface file ----
-- `<stdlib>/core.mdki` (written by `medaka interface write`) holds core's
-- checked interface.  A process that loads it seeds the prelude cache, and its
-- drives skip core's check; any other verdict leaves the drives to check
-- `core.mdk` as they always did.

-- How one of the prelude's side files stands against the two texts and the
-- running compiler's identity.  `FileMissing` is also what a declarations file
-- reads as beside an interface that does not carry the inputs' key.
public export data FileVerdict =
  | FileLoaded
  | FileMissing
  | FileStale String
  | FileDisabled

-- The side files, for the line a stale one is reported by.
public export data SideFile = InterfaceFile | TreesFile | DeclsFile

-- What a prelude interface is read for: the stdlib directory holding
-- `core.mdki`, the two prelude texts, and the running compiler's identity (the
-- native CLI passes `buildFingerprint ()`).
public export data PreludeInputs = PreludeInputs {
  pnStdlibDir : String,
  pnRuntimeSrc : String,
  pnCoreSrc : String,
  pnCompiler : String,
} deriving (Eq)

preludeSourceHashesRef : Ref (List (String, String))
preludeSourceHashesRef = Ref []

-- The SHA-256 of a prelude source, computed once per text per process: a
-- long-lived process must not hash the same text on every request.
preludeSourceHash : String -> String
preludeSourceHash src = match lookupAssoc src !preludeSourceHashesRef
  Some h => h
  None =>
    let h = sha256Hex src
    preludeSourceHashesRef := take 4 ((src, h) :: !preludeSourceHashesRef)
    h

-- The key an interface of the core text (named [coreName] beside
-- `runtime.mdk`) is written under by the inputs' compiler.
export
preludeInterfaceKey : String -> PreludeInputs -> InterfaceKey
preludeInterfaceKey coreName inputs =
  interfaceKeyOf
    interfaceFormatVersion
    [
      ("runtime.mdk", preludeSourceHash inputs.pnRuntimeSrc),
      (coreName, preludeSourceHash inputs.pnCoreSrc),
    ]
    inputs.pnCompiler

-- The inputs a prelude is read for by the running binary: the compiler
-- identity is its own build fingerprint.
export
shippedInputs : String -> String -> String -> PreludeInputs
shippedInputs stdlibDir rsrc csrc =
  shippedInputsFor (buildFingerprint ()) stdlibDir rsrc csrc

-- `shippedInputs` for a host whose compiler identity comes from elsewhere than
-- `buildFingerprint` (the playground reads it from a shipped file).
export
shippedInputsFor : String -> String -> String -> String -> PreludeInputs
shippedInputsFor compiler stdlibDir rsrc csrc = PreludeInputs {
  pnStdlibDir = stdlibDir,
  pnRuntimeSrc = rsrc,
  pnCoreSrc = csrc,
  pnCompiler = compiler,
}

-- The stale component a file that does not decode names: its format version
-- when that is what was refused, the key's component when the key was stale,
-- else the file itself.
export
faultComponent : InterfaceFault -> String
faultComponent (WrongFormat _) = "format"
faultComponent (Malformed _) = "file"
faultComponent (StaleKey component) = component

-- How `<stdlibDir>/[file]` stands against [inputs], with what [read] decodes
-- from it when it is fresh.  [read] decodes the text once the gate it is given
-- finds the header's key fresh, so a stale file never has its body decoded;
-- [keyOf] takes that kind of file's key off the interface's, and [absent] is
-- the verdict of a file that cannot be read.  `MEDAKA_NO_INTERFACE` set to
-- anything disables every one of them.
verdictOfFile : String ->
  FileVerdict ->
  (InterfaceKey -> InterfaceKey) ->
  (KeyGate -> String -> Result InterfaceFault a) ->
  PreludeInputs ->
  <IO> (FileVerdict, Option a)
verdictOfFile file absent keyOf read inputs
  | envOr "MEDAKA_NO_INTERFACE" "" /= "" = (FileDisabled, None)
  | otherwise = match readFile (joinPath inputs.pnStdlibDir file)
    Err _ => (absent, None)
    Ok text =>
      match (read
        (freshKey (keyOf (preludeInterfaceKey "core.mdk" inputs)) inputs)
        text)
        Err fault => (FileStale (faultComponent fault), None)
        Ok value => (FileLoaded, Some value)

-- The component a header's [key] differs from [expected] in, if it does; a
-- compiler identity missing on either side is never fresh.
freshKey : InterfaceKey -> PreludeInputs -> KeyGate
freshKey expected inputs key
  | inputs.pnCompiler == "" || key.ikCompiler == "" = Some "compiler"
  | otherwise = keysMatch key expected

-- How `<stdlibDir>/core.mdki` stands against [inputs].
export
readPreludeInterface : PreludeInputs -> <IO> FileVerdict
readPreludeInterface inputs = fst (interfaceSections inputs)

interfaceSections : PreludeInputs ->
  <IO> (FileVerdict, Option (List InterfaceSection))
interfaceSections inputs =
  verdictOfFile
    "core.mdki"
    FileMissing
    (key => key)
    (gate text =>
      map (fr => (fst fr).ifSections) (readInterfaceGated gate text))
    inputs

-- The verdict of this process's last load, with the inputs it was read for.
preludeVerdictRef : Ref (Option (PreludeInputs, FileVerdict))
preludeVerdictRef = Ref None

-- `readPreludeInterface`, once per process per input, seeding the prelude
-- cache on a load under the generation the desugar cache gives the two texts.
export
loadPreludeInterface : PreludeInputs -> <IO> FileVerdict
loadPreludeInterface inputs = match !preludeVerdictRef
  Some (seen, verdict) if seen == inputs => verdict
  _ =>
    let (verdict, sections) = interfaceSections inputs
    let _ = match sections
      Some found =>
        seedPreludeInterface
          (preludeGeneration inputs.pnRuntimeSrc inputs.pnCoreSrc)
          (cacheOfSections found)
      None => ()
    preludeVerdictRef := Some (inputs, verdict)
    verdict

-- The one line a verb prints for [verdict] of [file], if any.
export
staleLine : SideFile -> FileVerdict -> Option String
staleLine InterfaceFile (FileStale component) =
  Some "prelude interface stale: checking stdlib/core.mdk (\{component})"
staleLine TreesFile (FileStale component) =
  Some "prelude trees stale: elaborating stdlib/core.mdk (\{component})"
staleLine DeclsFile (FileStale component) =
  Some "prelude decls stale: parsing stdlib/core.mdk (\{component})"
staleLine _ _ = None

-- The interface's line for this process's last load.
export
lastPreludeStaleLine : Unit -> Option String
lastPreludeStaleLine _ = do
  (_, verdict) <- !preludeVerdictRef
  staleLine InterfaceFile verdict

-- ---- the prelude's desugared declarations ----
-- `<stdlib>/core.mdkd`, written beside `core.mdki` by the same `medaka interface
-- write`, holds both texts' desugared declarations.  A process that finds it
-- fresh beside a `core.mdki` whose header is fresh parses neither text: the
-- desugar memo holds a decoder per text, run on that text's first demand.  The
-- key is read off the two headers against the source hashes, never through a
-- desugar, so the generation every prelude cache keys by is the decoded one.

-- How `<stdlibDir>/core.mdkd` stands against [inputs], with the bytes its digest
-- covers when it is fresh.  Beside a `core.mdki` whose header does not carry
-- [inputs]' key there is nothing to report: the interface's own verdict covers it.
readPreludeDecls : PreludeInputs -> <IO> (FileVerdict, Option String)
readPreludeDecls inputs
  | envOr "MEDAKA_NO_INTERFACE" "" /= "" = (FileDisabled, None)
  | not (interfaceHeaderFresh inputs) = (FileMissing, None)
  | otherwise =
    verdictOfFile
      "core.mdkd"
      (FileStale "missing")
      declsKeyOf
      (gate text => map snd (readDeclsFramedGated gate text))
      inputs

-- Whether `<stdlibDir>/core.mdki`'s header line carries the key [inputs] expect.
interfaceHeaderFresh : PreludeInputs -> <IO> Bool
interfaceHeaderFresh inputs
  | inputs.pnCompiler == "" = False
  | otherwise = match readFile (joinPath inputs.pnStdlibDir "core.mdki")
    Err _ => False
    Ok text => match readInterfaceKey text
      Ok key =>
        key.ikCompiler /= ""
          && isNone (keysMatch key (preludeInterfaceKey "core.mdk" inputs))
      Err _ => False

-- The verdict of this process's load of the declarations, with its inputs.  A
-- body that fails to decode on first demand turns it stale.
preludeDeclsRef : Ref (Option (PreludeInputs, FileVerdict))
preludeDeclsRef = Ref None

-- Hand `core.mdkd`'s trees for [inputs] to the desugar memo, once per process
-- per input; whether they were taken.
export
takePreludeDecls : PreludeInputs -> <IO> Bool
takePreludeDecls inputs = match !preludeDeclsRef
  Some (seen, FileLoaded) if seen == inputs => True
  Some (seen, _) if seen == inputs => False
  _ =>
    let (verdict, covered) = readPreludeDecls inputs
    preludeDeclsRef := Some (inputs, verdict)
    match covered
      Some body =>
        holdPreludeDecls inputs body
        True
      None => False

-- One decoder per text over the digest-checked [covered] bytes.  The body is
-- decoded once, on the first demand of either text, and each tree is moved onto
-- the binder counter as it stands at that text's own demand, as a desugar there
-- would have minted it.
holdPreludeDecls : PreludeInputs -> String -> Unit
holdPreludeDecls inputs covered =
  let decoded = Ref None
  let value =
    _ => match decoded.value
      Some pd => pd
      None =>
        let pd = match acceptedDeclsBody covered
          Ok v => Some v
          Err fault =>
            preludeDeclsRef := Some (inputs, FileStale (faultComponent fault))
            None
        decoded := Some pd
        pd
  registerPreludeTree inputs.pnRuntimeSrc (pd => pd.pdRuntime) value
  registerPreludeTree inputs.pnCoreSrc (pd => pd.pdCore) value

-- The decoder of [src]'s declarations: [pick] takes its tree out of what
-- [value] decodes.
registerPreludeTree : String ->
  (PreludeDecls -> PreludeTree) ->
  (Unit -> Option PreludeDecls) ->
  Unit
registerPreludeTree src pick value =
  registerPreludeDecls src (_ => map (pd => placed (pick pd)) (value ()))

-- [tree]'s declarations, whose binder ordinals run from its base, moved onto the
-- next ordinals of the counter.
placed : PreludeTree -> List Decl
placed tree =
  let first = reserveBinderOrdinals tree.ptBinders
  if first == tree.ptBase then
    tree.ptDecls
  else
    relocDecls (first - tree.ptBase) tree.ptDecls

-- The declarations' verdict for [inputs]: this process's load, or for a process
-- that did not load them (a `test` supervisor), the files read now.
export
preludeDeclsVerdict : PreludeInputs -> <IO> FileVerdict
preludeDeclsVerdict inputs = match !preludeDeclsRef
  Some (seen, verdict) if seen == inputs => verdict
  _ => fst (readPreludeDecls inputs)

-- How a verb reports one of the prelude files' stale lines: under MEDAKA_STRICT
-- a stop through [stop]; staged through [staging] when the verb's machine channel
-- is stderr (`run --json`, docs/ops/CLI-CONFORMANCE.md section 4); else one line
-- of prose on stderr.
export
reportStaleLine : (String -> <IO> Unit) ->
  Option (String -> Unit) ->
  Option String ->
  <IO> Unit
reportStaleLine _ _ None = ()
reportStaleLine stop staging (Some msg)
  | envOr "MEDAKA_STRICT" "" /= "" = stop msg
  | otherwise = match staging
    Some stage => stage msg
    None => ePutStrLn msg

-- ---- the prelude's elaborated trees ----
-- `<stdlib>/core.mdke`, written beside `core.mdki` by the same `medaka interface
-- write`, holds core's elaborated, dict-passed trees.  A process that loads it
-- holds them, and a tree-arm drive that also hits the interface skips core's
-- pass; any other verdict leaves the drives to elaborate `core.mdk`.
-- The environment variable an emitter child reads the compiler identity from.
-- The child is built without one, so the `medaka` that spawns it hands over its
-- own: the two are built together, and the files were written by that `medaka`.
export
preludeCompilerEnv : String
preludeCompilerEnv = "MEDAKA_PRELUDE_COMPILER"

-- How `<stdlibDir>/core.mdke` stands against [inputs], with its value when
-- [decode] asks for it.  Without, only the header and the digest are read: a
-- verb whose own process takes no trees reports the verdict and nothing more.
readPreludeTrees : Bool ->
  PreludeInputs ->
  <IO> (FileVerdict, Option PreludeElab)
readPreludeTrees decode inputs =
  let (verdict, value) =
    verdictOfFile
      "core.mdke"
      FileMissing
      elabKeyOf
      (gate text =>
        if decode then
          map (kv => Some (snd kv)) (readElabFileGated gate text)
        else
          map (_ => None) (readElabKeyGated gate text))
      inputs
  let held = optionOr None value
  match verdict
    FileLoaded => withInterface decode inputs held
    _ => (verdict, None)

-- A fresh trees file is only a hit beside an interface that loads: the tree arm
-- joins the trees to the interface's cache, so the loss of either one is the
-- loss of the lever.  The component names the interface file.
withInterface : Bool ->
  PreludeInputs ->
  Option PreludeElab ->
  <IO> (FileVerdict, Option PreludeElab)
withInterface decode inputs value =
  match (if decode then
    loadPreludeInterface inputs
  else
    readPreludeInterface inputs)
    FileLoaded => (FileLoaded, value)
    FileMissing => (FileStale "interface", None)
    FileStale component => (FileStale "interface \{component}", None)
    FileDisabled => (FileDisabled, None)

-- The verdict of this process's load of the trees, with the inputs it was for.
preludeTreesRef : Ref (Option (PreludeInputs, FileVerdict))
preludeTreesRef = Ref None

-- `readPreludeTrees`, once per process per input, holding the trees on a load
-- under the generation the desugar cache gives the two texts.
export
loadPreludeElab : PreludeInputs -> <IO> FileVerdict
loadPreludeElab inputs = match !preludeTreesRef
  Some (seen, verdict) if seen == inputs => verdict
  _ =>
    let (verdict, value) = readPreludeTrees True inputs
    let _ = match value
      Some pe =>
        seedPreludeElab
          (preludeGeneration inputs.pnRuntimeSrc inputs.pnCoreSrc)
          pe
      None => ()
    preludeTreesRef := Some (inputs, verdict)
    verdict

-- Whether this process has made its load of the trees.
export
treesLoaded : Unit -> Bool
treesLoaded () = isSome !preludeTreesRef

-- [inputs] for a drive over [coreDecls], keyed for the tree arm when this
-- process holds the shipped prelude and [coreDecls] are all of core: a drive
-- over a trimmed prelude is not the core the trees were written for.
export
withHeldPrelude : List Decl -> DriveInputs -> DriveInputs
withHeldPrelude coreDecls inputs = match !preludeTreesRef
  Some (held, _) =>
    if length coreDecls == length (desugaredPrelude held.pnCoreSrc) then
      keyedInputs (preludeGeneration held.pnRuntimeSrc held.pnCoreSrc) inputs
    else
      inputs
  None => inputs

keyedInputs : (Int, Int) -> DriveInputs -> DriveInputs
keyedInputs key inputs = { inputs | diPreludeKey = Some key }

-- The verdict alone, for a verb that reports it while its children take the trees.
export
checkPreludeElab : PreludeInputs -> <IO> FileVerdict
checkPreludeElab inputs = fst (readPreludeTrees False inputs)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false) (mem "envOr" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false) (mem "registerPreludeDecls" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "reserveBinderOrdinals" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true) (mem "KeyGate" false) (mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "InterfaceSection" false) (mem "readInterfaceGated" false) (mem "readInterfaceKey" false) (mem "cacheOfSections" false) (mem "interfaceFormatVersion" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" false) (mem "interfaceKeyOf" false) (mem "keysMatch" false) (mem "seedPreludeInterface" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "elabKeyOf" false) (mem "readElabFileGated" false) (mem "readElabKeyGated" false) (mem "relocDecls" false) (mem "seedPreludeElab" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "PreludeDecls" true) (mem "PreludeTree" true) (mem "acceptedDeclsBody" false) (mem "declsKeyOf" false) (mem "readDeclsFramedGated" false))))
(DData Public "FileVerdict" () ((variant "FileLoaded" (ConPos)) (variant "FileMissing" (ConPos)) (variant "FileStale" (ConPos (TyCon "String"))) (variant "FileDisabled" (ConPos))) ())
(DData Public "SideFile" () ((variant "InterfaceFile" (ConPos)) (variant "TreesFile" (ConPos)) (variant "DeclsFile" (ConPos))) ())
(DData Public "PreludeInputs" () ((variant "PreludeInputs" (ConNamed (field "pnStdlibDir" (TyCon "String")) (field "pnRuntimeSrc" (TyCon "String")) (field "pnCoreSrc" (TyCon "String")) (field "pnCompiler" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "PreludeInputs")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$a0")) (rf "pnRuntimeSrc" (PVar "$der$a1")) (rf "pnCoreSrc" (PVar "$der$a2")) (rf "pnCompiler" (PVar "$der$a3"))) false) (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$b0")) (rf "pnRuntimeSrc" (PVar "$der$b1")) (rf "pnCoreSrc" (PVar "$der$b2")) (rf "pnCompiler" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DTypeSig false "preludeSourceHashesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "preludeSourceHashesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "preludeSourceHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeSourceHash" ((PVar "src")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "src")) (EUnOp "!" (EVar "preludeSourceHashesRef"))) (arm (PCon "Some" (PVar "h")) () (EVar "h")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "h") (EApp (EVar "sha256Hex") (EVar "src"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeSourceHashesRef")) (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "src") (EVar "h")) (EUnOp "!" (EVar "preludeSourceHashesRef")))))) (DoExpr (EVar "h"))))))
(DTypeSig true "preludeInterfaceKey" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyCon "InterfaceKey"))))
(DFunDef false "preludeInterfaceKey" ((PVar "coreName") (PVar "inputs")) (EApp (EApp (EApp (EVar "interfaceKeyOf") (EVar "interfaceFormatVersion")) (EListLit (ETuple (ELit (LString "runtime.mdk")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (ETuple (EVar "coreName") (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc"))))) (EFieldAccess (EVar "inputs") "pnCompiler")))
(DTypeSig true "shippedInputs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs")))))
(DFunDef false "shippedInputs" ((PVar "stdlibDir") (PVar "rsrc") (PVar "csrc")) (EApp (EApp (EApp (EApp (EVar "shippedInputsFor") (EApp (EVar "buildFingerprint") (ELit LUnit))) (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")))
(DTypeSig true "shippedInputsFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs"))))))
(DFunDef false "shippedInputsFor" ((PVar "compiler") (PVar "stdlibDir") (PVar "rsrc") (PVar "csrc")) (ERecordCreate "PreludeInputs" ((fa "pnStdlibDir" (EVar "stdlibDir")) (fa "pnRuntimeSrc" (EVar "rsrc")) (fa "pnCoreSrc" (EVar "csrc")) (fa "pnCompiler" (EVar "compiler")))))
(DTypeSig true "faultComponent" (TyFun (TyCon "InterfaceFault") (TyCon "String")))
(DFunDef false "faultComponent" ((PCon "WrongFormat" PWild)) (ELit (LString "format")))
(DFunDef false "faultComponent" ((PCon "Malformed" PWild)) (ELit (LString "file")))
(DFunDef false "faultComponent" ((PCon "StaleKey" (PVar "component"))) (EVar "component"))
(DTypeSig false "verdictOfFile" (TyFun (TyCon "String") (TyFun (TyCon "FileVerdict") (TyFun (TyFun (TyCon "InterfaceKey") (TyCon "InterfaceKey")) (TyFun (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyVar "a")))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyVar "a"))))))))))
(DFunDef false "verdictOfFile" ((PVar "file") (PVar "absent") (PVar "keyOf") (PVar "read") (PVar "inputs")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_INTERFACE"))) (ELit (LString ""))) (ELit (LString ""))) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "file"))) (arm (PCon "Err" PWild) () (ETuple (EVar "absent") (EVar "None"))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "read") (EApp (EApp (EVar "freshKey") (EApp (EVar "keyOf") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))) (EVar "inputs"))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (ETuple (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))) (EVar "None"))) (arm (PCon "Ok" (PVar "value")) () (ETuple (EVar "FileLoaded") (EApp (EVar "Some") (EVar "value"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "freshKey" (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeInputs") (TyCon "KeyGate"))))
(DFunDef false "freshKey" ((PVar "expected") (PVar "inputs") (PVar "key")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString "")))) (EApp (EVar "Some") (ELit (LString "compiler"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "readPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "readPreludeInterface" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EVar "interfaceSections") (EVar "inputs"))))
(DTypeSig false "interfaceSections" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "InterfaceSection")))))))
(DFunDef false "interfaceSections" ((PVar "inputs")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdki"))) (EVar "FileMissing")) (ELam ((PVar "key")) (EVar "key"))) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EVar "map") (ELam ((PVar "fr")) (EFieldAccess (EApp (EVar "fst") (EVar "fr")) "ifSections"))) (EApp (EApp (EVar "readInterfaceGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")))
(DTypeSig false "preludeVerdictRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeVerdictRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeInterface" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeVerdictRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "sections")) (EApp (EVar "interfaceSections") (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "sections") (arm (PCon "Some" (PVar "found")) () (EApp (EApp (EVar "seedPreludeInterface") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EApp (EVar "cacheOfSections") (EVar "found")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeVerdictRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "staleLine" (TyFun (TyCon "SideFile") (TyFun (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "staleLine" ((PCon "InterfaceFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude interface stale: checking stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "TreesFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude trees stale: elaborating stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "DeclsFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude decls stale: parsing stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" (PWild PWild) (EVar "None"))
(DTypeSig true "lastPreludeStaleLine" (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastPreludeStaleLine" (PWild) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "preludeVerdictRef"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "verdict")) () (EApp (EApp (EVar "staleLine") (EVar "InterfaceFile")) (EVar "verdict")))))))
(DTypeSig false "readPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readPreludeDecls" ((PVar "inputs")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_INTERFACE"))) (ELit (LString ""))) (ELit (LString ""))) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EApp (EVar "not") (EApp (EVar "interfaceHeaderFresh") (EVar "inputs"))) (ETuple (EVar "FileMissing") (EVar "None")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdkd"))) (EApp (EVar "FileStale") (ELit (LString "missing")))) (EVar "declsKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "readDeclsFramedGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "interfaceHeaderFresh" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "interfaceHeaderFresh" ((PVar "inputs")) (EIf (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdki")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "readInterfaceKey") (EVar "text")) (arm (PCon "Ok" (PVar "key")) () (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString ""))) (EApp (EVar "isNone") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))))) (arm (PCon "Err" PWild) () (EVar "False"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "preludeDeclsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeDeclsRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "takePreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "takePreludeDecls" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PCon "FileLoaded"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "True")) (arm (PCon "Some" (PTuple (PVar "seen") PWild)) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "False")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "covered")) (EApp (EVar "readPreludeDecls") (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EMatch (EVar "covered") (arm (PCon "Some" (PVar "body")) () (EBlock (DoExpr (EApp (EApp (EVar "holdPreludeDecls") (EVar "inputs")) (EVar "body"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EVar "False"))))))))
(DTypeSig false "holdPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "holdPreludeDecls" ((PVar "inputs") (PVar "covered")) (EBlock (DoLet false false (PVar "decoded") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "value") (ELam (PWild) (EMatch (EFieldAccess (EVar "decoded") "value") (arm (PCon "Some" (PVar "pd")) () (EVar "pd")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "pd") (EMatch (EApp (EVar "acceptedDeclsBody") (EVar "covered")) (arm (PCon "Ok" (PVar "v")) () (EApp (EVar "Some") (EVar "v"))) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))))))) (DoExpr (EVar "None")))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "decoded")) (EApp (EVar "Some") (EVar "pd")))) (DoExpr (EVar "pd"))))))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdRuntime"))) (EVar "value"))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdCore"))) (EVar "value")))))
(DTypeSig false "registerPreludeTree" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "PreludeDecls") (TyCon "PreludeTree")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "PreludeDecls"))) (TyCon "Unit")))))
(DFunDef false "registerPreludeTree" ((PVar "src") (PVar "pick") (PVar "value")) (EApp (EApp (EVar "registerPreludeDecls") (EVar "src")) (ELam (PWild) (EApp (EApp (EVar "map") (ELam ((PVar "pd")) (EApp (EVar "placed") (EApp (EVar "pick") (EVar "pd"))))) (EApp (EVar "value") (ELit LUnit))))))
(DTypeSig false "placed" (TyFun (TyCon "PreludeTree") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "placed" ((PVar "tree")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "reserveBinderOrdinals") (EFieldAccess (EVar "tree") "ptBinders"))) (DoExpr (EIf (EBinOp "==" (EVar "first") (EFieldAccess (EVar "tree") "ptBase")) (EFieldAccess (EVar "tree") "ptDecls") (EApp (EApp (EVar "relocDecls") (EBinOp "-" (EVar "first") (EFieldAccess (EVar "tree") "ptBase"))) (EFieldAccess (EVar "tree") "ptDecls"))))))
(DTypeSig true "preludeDeclsVerdict" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "preludeDeclsVerdict" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EApp (EVar "fst") (EApp (EVar "readPreludeDecls") (EVar "inputs"))))))
(DTypeSig true "reportStaleLine" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportStaleLine" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportStaleLine" ((PVar "stop") (PVar "staging") (PCon "Some" (PVar "msg"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "stop") (EVar "msg")) (EIf (EVar "otherwise") (EMatch (EVar "staging") (arm (PCon "Some" (PVar "stage")) () (EApp (EVar "stage") (EVar "msg"))) (arm (PCon "None") () (EApp (EVar "ePutStrLn") (EVar "msg")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "preludeCompilerEnv" (TyCon "String"))
(DFunDef false "preludeCompilerEnv" () (ELit (LString "MEDAKA_PRELUDE_COMPILER")))
(DTypeSig false "readPreludeTrees" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab")))))))
(DFunDef false "readPreludeTrees" ((PVar "decode") (PVar "inputs")) (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdke"))) (EVar "FileMissing")) (EVar "elabKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EIf (EVar "decode") (EApp (EApp (EVar "map") (ELam ((PVar "kv")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "kv"))))) (EApp (EApp (EVar "readElabFileGated") (EVar "gate")) (EVar "text"))) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "None"))) (EApp (EApp (EVar "readElabKeyGated") (EVar "gate")) (EVar "text")))))) (EVar "inputs"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "optionOr") (EVar "None")) (EVar "value"))) (DoExpr (EMatch (EVar "verdict") (arm (PCon "FileLoaded") () (EApp (EApp (EApp (EVar "withInterface") (EVar "decode")) (EVar "inputs")) (EVar "held"))) (arm PWild () (ETuple (EVar "verdict") (EVar "None")))))))
(DTypeSig false "withInterface" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "PreludeElab")) (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab"))))))))
(DFunDef false "withInterface" ((PVar "decode") (PVar "inputs") (PVar "value")) (EMatch (EIf (EVar "decode") (EApp (EVar "loadPreludeInterface") (EVar "inputs")) (EApp (EVar "readPreludeInterface") (EVar "inputs"))) (arm (PCon "FileLoaded") () (ETuple (EVar "FileLoaded") (EVar "value"))) (arm (PCon "FileMissing") () (ETuple (EApp (EVar "FileStale") (ELit (LString "interface"))) (EVar "None"))) (arm (PCon "FileStale" (PVar "component")) () (ETuple (EApp (EVar "FileStale") (EBinOp "++" (EBinOp "++" (ELit (LString "interface ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString "")))) (EVar "None"))) (arm (PCon "FileDisabled") () (ETuple (EVar "FileDisabled") (EVar "None")))))
(DTypeSig false "preludeTreesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeTreesRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeElab" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EVar "readPreludeTrees") (EVar "True")) (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "value") (arm (PCon "Some" (PVar "pe")) () (EApp (EApp (EVar "seedPreludeElab") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "pe"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeTreesRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "treesLoaded" (TyFun (TyCon "Unit") (TyCon "Bool")))
(DFunDef false "treesLoaded" ((PLit LUnit)) (EApp (EVar "isSome") (EUnOp "!" (EVar "preludeTreesRef"))))
(DTypeSig true "withHeldPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "withHeldPrelude" ((PVar "coreDecls") (PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "held") PWild)) () (EIf (EBinOp "==" (EApp (EVar "length") (EVar "coreDecls")) (EApp (EVar "length") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "held") "pnCoreSrc")))) (EApp (EApp (EVar "keyedInputs") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "held") "pnRuntimeSrc")) (EFieldAccess (EVar "held") "pnCoreSrc"))) (EVar "inputs")) (EVar "inputs"))) (arm (PCon "None") () (EVar "inputs"))))
(DTypeSig false "keyedInputs" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "keyedInputs" ((PVar "key") (PVar "inputs")) (ERecordUpdate (EVar "inputs") ((fa "diPreludeKey" (EApp (EVar "Some") (EVar "key"))))))
(DTypeSig true "checkPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "checkPreludeElab" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EApp (EVar "readPreludeTrees") (EVar "False")) (EVar "inputs"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false) (mem "envOr" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false) (mem "registerPreludeDecls" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "reserveBinderOrdinals" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true) (mem "KeyGate" false) (mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "InterfaceSection" false) (mem "readInterfaceGated" false) (mem "readInterfaceKey" false) (mem "cacheOfSections" false) (mem "interfaceFormatVersion" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" false) (mem "interfaceKeyOf" false) (mem "keysMatch" false) (mem "seedPreludeInterface" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "elabKeyOf" false) (mem "readElabFileGated" false) (mem "readElabKeyGated" false) (mem "relocDecls" false) (mem "seedPreludeElab" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "PreludeDecls" true) (mem "PreludeTree" true) (mem "acceptedDeclsBody" false) (mem "declsKeyOf" false) (mem "readDeclsFramedGated" false))))
(DData Public "FileVerdict" () ((variant "FileLoaded" (ConPos)) (variant "FileMissing" (ConPos)) (variant "FileStale" (ConPos (TyCon "String"))) (variant "FileDisabled" (ConPos))) ())
(DData Public "SideFile" () ((variant "InterfaceFile" (ConPos)) (variant "TreesFile" (ConPos)) (variant "DeclsFile" (ConPos))) ())
(DData Public "PreludeInputs" () ((variant "PreludeInputs" (ConNamed (field "pnStdlibDir" (TyCon "String")) (field "pnRuntimeSrc" (TyCon "String")) (field "pnCoreSrc" (TyCon "String")) (field "pnCompiler" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "PreludeInputs")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$a0")) (rf "pnRuntimeSrc" (PVar "$der$a1")) (rf "pnCoreSrc" (PVar "$der$a2")) (rf "pnCompiler" (PVar "$der$a3"))) false) (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$b0")) (rf "pnRuntimeSrc" (PVar "$der$b1")) (rf "pnCoreSrc" (PVar "$der$b2")) (rf "pnCompiler" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DTypeSig false "preludeSourceHashesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "preludeSourceHashesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "preludeSourceHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeSourceHash" ((PVar "src")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "src")) (EUnOp "!" (EVar "preludeSourceHashesRef"))) (arm (PCon "Some" (PVar "h")) () (EVar "h")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "h") (EApp (EVar "sha256Hex") (EVar "src"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeSourceHashesRef")) (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "src") (EVar "h")) (EUnOp "!" (EVar "preludeSourceHashesRef")))))) (DoExpr (EVar "h"))))))
(DTypeSig true "preludeInterfaceKey" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyCon "InterfaceKey"))))
(DFunDef false "preludeInterfaceKey" ((PVar "coreName") (PVar "inputs")) (EApp (EApp (EApp (EVar "interfaceKeyOf") (EVar "interfaceFormatVersion")) (EListLit (ETuple (ELit (LString "runtime.mdk")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (ETuple (EVar "coreName") (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc"))))) (EFieldAccess (EVar "inputs") "pnCompiler")))
(DTypeSig true "shippedInputs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs")))))
(DFunDef false "shippedInputs" ((PVar "stdlibDir") (PVar "rsrc") (PVar "csrc")) (EApp (EApp (EApp (EApp (EVar "shippedInputsFor") (EApp (EVar "buildFingerprint") (ELit LUnit))) (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")))
(DTypeSig true "shippedInputsFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs"))))))
(DFunDef false "shippedInputsFor" ((PVar "compiler") (PVar "stdlibDir") (PVar "rsrc") (PVar "csrc")) (ERecordCreate "PreludeInputs" ((fa "pnStdlibDir" (EVar "stdlibDir")) (fa "pnRuntimeSrc" (EVar "rsrc")) (fa "pnCoreSrc" (EVar "csrc")) (fa "pnCompiler" (EVar "compiler")))))
(DTypeSig true "faultComponent" (TyFun (TyCon "InterfaceFault") (TyCon "String")))
(DFunDef false "faultComponent" ((PCon "WrongFormat" PWild)) (ELit (LString "format")))
(DFunDef false "faultComponent" ((PCon "Malformed" PWild)) (ELit (LString "file")))
(DFunDef false "faultComponent" ((PCon "StaleKey" (PVar "component"))) (EVar "component"))
(DTypeSig false "verdictOfFile" (TyFun (TyCon "String") (TyFun (TyCon "FileVerdict") (TyFun (TyFun (TyCon "InterfaceKey") (TyCon "InterfaceKey")) (TyFun (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyVar "a")))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyVar "a"))))))))))
(DFunDef false "verdictOfFile" ((PVar "file") (PVar "absent") (PVar "keyOf") (PVar "read") (PVar "inputs")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_INTERFACE"))) (ELit (LString ""))) (ELit (LString ""))) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "file"))) (arm (PCon "Err" PWild) () (ETuple (EVar "absent") (EVar "None"))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "read") (EApp (EApp (EVar "freshKey") (EApp (EVar "keyOf") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))) (EVar "inputs"))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (ETuple (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))) (EVar "None"))) (arm (PCon "Ok" (PVar "value")) () (ETuple (EVar "FileLoaded") (EApp (EVar "Some") (EVar "value"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "freshKey" (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeInputs") (TyCon "KeyGate"))))
(DFunDef false "freshKey" ((PVar "expected") (PVar "inputs") (PVar "key")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString "")))) (EApp (EVar "Some") (ELit (LString "compiler"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "readPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "readPreludeInterface" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EVar "interfaceSections") (EVar "inputs"))))
(DTypeSig false "interfaceSections" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "InterfaceSection")))))))
(DFunDef false "interfaceSections" ((PVar "inputs")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdki"))) (EVar "FileMissing")) (ELam ((PVar "key")) (EVar "key"))) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fr")) (EFieldAccess (EApp (EVar "fst") (EVar "fr")) "ifSections"))) (EApp (EApp (EVar "readInterfaceGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")))
(DTypeSig false "preludeVerdictRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeVerdictRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeInterface" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeVerdictRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "sections")) (EApp (EVar "interfaceSections") (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "sections") (arm (PCon "Some" (PVar "found")) () (EApp (EApp (EVar "seedPreludeInterface") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EApp (EVar "cacheOfSections") (EVar "found")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeVerdictRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "staleLine" (TyFun (TyCon "SideFile") (TyFun (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "staleLine" ((PCon "InterfaceFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude interface stale: checking stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "TreesFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude trees stale: elaborating stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "DeclsFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude decls stale: parsing stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" (PWild PWild) (EVar "None"))
(DTypeSig true "lastPreludeStaleLine" (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastPreludeStaleLine" (PWild) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "preludeVerdictRef"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "verdict")) () (EApp (EApp (EVar "staleLine") (EVar "InterfaceFile")) (EVar "verdict")))))))
(DTypeSig false "readPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readPreludeDecls" ((PVar "inputs")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_INTERFACE"))) (ELit (LString ""))) (ELit (LString ""))) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EApp (EVar "not") (EApp (EVar "interfaceHeaderFresh") (EVar "inputs"))) (ETuple (EVar "FileMissing") (EVar "None")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdkd"))) (EApp (EVar "FileStale") (ELit (LString "missing")))) (EVar "declsKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "readDeclsFramedGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "interfaceHeaderFresh" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "interfaceHeaderFresh" ((PVar "inputs")) (EIf (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdki")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "readInterfaceKey") (EVar "text")) (arm (PCon "Ok" (PVar "key")) () (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString ""))) (EApp (EVar "isNone") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))))) (arm (PCon "Err" PWild) () (EVar "False"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "preludeDeclsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeDeclsRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "takePreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "takePreludeDecls" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PCon "FileLoaded"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "True")) (arm (PCon "Some" (PTuple (PVar "seen") PWild)) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "False")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "covered")) (EApp (EVar "readPreludeDecls") (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EMatch (EVar "covered") (arm (PCon "Some" (PVar "body")) () (EBlock (DoExpr (EApp (EApp (EVar "holdPreludeDecls") (EVar "inputs")) (EVar "body"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EVar "False"))))))))
(DTypeSig false "holdPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "holdPreludeDecls" ((PVar "inputs") (PVar "covered")) (EBlock (DoLet false false (PVar "decoded") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "value") (ELam (PWild) (EMatch (EFieldAccess (EVar "decoded") "value") (arm (PCon "Some" (PVar "pd")) () (EVar "pd")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "pd") (EMatch (EApp (EVar "acceptedDeclsBody") (EVar "covered")) (arm (PCon "Ok" (PVar "v")) () (EApp (EVar "Some") (EVar "v"))) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))))))) (DoExpr (EVar "None")))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "decoded")) (EApp (EVar "Some") (EVar "pd")))) (DoExpr (EVar "pd"))))))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdRuntime"))) (EVar "value"))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdCore"))) (EVar "value")))))
(DTypeSig false "registerPreludeTree" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "PreludeDecls") (TyCon "PreludeTree")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "PreludeDecls"))) (TyCon "Unit")))))
(DFunDef false "registerPreludeTree" ((PVar "src") (PVar "pick") (PVar "value")) (EApp (EApp (EVar "registerPreludeDecls") (EVar "src")) (ELam (PWild) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pd")) (EApp (EVar "placed") (EApp (EVar "pick") (EVar "pd"))))) (EApp (EVar "value") (ELit LUnit))))))
(DTypeSig false "placed" (TyFun (TyCon "PreludeTree") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "placed" ((PVar "tree")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "reserveBinderOrdinals") (EFieldAccess (EVar "tree") "ptBinders"))) (DoExpr (EIf (EBinOp "==" (EVar "first") (EFieldAccess (EVar "tree") "ptBase")) (EFieldAccess (EVar "tree") "ptDecls") (EApp (EApp (EVar "relocDecls") (EBinOp "-" (EVar "first") (EFieldAccess (EVar "tree") "ptBase"))) (EFieldAccess (EVar "tree") "ptDecls"))))))
(DTypeSig true "preludeDeclsVerdict" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "preludeDeclsVerdict" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EApp (EVar "fst") (EApp (EVar "readPreludeDecls") (EVar "inputs"))))))
(DTypeSig true "reportStaleLine" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportStaleLine" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportStaleLine" ((PVar "stop") (PVar "staging") (PCon "Some" (PVar "msg"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "stop") (EVar "msg")) (EIf (EVar "otherwise") (EMatch (EVar "staging") (arm (PCon "Some" (PVar "stage")) () (EApp (EVar "stage") (EVar "msg"))) (arm (PCon "None") () (EApp (EVar "ePutStrLn") (EVar "msg")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "preludeCompilerEnv" (TyCon "String"))
(DFunDef false "preludeCompilerEnv" () (ELit (LString "MEDAKA_PRELUDE_COMPILER")))
(DTypeSig false "readPreludeTrees" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab")))))))
(DFunDef false "readPreludeTrees" ((PVar "decode") (PVar "inputs")) (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdke"))) (EVar "FileMissing")) (EVar "elabKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EIf (EVar "decode") (EApp (EApp (EMethodRef "map") (ELam ((PVar "kv")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "kv"))))) (EApp (EApp (EVar "readElabFileGated") (EVar "gate")) (EVar "text"))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "None"))) (EApp (EApp (EVar "readElabKeyGated") (EVar "gate")) (EVar "text")))))) (EVar "inputs"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "optionOr") (EVar "None")) (EVar "value"))) (DoExpr (EMatch (EVar "verdict") (arm (PCon "FileLoaded") () (EApp (EApp (EApp (EVar "withInterface") (EVar "decode")) (EVar "inputs")) (EVar "held"))) (arm PWild () (ETuple (EVar "verdict") (EVar "None")))))))
(DTypeSig false "withInterface" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "PreludeElab")) (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab"))))))))
(DFunDef false "withInterface" ((PVar "decode") (PVar "inputs") (PVar "value")) (EMatch (EIf (EVar "decode") (EApp (EVar "loadPreludeInterface") (EVar "inputs")) (EApp (EVar "readPreludeInterface") (EVar "inputs"))) (arm (PCon "FileLoaded") () (ETuple (EVar "FileLoaded") (EVar "value"))) (arm (PCon "FileMissing") () (ETuple (EApp (EVar "FileStale") (ELit (LString "interface"))) (EVar "None"))) (arm (PCon "FileStale" (PVar "component")) () (ETuple (EApp (EVar "FileStale") (EBinOp "++" (EBinOp "++" (ELit (LString "interface ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString "")))) (EVar "None"))) (arm (PCon "FileDisabled") () (ETuple (EVar "FileDisabled") (EVar "None")))))
(DTypeSig false "preludeTreesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeTreesRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeElab" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EVar "readPreludeTrees") (EVar "True")) (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "value") (arm (PCon "Some" (PVar "pe")) () (EApp (EApp (EVar "seedPreludeElab") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "pe"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeTreesRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "treesLoaded" (TyFun (TyCon "Unit") (TyCon "Bool")))
(DFunDef false "treesLoaded" ((PLit LUnit)) (EApp (EVar "isSome") (EUnOp "!" (EVar "preludeTreesRef"))))
(DTypeSig true "withHeldPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "withHeldPrelude" ((PVar "coreDecls") (PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "held") PWild)) () (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "coreDecls")) (EApp (EMethodRef "length") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "held") "pnCoreSrc")))) (EApp (EApp (EVar "keyedInputs") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "held") "pnRuntimeSrc")) (EFieldAccess (EVar "held") "pnCoreSrc"))) (EVar "inputs")) (EVar "inputs"))) (arm (PCon "None") () (EVar "inputs"))))
(DTypeSig false "keyedInputs" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "keyedInputs" ((PVar "key") (PVar "inputs")) (ERecordUpdate (EVar "inputs") ((fa "diPreludeKey" (EApp (EVar "Some") (EVar "key"))))))
(DTypeSig true "checkPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "checkPreludeElab" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EApp (EVar "readPreludeTrees") (EVar "False")) (EVar "inputs"))))
