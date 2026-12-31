# META
source_lines=254
stages=DESUGAR,MARK
# SOURCE
-- tc_slot_tables: the tables that answer a name's predicate slots: by name and defining
-- module over a run's modules (`FunSlotTable`, `QualTable`) and by name within one module
-- (`PredicateSlotIndex`).  Pure operations; the cells that hold the tables are `tc_types`'s.
--
-- Closure rule: `tc_slots` is the one `tc_*` module this may import.

import types.tc_slots.{PredicateSlotArgs(..), PredicateSlot(..)}
import support.ordmap.{
  OrdMap, omDelete, omEmpty, omFromPairs, omHasKey, omInsert, omKeys, omLookup,
  omMapValues
}
import support.util.{reverseL}
import map.{entries}

-- [slots] with their argument vectors dropped, as the bare cross-module table stores
-- them: a vector from a different same-named definer is worse than none.
export
predicateSlotsWithoutArgs : List PredicateSlot -> List PredicateSlot
predicateSlotsWithoutArgs slots =
  map
    (s => PredicateSlot {
      psIface = s.psIface,
      psArgs = PSArgsUnknown,
      psBoundIds = s.psBoundIds,
    })
    slots

-- [entry] with its slots' vectors dropped; an entry that carries none is returned as it is.
export
predicateSlotRowWithoutArgs : (a, List PredicateSlot) -> (a, List PredicateSlot)
predicateSlotRowWithoutArgs entry =
  if any slotCarriesArgs (snd entry) then
    (fst entry, predicateSlotsWithoutArgs (snd entry))
  else
    entry

slotCarriesArgs : PredicateSlot -> Bool
slotCarriesArgs s = match s.psArgs
  PSArgsKnown _ => True
  PSArgsUnknown => False

-- The bare cross-module function-slot table (`CrossRun.crossModuleFunPredicateSlotsRef`):
-- its rows, newest first and stripped of their vectors, which a module's seed and an
-- interface's prefix read, and the first-wins index over those rows, which lookups
-- read.  A row's slot sequence is decided once, where the row is written
-- (`setFunConstraintEntry`), so a module takes every row it was seeded with as it is.
-- Built only by `funSlotTableOf`, `funSlotTablePrepend`, `funSlotTableAfterModule` and
-- `funSlotTableWithout`, each of which keeps `fstFirst` the first-wins index of `fstRows`.
export data FunSlotTable = FunSlotTable {
  fstRows : List (String, List PredicateSlot),
  fstFirst : OrdMap (List PredicateSlot),
}

-- A table over [rows], which come from outside a module pass (the prelude interface,
-- or nothing).
export
funSlotTableOf : List (String, List PredicateSlot) -> FunSlotTable
funSlotTableOf rows = funSlotTablePrepend rows funSlotTableEmpty

funSlotTableEmpty : FunSlotTable
funSlotTableEmpty = FunSlotTable { fstRows = [], fstFirst = omEmpty }

-- [t] with [front] in front of its rows, as a served module interface replays them.
export
funSlotTablePrepend : List (String, List PredicateSlot) ->
  FunSlotTable ->
  FunSlotTable
funSlotTablePrepend front t =
  let rows = map predicateSlotRowWithoutArgs front
  { t |
    fstRows = rows ++ t.fstRows,
    fstFirst = omFromPairs (reverseL rows) t.fstFirst,
  }

-- [t] without the names [dropped] answers for: their rows leave the list and
-- their entries leave the index.
export
funSlotTableWithout : (String -> Bool) -> FunSlotTable -> FunSlotTable
funSlotTableWithout dropped t =
  match filter (row => dropped (fst row)) t.fstRows
    [] => t
    gone => { t |
      fstRows = filter (row => not (dropped (fst row))) t.fstRows,
      fstFirst = fold (index row => omDelete (fst row) index) t.fstFirst gone,
    }

-- [t] after one module's pass, whose table is now [rows], stripped: the module's own
-- rows, the first of each name in [own], in front.  Every name the module did not
-- write keeps its first row.
export
funSlotTableAfterModule : List (String, List PredicateSlot) ->
  OrdMap (List PredicateSlot) ->
  FunSlotTable ->
  FunSlotTable
funSlotTableAfterModule rows own t = FunSlotTable {
  fstRows = rows,
  fstFirst =
    omFromPairs (entries (omMapValues predicateSlotsWithoutArgs own)) t.fstFirst,
}

export
funSlotRows : FunSlotTable -> List (String, List PredicateSlot)
funSlotRows t = t.fstRows

-- The rows of [t] whose names are in [names], in order; no row when no name is.
export
funSlotRowsNamed : OrdMap Unit ->
  FunSlotTable ->
  List (String, List PredicateSlot)
funSlotRowsNamed names t =
  if any (n => omHasKey n t.fstFirst) (omKeys names) then
    filter (e => omHasKey (fst e) names) t.fstRows
  else
    []

-- Rows of the drive's modules, each under the module that defines its name and the name,
-- newest first: the rows as one list, which an interface's prefix reads, and the same
-- rows filed under their module.  A module asks for rows of the modules it imports and
-- for its own, so no read walks the whole graph's.
export data QualTable a = QualTable {
  qtRows : List ((String, String), a),
  qtModules : OrdMap (QualModule a),
}

-- One module's rows, newest first, in one list and by name.
data QualModule a = QualModule {
  qmRows : List (String, a),
  qmNamed : OrdMap (List a),
}

export
qualEmpty : QualTable a
qualEmpty = QualTable { qtRows = [], qtModules = omEmpty }

export
qualTableOf : List ((String, String), a) -> QualTable a
qualTableOf rows = qualPrepend rows qualEmpty

-- [t] with [front] in front of its rows.
export
qualPrepend : List ((String, String), a) -> QualTable a -> QualTable a
qualPrepend [] t = t
qualPrepend front t = QualTable {
  qtRows = front ++ t.qtRows,
  qtModules = fold fileQualRow t.qtModules (reverseL front),
}

fileQualRow : OrdMap (QualModule a) ->
  ((String, String), a) ->
  OrdMap (QualModule a)
fileQualRow modules ((mid, name), payload) =
  let known =
    optionOrElse
      (_ => QualModule { qmRows = [], qmNamed = omEmpty })
      (omLookup mid modules)
  omInsert
    mid
    QualModule {
      qmRows = (name, payload) :: known.qmRows,
      qmNamed =
        omInsert
          name
          (payload :: optionOr [] (omLookup name known.qmNamed))
          known.qmNamed,
    }
    modules

export
qualRows : QualTable a -> List ((String, String), a)
qualRows t = t.qtRows

-- The rows of module [mid].
export
qualModuleRows : String -> QualTable a -> List (String, a)
qualModuleRows mid t = match omLookup mid t.qtModules
  Some m => m.qmRows
  None => []

-- The rows of the name [name] of module [mid].
export
qualRowsAt : String -> String -> QualTable a -> List a
qualRowsAt mid name t = match omLookup mid t.qtModules
  Some m => optionOr [] (omLookup name m.qmNamed)
  None => []

-- The first-wins index a module's lookups read over its `funPredicateSlotsRef`: the
-- module's own rows (the list's leading `psxOwnRows`) over the rows of the cross-module
-- table it was seeded from, which answers no name in `psxMasked` (the names the module
-- declares, see `selfDeclArities`).  A lookup answers what a first-match scan of the
-- list answers.
export data PredicateSlotIndex = PredicateSlotIndex {
  psxOwn : OrdMap (List PredicateSlot),
  psxOwnRows : Int,
  psxMasked : OrdMap Unit,
  psxBase : FunSlotTable,
}

-- The index of [rows] alone.
export
predicateSlotIndexOf : List (String, List PredicateSlot) -> PredicateSlotIndex
predicateSlotIndexOf rows =
  (predicateSlotSeed rows omEmpty funSlotTableEmpty).pssIndex

-- What `predicateSlotSeed` returns: the seeded rows and the index that answers for them.
public export data PredicateSlotSeed = PredicateSlotSeed {
  pssRows : List (String, List PredicateSlot),
  pssIndex : PredicateSlotIndex,
}

-- The list [own] in front of [base]'s rows whose names [masked] lacks, and its index.
export
predicateSlotSeed : List (String, List PredicateSlot) ->
  OrdMap Unit ->
  FunSlotTable ->
  PredicateSlotSeed
predicateSlotSeed own masked base =
  let rows =
    if any (n => omHasKey n base.fstFirst) (omKeys masked) then
      filter (e => not (omHasKey (fst e) masked)) base.fstRows
    else
      base.fstRows
  let index = PredicateSlotIndex {
    psxOwn = omFromPairs (reverseL own) omEmpty,
    psxOwnRows = length own,
    psxMasked = masked,
    psxBase = base,
  }
  PredicateSlotSeed { pssRows = own ++ rows, pssIndex = index }

export
predicateSlotIndexLookup : String ->
  PredicateSlotIndex ->
  Option (List PredicateSlot)
predicateSlotIndexLookup k x = orElseWith (omLookup k x.psxOwn) (_ =>
  if omHasKey k x.psxMasked then None else omLookup k x.psxBase.fstFirst)

-- [x] with a row for [k] in front of every other.
export
predicateSlotIndexInsert : String ->
  List PredicateSlot ->
  PredicateSlotIndex ->
  PredicateSlotIndex
predicateSlotIndexInsert k slots x =
  { x | psxOwn = omInsert k slots x.psxOwn, psxOwnRows = x.psxOwnRows + 1 }

-- How many leading rows of the list [x] indexes are the module's own.
export
predicateSlotIndexOwnRows : PredicateSlotIndex -> Int
predicateSlotIndexOwnRows x = x.psxOwnRows

-- The module's own first rows.
export
predicateSlotIndexOwn : PredicateSlotIndex -> OrdMap (List PredicateSlot)
predicateSlotIndexOwn x = x.psxOwn
# DESUGAR
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlotArgs" true) (mem "PredicateSlot" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("map") ((mem "entries" false))))
(DTypeSig true "predicateSlotsWithoutArgs" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "predicateSlotsWithoutArgs" ((PVar "slots")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ERecordCreate "PredicateSlot" ((fa "psIface" (EFieldAccess (EVar "s") "psIface")) (fa "psArgs" (EVar "PSArgsUnknown")) (fa "psBoundIds" (EFieldAccess (EVar "s") "psBoundIds")))))) (EVar "slots")))
(DTypeSig true "predicateSlotRowWithoutArgs" (TyFun (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "predicateSlotRowWithoutArgs" ((PVar "entry")) (EIf (EApp (EApp (EVar "any") (EVar "slotCarriesArgs")) (EApp (EVar "snd") (EVar "entry"))) (ETuple (EApp (EVar "fst") (EVar "entry")) (EApp (EVar "predicateSlotsWithoutArgs") (EApp (EVar "snd") (EVar "entry")))) (EVar "entry")))
(DTypeSig false "slotCarriesArgs" (TyFun (TyCon "PredicateSlot") (TyCon "Bool")))
(DFunDef false "slotCarriesArgs" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psArgs") (arm (PCon "PSArgsKnown" PWild) () (EVar "True")) (arm (PCon "PSArgsUnknown") () (EVar "False"))))
(DData Abstract "FunSlotTable" () ((variant "FunSlotTable" (ConNamed (field "fstRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "fstFirst" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))) ())
(DTypeSig true "funSlotTableOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "FunSlotTable")))
(DFunDef false "funSlotTableOf" ((PVar "rows")) (EApp (EApp (EVar "funSlotTablePrepend") (EVar "rows")) (EVar "funSlotTableEmpty")))
(DTypeSig false "funSlotTableEmpty" (TyCon "FunSlotTable"))
(DFunDef false "funSlotTableEmpty" () (ERecordCreate "FunSlotTable" ((fa "fstRows" (EListLit)) (fa "fstFirst" (EVar "omEmpty")))))
(DTypeSig true "funSlotTablePrepend" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable"))))
(DFunDef false "funSlotTablePrepend" ((PVar "front") (PVar "t")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EVar "predicateSlotRowWithoutArgs")) (EVar "front"))) (DoExpr (ERecordUpdate (EVar "t") ((fa "fstRows" (EBinOp "++" (EVar "rows") (EFieldAccess (EVar "t") "fstRows"))) (fa "fstFirst" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "rows"))) (EFieldAccess (EVar "t") "fstFirst"))))))))
(DTypeSig true "funSlotTableWithout" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable"))))
(DFunDef false "funSlotTableWithout" ((PVar "dropped") (PVar "t")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EVar "dropped") (EApp (EVar "fst") (EVar "row"))))) (EFieldAccess (EVar "t") "fstRows")) (arm (PList) () (EVar "t")) (arm (PVar "gone") () (ERecordUpdate (EVar "t") ((fa "fstRows" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "dropped") (EApp (EVar "fst") (EVar "row")))))) (EFieldAccess (EVar "t") "fstRows"))) (fa "fstFirst" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "index") (PVar "row")) (EApp (EApp (EVar "omDelete") (EApp (EVar "fst") (EVar "row"))) (EVar "index")))) (EFieldAccess (EVar "t") "fstFirst")) (EVar "gone"))))))))
(DTypeSig true "funSlotTableAfterModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable")))))
(DFunDef false "funSlotTableAfterModule" ((PVar "rows") (PVar "own") (PVar "t")) (ERecordCreate "FunSlotTable" ((fa "fstRows" (EVar "rows")) (fa "fstFirst" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "entries") (EApp (EApp (EVar "omMapValues") (EVar "predicateSlotsWithoutArgs")) (EVar "own")))) (EFieldAccess (EVar "t") "fstFirst"))))))
(DTypeSig true "funSlotRows" (TyFun (TyCon "FunSlotTable") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "funSlotRows" ((PVar "t")) (EFieldAccess (EVar "t") "fstRows"))
(DTypeSig true "funSlotRowsNamed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "funSlotRowsNamed" ((PVar "names") (PVar "t")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "t") "fstFirst")))) (EApp (EVar "omKeys") (EVar "names"))) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "names")))) (EFieldAccess (EVar "t") "fstRows")) (EListLit)))
(DData Abstract "QualTable" ("a") ((variant "QualTable" (ConNamed (field "qtRows" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")))) (field "qtModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))))))) ())
(DData Private "QualModule" ("a") ((variant "QualModule" (ConNamed (field "qmRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))) (field "qmNamed" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))))))) ())
(DTypeSig true "qualEmpty" (TyApp (TyCon "QualTable") (TyVar "a")))
(DFunDef false "qualEmpty" () (ERecordCreate "QualTable" ((fa "qtRows" (EListLit)) (fa "qtModules" (EVar "omEmpty")))))
(DTypeSig true "qualTableOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyApp (TyCon "QualTable") (TyVar "a"))))
(DFunDef false "qualTableOf" ((PVar "rows")) (EApp (EApp (EVar "qualPrepend") (EVar "rows")) (EVar "qualEmpty")))
(DTypeSig true "qualPrepend" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "QualTable") (TyVar "a")))))
(DFunDef false "qualPrepend" ((PList) (PVar "t")) (EVar "t"))
(DFunDef false "qualPrepend" ((PVar "front") (PVar "t")) (ERecordCreate "QualTable" ((fa "qtRows" (EBinOp "++" (EVar "front") (EFieldAccess (EVar "t") "qtRows"))) (fa "qtModules" (EApp (EApp (EApp (EVar "fold") (EVar "fileQualRow")) (EFieldAccess (EVar "t") "qtModules")) (EApp (EVar "reverseL") (EVar "front")))))))
(DTypeSig false "fileQualRow" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))) (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))))))
(DFunDef false "fileQualRow" ((PVar "modules") (PTuple (PTuple (PVar "mid") (PVar "name")) (PVar "payload"))) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (ERecordCreate "QualModule" ((fa "qmRows" (EListLit)) (fa "qmNamed" (EVar "omEmpty")))))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "modules")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ERecordCreate "QualModule" ((fa "qmRows" (EBinOp "::" (ETuple (EVar "name") (EVar "payload")) (EFieldAccess (EVar "known") "qmRows"))) (fa "qmNamed" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "payload") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "known") "qmNamed"))))) (EFieldAccess (EVar "known") "qmNamed")))))) (EVar "modules")))))
(DTypeSig true "qualRows" (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")))))
(DFunDef false "qualRows" ((PVar "t")) (EFieldAccess (EVar "t") "qtRows"))
(DTypeSig true "qualModuleRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "qualModuleRows" ((PVar "mid") (PVar "t")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "t") "qtModules")) (arm (PCon "Some" (PVar "m")) () (EFieldAccess (EVar "m") "qmRows")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "qualRowsAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "qualRowsAt" ((PVar "mid") (PVar "name") (PVar "t")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "t") "qtModules")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "m") "qmNamed")))) (arm (PCon "None") () (EListLit))))
(DData Abstract "PredicateSlotIndex" () ((variant "PredicateSlotIndex" (ConNamed (field "psxOwn" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (field "psxOwnRows" (TyCon "Int")) (field "psxMasked" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "psxBase" (TyCon "FunSlotTable"))))) ())
(DTypeSig true "predicateSlotIndexOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "PredicateSlotIndex")))
(DFunDef false "predicateSlotIndexOf" ((PVar "rows")) (EFieldAccess (EApp (EApp (EApp (EVar "predicateSlotSeed") (EVar "rows")) (EVar "omEmpty")) (EVar "funSlotTableEmpty")) "pssIndex"))
(DData Public "PredicateSlotSeed" () ((variant "PredicateSlotSeed" (ConNamed (field "pssRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "pssIndex" (TyCon "PredicateSlotIndex"))))) ())
(DTypeSig true "predicateSlotSeed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "PredicateSlotSeed")))))
(DFunDef false "predicateSlotSeed" ((PVar "own") (PVar "masked") (PVar "base")) (EBlock (DoLet false false (PVar "rows") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "base") "fstFirst")))) (EApp (EVar "omKeys") (EVar "masked"))) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "masked"))))) (EFieldAccess (EVar "base") "fstRows")) (EFieldAccess (EVar "base") "fstRows"))) (DoLet false false (PVar "index") (ERecordCreate "PredicateSlotIndex" ((fa "psxOwn" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "own"))) (EVar "omEmpty"))) (fa "psxOwnRows" (EApp (EVar "length") (EVar "own"))) (fa "psxMasked" (EVar "masked")) (fa "psxBase" (EVar "base"))))) (DoExpr (ERecordCreate "PredicateSlotSeed" ((fa "pssRows" (EBinOp "++" (EVar "own") (EVar "rows"))) (fa "pssIndex" (EVar "index")))))))
(DTypeSig true "predicateSlotIndexLookup" (TyFun (TyCon "String") (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "predicateSlotIndexLookup" ((PVar "k") (PVar "x")) (EApp (EApp (EVar "orElseWith") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "x") "psxOwn"))) (ELam (PWild) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EFieldAccess (EVar "x") "psxMasked")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EFieldAccess (EVar "x") "psxBase") "fstFirst"))))))
(DTypeSig true "predicateSlotIndexInsert" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyCon "PredicateSlotIndex") (TyCon "PredicateSlotIndex")))))
(DFunDef false "predicateSlotIndexInsert" ((PVar "k") (PVar "slots") (PVar "x")) (ERecordUpdate (EVar "x") ((fa "psxOwn" (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "slots")) (EFieldAccess (EVar "x") "psxOwn"))) (fa "psxOwnRows" (EBinOp "+" (EFieldAccess (EVar "x") "psxOwnRows") (ELit (LInt 1)))))))
(DTypeSig true "predicateSlotIndexOwnRows" (TyFun (TyCon "PredicateSlotIndex") (TyCon "Int")))
(DFunDef false "predicateSlotIndexOwnRows" ((PVar "x")) (EFieldAccess (EVar "x") "psxOwnRows"))
(DTypeSig true "predicateSlotIndexOwn" (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "predicateSlotIndexOwn" ((PVar "x")) (EFieldAccess (EVar "x") "psxOwn"))
# MARK
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlotArgs" true) (mem "PredicateSlot" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("map") ((mem "entries" false))))
(DTypeSig true "predicateSlotsWithoutArgs" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "predicateSlotsWithoutArgs" ((PVar "slots")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ERecordCreate "PredicateSlot" ((fa "psIface" (EFieldAccess (EVar "s") "psIface")) (fa "psArgs" (EVar "PSArgsUnknown")) (fa "psBoundIds" (EFieldAccess (EVar "s") "psBoundIds")))))) (EVar "slots")))
(DTypeSig true "predicateSlotRowWithoutArgs" (TyFun (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "predicateSlotRowWithoutArgs" ((PVar "entry")) (EIf (EApp (EApp (EDictApp "any") (EVar "slotCarriesArgs")) (EApp (EVar "snd") (EVar "entry"))) (ETuple (EApp (EVar "fst") (EVar "entry")) (EApp (EVar "predicateSlotsWithoutArgs") (EApp (EVar "snd") (EVar "entry")))) (EVar "entry")))
(DTypeSig false "slotCarriesArgs" (TyFun (TyCon "PredicateSlot") (TyCon "Bool")))
(DFunDef false "slotCarriesArgs" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psArgs") (arm (PCon "PSArgsKnown" PWild) () (EVar "True")) (arm (PCon "PSArgsUnknown") () (EVar "False"))))
(DData Abstract "FunSlotTable" () ((variant "FunSlotTable" (ConNamed (field "fstRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "fstFirst" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))) ())
(DTypeSig true "funSlotTableOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "FunSlotTable")))
(DFunDef false "funSlotTableOf" ((PVar "rows")) (EApp (EApp (EVar "funSlotTablePrepend") (EVar "rows")) (EVar "funSlotTableEmpty")))
(DTypeSig false "funSlotTableEmpty" (TyCon "FunSlotTable"))
(DFunDef false "funSlotTableEmpty" () (ERecordCreate "FunSlotTable" ((fa "fstRows" (EListLit)) (fa "fstFirst" (EVar "omEmpty")))))
(DTypeSig true "funSlotTablePrepend" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable"))))
(DFunDef false "funSlotTablePrepend" ((PVar "front") (PVar "t")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EVar "predicateSlotRowWithoutArgs")) (EVar "front"))) (DoExpr (ERecordUpdate (EVar "t") ((fa "fstRows" (EBinOp "++" (EVar "rows") (EFieldAccess (EVar "t") "fstRows"))) (fa "fstFirst" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "rows"))) (EFieldAccess (EVar "t") "fstFirst"))))))))
(DTypeSig true "funSlotTableWithout" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable"))))
(DFunDef false "funSlotTableWithout" ((PVar "dropped") (PVar "t")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EVar "dropped") (EApp (EVar "fst") (EVar "row"))))) (EFieldAccess (EVar "t") "fstRows")) (arm (PList) () (EVar "t")) (arm (PVar "gone") () (ERecordUpdate (EVar "t") ((fa "fstRows" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "dropped") (EApp (EVar "fst") (EVar "row")))))) (EFieldAccess (EVar "t") "fstRows"))) (fa "fstFirst" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "index") (PVar "row")) (EApp (EApp (EVar "omDelete") (EApp (EVar "fst") (EVar "row"))) (EMethodRef "index")))) (EFieldAccess (EVar "t") "fstFirst")) (EVar "gone"))))))))
(DTypeSig true "funSlotTableAfterModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable")))))
(DFunDef false "funSlotTableAfterModule" ((PVar "rows") (PVar "own") (PVar "t")) (ERecordCreate "FunSlotTable" ((fa "fstRows" (EVar "rows")) (fa "fstFirst" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "entries") (EApp (EApp (EVar "omMapValues") (EVar "predicateSlotsWithoutArgs")) (EVar "own")))) (EFieldAccess (EVar "t") "fstFirst"))))))
(DTypeSig true "funSlotRows" (TyFun (TyCon "FunSlotTable") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "funSlotRows" ((PVar "t")) (EFieldAccess (EVar "t") "fstRows"))
(DTypeSig true "funSlotRowsNamed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "funSlotRowsNamed" ((PVar "names") (PVar "t")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "t") "fstFirst")))) (EApp (EVar "omKeys") (EVar "names"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "names")))) (EFieldAccess (EVar "t") "fstRows")) (EListLit)))
(DData Abstract "QualTable" ("a") ((variant "QualTable" (ConNamed (field "qtRows" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")))) (field "qtModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))))))) ())
(DData Private "QualModule" ("a") ((variant "QualModule" (ConNamed (field "qmRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))) (field "qmNamed" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))))))) ())
(DTypeSig true "qualEmpty" (TyApp (TyCon "QualTable") (TyVar "a")))
(DFunDef false "qualEmpty" () (ERecordCreate "QualTable" ((fa "qtRows" (EListLit)) (fa "qtModules" (EVar "omEmpty")))))
(DTypeSig true "qualTableOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyApp (TyCon "QualTable") (TyVar "a"))))
(DFunDef false "qualTableOf" ((PVar "rows")) (EApp (EApp (EVar "qualPrepend") (EVar "rows")) (EVar "qualEmpty")))
(DTypeSig true "qualPrepend" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "QualTable") (TyVar "a")))))
(DFunDef false "qualPrepend" ((PList) (PVar "t")) (EVar "t"))
(DFunDef false "qualPrepend" ((PVar "front") (PVar "t")) (ERecordCreate "QualTable" ((fa "qtRows" (EBinOp "++" (EVar "front") (EFieldAccess (EVar "t") "qtRows"))) (fa "qtModules" (EApp (EApp (EApp (EMethodRef "fold") (EVar "fileQualRow")) (EFieldAccess (EVar "t") "qtModules")) (EApp (EVar "reverseL") (EVar "front")))))))
(DTypeSig false "fileQualRow" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))) (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))))))
(DFunDef false "fileQualRow" ((PVar "modules") (PTuple (PTuple (PVar "mid") (PVar "name")) (PVar "payload"))) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (ERecordCreate "QualModule" ((fa "qmRows" (EListLit)) (fa "qmNamed" (EVar "omEmpty")))))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "modules")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ERecordCreate "QualModule" ((fa "qmRows" (EBinOp "::" (ETuple (EVar "name") (EVar "payload")) (EFieldAccess (EVar "known") "qmRows"))) (fa "qmNamed" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "payload") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "known") "qmNamed"))))) (EFieldAccess (EVar "known") "qmNamed")))))) (EVar "modules")))))
(DTypeSig true "qualRows" (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")))))
(DFunDef false "qualRows" ((PVar "t")) (EFieldAccess (EVar "t") "qtRows"))
(DTypeSig true "qualModuleRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "qualModuleRows" ((PVar "mid") (PVar "t")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "t") "qtModules")) (arm (PCon "Some" (PVar "m")) () (EFieldAccess (EVar "m") "qmRows")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "qualRowsAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "qualRowsAt" ((PVar "mid") (PVar "name") (PVar "t")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "t") "qtModules")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "m") "qmNamed")))) (arm (PCon "None") () (EListLit))))
(DData Abstract "PredicateSlotIndex" () ((variant "PredicateSlotIndex" (ConNamed (field "psxOwn" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (field "psxOwnRows" (TyCon "Int")) (field "psxMasked" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "psxBase" (TyCon "FunSlotTable"))))) ())
(DTypeSig true "predicateSlotIndexOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "PredicateSlotIndex")))
(DFunDef false "predicateSlotIndexOf" ((PVar "rows")) (EFieldAccess (EApp (EApp (EApp (EVar "predicateSlotSeed") (EVar "rows")) (EVar "omEmpty")) (EVar "funSlotTableEmpty")) "pssIndex"))
(DData Public "PredicateSlotSeed" () ((variant "PredicateSlotSeed" (ConNamed (field "pssRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "pssIndex" (TyCon "PredicateSlotIndex"))))) ())
(DTypeSig true "predicateSlotSeed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "PredicateSlotSeed")))))
(DFunDef false "predicateSlotSeed" ((PVar "own") (PVar "masked") (PVar "base")) (EBlock (DoLet false false (PVar "rows") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "base") "fstFirst")))) (EApp (EVar "omKeys") (EVar "masked"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "masked"))))) (EFieldAccess (EVar "base") "fstRows")) (EFieldAccess (EVar "base") "fstRows"))) (DoLet false false (PVar "index") (ERecordCreate "PredicateSlotIndex" ((fa "psxOwn" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "own"))) (EVar "omEmpty"))) (fa "psxOwnRows" (EApp (EMethodRef "length") (EVar "own"))) (fa "psxMasked" (EVar "masked")) (fa "psxBase" (EVar "base"))))) (DoExpr (ERecordCreate "PredicateSlotSeed" ((fa "pssRows" (EBinOp "++" (EVar "own") (EVar "rows"))) (fa "pssIndex" (EMethodRef "index")))))))
(DTypeSig true "predicateSlotIndexLookup" (TyFun (TyCon "String") (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "predicateSlotIndexLookup" ((PVar "k") (PVar "x")) (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "x") "psxOwn"))) (ELam (PWild) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EFieldAccess (EVar "x") "psxMasked")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EFieldAccess (EVar "x") "psxBase") "fstFirst"))))))
(DTypeSig true "predicateSlotIndexInsert" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyCon "PredicateSlotIndex") (TyCon "PredicateSlotIndex")))))
(DFunDef false "predicateSlotIndexInsert" ((PVar "k") (PVar "slots") (PVar "x")) (ERecordUpdate (EVar "x") ((fa "psxOwn" (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "slots")) (EFieldAccess (EVar "x") "psxOwn"))) (fa "psxOwnRows" (EBinOp "+" (EFieldAccess (EVar "x") "psxOwnRows") (ELit (LInt 1)))))))
(DTypeSig true "predicateSlotIndexOwnRows" (TyFun (TyCon "PredicateSlotIndex") (TyCon "Int")))
(DFunDef false "predicateSlotIndexOwnRows" ((PVar "x")) (EFieldAccess (EVar "x") "psxOwnRows"))
(DTypeSig true "predicateSlotIndexOwn" (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "predicateSlotIndexOwn" ((PVar "x")) (EFieldAccess (EVar "x") "psxOwn"))
