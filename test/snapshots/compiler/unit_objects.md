# META
source_lines=214
stages=DESUGAR,MARK
# SOURCE
-- Unit objects: the object code of the units of a unit build, kept from one
-- build to the next.  A unit build's emitter lists one LLVM IR file a module
-- (`tools.emit_units`), and a unit store names each file by the key of what
-- the unit was lowered from, so a file of that name always holds the same IR.
-- The object a compiler makes of it under given flags is then a function of
-- the file, and is kept beside it, in the store's `objects` directory: a build
-- compiles the units whose objects are not there, several at a time, and links
-- objects.  An object is kept with its digest (`build_vm_runtime.cachedWhole`)
-- and a unit's IR with the store's, `<key>.sum`, which is asked before the IR is
-- compiled: a unit whose IR was damaged is taken out of the store, for the
-- caller to have it lowered again.
--
-- A unit that is not a store's file (`u<n>.ll` of a build with no store) has
-- no such name and is handed to the link as IR, as is every unit when a build
-- keeps no objects or a compile fails: the link then reports what the compiler
-- says of the IR.

import support.path.{baseOf, chopExt, dirOf, joinPath}
import support.util.{dedup, envOr, listLen}
import io.{runCommandOk}
import driver.cc_version.{ccVersionText}
import driver.build_vm_runtime.{
  cachedDigestPath, cachedWhole, fileDigest, recordCached, touchEach
}
import crypto.sha256_fast as Sha256Fast
import bytes.{encodeUtf8}
import hex as Hex
import list.{take, zip}
import string.{endsWith}
import string as S

-- What a build did for its units' objects: how many it compiled, how many the
-- cache held, and how many units it took out of their store for their damaged IR,
-- whose files are then not there to link.
public export data UnitObjects = UnitObjects {
  uoInputs : List String,
  uoCompiled : Int,
  uoReused : Int,
  uoDamaged : Int,
}

-- How many compilers run at once: `MEDAKA_CODEGEN_JOBS`, four unless it is a
-- number above zero.
export
unitObjectJobs : Unit -> <IO> Int
unitObjectJobs () = match stringToInt (envOr "MEDAKA_CODEGEN_JOBS" "")
  Some n if n > 0 => n
  _ => 4

-- Whether [name] is the name a unit store gives a unit's IR: a SHA-256 in hex
-- and `.ll`.
export
isStoredUnit : String -> Bool
isStoredUnit name =
  endsWith ".ll" name
    && stringLength name == 67
    && all isHexDigit (S.toChars (chopExt name))

isHexDigit : Char -> Bool
isHexDigit c = c >= '0' && c <= '9' || c >= 'a' && c <= 'f'

-- The directory of the store at [store] that holds the objects [cc] makes
-- under [flags].  The compiler's own version is in its name, so another
-- compiler, or other flags, never read these.
export
unitObjectDir : String -> String -> List String -> <IO> Result String String
unitObjectDir store cc flags = do
  version <- ccVersionText cc
  let key =
    Hex.encode (Sha256Fast.digest (encodeUtf8 (debug (cc, version, flags))))
  Ok (joinPath (joinPath store "objects") (S.take 24 key))

-- The object of the stored unit at [path], compiled by [cc] under [flags];
-- none for a unit no store named, or a compiler that says no version.  The
-- IR's size is in the name beside its key: a file cut short under a store's
-- name is not the unit the key names.
objectPath : String -> List String -> String -> <IO> Option String
objectPath cc flags path =
  if isStoredUnit (baseOf path) then match (
    unitObjectDir (dirOf path) cc flags,
    statFile path,
  )
    (Ok dir, Ok (size, _, True, _)) =>
      Some (joinPath dir "\{chopExt (baseOf path)}-\{intToString size}.o")
    _ => None
  else
    None

-- Whether the stored unit at [path] holds the IR its store wrote.
undamaged : String -> <IO> Bool
undamaged path = match readFile "\{chopExt path}.sum"
  Ok digest => fileDigest path == Ok (S.trimAscii digest)
  Err _ => False

-- What the link of a unit build is given for [units], the IR files its
-- emitter listed: for each stored unit its object, compiled by [cc] under
-- [flags] unless its store holds it, and every other unit as it is.  When the
-- build keeps no objects ([kept]), or one cannot be made, the units as they
-- are.
export
unitObjects : String -> List String -> Bool -> List String -> <IO> UnitObjects
unitObjects cc flags kept units =
  let asGiven = UnitObjects {
    uoInputs = units,
    uoCompiled = 0,
    uoReused = 0,
    uoDamaged = 0,
  }
  let objects = map (if kept then objectPath cc flags else _ => None) units
  let made = map (option False cachedWhole) objects
  let damaged =
    filterMap
      ((unit, isMade) =>
        if isMade || not (isStoredUnit (baseOf unit)) || undamaged unit then
          None
        else
          Some unit)
      (zip units made)
  if not (isEmpty damaged) then
    each
      (unit =>
        bestEffort
          "a damaged unit that cannot be removed is reported by the compiler that reads it"
          (removeFile unit))
      damaged
    { asGiven | uoDamaged = listLen damaged }
  else
    let wanted =
      filterMap
        ((unit, (object, isMade)) => match object
          Some path if not isMade => Some (unit, path)
          _ => None)
        (zip units (zip objects made))
    let held = filterMap (object => object) objects
    if isEmpty held then
      asGiven
    else if compileInto cc flags wanted then
      bestEffort
        "an object whose time is not refreshed only ages out early, and is compiled again"
        (touchEach (flatMap (path => [path, cachedDigestPath path]) held))
      each (sweepUnitObjects << dirOf << dirOf << snd) (take 1 wanted)
      UnitObjects {
        uoInputs =
          map ((unit, object) => optionOr unit object) (zip units objects),
        uoCompiled = listLen wanted,
        uoReused = listLen held - listLen wanted,
        uoDamaged = 0,
      }
    else
      asGiven

-- Compile each unit of [wanted] to its object, in a directory this makes.  An
-- object is written under a name of this process's own and moved into place,
-- so a reader never finds half of one.  Whether every object was made.
compileInto : String -> List String -> List (String, String) -> <IO> Bool
compileInto _ _ [] = True
compileInto cc flags wanted =
  let dirs = dedup (map ((_, object) => dirOf object) wanted)
  match runCommandOk "mkdir" (["-p"] ++ dirs)
    Err _ => False
    Ok _ =>
      let mine = path => "\{path}.\{intToString (processIdRaw ())}.tmp"
      let results =
        runCommandBatch
          cc
          (unitObjectJobs ())
          (map
            ((unit, object) => flags ++ ["-c", unit, "-o", mine object])
            wanted)
      let made =
        map
          (((_, object), result) => match result
            Ok (0, _, _) =>
              let isPlaced = isOk (rename (mine object) object)
              if isPlaced then recordCached object
              isPlaced
            _ =>
              bestEffort
                "a half-written object under this process's own name is read by no build"
                (removeFile (mine object))
              False)
          (zip wanted results)
      all (ok => ok) made

-- How long an object no build has linked is kept, in days.
unitObjectDays : Int
unitObjectDays = 14

-- Remove the objects under [objects] no build has linked for
-- `unitObjectDays`: every edit of a module leaves the objects of its earlier
-- texts behind.  A hit refreshes an object's time (`unitObjects`), so one a
-- build still links is never removed.
sweepUnitObjects : String -> <IO> Unit
sweepUnitObjects objects =
  bestEffort
    "a sweep that fails leaves old objects for the next build's sweep"
    (runCommandOk "find" [
      objects,
      "-type",
      "f",
      "(",
      "-name",
      "*.o",
      "-o",
      "-name",
      "*.sha256",
      "-o",
      "-name",
      "*.tmp",
      ")",
      "-mtime",
      "+\{intToString unitObjectDays}",
      "-delete",
    ])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "chopExt" false) (mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "envOr" false) (mem "listLen" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "cc_version") ((mem "ccVersionText" false))))
(DUse false (UseGroup ("driver" "build_vm_runtime") ((mem "cachedDigestPath" false) (mem "cachedWhole" false) (mem "fileDigest" false) (mem "recordCached" false) (mem "touchEach" false))))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256Fast"))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false))))
(DUse false (UseAlias ("string") "S"))
(DData Public "UnitObjects" () ((variant "UnitObjects" (ConNamed (field "uoInputs" (TyApp (TyCon "List") (TyCon "String"))) (field "uoCompiled" (TyCon "Int")) (field "uoReused" (TyCon "Int")) (field "uoDamaged" (TyCon "Int"))))) ())
(DTypeSig true "unitObjectJobs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "unitObjectJobs" ((PLit LUnit)) (EMatch (EApp (EVar "stringToInt") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_CODEGEN_JOBS"))) (ELit (LString "")))) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EVar "n")) (arm PWild () (ELit (LInt 4)))))
(DTypeSig true "isStoredUnit" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isStoredUnit" ((PVar "name")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".ll"))) (EVar "name")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "name")) (ELit (LInt 67)))) (EApp (EApp (EVar "all") (EVar "isHexDigit")) (EApp (EVar "S.toChars") (EApp (EVar "chopExt") (EVar "name"))))))
(DTypeSig false "isHexDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isHexDigit" ((PVar "c")) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "f"))))))
(DTypeSig true "unitObjectDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "unitObjectDir" ((PVar "store") (PVar "cc") (PVar "flags")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ccVersionText") (EVar "cc"))) (ELam ((PVar "version")) (ELet false (PVar "key") (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EApp (EVar "encodeUtf8") (EApp (EVar "debug") (ETuple (EVar "cc") (EVar "version") (EVar "flags")))))) (EApp (EVar "Ok") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "store")) (ELit (LString "objects")))) (EApp (EApp (EVar "S.take") (ELit (LInt 24))) (EVar "key"))))))))
(DTypeSig false "objectPath" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "objectPath" ((PVar "cc") (PVar "flags") (PVar "path")) (EIf (EApp (EVar "isStoredUnit") (EApp (EVar "baseOf") (EVar "path"))) (EMatch (ETuple (EApp (EApp (EApp (EVar "unitObjectDir") (EApp (EVar "dirOf") (EVar "path"))) (EVar "cc")) (EVar "flags")) (EApp (EVar "statFile") (EVar "path"))) (arm (PTuple (PCon "Ok" (PVar "dir")) (PCon "Ok" (PTuple (PVar "size") PWild (PCon "True") PWild))) () (EApp (EVar "Some") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "path"))))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "size")))) (ELit (LString ".o")))))) (arm PWild () (EVar "None"))) (EVar "None")))
(DTypeSig false "undamaged" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "undamaged" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "chopExt") (EVar "path")))) (ELit (LString ".sum")))) (arm (PCon "Ok" (PVar "digest")) () (EBinOp "==" (EApp (EVar "fileDigest") (EVar "path")) (EApp (EVar "Ok") (EApp (EVar "S.trimAscii") (EVar "digest"))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "unitObjects" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "UnitObjects")))))))
(DFunDef false "unitObjects" ((PVar "cc") (PVar "flags") (PVar "kept") (PVar "units")) (EBlock (DoLet false false (PVar "asGiven") (ERecordCreate "UnitObjects" ((fa "uoInputs" (EVar "units")) (fa "uoCompiled" (ELit (LInt 0))) (fa "uoReused" (ELit (LInt 0))) (fa "uoDamaged" (ELit (LInt 0)))))) (DoLet false false (PVar "objects") (EApp (EApp (EVar "map") (EIf (EVar "kept") (EApp (EApp (EVar "objectPath") (EVar "cc")) (EVar "flags")) (ELam (PWild) (EVar "None")))) (EVar "units"))) (DoLet false false (PVar "made") (EApp (EApp (EVar "map") (EApp (EApp (EVar "option") (EVar "False")) (EVar "cachedWhole"))) (EVar "objects"))) (DoLet false false (PVar "damaged") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "unit") (PVar "isMade"))) (EIf (EBinOp "||" (EBinOp "||" (EVar "isMade") (EApp (EVar "not") (EApp (EVar "isStoredUnit") (EApp (EVar "baseOf") (EVar "unit"))))) (EApp (EVar "undamaged") (EVar "unit"))) (EVar "None") (EApp (EVar "Some") (EVar "unit"))))) (EApp (EApp (EVar "zip") (EVar "units")) (EVar "made")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "damaged"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "unit")) (EApp (EApp (EVar "bestEffort") (ELit (LString "a damaged unit that cannot be removed is reported by the compiler that reads it"))) (EApp (EVar "removeFile") (EVar "unit"))))) (EVar "damaged"))) (DoExpr (ERecordUpdate (EVar "asGiven") ((fa "uoDamaged" (EApp (EVar "listLen") (EVar "damaged"))))))) (EBlock (DoLet false false (PVar "wanted") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "unit") (PTuple (PVar "object") (PVar "isMade")))) (EMatch (EVar "object") (arm (PCon "Some" (PVar "path")) ((GBool (EApp (EVar "not") (EVar "isMade")))) (EApp (EVar "Some") (ETuple (EVar "unit") (EVar "path")))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "zip") (EVar "units")) (EApp (EApp (EVar "zip") (EVar "objects")) (EVar "made"))))) (DoLet false false (PVar "held") (EApp (EApp (EVar "filterMap") (ELam ((PVar "object")) (EVar "object"))) (EVar "objects"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "held")) (EVar "asGiven") (EIf (EApp (EApp (EApp (EVar "compileInto") (EVar "cc")) (EVar "flags")) (EVar "wanted")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "an object whose time is not refreshed only ages out early, and is compiled again"))) (EApp (EVar "touchEach") (EApp (EApp (EVar "flatMap") (ELam ((PVar "path")) (EListLit (EVar "path") (EApp (EVar "cachedDigestPath") (EVar "path"))))) (EVar "held"))))) (DoExpr (EApp (EApp (EVar "each") (EBinOp "<<" (EBinOp "<<" (EBinOp "<<" (EVar "sweepUnitObjects") (EVar "dirOf")) (EVar "dirOf")) (EVar "snd"))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "wanted")))) (DoExpr (ERecordCreate "UnitObjects" ((fa "uoInputs" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "unit") (PVar "object"))) (EApp (EApp (EVar "optionOr") (EVar "unit")) (EVar "object")))) (EApp (EApp (EVar "zip") (EVar "units")) (EVar "objects")))) (fa "uoCompiled" (EApp (EVar "listLen") (EVar "wanted"))) (fa "uoReused" (EBinOp "-" (EApp (EVar "listLen") (EVar "held")) (EApp (EVar "listLen") (EVar "wanted")))) (fa "uoDamaged" (ELit (LInt 0))))))) (EVar "asGiven")))))))))
(DTypeSig false "compileInto" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "compileInto" (PWild PWild (PList)) (EVar "True"))
(DFunDef false "compileInto" ((PVar "cc") (PVar "flags") (PVar "wanted")) (EBlock (DoLet false false (PVar "dirs") (EApp (EVar "dedup") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "object"))) (EApp (EVar "dirOf") (EVar "object")))) (EVar "wanted")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "mkdir"))) (EBinOp "++" (EListLit (ELit (LString "-p"))) (EVar "dirs"))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "mine") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString ".tmp"))))) (DoLet false false (PVar "results") (EApp (EApp (EApp (EVar "runCommandBatch") (EVar "cc")) (EApp (EVar "unitObjectJobs") (ELit LUnit))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "unit") (PVar "object"))) (EBinOp "++" (EVar "flags") (EListLit (ELit (LString "-c")) (EVar "unit") (ELit (LString "-o")) (EApp (EVar "mine") (EVar "object")))))) (EVar "wanted")))) (DoLet false false (PVar "made") (EApp (EApp (EVar "map") (ELam ((PTuple (PTuple PWild (PVar "object")) (PVar "result"))) (EMatch (EVar "result") (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "isPlaced") (EApp (EVar "isOk") (EApp (EApp (EVar "rename") (EApp (EVar "mine") (EVar "object"))) (EVar "object")))) (DoExpr (EIf (EVar "isPlaced") (EApp (EVar "recordCached") (EVar "object")) (ELit LUnit))) (DoExpr (EVar "isPlaced")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a half-written object under this process's own name is read by no build"))) (EApp (EVar "removeFile") (EApp (EVar "mine") (EVar "object"))))) (DoExpr (EVar "False"))))))) (EApp (EApp (EVar "zip") (EVar "wanted")) (EVar "results")))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "ok")) (EVar "ok"))) (EVar "made")))))))))
(DTypeSig false "unitObjectDays" (TyCon "Int"))
(DFunDef false "unitObjectDays" () (ELit (LInt 14)))
(DTypeSig false "sweepUnitObjects" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepUnitObjects" ((PVar "objects")) (EApp (EApp (EVar "bestEffort") (ELit (LString "a sweep that fails leaves old objects for the next build's sweep"))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "find"))) (EListLit (EVar "objects") (ELit (LString "-type")) (ELit (LString "f")) (ELit (LString "(")) (ELit (LString "-name")) (ELit (LString "*.o")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "*.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "*.tmp")) (ELit (LString ")")) (ELit (LString "-mtime")) (EBinOp "++" (EBinOp "++" (ELit (LString "+")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "unitObjectDays")))) (ELit (LString ""))) (ELit (LString "-delete"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "chopExt" false) (mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "envOr" false) (mem "listLen" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "cc_version") ((mem "ccVersionText" false))))
(DUse false (UseGroup ("driver" "build_vm_runtime") ((mem "cachedDigestPath" false) (mem "cachedWhole" false) (mem "fileDigest" false) (mem "recordCached" false) (mem "touchEach" false))))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256Fast"))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false))))
(DUse false (UseAlias ("string") "S"))
(DData Public "UnitObjects" () ((variant "UnitObjects" (ConNamed (field "uoInputs" (TyApp (TyCon "List") (TyCon "String"))) (field "uoCompiled" (TyCon "Int")) (field "uoReused" (TyCon "Int")) (field "uoDamaged" (TyCon "Int"))))) ())
(DTypeSig true "unitObjectJobs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "unitObjectJobs" ((PLit LUnit)) (EMatch (EApp (EVar "stringToInt") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_CODEGEN_JOBS"))) (ELit (LString "")))) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EVar "n")) (arm PWild () (ELit (LInt 4)))))
(DTypeSig true "isStoredUnit" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isStoredUnit" ((PVar "name")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".ll"))) (EVar "name")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "name")) (ELit (LInt 67)))) (EApp (EApp (EDictApp "all") (EVar "isHexDigit")) (EApp (EVar "S.toChars") (EApp (EVar "chopExt") (EVar "name"))))))
(DTypeSig false "isHexDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isHexDigit" ((PVar "c")) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "f"))))))
(DTypeSig true "unitObjectDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "unitObjectDir" ((PVar "store") (PVar "cc") (PVar "flags")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ccVersionText") (EVar "cc"))) (ELam ((PVar "version")) (ELet false (PVar "key") (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EApp (EVar "encodeUtf8") (EApp (EMethodRef "debug") (ETuple (EVar "cc") (EVar "version") (EVar "flags")))))) (EApp (EVar "Ok") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "store")) (ELit (LString "objects")))) (EApp (EApp (EVar "S.take") (ELit (LInt 24))) (EVar "key"))))))))
(DTypeSig false "objectPath" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "objectPath" ((PVar "cc") (PVar "flags") (PVar "path")) (EIf (EApp (EVar "isStoredUnit") (EApp (EVar "baseOf") (EVar "path"))) (EMatch (ETuple (EApp (EApp (EApp (EVar "unitObjectDir") (EApp (EVar "dirOf") (EVar "path"))) (EVar "cc")) (EVar "flags")) (EApp (EVar "statFile") (EVar "path"))) (arm (PTuple (PCon "Ok" (PVar "dir")) (PCon "Ok" (PTuple (PVar "size") PWild (PCon "True") PWild))) () (EApp (EVar "Some") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "path"))))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "size")))) (ELit (LString ".o")))))) (arm PWild () (EVar "None"))) (EVar "None")))
(DTypeSig false "undamaged" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "undamaged" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "chopExt") (EVar "path")))) (ELit (LString ".sum")))) (arm (PCon "Ok" (PVar "digest")) () (EBinOp "==" (EApp (EVar "fileDigest") (EVar "path")) (EApp (EVar "Ok") (EApp (EVar "S.trimAscii") (EVar "digest"))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "unitObjects" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "UnitObjects")))))))
(DFunDef false "unitObjects" ((PVar "cc") (PVar "flags") (PVar "kept") (PVar "units")) (EBlock (DoLet false false (PVar "asGiven") (ERecordCreate "UnitObjects" ((fa "uoInputs" (EVar "units")) (fa "uoCompiled" (ELit (LInt 0))) (fa "uoReused" (ELit (LInt 0))) (fa "uoDamaged" (ELit (LInt 0)))))) (DoLet false false (PVar "objects") (EApp (EApp (EMethodRef "map") (EIf (EVar "kept") (EApp (EApp (EVar "objectPath") (EVar "cc")) (EVar "flags")) (ELam (PWild) (EVar "None")))) (EVar "units"))) (DoLet false false (PVar "made") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "option") (EVar "False")) (EVar "cachedWhole"))) (EVar "objects"))) (DoLet false false (PVar "damaged") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "unit") (PVar "isMade"))) (EIf (EBinOp "||" (EBinOp "||" (EVar "isMade") (EApp (EVar "not") (EApp (EVar "isStoredUnit") (EApp (EVar "baseOf") (EVar "unit"))))) (EApp (EVar "undamaged") (EVar "unit"))) (EVar "None") (EApp (EVar "Some") (EVar "unit"))))) (EApp (EApp (EVar "zip") (EVar "units")) (EVar "made")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "damaged"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "unit")) (EApp (EApp (EVar "bestEffort") (ELit (LString "a damaged unit that cannot be removed is reported by the compiler that reads it"))) (EApp (EVar "removeFile") (EVar "unit"))))) (EVar "damaged"))) (DoExpr (ERecordUpdate (EVar "asGiven") ((fa "uoDamaged" (EApp (EVar "listLen") (EVar "damaged"))))))) (EBlock (DoLet false false (PVar "wanted") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "unit") (PTuple (PVar "object") (PVar "isMade")))) (EMatch (EVar "object") (arm (PCon "Some" (PVar "path")) ((GBool (EApp (EVar "not") (EVar "isMade")))) (EApp (EVar "Some") (ETuple (EVar "unit") (EVar "path")))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "zip") (EVar "units")) (EApp (EApp (EVar "zip") (EVar "objects")) (EVar "made"))))) (DoLet false false (PVar "held") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "object")) (EVar "object"))) (EVar "objects"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "held")) (EVar "asGiven") (EIf (EApp (EApp (EApp (EVar "compileInto") (EVar "cc")) (EVar "flags")) (EVar "wanted")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "an object whose time is not refreshed only ages out early, and is compiled again"))) (EApp (EVar "touchEach") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "path")) (EListLit (EVar "path") (EApp (EVar "cachedDigestPath") (EVar "path"))))) (EVar "held"))))) (DoExpr (EApp (EApp (EDictApp "each") (EBinOp "<<" (EBinOp "<<" (EBinOp "<<" (EVar "sweepUnitObjects") (EVar "dirOf")) (EVar "dirOf")) (EVar "snd"))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "wanted")))) (DoExpr (ERecordCreate "UnitObjects" ((fa "uoInputs" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "unit") (PVar "object"))) (EApp (EApp (EVar "optionOr") (EVar "unit")) (EVar "object")))) (EApp (EApp (EVar "zip") (EVar "units")) (EVar "objects")))) (fa "uoCompiled" (EApp (EVar "listLen") (EVar "wanted"))) (fa "uoReused" (EBinOp "-" (EApp (EVar "listLen") (EVar "held")) (EApp (EVar "listLen") (EVar "wanted")))) (fa "uoDamaged" (ELit (LInt 0))))))) (EVar "asGiven")))))))))
(DTypeSig false "compileInto" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "compileInto" (PWild PWild (PList)) (EVar "True"))
(DFunDef false "compileInto" ((PVar "cc") (PVar "flags") (PVar "wanted")) (EBlock (DoLet false false (PVar "dirs") (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "object"))) (EApp (EVar "dirOf") (EVar "object")))) (EVar "wanted")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "mkdir"))) (EBinOp "++" (EListLit (ELit (LString "-p"))) (EVar "dirs"))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "mine") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString ".tmp"))))) (DoLet false false (PVar "results") (EApp (EApp (EApp (EVar "runCommandBatch") (EVar "cc")) (EApp (EVar "unitObjectJobs") (ELit LUnit))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "unit") (PVar "object"))) (EBinOp "++" (EVar "flags") (EListLit (ELit (LString "-c")) (EVar "unit") (ELit (LString "-o")) (EApp (EVar "mine") (EVar "object")))))) (EVar "wanted")))) (DoLet false false (PVar "made") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PTuple PWild (PVar "object")) (PVar "result"))) (EMatch (EVar "result") (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "isPlaced") (EApp (EVar "isOk") (EApp (EApp (EVar "rename") (EApp (EVar "mine") (EVar "object"))) (EVar "object")))) (DoExpr (EIf (EVar "isPlaced") (EApp (EVar "recordCached") (EVar "object")) (ELit LUnit))) (DoExpr (EVar "isPlaced")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a half-written object under this process's own name is read by no build"))) (EApp (EVar "removeFile") (EApp (EVar "mine") (EVar "object"))))) (DoExpr (EVar "False"))))))) (EApp (EApp (EVar "zip") (EVar "wanted")) (EVar "results")))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "ok")) (EVar "ok"))) (EVar "made")))))))))
(DTypeSig false "unitObjectDays" (TyCon "Int"))
(DFunDef false "unitObjectDays" () (ELit (LInt 14)))
(DTypeSig false "sweepUnitObjects" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepUnitObjects" ((PVar "objects")) (EApp (EApp (EVar "bestEffort") (ELit (LString "a sweep that fails leaves old objects for the next build's sweep"))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "find"))) (EListLit (EVar "objects") (ELit (LString "-type")) (ELit (LString "f")) (ELit (LString "(")) (ELit (LString "-name")) (ELit (LString "*.o")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "*.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "*.tmp")) (ELit (LString ")")) (ELit (LString "-mtime")) (EBinOp "++" (EBinOp "++" (ELit (LString "+")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "unitObjectDays")))) (ELit (LString ""))) (ELit (LString "-delete"))))))
