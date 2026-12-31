# META
source_lines=323
stages=DESUGAR,MARK
# SOURCE
-- What storing a definition written without parameters reads of the dictionaries it is
-- handed (language-design "Top-level initialisation (L1)", I3 and I6): the facts a
-- module's importers judge a store mention by, and the reading of them through the
-- dictionaries a site passes.
--
-- Closure rule: this module may import `frontend.route`, `frontend.ast` and `support`,
-- and nothing of `types/`: `tc_types` holds its table and the interface codecs its rows.

import frontend.ast.{Route(..)}
import frontend.route.{anyRoute, routeKey, routeWords}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omKeys, omLookup
}

-- What evaluating one definition reads.  [srOwner] is what holds the definition
-- (`valueOwner`, `defaultOwner`, or an impl's dictionary word) and [srMethod] its method,
-- "" for a binding.  [srOutright] tells that its body runs a method of a dictionary it is
-- handed or passes one on to a call, which may read the instance anywhere; [srMethods]
-- are the methods its body only stores.  A definition that has parameters, or that reads
-- none of its dictionaries, has no row.
public export data StoredRow = StoredRow {
  srModule : String,
  srOwner : String,
  srMethod : String,
  srOutright : Bool,
  srMethods : List String,
} deriving (Eq, Debug)

-- The rows of the modules decided so far: by owner and method, by method across the
-- owners that are no binding, and by module.
export data StoredTable = StoredTable {
  stByOwner : OrdMap (OrdMap StoredRow),
  stByMethod : OrdMap (List StoredRow),
  stByModule : OrdMap (List StoredRow),
}

export
emptyStored : StoredTable
emptyStored = StoredTable {
  stByOwner = omEmpty,
  stByMethod = omEmpty,
  stByModule = omEmpty,
}

-- The owner of the top-level binding [n] of module [mid], and of the default bodies of
-- the interface with the key [iface].  No dictionary word is spelled with a space before
-- its first `|`.
export
valueOwner : String -> String -> String
valueOwner mid n = "value \{mid} \{n}"

export
defaultOwner : String -> String
defaultOwner iface = "default \{iface}"

export
addStored : List StoredRow -> StoredTable -> StoredTable
addStored rows table = fold addRow table rows

addRow : StoredTable -> StoredRow -> StoredTable
addRow table row =
  let ofOwner = optionOr omEmpty (omLookup row.srOwner table.stByOwner)
  StoredTable {
    stByOwner =
      omInsert row.srOwner (omInsert row.srMethod row ofOwner) table.stByOwner,
    stByMethod =
      if row.srMethod == "" then
        table.stByMethod
      else
        addTo row.srMethod row table.stByMethod,
    stByModule = addTo row.srModule row table.stByModule,
  }

addTo : String -> a -> OrdMap (List a) -> OrdMap (List a)
addTo k x table = omInsert k (x :: optionOr [] (omLookup k table)) table

export
storedRowsOf : String -> StoredTable -> List StoredRow
storedRowsOf mid table = optionOr [] (omLookup mid table.stByModule)

export
storedRowOf : String -> String -> StoredTable -> Option StoredRow
storedRowOf owner method table = do
  rows <- omLookup owner table.stByOwner
  omLookup method rows

-- The rows of the default bodies of the interface with the key [iface].
export
defaultRowsOf : String -> StoredTable -> List StoredRow
defaultRowsOf iface table =
  let rows = optionOr omEmpty (omLookup (defaultOwner iface) table.stByOwner)
  filterMap (m => omLookup m rows) (omKeys rows)

-- ── reading through dictionaries ────────────────────────────────────────────

-- What a site stores: a method of the first dictionary it passes, or the definition of an
-- owner and method, which it hands every dictionary.
public export data StoredUse = StoredMethod String | StoredOf String String

-- What storing [drAt] definitions reads: a method of an instance's impl by dictionary
-- word, an impl outright, and, of a dictionary that is not solved, its methods by name
-- or the dictionary outright.
public export data DictReads = DictReads {
  drAt : List (String, String),
  drOutright : List String,
  drOpen : List String,
  drOpenOutright : Bool,
}

-- One step of `readsThrough`: a stored method of a dictionary, or a dictionary read
-- outright.
data ReadStep = ReadMethod Route String | ReadOutright Route

-- What storing [use] reads where its site passes [routes].  A method is read at the impl
-- its dictionary's word names, and what that impl's definition stores in turn at the
-- dictionary itself or any of its `requires`: a row does not say which.  [declares]
-- tells whether the interface of a dictionary word declares a method, `None` when that
-- is unknown; a method it does not declare is one of its supers'.  [admit] lets through
-- the rows of the modules the site's own module reaches.
export
readsThrough : StoredTable ->
  (StoredRow -> Bool) ->
  (String -> String -> Option Bool) ->
  StoredUse ->
  List Route ->
  DictReads
readsThrough table admit declares use routes = go start omEmpty noReads
  where
    start = match (use, routes)
      (StoredOf owner m, _) => rowSteps routes (storedRowOf owner m table)
      (StoredMethod m, own :: more) => ReadMethod own m :: moreSteps own m more
      (StoredMethod _, []) => []
    -- The dictionaries of a method's own constraints reach the body the first one names.
    moreSteps _ _ [] = []
    moreSteps (RKey _ word _ _) m more =
      rowSteps more (storedRowOf word m table)
    moreSteps _ m more =
      let (names, outright) = storedMethodReads table admit [m]
      stepsOver more outright names
    go [] _ acc = acc
    go ((ReadOutright r) :: rest) seen acc
      | omHasKey (routeKey r) seen = go rest seen acc
      | otherwise = go rest (omInsert (routeKey r) () seen) { acc |
        drOutright = routeWords [r] ++ acc.drOutright,
        drOpenOutright = acc.drOpenOutright || anyRoute isOpen [r],
      }
    go ((ReadMethod r m) :: rest) seen acc =
      let key = "\{m} \{routeKey r}"
      if omHasKey key seen then
        go rest seen acc
      else
        let seen2 = omInsert key () seen
        match r
          RKey _ word reqs supers =>
            let declared = declares word m
            let above =
              if declared == Some True then
                rest
              else
                map (s => ReadMethod s m) supers ++ rest
            if declared == Some False then
              go above seen2 acc
            else
              go
                (rowSteps (r :: reqs) (storedRowOf word m table) ++ above)
                seen2
                { acc |
                  drAt = (word, m) :: acc.drAt,
                }
          RScalar _ => go rest seen2 acc
          _ => go rest seen2 { acc | drOpen = m :: acc.drOpen }

noReads : DictReads
noReads = DictReads {
  drAt = [],
  drOutright = [],
  drOpen = [],
  drOpenOutright = False,
}

rowSteps : List Route -> Option StoredRow -> List ReadStep
rowSteps _ None = []
rowSteps routes (Some row) = stepsOver routes row.srOutright row.srMethods

stepsOver : List Route -> Bool -> List String -> List ReadStep
stepsOver routes outright methods =
  (if outright then map ReadOutright routes else [])
    ++ flatMap (m => map (r => ReadMethod r m) routes) methods

isOpen : Route -> Bool
isOpen (RKey _ _ _ _) = False
isOpen (RScalar _) = False
isOpen _ = True

-- What storing a method of [methods] may read at a dictionary no instance is known for:
-- the methods, through every impl and default an admitted row is of, and whether one of
-- them reads a dictionary outright.
export
storedMethodReads : StoredTable ->
  (StoredRow -> Bool) ->
  List String ->
  (List String, Bool)
storedMethodReads table admit methods = go methods omEmpty False
  where
    go [] seen outright = (omKeys seen, outright)
    go (m :: rest) seen outright
      | omHasKey m seen = go rest seen outright
      | otherwise =
        let rows = filter admit (optionOr [] (omLookup m table.stByMethod))
        go
          (flatMap (r => r.srMethods) rows ++ rest)
          (omInsert m () seen)
          (outright || any (r => r.srOutright) rows)

-- ── one module's rows ───────────────────────────────────────────────────────

-- One mention a definition's body evaluates: its use, whether the body only stores it,
-- and the dictionaries its site passes, one unsolved where the site's are not known.
public export data StoredRead = StoredRead {
  sdUse : StoredUse,
  sdStored : Bool,
  sdRoutes : List Route,
}

-- A definition without parameters, by owner and method, with what its body evaluates.
public export data StoredDef = StoredDef {
  sdOwner : String,
  sdMethod : String,
  sdReads : List StoredRead,
}

-- [table] with the rows of module [mid]'s [defs].  A definition can store another of the
-- module's, or itself, so a definition is judged again when a row it read has grown.
export
storeModule : String ->
  (StoredRow -> Bool) ->
  (String -> String -> Option Bool) ->
  List StoredDef ->
  StoredTable ->
  StoredTable
storeModule mid admit declares defs before =
  let byKey =
    fold (acc d => omInsert (defKey d.sdOwner d.sdMethod) d acc) omEmpty defs
  let own = settle byKey (omKeys byKey) omEmpty before
  addStored
    (filterMap (d => storedRowOf d.sdOwner d.sdMethod own) (defsOf byKey))
    before
  where
    defsOf byKey = filterMap (k => omLookup k byKey) (omKeys byKey)
    settle _ [] _ table = table
    settle byKey (k :: queue) readers table = match omLookup k byKey
      None => settle byKey queue readers table
      Some d =>
        let old = storedRowOf d.sdOwner d.sdMethod table
        let (row, consulted) = judge mid admit declares table d
        let readers2 =
          fold
            (acc c =>
              omInsert
                c
                (omInsert k () (optionOr omEmpty (omLookup c acc)))
                acc)
            readers
            consulted
        if grew old row then
          let again =
            option [] omKeys (omLookup k readers2)
              ++ option [] omKeys (omLookup (anyKey d.sdMethod) readers2)
          settle byKey (again ++ queue) readers2 (addStored [row] table)
        else
          settle byKey queue readers2 table

defKey : String -> String -> String
defKey owner method = "\{owner} \{method}"

anyKey : String -> String
anyKey method = "any \{method}"

-- Reads only grow with the table, so a row that did not grow is the row it was.
grew : Option StoredRow -> StoredRow -> Bool
grew None row = row.srOutright || not (isEmpty row.srMethods)
grew (Some old) row =
  row.srOutright && not old.srOutright
    || length row.srMethods > length old.srMethods

-- [d]'s row by the rows of [table], and the keys of the rows it was read from.
judge : String ->
  (StoredRow -> Bool) ->
  (String -> String -> Option Bool) ->
  StoredTable ->
  StoredDef ->
  (StoredRow, List String)
judge mid admit declares table d =
  let (names, outright, consulted) =
    fold judgeRead (omEmpty, False, []) d.sdReads
  (
    StoredRow {
      srModule = mid,
      srOwner = d.sdOwner,
      srMethod = d.sdMethod,
      srOutright = outright,
      srMethods = omKeys names,
    },
    consulted,
  )
  where
    judgeRead (names, outright, consulted) read
      | not read.sdStored =
        (names, outright || anyRoute isOpen read.sdRoutes, consulted)
      | otherwise =
        let reads = readsThrough table admit declares read.sdUse read.sdRoutes
        (
          omFromNames reads.drOpen names,
          outright || reads.drOpenOutright,
          consultedBy read reads ++ consulted,
        )

consultedBy : StoredRead -> DictReads -> List String
consultedBy read reads =
  let through = map ((word, m) => defKey word m) reads.drAt
  match read.sdUse
    StoredOf owner m => defKey owner m :: through
    StoredMethod m => anyKey m :: through
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "anyRoute" false) (mem "routeKey" false) (mem "routeWords" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DData Public "StoredRow" () ((variant "StoredRow" (ConNamed (field "srModule" (TyCon "String")) (field "srOwner" (TyCon "String")) (field "srMethod" (TyCon "String")) (field "srOutright" (TyCon "Bool")) (field "srMethods" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "StoredRow")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "StoredRow" ((rf "srModule" (PVar "$der$a0")) (rf "srOwner" (PVar "$der$a1")) (rf "srMethod" (PVar "$der$a2")) (rf "srOutright" (PVar "$der$a3")) (rf "srMethods" (PVar "$der$a4"))) false) (PRec "StoredRow" ((rf "srModule" (PVar "$der$b0")) (rf "srOwner" (PVar "$der$b1")) (rf "srMethod" (PVar "$der$b2")) (rf "srOutright" (PVar "$der$b3")) (rf "srMethods" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "StoredRow")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "StoredRow" ((rf "srModule" (PVar "$der$a0")) (rf "srOwner" (PVar "$der$a1")) (rf "srMethod" (PVar "$der$a2")) (rf "srOutright" (PVar "$der$a3")) (rf "srMethods" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "StoredRow {")) (ELit (LString " srModule = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", srOwner = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", srMethod = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", srOutright = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", srMethods = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Abstract "StoredTable" () ((variant "StoredTable" (ConNamed (field "stByOwner" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "StoredRow")))) (field "stByMethod" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "StoredRow")))) (field "stByModule" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "StoredRow"))))))) ())
(DTypeSig true "emptyStored" (TyCon "StoredTable"))
(DFunDef false "emptyStored" () (ERecordCreate "StoredTable" ((fa "stByOwner" (EVar "omEmpty")) (fa "stByMethod" (EVar "omEmpty")) (fa "stByModule" (EVar "omEmpty")))))
(DTypeSig true "valueOwner" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "valueOwner" ((PVar "mid") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "value ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig true "defaultOwner" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "defaultOwner" ((PVar "iface")) (EBinOp "++" (EBinOp "++" (ELit (LString "default ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ""))))
(DTypeSig true "addStored" (TyFun (TyApp (TyCon "List") (TyCon "StoredRow")) (TyFun (TyCon "StoredTable") (TyCon "StoredTable"))))
(DFunDef false "addStored" ((PVar "rows") (PVar "table")) (EApp (EApp (EApp (EVar "fold") (EVar "addRow")) (EVar "table")) (EVar "rows")))
(DTypeSig false "addRow" (TyFun (TyCon "StoredTable") (TyFun (TyCon "StoredRow") (TyCon "StoredTable"))))
(DFunDef false "addRow" ((PVar "table") (PVar "row")) (EBlock (DoLet false false (PVar "ofOwner") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "row") "srOwner")) (EFieldAccess (EVar "table") "stByOwner")))) (DoExpr (ERecordCreate "StoredTable" ((fa "stByOwner" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "row") "srOwner")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "row") "srMethod")) (EVar "row")) (EVar "ofOwner"))) (EFieldAccess (EVar "table") "stByOwner"))) (fa "stByMethod" (EIf (EBinOp "==" (EFieldAccess (EVar "row") "srMethod") (ELit (LString ""))) (EFieldAccess (EVar "table") "stByMethod") (EApp (EApp (EApp (EVar "addTo") (EFieldAccess (EVar "row") "srMethod")) (EVar "row")) (EFieldAccess (EVar "table") "stByMethod")))) (fa "stByModule" (EApp (EApp (EApp (EVar "addTo") (EFieldAccess (EVar "row") "srModule")) (EVar "row")) (EFieldAccess (EVar "table") "stByModule"))))))))
(DTypeSig false "addTo" (TyFun (TyCon "String") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "addTo" ((PVar "k") (PVar "x") (PVar "table")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "table"))))) (EVar "table")))
(DTypeSig true "storedRowsOf" (TyFun (TyCon "String") (TyFun (TyCon "StoredTable") (TyApp (TyCon "List") (TyCon "StoredRow")))))
(DFunDef false "storedRowsOf" ((PVar "mid") (PVar "table")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "table") "stByModule"))))
(DTypeSig true "storedRowOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "StoredTable") (TyApp (TyCon "Option") (TyCon "StoredRow"))))))
(DFunDef false "storedRowOf" ((PVar "owner") (PVar "method") (PVar "table")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EVar "table") "stByOwner"))) (ELam ((PVar "rows")) (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "rows")))))
(DTypeSig true "defaultRowsOf" (TyFun (TyCon "String") (TyFun (TyCon "StoredTable") (TyApp (TyCon "List") (TyCon "StoredRow")))))
(DFunDef false "defaultRowsOf" ((PVar "iface") (PVar "table")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EApp (EVar "defaultOwner") (EVar "iface"))) (EFieldAccess (EVar "table") "stByOwner")))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "rows")))) (EApp (EVar "omKeys") (EVar "rows"))))))
(DData Public "StoredUse" () ((variant "StoredMethod" (ConPos (TyCon "String"))) (variant "StoredOf" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Public "DictReads" () ((variant "DictReads" (ConNamed (field "drAt" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "drOutright" (TyApp (TyCon "List") (TyCon "String"))) (field "drOpen" (TyApp (TyCon "List") (TyCon "String"))) (field "drOpenOutright" (TyCon "Bool"))))) ())
(DData Private "ReadStep" () ((variant "ReadMethod" (ConPos (TyCon "Route") (TyCon "String"))) (variant "ReadOutright" (ConPos (TyCon "Route")))) ())
(DTypeSig true "readsThrough" (TyFun (TyCon "StoredTable") (TyFun (TyFun (TyCon "StoredRow") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))) (TyFun (TyCon "StoredUse") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "DictReads")))))))
(DFunDef false "readsThrough" ((PVar "table") (PVar "admit") (PVar "declares") (PVar "use") (PVar "routes")) (ELetGroup ((lgb "start" (clause () (EMatch (ETuple (EVar "use") (EVar "routes")) (arm (PTuple (PCon "StoredOf" (PVar "owner") (PVar "m")) PWild) () (EApp (EApp (EVar "rowSteps") (EVar "routes")) (EApp (EApp (EApp (EVar "storedRowOf") (EVar "owner")) (EVar "m")) (EVar "table")))) (arm (PTuple (PCon "StoredMethod" (PVar "m")) (PCons (PVar "own") (PVar "more"))) () (EBinOp "::" (EApp (EApp (EVar "ReadMethod") (EVar "own")) (EVar "m")) (EApp (EApp (EApp (EVar "moreSteps") (EVar "own")) (EVar "m")) (EVar "more")))) (arm (PTuple (PCon "StoredMethod" PWild) (PList)) () (EListLit))))) (lgb "moreSteps" (clause (PWild PWild (PList)) (EListLit)) (clause ((PCon "RKey" PWild (PVar "word") PWild PWild) (PVar "m") (PVar "more")) (EApp (EApp (EVar "rowSteps") (EVar "more")) (EApp (EApp (EApp (EVar "storedRowOf") (EVar "word")) (EVar "m")) (EVar "table")))) (clause (PWild (PVar "m") (PVar "more")) (EBlock (DoLet false false (PTuple (PVar "names") (PVar "outright")) (EApp (EApp (EApp (EVar "storedMethodReads") (EVar "table")) (EVar "admit")) (EListLit (EVar "m")))) (DoExpr (EApp (EApp (EApp (EVar "stepsOver") (EVar "more")) (EVar "outright")) (EVar "names")))))) (lgb "go" (clause ((PList) PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "ReadOutright" (PVar "r")) (PVar "rest")) (PVar "seen") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "routeKey") (EVar "r"))) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "routeKey") (EVar "r"))) (ELit LUnit)) (EVar "seen"))) (ERecordUpdate (EVar "acc") ((fa "drOutright" (EBinOp "++" (EApp (EVar "routeWords") (EListLit (EVar "r"))) (EFieldAccess (EVar "acc") "drOutright"))) (fa "drOpenOutright" (EBinOp "||" (EFieldAccess (EVar "acc") "drOpenOutright") (EApp (EApp (EVar "anyRoute") (EVar "isOpen")) (EListLit (EVar "r")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PCons (PCon "ReadMethod" (PVar "r") (PVar "m")) (PVar "rest")) (PVar "seen") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "routeKey") (EVar "r")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EBlock (DoLet false false (PVar "seen2") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EMatch (EVar "r") (arm (PCon "RKey" PWild (PVar "word") (PVar "reqs") (PVar "supers")) () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "declares") (EVar "word")) (EVar "m"))) (DoLet false false (PVar "above") (EIf (EBinOp "==" (EVar "declared") (EApp (EVar "Some") (EVar "True"))) (EVar "rest") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "ReadMethod") (EVar "s")) (EVar "m")))) (EVar "supers")) (EVar "rest")))) (DoExpr (EIf (EBinOp "==" (EVar "declared") (EApp (EVar "Some") (EVar "False"))) (EApp (EApp (EApp (EVar "go") (EVar "above")) (EVar "seen2")) (EVar "acc")) (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EApp (EVar "rowSteps") (EBinOp "::" (EVar "r") (EVar "reqs"))) (EApp (EApp (EApp (EVar "storedRowOf") (EVar "word")) (EVar "m")) (EVar "table"))) (EVar "above"))) (EVar "seen2")) (ERecordUpdate (EVar "acc") ((fa "drAt" (EBinOp "::" (ETuple (EVar "word") (EVar "m")) (EFieldAccess (EVar "acc") "drAt")))))))))) (arm (PCon "RScalar" PWild) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen2")) (EVar "acc"))) (arm PWild () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen2")) (ERecordUpdate (EVar "acc") ((fa "drOpen" (EBinOp "::" (EVar "m") (EFieldAccess (EVar "acc") "drOpen")))))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (EVar "omEmpty")) (EVar "noReads"))))
(DTypeSig false "noReads" (TyCon "DictReads"))
(DFunDef false "noReads" () (ERecordCreate "DictReads" ((fa "drAt" (EListLit)) (fa "drOutright" (EListLit)) (fa "drOpen" (EListLit)) (fa "drOpenOutright" (EVar "False")))))
(DTypeSig false "rowSteps" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "Option") (TyCon "StoredRow")) (TyApp (TyCon "List") (TyCon "ReadStep")))))
(DFunDef false "rowSteps" (PWild (PCon "None")) (EListLit))
(DFunDef false "rowSteps" ((PVar "routes") (PCon "Some" (PVar "row"))) (EApp (EApp (EApp (EVar "stepsOver") (EVar "routes")) (EFieldAccess (EVar "row") "srOutright")) (EFieldAccess (EVar "row") "srMethods")))
(DTypeSig false "stepsOver" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ReadStep"))))))
(DFunDef false "stepsOver" ((PVar "routes") (PVar "outright") (PVar "methods")) (EBinOp "++" (EIf (EVar "outright") (EApp (EApp (EVar "map") (EVar "ReadOutright")) (EVar "routes")) (EListLit)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EApp (EVar "ReadMethod") (EVar "r")) (EVar "m")))) (EVar "routes")))) (EVar "methods"))))
(DTypeSig false "isOpen" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isOpen" ((PCon "RKey" PWild PWild PWild PWild)) (EVar "False"))
(DFunDef false "isOpen" ((PCon "RScalar" PWild)) (EVar "False"))
(DFunDef false "isOpen" (PWild) (EVar "True"))
(DTypeSig true "storedMethodReads" (TyFun (TyCon "StoredTable") (TyFun (TyFun (TyCon "StoredRow") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "storedMethodReads" ((PVar "table") (PVar "admit") (PVar "methods")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen") (PVar "outright")) (ETuple (EApp (EVar "omKeys") (EVar "seen")) (EVar "outright"))) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "seen") (PVar "outright")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "outright")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "filter") (EVar "admit")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EVar "table") "stByMethod"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "srMethods"))) (EVar "rows")) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (ELit LUnit)) (EVar "seen"))) (EBinOp "||" (EVar "outright") (EApp (EApp (EVar "any") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "srOutright"))) (EVar "rows")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "methods")) (EVar "omEmpty")) (EVar "False"))))
(DData Public "StoredRead" () ((variant "StoredRead" (ConNamed (field "sdUse" (TyCon "StoredUse")) (field "sdStored" (TyCon "Bool")) (field "sdRoutes" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "StoredDef" () ((variant "StoredDef" (ConNamed (field "sdOwner" (TyCon "String")) (field "sdMethod" (TyCon "String")) (field "sdReads" (TyApp (TyCon "List") (TyCon "StoredRead")))))) ())
(DTypeSig true "storeModule" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "StoredRow") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyCon "StoredDef")) (TyFun (TyCon "StoredTable") (TyCon "StoredTable")))))))
(DFunDef false "storeModule" ((PVar "mid") (PVar "admit") (PVar "declares") (PVar "defs") (PVar "before")) (ELetGroup ((lgb "defsOf" (clause ((PVar "byKey")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "byKey")))) (EApp (EVar "omKeys") (EVar "byKey"))))) (lgb "settle" (clause (PWild (PList) PWild (PVar "table")) (EVar "table")) (clause ((PVar "byKey") (PCons (PVar "k") (PVar "queue")) (PVar "readers") (PVar "table")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "byKey")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "settle") (EVar "byKey")) (EVar "queue")) (EVar "readers")) (EVar "table"))) (arm (PCon "Some" (PVar "d")) () (EBlock (DoLet false false (PVar "old") (EApp (EApp (EApp (EVar "storedRowOf") (EFieldAccess (EVar "d") "sdOwner")) (EFieldAccess (EVar "d") "sdMethod")) (EVar "table"))) (DoLet false false (PTuple (PVar "row") (PVar "consulted")) (EApp (EApp (EApp (EApp (EApp (EVar "judge") (EVar "mid")) (EVar "admit")) (EVar "declares")) (EVar "table")) (EVar "d"))) (DoLet false false (PVar "readers2") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "acc"))))) (EVar "acc")))) (EVar "readers")) (EVar "consulted"))) (DoExpr (EIf (EApp (EApp (EVar "grew") (EVar "old")) (EVar "row")) (EBlock (DoLet false false (PVar "again") (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "omKeys")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "readers2"))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "omKeys")) (EApp (EApp (EVar "omLookup") (EApp (EVar "anyKey") (EFieldAccess (EVar "d") "sdMethod"))) (EVar "readers2"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settle") (EVar "byKey")) (EBinOp "++" (EVar "again") (EVar "queue"))) (EVar "readers2")) (EApp (EApp (EVar "addStored") (EListLit (EVar "row"))) (EVar "table"))))) (EApp (EApp (EApp (EApp (EVar "settle") (EVar "byKey")) (EVar "queue")) (EVar "readers2")) (EVar "table")))))))))) (EBlock (DoLet false false (PVar "byKey") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "d")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "defKey") (EFieldAccess (EVar "d") "sdOwner")) (EFieldAccess (EVar "d") "sdMethod"))) (EVar "d")) (EVar "acc")))) (EVar "omEmpty")) (EVar "defs"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EApp (EVar "settle") (EVar "byKey")) (EApp (EVar "omKeys") (EVar "byKey"))) (EVar "omEmpty")) (EVar "before"))) (DoExpr (EApp (EApp (EVar "addStored") (EApp (EApp (EVar "filterMap") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "storedRowOf") (EFieldAccess (EVar "d") "sdOwner")) (EFieldAccess (EVar "d") "sdMethod")) (EVar "own")))) (EApp (EVar "defsOf") (EVar "byKey")))) (EVar "before"))))))
(DTypeSig false "defKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "defKey" ((PVar "owner") (PVar "method")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig false "anyKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "anyKey" ((PVar "method")) (EBinOp "++" (EBinOp "++" (ELit (LString "any ")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig false "grew" (TyFun (TyApp (TyCon "Option") (TyCon "StoredRow")) (TyFun (TyCon "StoredRow") (TyCon "Bool"))))
(DFunDef false "grew" ((PCon "None") (PVar "row")) (EBinOp "||" (EFieldAccess (EVar "row") "srOutright") (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "row") "srMethods")))))
(DFunDef false "grew" ((PCon "Some" (PVar "old")) (PVar "row")) (EBinOp "||" (EBinOp "&&" (EFieldAccess (EVar "row") "srOutright") (EApp (EVar "not") (EFieldAccess (EVar "old") "srOutright"))) (EBinOp ">" (EApp (EVar "length") (EFieldAccess (EVar "row") "srMethods")) (EApp (EVar "length") (EFieldAccess (EVar "old") "srMethods")))))
(DTypeSig false "judge" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "StoredRow") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))) (TyFun (TyCon "StoredTable") (TyFun (TyCon "StoredDef") (TyTuple (TyCon "StoredRow") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "judge" ((PVar "mid") (PVar "admit") (PVar "declares") (PVar "table") (PVar "d")) (ELetGroup ((lgb "judgeRead" (clause ((PTuple (PVar "names") (PVar "outright") (PVar "consulted")) (PVar "read")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "read") "sdStored")) (ETuple (EVar "names") (EBinOp "||" (EVar "outright") (EApp (EApp (EVar "anyRoute") (EVar "isOpen")) (EFieldAccess (EVar "read") "sdRoutes"))) (EVar "consulted")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EApp (EVar "readsThrough") (EVar "table")) (EVar "admit")) (EVar "declares")) (EFieldAccess (EVar "read") "sdUse")) (EFieldAccess (EVar "read") "sdRoutes"))) (DoExpr (ETuple (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "reads") "drOpen")) (EVar "names")) (EBinOp "||" (EVar "outright") (EFieldAccess (EVar "reads") "drOpenOutright")) (EBinOp "++" (EApp (EApp (EVar "consultedBy") (EVar "read")) (EVar "reads")) (EVar "consulted"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EBlock (DoLet false false (PTuple (PVar "names") (PVar "outright") (PVar "consulted")) (EApp (EApp (EApp (EVar "fold") (EVar "judgeRead")) (ETuple (EVar "omEmpty") (EVar "False") (EListLit))) (EFieldAccess (EVar "d") "sdReads"))) (DoExpr (ETuple (ERecordCreate "StoredRow" ((fa "srModule" (EVar "mid")) (fa "srOwner" (EFieldAccess (EVar "d") "sdOwner")) (fa "srMethod" (EFieldAccess (EVar "d") "sdMethod")) (fa "srOutright" (EVar "outright")) (fa "srMethods" (EApp (EVar "omKeys") (EVar "names"))))) (EVar "consulted"))))))
(DTypeSig false "consultedBy" (TyFun (TyCon "StoredRead") (TyFun (TyCon "DictReads") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "consultedBy" ((PVar "read") (PVar "reads")) (EBlock (DoLet false false (PVar "through") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "word") (PVar "m"))) (EApp (EApp (EVar "defKey") (EVar "word")) (EVar "m")))) (EFieldAccess (EVar "reads") "drAt"))) (DoExpr (EMatch (EFieldAccess (EVar "read") "sdUse") (arm (PCon "StoredOf" (PVar "owner") (PVar "m")) () (EBinOp "::" (EApp (EApp (EVar "defKey") (EVar "owner")) (EVar "m")) (EVar "through"))) (arm (PCon "StoredMethod" (PVar "m")) () (EBinOp "::" (EApp (EVar "anyKey") (EVar "m")) (EVar "through")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "anyRoute" false) (mem "routeKey" false) (mem "routeWords" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DData Public "StoredRow" () ((variant "StoredRow" (ConNamed (field "srModule" (TyCon "String")) (field "srOwner" (TyCon "String")) (field "srMethod" (TyCon "String")) (field "srOutright" (TyCon "Bool")) (field "srMethods" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "StoredRow")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "StoredRow" ((rf "srModule" (PVar "$der$a0")) (rf "srOwner" (PVar "$der$a1")) (rf "srMethod" (PVar "$der$a2")) (rf "srOutright" (PVar "$der$a3")) (rf "srMethods" (PVar "$der$a4"))) false) (PRec "StoredRow" ((rf "srModule" (PVar "$der$b0")) (rf "srOwner" (PVar "$der$b1")) (rf "srMethod" (PVar "$der$b2")) (rf "srOutright" (PVar "$der$b3")) (rf "srMethods" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "StoredRow")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "StoredRow" ((rf "srModule" (PVar "$der$a0")) (rf "srOwner" (PVar "$der$a1")) (rf "srMethod" (PVar "$der$a2")) (rf "srOutright" (PVar "$der$a3")) (rf "srMethods" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "StoredRow {")) (ELit (LString " srModule = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", srOwner = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", srMethod = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", srOutright = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", srMethods = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Abstract "StoredTable" () ((variant "StoredTable" (ConNamed (field "stByOwner" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "StoredRow")))) (field "stByMethod" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "StoredRow")))) (field "stByModule" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "StoredRow"))))))) ())
(DTypeSig true "emptyStored" (TyCon "StoredTable"))
(DFunDef false "emptyStored" () (ERecordCreate "StoredTable" ((fa "stByOwner" (EVar "omEmpty")) (fa "stByMethod" (EVar "omEmpty")) (fa "stByModule" (EVar "omEmpty")))))
(DTypeSig true "valueOwner" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "valueOwner" ((PVar "mid") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "value ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig true "defaultOwner" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "defaultOwner" ((PVar "iface")) (EBinOp "++" (EBinOp "++" (ELit (LString "default ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ""))))
(DTypeSig true "addStored" (TyFun (TyApp (TyCon "List") (TyCon "StoredRow")) (TyFun (TyCon "StoredTable") (TyCon "StoredTable"))))
(DFunDef false "addStored" ((PVar "rows") (PVar "table")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "addRow")) (EVar "table")) (EVar "rows")))
(DTypeSig false "addRow" (TyFun (TyCon "StoredTable") (TyFun (TyCon "StoredRow") (TyCon "StoredTable"))))
(DFunDef false "addRow" ((PVar "table") (PVar "row")) (EBlock (DoLet false false (PVar "ofOwner") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "row") "srOwner")) (EFieldAccess (EVar "table") "stByOwner")))) (DoExpr (ERecordCreate "StoredTable" ((fa "stByOwner" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "row") "srOwner")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "row") "srMethod")) (EVar "row")) (EVar "ofOwner"))) (EFieldAccess (EVar "table") "stByOwner"))) (fa "stByMethod" (EIf (EBinOp "==" (EFieldAccess (EVar "row") "srMethod") (ELit (LString ""))) (EFieldAccess (EVar "table") "stByMethod") (EApp (EApp (EApp (EVar "addTo") (EFieldAccess (EVar "row") "srMethod")) (EVar "row")) (EFieldAccess (EVar "table") "stByMethod")))) (fa "stByModule" (EApp (EApp (EApp (EVar "addTo") (EFieldAccess (EVar "row") "srModule")) (EVar "row")) (EFieldAccess (EVar "table") "stByModule"))))))))
(DTypeSig false "addTo" (TyFun (TyCon "String") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "addTo" ((PVar "k") (PVar "x") (PVar "table")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "table"))))) (EVar "table")))
(DTypeSig true "storedRowsOf" (TyFun (TyCon "String") (TyFun (TyCon "StoredTable") (TyApp (TyCon "List") (TyCon "StoredRow")))))
(DFunDef false "storedRowsOf" ((PVar "mid") (PVar "table")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "table") "stByModule"))))
(DTypeSig true "storedRowOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "StoredTable") (TyApp (TyCon "Option") (TyCon "StoredRow"))))))
(DFunDef false "storedRowOf" ((PVar "owner") (PVar "method") (PVar "table")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EVar "table") "stByOwner"))) (ELam ((PVar "rows")) (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "rows")))))
(DTypeSig true "defaultRowsOf" (TyFun (TyCon "String") (TyFun (TyCon "StoredTable") (TyApp (TyCon "List") (TyCon "StoredRow")))))
(DFunDef false "defaultRowsOf" ((PVar "iface") (PVar "table")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EApp (EVar "defaultOwner") (EVar "iface"))) (EFieldAccess (EVar "table") "stByOwner")))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "rows")))) (EApp (EVar "omKeys") (EVar "rows"))))))
(DData Public "StoredUse" () ((variant "StoredMethod" (ConPos (TyCon "String"))) (variant "StoredOf" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Public "DictReads" () ((variant "DictReads" (ConNamed (field "drAt" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "drOutright" (TyApp (TyCon "List") (TyCon "String"))) (field "drOpen" (TyApp (TyCon "List") (TyCon "String"))) (field "drOpenOutright" (TyCon "Bool"))))) ())
(DData Private "ReadStep" () ((variant "ReadMethod" (ConPos (TyCon "Route") (TyCon "String"))) (variant "ReadOutright" (ConPos (TyCon "Route")))) ())
(DTypeSig true "readsThrough" (TyFun (TyCon "StoredTable") (TyFun (TyFun (TyCon "StoredRow") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))) (TyFun (TyCon "StoredUse") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "DictReads")))))))
(DFunDef false "readsThrough" ((PVar "table") (PVar "admit") (PVar "declares") (PVar "use") (PVar "routes")) (ELetGroup ((lgb "start" (clause () (EMatch (ETuple (EVar "use") (EVar "routes")) (arm (PTuple (PCon "StoredOf" (PVar "owner") (PVar "m")) PWild) () (EApp (EApp (EVar "rowSteps") (EVar "routes")) (EApp (EApp (EApp (EVar "storedRowOf") (EVar "owner")) (EVar "m")) (EVar "table")))) (arm (PTuple (PCon "StoredMethod" (PVar "m")) (PCons (PVar "own") (PVar "more"))) () (EBinOp "::" (EApp (EApp (EVar "ReadMethod") (EVar "own")) (EVar "m")) (EApp (EApp (EApp (EVar "moreSteps") (EVar "own")) (EVar "m")) (EVar "more")))) (arm (PTuple (PCon "StoredMethod" PWild) (PList)) () (EListLit))))) (lgb "moreSteps" (clause (PWild PWild (PList)) (EListLit)) (clause ((PCon "RKey" PWild (PVar "word") PWild PWild) (PVar "m") (PVar "more")) (EApp (EApp (EVar "rowSteps") (EVar "more")) (EApp (EApp (EApp (EVar "storedRowOf") (EVar "word")) (EVar "m")) (EVar "table")))) (clause (PWild (PVar "m") (PVar "more")) (EBlock (DoLet false false (PTuple (PVar "names") (PVar "outright")) (EApp (EApp (EApp (EVar "storedMethodReads") (EVar "table")) (EVar "admit")) (EListLit (EVar "m")))) (DoExpr (EApp (EApp (EApp (EVar "stepsOver") (EVar "more")) (EVar "outright")) (EVar "names")))))) (lgb "go" (clause ((PList) PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "ReadOutright" (PVar "r")) (PVar "rest")) (PVar "seen") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "routeKey") (EVar "r"))) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "routeKey") (EVar "r"))) (ELit LUnit)) (EVar "seen"))) (ERecordUpdate (EVar "acc") ((fa "drOutright" (EBinOp "++" (EApp (EVar "routeWords") (EListLit (EVar "r"))) (EFieldAccess (EVar "acc") "drOutright"))) (fa "drOpenOutright" (EBinOp "||" (EFieldAccess (EVar "acc") "drOpenOutright") (EApp (EApp (EVar "anyRoute") (EVar "isOpen")) (EListLit (EVar "r")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PCons (PCon "ReadMethod" (PVar "r") (PVar "m")) (PVar "rest")) (PVar "seen") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "routeKey") (EVar "r")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EBlock (DoLet false false (PVar "seen2") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EMatch (EVar "r") (arm (PCon "RKey" PWild (PVar "word") (PVar "reqs") (PVar "supers")) () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "declares") (EVar "word")) (EVar "m"))) (DoLet false false (PVar "above") (EIf (EBinOp "==" (EVar "declared") (EApp (EVar "Some") (EVar "True"))) (EVar "rest") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "ReadMethod") (EVar "s")) (EVar "m")))) (EVar "supers")) (EVar "rest")))) (DoExpr (EIf (EBinOp "==" (EVar "declared") (EApp (EVar "Some") (EVar "False"))) (EApp (EApp (EApp (EVar "go") (EVar "above")) (EVar "seen2")) (EVar "acc")) (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EApp (EVar "rowSteps") (EBinOp "::" (EVar "r") (EVar "reqs"))) (EApp (EApp (EApp (EVar "storedRowOf") (EVar "word")) (EVar "m")) (EVar "table"))) (EVar "above"))) (EVar "seen2")) (ERecordUpdate (EVar "acc") ((fa "drAt" (EBinOp "::" (ETuple (EVar "word") (EVar "m")) (EFieldAccess (EVar "acc") "drAt")))))))))) (arm (PCon "RScalar" PWild) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen2")) (EVar "acc"))) (arm PWild () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen2")) (ERecordUpdate (EVar "acc") ((fa "drOpen" (EBinOp "::" (EVar "m") (EFieldAccess (EVar "acc") "drOpen")))))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (EVar "omEmpty")) (EVar "noReads"))))
(DTypeSig false "noReads" (TyCon "DictReads"))
(DFunDef false "noReads" () (ERecordCreate "DictReads" ((fa "drAt" (EListLit)) (fa "drOutright" (EListLit)) (fa "drOpen" (EListLit)) (fa "drOpenOutright" (EVar "False")))))
(DTypeSig false "rowSteps" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "Option") (TyCon "StoredRow")) (TyApp (TyCon "List") (TyCon "ReadStep")))))
(DFunDef false "rowSteps" (PWild (PCon "None")) (EListLit))
(DFunDef false "rowSteps" ((PVar "routes") (PCon "Some" (PVar "row"))) (EApp (EApp (EApp (EVar "stepsOver") (EVar "routes")) (EFieldAccess (EVar "row") "srOutright")) (EFieldAccess (EVar "row") "srMethods")))
(DTypeSig false "stepsOver" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ReadStep"))))))
(DFunDef false "stepsOver" ((PVar "routes") (PVar "outright") (PVar "methods")) (EBinOp "++" (EIf (EVar "outright") (EApp (EApp (EMethodRef "map") (EVar "ReadOutright")) (EVar "routes")) (EListLit)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EApp (EVar "ReadMethod") (EVar "r")) (EVar "m")))) (EVar "routes")))) (EVar "methods"))))
(DTypeSig false "isOpen" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isOpen" ((PCon "RKey" PWild PWild PWild PWild)) (EVar "False"))
(DFunDef false "isOpen" ((PCon "RScalar" PWild)) (EVar "False"))
(DFunDef false "isOpen" (PWild) (EVar "True"))
(DTypeSig true "storedMethodReads" (TyFun (TyCon "StoredTable") (TyFun (TyFun (TyCon "StoredRow") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "storedMethodReads" ((PVar "table") (PVar "admit") (PVar "methods")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen") (PVar "outright")) (ETuple (EApp (EVar "omKeys") (EVar "seen")) (EVar "outright"))) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "seen") (PVar "outright")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "outright")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "filter") (EVar "admit")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EVar "table") "stByMethod"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "srMethods"))) (EVar "rows")) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (ELit LUnit)) (EVar "seen"))) (EBinOp "||" (EVar "outright") (EApp (EApp (EDictApp "any") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "srOutright"))) (EVar "rows")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "methods")) (EVar "omEmpty")) (EVar "False"))))
(DData Public "StoredRead" () ((variant "StoredRead" (ConNamed (field "sdUse" (TyCon "StoredUse")) (field "sdStored" (TyCon "Bool")) (field "sdRoutes" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "StoredDef" () ((variant "StoredDef" (ConNamed (field "sdOwner" (TyCon "String")) (field "sdMethod" (TyCon "String")) (field "sdReads" (TyApp (TyCon "List") (TyCon "StoredRead")))))) ())
(DTypeSig true "storeModule" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "StoredRow") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyCon "StoredDef")) (TyFun (TyCon "StoredTable") (TyCon "StoredTable")))))))
(DFunDef false "storeModule" ((PVar "mid") (PVar "admit") (PVar "declares") (PVar "defs") (PVar "before")) (ELetGroup ((lgb "defsOf" (clause ((PVar "byKey")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "byKey")))) (EApp (EVar "omKeys") (EVar "byKey"))))) (lgb "settle" (clause (PWild (PList) PWild (PVar "table")) (EVar "table")) (clause ((PVar "byKey") (PCons (PVar "k") (PVar "queue")) (PVar "readers") (PVar "table")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "byKey")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "settle") (EVar "byKey")) (EVar "queue")) (EVar "readers")) (EVar "table"))) (arm (PCon "Some" (PVar "d")) () (EBlock (DoLet false false (PVar "old") (EApp (EApp (EApp (EVar "storedRowOf") (EFieldAccess (EVar "d") "sdOwner")) (EFieldAccess (EVar "d") "sdMethod")) (EVar "table"))) (DoLet false false (PTuple (PVar "row") (PVar "consulted")) (EApp (EApp (EApp (EApp (EApp (EVar "judge") (EVar "mid")) (EVar "admit")) (EVar "declares")) (EVar "table")) (EVar "d"))) (DoLet false false (PVar "readers2") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "acc"))))) (EVar "acc")))) (EVar "readers")) (EVar "consulted"))) (DoExpr (EIf (EApp (EApp (EVar "grew") (EVar "old")) (EVar "row")) (EBlock (DoLet false false (PVar "again") (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "omKeys")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "readers2"))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "omKeys")) (EApp (EApp (EVar "omLookup") (EApp (EVar "anyKey") (EFieldAccess (EVar "d") "sdMethod"))) (EVar "readers2"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settle") (EVar "byKey")) (EBinOp "++" (EVar "again") (EVar "queue"))) (EVar "readers2")) (EApp (EApp (EVar "addStored") (EListLit (EVar "row"))) (EVar "table"))))) (EApp (EApp (EApp (EApp (EVar "settle") (EVar "byKey")) (EVar "queue")) (EVar "readers2")) (EVar "table")))))))))) (EBlock (DoLet false false (PVar "byKey") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "d")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "defKey") (EFieldAccess (EVar "d") "sdOwner")) (EFieldAccess (EVar "d") "sdMethod"))) (EVar "d")) (EVar "acc")))) (EVar "omEmpty")) (EVar "defs"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EApp (EVar "settle") (EVar "byKey")) (EApp (EVar "omKeys") (EVar "byKey"))) (EVar "omEmpty")) (EVar "before"))) (DoExpr (EApp (EApp (EVar "addStored") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "storedRowOf") (EFieldAccess (EVar "d") "sdOwner")) (EFieldAccess (EVar "d") "sdMethod")) (EVar "own")))) (EApp (EVar "defsOf") (EVar "byKey")))) (EVar "before"))))))
(DTypeSig false "defKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "defKey" ((PVar "owner") (PVar "method")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig false "anyKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "anyKey" ((PVar "method")) (EBinOp "++" (EBinOp "++" (ELit (LString "any ")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig false "grew" (TyFun (TyApp (TyCon "Option") (TyCon "StoredRow")) (TyFun (TyCon "StoredRow") (TyCon "Bool"))))
(DFunDef false "grew" ((PCon "None") (PVar "row")) (EBinOp "||" (EFieldAccess (EVar "row") "srOutright") (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "row") "srMethods")))))
(DFunDef false "grew" ((PCon "Some" (PVar "old")) (PVar "row")) (EBinOp "||" (EBinOp "&&" (EFieldAccess (EVar "row") "srOutright") (EApp (EVar "not") (EFieldAccess (EVar "old") "srOutright"))) (EBinOp ">" (EApp (EMethodRef "length") (EFieldAccess (EVar "row") "srMethods")) (EApp (EMethodRef "length") (EFieldAccess (EVar "old") "srMethods")))))
(DTypeSig false "judge" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "StoredRow") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))) (TyFun (TyCon "StoredTable") (TyFun (TyCon "StoredDef") (TyTuple (TyCon "StoredRow") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "judge" ((PVar "mid") (PVar "admit") (PVar "declares") (PVar "table") (PVar "d")) (ELetGroup ((lgb "judgeRead" (clause ((PTuple (PVar "names") (PVar "outright") (PVar "consulted")) (PVar "read")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "read") "sdStored")) (ETuple (EVar "names") (EBinOp "||" (EVar "outright") (EApp (EApp (EVar "anyRoute") (EVar "isOpen")) (EFieldAccess (EVar "read") "sdRoutes"))) (EVar "consulted")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EApp (EVar "readsThrough") (EVar "table")) (EVar "admit")) (EVar "declares")) (EFieldAccess (EVar "read") "sdUse")) (EFieldAccess (EVar "read") "sdRoutes"))) (DoExpr (ETuple (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "reads") "drOpen")) (EVar "names")) (EBinOp "||" (EVar "outright") (EFieldAccess (EVar "reads") "drOpenOutright")) (EBinOp "++" (EApp (EApp (EVar "consultedBy") (EVar "read")) (EVar "reads")) (EVar "consulted"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EBlock (DoLet false false (PTuple (PVar "names") (PVar "outright") (PVar "consulted")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "judgeRead")) (ETuple (EVar "omEmpty") (EVar "False") (EListLit))) (EFieldAccess (EVar "d") "sdReads"))) (DoExpr (ETuple (ERecordCreate "StoredRow" ((fa "srModule" (EVar "mid")) (fa "srOwner" (EFieldAccess (EVar "d") "sdOwner")) (fa "srMethod" (EFieldAccess (EVar "d") "sdMethod")) (fa "srOutright" (EVar "outright")) (fa "srMethods" (EApp (EVar "omKeys") (EVar "names"))))) (EVar "consulted"))))))
(DTypeSig false "consultedBy" (TyFun (TyCon "StoredRead") (TyFun (TyCon "DictReads") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "consultedBy" ((PVar "read") (PVar "reads")) (EBlock (DoLet false false (PVar "through") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "word") (PVar "m"))) (EApp (EApp (EVar "defKey") (EVar "word")) (EVar "m")))) (EFieldAccess (EVar "reads") "drAt"))) (DoExpr (EMatch (EFieldAccess (EVar "read") "sdUse") (arm (PCon "StoredOf" (PVar "owner") (PVar "m")) () (EBinOp "::" (EApp (EApp (EVar "defKey") (EVar "owner")) (EVar "m")) (EVar "through"))) (arm (PCon "StoredMethod" (PVar "m")) () (EBinOp "::" (EApp (EVar "anyKey") (EVar "m")) (EVar "through")))))))
