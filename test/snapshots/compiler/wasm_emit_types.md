# META
source_lines=214
stages=DESUGAR,MARK
# SOURCE
-- The module's type section.

import ir.constructor_facts.{declaredRuntimeType}
import frontend.runtime_constructors.{
  RuntimeOwner(..), runtimeCtorName, runtimeRoster
}
import backend.wasm_demand.{slotTypeMax}
import backend.wasm_closures as WC
import list.{range, replicate}
import support.util.{contains, filterList, joinWith, reverseL}
import backend.wasm_preamble_strings.{strTypeLines}
import backend.wasm_preamble_closures.{closTypeLines}
import backend.wasm_emit_state.{WasmEmit(..), emitDemandW}
import backend.wasm_emit_prog.{
  Prog(..), WasmProgramIndex(..), progEmit, progIndex
}
import backend.wasm_emit_ctors.{
  ctorArity, ctorStructName, ctorsOfType, isReservedType, reservedCtorArity,
  rootFieldCount, syntheticCtorType, tupleCtorName, typeRootName
}

-- The module's types, in one recursive group.  A type with constructors is a root struct
-- and one struct a constructor with fields, each holding its constructor's i32 tag
-- first: without the tag, two constructors with the same fields would be one type.  A
-- constructor without fields is an i31 and has no struct.
export
emitTypeSection : Prog -> WC.ClosureReach -> List String
emitTypeSection prog reach =
  let cells = WC.closureCells reach
  let userTypes = userTypesWithCtors prog
  let userStructs = flatMap (emitTypeStructs prog) userTypes
  let reservedStructs = emitReservedStructs prog
  let closTypes =
    if contains "clos" (emitDemandW (progEmit prog)).representationTypes then
      closTypeLines cells
    else
      []
  let strTypes =
    if contains "str" (emitDemandW (progEmit prog)).representationTypes then
      strTypeLines
    else
      []
  let slotTypes =
    slotTypeLines
      ((emitDemandW (progEmit prog)).methodSlotTypes
        ++ map
          (n => WC.slotTypeName (n + 1))
          (filterList WC.isDirectArity cells))
  let containerTypes = emitContainerTypes (progEmit prog)
  [
      "  ;; ── §3 type section (rec group) — §3.4 ADT structs + §8.6 (ref eq)/i31 ──",
      "  (rec",
      "    ;; layer-17 §2.1: boxed Int outside ±2^30 (the $mdk_box_int/$mdk_unbox_int seam).",
      "    (type $boxint (sub final (struct (field i64))))",
      "    ;; boxed Float (§3.3) — declared, unused until a Float fixture needs it.",
      "    (type $float (sub final (struct (field f64))))",
      -- A dictionary is a method table (llvm_emit's `[hdr | supers | slots | requires]`):
      -- field 0 = i32 header (the instance key's `dictTag`), field 1 = a $dictarr holding
      -- the supers then the `requires` dictionaries, field 2 = a $slotarr holding one
      -- $slotN function per interface method, in declaration order, field 3 = a $dictarr
      -- holding, per slot, the `$clos` of the impl's own value count (see "method
      -- tables").  A word that is not a $dict (the i31 0 of an unconstrained witness)
      -- has no slots.
      "    (type $dictarr (array (mut (ref eq))))",
      "    (type $slotarr (array funcref))",
      "    (type $dict (sub final (struct (field i32) (field (ref $dictarr)) (field (ref $slotarr)) (field (ref $dictarr)))))",
    ]
    ++ slotTypes
    ++ strTypes
    ++ closTypes
    ++ userStructs
    ++ reservedStructs
    ++ containerTypes
    ++ ["  )"]

-- The declaration of each slot function type the demand plan lists: `$slotN` takes
-- N `(ref eq)` operands (the dictionary, the method-level dictionaries, the values)
-- and returns one.
slotTypeLines : List String -> List String
slotTypeLines types =
  map
    (n =>
      "    (type $\{WC.slotTypeName n} (func\{joinWith "" (replicate n " (param (ref eq))")} (result (ref eq))))")
    (filterList
      (n => contains (WC.slotTypeName n) types)
      (range 1 (slotTypeMax + 1)))

-- The types of the built-in containers the program uses, each a root and a cell like a
-- user type's.  `[]` is an i31, so a list has the one struct; a tuple has one
-- constructor and carries a tag so that it is matched as any other type is.
emitContainerTypes : WasmEmit -> List String
emitContainerTypes emit =
  let listT =
    if contains "T_List" (emitDemandW emit).representationTypes then
      [
        "    (type $T_List (sub (struct (field i32))))",
        -- the tail is `mut`: a loop that builds a list links each cell into the last
        -- (`wasm_emit_tmc.mdk`)
        "    (type $C_Cons (sub final $T_List (struct (field i32) (field (ref eq)) (field (mut (ref eq))))))",
      ]
    else
      []
  let tupTs = flatMap tupleTypeDecl (reverseL !emit.tupleArities)
  let arrT =
    if contains "arr" (emitDemandW emit).representationTypes then
      ["    (type $arr (array (mut (ref eq))))"]
    else
      []
  let refT =
    if contains "refbox" (emitDemandW emit).representationTypes then
      ["    (type $refbox (sub final (struct (field (mut (ref eq))))))"]
    else
      []
  -- a `U64` is a `$u64` cell, never an i31 or a `$boxint`: the i64 payload is read
  -- unsigned, and a separate type keeps every `ref.test` on the other shapes false.
  let u64T =
    if contains "u64" (emitDemandW emit).representationTypes then
      ["    (type $u64 (sub final (struct (field i64))))"]
    else
      []
  -- an `I64` is an `$i64` cell: the same payload as `$u64`, read signed, and a
  -- type of its own so a shape-dispatched helper never reads one as the other.
  let i64T =
    if contains "i64" (emitDemandW emit).representationTypes then
      ["    (type $i64 (sub final (struct (field i64))))"]
    else
      []
  listT ++ tupTs ++ arrT ++ refT ++ u64T ++ i64T

tupleTypeDecl : Int -> List String
tupleTypeDecl n =
  let fields = joinWith "" (replicate n " (field (ref eq))")
  let root = typeRootName (syntheticCtorType (tupleCtorName n))
  let cs = ctorStructName (tupleCtorName n)
  [
    "    (type $" ++ root ++ " (sub (struct (field i32))))",
    "    (type $\{cs} (sub final $\{root} (struct (field i32)\{fields})))",
  ]

-- distinct user type names (declaration order) that actually own ctors, paired
-- with their ctor list.  Reserved types, and the program's own declarations of them,
-- are handled separately so they are never double-declared.
userTypesWithCtors : Prog -> List String
userTypesWithCtors prog =
  filterList
    (t =>
      not (isReservedType t)
        && isNone (declaredRuntimeType (progIndex prog).ctor t))
    prog.typeNames

-- per-type: a root struct (the i32 tag, then the fields `rootFieldCount` gives it) +
-- one struct per PAYLOAD ctor (tag + fields), each declared `(sub $root …)`.  Nullary
-- ctors get no struct.
emitTypeStructs : Prog -> String -> List String
emitTypeStructs prog ty =
  let ctors = ctorsOfType prog ty
  let root =
    "    (type $\{typeRootName ty} (sub (struct (field i32)\{payloadFieldsW (rootFieldCount prog ctors)})))"
  let payloadStructs = flatMap (emitCtorStruct prog ty) ctors
  [root] ++ payloadStructs

emitCtorStruct : Prog -> String -> String -> List String
emitCtorStruct prog ty ctor =
  let arity = ctorArity prog ctor
  if arity == 0 then
    []
  else
    -- the fields are `mut` for the loops that link a cell into the one before it
    -- (`wasm_emit_tmc.mdk`)
    [
      "    (type $\{ctorStructName ctor} (sub final $\{typeRootName ty} (struct (field i32)\{payloadFieldsW arity})))",
    ]

payloadFieldsW : Int -> String
payloadFieldsW n = joinWith "" (replicate n " (field (mut (ref eq)))")

-- reserved Option/Result/Ordering: declare each type's root + payload structs.
-- Emitted UNCONDITIONALLY in ref-mode (they are small; unused struct types are
-- valid WasmGC).  Detecting exact usage would need to scan the whole program for
-- reserved-ctor occurrences (constructions AND match heads) — the ctor table only
-- lists USER ctors — so always-declare is the simple correct choice for this slice.
emitReservedStructs : Prog -> List String
emitReservedStructs prog =
  reservedTypeStructs
      prog
      "Option"
      (filterMap runtimeCtorName (runtimeRoster RuntimeOption))
    ++ reservedTypeStructs
      prog
      "Result"
      (filterMap runtimeCtorName (runtimeRoster RuntimeResult))
    ++ reservedTypeStructs
      prog
      "Ordering"
      (filterMap runtimeCtorName (runtimeRoster RuntimeOrdering))

reservedTypeStructs : Prog -> String -> List String -> List String
reservedTypeStructs _prog ty ctors =
  let root = "    (type $" ++ typeRootName ty ++ " (sub (struct (field i32))))"
  let payloadStructs = flatMap (emitReservedCtorStruct ty) ctors
  [root] ++ payloadStructs

-- reserved-ctor arities are fixed: Some/Ok/Err carry 1 payload field; None/Lt/Eq/Gt
-- are nullary.
emitReservedCtorStruct : String -> String -> List String
emitReservedCtorStruct ty ctor =
  if reservedCtorArity ctor == 0 then
    []
  else
    let fields =
      joinWith "" (replicate (reservedCtorArity ctor) " (field (ref eq))")
    [
      "    (type $\{ctorStructName ctor} (sub final $\{typeRootName ty} (struct (field i32)\{fields})))",
    ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "declaredRuntimeType" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeOwner" true) (mem "runtimeCtorName" false) (mem "runtimeRoster" false))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "slotTypeMax" false))))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("list") ((mem "range" false) (mem "replicate" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "joinWith" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_strings") ((mem "strTypeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_closures") ((mem "closTypeLines" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "emitDemandW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WasmProgramIndex" true) (mem "progEmit" false) (mem "progIndex" false))))
(DUse false (UseGroup ("backend" "wasm_emit_ctors") ((mem "ctorArity" false) (mem "ctorStructName" false) (mem "ctorsOfType" false) (mem "isReservedType" false) (mem "reservedCtorArity" false) (mem "rootFieldCount" false) (mem "syntheticCtorType" false) (mem "tupleCtorName" false) (mem "typeRootName" false))))
(DTypeSig true "emitTypeSection" (TyFun (TyCon "Prog") (TyFun (TyCon "WC.ClosureReach") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitTypeSection" ((PVar "prog") (PVar "reach")) (EBlock (DoLet false false (PVar "cells") (EApp (EVar "WC.closureCells") (EVar "reach"))) (DoLet false false (PVar "userTypes") (EApp (EVar "userTypesWithCtors") (EVar "prog"))) (DoLet false false (PVar "userStructs") (EApp (EApp (EVar "flatMap") (EApp (EVar "emitTypeStructs") (EVar "prog"))) (EVar "userTypes"))) (DoLet false false (PVar "reservedStructs") (EApp (EVar "emitReservedStructs") (EVar "prog"))) (DoLet false false (PVar "closTypes") (EIf (EApp (EApp (EVar "contains") (ELit (LString "clos"))) (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "representationTypes")) (EApp (EVar "closTypeLines") (EVar "cells")) (EListLit))) (DoLet false false (PVar "strTypes") (EIf (EApp (EApp (EVar "contains") (ELit (LString "str"))) (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "representationTypes")) (EVar "strTypeLines") (EListLit))) (DoLet false false (PVar "slotTypes") (EApp (EVar "slotTypeLines") (EBinOp "++" (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "methodSlotTypes") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "WC.slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EApp (EApp (EVar "filterList") (EVar "WC.isDirectArity")) (EVar "cells")))))) (DoLet false false (PVar "containerTypes") (EApp (EVar "emitContainerTypes") (EApp (EVar "progEmit") (EVar "prog")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; ── §3 type section (rec group) — §3.4 ADT structs + §8.6 (ref eq)/i31 ──")) (ELit (LString "  (rec")) (ELit (LString "    ;; layer-17 §2.1: boxed Int outside ±2^30 (the $mdk_box_int/$mdk_unbox_int seam).")) (ELit (LString "    (type $boxint (sub final (struct (field i64))))")) (ELit (LString "    ;; boxed Float (§3.3) — declared, unused until a Float fixture needs it.")) (ELit (LString "    (type $float (sub final (struct (field f64))))")) (ELit (LString "    (type $dictarr (array (mut (ref eq))))")) (ELit (LString "    (type $slotarr (array funcref))")) (ELit (LString "    (type $dict (sub final (struct (field i32) (field (ref $dictarr)) (field (ref $slotarr)) (field (ref $dictarr)))))"))) (EVar "slotTypes")) (EVar "strTypes")) (EVar "closTypes")) (EVar "userStructs")) (EVar "reservedStructs")) (EVar "containerTypes")) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "slotTypeLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "slotTypeLines" ((PVar "types")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EApp (EVar "WC.slotTypeName") (EVar "n")))) (ELit (LString " (func"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EVar "n")) (ELit (LString " (param (ref eq))")))))) (ELit (LString " (result (ref eq))))"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EApp (EVar "WC.slotTypeName") (EVar "n"))) (EVar "types")))) (EApp (EApp (EVar "range") (ELit (LInt 1))) (EBinOp "+" (EVar "slotTypeMax") (ELit (LInt 1)))))))
(DTypeSig false "emitContainerTypes" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emitContainerTypes" ((PVar "emit")) (EBlock (DoLet false false (PVar "listT") (EIf (EApp (EApp (EVar "contains") (ELit (LString "T_List"))) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes")) (EListLit (ELit (LString "    (type $T_List (sub (struct (field i32))))")) (ELit (LString "    (type $C_Cons (sub final $T_List (struct (field i32) (field (ref eq)) (field (mut (ref eq))))))"))) (EListLit))) (DoLet false false (PVar "tupTs") (EApp (EApp (EVar "flatMap") (EVar "tupleTypeDecl")) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "tupleArities"))))) (DoLet false false (PVar "arrT") (EIf (EApp (EApp (EVar "contains") (ELit (LString "arr"))) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes")) (EListLit (ELit (LString "    (type $arr (array (mut (ref eq))))"))) (EListLit))) (DoLet false false (PVar "refT") (EIf (EApp (EApp (EVar "contains") (ELit (LString "refbox"))) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes")) (EListLit (ELit (LString "    (type $refbox (sub final (struct (field (mut (ref eq))))))"))) (EListLit))) (DoLet false false (PVar "u64T") (EIf (EApp (EApp (EVar "contains") (ELit (LString "u64"))) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes")) (EListLit (ELit (LString "    (type $u64 (sub final (struct (field i64))))"))) (EListLit))) (DoLet false false (PVar "i64T") (EIf (EApp (EApp (EVar "contains") (ELit (LString "i64"))) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes")) (EListLit (ELit (LString "    (type $i64 (sub final (struct (field i64))))"))) (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "listT") (EVar "tupTs")) (EVar "arrT")) (EVar "refT")) (EVar "u64T")) (EVar "i64T")))))
(DTypeSig false "tupleTypeDecl" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tupleTypeDecl" ((PVar "n")) (EBlock (DoLet false false (PVar "fields") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EVar "n")) (ELit (LString " (field (ref eq))"))))) (DoLet false false (PVar "root") (EApp (EVar "typeRootName") (EApp (EVar "syntheticCtorType") (EApp (EVar "tupleCtorName") (EVar "n"))))) (DoLet false false (PVar "cs") (EApp (EVar "ctorStructName") (EApp (EVar "tupleCtorName") (EVar "n")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EVar "root")) (ELit (LString " (sub (struct (field i32))))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EVar "cs"))) (ELit (LString " (sub final $"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString " (struct (field i32)"))) (EApp (EVar "$core.display") (EVar "fields"))) (ELit (LString ")))")))))))
(DTypeSig false "userTypesWithCtors" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "userTypesWithCtors" ((PVar "prog")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isReservedType") (EVar "t"))) (EApp (EVar "isNone") (EApp (EApp (EVar "declaredRuntimeType") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor")) (EVar "t")))))) (EFieldAccess (EVar "prog") "typeNames")))
(DTypeSig false "emitTypeStructs" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitTypeStructs" ((PVar "prog") (PVar "ty")) (EBlock (DoLet false false (PVar "ctors") (EApp (EApp (EVar "ctorsOfType") (EVar "prog")) (EVar "ty"))) (DoLet false false (PVar "root") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EApp (EVar "typeRootName") (EVar "ty")))) (ELit (LString " (sub (struct (field i32)"))) (EApp (EVar "$core.display") (EApp (EVar "payloadFieldsW") (EApp (EApp (EVar "rootFieldCount") (EVar "prog")) (EVar "ctors"))))) (ELit (LString ")))")))) (DoLet false false (PVar "payloadStructs") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "emitCtorStruct") (EVar "prog")) (EVar "ty"))) (EVar "ctors"))) (DoExpr (EBinOp "++" (EListLit (EVar "root")) (EVar "payloadStructs")))))
(DTypeSig false "emitCtorStruct" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitCtorStruct" ((PVar "prog") (PVar "ty") (PVar "ctor")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))) (DoExpr (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EApp (EVar "ctorStructName") (EVar "ctor")))) (ELit (LString " (sub final $"))) (EApp (EVar "$core.display") (EApp (EVar "typeRootName") (EVar "ty")))) (ELit (LString " (struct (field i32)"))) (EApp (EVar "$core.display") (EApp (EVar "payloadFieldsW") (EVar "arity")))) (ELit (LString ")))"))))))))
(DTypeSig false "payloadFieldsW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "payloadFieldsW" ((PVar "n")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EVar "n")) (ELit (LString " (field (mut (ref eq)))")))))
(DTypeSig false "emitReservedStructs" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emitReservedStructs" ((PVar "prog")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "reservedTypeStructs") (EVar "prog")) (ELit (LString "Option"))) (EApp (EApp (EVar "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "RuntimeOption")))) (EApp (EApp (EApp (EVar "reservedTypeStructs") (EVar "prog")) (ELit (LString "Result"))) (EApp (EApp (EVar "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "RuntimeResult"))))) (EApp (EApp (EApp (EVar "reservedTypeStructs") (EVar "prog")) (ELit (LString "Ordering"))) (EApp (EApp (EVar "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "RuntimeOrdering"))))))
(DTypeSig false "reservedTypeStructs" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "reservedTypeStructs" ((PVar "_prog") (PVar "ty") (PVar "ctors")) (EBlock (DoLet false false (PVar "root") (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "typeRootName") (EVar "ty"))) (ELit (LString " (sub (struct (field i32))))")))) (DoLet false false (PVar "payloadStructs") (EApp (EApp (EVar "flatMap") (EApp (EVar "emitReservedCtorStruct") (EVar "ty"))) (EVar "ctors"))) (DoExpr (EBinOp "++" (EListLit (EVar "root")) (EVar "payloadStructs")))))
(DTypeSig false "emitReservedCtorStruct" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitReservedCtorStruct" ((PVar "ty") (PVar "ctor")) (EIf (EBinOp "==" (EApp (EVar "reservedCtorArity") (EVar "ctor")) (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "fields") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EApp (EVar "reservedCtorArity") (EVar "ctor"))) (ELit (LString " (field (ref eq))"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EApp (EVar "ctorStructName") (EVar "ctor")))) (ELit (LString " (sub final $"))) (EApp (EVar "$core.display") (EApp (EVar "typeRootName") (EVar "ty")))) (ELit (LString " (struct (field i32)"))) (EApp (EVar "$core.display") (EVar "fields"))) (ELit (LString ")))"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "declaredRuntimeType" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeOwner" true) (mem "runtimeCtorName" false) (mem "runtimeRoster" false))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "slotTypeMax" false))))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("list") ((mem "range" false) (mem "replicate" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "joinWith" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_strings") ((mem "strTypeLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_closures") ((mem "closTypeLines" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "emitDemandW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WasmProgramIndex" true) (mem "progEmit" false) (mem "progIndex" false))))
(DUse false (UseGroup ("backend" "wasm_emit_ctors") ((mem "ctorArity" false) (mem "ctorStructName" false) (mem "ctorsOfType" false) (mem "isReservedType" false) (mem "reservedCtorArity" false) (mem "rootFieldCount" false) (mem "syntheticCtorType" false) (mem "tupleCtorName" false) (mem "typeRootName" false))))
(DTypeSig true "emitTypeSection" (TyFun (TyCon "Prog") (TyFun (TyCon "WC.ClosureReach") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitTypeSection" ((PVar "prog") (PVar "reach")) (EBlock (DoLet false false (PVar "cells") (EApp (EVar "WC.closureCells") (EVar "reach"))) (DoLet false false (PVar "userTypes") (EApp (EVar "userTypesWithCtors") (EVar "prog"))) (DoLet false false (PVar "userStructs") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "emitTypeStructs") (EVar "prog"))) (EVar "userTypes"))) (DoLet false false (PVar "reservedStructs") (EApp (EVar "emitReservedStructs") (EVar "prog"))) (DoLet false false (PVar "closTypes") (EIf (EApp (EApp (EVar "contains") (ELit (LString "clos"))) (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "representationTypes")) (EApp (EVar "closTypeLines") (EVar "cells")) (EListLit))) (DoLet false false (PVar "strTypes") (EIf (EApp (EApp (EVar "contains") (ELit (LString "str"))) (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "representationTypes")) (EVar "strTypeLines") (EListLit))) (DoLet false false (PVar "slotTypes") (EApp (EVar "slotTypeLines") (EBinOp "++" (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "methodSlotTypes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "WC.slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EApp (EApp (EVar "filterList") (EVar "WC.isDirectArity")) (EVar "cells")))))) (DoLet false false (PVar "containerTypes") (EApp (EVar "emitContainerTypes") (EApp (EVar "progEmit") (EVar "prog")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; ── §3 type section (rec group) — §3.4 ADT structs + §8.6 (ref eq)/i31 ──")) (ELit (LString "  (rec")) (ELit (LString "    ;; layer-17 §2.1: boxed Int outside ±2^30 (the $mdk_box_int/$mdk_unbox_int seam).")) (ELit (LString "    (type $boxint (sub final (struct (field i64))))")) (ELit (LString "    ;; boxed Float (§3.3) — declared, unused until a Float fixture needs it.")) (ELit (LString "    (type $float (sub final (struct (field f64))))")) (ELit (LString "    (type $dictarr (array (mut (ref eq))))")) (ELit (LString "    (type $slotarr (array funcref))")) (ELit (LString "    (type $dict (sub final (struct (field i32) (field (ref $dictarr)) (field (ref $slotarr)) (field (ref $dictarr)))))"))) (EVar "slotTypes")) (EVar "strTypes")) (EVar "closTypes")) (EVar "userStructs")) (EVar "reservedStructs")) (EVar "containerTypes")) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "slotTypeLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "slotTypeLines" ((PVar "types")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EApp (EVar "WC.slotTypeName") (EVar "n")))) (ELit (LString " (func"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EVar "n")) (ELit (LString " (param (ref eq))")))))) (ELit (LString " (result (ref eq))))"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EApp (EVar "WC.slotTypeName") (EVar "n"))) (EVar "types")))) (EApp (EApp (EVar "range") (ELit (LInt 1))) (EBinOp "+" (EVar "slotTypeMax") (ELit (LInt 1)))))))
(DTypeSig false "emitContainerTypes" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emitContainerTypes" ((PVar "emit")) (EBlock (DoLet false false (PVar "listT") (EIf (EApp (EApp (EVar "contains") (ELit (LString "T_List"))) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes")) (EListLit (ELit (LString "    (type $T_List (sub (struct (field i32))))")) (ELit (LString "    (type $C_Cons (sub final $T_List (struct (field i32) (field (ref eq)) (field (mut (ref eq))))))"))) (EListLit))) (DoLet false false (PVar "tupTs") (EApp (EApp (EDictApp "flatMap") (EVar "tupleTypeDecl")) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "tupleArities"))))) (DoLet false false (PVar "arrT") (EIf (EApp (EApp (EVar "contains") (ELit (LString "arr"))) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes")) (EListLit (ELit (LString "    (type $arr (array (mut (ref eq))))"))) (EListLit))) (DoLet false false (PVar "refT") (EIf (EApp (EApp (EVar "contains") (ELit (LString "refbox"))) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes")) (EListLit (ELit (LString "    (type $refbox (sub final (struct (field (mut (ref eq))))))"))) (EListLit))) (DoLet false false (PVar "u64T") (EIf (EApp (EApp (EVar "contains") (ELit (LString "u64"))) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes")) (EListLit (ELit (LString "    (type $u64 (sub final (struct (field i64))))"))) (EListLit))) (DoLet false false (PVar "i64T") (EIf (EApp (EApp (EVar "contains") (ELit (LString "i64"))) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes")) (EListLit (ELit (LString "    (type $i64 (sub final (struct (field i64))))"))) (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "listT") (EVar "tupTs")) (EVar "arrT")) (EVar "refT")) (EVar "u64T")) (EVar "i64T")))))
(DTypeSig false "tupleTypeDecl" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tupleTypeDecl" ((PVar "n")) (EBlock (DoLet false false (PVar "fields") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EVar "n")) (ELit (LString " (field (ref eq))"))))) (DoLet false false (PVar "root") (EApp (EVar "typeRootName") (EApp (EVar "syntheticCtorType") (EApp (EVar "tupleCtorName") (EVar "n"))))) (DoLet false false (PVar "cs") (EApp (EVar "ctorStructName") (EApp (EVar "tupleCtorName") (EVar "n")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EVar "root")) (ELit (LString " (sub (struct (field i32))))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EVar "cs"))) (ELit (LString " (sub final $"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString " (struct (field i32)"))) (EApp (EVar "$core.display") (EVar "fields"))) (ELit (LString ")))")))))))
(DTypeSig false "userTypesWithCtors" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "userTypesWithCtors" ((PVar "prog")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isReservedType") (EVar "t"))) (EApp (EVar "isNone") (EApp (EApp (EVar "declaredRuntimeType") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "ctor")) (EVar "t")))))) (EFieldAccess (EVar "prog") "typeNames")))
(DTypeSig false "emitTypeStructs" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitTypeStructs" ((PVar "prog") (PVar "ty")) (EBlock (DoLet false false (PVar "ctors") (EApp (EApp (EVar "ctorsOfType") (EVar "prog")) (EVar "ty"))) (DoLet false false (PVar "root") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EApp (EVar "typeRootName") (EVar "ty")))) (ELit (LString " (sub (struct (field i32)"))) (EApp (EVar "$core.display") (EApp (EVar "payloadFieldsW") (EApp (EApp (EVar "rootFieldCount") (EVar "prog")) (EVar "ctors"))))) (ELit (LString ")))")))) (DoLet false false (PVar "payloadStructs") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "emitCtorStruct") (EVar "prog")) (EVar "ty"))) (EVar "ctors"))) (DoExpr (EBinOp "++" (EListLit (EVar "root")) (EVar "payloadStructs")))))
(DTypeSig false "emitCtorStruct" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitCtorStruct" ((PVar "prog") (PVar "ty") (PVar "ctor")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))) (DoExpr (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EApp (EVar "ctorStructName") (EVar "ctor")))) (ELit (LString " (sub final $"))) (EApp (EVar "$core.display") (EApp (EVar "typeRootName") (EVar "ty")))) (ELit (LString " (struct (field i32)"))) (EApp (EVar "$core.display") (EApp (EVar "payloadFieldsW") (EVar "arity")))) (ELit (LString ")))"))))))))
(DTypeSig false "payloadFieldsW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "payloadFieldsW" ((PVar "n")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EVar "n")) (ELit (LString " (field (mut (ref eq)))")))))
(DTypeSig false "emitReservedStructs" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emitReservedStructs" ((PVar "prog")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "reservedTypeStructs") (EVar "prog")) (ELit (LString "Option"))) (EApp (EApp (EMethodRef "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "RuntimeOption")))) (EApp (EApp (EApp (EVar "reservedTypeStructs") (EVar "prog")) (ELit (LString "Result"))) (EApp (EApp (EMethodRef "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "RuntimeResult"))))) (EApp (EApp (EApp (EVar "reservedTypeStructs") (EVar "prog")) (ELit (LString "Ordering"))) (EApp (EApp (EMethodRef "filterMap") (EVar "runtimeCtorName")) (EApp (EVar "runtimeRoster") (EVar "RuntimeOrdering"))))))
(DTypeSig false "reservedTypeStructs" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "reservedTypeStructs" ((PVar "_prog") (PVar "ty") (PVar "ctors")) (EBlock (DoLet false false (PVar "root") (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "typeRootName") (EVar "ty"))) (ELit (LString " (sub (struct (field i32))))")))) (DoLet false false (PVar "payloadStructs") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "emitReservedCtorStruct") (EVar "ty"))) (EVar "ctors"))) (DoExpr (EBinOp "++" (EListLit (EVar "root")) (EVar "payloadStructs")))))
(DTypeSig false "emitReservedCtorStruct" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitReservedCtorStruct" ((PVar "ty") (PVar "ctor")) (EIf (EBinOp "==" (EApp (EVar "reservedCtorArity") (EVar "ctor")) (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "fields") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EApp (EVar "reservedCtorArity") (EVar "ctor"))) (ELit (LString " (field (ref eq))"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EApp (EVar "ctorStructName") (EVar "ctor")))) (ELit (LString " (sub final $"))) (EApp (EVar "$core.display") (EApp (EVar "typeRootName") (EVar "ty")))) (ELit (LString " (struct (field i32)"))) (EApp (EVar "$core.display") (EVar "fields"))) (ELit (LString ")))"))))))))
