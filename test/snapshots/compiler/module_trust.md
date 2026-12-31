# META
source_lines=348
stages=DESUGAR,MARK
# SOURCE
-- Which modules of a program may name an internal extern, and which the stdlib owns:
-- both judge the file a module was read from and the root of its home, as the load
-- recorded them, and never its name.

import support.path.{dirOf, canonicalOrSelf, joinPath}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omHasKey,
}
import frontend.ast.{Decl(..)}
import frontend.resolve_trust.{TrustClass(..), TrustClasses(..)}
import driver.package_graph.{ImportTarget(..), declaredContext, resolveImport}
import list.{drop, last}
import support.util.{
  contains,
  reverseL,
  startsWith,
}

import driver.entry_file.{stdinEntry, entryDirectory, entryFileOf}
import driver.load_records.{loadedHomeOf, LoadedDecls(..), idAndDecls}
import driver.module_path.{underDir}
import driver.project_manifest.{readDeps, manifestAllowsInternal}
import driver.search_roots.{findProjectRoot}

-- The ids of the [mods] trusted to refer to internal externs (arrayGetUnsafe, …),
-- and the class of each of the others, by which its error names the remedy
-- (`TrustClass`).
--
-- The stdlib is always trusted.  The modules under the entry's own search `roots`
-- are too when its project's manifest says `allow-internal = true`.  The key is what
-- counts and not that there is a manifest, which every project has: the privilege
-- has to be asked for.  A dependency has a root of its own and is never trusted,
-- whatever its manifest says, nor is a file outside a project.  The compiler's
-- manifest has the key, since its sources use the array kernels.
-- `--allow-internal` lifts the guard on the verbs that take it.
--
-- What is judged is the file a module was read from and the root of its home, as
-- the load recorded them (`moduleHomeOf`), and never its name: a user's `array.mdk`
-- is not the stdlib's `array`.  Both sides are compared by real path, since a root
-- may be relative.
export
projectTrust : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> (List String, TrustClasses)
projectTrust entry roots stdlibRoot mods = match entryProjectRoot roots entry
  Some projectRoot =>
    let trustedRoots =
      internalTrustedRoots (manifestAllowsInternal projectRoot) roots stdlibRoot
    trustAndClasses
      TrustOwnProject
      (judgedMods
        (readDeps projectRoot)
        roots
        stdlibRoot
        trustedRoots
        (map fst mods))
  None =>
    trustAndClasses
      (match entryDirectory entry
        None => TrustNoFile
        Some _ if entry == stdinEntry => TrustWorkingDirectory
        Some _ => TrustNoProject)
      (stdlibJudged [] roots stdlibRoot mods)

-- `projectTrust` for a program read for the claim its rows make (a run held to a
-- policy, `manifest`, `check-policy`).  An internal primitive performs
-- what no row records, and `allow-internal` is the program's own word, so the
-- key is not read: the stdlib's modules alone are trusted.
export
heldTrust : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> (List String, TrustClasses)
heldTrust entry roots stdlibRoot mods =
  trustAndClasses
    TrustHeld
    (stdlibJudged (entryDeps roots entry) roots stdlibRoot mods)

-- The project root of the entry [entry] of a load over [roots], found from its
-- file (`entryFileOf`); none for an entry with no directory.
entryProjectRoot : List String -> String -> <IO> Option String
entryProjectRoot roots entry = do
  _ <- entryDirectory entry
  findProjectRoot (dirOf (entryFileOf roots entry))

-- What the manifest of the entry's project declares, or nothing for an entry of
-- no project.
entryDeps : List String -> String -> <IO> List (String, String)
entryDeps roots entry = option [] readDeps (entryProjectRoot roots entry)

trustAndClasses : TrustClass ->
  List ModuleJudgement ->
  (List String, TrustClasses)
trustAndClasses own judged = (
  trustedNames judged,
  TrustClasses
    own
    (omFromNames
      (map (j => j.mjMod) (filter (j => j.mjForeign) judged))
      omEmpty),
)

-- The modules a judgement trusts.
trustedNames : List ModuleJudgement -> List String
trustedNames judged = map (j => j.mjMod) (filter (j => j.mjTrusted) judged)

-- The roots whose modules may reference internal-only externs: `stdlibRoot`
-- always, and the entry's own search `roots` when its project granted
-- `allow-internal` ([granted]).  They are real paths, as `judgedMods` compares
-- them.
internalTrustedRoots : Bool -> List String -> String -> <IO> List String
internalTrustedRoots granted roots stdlibRoot =
  if granted then
    map canonicalOrSelf (stdlibRoot :: roots)
  else
    [canonicalOrSelf stdlibRoot]

-- What the trust judgement says of one file: whether it may reference
-- internal-only externs, and the class of its project for the remedy of a refusal.
public export data EntryTrust = EntryTrust {
  etTrusted : Bool,
  etClass : TrustClass,
}

-- The judgement of the single file [file], read by no load: trusted when it
-- lies under `stdlibRoot`, or when the project holding it grants
-- `allow-internal` (a loose file with no `medaka.toml` is not granted); its
-- class is its project's, or no project's.  The judgement `projectTrust` makes
-- for the entry of a one-module graph, from one walk to the project root.
export
entryTrust : String -> String -> <IO> EntryTrust
entryTrust file stdlibRoot = entryTrustFrom findProjectRoot file stdlibRoot

-- `entryTrust` finding the project root of the file's directory with
-- [findRoot].
export
entryTrustFrom : (String -> <IO> Option String) ->
  String ->
  String ->
  <IO> EntryTrust
entryTrustFrom findRoot file stdlibRoot =
  let dir = dirOf file
  let (cls, granted) = match findRoot dir
    Some projectRoot => (TrustOwnProject, manifestAllowsInternal projectRoot)
    None => (TrustNoProject, False)
  EntryTrust {
    etTrusted =
      stdlibHolds stdlibRoot file
        || contains
          (canonicalOrSelf dir)
          (internalTrustedRoots granted [dir] stdlibRoot),
    etClass = cls,
  }

-- `entryTrust` for a file read as `heldTrust` reads a graph.
export
heldEntryTrust : String -> String -> <IO> EntryTrust
heldEntryTrust file stdlibRoot = EntryTrust {
  etTrusted = stdlibHolds stdlibRoot file,
  etClass = TrustHeld,
}

-- The [mods] whose `extern` declarations the stdlib wrote.  `projectTrust` answers
-- another question, whether a module may refer to an internal extern, and takes the
-- manifest's `allow-internal` for an answer.  This one reads no such key: a project
-- that could claim its externs for the stdlib would exempt them from the `FFI` label
-- typecheck puts on every other extern.
stdlibOwnedMods : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> List String
stdlibOwnedMods entry roots stdlibRoot mods =
  trustedNames (stdlibJudged (entryDeps roots entry) roots stdlibRoot mods)

-- `judgedMods` trusting `stdlibRoot` alone.
stdlibJudged : List (String, String) ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> List ModuleJudgement
stdlibJudged deps roots stdlibRoot mods =
  judgedMods deps roots stdlibRoot [canonicalOrSelf stdlibRoot] (map fst mods)

-- Whether the stdlib owns the entry, the last of [mods], and the ids of the modules
-- it owns (`stdlibOwnedMods`).  The entry's answer stands apart because a program of
-- one module is checked with no module id (`driveInputsFor`, `types/typecheck.mdk`).
export
stdlibOwnership : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> (Bool, List String)
stdlibOwnership entry roots stdlibRoot mods =
  let owned = stdlibOwnedMods entry roots stdlibRoot mods
  (contains (entryModIdOf mods) owned, owned)

-- Does [file] lie under the stdlib at [stdlibRoot]?
export
stdlibHolds : String -> String -> <IO> Bool
stdlibHolds stdlibRoot file =
  underDir (canonicalOrSelf stdlibRoot) (canonicalOrSelf file)

-- Is [file] the prelude of the stdlib at [stdlibRoot]?  A load answers by the id
-- it mints; this is for a file read without one.
export
isPreludeFile : String -> String -> <IO> Bool
isPreludeFile stdlibRoot file =
  canonicalOrSelf file == canonicalOrSelf (joinPath stdlibRoot "core.mdk")

-- `stdlibOwnership` of the one file [file], checked under the module id [mid]
-- with no graph loaded.
export
fileOwnership : String -> String -> String -> <IO> (Bool, List String)
fileOwnership stdlibRoot file mid =
  if stdlibHolds stdlibRoot file then (True, [mid]) else (False, [])

-- The files of the modules a program reads from outside its own project: the stdlib's
-- and its dependencies'.  The entry, which the loader puts last, is the program's own
-- wherever it lies.
export
foreignFiles : String ->
  List String ->
  String ->
  List LoadedDecls ->
  <IO> OrdMap Unit
foreignFiles entry roots stdlibRoot mods =
  let imported = reverseL (drop 1 (reverseL mods))
  let judged =
    stdlibJudged
      (entryDeps roots entry)
      roots
      stdlibRoot
      (map idAndDecls imported)
  let outside =
    omFromNames
      (map (j => j.mjMod) (filter (j => j.mjTrusted || j.mjForeign) judged))
      omEmpty
  omFromNames
    (map (m => m.path) (filter (m => omHasKey m.modId outside) imported))
    omEmpty

-- The ownership of a graph whose entry is a scratch copy standing for [real]: the
-- copy sits outside the stdlib root, so the loader's path test calls it a user
-- module, and it is the stdlib's exactly when the file it stands for is.
export
scratchOwnership : String ->
  Option String ->
  List (String, List Decl) ->
  (Bool, List String) ->
  <IO> (Bool, List String)
scratchOwnership _ None _ ownership = ownership
scratchOwnership stdlibRoot (Some real) loaded (flat, owned) =
  let standsForStdlib = stdlibHolds stdlibRoot real
  -- The loader returns modules dependency-first, the entry last.
  match last loaded
    Some (entryId, _) =>
      if standsForStdlib then (True, entryId :: owned) else (flat, owned)
    None => (flat, owned)

-- The ownership of a graph that holds scratch copies besides its entry: each of
-- [copies] (a module id, the file it stands for) is the stdlib's exactly when
-- that file is, as `scratchOwnership` says of an entry.
export
standInOwnership : String ->
  List (String, String) ->
  (Bool, List String) ->
  <IO> (Bool, List String)
standInOwnership _ [] ownership = ownership
standInOwnership stdlibRoot copies (flat, owned) =
  let below = canonicalOrSelf stdlibRoot ++ "/"
  (
    flat,
    filterMap
        ((mid, real) =>
          if startsWith below (canonicalOrSelf real) then Some mid else None)
        copies
      ++ owned,
  )

entryModIdOf : List (String, List Decl) -> String
entryModIdOf [] = ""
entryModIdOf [(m, _)] = m
entryModIdOf (_ :: rest) = entryModIdOf rest

-- One module's verdict from `judgedMods`: whether it is trusted, and whether
-- its home is a root of neither the entry nor the stdlib (a dependency's).
data ModuleJudgement = ModuleJudgement {
  mjMod : String,
  mjTrusted : Bool,
  mjForeign : Bool,
}

-- A module is trusted when the root of its home is a trusted root, or
-- when its file lies anywhere under `stdlibRoot`. The second arm is what
-- trusts a nested stdlib module (`stdlib/crypto/hmac.mdk`) checked as the
-- entry: its own directory comes first in `roots`, so it resolves under
-- `stdlib/crypto`, which is not itself a trusted root.  Each module's home is
-- judged against the entry's own `roots` as well, in the same pass; `trustedNames`
-- filters the result.  A module whose home is none of `roots`,
-- `stdlibRoot` or under it belongs to another package, unless it is an entry
-- with no directory, which belongs to none.
judgedMods : List (String, String) ->
  List String ->
  String ->
  List String ->
  List String ->
  <IO> List ModuleJudgement
judgedMods deps roots stdlibRoot trustedRoots xs0 = go xs0
  where
    ownRoots = map canonicalOrSelf (stdlibRoot :: roots)
    go [] = []
    go (m :: ms) =
      let rest = go ms
      match moduleHomeOf deps roots m
        Some (path, homeRoot) =>
          let home = canonicalOrSelf homeRoot
          let inStdlib =
            underDir (canonicalOrSelf stdlibRoot) (canonicalOrSelf path)
          ModuleJudgement {
              mjMod = m,
              mjTrusted = contains home trustedRoots || inStdlib,
              mjForeign =
                isSome (entryDirectory path)
                  && not (contains home ownRoots || inStdlib),
            }
            :: rest
        None => rest

-- The file the module keyed `key` was read from and the root of its home, as
-- the last load recorded them.  A key that load did not produce
-- (a graph the caller assembled some other way) is resolved as an import
-- spelling with `deps`/`roots`.
moduleHomeOf : List (String, String) ->
  List String ->
  String ->
  <IO> Option (String, String)
moduleHomeOf deps roots key = match loadedHomeOf key
  Some home => Some home
  None => match resolveImport (declaredContext deps roots) key
    Found path root => Some (path, root)
    _ => None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "canonicalOrSelf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" true) (mem "TrustClasses" true))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true) (mem "declaredContext" false) (mem "resolveImport" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "reverseL" false) (mem "startsWith" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "stdinEntry" false) (mem "entryDirectory" false) (mem "entryFileOf" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "loadedHomeOf" false) (mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "underDir" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false) (mem "manifestAllowsInternal" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DTypeSig true "projectTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "projectTrust" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EMatch (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "projectRoot")) () (EBlock (DoLet false false (PVar "trustedRoots") (EApp (EApp (EApp (EVar "internalTrustedRoots") (EApp (EVar "manifestAllowsInternal") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot"))) (DoExpr (EApp (EApp (EVar "trustAndClasses") (EVar "TrustOwnProject")) (EApp (EApp (EApp (EApp (EApp (EVar "judgedMods") (EApp (EVar "readDeps") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot")) (EVar "trustedRoots")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "mods"))))))) (arm (PCon "None") () (EApp (EApp (EVar "trustAndClasses") (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "None") () (EVar "TrustNoFile")) (arm (PCon "Some" PWild) ((GBool (EBinOp "==" (EVar "entry") (EVar "stdinEntry")))) (EVar "TrustWorkingDirectory")) (arm (PCon "Some" PWild) () (EVar "TrustNoProject")))) (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EListLit)) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))))
(DTypeSig true "heldTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "heldTrust" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EApp (EApp (EVar "trustAndClasses") (EVar "TrustHeld")) (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EApp (EApp (EVar "entryDeps") (EVar "roots")) (EVar "entry"))) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))
(DTypeSig false "entryProjectRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "entryProjectRoot" ((PVar "roots") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "entryDirectory") (EVar "entry"))) (ELam (PWild) (EApp (EVar "findProjectRoot") (EApp (EVar "dirOf") (EApp (EApp (EVar "entryFileOf") (EVar "roots")) (EVar "entry")))))))
(DTypeSig false "entryDeps" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "entryDeps" ((PVar "roots") (PVar "entry")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "readDeps")) (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry"))))
(DTypeSig false "trustAndClasses" (TyFun (TyCon "TrustClass") (TyFun (TyApp (TyCon "List") (TyCon "ModuleJudgement")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses")))))
(DFunDef false "trustAndClasses" ((PVar "own") (PVar "judged")) (ETuple (EApp (EVar "trustedNames") (EVar "judged")) (EApp (EApp (EVar "TrustClasses") (EVar "own")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EVar "filter") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjForeign"))) (EVar "judged")))) (EVar "omEmpty")))))
(DTypeSig false "trustedNames" (TyFun (TyApp (TyCon "List") (TyCon "ModuleJudgement")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "trustedNames" ((PVar "judged")) (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EVar "filter") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjTrusted"))) (EVar "judged"))))
(DTypeSig false "internalTrustedRoots" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "internalTrustedRoots" ((PVar "granted") (PVar "roots") (PVar "stdlibRoot")) (EIf (EVar "granted") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EBinOp "::" (EVar "stdlibRoot") (EVar "roots"))) (EListLit (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")))))
(DData Public "EntryTrust" () ((variant "EntryTrust" (ConNamed (field "etTrusted" (TyCon "Bool")) (field "etClass" (TyCon "TrustClass"))))) ())
(DTypeSig true "entryTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "entryTrust" ((PVar "file") (PVar "stdlibRoot")) (EApp (EApp (EApp (EVar "entryTrustFrom") (EVar "findProjectRoot")) (EVar "file")) (EVar "stdlibRoot")))
(DTypeSig true "entryTrustFrom" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust"))))))
(DFunDef false "entryTrustFrom" ((PVar "findRoot") (PVar "file") (PVar "stdlibRoot")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "file"))) (DoLet false false (PTuple (PVar "cls") (PVar "granted")) (EMatch (EApp (EVar "findRoot") (EVar "dir")) (arm (PCon "Some" (PVar "projectRoot")) () (ETuple (EVar "TrustOwnProject") (EApp (EVar "manifestAllowsInternal") (EVar "projectRoot")))) (arm (PCon "None") () (ETuple (EVar "TrustNoProject") (EVar "False"))))) (DoExpr (ERecordCreate "EntryTrust" ((fa "etTrusted" (EBinOp "||" (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file")) (EApp (EApp (EVar "contains") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EApp (EApp (EApp (EVar "internalTrustedRoots") (EVar "granted")) (EListLit (EVar "dir"))) (EVar "stdlibRoot"))))) (fa "etClass" (EVar "cls")))))))
(DTypeSig true "heldEntryTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "heldEntryTrust" ((PVar "file") (PVar "stdlibRoot")) (ERecordCreate "EntryTrust" ((fa "etTrusted" (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file"))) (fa "etClass" (EVar "TrustHeld")))))
(DTypeSig false "stdlibOwnedMods" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibOwnedMods" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EApp (EVar "trustedNames") (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EApp (EApp (EVar "entryDeps") (EVar "roots")) (EVar "entry"))) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))
(DTypeSig false "stdlibJudged" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ModuleJudgement"))))))))
(DFunDef false "stdlibJudged" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EApp (EApp (EApp (EApp (EApp (EVar "judgedMods") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EListLit (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "mods"))))
(DTypeSig true "stdlibOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "stdlibOwnership" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EApp (EVar "stdlibOwnedMods") (EVar "entry")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EVar "contains") (EApp (EVar "entryModIdOf") (EVar "mods"))) (EVar "owned")) (EVar "owned")))))
(DTypeSig true "stdlibHolds" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "stdlibHolds" ((PVar "stdlibRoot") (PVar "file")) (EApp (EApp (EVar "underDir") (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot"))) (EApp (EVar "canonicalOrSelf") (EVar "file"))))
(DTypeSig true "isPreludeFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isPreludeFile" ((PVar "stdlibRoot") (PVar "file")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "file")) (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "stdlibRoot")) (ELit (LString "core.mdk"))))))
(DTypeSig true "fileOwnership" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "fileOwnership" ((PVar "stdlibRoot") (PVar "file") (PVar "mid")) (EIf (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file")) (ETuple (EVar "True") (EListLit (EVar "mid"))) (ETuple (EVar "False") (EListLit))))
(DTypeSig true "foreignFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))
(DFunDef false "foreignFiles" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "imported") (EApp (EVar "reverseL") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "reverseL") (EVar "mods"))))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EApp (EApp (EVar "entryDeps") (EVar "roots")) (EVar "entry"))) (EVar "roots")) (EVar "stdlibRoot")) (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "imported")))) (DoLet false false (PVar "outside") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EVar "filter") (ELam ((PVar "j")) (EBinOp "||" (EFieldAccess (EVar "j") "mjTrusted") (EFieldAccess (EVar "j") "mjForeign")))) (EVar "judged")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "path"))) (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "modId")) (EVar "outside")))) (EVar "imported")))) (EVar "omEmpty")))))
(DTypeSig true "scratchOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "scratchOwnership" (PWild (PCon "None") PWild (PVar "ownership")) (EVar "ownership"))
(DFunDef false "scratchOwnership" ((PVar "stdlibRoot") (PCon "Some" (PVar "real")) (PVar "loaded") (PTuple (PVar "flat") (PVar "owned"))) (EBlock (DoLet false false (PVar "standsForStdlib") (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "real"))) (DoExpr (EMatch (EApp (EVar "last") (EVar "loaded")) (arm (PCon "Some" (PTuple (PVar "entryId") PWild)) () (EIf (EVar "standsForStdlib") (ETuple (EVar "True") (EBinOp "::" (EVar "entryId") (EVar "owned"))) (ETuple (EVar "flat") (EVar "owned")))) (arm (PCon "None") () (ETuple (EVar "flat") (EVar "owned")))))))
(DTypeSig true "standInOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "standInOwnership" (PWild (PList) (PVar "ownership")) (EVar "ownership"))
(DFunDef false "standInOwnership" ((PVar "stdlibRoot") (PVar "copies") (PTuple (PVar "flat") (PVar "owned"))) (EBlock (DoLet false false (PVar "below") (EBinOp "++" (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")) (ELit (LString "/")))) (DoExpr (ETuple (EVar "flat") (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "real"))) (EIf (EApp (EApp (EVar "startsWith") (EVar "below")) (EApp (EVar "canonicalOrSelf") (EVar "real"))) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "copies")) (EVar "owned"))))))
(DTypeSig false "entryModIdOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))
(DFunDef false "entryModIdOf" ((PList)) (ELit (LString "")))
(DFunDef false "entryModIdOf" ((PList (PTuple (PVar "m") PWild))) (EVar "m"))
(DFunDef false "entryModIdOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "entryModIdOf") (EVar "rest")))
(DData Private "ModuleJudgement" () ((variant "ModuleJudgement" (ConNamed (field "mjMod" (TyCon "String")) (field "mjTrusted" (TyCon "Bool")) (field "mjForeign" (TyCon "Bool"))))) ())
(DTypeSig false "judgedMods" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ModuleJudgement")))))))))
(DFunDef false "judgedMods" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "trustedRoots") (PVar "xs0")) (ELetGroup ((lgb "ownRoots" (clause () (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EBinOp "::" (EVar "stdlibRoot") (EVar "roots"))))) (lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "m") (PVar "ms"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ms"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "moduleHomeOf") (EVar "deps")) (EVar "roots")) (EVar "m")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "homeRoot"))) () (EBlock (DoLet false false (PVar "home") (EApp (EVar "canonicalOrSelf") (EVar "homeRoot"))) (DoLet false false (PVar "inStdlib") (EApp (EApp (EVar "underDir") (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot"))) (EApp (EVar "canonicalOrSelf") (EVar "path")))) (DoExpr (EBinOp "::" (ERecordCreate "ModuleJudgement" ((fa "mjMod" (EVar "m")) (fa "mjTrusted" (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "home")) (EVar "trustedRoots")) (EVar "inStdlib"))) (fa "mjForeign" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "entryDirectory") (EVar "path"))) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "home")) (EVar "ownRoots")) (EVar "inStdlib"))))))) (EVar "rest"))))) (arm (PCon "None") () (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "moduleHomeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "moduleHomeOf" ((PVar "deps") (PVar "roots") (PVar "key")) (EMatch (EApp (EVar "loadedHomeOf") (EVar "key")) (arm (PCon "Some" (PVar "home")) () (EApp (EVar "Some") (EVar "home"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "declaredContext") (EVar "deps")) (EVar "roots"))) (EVar "key")) (arm (PCon "Found" (PVar "path") (PVar "root")) () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "root")))) (arm PWild () (EVar "None"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "canonicalOrSelf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" true) (mem "TrustClasses" true))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true) (mem "declaredContext" false) (mem "resolveImport" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "reverseL" false) (mem "startsWith" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "stdinEntry" false) (mem "entryDirectory" false) (mem "entryFileOf" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "loadedHomeOf" false) (mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "underDir" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false) (mem "manifestAllowsInternal" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DTypeSig true "projectTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "projectTrust" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EMatch (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "projectRoot")) () (EBlock (DoLet false false (PVar "trustedRoots") (EApp (EApp (EApp (EVar "internalTrustedRoots") (EApp (EVar "manifestAllowsInternal") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot"))) (DoExpr (EApp (EApp (EVar "trustAndClasses") (EVar "TrustOwnProject")) (EApp (EApp (EApp (EApp (EApp (EVar "judgedMods") (EApp (EVar "readDeps") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot")) (EVar "trustedRoots")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "mods"))))))) (arm (PCon "None") () (EApp (EApp (EVar "trustAndClasses") (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "None") () (EVar "TrustNoFile")) (arm (PCon "Some" PWild) ((GBool (EBinOp "==" (EVar "entry") (EVar "stdinEntry")))) (EVar "TrustWorkingDirectory")) (arm (PCon "Some" PWild) () (EVar "TrustNoProject")))) (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EListLit)) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))))
(DTypeSig true "heldTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "heldTrust" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EApp (EApp (EVar "trustAndClasses") (EVar "TrustHeld")) (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EApp (EApp (EVar "entryDeps") (EVar "roots")) (EVar "entry"))) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))
(DTypeSig false "entryProjectRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "entryProjectRoot" ((PVar "roots") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "entryDirectory") (EVar "entry"))) (ELam (PWild) (EApp (EVar "findProjectRoot") (EApp (EVar "dirOf") (EApp (EApp (EVar "entryFileOf") (EVar "roots")) (EVar "entry")))))))
(DTypeSig false "entryDeps" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "entryDeps" ((PVar "roots") (PVar "entry")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "readDeps")) (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry"))))
(DTypeSig false "trustAndClasses" (TyFun (TyCon "TrustClass") (TyFun (TyApp (TyCon "List") (TyCon "ModuleJudgement")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses")))))
(DFunDef false "trustAndClasses" ((PVar "own") (PVar "judged")) (ETuple (EApp (EVar "trustedNames") (EVar "judged")) (EApp (EApp (EVar "TrustClasses") (EVar "own")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjForeign"))) (EVar "judged")))) (EVar "omEmpty")))))
(DTypeSig false "trustedNames" (TyFun (TyApp (TyCon "List") (TyCon "ModuleJudgement")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "trustedNames" ((PVar "judged")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjTrusted"))) (EVar "judged"))))
(DTypeSig false "internalTrustedRoots" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "internalTrustedRoots" ((PVar "granted") (PVar "roots") (PVar "stdlibRoot")) (EIf (EVar "granted") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EBinOp "::" (EVar "stdlibRoot") (EVar "roots"))) (EListLit (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")))))
(DData Public "EntryTrust" () ((variant "EntryTrust" (ConNamed (field "etTrusted" (TyCon "Bool")) (field "etClass" (TyCon "TrustClass"))))) ())
(DTypeSig true "entryTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "entryTrust" ((PVar "file") (PVar "stdlibRoot")) (EApp (EApp (EApp (EVar "entryTrustFrom") (EVar "findProjectRoot")) (EVar "file")) (EVar "stdlibRoot")))
(DTypeSig true "entryTrustFrom" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust"))))))
(DFunDef false "entryTrustFrom" ((PVar "findRoot") (PVar "file") (PVar "stdlibRoot")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "file"))) (DoLet false false (PTuple (PVar "cls") (PVar "granted")) (EMatch (EApp (EVar "findRoot") (EVar "dir")) (arm (PCon "Some" (PVar "projectRoot")) () (ETuple (EVar "TrustOwnProject") (EApp (EVar "manifestAllowsInternal") (EVar "projectRoot")))) (arm (PCon "None") () (ETuple (EVar "TrustNoProject") (EVar "False"))))) (DoExpr (ERecordCreate "EntryTrust" ((fa "etTrusted" (EBinOp "||" (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file")) (EApp (EApp (EVar "contains") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EApp (EApp (EApp (EVar "internalTrustedRoots") (EVar "granted")) (EListLit (EVar "dir"))) (EVar "stdlibRoot"))))) (fa "etClass" (EVar "cls")))))))
(DTypeSig true "heldEntryTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "heldEntryTrust" ((PVar "file") (PVar "stdlibRoot")) (ERecordCreate "EntryTrust" ((fa "etTrusted" (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file"))) (fa "etClass" (EVar "TrustHeld")))))
(DTypeSig false "stdlibOwnedMods" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibOwnedMods" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EApp (EVar "trustedNames") (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EApp (EApp (EVar "entryDeps") (EVar "roots")) (EVar "entry"))) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))
(DTypeSig false "stdlibJudged" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ModuleJudgement"))))))))
(DFunDef false "stdlibJudged" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EApp (EApp (EApp (EApp (EApp (EVar "judgedMods") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EListLit (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "mods"))))
(DTypeSig true "stdlibOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "stdlibOwnership" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EApp (EVar "stdlibOwnedMods") (EVar "entry")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EVar "contains") (EApp (EVar "entryModIdOf") (EVar "mods"))) (EVar "owned")) (EVar "owned")))))
(DTypeSig true "stdlibHolds" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "stdlibHolds" ((PVar "stdlibRoot") (PVar "file")) (EApp (EApp (EVar "underDir") (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot"))) (EApp (EVar "canonicalOrSelf") (EVar "file"))))
(DTypeSig true "isPreludeFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isPreludeFile" ((PVar "stdlibRoot") (PVar "file")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "file")) (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "stdlibRoot")) (ELit (LString "core.mdk"))))))
(DTypeSig true "fileOwnership" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "fileOwnership" ((PVar "stdlibRoot") (PVar "file") (PVar "mid")) (EIf (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file")) (ETuple (EVar "True") (EListLit (EVar "mid"))) (ETuple (EVar "False") (EListLit))))
(DTypeSig true "foreignFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))
(DFunDef false "foreignFiles" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "imported") (EApp (EVar "reverseL") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "reverseL") (EVar "mods"))))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EApp (EApp (EVar "entryDeps") (EVar "roots")) (EVar "entry"))) (EVar "roots")) (EVar "stdlibRoot")) (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "imported")))) (DoLet false false (PVar "outside") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "j")) (EBinOp "||" (EFieldAccess (EVar "j") "mjTrusted") (EFieldAccess (EVar "j") "mjForeign")))) (EVar "judged")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "path"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "modId")) (EVar "outside")))) (EVar "imported")))) (EVar "omEmpty")))))
(DTypeSig true "scratchOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "scratchOwnership" (PWild (PCon "None") PWild (PVar "ownership")) (EVar "ownership"))
(DFunDef false "scratchOwnership" ((PVar "stdlibRoot") (PCon "Some" (PVar "real")) (PVar "loaded") (PTuple (PVar "flat") (PVar "owned"))) (EBlock (DoLet false false (PVar "standsForStdlib") (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "real"))) (DoExpr (EMatch (EApp (EVar "last") (EVar "loaded")) (arm (PCon "Some" (PTuple (PVar "entryId") PWild)) () (EIf (EVar "standsForStdlib") (ETuple (EVar "True") (EBinOp "::" (EVar "entryId") (EVar "owned"))) (ETuple (EDictApp "flat") (EVar "owned")))) (arm (PCon "None") () (ETuple (EDictApp "flat") (EVar "owned")))))))
(DTypeSig true "standInOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "standInOwnership" (PWild (PList) (PVar "ownership")) (EVar "ownership"))
(DFunDef false "standInOwnership" ((PVar "stdlibRoot") (PVar "copies") (PTuple (PVar "flat") (PVar "owned"))) (EBlock (DoLet false false (PVar "below") (EBinOp "++" (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")) (ELit (LString "/")))) (DoExpr (ETuple (EDictApp "flat") (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "real"))) (EIf (EApp (EApp (EVar "startsWith") (EVar "below")) (EApp (EVar "canonicalOrSelf") (EVar "real"))) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "copies")) (EVar "owned"))))))
(DTypeSig false "entryModIdOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))
(DFunDef false "entryModIdOf" ((PList)) (ELit (LString "")))
(DFunDef false "entryModIdOf" ((PList (PTuple (PVar "m") PWild))) (EVar "m"))
(DFunDef false "entryModIdOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "entryModIdOf") (EVar "rest")))
(DData Private "ModuleJudgement" () ((variant "ModuleJudgement" (ConNamed (field "mjMod" (TyCon "String")) (field "mjTrusted" (TyCon "Bool")) (field "mjForeign" (TyCon "Bool"))))) ())
(DTypeSig false "judgedMods" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ModuleJudgement")))))))))
(DFunDef false "judgedMods" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "trustedRoots") (PVar "xs0")) (ELetGroup ((lgb "ownRoots" (clause () (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EBinOp "::" (EVar "stdlibRoot") (EVar "roots"))))) (lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "m") (PVar "ms"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ms"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "moduleHomeOf") (EVar "deps")) (EVar "roots")) (EVar "m")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "homeRoot"))) () (EBlock (DoLet false false (PVar "home") (EApp (EVar "canonicalOrSelf") (EVar "homeRoot"))) (DoLet false false (PVar "inStdlib") (EApp (EApp (EVar "underDir") (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot"))) (EApp (EVar "canonicalOrSelf") (EVar "path")))) (DoExpr (EBinOp "::" (ERecordCreate "ModuleJudgement" ((fa "mjMod" (EVar "m")) (fa "mjTrusted" (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "home")) (EVar "trustedRoots")) (EVar "inStdlib"))) (fa "mjForeign" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "entryDirectory") (EVar "path"))) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "home")) (EVar "ownRoots")) (EVar "inStdlib"))))))) (EVar "rest"))))) (arm (PCon "None") () (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "moduleHomeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "moduleHomeOf" ((PVar "deps") (PVar "roots") (PVar "key")) (EMatch (EApp (EVar "loadedHomeOf") (EVar "key")) (arm (PCon "Some" (PVar "home")) () (EApp (EVar "Some") (EVar "home"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "declaredContext") (EVar "deps")) (EVar "roots"))) (EVar "key")) (arm (PCon "Found" (PVar "path") (PVar "root")) () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "root")))) (arm PWild () (EVar "None"))))))
