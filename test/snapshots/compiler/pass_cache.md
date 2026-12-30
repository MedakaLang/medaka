# META
source_lines=211
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/pass_cache.mdk — the per-module results an analysis under a keyed prelude
-- serves to the next one: resolve verdicts and raw-tree diagnostics.

import driver.diagnostic_value.{Diag(..)}
import frontend.ast.{Decl(..)}
import frontend.resolve.{ResolvedModule}
import frontend.visibility.{ModuleExports, useModuleIds}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup, omKeys, omRestrict}
import types.tc_types.{DriveOutputs(..)}
import driver.loader.{loadedSourceOf}
import support.util.{joinNl, anyList, allList, filterList, lenKey}
import backend.llvm_symbols as LlvmSymbols

-- ── the per-module pass caches ──────────────────────────────────────────────
-- An analyze under a keyed prelude serves a module's resolve verdict from the
-- analyze that last computed it, and records on a miss, whichever verb drives it
-- (the LSP, the playground, `check --json`, `build --json`, `medaka test`, MCP).
-- The raw-tree diagnostics' entries are served and recorded only by a drive that
-- records steps (`RecordSteps`: the LSP and the playground).  Each entry carries
-- the exports the modules after it read, and is served when nothing it read has
-- changed: the module's own
-- decls (its path and the exact source the loader parsed), its imports' exports
-- and constructor declarations through re-export chains, and what the pass reads of
-- the whole graph (the key's graph part: `resolvePass`, `foldGraphPart`).  A key's
-- imports are the identities of the modules its decls import, and a module's
-- identity is new whenever its pass computes it afresh, so a change anywhere in the
-- import closure reaches the module.  Each pass keeps one entry per module id, the
-- newest, for the modules of the graph last resolved: a keyed resolve drops the
-- entries of every other module.  A fold entry holds strings, string lists and maps
-- of them (`ModuleExports`, `Diag`).  A resolve entry holds the module's
-- `ResolvedModule`, whose decls are the tree its verdict was given for, desugared
-- (`desugarModule`) from the key's path and source, so a served module is driven
-- from the tree resolve read.  Neither is a module interface, so neither is under
-- the admissibility rule of `types/module_interface.mdk`.
data PassKey = PassKey {
  pkGraph : String,
  pkPath : String,
  pkSource : String,
  pkImports : List (Option Int),
} deriving (Eq)

-- [peValue] is what the pass hands the modules after it: the resolved module, or
-- the fold's exports.
public export data PassEntry a = PassEntry {
  peKey : PassKey,
  peIdentity : Int,
  peDiags : List Diag,
  peValue : a,
}

-- [pcSerial] is the last identity handed out.
data PassCaches = PassCaches {
  pcResolve : OrdMap (PassEntry ResolvedModule),
  pcFold : OrdMap (PassEntry ModuleExports),
  pcSerial : Int,
}

passCacheRef : Ref PassCaches
passCacheRef = Ref (emptyPassCaches ())

emptyPassCaches : Unit -> PassCaches
emptyPassCaches _ =
  PassCaches { pcResolve = omEmpty, pcFold = omEmpty, pcSerial = 0 }

-- One pass's entries in the caches: how to read them, and how to keep one.
public export data PassSlot a = PassSlot {
  slotEntries : PassCaches -> OrdMap (PassEntry a),
  slotKeep : String -> PassEntry a -> PassCaches -> PassCaches,
}

export
resolveSlot : PassSlot ResolvedModule
resolveSlot = PassSlot {
  slotEntries = c => c.pcResolve,
  slotKeep = mid entry c => { c | pcResolve = omInsert mid entry c.pcResolve },
}

export
foldSlot : PassSlot ModuleExports
foldSlot = PassSlot {
  slotEntries = c => c.pcFold,
  slotKeep = mid entry c => { c | pcFold = omInsert mid entry c.pcFold },
}

export
retainPassEntries : List String -> Unit
retainPassEntries mids =
  let c = passCacheRef.value
  passCacheRef := { c |
    pcResolve = omRestrict mids c.pcResolve,
    pcFold = omRestrict mids c.pcFold,
  }

export
clearProjectPassEntries : Unit -> Unit
clearProjectPassEntries () = retainPassEntries []

keepPassEntry : PassSlot a -> String -> PassEntry a -> Unit
keepPassEntry slot mid entry =
  passCacheRef := slot.slotKeep mid entry passCacheRef.value

-- What [slot]'s pass keeps of the module [mid].
export
keptEntry : PassSlot a -> String -> Option (PassEntry a)
keptEntry slot mid = omLookup mid (slot.slotEntries passCacheRef.value)

-- An identity no earlier call returned.
freshPassIdentity : Unit -> Int
freshPassIdentity _ =
  let c = passCacheRef.value
  let next = c.pcSerial + 1
  passCacheRef := { c | pcSerial = next }
  next

-- [compute] of one module with its identity in [slot]'s pass: served when [graph]
-- is `Some` and the module's entry was recorded under the same graph part, path,
-- source and import identities; otherwise computed, and under `Some` recorded with
-- a fresh identity.
export
servedPass : PassSlot a ->
  Option String ->
  OrdMap Int ->
  (String, String, List Decl) ->
  (Unit -> <e> (List Diag, a)) ->
  <e> (List Diag, a, Option Int)
servedPass _ None _ _ compute =
  let (diags, value) = compute ()
  (diags, value, None)
servedPass slot (Some g) ids (mid, path, prog) compute =
  match loadedSourceOf path
    None =>
      let (diags, value) = compute ()
      (diags, value, Some (freshPassIdentity ()))
    Some src =>
      let key = PassKey {
        pkGraph = g,
        pkPath = path,
        pkSource = src,
        pkImports = map (i => omLookup i ids) (useModuleIds prog),
      }
      let hit = do
        e <- keptEntry slot mid
        if e.peKey == key then Some e else None
      match hit
        Some e => (e.peDiags, e.peValue, Some e.peIdentity)
        None =>
          let (diags, value) = compute ()
          let ident = freshPassIdentity ()
          keepPassEntry slot mid PassEntry {
            peKey = key,
            peIdentity = ident,
            peDiags = diags,
            peValue = value,
          }
          (diags, value, Some ident)

-- What every module's raw-tree diagnostics read of the whole graph, beside the
-- chain key [chainFull] (the prelude generation, the entry and the roots the
-- loader rewrote each module's imports under): the module count (the import-shadow
-- detector's bound on a re-export chain), the drive's interface-row index, and
-- the path and source of every module that declares an interface, since the
-- import-shadow detector takes an interface's method signature from the first
-- loaded module declaring an interface of that bare name, imported or not.  `None`
-- when a module declaring an interface has no source record: nothing is served.
-- [count] is the number of modules and [pool] their desugared decls by id.
export
foldGraphPart : String ->
  DriveOutputs ->
  List (String, String, List Decl) ->
  Int ->
  OrdMap (List Decl) ->
  Option String
foldGraphPart chainFull outputs mods count pool =
  let declarers =
    filterList
      ((mid, _, _) =>
        anyList declaresInterface (optionOr [] (omLookup mid pool)))
      mods
  let rows =
    map
      ((_, path, _) =>
        map (src => "\{lenKey path}\{lenKey src}") (loadedSourceOf path))
      declarers
  if allList isSome rows then
    Some
      (joinNl
        ([
            lenKey chainFull,
            lenKey (intToString count),
            lenKey (ifaceIndexText outputs.doIfaceExports),
          ]
          ++ map (optionOr "") rows))
  else
    None

declaresInterface : Decl -> Bool
declaresInterface (DInterface {}) = True
declaresInterface (DAttrib _ d) = declaresInterface d
declaresInterface _ = False

ifaceIndexText : OrdMap (List (String, List String)) -> String
ifaceIndexText idx =
  joinNl (map (mid => ifaceRowsText mid (omLookup mid idx)) (omKeys idx))

ifaceRowsText : String -> Option (List (String, List String)) -> String
ifaceRowsText mid rows =
  stringConcat
    (lenKey mid
      :: map
        (row => "\{lenKey (fst row)}\{lenKey (joinNl (snd row))}")
        (optionOr [] rows))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedModule" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omKeys" false) (mem "omRestrict" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "anyList" false) (mem "allList" false) (mem "filterList" false) (mem "lenKey" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DData Private "PassKey" () ((variant "PassKey" (ConNamed (field "pkGraph" (TyCon "String")) (field "pkPath" (TyCon "String")) (field "pkSource" (TyCon "String")) (field "pkImports" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))) ())
(DImpl true "Eq" ((TyCon "PassKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PassKey" ((rf "pkGraph" (PVar "$der$a0")) (rf "pkPath" (PVar "$der$a1")) (rf "pkSource" (PVar "$der$a2")) (rf "pkImports" (PVar "$der$a3"))) false) (PRec "PassKey" ((rf "pkGraph" (PVar "$der$b0")) (rf "pkPath" (PVar "$der$b1")) (rf "pkSource" (PVar "$der$b2")) (rf "pkImports" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DData Public "PassEntry" ("a") ((variant "PassEntry" (ConNamed (field "peKey" (TyCon "PassKey")) (field "peIdentity" (TyCon "Int")) (field "peDiags" (TyApp (TyCon "List") (TyCon "Diag"))) (field "peValue" (TyVar "a"))))) ())
(DData Private "PassCaches" () ((variant "PassCaches" (ConNamed (field "pcResolve" (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyCon "ResolvedModule")))) (field "pcFold" (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyCon "ModuleExports")))) (field "pcSerial" (TyCon "Int"))))) ())
(DTypeSig false "passCacheRef" (TyApp (TyCon "Ref") (TyCon "PassCaches")))
(DFunDef false "passCacheRef" () (EApp (EVar "Ref") (EApp (EVar "emptyPassCaches") (ELit LUnit))))
(DTypeSig false "emptyPassCaches" (TyFun (TyCon "Unit") (TyCon "PassCaches")))
(DFunDef false "emptyPassCaches" (PWild) (ERecordCreate "PassCaches" ((fa "pcResolve" (EVar "omEmpty")) (fa "pcFold" (EVar "omEmpty")) (fa "pcSerial" (ELit (LInt 0))))))
(DData Public "PassSlot" ("a") ((variant "PassSlot" (ConNamed (field "slotEntries" (TyFun (TyCon "PassCaches") (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyVar "a"))))) (field "slotKeep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "PassEntry") (TyVar "a")) (TyFun (TyCon "PassCaches") (TyCon "PassCaches")))))))) ())
(DTypeSig true "resolveSlot" (TyApp (TyCon "PassSlot") (TyCon "ResolvedModule")))
(DFunDef false "resolveSlot" () (ERecordCreate "PassSlot" ((fa "slotEntries" (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcResolve"))) (fa "slotKeep" (ELam ((PVar "mid") (PVar "entry") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "pcResolve" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "c") "pcResolve"))))))))))
(DTypeSig true "foldSlot" (TyApp (TyCon "PassSlot") (TyCon "ModuleExports")))
(DFunDef false "foldSlot" () (ERecordCreate "PassSlot" ((fa "slotEntries" (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcFold"))) (fa "slotKeep" (ELam ((PVar "mid") (PVar "entry") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "pcFold" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "c") "pcFold"))))))))))
(DTypeSig true "retainPassEntries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))
(DFunDef false "retainPassEntries" ((PVar "mids")) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "passCacheRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (ERecordUpdate (EVar "c") ((fa "pcResolve" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "c") "pcResolve"))) (fa "pcFold" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "c") "pcFold")))))))))
(DTypeSig true "clearProjectPassEntries" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearProjectPassEntries" ((PLit LUnit)) (EApp (EVar "retainPassEntries") (EListLit)))
(DTypeSig false "keepPassEntry" (TyFun (TyApp (TyCon "PassSlot") (TyVar "a")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "PassEntry") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "keepPassEntry" ((PVar "slot") (PVar "mid") (PVar "entry")) (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (EApp (EApp (EApp (EFieldAccess (EVar "slot") "slotKeep") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "passCacheRef") "value"))))
(DTypeSig true "keptEntry" (TyFun (TyApp (TyCon "PassSlot") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "PassEntry") (TyVar "a"))))))
(DFunDef false "keptEntry" ((PVar "slot") (PVar "mid")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EApp (EFieldAccess (EVar "slot") "slotEntries") (EFieldAccess (EVar "passCacheRef") "value"))))
(DTypeSig false "freshPassIdentity" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "freshPassIdentity" (PWild) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "passCacheRef") "value")) (DoLet false false (PVar "next") (EBinOp "+" (EFieldAccess (EVar "c") "pcSerial") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (ERecordUpdate (EVar "c") ((fa "pcSerial" (EVar "next")))))) (DoExpr (EVar "next"))))
(DTypeSig true "servedPass" (TyFun (TyApp (TyCon "PassSlot") (TyVar "a")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyVar "a")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyVar "a") (TyApp (TyCon "Option") (TyCon "Int"))))))))))
(DFunDef false "servedPass" (PWild (PCon "None") PWild PWild (PVar "compute")) (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EVar "None")))))
(DFunDef false "servedPass" ((PVar "slot") (PCon "Some" (PVar "g")) (PVar "ids") (PTuple (PVar "mid") (PVar "path") (PVar "prog")) (PVar "compute")) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EApp (EVar "Some") (EApp (EVar "freshPassIdentity") (ELit LUnit))))))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoLet false false (PVar "key") (ERecordCreate "PassKey" ((fa "pkGraph" (EVar "g")) (fa "pkPath" (EVar "path")) (fa "pkSource" (EVar "src")) (fa "pkImports" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "ids")))) (EApp (EVar "useModuleIds") (EVar "prog"))))))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "keptEntry") (EVar "slot")) (EVar "mid"))) (ELam ((PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EVar "e") "peKey") (EVar "key")) (EApp (EVar "Some") (EVar "e")) (EVar "None"))))) (DoExpr (EMatch (EVar "hit") (arm (PCon "Some" (PVar "e")) () (ETuple (EFieldAccess (EVar "e") "peDiags") (EFieldAccess (EVar "e") "peValue") (EApp (EVar "Some") (EFieldAccess (EVar "e") "peIdentity")))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoLet false false (PVar "ident") (EApp (EVar "freshPassIdentity") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "keepPassEntry") (EVar "slot")) (EVar "mid")) (ERecordCreate "PassEntry" ((fa "peKey" (EVar "key")) (fa "peIdentity" (EVar "ident")) (fa "peDiags" (EVar "diags")) (fa "peValue" (EVar "value")))))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EApp (EVar "Some") (EVar "ident"))))))))))))
(DTypeSig true "foldGraphPart" (TyFun (TyCon "String") (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "foldGraphPart" ((PVar "chainFull") (PVar "outputs") (PVar "mods") (PVar "count") (PVar "pool")) (EBlock (DoLet false false (PVar "declarers") (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "mid") PWild PWild)) (EApp (EApp (EVar "anyList") (EVar "declaresInterface")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "pool")))))) (EVar "mods"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "path") PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "path")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "src")))) (ELit (LString ""))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))) (EVar "declarers"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isSome")) (EVar "rows")) (EApp (EVar "Some") (EApp (EVar "joinNl") (EBinOp "++" (EListLit (EApp (EVar "lenKey") (EVar "chainFull")) (EApp (EVar "lenKey") (EApp (EVar "intToString") (EVar "count"))) (EApp (EVar "lenKey") (EApp (EVar "ifaceIndexText") (EFieldAccess (EVar "outputs") "doIfaceExports")))) (EApp (EApp (EVar "map") (EApp (EVar "optionOr") (ELit (LString "")))) (EVar "rows"))))) (EVar "None")))))
(DTypeSig false "declaresInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresInterface" ((PRec "DInterface" () false)) (EVar "True"))
(DFunDef false "declaresInterface" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declaresInterface") (EVar "d")))
(DFunDef false "declaresInterface" (PWild) (EVar "False"))
(DTypeSig false "ifaceIndexText" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyCon "String")))
(DFunDef false "ifaceIndexText" ((PVar "idx")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (EApp (EApp (EVar "ifaceRowsText") (EVar "mid")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "idx"))))) (EApp (EVar "omKeys") (EVar "idx")))))
(DTypeSig false "ifaceRowsText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyCon "String"))))
(DFunDef false "ifaceRowsText" ((PVar "mid") (PVar "rows")) (EApp (EVar "stringConcat") (EBinOp "::" (EApp (EVar "lenKey") (EVar "mid")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "fst") (EVar "row"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "joinNl") (EApp (EVar "snd") (EVar "row")))))) (ELit (LString ""))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "rows"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedModule" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omKeys" false) (mem "omRestrict" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "anyList" false) (mem "allList" false) (mem "filterList" false) (mem "lenKey" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DData Private "PassKey" () ((variant "PassKey" (ConNamed (field "pkGraph" (TyCon "String")) (field "pkPath" (TyCon "String")) (field "pkSource" (TyCon "String")) (field "pkImports" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))) ())
(DImpl true "Eq" ((TyCon "PassKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PassKey" ((rf "pkGraph" (PVar "$der$a0")) (rf "pkPath" (PVar "$der$a1")) (rf "pkSource" (PVar "$der$a2")) (rf "pkImports" (PVar "$der$a3"))) false) (PRec "PassKey" ((rf "pkGraph" (PVar "$der$b0")) (rf "pkPath" (PVar "$der$b1")) (rf "pkSource" (PVar "$der$b2")) (rf "pkImports" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DData Public "PassEntry" ("a") ((variant "PassEntry" (ConNamed (field "peKey" (TyCon "PassKey")) (field "peIdentity" (TyCon "Int")) (field "peDiags" (TyApp (TyCon "List") (TyCon "Diag"))) (field "peValue" (TyVar "a"))))) ())
(DData Private "PassCaches" () ((variant "PassCaches" (ConNamed (field "pcResolve" (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyCon "ResolvedModule")))) (field "pcFold" (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyCon "ModuleExports")))) (field "pcSerial" (TyCon "Int"))))) ())
(DTypeSig false "passCacheRef" (TyApp (TyCon "Ref") (TyCon "PassCaches")))
(DFunDef false "passCacheRef" () (EApp (EVar "Ref") (EApp (EVar "emptyPassCaches") (ELit LUnit))))
(DTypeSig false "emptyPassCaches" (TyFun (TyCon "Unit") (TyCon "PassCaches")))
(DFunDef false "emptyPassCaches" (PWild) (ERecordCreate "PassCaches" ((fa "pcResolve" (EVar "omEmpty")) (fa "pcFold" (EVar "omEmpty")) (fa "pcSerial" (ELit (LInt 0))))))
(DData Public "PassSlot" ("a") ((variant "PassSlot" (ConNamed (field "slotEntries" (TyFun (TyCon "PassCaches") (TyApp (TyCon "OrdMap") (TyApp (TyCon "PassEntry") (TyVar "a"))))) (field "slotKeep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "PassEntry") (TyVar "a")) (TyFun (TyCon "PassCaches") (TyCon "PassCaches")))))))) ())
(DTypeSig true "resolveSlot" (TyApp (TyCon "PassSlot") (TyCon "ResolvedModule")))
(DFunDef false "resolveSlot" () (ERecordCreate "PassSlot" ((fa "slotEntries" (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcResolve"))) (fa "slotKeep" (ELam ((PVar "mid") (PVar "entry") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "pcResolve" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "c") "pcResolve"))))))))))
(DTypeSig true "foldSlot" (TyApp (TyCon "PassSlot") (TyCon "ModuleExports")))
(DFunDef false "foldSlot" () (ERecordCreate "PassSlot" ((fa "slotEntries" (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcFold"))) (fa "slotKeep" (ELam ((PVar "mid") (PVar "entry") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "pcFold" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "c") "pcFold"))))))))))
(DTypeSig true "retainPassEntries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))
(DFunDef false "retainPassEntries" ((PVar "mids")) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "passCacheRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (ERecordUpdate (EVar "c") ((fa "pcResolve" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "c") "pcResolve"))) (fa "pcFold" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "c") "pcFold")))))))))
(DTypeSig true "clearProjectPassEntries" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearProjectPassEntries" ((PLit LUnit)) (EApp (EVar "retainPassEntries") (EListLit)))
(DTypeSig false "keepPassEntry" (TyFun (TyApp (TyCon "PassSlot") (TyVar "a")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "PassEntry") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "keepPassEntry" ((PVar "slot") (PVar "mid") (PVar "entry")) (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (EApp (EApp (EApp (EFieldAccess (EVar "slot") "slotKeep") (EVar "mid")) (EVar "entry")) (EFieldAccess (EVar "passCacheRef") "value"))))
(DTypeSig true "keptEntry" (TyFun (TyApp (TyCon "PassSlot") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "PassEntry") (TyVar "a"))))))
(DFunDef false "keptEntry" ((PVar "slot") (PVar "mid")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EApp (EFieldAccess (EVar "slot") "slotEntries") (EFieldAccess (EVar "passCacheRef") "value"))))
(DTypeSig false "freshPassIdentity" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "freshPassIdentity" (PWild) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "passCacheRef") "value")) (DoLet false false (PVar "next") (EBinOp "+" (EFieldAccess (EVar "c") "pcSerial") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "passCacheRef")) (ERecordUpdate (EVar "c") ((fa "pcSerial" (EVar "next")))))) (DoExpr (EVar "next"))))
(DTypeSig true "servedPass" (TyFun (TyApp (TyCon "PassSlot") (TyVar "a")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyVar "a")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyVar "a") (TyApp (TyCon "Option") (TyCon "Int"))))))))))
(DFunDef false "servedPass" (PWild (PCon "None") PWild PWild (PVar "compute")) (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EVar "None")))))
(DFunDef false "servedPass" ((PVar "slot") (PCon "Some" (PVar "g")) (PVar "ids") (PTuple (PVar "mid") (PVar "path") (PVar "prog")) (PVar "compute")) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EApp (EVar "Some") (EApp (EVar "freshPassIdentity") (ELit LUnit))))))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoLet false false (PVar "key") (ERecordCreate "PassKey" ((fa "pkGraph" (EVar "g")) (fa "pkPath" (EVar "path")) (fa "pkSource" (EVar "src")) (fa "pkImports" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "ids")))) (EApp (EVar "useModuleIds") (EVar "prog"))))))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "keptEntry") (EVar "slot")) (EVar "mid"))) (ELam ((PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EVar "e") "peKey") (EVar "key")) (EApp (EVar "Some") (EVar "e")) (EVar "None"))))) (DoExpr (EMatch (EVar "hit") (arm (PCon "Some" (PVar "e")) () (ETuple (EFieldAccess (EVar "e") "peDiags") (EFieldAccess (EVar "e") "peValue") (EApp (EVar "Some") (EFieldAccess (EVar "e") "peIdentity")))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "diags") (PVar "value")) (EApp (EVar "compute") (ELit LUnit))) (DoLet false false (PVar "ident") (EApp (EVar "freshPassIdentity") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "keepPassEntry") (EVar "slot")) (EVar "mid")) (ERecordCreate "PassEntry" ((fa "peKey" (EVar "key")) (fa "peIdentity" (EVar "ident")) (fa "peDiags" (EVar "diags")) (fa "peValue" (EVar "value")))))) (DoExpr (ETuple (EVar "diags") (EVar "value") (EApp (EVar "Some") (EVar "ident"))))))))))))
(DTypeSig true "foldGraphPart" (TyFun (TyCon "String") (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "foldGraphPart" ((PVar "chainFull") (PVar "outputs") (PVar "mods") (PVar "count") (PVar "pool")) (EBlock (DoLet false false (PVar "declarers") (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "mid") PWild PWild)) (EApp (EApp (EVar "anyList") (EVar "declaresInterface")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "pool")))))) (EVar "mods"))) (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "path") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "path")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "src")))) (ELit (LString ""))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))) (EVar "declarers"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isSome")) (EVar "rows")) (EApp (EVar "Some") (EApp (EVar "joinNl") (EBinOp "++" (EListLit (EApp (EVar "lenKey") (EVar "chainFull")) (EApp (EVar "lenKey") (EApp (EVar "intToString") (EDictApp "count"))) (EApp (EVar "lenKey") (EApp (EVar "ifaceIndexText") (EFieldAccess (EVar "outputs") "doIfaceExports")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "optionOr") (ELit (LString "")))) (EVar "rows"))))) (EVar "None")))))
(DTypeSig false "declaresInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresInterface" ((PRec "DInterface" () false)) (EVar "True"))
(DFunDef false "declaresInterface" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declaresInterface") (EVar "d")))
(DFunDef false "declaresInterface" (PWild) (EVar "False"))
(DTypeSig false "ifaceIndexText" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyCon "String")))
(DFunDef false "ifaceIndexText" ((PVar "idx")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (EApp (EApp (EVar "ifaceRowsText") (EVar "mid")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "idx"))))) (EApp (EVar "omKeys") (EVar "idx")))))
(DTypeSig false "ifaceRowsText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyCon "String"))))
(DFunDef false "ifaceRowsText" ((PVar "mid") (PVar "rows")) (EApp (EVar "stringConcat") (EBinOp "::" (EApp (EVar "lenKey") (EVar "mid")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "fst") (EVar "row"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "joinNl") (EApp (EVar "snd") (EVar "row")))))) (ELit (LString ""))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "rows"))))))
