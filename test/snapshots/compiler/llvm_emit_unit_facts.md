# META
source_lines=371
stages=DESUGAR,MARK
# SOURCE
-- What one unit tells the others about its definitions (`UnitFacts`), how the facts
-- of several units merge or are cut down to the names one unit reads, and their
-- stored form.

import backend.llvm_emit_types.{LTy(..), FnSig(..), RawKind(..), RawWorker(..)}
import backend.llvm_symbols.{CallConvention(..), LlvmParam(..), Prototype(..)}
import ir.core_codec.{
  Writer, Reader, encodeStream, decodeStream, refuse, wInt, wStr, wBool, wList,
  wOpt, wEntry, rInt, rStr, rBool, rList, rOpt, rEntry
}
import ir.core_ir.{CImplEntry}
import map as BM
import support.ordmap.{
  OrdMap, omLookup, omHasKey, omFromPairs, omMapValues, omEmpty, omKeys,
  restrictedPairs
}

-- A unit is one module emitted as an LLVM module of its own, as GHC compiles a
-- module to its own object.  Its top-level defines and its globals have
-- external linkage.  What another unit defines it reaches through that unit's
-- facts (`UnitFacts`), which stand where the other unit's bindings would in
-- every table a call or a read consults, and it declares each such symbol its
-- text names (`declareForeign`).  The entry unit holds `@mdk_program_main`,
-- which calls every unit's initialiser; every other unit is a library half.

-- What a call of another unit's function reads of it: its physical arity, its
-- parameter and result types, its raw worker, and whether it returns a
-- closure that returns a Float.
public export data ForeignFn = ForeignFn {
  ffArity : Int,
  ffSig : FnSig,
  ffRaw : Option RawWorker,
  ffFloatClosure : Bool,
}

-- What the units emitted so far tell the next: each function's `ForeignFn` and
-- each value's initialiser type and stamp type by Core name, each exported
-- symbol's prototype, each impl entry without its body, and the modules that
-- have an initialiser, in the order they run.
public export data UnitFacts = UnitFacts {
  ufFunctions : OrdMap ForeignFn,
  ufValues : OrdMap (LTy, Option LTy),
  ufSymbols : OrdMap Prototype,
  ufImpls : List CImplEntry,
  ufInits : List String,
}

export
noUnitFacts : UnitFacts
noUnitFacts = UnitFacts {
  ufFunctions = omEmpty,
  ufValues = omEmpty,
  ufSymbols = omEmpty,
  ufImpls = [],
  ufInits = [],
}

-- The facts of [units], which are in the order they were emitted in.  A name
-- two of them hold takes the row of the later one.
export
mergedUnitFacts : List UnitFacts -> UnitFacts
mergedUnitFacts units = UnitFacts {
  ufFunctions = lastRows (map ((u : UnitFacts) => u.ufFunctions) units),
  ufValues = lastRows (map ((u : UnitFacts) => u.ufValues) units),
  ufSymbols = lastRows (map ((u : UnitFacts) => u.ufSymbols) units),
  ufImpls = flatMap ((u : UnitFacts) => u.ufImpls) units,
  ufInits = flatMap ((u : UnitFacts) => u.ufInits) units,
}

-- What [facts] tell of one name each, as text: each function and value whose
-- Core name [owned] holds, by that name, and every symbol by its own.  A unit
-- reads a function's or a value's row where its program names it, and a
-- symbol's where its text declares it (`emitUnit`), so a unit's key holds
-- these one by one (`tools.emit_units`); `restOfUnitFacts` is what is left.
export
namedUnitFacts : (String -> Bool) ->
  UnitFacts ->
  (List (String, String), List (String, String))
namedUnitFacts owned facts =
  let named =
    filter
      owned
      (omKeys
        (BM.union
          (omMapValues (_ => ()) facts.ufFunctions)
          (omMapValues (_ => ()) facts.ufValues)))
  (
    map
      (name => (
        name,
        encodeUnitFacts { noUnitFacts |
          ufFunctions = onlyRow name facts.ufFunctions,
          ufValues = onlyRow name facts.ufValues,
        },
      ))
      named,
    map
      ((symbol, proto) => (
        symbol,
        encodeUnitFacts { noUnitFacts |
          ufSymbols = BM.fromList [(symbol, proto)],
        },
      ))
      (BM.entries facts.ufSymbols),
  )

onlyRow : String -> OrdMap a -> OrdMap a
onlyRow name rows = match omLookup name rows
  Some row => BM.fromList [(name, row)]
  None => omEmpty

-- [facts] without what `namedUnitFacts` tells under [owned].
export
restOfUnitFacts : (String -> Bool) -> UnitFacts -> UnitFacts
restOfUnitFacts owned facts = { facts |
  ufFunctions = keptRows (name => not (owned name)) facts.ufFunctions,
  ufValues = keptRows (name => not (owned name)) facts.ufValues,
  ufSymbols = omEmpty,
}

-- [facts] with, of the functions and values [owned] holds, those [named]
-- holds, and the symbols [symbols] holds: what a unit that read those names
-- and declared those symbols read of [facts].
export
unitFactsAmong : (String -> Bool) ->
  OrdMap Unit ->
  OrdMap Unit ->
  UnitFacts ->
  UnitFacts
unitFactsAmong owned named symbols facts =
  let read = name => not (owned name) || omHasKey name named
  { facts |
    ufFunctions = keptRows read facts.ufFunctions,
    ufValues = keptRows read facts.ufValues,
    ufSymbols = keptRows (name => omHasKey name symbols) facts.ufSymbols,
  }

keptRows : (String -> Bool) -> OrdMap a -> OrdMap a
keptRows keep rows =
  BM.fromList (filter ((name, _) => keep name) (BM.entries rows))

-- One map of the rows of [maps], the row of a later map for a name two hold.
-- A unit sees the facts of every unit it imports from, however far, so this is
-- one sort of their rows where an insert a row would copy a path for each.
lastRows : List (OrdMap a) -> OrdMap a
lastRows maps = BM.fromList (flatMap BM.entries maps)

-- The rows [pick] takes of [rows], each under its name.
export
pickedRows : (a -> Option b) -> OrdMap a -> OrdMap b
pickedRows pick rows =
  BM.fromList
    (filterMap
      ((name, row) => map (taken => (name, taken)) (pick row))
      (BM.entries rows))

-- The impl entries [facts] describe, each with a placeholder body: a unit's
-- program holds them beside its own so that a call or a dictionary finds them.
export
unitImplHeads : UnitFacts -> List CImplEntry
unitImplHeads facts = facts.ufImpls

-- The exact text of [facts], under `ir.core_codec`'s token conventions.  Each
-- map is its (key, value) rows in key order; an impl head keeps its
-- placeholder body.
export
encodeUnitFacts : UnitFacts -> String
encodeUnitFacts facts = encodeStream "mdkfacts2" (wUnitFacts facts)

-- The inverse.  `Err` names what was malformed and roughly where (token index).
export
decodeUnitFacts : String -> Result String UnitFacts
decodeUnitFacts text = decodeStream "mdkfacts2" rUnitFacts text

wUnitFacts : UnitFacts -> Writer -> Unit
wUnitFacts (UnitFacts functions values symbols impls inits) w =
  wMap wForeignFn w functions
  wMap wValueTys w values
  wMap wPrototype w symbols
  wList wEntry w impls
  wList wStr w inits

rUnitFacts : Reader -> UnitFacts
rUnitFacts r =
  let functions = rMap rForeignFn r
  let values = rMap rValueTys r
  let symbols = rMap rPrototype r
  let impls = rList rEntry r
  let inits = rList rStr r
  UnitFacts {
    ufFunctions = functions,
    ufValues = values,
    ufSymbols = symbols,
    ufImpls = impls,
    ufInits = inits,
  }

wMap : (Writer -> a -> Unit) -> Writer -> OrdMap a -> Unit
wMap f w rows = wList (wRow f) w (restrictedPairs (omKeys rows) rows)

wRow : (Writer -> a -> Unit) -> Writer -> (String, a) -> Unit
wRow f w (key, value) =
  wStr w key
  f w value

rMap : (Reader -> a) -> Reader -> OrdMap a
rMap f r = omFromPairs (rList (rRow f) r) omEmpty

rRow : (Reader -> a) -> Reader -> (String, a)
rRow f r =
  let key = rStr r
  let value = f r
  (key, value)

wForeignFn : Writer -> ForeignFn -> Unit
wForeignFn w (ForeignFn arity sig raw floatClosure) =
  wInt w arity
  wFnSig w sig
  wOpt wRawWorker w raw
  wBool w floatClosure

rForeignFn : Reader -> ForeignFn
rForeignFn r =
  let arity = rInt r
  let sig = rFnSig r
  let raw = rOpt rRawWorker r
  let floatClosure = rBool r
  ForeignFn {
    ffArity = arity,
    ffSig = sig,
    ffRaw = raw,
    ffFloatClosure = floatClosure,
  }

wFnSig : Writer -> FnSig -> Unit
wFnSig w (FnSig params ret) =
  wList wLTy w params
  wLTy w ret

rFnSig : Reader -> FnSig
rFnSig r =
  let params = rList rLTy r
  let ret = rLTy r
  FnSig params ret

wRawWorker : Writer -> RawWorker -> Unit
wRawWorker w (RawWorker arity params ret) =
  wInt w arity
  wList wRawKind w params
  wRawKind w ret

rRawWorker : Reader -> RawWorker
rRawWorker r =
  let arity = rInt r
  let params = rList rRawKind r
  let ret = rRawKind r
  RawWorker arity params ret

wValueTys : Writer -> (LTy, Option LTy) -> Unit
wValueTys w (init, stamp) =
  wLTy w init
  wOpt wLTy w stamp

rValueTys : Reader -> (LTy, Option LTy)
rValueTys r =
  let init = rLTy r
  let stamp = rOpt rLTy r
  (init, stamp)

wRawKind : Writer -> RawKind -> Unit
wRawKind w RawWord = wInt w 0
wRawKind w RawU64 = wInt w 1
wRawKind w RawU32 = wInt w 2
wRawKind w RawI32 = wInt w 3
wRawKind w RawF64 = wInt w 4
wRawKind w RawF64B = wInt w 5

rRawKind : Reader -> RawKind
rRawKind r = match rInt r
  0 => RawWord
  1 => RawU64
  2 => RawU32
  3 => RawI32
  4 => RawF64
  5 => RawF64B
  _ => refuse r "bad RawKind tag" RawWord

wLTy : Writer -> LTy -> Unit
wLTy w LTInt = wInt w 0
wLTy w LTFloat = wInt w 1
wLTy w LTBool = wInt w 2
wLTy w LTCon = wInt w 3
wLTy w LTClosure = wInt w 4
wLTy w LTStr = wInt w 5
wLTy w LTUnit = wInt w 6
wLTy w LTChar = wInt w 7
wLTy w LTUnknown = wInt w 8
wLTy w LTNum = wInt w 9
wLTy w LTFloatU = wInt w 10
wLTy w LTU64 = wInt w 11
wLTy w LTI64 = wInt w 12
wLTy w LTU64U = wInt w 13
wLTy w LTU32U = wInt w 14
wLTy w LTI32U = wInt w 15
wLTy w LTFloatS = wInt w 16

rLTy : Reader -> LTy
rLTy r = match rInt r
  0 => LTInt
  1 => LTFloat
  2 => LTBool
  3 => LTCon
  4 => LTClosure
  5 => LTStr
  6 => LTUnit
  7 => LTChar
  8 => LTUnknown
  9 => LTNum
  10 => LTFloatU
  11 => LTU64
  12 => LTI64
  13 => LTU64U
  14 => LTU32U
  15 => LTI32U
  16 => LTFloatS
  _ => refuse r "bad LTy tag" LTInt

wPrototype : Writer -> Prototype -> Unit
wPrototype w (FuncProto convention ret params attrs) =
  wInt w 0
  wConvention w convention
  wStr w ret
  wList wParam w params
  wStr w attrs
wPrototype w (DataProto ty) =
  wInt w 1
  wStr w ty

rPrototype : Reader -> Prototype
rPrototype r = match rInt r
  0 =>
    let convention = rConvention r
    let ret = rStr r
    let params = rList rParam r
    let attrs = rStr r
    FuncProto convention ret params attrs
  1 => DataProto (rStr r)
  _ => refuse r "bad Prototype tag" (DataProto "")

wConvention : Writer -> CallConvention -> Unit
wConvention w CCall = wInt w 0
wConvention w TailCC = wInt w 1
wConvention w FastCC = wInt w 2

rConvention : Reader -> CallConvention
rConvention r = match rInt r
  0 => CCall
  1 => TailCC
  2 => FastCC
  _ => refuse r "bad CallConvention tag" CCall

wParam : Writer -> LlvmParam -> Unit
wParam w (LlvmParam ty register) =
  wStr w ty
  wStr w register

rParam : Reader -> LlvmParam
rParam r =
  let ty = rStr r
  let register = rStr r
  LlvmParam ty register
# DESUGAR
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" true) (mem "RawKind" true) (mem "RawWorker" true))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "Prototype" true))))
(DUse false (UseGroup ("ir" "core_codec") ((mem "Writer" false) (mem "Reader" false) (mem "encodeStream" false) (mem "decodeStream" false) (mem "refuse" false) (mem "wInt" false) (mem "wStr" false) (mem "wBool" false) (mem "wList" false) (mem "wOpt" false) (mem "wEntry" false) (mem "rInt" false) (mem "rStr" false) (mem "rBool" false) (mem "rList" false) (mem "rOpt" false) (mem "rEntry" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CImplEntry" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromPairs" false) (mem "omMapValues" false) (mem "omEmpty" false) (mem "omKeys" false) (mem "restrictedPairs" false))))
(DData Public "ForeignFn" () ((variant "ForeignFn" (ConNamed (field "ffArity" (TyCon "Int")) (field "ffSig" (TyCon "FnSig")) (field "ffRaw" (TyApp (TyCon "Option") (TyCon "RawWorker"))) (field "ffFloatClosure" (TyCon "Bool"))))) ())
(DData Public "UnitFacts" () ((variant "UnitFacts" (ConNamed (field "ufFunctions" (TyApp (TyCon "OrdMap") (TyCon "ForeignFn"))) (field "ufValues" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "LTy") (TyApp (TyCon "Option") (TyCon "LTy"))))) (field "ufSymbols" (TyApp (TyCon "OrdMap") (TyCon "Prototype"))) (field "ufImpls" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "ufInits" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "noUnitFacts" (TyCon "UnitFacts"))
(DFunDef false "noUnitFacts" () (ERecordCreate "UnitFacts" ((fa "ufFunctions" (EVar "omEmpty")) (fa "ufValues" (EVar "omEmpty")) (fa "ufSymbols" (EVar "omEmpty")) (fa "ufImpls" (EListLit)) (fa "ufInits" (EListLit)))))
(DTypeSig true "mergedUnitFacts" (TyFun (TyApp (TyCon "List") (TyCon "UnitFacts")) (TyCon "UnitFacts")))
(DFunDef false "mergedUnitFacts" ((PVar "units")) (ERecordCreate "UnitFacts" ((fa "ufFunctions" (EApp (EVar "lastRows") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitFacts")) (EFieldAccess (EVar "u") "ufFunctions")))) (EVar "units")))) (fa "ufValues" (EApp (EVar "lastRows") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitFacts")) (EFieldAccess (EVar "u") "ufValues")))) (EVar "units")))) (fa "ufSymbols" (EApp (EVar "lastRows") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitFacts")) (EFieldAccess (EVar "u") "ufSymbols")))) (EVar "units")))) (fa "ufImpls" (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitFacts")) (EFieldAccess (EVar "u") "ufImpls")))) (EVar "units"))) (fa "ufInits" (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitFacts")) (EFieldAccess (EVar "u") "ufInits")))) (EVar "units"))))))
(DTypeSig true "namedUnitFacts" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitFacts") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "namedUnitFacts" ((PVar "owned") (PVar "facts")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "filter") (EVar "owned")) (EApp (EVar "omKeys") (EApp (EApp (EVar "BM.union") (EApp (EApp (EVar "omMapValues") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EVar "facts") "ufFunctions"))) (EApp (EApp (EVar "omMapValues") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EVar "facts") "ufValues")))))) (DoExpr (ETuple (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "encodeUnitFacts") (ERecordUpdate (EVar "noUnitFacts") ((fa "ufFunctions" (EApp (EApp (EVar "onlyRow") (EVar "name")) (EFieldAccess (EVar "facts") "ufFunctions"))) (fa "ufValues" (EApp (EApp (EVar "onlyRow") (EVar "name")) (EFieldAccess (EVar "facts") "ufValues"))))))))) (EVar "named")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "symbol") (PVar "proto"))) (ETuple (EVar "symbol") (EApp (EVar "encodeUnitFacts") (ERecordUpdate (EVar "noUnitFacts") ((fa "ufSymbols" (EApp (EVar "BM.fromList") (EListLit (ETuple (EVar "symbol") (EVar "proto"))))))))))) (EApp (EVar "BM.entries") (EFieldAccess (EVar "facts") "ufSymbols")))))))
(DTypeSig false "onlyRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "onlyRow" ((PVar "name") (PVar "rows")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "BM.fromList") (EListLit (ETuple (EVar "name") (EVar "row"))))) (arm (PCon "None") () (EVar "omEmpty"))))
(DTypeSig true "restOfUnitFacts" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitFacts") (TyCon "UnitFacts"))))
(DFunDef false "restOfUnitFacts" ((PVar "owned") (PVar "facts")) (ERecordUpdate (EVar "facts") ((fa "ufFunctions" (EApp (EApp (EVar "keptRows") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "owned") (EVar "name"))))) (EFieldAccess (EVar "facts") "ufFunctions"))) (fa "ufValues" (EApp (EApp (EVar "keptRows") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "owned") (EVar "name"))))) (EFieldAccess (EVar "facts") "ufValues"))) (fa "ufSymbols" (EVar "omEmpty")))))
(DTypeSig true "unitFactsAmong" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UnitFacts") (TyCon "UnitFacts"))))))
(DFunDef false "unitFactsAmong" ((PVar "owned") (PVar "named") (PVar "symbols") (PVar "facts")) (EBlock (DoLet false false (PVar "read") (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "owned") (EVar "name"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "named"))))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "ufFunctions" (EApp (EApp (EVar "keptRows") (EVar "read")) (EFieldAccess (EVar "facts") "ufFunctions"))) (fa "ufValues" (EApp (EApp (EVar "keptRows") (EVar "read")) (EFieldAccess (EVar "facts") "ufValues"))) (fa "ufSymbols" (EApp (EApp (EVar "keptRows") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "symbols")))) (EFieldAccess (EVar "facts") "ufSymbols"))))))))
(DTypeSig false "keptRows" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "keptRows" ((PVar "keep") (PVar "rows")) (EApp (EVar "BM.fromList") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "keep") (EVar "name")))) (EApp (EVar "BM.entries") (EVar "rows")))))
(DTypeSig false "lastRows" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "OrdMap") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyVar "a"))))
(DFunDef false "lastRows" ((PVar "maps")) (EApp (EVar "BM.fromList") (EApp (EApp (EVar "flatMap") (EVar "BM.entries")) (EVar "maps"))))
(DTypeSig true "pickedRows" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Option") (TyVar "b"))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "b")))))
(DFunDef false "pickedRows" ((PVar "pick") (PVar "rows")) (EApp (EVar "BM.fromList") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") (PVar "row"))) (EApp (EApp (EVar "map") (ELam ((PVar "taken")) (ETuple (EVar "name") (EVar "taken")))) (EApp (EVar "pick") (EVar "row"))))) (EApp (EVar "BM.entries") (EVar "rows")))))
(DTypeSig true "unitImplHeads" (TyFun (TyCon "UnitFacts") (TyApp (TyCon "List") (TyCon "CImplEntry"))))
(DFunDef false "unitImplHeads" ((PVar "facts")) (EFieldAccess (EVar "facts") "ufImpls"))
(DTypeSig true "encodeUnitFacts" (TyFun (TyCon "UnitFacts") (TyCon "String")))
(DFunDef false "encodeUnitFacts" ((PVar "facts")) (EApp (EApp (EVar "encodeStream") (ELit (LString "mdkfacts2"))) (EApp (EVar "wUnitFacts") (EVar "facts"))))
(DTypeSig true "decodeUnitFacts" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitFacts"))))
(DFunDef false "decodeUnitFacts" ((PVar "text")) (EApp (EApp (EApp (EVar "decodeStream") (ELit (LString "mdkfacts2"))) (EVar "rUnitFacts")) (EVar "text")))
(DTypeSig false "wUnitFacts" (TyFun (TyCon "UnitFacts") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "wUnitFacts" ((PCon "UnitFacts" (PVar "functions") (PVar "values") (PVar "symbols") (PVar "impls") (PVar "inits")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wMap") (EVar "wForeignFn")) (EVar "w")) (EVar "functions"))) (DoExpr (EApp (EApp (EApp (EVar "wMap") (EVar "wValueTys")) (EVar "w")) (EVar "values"))) (DoExpr (EApp (EApp (EApp (EVar "wMap") (EVar "wPrototype")) (EVar "w")) (EVar "symbols"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEntry")) (EVar "w")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wStr")) (EVar "w")) (EVar "inits")))))
(DTypeSig false "rUnitFacts" (TyFun (TyCon "Reader") (TyCon "UnitFacts")))
(DFunDef false "rUnitFacts" ((PVar "r")) (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EVar "rMap") (EVar "rForeignFn")) (EVar "r"))) (DoLet false false (PVar "values") (EApp (EApp (EVar "rMap") (EVar "rValueTys")) (EVar "r"))) (DoLet false false (PVar "symbols") (EApp (EApp (EVar "rMap") (EVar "rPrototype")) (EVar "r"))) (DoLet false false (PVar "impls") (EApp (EApp (EVar "rList") (EVar "rEntry")) (EVar "r"))) (DoLet false false (PVar "inits") (EApp (EApp (EVar "rList") (EVar "rStr")) (EVar "r"))) (DoExpr (ERecordCreate "UnitFacts" ((fa "ufFunctions" (EVar "functions")) (fa "ufValues" (EVar "values")) (fa "ufSymbols" (EVar "symbols")) (fa "ufImpls" (EVar "impls")) (fa "ufInits" (EVar "inits")))))))
(DTypeSig false "wMap" (TyFun (TyFun (TyCon "Writer") (TyFun (TyVar "a") (TyCon "Unit"))) (TyFun (TyCon "Writer") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "wMap" ((PVar "f") (PVar "w") (PVar "rows")) (EApp (EApp (EApp (EVar "wList") (EApp (EVar "wRow") (EVar "f"))) (EVar "w")) (EApp (EApp (EVar "restrictedPairs") (EApp (EVar "omKeys") (EVar "rows"))) (EVar "rows"))))
(DTypeSig false "wRow" (TyFun (TyFun (TyCon "Writer") (TyFun (TyVar "a") (TyCon "Unit"))) (TyFun (TyCon "Writer") (TyFun (TyTuple (TyCon "String") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "wRow" ((PVar "f") (PVar "w") (PTuple (PVar "key") (PVar "value"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key"))) (DoExpr (EApp (EApp (EVar "f") (EVar "w")) (EVar "value")))))
(DTypeSig false "rMap" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "rMap" ((PVar "f") (PVar "r")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "rList") (EApp (EVar "rRow") (EVar "f"))) (EVar "r"))) (EVar "omEmpty")))
(DTypeSig false "rRow" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyVar "a")))))
(DFunDef false "rRow" ((PVar "f") (PVar "r")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "value") (EApp (EVar "f") (EVar "r"))) (DoExpr (ETuple (EVar "key") (EVar "value")))))
(DTypeSig false "wForeignFn" (TyFun (TyCon "Writer") (TyFun (TyCon "ForeignFn") (TyCon "Unit"))))
(DFunDef false "wForeignFn" ((PVar "w") (PCon "ForeignFn" (PVar "arity") (PVar "sig") (PVar "raw") (PVar "floatClosure"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wFnSig") (EVar "w")) (EVar "sig"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wRawWorker")) (EVar "w")) (EVar "raw"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "floatClosure")))))
(DTypeSig false "rForeignFn" (TyFun (TyCon "Reader") (TyCon "ForeignFn")))
(DFunDef false "rForeignFn" ((PVar "r")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "sig") (EApp (EVar "rFnSig") (EVar "r"))) (DoLet false false (PVar "raw") (EApp (EApp (EVar "rOpt") (EVar "rRawWorker")) (EVar "r"))) (DoLet false false (PVar "floatClosure") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (ERecordCreate "ForeignFn" ((fa "ffArity" (EVar "arity")) (fa "ffSig" (EVar "sig")) (fa "ffRaw" (EVar "raw")) (fa "ffFloatClosure" (EVar "floatClosure")))))))
(DTypeSig false "wFnSig" (TyFun (TyCon "Writer") (TyFun (TyCon "FnSig") (TyCon "Unit"))))
(DFunDef false "wFnSig" ((PVar "w") (PCon "FnSig" (PVar "params") (PVar "ret"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wLTy")) (EVar "w")) (EVar "params"))) (DoExpr (EApp (EApp (EVar "wLTy") (EVar "w")) (EVar "ret")))))
(DTypeSig false "rFnSig" (TyFun (TyCon "Reader") (TyCon "FnSig")))
(DFunDef false "rFnSig" ((PVar "r")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "rList") (EVar "rLTy")) (EVar "r"))) (DoLet false false (PVar "ret") (EApp (EVar "rLTy") (EVar "r"))) (DoExpr (EApp (EApp (EVar "FnSig") (EVar "params")) (EVar "ret")))))
(DTypeSig false "wRawWorker" (TyFun (TyCon "Writer") (TyFun (TyCon "RawWorker") (TyCon "Unit"))))
(DFunDef false "wRawWorker" ((PVar "w") (PCon "RawWorker" (PVar "arity") (PVar "params") (PVar "ret"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRawKind")) (EVar "w")) (EVar "params"))) (DoExpr (EApp (EApp (EVar "wRawKind") (EVar "w")) (EVar "ret")))))
(DTypeSig false "rRawWorker" (TyFun (TyCon "Reader") (TyCon "RawWorker")))
(DFunDef false "rRawWorker" ((PVar "r")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "params") (EApp (EApp (EVar "rList") (EVar "rRawKind")) (EVar "r"))) (DoLet false false (PVar "ret") (EApp (EVar "rRawKind") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "RawWorker") (EVar "arity")) (EVar "params")) (EVar "ret")))))
(DTypeSig false "wValueTys" (TyFun (TyCon "Writer") (TyFun (TyTuple (TyCon "LTy") (TyApp (TyCon "Option") (TyCon "LTy"))) (TyCon "Unit"))))
(DFunDef false "wValueTys" ((PVar "w") (PTuple (PVar "init") (PVar "stamp"))) (EBlock (DoExpr (EApp (EApp (EVar "wLTy") (EVar "w")) (EVar "init"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLTy")) (EVar "w")) (EVar "stamp")))))
(DTypeSig false "rValueTys" (TyFun (TyCon "Reader") (TyTuple (TyCon "LTy") (TyApp (TyCon "Option") (TyCon "LTy")))))
(DFunDef false "rValueTys" ((PVar "r")) (EBlock (DoLet false false (PVar "init") (EApp (EVar "rLTy") (EVar "r"))) (DoLet false false (PVar "stamp") (EApp (EApp (EVar "rOpt") (EVar "rLTy")) (EVar "r"))) (DoExpr (ETuple (EVar "init") (EVar "stamp")))))
(DTypeSig false "wRawKind" (TyFun (TyCon "Writer") (TyFun (TyCon "RawKind") (TyCon "Unit"))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawWord")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawU64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawU32")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawI32")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawF64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawF64B")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5))))
(DTypeSig false "rRawKind" (TyFun (TyCon "Reader") (TyCon "RawKind")))
(DFunDef false "rRawKind" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "RawWord")) (arm (PLit (LInt 1)) () (EVar "RawU64")) (arm (PLit (LInt 2)) () (EVar "RawU32")) (arm (PLit (LInt 3)) () (EVar "RawI32")) (arm (PLit (LInt 4)) () (EVar "RawF64")) (arm (PLit (LInt 5)) () (EVar "RawF64B")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad RawKind tag"))) (EVar "RawWord")))))
(DTypeSig false "wLTy" (TyFun (TyCon "Writer") (TyFun (TyCon "LTy") (TyCon "Unit"))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTInt")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTFloat")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTBool")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTCon")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTClosure")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTStr")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTUnit")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTChar")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTUnknown")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTNum")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 9))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTFloatU")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 10))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTU64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 11))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTI64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 12))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTU64U")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 13))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTU32U")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 14))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTI32U")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 15))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTFloatS")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 16))))
(DTypeSig false "rLTy" (TyFun (TyCon "Reader") (TyCon "LTy")))
(DFunDef false "rLTy" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "LTInt")) (arm (PLit (LInt 1)) () (EVar "LTFloat")) (arm (PLit (LInt 2)) () (EVar "LTBool")) (arm (PLit (LInt 3)) () (EVar "LTCon")) (arm (PLit (LInt 4)) () (EVar "LTClosure")) (arm (PLit (LInt 5)) () (EVar "LTStr")) (arm (PLit (LInt 6)) () (EVar "LTUnit")) (arm (PLit (LInt 7)) () (EVar "LTChar")) (arm (PLit (LInt 8)) () (EVar "LTUnknown")) (arm (PLit (LInt 9)) () (EVar "LTNum")) (arm (PLit (LInt 10)) () (EVar "LTFloatU")) (arm (PLit (LInt 11)) () (EVar "LTU64")) (arm (PLit (LInt 12)) () (EVar "LTI64")) (arm (PLit (LInt 13)) () (EVar "LTU64U")) (arm (PLit (LInt 14)) () (EVar "LTU32U")) (arm (PLit (LInt 15)) () (EVar "LTI32U")) (arm (PLit (LInt 16)) () (EVar "LTFloatS")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad LTy tag"))) (EVar "LTInt")))))
(DTypeSig false "wPrototype" (TyFun (TyCon "Writer") (TyFun (TyCon "Prototype") (TyCon "Unit"))))
(DFunDef false "wPrototype" ((PVar "w") (PCon "FuncProto" (PVar "convention") (PVar "ret") (PVar "params") (PVar "attrs"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wConvention") (EVar "w")) (EVar "convention"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "ret"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wParam")) (EVar "w")) (EVar "params"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "attrs")))))
(DFunDef false "wPrototype" ((PVar "w") (PCon "DataProto" (PVar "ty"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "ty")))))
(DTypeSig false "rPrototype" (TyFun (TyCon "Reader") (TyCon "Prototype")))
(DFunDef false "rPrototype" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "convention") (EApp (EVar "rConvention") (EVar "r"))) (DoLet false false (PVar "ret") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "params") (EApp (EApp (EVar "rList") (EVar "rParam")) (EVar "r"))) (DoLet false false (PVar "attrs") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "convention")) (EVar "ret")) (EVar "params")) (EVar "attrs"))))) (arm (PLit (LInt 1)) () (EApp (EVar "DataProto") (EApp (EVar "rStr") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Prototype tag"))) (EApp (EVar "DataProto") (ELit (LString "")))))))
(DTypeSig false "wConvention" (TyFun (TyCon "Writer") (TyFun (TyCon "CallConvention") (TyCon "Unit"))))
(DFunDef false "wConvention" ((PVar "w") (PCon "CCall")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wConvention" ((PVar "w") (PCon "TailCC")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wConvention" ((PVar "w") (PCon "FastCC")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DTypeSig false "rConvention" (TyFun (TyCon "Reader") (TyCon "CallConvention")))
(DFunDef false "rConvention" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "CCall")) (arm (PLit (LInt 1)) () (EVar "TailCC")) (arm (PLit (LInt 2)) () (EVar "FastCC")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CallConvention tag"))) (EVar "CCall")))))
(DTypeSig false "wParam" (TyFun (TyCon "Writer") (TyFun (TyCon "LlvmParam") (TyCon "Unit"))))
(DFunDef false "wParam" ((PVar "w") (PCon "LlvmParam" (PVar "ty") (PVar "register"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "register")))))
(DTypeSig false "rParam" (TyFun (TyCon "Reader") (TyCon "LlvmParam")))
(DFunDef false "rParam" ((PVar "r")) (EBlock (DoLet false false (PVar "ty") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "register") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "LlvmParam") (EVar "ty")) (EVar "register")))))
# MARK
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" true) (mem "RawKind" true) (mem "RawWorker" true))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "Prototype" true))))
(DUse false (UseGroup ("ir" "core_codec") ((mem "Writer" false) (mem "Reader" false) (mem "encodeStream" false) (mem "decodeStream" false) (mem "refuse" false) (mem "wInt" false) (mem "wStr" false) (mem "wBool" false) (mem "wList" false) (mem "wOpt" false) (mem "wEntry" false) (mem "rInt" false) (mem "rStr" false) (mem "rBool" false) (mem "rList" false) (mem "rOpt" false) (mem "rEntry" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CImplEntry" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromPairs" false) (mem "omMapValues" false) (mem "omEmpty" false) (mem "omKeys" false) (mem "restrictedPairs" false))))
(DData Public "ForeignFn" () ((variant "ForeignFn" (ConNamed (field "ffArity" (TyCon "Int")) (field "ffSig" (TyCon "FnSig")) (field "ffRaw" (TyApp (TyCon "Option") (TyCon "RawWorker"))) (field "ffFloatClosure" (TyCon "Bool"))))) ())
(DData Public "UnitFacts" () ((variant "UnitFacts" (ConNamed (field "ufFunctions" (TyApp (TyCon "OrdMap") (TyCon "ForeignFn"))) (field "ufValues" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "LTy") (TyApp (TyCon "Option") (TyCon "LTy"))))) (field "ufSymbols" (TyApp (TyCon "OrdMap") (TyCon "Prototype"))) (field "ufImpls" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "ufInits" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "noUnitFacts" (TyCon "UnitFacts"))
(DFunDef false "noUnitFacts" () (ERecordCreate "UnitFacts" ((fa "ufFunctions" (EVar "omEmpty")) (fa "ufValues" (EVar "omEmpty")) (fa "ufSymbols" (EVar "omEmpty")) (fa "ufImpls" (EListLit)) (fa "ufInits" (EListLit)))))
(DTypeSig true "mergedUnitFacts" (TyFun (TyApp (TyCon "List") (TyCon "UnitFacts")) (TyCon "UnitFacts")))
(DFunDef false "mergedUnitFacts" ((PVar "units")) (ERecordCreate "UnitFacts" ((fa "ufFunctions" (EApp (EVar "lastRows") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitFacts")) (EFieldAccess (EVar "u") "ufFunctions")))) (EVar "units")))) (fa "ufValues" (EApp (EVar "lastRows") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitFacts")) (EFieldAccess (EVar "u") "ufValues")))) (EVar "units")))) (fa "ufSymbols" (EApp (EVar "lastRows") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitFacts")) (EFieldAccess (EVar "u") "ufSymbols")))) (EVar "units")))) (fa "ufImpls" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitFacts")) (EFieldAccess (EVar "u") "ufImpls")))) (EVar "units"))) (fa "ufInits" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitFacts")) (EFieldAccess (EVar "u") "ufInits")))) (EVar "units"))))))
(DTypeSig true "namedUnitFacts" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitFacts") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "namedUnitFacts" ((PVar "owned") (PVar "facts")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "filter") (EVar "owned")) (EApp (EVar "omKeys") (EApp (EApp (EVar "BM.union") (EApp (EApp (EVar "omMapValues") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EVar "facts") "ufFunctions"))) (EApp (EApp (EVar "omMapValues") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EVar "facts") "ufValues")))))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "encodeUnitFacts") (ERecordUpdate (EVar "noUnitFacts") ((fa "ufFunctions" (EApp (EApp (EVar "onlyRow") (EVar "name")) (EFieldAccess (EVar "facts") "ufFunctions"))) (fa "ufValues" (EApp (EApp (EVar "onlyRow") (EVar "name")) (EFieldAccess (EVar "facts") "ufValues"))))))))) (EVar "named")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "symbol") (PVar "proto"))) (ETuple (EVar "symbol") (EApp (EVar "encodeUnitFacts") (ERecordUpdate (EVar "noUnitFacts") ((fa "ufSymbols" (EApp (EVar "BM.fromList") (EListLit (ETuple (EVar "symbol") (EVar "proto"))))))))))) (EApp (EVar "BM.entries") (EFieldAccess (EVar "facts") "ufSymbols")))))))
(DTypeSig false "onlyRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "onlyRow" ((PVar "name") (PVar "rows")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "BM.fromList") (EListLit (ETuple (EVar "name") (EVar "row"))))) (arm (PCon "None") () (EVar "omEmpty"))))
(DTypeSig true "restOfUnitFacts" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitFacts") (TyCon "UnitFacts"))))
(DFunDef false "restOfUnitFacts" ((PVar "owned") (PVar "facts")) (ERecordUpdate (EVar "facts") ((fa "ufFunctions" (EApp (EApp (EVar "keptRows") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "owned") (EVar "name"))))) (EFieldAccess (EVar "facts") "ufFunctions"))) (fa "ufValues" (EApp (EApp (EVar "keptRows") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "owned") (EVar "name"))))) (EFieldAccess (EVar "facts") "ufValues"))) (fa "ufSymbols" (EVar "omEmpty")))))
(DTypeSig true "unitFactsAmong" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UnitFacts") (TyCon "UnitFacts"))))))
(DFunDef false "unitFactsAmong" ((PVar "owned") (PVar "named") (PVar "symbols") (PVar "facts")) (EBlock (DoLet false false (PVar "read") (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "owned") (EVar "name"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "named"))))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "ufFunctions" (EApp (EApp (EVar "keptRows") (EVar "read")) (EFieldAccess (EVar "facts") "ufFunctions"))) (fa "ufValues" (EApp (EApp (EVar "keptRows") (EVar "read")) (EFieldAccess (EVar "facts") "ufValues"))) (fa "ufSymbols" (EApp (EApp (EVar "keptRows") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "symbols")))) (EFieldAccess (EVar "facts") "ufSymbols"))))))))
(DTypeSig false "keptRows" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "keptRows" ((PVar "keep") (PVar "rows")) (EApp (EVar "BM.fromList") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "keep") (EVar "name")))) (EApp (EVar "BM.entries") (EVar "rows")))))
(DTypeSig false "lastRows" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "OrdMap") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyVar "a"))))
(DFunDef false "lastRows" ((PVar "maps")) (EApp (EVar "BM.fromList") (EApp (EApp (EDictApp "flatMap") (EVar "BM.entries")) (EVar "maps"))))
(DTypeSig true "pickedRows" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Option") (TyVar "b"))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "b")))))
(DFunDef false "pickedRows" ((PVar "pick") (PVar "rows")) (EApp (EVar "BM.fromList") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") (PVar "row"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "taken")) (ETuple (EVar "name") (EVar "taken")))) (EApp (EVar "pick") (EVar "row"))))) (EApp (EVar "BM.entries") (EVar "rows")))))
(DTypeSig true "unitImplHeads" (TyFun (TyCon "UnitFacts") (TyApp (TyCon "List") (TyCon "CImplEntry"))))
(DFunDef false "unitImplHeads" ((PVar "facts")) (EFieldAccess (EVar "facts") "ufImpls"))
(DTypeSig true "encodeUnitFacts" (TyFun (TyCon "UnitFacts") (TyCon "String")))
(DFunDef false "encodeUnitFacts" ((PVar "facts")) (EApp (EApp (EVar "encodeStream") (ELit (LString "mdkfacts2"))) (EApp (EVar "wUnitFacts") (EVar "facts"))))
(DTypeSig true "decodeUnitFacts" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitFacts"))))
(DFunDef false "decodeUnitFacts" ((PVar "text")) (EApp (EApp (EApp (EVar "decodeStream") (ELit (LString "mdkfacts2"))) (EVar "rUnitFacts")) (EVar "text")))
(DTypeSig false "wUnitFacts" (TyFun (TyCon "UnitFacts") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "wUnitFacts" ((PCon "UnitFacts" (PVar "functions") (PVar "values") (PVar "symbols") (PVar "impls") (PVar "inits")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wMap") (EVar "wForeignFn")) (EVar "w")) (EVar "functions"))) (DoExpr (EApp (EApp (EApp (EVar "wMap") (EVar "wValueTys")) (EVar "w")) (EVar "values"))) (DoExpr (EApp (EApp (EApp (EVar "wMap") (EVar "wPrototype")) (EVar "w")) (EVar "symbols"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEntry")) (EVar "w")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wStr")) (EVar "w")) (EVar "inits")))))
(DTypeSig false "rUnitFacts" (TyFun (TyCon "Reader") (TyCon "UnitFacts")))
(DFunDef false "rUnitFacts" ((PVar "r")) (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EVar "rMap") (EVar "rForeignFn")) (EVar "r"))) (DoLet false false (PVar "values") (EApp (EApp (EVar "rMap") (EVar "rValueTys")) (EVar "r"))) (DoLet false false (PVar "symbols") (EApp (EApp (EVar "rMap") (EVar "rPrototype")) (EVar "r"))) (DoLet false false (PVar "impls") (EApp (EApp (EVar "rList") (EVar "rEntry")) (EVar "r"))) (DoLet false false (PVar "inits") (EApp (EApp (EVar "rList") (EVar "rStr")) (EVar "r"))) (DoExpr (ERecordCreate "UnitFacts" ((fa "ufFunctions" (EVar "functions")) (fa "ufValues" (EVar "values")) (fa "ufSymbols" (EVar "symbols")) (fa "ufImpls" (EVar "impls")) (fa "ufInits" (EVar "inits")))))))
(DTypeSig false "wMap" (TyFun (TyFun (TyCon "Writer") (TyFun (TyVar "a") (TyCon "Unit"))) (TyFun (TyCon "Writer") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "wMap" ((PVar "f") (PVar "w") (PVar "rows")) (EApp (EApp (EApp (EVar "wList") (EApp (EVar "wRow") (EVar "f"))) (EVar "w")) (EApp (EApp (EVar "restrictedPairs") (EApp (EVar "omKeys") (EVar "rows"))) (EVar "rows"))))
(DTypeSig false "wRow" (TyFun (TyFun (TyCon "Writer") (TyFun (TyVar "a") (TyCon "Unit"))) (TyFun (TyCon "Writer") (TyFun (TyTuple (TyCon "String") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "wRow" ((PVar "f") (PVar "w") (PTuple (PVar "key") (PVar "value"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key"))) (DoExpr (EApp (EApp (EVar "f") (EVar "w")) (EVar "value")))))
(DTypeSig false "rMap" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "rMap" ((PVar "f") (PVar "r")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "rList") (EApp (EVar "rRow") (EVar "f"))) (EVar "r"))) (EVar "omEmpty")))
(DTypeSig false "rRow" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyVar "a")))))
(DFunDef false "rRow" ((PVar "f") (PVar "r")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "value") (EApp (EVar "f") (EVar "r"))) (DoExpr (ETuple (EVar "key") (EVar "value")))))
(DTypeSig false "wForeignFn" (TyFun (TyCon "Writer") (TyFun (TyCon "ForeignFn") (TyCon "Unit"))))
(DFunDef false "wForeignFn" ((PVar "w") (PCon "ForeignFn" (PVar "arity") (PVar "sig") (PVar "raw") (PVar "floatClosure"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wFnSig") (EVar "w")) (EVar "sig"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wRawWorker")) (EVar "w")) (EVar "raw"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "floatClosure")))))
(DTypeSig false "rForeignFn" (TyFun (TyCon "Reader") (TyCon "ForeignFn")))
(DFunDef false "rForeignFn" ((PVar "r")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "sig") (EApp (EVar "rFnSig") (EVar "r"))) (DoLet false false (PVar "raw") (EApp (EApp (EVar "rOpt") (EVar "rRawWorker")) (EVar "r"))) (DoLet false false (PVar "floatClosure") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (ERecordCreate "ForeignFn" ((fa "ffArity" (EVar "arity")) (fa "ffSig" (EVar "sig")) (fa "ffRaw" (EVar "raw")) (fa "ffFloatClosure" (EVar "floatClosure")))))))
(DTypeSig false "wFnSig" (TyFun (TyCon "Writer") (TyFun (TyCon "FnSig") (TyCon "Unit"))))
(DFunDef false "wFnSig" ((PVar "w") (PCon "FnSig" (PVar "params") (PVar "ret"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wLTy")) (EVar "w")) (EVar "params"))) (DoExpr (EApp (EApp (EVar "wLTy") (EVar "w")) (EVar "ret")))))
(DTypeSig false "rFnSig" (TyFun (TyCon "Reader") (TyCon "FnSig")))
(DFunDef false "rFnSig" ((PVar "r")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "rList") (EVar "rLTy")) (EVar "r"))) (DoLet false false (PVar "ret") (EApp (EVar "rLTy") (EVar "r"))) (DoExpr (EApp (EApp (EVar "FnSig") (EVar "params")) (EVar "ret")))))
(DTypeSig false "wRawWorker" (TyFun (TyCon "Writer") (TyFun (TyCon "RawWorker") (TyCon "Unit"))))
(DFunDef false "wRawWorker" ((PVar "w") (PCon "RawWorker" (PVar "arity") (PVar "params") (PVar "ret"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRawKind")) (EVar "w")) (EVar "params"))) (DoExpr (EApp (EApp (EVar "wRawKind") (EVar "w")) (EVar "ret")))))
(DTypeSig false "rRawWorker" (TyFun (TyCon "Reader") (TyCon "RawWorker")))
(DFunDef false "rRawWorker" ((PVar "r")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "params") (EApp (EApp (EVar "rList") (EVar "rRawKind")) (EVar "r"))) (DoLet false false (PVar "ret") (EApp (EVar "rRawKind") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "RawWorker") (EVar "arity")) (EVar "params")) (EVar "ret")))))
(DTypeSig false "wValueTys" (TyFun (TyCon "Writer") (TyFun (TyTuple (TyCon "LTy") (TyApp (TyCon "Option") (TyCon "LTy"))) (TyCon "Unit"))))
(DFunDef false "wValueTys" ((PVar "w") (PTuple (PVar "init") (PVar "stamp"))) (EBlock (DoExpr (EApp (EApp (EVar "wLTy") (EVar "w")) (EVar "init"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLTy")) (EVar "w")) (EVar "stamp")))))
(DTypeSig false "rValueTys" (TyFun (TyCon "Reader") (TyTuple (TyCon "LTy") (TyApp (TyCon "Option") (TyCon "LTy")))))
(DFunDef false "rValueTys" ((PVar "r")) (EBlock (DoLet false false (PVar "init") (EApp (EVar "rLTy") (EVar "r"))) (DoLet false false (PVar "stamp") (EApp (EApp (EVar "rOpt") (EVar "rLTy")) (EVar "r"))) (DoExpr (ETuple (EVar "init") (EVar "stamp")))))
(DTypeSig false "wRawKind" (TyFun (TyCon "Writer") (TyFun (TyCon "RawKind") (TyCon "Unit"))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawWord")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawU64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawU32")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawI32")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawF64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4))))
(DFunDef false "wRawKind" ((PVar "w") (PCon "RawF64B")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5))))
(DTypeSig false "rRawKind" (TyFun (TyCon "Reader") (TyCon "RawKind")))
(DFunDef false "rRawKind" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "RawWord")) (arm (PLit (LInt 1)) () (EVar "RawU64")) (arm (PLit (LInt 2)) () (EVar "RawU32")) (arm (PLit (LInt 3)) () (EVar "RawI32")) (arm (PLit (LInt 4)) () (EVar "RawF64")) (arm (PLit (LInt 5)) () (EVar "RawF64B")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad RawKind tag"))) (EVar "RawWord")))))
(DTypeSig false "wLTy" (TyFun (TyCon "Writer") (TyFun (TyCon "LTy") (TyCon "Unit"))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTInt")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTFloat")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTBool")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTCon")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTClosure")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTStr")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTUnit")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTChar")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTUnknown")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTNum")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 9))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTFloatU")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 10))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTU64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 11))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTI64")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 12))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTU64U")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 13))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTU32U")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 14))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTI32U")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 15))))
(DFunDef false "wLTy" ((PVar "w") (PCon "LTFloatS")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 16))))
(DTypeSig false "rLTy" (TyFun (TyCon "Reader") (TyCon "LTy")))
(DFunDef false "rLTy" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "LTInt")) (arm (PLit (LInt 1)) () (EVar "LTFloat")) (arm (PLit (LInt 2)) () (EVar "LTBool")) (arm (PLit (LInt 3)) () (EVar "LTCon")) (arm (PLit (LInt 4)) () (EVar "LTClosure")) (arm (PLit (LInt 5)) () (EVar "LTStr")) (arm (PLit (LInt 6)) () (EVar "LTUnit")) (arm (PLit (LInt 7)) () (EVar "LTChar")) (arm (PLit (LInt 8)) () (EVar "LTUnknown")) (arm (PLit (LInt 9)) () (EVar "LTNum")) (arm (PLit (LInt 10)) () (EVar "LTFloatU")) (arm (PLit (LInt 11)) () (EVar "LTU64")) (arm (PLit (LInt 12)) () (EVar "LTI64")) (arm (PLit (LInt 13)) () (EVar "LTU64U")) (arm (PLit (LInt 14)) () (EVar "LTU32U")) (arm (PLit (LInt 15)) () (EVar "LTI32U")) (arm (PLit (LInt 16)) () (EVar "LTFloatS")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad LTy tag"))) (EVar "LTInt")))))
(DTypeSig false "wPrototype" (TyFun (TyCon "Writer") (TyFun (TyCon "Prototype") (TyCon "Unit"))))
(DFunDef false "wPrototype" ((PVar "w") (PCon "FuncProto" (PVar "convention") (PVar "ret") (PVar "params") (PVar "attrs"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wConvention") (EVar "w")) (EVar "convention"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "ret"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wParam")) (EVar "w")) (EVar "params"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "attrs")))))
(DFunDef false "wPrototype" ((PVar "w") (PCon "DataProto" (PVar "ty"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "ty")))))
(DTypeSig false "rPrototype" (TyFun (TyCon "Reader") (TyCon "Prototype")))
(DFunDef false "rPrototype" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "convention") (EApp (EVar "rConvention") (EVar "r"))) (DoLet false false (PVar "ret") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "params") (EApp (EApp (EVar "rList") (EVar "rParam")) (EVar "r"))) (DoLet false false (PVar "attrs") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "convention")) (EVar "ret")) (EVar "params")) (EVar "attrs"))))) (arm (PLit (LInt 1)) () (EApp (EVar "DataProto") (EApp (EVar "rStr") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Prototype tag"))) (EApp (EVar "DataProto") (ELit (LString "")))))))
(DTypeSig false "wConvention" (TyFun (TyCon "Writer") (TyFun (TyCon "CallConvention") (TyCon "Unit"))))
(DFunDef false "wConvention" ((PVar "w") (PCon "CCall")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wConvention" ((PVar "w") (PCon "TailCC")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wConvention" ((PVar "w") (PCon "FastCC")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DTypeSig false "rConvention" (TyFun (TyCon "Reader") (TyCon "CallConvention")))
(DFunDef false "rConvention" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "CCall")) (arm (PLit (LInt 1)) () (EVar "TailCC")) (arm (PLit (LInt 2)) () (EVar "FastCC")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CallConvention tag"))) (EVar "CCall")))))
(DTypeSig false "wParam" (TyFun (TyCon "Writer") (TyFun (TyCon "LlvmParam") (TyCon "Unit"))))
(DFunDef false "wParam" ((PVar "w") (PCon "LlvmParam" (PVar "ty") (PVar "register"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "register")))))
(DTypeSig false "rParam" (TyFun (TyCon "Reader") (TyCon "LlvmParam")))
(DFunDef false "rParam" ((PVar "r")) (EBlock (DoLet false false (PVar "ty") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "register") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "LlvmParam") (EVar "ty")) (EVar "register")))))
