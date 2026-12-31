# META
source_lines=115
stages=DESUGAR,MARK
# SOURCE
-- Which modules an emission holds the bodies of.
--
-- An emission of the whole program lowers the units the store does not hold, and of
-- every other module it reads the types, the interfaces and the names: what the stored
-- unit hands on stands for the rest.  So the front end is told which modules it need
-- not hold the bodies of, and seeds each of them from its stored tree with the bodies
-- replaced (`interface_files.withoutBodies`).
--
-- Which those are is read from the last record.  A module's unit is the recorded one
-- when its source is the recorded one, its trap sites name the file the record names (a
-- tree with no root to name them from names them by its own path), the recorded unit is
-- in the store, and it sees no module that moved: it is then lowered from the same text
-- against the same units.  A unit sees a module it does not import, so one new module
-- moves every unit that sees it.  A module that declares an interface keeps its bodies
-- whatever the record says (`declaresInterface`).
--
-- The answer is a forecast.  A unit the run was handed without its bodies and does not
-- find in the store starts the emission again with every body
-- (`tools.emit_again.againWithBodies`), and a module the front end checks instead of
-- serving holds its bodies whatever was said of it.

import driver.load_records.{LoadedDecls(..), idAndDecls}
import frontend.ast.{Decl(..)}
import ir.core_pass.{PassConfig}
import list.{reverse}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromPairs,
  omHasKey,
  omInsert,
  omLookup,
  omSize,
}

import tools.emit_again.{headsEnv}
import tools.program_record.{UnitRecord(..), ProgramRecord(..), forecastRecord}
import tools.unit_run.{importClosures, configOf, isRoundTrip}
import tools.unit_store.{UnitStore(..), unitStoreOfEnv, storedFiles}

-- The modules of [mods], the loader's with the entry last, that an emission
-- under [config] and the prelude texts [prelude] holds the bodies of, for the
-- entry path [srcName], their trap sites named as [files] says: none without a
-- unit store or a last record (`lastRecordOf`), when the
-- prelude moved, or when fewer than a quarter of the modules would go without.
-- `MEDAKA_UNIT_HEADS=0` turns it off.
export
bodiesWanted : PassConfig ->
  Option (String, String) ->
  String ->
  List (String, String) ->
  List LoadedDecls ->
  <IO> Option (OrdMap Unit)
bodiesWanted config prelude srcName files mods =
  if getEnv "MEDAKA_EMIT_UNITS" /= Some "1"
    || getEnv headsEnv == Some "0"
    || isRoundTrip () then
    None
  else do
    store <- unitStoreOfEnv prelude mods
    let entry = match reverse mods
      m :: _ => m.modId
      [] => ""
    let keyConfig = configOf config
    record <- forecastRecord store keyConfig srcName entry
    bodiesAgainst store record (omFromPairs files omEmpty) (map idAndDecls mods)

-- A module that declares an interface holds bodies another unit lowers: an
-- impl that omits a method takes the interface's default, and its unit lowers
-- the default itself (`hiddenOf`).  Such a module keeps its bodies, so what the
-- drive makes of the declaration is what it makes of it in any emission.
export
declaresInterface : Decl -> Bool
declaresInterface (DAttrib _ inner) = declaresInterface inner
declaresInterface (DInterface { ... }) = True
-- lint-disable-next-line rule-walker-wildcard
declaresInterface _ = False

bodiesAgainst : UnitStore ->
  ProgramRecord ->
  OrdMap String ->
  List (String, List Decl) ->
  <IO> Option (OrdMap Unit)
bodiesAgainst store record files units =
  let filed = omFromPairs record.prFiles omEmpty
  let recorded =
    fold
      (acc (u : UnitRecord) => omInsert u.recMid u acc)
      omEmpty
      record.prUnits
  let held mid = match omLookup mid recorded
    Some u =>
      let (ll, _, _, _) = storedFiles store u.recKey
      omLookup mid store.storeSources == Some u.recSource
        && omLookup mid files == omLookup mid filed
        && fileExists ll
    None => False
  -- The entry is no recorded unit: it is lowered by every emission.
  let moved = filter (mid => not (held mid)) (map fst units)
  let sees = importClosures "" units
  let wanted =
    fold
      (acc (mid, decls) =>
        let seen = optionOr omEmpty (omLookup mid sees)
        if any declaresInterface decls
          || any (other => other == mid || omHasKey other seen) moved then
          omInsert mid () acc
        else
          acc)
      omEmpty
      units
  if held "core" && 4 * omSize wanted <= 3 * length units then
    Some wanted
  else
    None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("tools" "emit_again") ((mem "headsEnv" false))))
(DUse false (UseGroup ("tools" "program_record") ((mem "UnitRecord" true) (mem "ProgramRecord" true) (mem "forecastRecord" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "importClosures" false) (mem "configOf" false) (mem "isRoundTrip" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true) (mem "unitStoreOfEnv" false) (mem "storedFiles" false))))
(DTypeSig true "bodiesWanted" (TyFun (TyCon "PassConfig") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))))
(DFunDef false "bodiesWanted" ((PVar "config") (PVar "prelude") (PVar "srcName") (PVar "files") (PVar "mods")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_UNITS"))) (EApp (EVar "Some") (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "getEnv") (EVar "headsEnv")) (EApp (EVar "Some") (ELit (LString "0"))))) (EApp (EVar "isRoundTrip") (ELit LUnit))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods"))) (ELam ((PVar "store")) (ELet false (PVar "entry") (EMatch (EApp (EVar "reverse") (EVar "mods")) (arm (PCons (PVar "m") PWild) () (EFieldAccess (EVar "m") "modId")) (arm (PList) () (ELit (LString "")))) (ELet false (PVar "keyConfig") (EApp (EVar "configOf") (EVar "config")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "forecastRecord") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "entry"))) (ELam ((PVar "record")) (EApp (EApp (EApp (EApp (EVar "bodiesAgainst") (EVar "store")) (EVar "record")) (EApp (EApp (EVar "omFromPairs") (EVar "files")) (EVar "omEmpty"))) (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "mods")))))))))))
(DTypeSig true "declaresInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresInterface" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaresInterface") (EVar "inner")))
(DFunDef false "declaresInterface" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "declaresInterface" (PWild) (EVar "False"))
(DTypeSig false "bodiesAgainst" (TyFun (TyCon "UnitStore") (TyFun (TyCon "ProgramRecord") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))
(DFunDef false "bodiesAgainst" ((PVar "store") (PVar "record") (PVar "files") (PVar "units")) (EBlock (DoLet false false (PVar "filed") (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "record") "prFiles")) (EVar "omEmpty"))) (DoLet false false (PVar "recorded") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EVar "u")) (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false true (PVar "held") (ELam ((PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "recorded")) (arm (PCon "Some" (PVar "u")) () (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recSource"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "filed")))) (EApp (EVar "fileExists") (EVar "ll")))))) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "moved") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EVar "held") (EVar "mid"))))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "units")))) (DoLet false false (PVar "sees") (EApp (EApp (EVar "importClosures") (ELit (LString ""))) (EVar "units"))) (DoLet false false (PVar "wanted") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sees")))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "any") (EVar "declaresInterface")) (EVar "decls")) (EApp (EApp (EVar "any") (ELam ((PVar "other")) (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen"))))) (EVar "moved"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "units"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "held") (ELit (LString "core"))) (EBinOp "<=" (EBinOp "*" (ELit (LInt 4)) (EApp (EVar "omSize") (EVar "wanted"))) (EBinOp "*" (ELit (LInt 3)) (EApp (EVar "length") (EVar "units"))))) (EApp (EVar "Some") (EVar "wanted")) (EVar "None")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("tools" "emit_again") ((mem "headsEnv" false))))
(DUse false (UseGroup ("tools" "program_record") ((mem "UnitRecord" true) (mem "ProgramRecord" true) (mem "forecastRecord" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "importClosures" false) (mem "configOf" false) (mem "isRoundTrip" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true) (mem "unitStoreOfEnv" false) (mem "storedFiles" false))))
(DTypeSig true "bodiesWanted" (TyFun (TyCon "PassConfig") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))))
(DFunDef false "bodiesWanted" ((PVar "config") (PVar "prelude") (PVar "srcName") (PVar "files") (PVar "mods")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_UNITS"))) (EApp (EVar "Some") (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "getEnv") (EVar "headsEnv")) (EApp (EVar "Some") (ELit (LString "0"))))) (EApp (EVar "isRoundTrip") (ELit LUnit))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods"))) (ELam ((PVar "store")) (ELet false (PVar "entry") (EMatch (EApp (EVar "reverse") (EVar "mods")) (arm (PCons (PVar "m") PWild) () (EFieldAccess (EVar "m") "modId")) (arm (PList) () (ELit (LString "")))) (ELet false (PVar "keyConfig") (EApp (EVar "configOf") (EVar "config")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "forecastRecord") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "entry"))) (ELam ((PVar "record")) (EApp (EApp (EApp (EApp (EVar "bodiesAgainst") (EVar "store")) (EVar "record")) (EApp (EApp (EVar "omFromPairs") (EVar "files")) (EVar "omEmpty"))) (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "mods")))))))))))
(DTypeSig true "declaresInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresInterface" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaresInterface") (EVar "inner")))
(DFunDef false "declaresInterface" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "declaresInterface" (PWild) (EVar "False"))
(DTypeSig false "bodiesAgainst" (TyFun (TyCon "UnitStore") (TyFun (TyCon "ProgramRecord") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))
(DFunDef false "bodiesAgainst" ((PVar "store") (PVar "record") (PVar "files") (PVar "units")) (EBlock (DoLet false false (PVar "filed") (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "record") "prFiles")) (EVar "omEmpty"))) (DoLet false false (PVar "recorded") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "u") "recMid")) (EVar "u")) (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false true (PVar "held") (ELam ((PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "recorded")) (arm (PCon "Some" (PVar "u")) () (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recSource"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "filed")))) (EApp (EVar "fileExists") (EVar "ll")))))) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "moved") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EVar "held") (EVar "mid"))))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "units")))) (DoLet false false (PVar "sees") (EApp (EApp (EVar "importClosures") (ELit (LString ""))) (EVar "units"))) (DoLet false false (PVar "wanted") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "sees")))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (EVar "declaresInterface")) (EVar "decls")) (EApp (EApp (EDictApp "any") (ELam ((PVar "other")) (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen"))))) (EVar "moved"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "units"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "held") (ELit (LString "core"))) (EBinOp "<=" (EBinOp "*" (ELit (LInt 4)) (EApp (EVar "omSize") (EVar "wanted"))) (EBinOp "*" (ELit (LInt 3)) (EApp (EMethodRef "length") (EVar "units"))))) (EApp (EVar "Some") (EVar "wanted")) (EVar "None")))))
