# META
source_lines=184
stages=DESUGAR,MARK
# SOURCE
-- What a lowered unit hands on to the units that see it (`UnitOut`), and what it
-- keeps to itself (`Kept`), which its module's test sibling alone is lowered against.

import map as BM
import frontend.ast.{BinderId(..), Decl(..), noBinderId, unminted}
import frontend.observed_decls.{observedDecls}
import frontend.desugar.{freshBinderId}
import ir.core_ir.{
  exposeBodies, LinkedBinding(..), LinkedRows(..), linkedRowsOf
}
import ir.core_codec.{Reader, Writer, decodeStream, encodeStream, rStr, wStr}
import ir.unit_rows.{
  UnitRows(..),
  bodyBinderIds,
  decodeUnitRows,
  encodeUnitRows,
  renumberUnitRows,
}
import backend.llvm_emit_unit_facts.{
  UnitFacts,
  mergedUnitFacts,
  decodeUnitFacts,
  encodeUnitFacts,
}
import support.ordmap.{
  omEmpty,
  omFromNames,
}
import support.util.{joinNl}
import types.interface_frame.{sha256Hex}
import types.prelude_elab.{mapTreeIds}
import types.runtime_types.{BinderRow}

-- What a unit hands on to the units that see it: its rows and exposed bodies,
-- and what the emitter learned of it.
public export data UnitOut = UnitOut {
  outRows : UnitRows,
  outFacts : UnitFacts,
}

-- The rows a unit that sees the units of [outs], in order, is lowered against.
export
rowsOver : List UnitOut -> LinkedRows
rowsOver outs =
  let rows = map (out => (out : UnitOut).outRows) outs
  exposeBodies
    (linkedRowsOf
      (flatMap (r => (r : UnitRows).urBindings) rows)
      (flatMap (r => (r : UnitRows).urInstances) rows)
      (flatMap (r => (r : UnitRows).urUnfoldings) rows))
    (flatMap (r => (r : UnitRows).urBinds) rows)
    (flatMap (r => (r : UnitRows).urEntries) rows)

-- [rows] as a later process reads them back: every binder takes an id this
-- process has not given out, since the ordinals a stored body carries are
-- those of the process that wrote it.
export
freshened : UnitRows -> UnitRows
freshened rows =
  let ids =
    map (r => (r : BinderRow).brId) rows.urBinders
      ++ bodyBinderIds rows.urBinds rows.urEntries
  let table =
    fold
      (acc (BinderId m n) =>
        if n < 0 || isSome (BM.get n acc) then
          acc
        else
          BM.insert n (freshBinderId m) acc)
      BM.empty
      ids
  renumberUnitRows
    (bid => match bid
      BinderId _ n => optionOr bid (BM.get n table))
    rows

-- [rows] as the store holds them: binder n of the unit, counted as the rows
-- and bodies meet them, has the ordinal n.  The ordinals a lowered unit carries
-- are those of the process that lowered it, and a stored unit's text has to be
-- the same whichever process wrote it (`restDigest`).
export
canonical : UnitRows -> UnitRows
canonical rows =
  let ids =
    map (r => (r : BinderRow).brId) rows.urBinders
      ++ bodyBinderIds rows.urBinds rows.urEntries
  let (table, _) =
    fold
      ((acc, next) (BinderId _ n) =>
        if n < 0 || isSome (BM.get n acc) then
          (acc, next)
        else
          (BM.insert n next acc, next + 1))
      (BM.empty, 0)
      ids
  renumberUnitRows
    (bid => match bid
      BinderId m n => match BM.get n table
        Some ordinal => BinderId m ordinal
        None => bid)
    rows

-- [rows] with no body.
export
bodilessRows : UnitRows -> UnitRows
bodilessRows rows = { rows | urBinds = [], urEntries = [], urBinders = [] }

export
noRows : UnitRows
noRows = UnitRows {
  urBindings = [],
  urInstances = [],
  urUnfoldings = [],
  urBinds = [],
  urEntries = [],
  urBinders = [],
}

-- What the unit of a module holds of the bindings it hides (`hiddenOf`): the
-- row and the emitter facts of each.  A unit that sees the module can name
-- none of them, with two exceptions.  The module's test sibling names every
-- one (`foo_test.mdk` beside `foo.mdk`), and a unit that sees the sibling may
-- take a body from it that does.  Each of those is lowered against this
-- beside what the unit hands on (`privyTo`), and is keyed on all of it
-- (`keptRead`).  So a module has one unit, whether the program holds its
-- sibling or not, and a test of a module is linked from the units its build
-- made.
public export data Kept = Kept {
  keptRows : List LinkedBinding,
  keptFacts : UnitFacts,
}

export
keptText : Kept -> String
keptText kept =
  encodeStream
    "mdkkept1"
    (wKept
      (encodeUnitRows { noRows |
        urBindings = kept.keptRows,
      })
      (encodeUnitFacts kept.keptFacts))

wKept : String -> String -> Writer -> Unit
wKept rowsText factsText w =
  wStr w rowsText
  wStr w factsText

rKept : Reader -> (String, String)
rKept r =
  let rowsText = rStr r
  let factsText = rStr r
  (rowsText, factsText)

export
keptOf : String -> Result String Kept
keptOf text = do
  (rowsText, factsText) <- decodeStream "mdkkept1" rKept text
  rows <- decodeUnitRows rowsText
  facts <- decodeUnitFacts factsText
  Ok Kept { keptRows = rows.urBindings, keptFacts = facts }

-- The digest a unit is keyed on for what the unit of module [mid] keeps,
-- [text], and for the declarations [decls] of the module as its sibling reads
-- them: every one, exported or not.
export
keptDigest : String -> List Decl -> String -> String
keptDigest mid decls text =
  let whole =
    observedDecls
      (omFromNames ["\{mid}_test"] omEmpty)
      mid
      (mapTreeIds (_ => noBinderId) (_ => unminted) decls)
  sha256Hex (joinNl [sha256Hex whole, sha256Hex text])

-- [out], which a unit hands on, with what it keeps.
export
withKept : Kept -> UnitOut -> UnitOut
withKept kept out =
  let rows = out.outRows
  UnitOut {
    outRows = { rows | urBindings = rows.urBindings ++ kept.keptRows },
    outFacts = mergedUnitFacts [out.outFacts, kept.keptFacts],
  }
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Decl" true) (mem "noBinderId" false) (mem "unminted" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "observedDecls" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "freshBinderId" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "exposeBodies" false) (mem "LinkedBinding" true) (mem "LinkedRows" true) (mem "linkedRowsOf" false))))
(DUse false (UseGroup ("ir" "core_codec") ((mem "Reader" false) (mem "Writer" false) (mem "decodeStream" false) (mem "encodeStream" false) (mem "rStr" false) (mem "wStr" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "bodyBinderIds" false) (mem "decodeUnitRows" false) (mem "encodeUnitRows" false) (mem "renumberUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "mergedUnitFacts" false) (mem "decodeUnitFacts" false) (mem "encodeUnitFacts" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false))))
(DData Public "UnitOut" () ((variant "UnitOut" (ConNamed (field "outRows" (TyCon "UnitRows")) (field "outFacts" (TyCon "UnitFacts"))))) ())
(DTypeSig true "rowsOver" (TyFun (TyApp (TyCon "List") (TyCon "UnitOut")) (TyCon "LinkedRows")))
(DFunDef false "rowsOver" ((PVar "outs")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EFieldAccess (EAnnot (EVar "out") (TyCon "UnitOut")) "outRows"))) (EVar "outs"))) (DoExpr (EApp (EApp (EApp (EVar "exposeBodies") (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBindings"))) (EVar "rows"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urInstances"))) (EVar "rows"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urUnfoldings"))) (EVar "rows")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBinds"))) (EVar "rows"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urEntries"))) (EVar "rows"))))))
(DTypeSig true "freshened" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "freshened" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "BinderId" (PVar "m") (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (EVar "acc") (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EApp (EVar "freshBinderId") (EVar "m"))) (EVar "acc"))))) (EVar "BM.empty")) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" PWild (PVar "n")) () (EApp (EApp (EVar "optionOr") (EVar "bid")) (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table"))))))) (EVar "rows")))))
(DTypeSig true "canonical" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "canonical" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PTuple (PVar "table") PWild) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "acc") (PVar "next")) (PCon "BinderId" PWild (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (ETuple (EVar "acc") (EVar "next")) (ETuple (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "next")) (EVar "acc")) (EBinOp "+" (EVar "next") (ELit (LInt 1))))))) (ETuple (EVar "BM.empty") (ELit (LInt 0)))) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" (PVar "m") (PVar "n")) () (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table")) (arm (PCon "Some" (PVar "ordinal")) () (EApp (EApp (EVar "BinderId") (EVar "m")) (EVar "ordinal"))) (arm (PCon "None") () (EVar "bid"))))))) (EVar "rows")))))
(DTypeSig true "bodilessRows" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "bodilessRows" ((PVar "rows")) (ERecordUpdate (EVar "rows") ((fa "urBinds" (EListLit)) (fa "urEntries" (EListLit)) (fa "urBinders" (EListLit)))))
(DTypeSig true "noRows" (TyCon "UnitRows"))
(DFunDef false "noRows" () (ERecordCreate "UnitRows" ((fa "urBindings" (EListLit)) (fa "urInstances" (EListLit)) (fa "urUnfoldings" (EListLit)) (fa "urBinds" (EListLit)) (fa "urEntries" (EListLit)) (fa "urBinders" (EListLit)))))
(DData Public "Kept" () ((variant "Kept" (ConNamed (field "keptRows" (TyApp (TyCon "List") (TyCon "LinkedBinding"))) (field "keptFacts" (TyCon "UnitFacts"))))) ())
(DTypeSig true "keptText" (TyFun (TyCon "Kept") (TyCon "String")))
(DFunDef false "keptText" ((PVar "kept")) (EApp (EApp (EVar "encodeStream") (ELit (LString "mdkkept1"))) (EApp (EApp (EVar "wKept") (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urBindings" (EFieldAccess (EVar "kept") "keptRows")))))) (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "kept") "keptFacts")))))
(DTypeSig false "wKept" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "wKept" ((PVar "rowsText") (PVar "factsText") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "rowsText"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "factsText")))))
(DTypeSig false "rKept" (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "rKept" ((PVar "r")) (EBlock (DoLet false false (PVar "rowsText") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "factsText") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (ETuple (EVar "rowsText") (EVar "factsText")))))
(DTypeSig true "keptOf" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Kept"))))
(DFunDef false "keptOf" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "decodeStream") (ELit (LString "mdkkept1"))) (EVar "rKept")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "rowsText") (PVar "factsText")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeUnitRows") (EVar "rowsText"))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (ELam ((PVar "facts")) (EApp (EVar "Ok") (ERecordCreate "Kept" ((fa "keptRows" (EFieldAccess (EVar "rows") "urBindings")) (fa "keptFacts" (EVar "facts"))))))))))))))
(DTypeSig true "keptDigest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "keptDigest" ((PVar "mid") (PVar "decls") (PVar "text")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EApp (EVar "observedDecls") (EApp (EApp (EVar "omFromNames") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test"))))) (EVar "omEmpty"))) (EVar "mid")) (EApp (EApp (EApp (EVar "mapTreeIds") (ELam (PWild) (EVar "noBinderId"))) (ELam (PWild) (EVar "unminted"))) (EVar "decls")))) (DoExpr (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EApp (EVar "sha256Hex") (EVar "whole")) (EApp (EVar "sha256Hex") (EVar "text"))))))))
(DTypeSig true "withKept" (TyFun (TyCon "Kept") (TyFun (TyCon "UnitOut") (TyCon "UnitOut"))))
(DFunDef false "withKept" ((PVar "kept") (PVar "out")) (EBlock (DoLet false false (PVar "rows") (EFieldAccess (EVar "out") "outRows")) (DoExpr (ERecordCreate "UnitOut" ((fa "outRows" (ERecordUpdate (EVar "rows") ((fa "urBindings" (EBinOp "++" (EFieldAccess (EVar "rows") "urBindings") (EFieldAccess (EVar "kept") "keptRows")))))) (fa "outFacts" (EApp (EVar "mergedUnitFacts") (EListLit (EFieldAccess (EVar "out") "outFacts") (EFieldAccess (EVar "kept") "keptFacts")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Decl" true) (mem "noBinderId" false) (mem "unminted" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "observedDecls" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "freshBinderId" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "exposeBodies" false) (mem "LinkedBinding" true) (mem "LinkedRows" true) (mem "linkedRowsOf" false))))
(DUse false (UseGroup ("ir" "core_codec") ((mem "Reader" false) (mem "Writer" false) (mem "decodeStream" false) (mem "encodeStream" false) (mem "rStr" false) (mem "wStr" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "bodyBinderIds" false) (mem "decodeUnitRows" false) (mem "encodeUnitRows" false) (mem "renumberUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "mergedUnitFacts" false) (mem "decodeUnitFacts" false) (mem "encodeUnitFacts" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false))))
(DData Public "UnitOut" () ((variant "UnitOut" (ConNamed (field "outRows" (TyCon "UnitRows")) (field "outFacts" (TyCon "UnitFacts"))))) ())
(DTypeSig true "rowsOver" (TyFun (TyApp (TyCon "List") (TyCon "UnitOut")) (TyCon "LinkedRows")))
(DFunDef false "rowsOver" ((PVar "outs")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EFieldAccess (EAnnot (EVar "out") (TyCon "UnitOut")) "outRows"))) (EVar "outs"))) (DoExpr (EApp (EApp (EApp (EVar "exposeBodies") (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBindings"))) (EVar "rows"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urInstances"))) (EVar "rows"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urUnfoldings"))) (EVar "rows")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBinds"))) (EVar "rows"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urEntries"))) (EVar "rows"))))))
(DTypeSig true "freshened" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "freshened" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PVar "table") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "BinderId" (PVar "m") (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (EVar "acc") (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EApp (EVar "freshBinderId") (EVar "m"))) (EVar "acc"))))) (EVar "BM.empty")) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" PWild (PVar "n")) () (EApp (EApp (EVar "optionOr") (EVar "bid")) (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table"))))))) (EVar "rows")))))
(DTypeSig true "canonical" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "canonical" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PTuple (PVar "table") PWild) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "acc") (PVar "next")) (PCon "BinderId" PWild (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (ETuple (EVar "acc") (EVar "next")) (ETuple (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "next")) (EVar "acc")) (EBinOp "+" (EVar "next") (ELit (LInt 1))))))) (ETuple (EVar "BM.empty") (ELit (LInt 0)))) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" (PVar "m") (PVar "n")) () (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table")) (arm (PCon "Some" (PVar "ordinal")) () (EApp (EApp (EVar "BinderId") (EVar "m")) (EVar "ordinal"))) (arm (PCon "None") () (EVar "bid"))))))) (EVar "rows")))))
(DTypeSig true "bodilessRows" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "bodilessRows" ((PVar "rows")) (ERecordUpdate (EVar "rows") ((fa "urBinds" (EListLit)) (fa "urEntries" (EListLit)) (fa "urBinders" (EListLit)))))
(DTypeSig true "noRows" (TyCon "UnitRows"))
(DFunDef false "noRows" () (ERecordCreate "UnitRows" ((fa "urBindings" (EListLit)) (fa "urInstances" (EListLit)) (fa "urUnfoldings" (EListLit)) (fa "urBinds" (EListLit)) (fa "urEntries" (EListLit)) (fa "urBinders" (EListLit)))))
(DData Public "Kept" () ((variant "Kept" (ConNamed (field "keptRows" (TyApp (TyCon "List") (TyCon "LinkedBinding"))) (field "keptFacts" (TyCon "UnitFacts"))))) ())
(DTypeSig true "keptText" (TyFun (TyCon "Kept") (TyCon "String")))
(DFunDef false "keptText" ((PVar "kept")) (EApp (EApp (EVar "encodeStream") (ELit (LString "mdkkept1"))) (EApp (EApp (EVar "wKept") (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urBindings" (EFieldAccess (EVar "kept") "keptRows")))))) (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "kept") "keptFacts")))))
(DTypeSig false "wKept" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "wKept" ((PVar "rowsText") (PVar "factsText") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "rowsText"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "factsText")))))
(DTypeSig false "rKept" (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "rKept" ((PVar "r")) (EBlock (DoLet false false (PVar "rowsText") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "factsText") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (ETuple (EVar "rowsText") (EVar "factsText")))))
(DTypeSig true "keptOf" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Kept"))))
(DFunDef false "keptOf" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "decodeStream") (ELit (LString "mdkkept1"))) (EVar "rKept")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "rowsText") (PVar "factsText")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeUnitRows") (EVar "rowsText"))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (ELam ((PVar "facts")) (EApp (EVar "Ok") (ERecordCreate "Kept" ((fa "keptRows" (EFieldAccess (EVar "rows") "urBindings")) (fa "keptFacts" (EVar "facts"))))))))))))))
(DTypeSig true "keptDigest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "keptDigest" ((PVar "mid") (PVar "decls") (PVar "text")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EApp (EVar "observedDecls") (EApp (EApp (EVar "omFromNames") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test"))))) (EVar "omEmpty"))) (EVar "mid")) (EApp (EApp (EApp (EVar "mapTreeIds") (ELam (PWild) (EVar "noBinderId"))) (ELam (PWild) (EVar "unminted"))) (EVar "decls")))) (DoExpr (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EApp (EVar "sha256Hex") (EVar "whole")) (EApp (EVar "sha256Hex") (EVar "text"))))))))
(DTypeSig true "withKept" (TyFun (TyCon "Kept") (TyFun (TyCon "UnitOut") (TyCon "UnitOut"))))
(DFunDef false "withKept" ((PVar "kept") (PVar "out")) (EBlock (DoLet false false (PVar "rows") (EFieldAccess (EVar "out") "outRows")) (DoExpr (ERecordCreate "UnitOut" ((fa "outRows" (ERecordUpdate (EVar "rows") ((fa "urBindings" (EBinOp "++" (EFieldAccess (EVar "rows") "urBindings") (EFieldAccess (EVar "kept") "keptRows")))))) (fa "outFacts" (EApp (EVar "mergedUnitFacts") (EListLit (EFieldAccess (EVar "out") "outFacts") (EFieldAccess (EVar "kept") "keptFacts")))))))))
