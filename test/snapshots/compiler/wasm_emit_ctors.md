# META
source_lines=292
stages=DESUGAR,MARK
# SOURCE
-- Constructors and their types on Wasm: arity, ordinal, owner and struct name, for
-- user types, the runtime's own and tuples.

import ir.constructor_facts.{
  declaredCtorArity, declaredCtorOrdinal, declaredCtorOwner, declaredRuntimeType
}
import frontend.runtime_constructors.{
  RuntimeCtorId(..), RuntimeOwner(..), namedRuntimeCtor, runtimeCtorFact,
  runtimeCtorName, runtimeOwnerWord, runtimeRoster
}
import backend.wasm_symbol_names as WN
import backend.wasm_demand as WD
import ir.core_ir.{CHead(..), CTBranch(..)}
import support.ordmap.{omLookup}
import support.util.{listLen, minI, startsWith}
import backend.wasm_emit_prog.{Prog(..), WasmProgramIndex(..), progIndex}
import backend.wasm_emit_gaps.{gapOr, missOr}

-- The payload fields the root struct of a type with constructors `ctors` holds: the
-- positions every constructor fills, so a field all of them declare at one position is
-- read without knowing which one built the value.  A type with one constructor needs
-- none, since its reads name that constructor.
export
rootFieldCount : Prog -> List String -> Int
rootFieldCount _ ([] | [_]) = 0
rootFieldCount prog (c :: rest) =
  fold (n ctor => minI n (ctorArity prog ctor)) (ctorArity prog c) rest

-- The struct a read of field `ord` casts to: the root of the constructor's type when
-- the root holds that field, else the constructor's own struct.
export
fieldReadStruct : Prog -> String -> Int -> String
fieldReadStruct prog ctor ord =
  let ty = ctorTypeName prog ctor
  if ord < rootFieldCount prog (ctorsOfType prog ty) then
    typeRootName ty
  else
    ctorStructName ctor

export
isCtor : Prog -> String -> Bool
isCtor prog name =
  isSome (omLookup name (progIndex prog).ctor.arities)
    || isReservedCtor name
    || isSyntheticCtor name

isReservedCtor : String -> Bool
isReservedCtor name = match namedRuntimeCtor name
  Some id => match (runtimeCtorFact id).owner
    RuntimeOption => True
    RuntimeResult => True
    RuntimeOrdering => True
    _ => False
  None => False

-- The list's and Bool's constructors and the tuples, which no user table declares.  A
-- tuple of n is the one constructor `Tup<n>` of a type `$Tuple<n>`.
isSyntheticCtor : String -> Bool
isSyntheticCtor name = match namedRuntimeCtor name
  Some id => match (runtimeCtorFact id).owner
    RuntimeList => True
    RuntimeBool => True
    _ => False
  None => isTupleCtorName name

export
tupleCtorName : Int -> String
tupleCtorName n = "Tup" ++ intToString n

isTupleCtorName : String -> Bool
isTupleCtorName name =
  startsWith "Tup" name && allDigitsFrom (stringToChars name) 3

-- Tuple words below are physical Wasm names; tuple semantics use arity identity.
export
syntheticCtorType : String -> String
syntheticCtorType name = match namedRuntimeCtor name
  Some id => optionOr "" (runtimeOwnerWord (runtimeCtorFact id).owner)
  None => "$Tuple" ++ intToString (trailingIntOf name)

export
syntheticCtorOrdinal : String -> Int
syntheticCtorOrdinal name =
  optionOr 0 (map (id => (runtimeCtorFact id).ordinal) (namedRuntimeCtor name))

syntheticCtorArity : String -> Int
syntheticCtorArity name = match namedRuntimeCtor name
  Some id => (runtimeCtorFact id).arity
  None => (runtimeCtorFact (RuntimeTupleCtor (trailingIntOf name))).arity

runtimeCtorsOfTypeW : String -> List String
runtimeCtorsOfTypeW ty =
  flatMap
    (owner =>
      if runtimeOwnerWord owner == Some ty then
        filterMap runtimeCtorName (runtimeRoster owner)
      else
        [])
    [RuntimeList, RuntimeOption, RuntimeResult, RuntimeOrdering, RuntimeBool]

export
ctorArity : Prog -> String -> Int
ctorArity prog name = match declaredCtorArity (progIndex prog).ctor name
  Some arity => arity
  None =>
    if isSyntheticCtor name then
      syntheticCtorArity name
    else
      reservedCtorArity name

-- the physical type a constructor's values have: for a runtime constructor of the
-- program's own `Option`, `Result` or `Ordering`, the reserved type
ctorTypeName : Prog -> String -> String
ctorTypeName prog name = match declaredCtorOwner (progIndex prog).ctor name
  Some ty =>
    if isReservedCtor name then
      optionOr ty (declaredRuntimeType (progIndex prog).ctor ty)
    else
      ty
  None => match namedRuntimeCtor name
    Some id => optionOr "" (runtimeOwnerWord (runtimeCtorFact id).owner)
    None =>
      if isTupleCtorName name then
        syntheticCtorType name
      else
        missOr prog ("ref-mode: unknown constructor '" ++ name ++ "'") "0"

export
ctorOrdinal : Prog -> String -> Int
ctorOrdinal prog name =
  if isReservedCtor name then
    syntheticCtorOrdinal name
  else match declaredCtorOrdinal (progIndex prog).ctor name
    Some ordinal => ordinal
    None => syntheticCtorOrdinal name

-- the ordinal to discriminate a decision-tree switch HEAD against.  Built-in list
-- heads keep their reserved ordinal (Cons=0/Nil=1) regardless of a poisoning user
-- ctor of the same name; every other head keys off `ctorOrdinal` (a user `HCon
-- "Cons"` thus gets its declaration-order ordinal).  Distinguished by the CHead
-- (`HCons`/`HNil` vs `HCon`), the only signal that survives the bare-name ctor table.
export
ordinalOfHead : Prog -> CHead -> Int
ordinalOfHead _ HCons = syntheticCtorOrdinal "Cons"
ordinalOfHead _ HNil = syntheticCtorOrdinal "Nil"
ordinalOfHead prog h = ctorOrdinal prog (fstConHead prog h)

export
ctorsOfType : Prog -> String -> List String
ctorsOfType prog ty = match omLookup ty (progIndex prog).ctor.rosters
  Some roster => roster
  None =>
    if isTupleType ty then
      [tupleCtorName (tupleTypeArity ty)]
    else
      runtimeCtorsOfTypeW ty

-- a synthetic tuple type name "$Tuple<n>" and its arity.
isTupleType : String -> Bool
isTupleType ty = startsWith "$Tuple" ty

tupleTypeArity : String -> Int
tupleTypeArity ty = trailingIntOf ty

-- the number of ctors a type has (the br_table's slot count).
export
typeCtorCount : Prog -> String -> Int
typeCtorCount prog ty = listLen (ctorsOfType prog ty)

-- the type a switch's branches discriminate (all branches share one type — take the
-- first ADT head's ctor's owning type).
export
switchTypeName : Prog -> List CTBranch -> String
switchTypeName prog [] = missOr prog "ref-mode: empty constructor switch" "0"
-- A list head is of the built-in `List` even where the program declares a `Cons` of its
-- own, whose type is what `ctorTypeName "Cons"` answers.
switchTypeName _ ((CTBranch HCons _) :: _) = "List"
switchTypeName _ ((CTBranch HNil _) :: _) = "List"
switchTypeName prog ((CTBranch h _) :: rest) = match conHeadInfo h
  Some (c, _) => ctorTypeName prog c
  None => switchTypeName prog rest

-- The constructor a head tests for, and its arity.  Lists and tuples have the names
-- `isSyntheticCtor` knows.
export
conHeadInfo : CHead -> Option (String, Int)
conHeadInfo (HCon c a) = Some (c, a)
conHeadInfo HCons = Some ("Cons", 2)
conHeadInfo HNil = Some ("Nil", 0)
conHeadInfo (HTuple n) = Some (tupleCtorName n, n)
conHeadInfo _ = None

export
conHeadInfoUnsafe : Prog -> CHead -> (String, Int)
conHeadInfoUnsafe prog h = match conHeadInfo h
  Some p => p
  None => gapOr
    prog
    "ref-mode: non-constructor head in a constructor switch (HCons/HNil/HTuple are W7)"
    ("0", 0)

-- The lowering names Ordering's ctors `Lt`/`Eq`/`Gt` (capitalized — see
-- llvm_emit.reservedTag).
export
isReservedType : String -> Bool
isReservedType ty =
  any
    (owner => runtimeOwnerWord owner == Some ty)
    [RuntimeOption, RuntimeResult, RuntimeOrdering]

export
reservedCtorArity : String -> Int
reservedCtorArity name =
  optionOr 0 (map (id => (runtimeCtorFact id).arity) (namedRuntimeCtor name))

-- a per-type root struct type name and a per-ctor struct type name.  Prefixed to
-- avoid colliding with the fixed $float / $boxint scaffolding.  The type word
-- carries its module id (`my prog.T`, `café.T`), which need not be a WAT
-- identifier, so it is spelled through `injectiveIdent`.
export
typeRootName : String -> String
typeRootName ty =
  if ty == "List" || isReservedType ty || startsWith "$Tuple" ty then
    WD.reservedTypeRootName ty
  else
    WN.wasmName (WN.WUserType ty)

-- The struct type of a constructor's cell.  A program may declare a `Cons` of its own,
-- since the list's is syntax and not a prelude declaration: a user's constructor is
-- named through `WConstructorType`, which keeps it apart from the list's `$C_Cons`.
-- Code that means the list's cell names it by the head (`headCtorStructName`) or by its
-- own flag, never by the bare name `Cons`.
export
ctorStructName : String -> String
ctorStructName ctor
  | isReservedCtor ctor || isTupleCtorName ctor = "C_" ++ ctor
  | otherwise = WN.wasmName (WN.WConstructorType ctor)

-- the struct type a switch on this head casts to: `HCons` is the list's own cell,
-- `HCon "Cons"` a user's
export
headCtorStructName : Prog -> CHead -> String
headCtorStructName _ HCons = "C_Cons"
headCtorStructName _ HNil = "C_Nil"
headCtorStructName prog h = ctorStructName (fstConHead prog h)

fstConHead : Prog -> CHead -> String
fstConHead prog h = match conHeadInfo h
  Some (c, _) => c
  None =>
    missOr
      prog
      "ref-mode: non-constructor head where a ctor struct id was needed"
      "0"

-- the number a tuple's name ends in: 3 for `Tup3`, 12 for `$Tuple12`
trailingIntOf : String -> Int
trailingIntOf s =
  let cs = stringToChars s
  trailingIntGo cs (firstDigitIdx cs 0) 0

firstDigitIdx : Array Char -> Int -> Int
firstDigitIdx cs i =
  if i >= arrayLength cs then
    i
  else if isDigitCh (charCode (arrayGetUnsafe i cs)) then
    i
  else
    firstDigitIdx cs (i + 1)

trailingIntGo : Array Char -> Int -> Int -> Int
trailingIntGo cs i acc =
  if i >= arrayLength cs then
    acc
  else
    trailingIntGo cs (i + 1) (acc * 10 + (charCode (arrayGetUnsafe i cs) - 48))

isDigitCh : Int -> Bool
isDigitCh c = c >= 48 && c <= 57

-- whether [cs] has digits from [i] on, and nothing else
allDigitsFrom : Array Char -> Int -> Bool
allDigitsFrom cs i = if i >= arrayLength cs then False else allDigitsGo cs i

allDigitsGo : Array Char -> Int -> Bool
allDigitsGo cs i =
  if i >= arrayLength cs then
    True
  else if isDigitCh (charCode (arrayGetUnsafe i cs)) then
    allDigitsGo cs (i + 1)
  else
    False
# DESUGAR
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "declaredCtorArity" false) (mem "declaredCtorOrdinal" false) (mem "declaredCtorOwner" false) (mem "declaredRuntimeType" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeCtorId" true) (mem "RuntimeOwner" true) (mem "namedRuntimeCtor" false) (mem "runtimeCtorFact" false) (mem "runtimeCtorName" false) (mem "runtimeOwnerWord" false) (mem "runtimeRoster" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CHead" true) (mem "CTBranch" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "minI" false) (mem "startsWith" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WasmProgramIndex" true) (mem "progIndex" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapOr" false) (mem "missOr" false))))
(DTypeSig true "rootFieldCount" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "rootFieldCount" (PWild (POr (PList) (PList PWild))) (ELit (LInt 0)))
(DFunDef false "rootFieldCount" ((PVar "prog") (PCons (PVar "c") (PVar "rest"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "ctor")) (EApp (EApp (EVar "minI") (EVar "n")) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))))) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "c"))) (EVar "rest")))
(DTypeSig true "fieldReadStruct" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "fieldReadStruct" ((PVar "prog") (PVar "ctor") (PVar "ord")) (EBlock (DoLet false false (PVar "ty") (EApp (EApp (EVar "ctorTypeName") (EVar "prog")) (EVar "ctor"))) (DoExpr (EIf (EBinOp "<" (EVar "ord") (EApp (EApp (EVar "rootFieldCount") (EVar "prog")) (EApp (EApp (EVar "ctorsOfType") (EVar "prog")) (EVar "ty")))) (EApp (EVar "typeRootName") (EVar "ty")) (EApp (EVar "ctorStructName") (EVar "ctor"))))))
(DTypeSig true "isCtor" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCtor" ((PVar "prog") (PVar "name")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor") "arities"))) (EApp (EVar "isReservedCtor") (EVar "name"))) (EApp (EVar "isSyntheticCtor") (EVar "name"))))
(DTypeSig false "isReservedCtor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isReservedCtor" ((PVar "name")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner") (arm (PCon "RuntimeOption") () (EVar "True")) (arm (PCon "RuntimeResult") () (EVar "True")) (arm (PCon "RuntimeOrdering") () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isSyntheticCtor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSyntheticCtor" ((PVar "name")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner") (arm (PCon "RuntimeList") () (EVar "True")) (arm (PCon "RuntimeBool") () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EApp (EVar "isTupleCtorName") (EVar "name")))))
(DTypeSig true "tupleCtorName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "tupleCtorName" ((PVar "n")) (EBinOp "++" (ELit (LString "Tup")) (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "isTupleCtorName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleCtorName" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "Tup"))) (EVar "name")) (EApp (EApp (EVar "allDigitsFrom") (EApp (EVar "stringToChars") (EVar "name"))) (ELit (LInt 3)))))
(DTypeSig true "syntheticCtorType" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "syntheticCtorType" ((PVar "name")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "runtimeOwnerWord") (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner")))) (arm (PCon "None") () (EBinOp "++" (ELit (LString "$Tuple")) (EApp (EVar "intToString") (EApp (EVar "trailingIntOf") (EVar "name")))))))
(DTypeSig true "syntheticCtorOrdinal" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "syntheticCtorOrdinal" ((PVar "name")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "map") (ELam ((PVar "id")) (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "ordinal"))) (EApp (EVar "namedRuntimeCtor") (EVar "name")))))
(DTypeSig false "syntheticCtorArity" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "syntheticCtorArity" ((PVar "name")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "arity")) (arm (PCon "None") () (EFieldAccess (EApp (EVar "runtimeCtorFact") (EApp (EVar "RuntimeTupleCtor") (EApp (EVar "trailingIntOf") (EVar "name")))) "arity"))))
(DTypeSig false "runtimeCtorsOfTypeW" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "runtimeCtorsOfTypeW" ((PVar "ty")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "owner")) (EIf (EBinOp "==" (EApp (EVar "runtimeOwnerWord") (EVar "owner")) (EApp (EVar "Some") (EVar "ty"))) (EApp (EApp (EVar "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "owner"))) (EListLit)))) (EListLit (EVar "RuntimeList") (EVar "RuntimeOption") (EVar "RuntimeResult") (EVar "RuntimeOrdering") (EVar "RuntimeBool"))))
(DTypeSig true "ctorArity" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ctorArity" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor")) (EVar "name")) (arm (PCon "Some" (PVar "arity")) () (EVar "arity")) (arm (PCon "None") () (EIf (EApp (EVar "isSyntheticCtor") (EVar "name")) (EApp (EVar "syntheticCtorArity") (EVar "name")) (EApp (EVar "reservedCtorArity") (EVar "name"))))))
(DTypeSig false "ctorTypeName" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ctorTypeName" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "declaredCtorOwner") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor")) (EVar "name")) (arm (PCon "Some" (PVar "ty")) () (EIf (EApp (EVar "isReservedCtor") (EVar "name")) (EApp (EApp (EVar "optionOr") (EVar "ty")) (EApp (EApp (EVar "declaredRuntimeType") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor")) (EVar "ty"))) (EVar "ty"))) (arm (PCon "None") () (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "runtimeOwnerWord") (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner")))) (arm (PCon "None") () (EIf (EApp (EVar "isTupleCtorName") (EVar "name")) (EApp (EVar "syntheticCtorType") (EVar "name")) (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "ref-mode: unknown constructor '")) (EVar "name")) (ELit (LString "'")))) (ELit (LString "0")))))))))
(DTypeSig true "ctorOrdinal" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ctorOrdinal" ((PVar "prog") (PVar "name")) (EIf (EApp (EVar "isReservedCtor") (EVar "name")) (EApp (EVar "syntheticCtorOrdinal") (EVar "name")) (EMatch (EApp (EApp (EVar "declaredCtorOrdinal") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor")) (EVar "name")) (arm (PCon "Some" (PVar "ordinal")) () (EVar "ordinal")) (arm (PCon "None") () (EApp (EVar "syntheticCtorOrdinal") (EVar "name"))))))
(DTypeSig true "ordinalOfHead" (TyFun (TyCon "Prog") (TyFun (TyCon "CHead") (TyCon "Int"))))
(DFunDef false "ordinalOfHead" (PWild (PCon "HCons")) (EApp (EVar "syntheticCtorOrdinal") (ELit (LString "Cons"))))
(DFunDef false "ordinalOfHead" (PWild (PCon "HNil")) (EApp (EVar "syntheticCtorOrdinal") (ELit (LString "Nil"))))
(DFunDef false "ordinalOfHead" ((PVar "prog") (PVar "h")) (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EApp (EApp (EVar "fstConHead") (EVar "prog")) (EVar "h"))))
(DTypeSig true "ctorsOfType" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorsOfType" ((PVar "prog") (PVar "ty")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor") "rosters")) (arm (PCon "Some" (PVar "roster")) () (EVar "roster")) (arm (PCon "None") () (EIf (EApp (EVar "isTupleType") (EVar "ty")) (EListLit (EApp (EVar "tupleCtorName") (EApp (EVar "tupleTypeArity") (EVar "ty")))) (EApp (EVar "runtimeCtorsOfTypeW") (EVar "ty"))))))
(DTypeSig false "isTupleType" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleType" ((PVar "ty")) (EApp (EApp (EVar "startsWith") (ELit (LString "$Tuple"))) (EVar "ty")))
(DTypeSig false "tupleTypeArity" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "tupleTypeArity" ((PVar "ty")) (EApp (EVar "trailingIntOf") (EVar "ty")))
(DTypeSig true "typeCtorCount" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "typeCtorCount" ((PVar "prog") (PVar "ty")) (EApp (EVar "listLen") (EApp (EApp (EVar "ctorsOfType") (EVar "prog")) (EVar "ty"))))
(DTypeSig true "switchTypeName" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyCon "String"))))
(DFunDef false "switchTypeName" ((PVar "prog") (PList)) (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (ELit (LString "ref-mode: empty constructor switch"))) (ELit (LString "0"))))
(DFunDef false "switchTypeName" (PWild (PCons (PCon "CTBranch" (PCon "HCons") PWild) PWild)) (ELit (LString "List")))
(DFunDef false "switchTypeName" (PWild (PCons (PCon "CTBranch" (PCon "HNil") PWild) PWild)) (ELit (LString "List")))
(DFunDef false "switchTypeName" ((PVar "prog") (PCons (PCon "CTBranch" (PVar "h") PWild) (PVar "rest"))) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PTuple (PVar "c") PWild)) () (EApp (EApp (EVar "ctorTypeName") (EVar "prog")) (EVar "c"))) (arm (PCon "None") () (EApp (EApp (EVar "switchTypeName") (EVar "prog")) (EVar "rest")))))
(DTypeSig true "conHeadInfo" (TyFun (TyCon "CHead") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "conHeadInfo" ((PCon "HCon" (PVar "c") (PVar "a"))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "a"))))
(DFunDef false "conHeadInfo" ((PCon "HCons")) (EApp (EVar "Some") (ETuple (ELit (LString "Cons")) (ELit (LInt 2)))))
(DFunDef false "conHeadInfo" ((PCon "HNil")) (EApp (EVar "Some") (ETuple (ELit (LString "Nil")) (ELit (LInt 0)))))
(DFunDef false "conHeadInfo" ((PCon "HTuple" (PVar "n"))) (EApp (EVar "Some") (ETuple (EApp (EVar "tupleCtorName") (EVar "n")) (EVar "n"))))
(DFunDef false "conHeadInfo" (PWild) (EVar "None"))
(DTypeSig true "conHeadInfoUnsafe" (TyFun (TyCon "Prog") (TyFun (TyCon "CHead") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "conHeadInfoUnsafe" ((PVar "prog") (PVar "h")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PVar "p")) () (EVar "p")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "ref-mode: non-constructor head in a constructor switch (HCons/HNil/HTuple are W7)"))) (ETuple (ELit (LString "0")) (ELit (LInt 0)))))))
(DTypeSig true "isReservedType" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isReservedType" ((PVar "ty")) (EApp (EApp (EVar "any") (ELam ((PVar "owner")) (EBinOp "==" (EApp (EVar "runtimeOwnerWord") (EVar "owner")) (EApp (EVar "Some") (EVar "ty"))))) (EListLit (EVar "RuntimeOption") (EVar "RuntimeResult") (EVar "RuntimeOrdering"))))
(DTypeSig true "reservedCtorArity" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "reservedCtorArity" ((PVar "name")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "map") (ELam ((PVar "id")) (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "arity"))) (EApp (EVar "namedRuntimeCtor") (EVar "name")))))
(DTypeSig true "typeRootName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typeRootName" ((PVar "ty")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "ty") (ELit (LString "List"))) (EApp (EVar "isReservedType") (EVar "ty"))) (EApp (EApp (EVar "startsWith") (ELit (LString "$Tuple"))) (EVar "ty"))) (EApp (EVar "WD.reservedTypeRootName") (EVar "ty")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserType") (EVar "ty")))))
(DTypeSig true "ctorStructName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ctorStructName" ((PVar "ctor")) (EIf (EBinOp "||" (EApp (EVar "isReservedCtor") (EVar "ctor")) (EApp (EVar "isTupleCtorName") (EVar "ctor"))) (EBinOp "++" (ELit (LString "C_")) (EVar "ctor")) (EIf (EVar "otherwise") (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WConstructorType") (EVar "ctor"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "headCtorStructName" (TyFun (TyCon "Prog") (TyFun (TyCon "CHead") (TyCon "String"))))
(DFunDef false "headCtorStructName" (PWild (PCon "HCons")) (ELit (LString "C_Cons")))
(DFunDef false "headCtorStructName" (PWild (PCon "HNil")) (ELit (LString "C_Nil")))
(DFunDef false "headCtorStructName" ((PVar "prog") (PVar "h")) (EApp (EVar "ctorStructName") (EApp (EApp (EVar "fstConHead") (EVar "prog")) (EVar "h"))))
(DTypeSig false "fstConHead" (TyFun (TyCon "Prog") (TyFun (TyCon "CHead") (TyCon "String"))))
(DFunDef false "fstConHead" ((PVar "prog") (PVar "h")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PTuple (PVar "c") PWild)) () (EVar "c")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (ELit (LString "ref-mode: non-constructor head where a ctor struct id was needed"))) (ELit (LString "0"))))))
(DTypeSig false "trailingIntOf" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "trailingIntOf" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "trailingIntGo") (EVar "cs")) (EApp (EApp (EVar "firstDigitIdx") (EVar "cs")) (ELit (LInt 0)))) (ELit (LInt 0))))))
(DTypeSig false "firstDigitIdx" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "firstDigitIdx" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "i") (EIf (EApp (EVar "isDigitCh") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EVar "i") (EApp (EApp (EVar "firstDigitIdx") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "trailingIntGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trailingIntGo" ((PVar "cs") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "acc") (EApp (EApp (EApp (EVar "trailingIntGo") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EBinOp "-" (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (ELit (LInt 48)))))))
(DTypeSig false "isDigitCh" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isDigitCh" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))))
(DTypeSig false "allDigitsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "allDigitsFrom" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "False") (EApp (EApp (EVar "allDigitsGo") (EVar "cs")) (EVar "i"))))
(DTypeSig false "allDigitsGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "allDigitsGo" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "True") (EIf (EApp (EVar "isDigitCh") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EVar "allDigitsGo") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "False"))))
# MARK
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "declaredCtorArity" false) (mem "declaredCtorOrdinal" false) (mem "declaredCtorOwner" false) (mem "declaredRuntimeType" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeCtorId" true) (mem "RuntimeOwner" true) (mem "namedRuntimeCtor" false) (mem "runtimeCtorFact" false) (mem "runtimeCtorName" false) (mem "runtimeOwnerWord" false) (mem "runtimeRoster" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CHead" true) (mem "CTBranch" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "minI" false) (mem "startsWith" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WasmProgramIndex" true) (mem "progIndex" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapOr" false) (mem "missOr" false))))
(DTypeSig true "rootFieldCount" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "rootFieldCount" (PWild (POr (PList) (PList PWild))) (ELit (LInt 0)))
(DFunDef false "rootFieldCount" ((PVar "prog") (PCons (PVar "c") (PVar "rest"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "ctor")) (EApp (EApp (EVar "minI") (EVar "n")) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))))) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "c"))) (EVar "rest")))
(DTypeSig true "fieldReadStruct" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "fieldReadStruct" ((PVar "prog") (PVar "ctor") (PVar "ord")) (EBlock (DoLet false false (PVar "ty") (EApp (EApp (EVar "ctorTypeName") (EVar "prog")) (EVar "ctor"))) (DoExpr (EIf (EBinOp "<" (EVar "ord") (EApp (EApp (EVar "rootFieldCount") (EVar "prog")) (EApp (EApp (EVar "ctorsOfType") (EVar "prog")) (EVar "ty")))) (EApp (EVar "typeRootName") (EVar "ty")) (EApp (EVar "ctorStructName") (EVar "ctor"))))))
(DTypeSig true "isCtor" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCtor" ((PVar "prog") (PVar "name")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor") "arities"))) (EApp (EVar "isReservedCtor") (EVar "name"))) (EApp (EVar "isSyntheticCtor") (EVar "name"))))
(DTypeSig false "isReservedCtor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isReservedCtor" ((PVar "name")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner") (arm (PCon "RuntimeOption") () (EVar "True")) (arm (PCon "RuntimeResult") () (EVar "True")) (arm (PCon "RuntimeOrdering") () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isSyntheticCtor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSyntheticCtor" ((PVar "name")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner") (arm (PCon "RuntimeList") () (EVar "True")) (arm (PCon "RuntimeBool") () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EApp (EVar "isTupleCtorName") (EVar "name")))))
(DTypeSig true "tupleCtorName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "tupleCtorName" ((PVar "n")) (EBinOp "++" (ELit (LString "Tup")) (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "isTupleCtorName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleCtorName" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "Tup"))) (EVar "name")) (EApp (EApp (EVar "allDigitsFrom") (EApp (EVar "stringToChars") (EVar "name"))) (ELit (LInt 3)))))
(DTypeSig true "syntheticCtorType" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "syntheticCtorType" ((PVar "name")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "runtimeOwnerWord") (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner")))) (arm (PCon "None") () (EBinOp "++" (ELit (LString "$Tuple")) (EApp (EVar "intToString") (EApp (EVar "trailingIntOf") (EVar "name")))))))
(DTypeSig true "syntheticCtorOrdinal" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "syntheticCtorOrdinal" ((PVar "name")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "ordinal"))) (EApp (EVar "namedRuntimeCtor") (EVar "name")))))
(DTypeSig false "syntheticCtorArity" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "syntheticCtorArity" ((PVar "name")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "arity")) (arm (PCon "None") () (EFieldAccess (EApp (EVar "runtimeCtorFact") (EApp (EVar "RuntimeTupleCtor") (EApp (EVar "trailingIntOf") (EVar "name")))) "arity"))))
(DTypeSig false "runtimeCtorsOfTypeW" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "runtimeCtorsOfTypeW" ((PVar "ty")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "owner")) (EIf (EBinOp "==" (EApp (EVar "runtimeOwnerWord") (EVar "owner")) (EApp (EVar "Some") (EVar "ty"))) (EApp (EApp (EMethodRef "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "owner"))) (EListLit)))) (EListLit (EVar "RuntimeList") (EVar "RuntimeOption") (EVar "RuntimeResult") (EVar "RuntimeOrdering") (EVar "RuntimeBool"))))
(DTypeSig true "ctorArity" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ctorArity" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor")) (EVar "name")) (arm (PCon "Some" (PVar "arity")) () (EVar "arity")) (arm (PCon "None") () (EIf (EApp (EVar "isSyntheticCtor") (EVar "name")) (EApp (EVar "syntheticCtorArity") (EVar "name")) (EApp (EVar "reservedCtorArity") (EVar "name"))))))
(DTypeSig false "ctorTypeName" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ctorTypeName" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "declaredCtorOwner") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor")) (EVar "name")) (arm (PCon "Some" (PVar "ty")) () (EIf (EApp (EVar "isReservedCtor") (EVar "name")) (EApp (EApp (EVar "optionOr") (EVar "ty")) (EApp (EApp (EVar "declaredRuntimeType") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor")) (EVar "ty"))) (EVar "ty"))) (arm (PCon "None") () (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "runtimeOwnerWord") (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner")))) (arm (PCon "None") () (EIf (EApp (EVar "isTupleCtorName") (EVar "name")) (EApp (EVar "syntheticCtorType") (EVar "name")) (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "ref-mode: unknown constructor '")) (EVar "name")) (ELit (LString "'")))) (ELit (LString "0")))))))))
(DTypeSig true "ctorOrdinal" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ctorOrdinal" ((PVar "prog") (PVar "name")) (EIf (EApp (EVar "isReservedCtor") (EVar "name")) (EApp (EVar "syntheticCtorOrdinal") (EVar "name")) (EMatch (EApp (EApp (EVar "declaredCtorOrdinal") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor")) (EVar "name")) (arm (PCon "Some" (PVar "ordinal")) () (EVar "ordinal")) (arm (PCon "None") () (EApp (EVar "syntheticCtorOrdinal") (EVar "name"))))))
(DTypeSig true "ordinalOfHead" (TyFun (TyCon "Prog") (TyFun (TyCon "CHead") (TyCon "Int"))))
(DFunDef false "ordinalOfHead" (PWild (PCon "HCons")) (EApp (EVar "syntheticCtorOrdinal") (ELit (LString "Cons"))))
(DFunDef false "ordinalOfHead" (PWild (PCon "HNil")) (EApp (EVar "syntheticCtorOrdinal") (ELit (LString "Nil"))))
(DFunDef false "ordinalOfHead" ((PVar "prog") (PVar "h")) (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EApp (EApp (EVar "fstConHead") (EVar "prog")) (EVar "h"))))
(DTypeSig true "ctorsOfType" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorsOfType" ((PVar "prog") (PVar "ty")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor") "rosters")) (arm (PCon "Some" (PVar "roster")) () (EVar "roster")) (arm (PCon "None") () (EIf (EApp (EVar "isTupleType") (EVar "ty")) (EListLit (EApp (EVar "tupleCtorName") (EApp (EVar "tupleTypeArity") (EVar "ty")))) (EApp (EVar "runtimeCtorsOfTypeW") (EVar "ty"))))))
(DTypeSig false "isTupleType" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleType" ((PVar "ty")) (EApp (EApp (EVar "startsWith") (ELit (LString "$Tuple"))) (EVar "ty")))
(DTypeSig false "tupleTypeArity" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "tupleTypeArity" ((PVar "ty")) (EApp (EVar "trailingIntOf") (EVar "ty")))
(DTypeSig true "typeCtorCount" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "typeCtorCount" ((PVar "prog") (PVar "ty")) (EApp (EVar "listLen") (EApp (EApp (EVar "ctorsOfType") (EVar "prog")) (EVar "ty"))))
(DTypeSig true "switchTypeName" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyCon "String"))))
(DFunDef false "switchTypeName" ((PVar "prog") (PList)) (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (ELit (LString "ref-mode: empty constructor switch"))) (ELit (LString "0"))))
(DFunDef false "switchTypeName" (PWild (PCons (PCon "CTBranch" (PCon "HCons") PWild) PWild)) (ELit (LString "List")))
(DFunDef false "switchTypeName" (PWild (PCons (PCon "CTBranch" (PCon "HNil") PWild) PWild)) (ELit (LString "List")))
(DFunDef false "switchTypeName" ((PVar "prog") (PCons (PCon "CTBranch" (PVar "h") PWild) (PVar "rest"))) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PTuple (PVar "c") PWild)) () (EApp (EApp (EVar "ctorTypeName") (EVar "prog")) (EVar "c"))) (arm (PCon "None") () (EApp (EApp (EVar "switchTypeName") (EVar "prog")) (EVar "rest")))))
(DTypeSig true "conHeadInfo" (TyFun (TyCon "CHead") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "conHeadInfo" ((PCon "HCon" (PVar "c") (PVar "a"))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "a"))))
(DFunDef false "conHeadInfo" ((PCon "HCons")) (EApp (EVar "Some") (ETuple (ELit (LString "Cons")) (ELit (LInt 2)))))
(DFunDef false "conHeadInfo" ((PCon "HNil")) (EApp (EVar "Some") (ETuple (ELit (LString "Nil")) (ELit (LInt 0)))))
(DFunDef false "conHeadInfo" ((PCon "HTuple" (PVar "n"))) (EApp (EVar "Some") (ETuple (EApp (EVar "tupleCtorName") (EVar "n")) (EVar "n"))))
(DFunDef false "conHeadInfo" (PWild) (EVar "None"))
(DTypeSig true "conHeadInfoUnsafe" (TyFun (TyCon "Prog") (TyFun (TyCon "CHead") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "conHeadInfoUnsafe" ((PVar "prog") (PVar "h")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PVar "p")) () (EVar "p")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "ref-mode: non-constructor head in a constructor switch (HCons/HNil/HTuple are W7)"))) (ETuple (ELit (LString "0")) (ELit (LInt 0)))))))
(DTypeSig true "isReservedType" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isReservedType" ((PVar "ty")) (EApp (EApp (EDictApp "any") (ELam ((PVar "owner")) (EBinOp "==" (EApp (EVar "runtimeOwnerWord") (EVar "owner")) (EApp (EVar "Some") (EVar "ty"))))) (EListLit (EVar "RuntimeOption") (EVar "RuntimeResult") (EVar "RuntimeOrdering"))))
(DTypeSig true "reservedCtorArity" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "reservedCtorArity" ((PVar "name")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "arity"))) (EApp (EVar "namedRuntimeCtor") (EVar "name")))))
(DTypeSig true "typeRootName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typeRootName" ((PVar "ty")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "ty") (ELit (LString "List"))) (EApp (EVar "isReservedType") (EVar "ty"))) (EApp (EApp (EVar "startsWith") (ELit (LString "$Tuple"))) (EVar "ty"))) (EApp (EVar "WD.reservedTypeRootName") (EVar "ty")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserType") (EVar "ty")))))
(DTypeSig true "ctorStructName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ctorStructName" ((PVar "ctor")) (EIf (EBinOp "||" (EApp (EVar "isReservedCtor") (EVar "ctor")) (EApp (EVar "isTupleCtorName") (EVar "ctor"))) (EBinOp "++" (ELit (LString "C_")) (EVar "ctor")) (EIf (EVar "otherwise") (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WConstructorType") (EVar "ctor"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "headCtorStructName" (TyFun (TyCon "Prog") (TyFun (TyCon "CHead") (TyCon "String"))))
(DFunDef false "headCtorStructName" (PWild (PCon "HCons")) (ELit (LString "C_Cons")))
(DFunDef false "headCtorStructName" (PWild (PCon "HNil")) (ELit (LString "C_Nil")))
(DFunDef false "headCtorStructName" ((PVar "prog") (PVar "h")) (EApp (EVar "ctorStructName") (EApp (EApp (EVar "fstConHead") (EVar "prog")) (EVar "h"))))
(DTypeSig false "fstConHead" (TyFun (TyCon "Prog") (TyFun (TyCon "CHead") (TyCon "String"))))
(DFunDef false "fstConHead" ((PVar "prog") (PVar "h")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PTuple (PVar "c") PWild)) () (EVar "c")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (ELit (LString "ref-mode: non-constructor head where a ctor struct id was needed"))) (ELit (LString "0"))))))
(DTypeSig false "trailingIntOf" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "trailingIntOf" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "trailingIntGo") (EVar "cs")) (EApp (EApp (EVar "firstDigitIdx") (EVar "cs")) (ELit (LInt 0)))) (ELit (LInt 0))))))
(DTypeSig false "firstDigitIdx" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "firstDigitIdx" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "i") (EIf (EApp (EVar "isDigitCh") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EVar "i") (EApp (EApp (EVar "firstDigitIdx") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "trailingIntGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trailingIntGo" ((PVar "cs") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "acc") (EApp (EApp (EApp (EVar "trailingIntGo") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EBinOp "-" (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (ELit (LInt 48)))))))
(DTypeSig false "isDigitCh" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isDigitCh" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))))
(DTypeSig false "allDigitsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "allDigitsFrom" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "False") (EApp (EApp (EVar "allDigitsGo") (EVar "cs")) (EVar "i"))))
(DTypeSig false "allDigitsGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "allDigitsGo" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "True") (EIf (EApp (EVar "isDigitCh") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EVar "allDigitsGo") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "False"))))
