# META
source_lines=169
stages=DESUGAR,MARK
# SOURCE
-- The store of emitted units (`MEDAKA_UNIT_STORE`): which directory and compiler it
-- is of, the digest of each source a run loaded, the files it holds for a unit, and
-- the seal a text is read back through.

import driver.emit_child.{siblingStandInsEnv, siblingTargetEnv}
import path.{dirname}
import driver.load_records.{LoadedDecls(..), loadedSourceDigest, loadedSourceOf}
import list.{reverse}
import string.{contains, lines, splitOnce, startsWith}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omInsert,
}
import support.util.{joinNl}
import types.interface_frame.{sha256Hex}

-- A unit store: its directory, the identity of the compiler writing to it with the
-- externs it is given (`externsDigest`), and the digest of the source each module was
-- loaded from, `core` standing for the two prelude texts.
public export data UnitStore = UnitStore {
  storeDir : String,
  storeCompiler : String,
  storeSources : OrdMap String,
  -- the path the loader read each module from
  storePaths : OrdMap String,
}

unitStoreEnv : String
unitStoreEnv = "MEDAKA_UNIT_STORE"

-- The store the environment names for the modules [mods] the loader handed
-- over and the prelude texts [prelude]: none when the variable is unset or not
-- an absolute directory, and none for a binary with no build fingerprint, whose
-- units could not be told from another unstamped compiler's.
-- `MEDAKA_UNIT_COMPILER` is the fingerprint when it is set: the build script
-- knows which sources an emitter that carries none was built from.
-- A scratch program of `medaka test` has modules written for one run, each
-- under a name no other run gives: those in the directory of its entry.  They
-- have no source digest here, so no unit of theirs is keyed or kept, and the
-- program leaves no record.
export
unitStoreOfEnv : Option (String, String) ->
  List LoadedDecls ->
  <IO> Option UnitStore
unitStoreOfEnv prelude mods =
  let compiler = match getEnv "MEDAKA_UNIT_COMPILER"
    Some named if named /= "" => named
    _ => buildFingerprint ()
  match (getEnv unitStoreEnv, prelude)
    (Some dir, Some texts) if startsWith "/" dir && compiler /= "" =>
      let (runtimeText, coreText) = texts
      let scratch =
        if standsIn () then match reverse mods
          entry :: _ => Some (dirname entry.path ++ "/")
          [] => None
        else
          None
      let isKept =
        path => match scratch
          Some under => not (startsWith under path)
          None => True
      Some UnitStore {
        storeDir = dir,
        storeCompiler = "\{compiler} \{externsDigest runtimeText}",
        storeSources =
          fold
            (acc m => match loadedSourceOf m.path
              Some text if isKept m.path =>
                omInsert m.modId (loadedSourceDigest m.path text) acc
              _ => acc)
            (omInsert
              "core"
              (sha256Hex (sha256Hex runtimeText ++ sha256Hex coreText))
              omEmpty)
            mods,
        storePaths = fold (acc m => omInsert m.modId m.path acc) omEmpty mods,
      }
    _ => None

-- Whether this emission is of a `medaka test` scratch program, one of whose
-- modules stands for a test file under another id.
export
standsIn : Unit -> <IO> Bool
standsIn () =
  isSome (getEnv siblingTargetEnv)
    || optionOr "" (getEnv siblingStandInsEnv) /= ""

-- The digest of the extern declarations of [runtimeText].  Any unit may call an extern,
-- by its declared type, and no unit's interface names them.  A line that is only a
-- comment is left out, so an edit to the catalog's text keeps every unit.
externsDigest : String -> String
externsDigest runtimeText =
  sha256Hex
    (joinNl (filter (l => not (startsWith "--" l)) (fileLines runtimeText)))

-- The keys the unit with the weak key [weak] was last stored under, latest
-- first: under one weak key a unit has a key for each set of answers its reads
-- got, and a store several trees write to goes back and forth among them.
export
candidatesPath : UnitStore -> String -> String
candidatesPath store weak = "\{store.storeDir}/\{weak}.keys"

export
candidateLimit : Int
candidateLimit = 8

-- Every text the store holds but a unit's IR and a list of candidate keys is
-- kept under its own digest, a line before it, and one that does not answer to
-- it is read as absent, as is one cut short: what a unit's files say decides
-- the code of its readers, and the damage would show in none of them.  A
-- candidate key is held to what it is the digest of (`isHeld`), and a unit's IR
-- to the digest beside it, before it is compiled (`driver.unit_objects`).
export
sealed : String -> String
sealed text = "\{sha256Hex text}\n\{text}"

export
readSealed : String -> <IO> Option String
readSealed path = match map (splitOnce "\n") (readFile path)
  Ok (Some (digest, text)) if sha256Hex text == digest => Some text
  _ => None

-- The digest of the IR of the unit keyed [key].
export
irDigestPath : UnitStore -> String -> String
irDigestPath store key = "\{store.storeDir}/\{key}.sum"

-- The names the lowering of the unit keyed [key] read.
export
readsPath : UnitStore -> String -> String
readsPath store key = "\{store.storeDir}/\{key}.reads"

export
fileLines : String -> List String
fileLines text = filter (/= "") (lines text)

-- The files of the unit keyed [key]: its IR, its rows, its emitter facts and
-- what it tells the units that see it (`Handed`).
export
storedFiles : UnitStore -> String -> (String, String, String, String)
storedFiles store key =
  let stem = "\{store.storeDir}/\{key}"
  ("\{stem}.ll", "\{stem}.rows", "\{stem}.facts", "\{stem}.iface")

-- What the unit keyed [key] keeps to itself (`Kept`).
export
keptPath : UnitStore -> String -> String
keptPath store key = "\{store.storeDir}/\{key}.kept"

-- A removal in the claim directory, whose failure the run survives: what is
-- left behind is named by a pid, and no later run reads it.
export
attempted : Result String Unit -> Unit
attempted _ = ()

export
plainField : String -> Bool
plainField field = not (contains "\t" field) && not (contains "\n" field)

-- The source digest of each of [mods] and of the prelude, as this process
-- loaded them; empty with no store.
export
loadedDigests : Option (String, String) ->
  List LoadedDecls ->
  <IO> OrdMap String
loadedDigests prelude mods = match unitStoreOfEnv prelude mods
  Some store => store.storeSources
  None => omEmpty
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "emit_child") ((mem "siblingStandInsEnv" false) (mem "siblingTargetEnv" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "loadedSourceDigest" false) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "lines" false) (mem "splitOnce" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DData Public "UnitStore" () ((variant "UnitStore" (ConNamed (field "storeDir" (TyCon "String")) (field "storeCompiler" (TyCon "String")) (field "storeSources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "storePaths" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig false "unitStoreEnv" (TyCon "String"))
(DFunDef false "unitStoreEnv" () (ELit (LString "MEDAKA_UNIT_STORE")))
(DTypeSig true "unitStoreOfEnv" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "UnitStore"))))))
(DFunDef false "unitStoreOfEnv" ((PVar "prelude") (PVar "mods")) (EBlock (DoLet false false (PVar "compiler") (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_COMPILER"))) (arm (PCon "Some" (PVar "named")) ((GBool (EBinOp "/=" (EVar "named") (ELit (LString ""))))) (EVar "named")) (arm PWild () (EApp (EVar "buildFingerprint") (ELit LUnit))))) (DoExpr (EMatch (ETuple (EApp (EVar "getEnv") (EVar "unitStoreEnv")) (EVar "prelude")) (arm (PTuple (PCon "Some" (PVar "dir")) (PCon "Some" (PVar "texts"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EBinOp "/=" (EVar "compiler") (ELit (LString "")))))) (EBlock (DoLet false false (PTuple (PVar "runtimeText") (PVar "coreText")) (EVar "texts")) (DoLet false false (PVar "scratch") (EIf (EApp (EVar "standsIn") (ELit LUnit)) (EMatch (EApp (EVar "reverse") (EVar "mods")) (arm (PCons (PVar "entry") PWild) () (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "dirname") (EFieldAccess (EVar "entry") "path")) (ELit (LString "/"))))) (arm (PList) () (EVar "None"))) (EVar "None"))) (DoLet false false (PVar "isKept") (ELam ((PVar "path")) (EMatch (EVar "scratch") (arm (PCon "Some" (PVar "under")) () (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "under")) (EVar "path")))) (arm (PCon "None") () (EVar "True"))))) (DoExpr (EApp (EVar "Some") (ERecordCreate "UnitStore" ((fa "storeDir" (EVar "dir")) (fa "storeCompiler" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "compiler"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "externsDigest") (EVar "runtimeText")))) (ELit (LString "")))) (fa "storeSources" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EMatch (EApp (EVar "loadedSourceOf") (EFieldAccess (EVar "m") "path")) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "isKept") (EFieldAccess (EVar "m") "path")))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "modId")) (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "path")) (EVar "text"))) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "core"))) (EApp (EVar "sha256Hex") (EBinOp "++" (EApp (EVar "sha256Hex") (EVar "runtimeText")) (EApp (EVar "sha256Hex") (EVar "coreText"))))) (EVar "omEmpty"))) (EVar "mods"))) (fa "storePaths" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "path")) (EVar "acc")))) (EVar "omEmpty")) (EVar "mods"))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig true "standsIn" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "standsIn" ((PLit LUnit)) (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "getEnv") (EVar "siblingTargetEnv"))) (EBinOp "/=" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "siblingStandInsEnv"))) (ELit (LString "")))))
(DTypeSig false "externsDigest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "externsDigest" ((PVar "runtimeText")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EApp (EVar "filter") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "l"))))) (EApp (EVar "fileLines") (EVar "runtimeText"))))))
(DTypeSig true "candidatesPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "candidatesPath" ((PVar "store") (PVar "weak")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "weak"))) (ELit (LString ".keys"))))
(DTypeSig true "candidateLimit" (TyCon "Int"))
(DFunDef false "candidateLimit" () (ELit (LInt 8)))
(DTypeSig true "sealed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sealed" ((PVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "sha256Hex") (EVar "text")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))
(DTypeSig true "readSealed" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readSealed" ((PVar "path")) (EMatch (EApp (EApp (EVar "map") (EApp (EVar "splitOnce") (ELit (LString "\n")))) (EApp (EVar "readFile") (EVar "path"))) (arm (PCon "Ok" (PCon "Some" (PTuple (PVar "digest") (PVar "text")))) ((GBool (EBinOp "==" (EApp (EVar "sha256Hex") (EVar "text")) (EVar "digest")))) (EApp (EVar "Some") (EVar "text"))) (arm PWild () (EVar "None"))))
(DTypeSig true "irDigestPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "irDigestPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".sum"))))
(DTypeSig true "readsPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "readsPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".reads"))))
(DTypeSig true "fileLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fileLines" ((PVar "text")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "lines") (EVar "text"))))
(DTypeSig true "storedFiles" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "storedFiles" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PVar "stem") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".ll"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".rows"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".facts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".iface")))))))
(DTypeSig true "keptPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keptPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".kept"))))
(DTypeSig true "attempted" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit")))
(DFunDef false "attempted" (PWild) (ELit LUnit))
(DTypeSig true "plainField" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "plainField" ((PVar "field")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\t"))) (EVar "field"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "field")))))
(DTypeSig true "loadedDigests" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "loadedDigests" ((PVar "prelude") (PVar "mods")) (EMatch (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods")) (arm (PCon "Some" (PVar "store")) () (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "None") () (EVar "omEmpty"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "emit_child") ((mem "siblingStandInsEnv" false) (mem "siblingTargetEnv" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "loadedSourceDigest" false) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "lines" false) (mem "splitOnce" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DData Public "UnitStore" () ((variant "UnitStore" (ConNamed (field "storeDir" (TyCon "String")) (field "storeCompiler" (TyCon "String")) (field "storeSources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "storePaths" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig false "unitStoreEnv" (TyCon "String"))
(DFunDef false "unitStoreEnv" () (ELit (LString "MEDAKA_UNIT_STORE")))
(DTypeSig true "unitStoreOfEnv" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "UnitStore"))))))
(DFunDef false "unitStoreOfEnv" ((PVar "prelude") (PVar "mods")) (EBlock (DoLet false false (PVar "compiler") (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_COMPILER"))) (arm (PCon "Some" (PVar "named")) ((GBool (EBinOp "/=" (EVar "named") (ELit (LString ""))))) (EVar "named")) (arm PWild () (EApp (EVar "buildFingerprint") (ELit LUnit))))) (DoExpr (EMatch (ETuple (EApp (EVar "getEnv") (EVar "unitStoreEnv")) (EVar "prelude")) (arm (PTuple (PCon "Some" (PVar "dir")) (PCon "Some" (PVar "texts"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EBinOp "/=" (EVar "compiler") (ELit (LString "")))))) (EBlock (DoLet false false (PTuple (PVar "runtimeText") (PVar "coreText")) (EVar "texts")) (DoLet false false (PVar "scratch") (EIf (EApp (EVar "standsIn") (ELit LUnit)) (EMatch (EApp (EVar "reverse") (EVar "mods")) (arm (PCons (PVar "entry") PWild) () (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "dirname") (EFieldAccess (EVar "entry") "path")) (ELit (LString "/"))))) (arm (PList) () (EVar "None"))) (EVar "None"))) (DoLet false false (PVar "isKept") (ELam ((PVar "path")) (EMatch (EVar "scratch") (arm (PCon "Some" (PVar "under")) () (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "under")) (EVar "path")))) (arm (PCon "None") () (EVar "True"))))) (DoExpr (EApp (EVar "Some") (ERecordCreate "UnitStore" ((fa "storeDir" (EVar "dir")) (fa "storeCompiler" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "compiler"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "externsDigest") (EVar "runtimeText")))) (ELit (LString "")))) (fa "storeSources" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EMatch (EApp (EVar "loadedSourceOf") (EFieldAccess (EVar "m") "path")) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "isKept") (EFieldAccess (EVar "m") "path")))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "modId")) (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "path")) (EVar "text"))) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "core"))) (EApp (EVar "sha256Hex") (EBinOp "++" (EApp (EVar "sha256Hex") (EVar "runtimeText")) (EApp (EVar "sha256Hex") (EVar "coreText"))))) (EVar "omEmpty"))) (EVar "mods"))) (fa "storePaths" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "path")) (EVar "acc")))) (EVar "omEmpty")) (EVar "mods"))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig true "standsIn" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "standsIn" ((PLit LUnit)) (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "getEnv") (EVar "siblingTargetEnv"))) (EBinOp "/=" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "siblingStandInsEnv"))) (ELit (LString "")))))
(DTypeSig false "externsDigest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "externsDigest" ((PVar "runtimeText")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "l"))))) (EApp (EVar "fileLines") (EVar "runtimeText"))))))
(DTypeSig true "candidatesPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "candidatesPath" ((PVar "store") (PVar "weak")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "weak"))) (ELit (LString ".keys"))))
(DTypeSig true "candidateLimit" (TyCon "Int"))
(DFunDef false "candidateLimit" () (ELit (LInt 8)))
(DTypeSig true "sealed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sealed" ((PVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "sha256Hex") (EVar "text")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))
(DTypeSig true "readSealed" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readSealed" ((PVar "path")) (EMatch (EApp (EApp (EMethodRef "map") (EApp (EVar "splitOnce") (ELit (LString "\n")))) (EApp (EVar "readFile") (EVar "path"))) (arm (PCon "Ok" (PCon "Some" (PTuple (PVar "digest") (PVar "text")))) ((GBool (EBinOp "==" (EApp (EVar "sha256Hex") (EVar "text")) (EVar "digest")))) (EApp (EVar "Some") (EVar "text"))) (arm PWild () (EVar "None"))))
(DTypeSig true "irDigestPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "irDigestPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".sum"))))
(DTypeSig true "readsPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "readsPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".reads"))))
(DTypeSig true "fileLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fileLines" ((PVar "text")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "lines") (EVar "text"))))
(DTypeSig true "storedFiles" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "storedFiles" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PVar "stem") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".ll"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".rows"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".facts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".iface")))))))
(DTypeSig true "keptPath" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keptPath" ((PVar "store") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".kept"))))
(DTypeSig true "attempted" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit")))
(DFunDef false "attempted" (PWild) (ELit LUnit))
(DTypeSig true "plainField" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "plainField" ((PVar "field")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\t"))) (EVar "field"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "field")))))
(DTypeSig true "loadedDigests" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "loadedDigests" ((PVar "prelude") (PVar "mods")) (EMatch (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods")) (arm (PCon "Some" (PVar "store")) () (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "None") () (EVar "omEmpty"))))
