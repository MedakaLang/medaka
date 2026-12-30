# META
source_lines=172
stages=DESUGAR,MARK
# SOURCE
-- The branch on a value's constructor that a decision tree's switch becomes.

import backend.wasm_symbol_names as WN
import ir.core_ir.{CHead(..), CTBranch(..)}
import list.{range}
import support.ordmap.{
  OrdMap, omEmpty, omFromPairs, omHasKey, omInsert, omLookup
}
import support.util.{joinWith, listLen, reverseL}
import backend.wasm_emit_lines.{indent, labelBranch, labelName}
import backend.wasm_emit_prog.{Prog(..)}
import backend.wasm_emit_registry.{typeNameW}
import backend.wasm_emit_ctors.{
  conHeadInfo, conHeadInfoUnsafe, ctorArity, ctorsOfType, headCtorStructName,
  ordinalOfHead, typeRootName
}

-- Whether the value [read] reads is one constructor's, as an i32: a payload constructor
-- has a struct type of its own, and a nullary one is the i31 of its [ordinal].
export
ctorTestW : Prog -> List String -> Int -> Int -> String -> List String
ctorTestW prog read ordinal arity struct =
  if arity == 0 then
    read ++ ["i32.const " ++ intToString ordinal, "ref.i31", "ref.eq"]
  else
    read ++ ["ref.test (ref $" ++ typeNameW prog struct ++ ")"]

-- `ctorTestW` of the constructor a switch's slot is for
slotTestW : Prog -> List String -> (Int, CTBranch) -> List String
slotTestW prog read (k, CTBranch h _) =
  ctorTestW
    prog
    read
    k
    (snd (conHeadInfoUnsafe prog h))
    (headCtorStructName prog h)

-- the discriminant: from a value that is EITHER an i31 nullary (its per-type ordinal,
-- set at construction) OR a payload struct (the per-type ordinal in field 0).
-- `ref.test (ref i31)` selects the rep; both yield the SAME dense ordinal.
discrimReadOf : Prog -> List String -> String -> List String
discrimReadOf prog svRead ty =
  -- A type with no payload constructor is always an i31.  Bool has no $T_Bool root
  -- struct for the other branch to name.
  if ty == "Bool"
    || ty /= "List"
      && all (c => ctorArity prog c == 0) (ctorsOfType prog ty) then
    svRead ++ ["ref.cast (ref i31)", "i31.get_u"]
  else
    svRead
      ++ ["ref.test (ref i31)", "if (result i32)"]
      ++ indent (svRead ++ ["ref.cast (ref i31)", "i31.get_u"])
      ++ ["else"]
      ++ indent
        (svRead
          ++ [
            "ref.cast (ref $" ++ typeNameW prog (typeRootName ty) ++ ")",
            "struct.get $" ++ typeNameW prog (typeRootName ty) ++ " 0",
          ])
      ++ ["end"]

-- The ordinals of a switch that have a branch, highest first, each with its branch.
export
conSwitchSlots : OrdMap CTBranch -> Int -> List (Int, CTBranch)
conSwitchSlots branches nOrd =
  reverseL
    (filterMap
      (k => map (b => (k, b)) (branchForOrdinal branches k))
      (range 0 nOrd))

-- the most constructors a switch tests one after another
ctorTestMax : Int
ctorTestMax = 4

-- The blocks of a switch over a type of [nOrd] constructors, opened, and the branch to
-- one of them; None where the branch taken is known.
export
conSwitchOpen : Prog ->
  WN.WasmGeneratedFamily ->
  List String ->
  String ->
  Int ->
  Int ->
  List (Int, CTBranch) ->
  Option (List String)
conSwitchOpen prog family svRead ty sd nOrd slots =
  let dftLabel = labelName family sd
  match slots
    [_] if nOrd == 1 => None
    [slot] =>
      Some
        (["block " ++ dftLabel]
          ++ slotTestW prog svRead slot
          ++ ["i32.eqz", "br_if " ++ dftLabel])
    _ :: others if listLen slots <= ctorTestMax =>
      let branchTo =
        slot =>
          slotTestW prog svRead slot
            ++ ["br_if " ++ labelBranch family sd (fst slot)]
      -- control that passes every test there reaches the end of the innermost block, where
      -- the first slot's body is
      let rest =
        if listLen slots == nOrd then
          flatMap branchTo others
        else
          flatMap branchTo slots ++ ["br " ++ dftLabel]
      Some
        (["block " ++ dftLabel]
          ++ map
            (slot => "block " ++ labelBranch family sd (fst slot))
            (reverseL slots)
          ++ rest)
    _ =>
      let label = (k, _) => labelBranch family sd k
      let bySlot =
        omFromPairs
          (map (slot => (intToString (fst slot), label slot)) slots)
          omEmpty
      let targets =
        map
          (k => optionOr dftLabel (omLookup (intToString k) bySlot))
          (range 0 nOrd)
      Some
        (["block " ++ dftLabel]
          ++ map (slot => "block " ++ label slot) (reverseL slots)
          ++ discrimReadOf prog svRead ty
          ++ ["br_table \{joinWith " " targets} \{dftLabel}"])

-- The bodies of the slots, highest ordinal first, each after the `end` of its block,
-- then the `end` before the default.  A single slot has no block of its own.
export
conSwitchBodies : List (List String) -> List String
conSwitchBodies [body] = body ++ ["end"]
conSwitchBodies bodies = flatMap ("end" :: _) bodies ++ ["end"]

-- The occurrences a branch adds: the fields of the value in [svRead], cast to the
-- constructor [h] tests.
export
switchFieldOccs : Prog -> List String -> CHead -> List (List String)
switchFieldOccs prog svRead h =
  -- the head names the cell, since a program's own `Cons` shares the list's bare name
  -- (`headCtorStructName`)
  let field =
    i =>
      let struct = typeNameW prog (headCtorStructName prog h)
      svRead
        ++ [
          "ref.cast (ref $\{struct})",
          "struct.get $\{struct} \{intToString (i + 1)}",
        ]
  map field (range 0 (snd (conHeadInfoUnsafe prog h)))

-- each ordinal's branch, the first where two have one; a table, because the tower reads
-- every ordinal
export
branchOrdMapW : Prog -> List CTBranch -> OrdMap CTBranch
branchOrdMapW prog bs = branchOrdMapGoW prog bs omEmpty

branchOrdMapGoW : Prog -> List CTBranch -> OrdMap CTBranch -> OrdMap CTBranch
branchOrdMapGoW _ [] m = m
branchOrdMapGoW prog ((CTBranch h sub) :: rest) m = match conHeadInfo h
  Some _ =>
    let k = intToString (ordinalOfHead prog h)
    branchOrdMapGoW prog rest (if omHasKey k m then
      m
    else
      omInsert k (CTBranch h sub) m)
  None => branchOrdMapGoW prog rest m

-- the branch whose head's ordinal is k (for the br_table slot).
branchForOrdinal : OrdMap CTBranch -> Int -> Option CTBranch
branchForOrdinal bmap k = omLookup (intToString k) bmap
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CHead" true) (mem "CTBranch" true))))
(DUse false (UseGroup ("list") ((mem "range" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false) (mem "labelBranch" false) (mem "labelName" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "typeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_ctors") ((mem "conHeadInfo" false) (mem "conHeadInfoUnsafe" false) (mem "ctorArity" false) (mem "ctorsOfType" false) (mem "headCtorStructName" false) (mem "ordinalOfHead" false) (mem "typeRootName" false))))
(DTypeSig true "ctorTestW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ctorTestW" ((PVar "prog") (PVar "read") (PVar "ordinal") (PVar "arity") (PVar "struct")) (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EBinOp "++" (EVar "read") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "ordinal"))) (ELit (LString "ref.i31")) (ELit (LString "ref.eq")))) (EBinOp "++" (EVar "read") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.test (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "struct"))) (ELit (LString ")")))))))
(DTypeSig false "slotTestW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "CTBranch")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotTestW" ((PVar "prog") (PVar "read") (PTuple (PVar "k") (PCon "CTBranch" (PVar "h") PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "ctorTestW") (EVar "prog")) (EVar "read")) (EVar "k")) (EApp (EVar "snd") (EApp (EApp (EVar "conHeadInfoUnsafe") (EVar "prog")) (EVar "h")))) (EApp (EApp (EVar "headCtorStructName") (EVar "prog")) (EVar "h"))))
(DTypeSig false "discrimReadOf" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "discrimReadOf" ((PVar "prog") (PVar "svRead") (PVar "ty")) (EIf (EBinOp "||" (EBinOp "==" (EVar "ty") (ELit (LString "Bool"))) (EBinOp "&&" (EBinOp "/=" (EVar "ty") (ELit (LString "List"))) (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "==" (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "c")) (ELit (LInt 0))))) (EApp (EApp (EVar "ctorsOfType") (EVar "prog")) (EVar "ty"))))) (EBinOp "++" (EVar "svRead") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "svRead") (EListLit (ELit (LString "ref.test (ref i31)")) (ELit (LString "if (result i32)")))) (EApp (EVar "indent") (EBinOp "++" (EVar "svRead") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")))))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EBinOp "++" (EVar "svRead") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "typeRootName") (EVar "ty")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "typeRootName") (EVar "ty")))) (ELit (LString " 0"))))))) (EListLit (ELit (LString "end"))))))
(DTypeSig true "conSwitchSlots" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CTBranch")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "CTBranch"))))))
(DFunDef false "conSwitchSlots" ((PVar "branches") (PVar "nOrd")) (EApp (EVar "reverseL") (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EVar "k") (EVar "b")))) (EApp (EApp (EVar "branchForOrdinal") (EVar "branches")) (EVar "k"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "nOrd")))))
(DTypeSig false "ctorTestMax" (TyCon "Int"))
(DFunDef false "ctorTestMax" () (ELit (LInt 4)))
(DTypeSig true "conSwitchOpen" (TyFun (TyCon "Prog") (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "CTBranch"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "conSwitchOpen" ((PVar "prog") (PVar "family") (PVar "svRead") (PVar "ty") (PVar "sd") (PVar "nOrd") (PVar "slots")) (EBlock (DoLet false false (PVar "dftLabel") (EApp (EApp (EVar "labelName") (EVar "family")) (EVar "sd"))) (DoExpr (EMatch (EVar "slots") (arm (PList PWild) ((GBool (EBinOp "==" (EVar "nOrd") (ELit (LInt 1))))) (EVar "None")) (arm (PList (PVar "slot")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "dftLabel"))) (EApp (EApp (EApp (EVar "slotTestW") (EVar "prog")) (EVar "svRead")) (EVar "slot"))) (EListLit (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "dftLabel")))))) (arm (PCons PWild (PVar "others")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "slots")) (EVar "ctorTestMax")))) (EBlock (DoLet false false (PVar "branchTo") (ELam ((PVar "slot")) (EBinOp "++" (EApp (EApp (EApp (EVar "slotTestW") (EVar "prog")) (EVar "svRead")) (EVar "slot")) (EListLit (EBinOp "++" (ELit (LString "br_if ")) (EApp (EApp (EApp (EVar "labelBranch") (EVar "family")) (EVar "sd")) (EApp (EVar "fst") (EVar "slot")))))))) (DoLet false false (PVar "rest") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "slots")) (EVar "nOrd")) (EApp (EApp (EVar "flatMap") (EVar "branchTo")) (EVar "others")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "branchTo")) (EVar "slots")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EVar "dftLabel")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "dftLabel"))) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EBinOp "++" (ELit (LString "block ")) (EApp (EApp (EApp (EVar "labelBranch") (EVar "family")) (EVar "sd")) (EApp (EVar "fst") (EVar "slot")))))) (EApp (EVar "reverseL") (EVar "slots")))) (EVar "rest")))))) (arm PWild () (EBlock (DoLet false false (PVar "label") (ELam ((PTuple (PVar "k") PWild)) (EApp (EApp (EApp (EVar "labelBranch") (EVar "family")) (EVar "sd")) (EVar "k")))) (DoLet false false (PVar "bySlot") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (ETuple (EApp (EVar "intToString") (EApp (EVar "fst") (EVar "slot"))) (EApp (EVar "label") (EVar "slot"))))) (EVar "slots"))) (EVar "omEmpty"))) (DoLet false false (PVar "targets") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "optionOr") (EVar "dftLabel")) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "k"))) (EVar "bySlot"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "nOrd")))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "dftLabel"))) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EBinOp "++" (ELit (LString "block ")) (EApp (EVar "label") (EVar "slot"))))) (EApp (EVar "reverseL") (EVar "slots")))) (EApp (EApp (EApp (EVar "discrimReadOf") (EVar "prog")) (EVar "svRead")) (EVar "ty"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "br_table ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "targets")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "dftLabel"))) (ELit (LString "")))))))))))))
(DTypeSig true "conSwitchBodies" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "conSwitchBodies" ((PList (PVar "body"))) (EBinOp "++" (EVar "body") (EListLit (ELit (LString "end")))))
(DFunDef false "conSwitchBodies" ((PVar "bodies")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "$sec$s")) (EBinOp "::" (ELit (LString "end")) (EVar "$sec$s")))) (EVar "bodies")) (EListLit (ELit (LString "end")))))
(DTypeSig true "switchFieldOccs" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CHead") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "switchFieldOccs" ((PVar "prog") (PVar "svRead") (PVar "h")) (EBlock (DoLet false false (PVar "field") (ELam ((PVar "i")) (EBlock (DoLet false false (PVar "struct") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EApp (EVar "headCtorStructName") (EVar "prog")) (EVar "h")))) (DoExpr (EBinOp "++" (EVar "svRead") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EVar "$core.display") (EVar "struct"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EVar "struct"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString ""))))))))) (DoExpr (EApp (EApp (EVar "map") (EVar "field")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "snd") (EApp (EApp (EVar "conHeadInfoUnsafe") (EVar "prog")) (EVar "h"))))))))
(DTypeSig true "branchOrdMapW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyCon "OrdMap") (TyCon "CTBranch")))))
(DFunDef false "branchOrdMapW" ((PVar "prog") (PVar "bs")) (EApp (EApp (EApp (EVar "branchOrdMapGoW") (EVar "prog")) (EVar "bs")) (EVar "omEmpty")))
(DTypeSig false "branchOrdMapGoW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CTBranch")) (TyApp (TyCon "OrdMap") (TyCon "CTBranch"))))))
(DFunDef false "branchOrdMapGoW" (PWild (PList) (PVar "m")) (EVar "m"))
(DFunDef false "branchOrdMapGoW" ((PVar "prog") (PCons (PCon "CTBranch" (PVar "h") (PVar "sub")) (PVar "rest")) (PVar "m")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "k") (EApp (EVar "intToString") (EApp (EApp (EVar "ordinalOfHead") (EVar "prog")) (EVar "h")))) (DoExpr (EApp (EApp (EApp (EVar "branchOrdMapGoW") (EVar "prog")) (EVar "rest")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "m")) (EVar "m") (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EApp (EApp (EVar "CTBranch") (EVar "h")) (EVar "sub"))) (EVar "m"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "branchOrdMapGoW") (EVar "prog")) (EVar "rest")) (EVar "m")))))
(DTypeSig false "branchForOrdinal" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CTBranch")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "CTBranch")))))
(DFunDef false "branchForOrdinal" ((PVar "bmap") (PVar "k")) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "k"))) (EVar "bmap")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CHead" true) (mem "CTBranch" true))))
(DUse false (UseGroup ("list") ((mem "range" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false) (mem "labelBranch" false) (mem "labelName" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "typeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_ctors") ((mem "conHeadInfo" false) (mem "conHeadInfoUnsafe" false) (mem "ctorArity" false) (mem "ctorsOfType" false) (mem "headCtorStructName" false) (mem "ordinalOfHead" false) (mem "typeRootName" false))))
(DTypeSig true "ctorTestW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ctorTestW" ((PVar "prog") (PVar "read") (PVar "ordinal") (PVar "arity") (PVar "struct")) (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EBinOp "++" (EVar "read") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "ordinal"))) (ELit (LString "ref.i31")) (ELit (LString "ref.eq")))) (EBinOp "++" (EVar "read") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.test (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "struct"))) (ELit (LString ")")))))))
(DTypeSig false "slotTestW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "CTBranch")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotTestW" ((PVar "prog") (PVar "read") (PTuple (PVar "k") (PCon "CTBranch" (PVar "h") PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "ctorTestW") (EVar "prog")) (EVar "read")) (EVar "k")) (EApp (EVar "snd") (EApp (EApp (EVar "conHeadInfoUnsafe") (EVar "prog")) (EVar "h")))) (EApp (EApp (EVar "headCtorStructName") (EVar "prog")) (EVar "h"))))
(DTypeSig false "discrimReadOf" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "discrimReadOf" ((PVar "prog") (PVar "svRead") (PVar "ty")) (EIf (EBinOp "||" (EBinOp "==" (EVar "ty") (ELit (LString "Bool"))) (EBinOp "&&" (EBinOp "/=" (EVar "ty") (ELit (LString "List"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "==" (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "c")) (ELit (LInt 0))))) (EApp (EApp (EVar "ctorsOfType") (EVar "prog")) (EVar "ty"))))) (EBinOp "++" (EVar "svRead") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "svRead") (EListLit (ELit (LString "ref.test (ref i31)")) (ELit (LString "if (result i32)")))) (EApp (EVar "indent") (EBinOp "++" (EVar "svRead") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")))))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EBinOp "++" (EVar "svRead") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "typeRootName") (EVar "ty")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "typeRootName") (EVar "ty")))) (ELit (LString " 0"))))))) (EListLit (ELit (LString "end"))))))
(DTypeSig true "conSwitchSlots" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CTBranch")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "CTBranch"))))))
(DFunDef false "conSwitchSlots" ((PVar "branches") (PVar "nOrd")) (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EVar "k") (EVar "b")))) (EApp (EApp (EVar "branchForOrdinal") (EVar "branches")) (EVar "k"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "nOrd")))))
(DTypeSig false "ctorTestMax" (TyCon "Int"))
(DFunDef false "ctorTestMax" () (ELit (LInt 4)))
(DTypeSig true "conSwitchOpen" (TyFun (TyCon "Prog") (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "CTBranch"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "conSwitchOpen" ((PVar "prog") (PVar "family") (PVar "svRead") (PVar "ty") (PVar "sd") (PVar "nOrd") (PVar "slots")) (EBlock (DoLet false false (PVar "dftLabel") (EApp (EApp (EVar "labelName") (EVar "family")) (EVar "sd"))) (DoExpr (EMatch (EVar "slots") (arm (PList PWild) ((GBool (EBinOp "==" (EVar "nOrd") (ELit (LInt 1))))) (EVar "None")) (arm (PList (PVar "slot")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "dftLabel"))) (EApp (EApp (EApp (EVar "slotTestW") (EVar "prog")) (EVar "svRead")) (EVar "slot"))) (EListLit (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "dftLabel")))))) (arm (PCons PWild (PVar "others")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "slots")) (EVar "ctorTestMax")))) (EBlock (DoLet false false (PVar "branchTo") (ELam ((PVar "slot")) (EBinOp "++" (EApp (EApp (EApp (EVar "slotTestW") (EVar "prog")) (EVar "svRead")) (EVar "slot")) (EListLit (EBinOp "++" (ELit (LString "br_if ")) (EApp (EApp (EApp (EVar "labelBranch") (EVar "family")) (EVar "sd")) (EApp (EVar "fst") (EVar "slot")))))))) (DoLet false false (PVar "rest") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "slots")) (EVar "nOrd")) (EApp (EApp (EDictApp "flatMap") (EVar "branchTo")) (EVar "others")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "branchTo")) (EVar "slots")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EVar "dftLabel")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "dftLabel"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EBinOp "++" (ELit (LString "block ")) (EApp (EApp (EApp (EVar "labelBranch") (EVar "family")) (EVar "sd")) (EApp (EVar "fst") (EVar "slot")))))) (EApp (EVar "reverseL") (EVar "slots")))) (EVar "rest")))))) (arm PWild () (EBlock (DoLet false false (PVar "label") (ELam ((PTuple (PVar "k") PWild)) (EApp (EApp (EApp (EVar "labelBranch") (EVar "family")) (EVar "sd")) (EVar "k")))) (DoLet false false (PVar "bySlot") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (ETuple (EApp (EVar "intToString") (EApp (EVar "fst") (EVar "slot"))) (EApp (EVar "label") (EVar "slot"))))) (EVar "slots"))) (EVar "omEmpty"))) (DoLet false false (PVar "targets") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "optionOr") (EVar "dftLabel")) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "k"))) (EVar "bySlot"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "nOrd")))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "dftLabel"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EBinOp "++" (ELit (LString "block ")) (EApp (EVar "label") (EVar "slot"))))) (EApp (EVar "reverseL") (EVar "slots")))) (EApp (EApp (EApp (EVar "discrimReadOf") (EVar "prog")) (EVar "svRead")) (EVar "ty"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "br_table ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "targets")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "dftLabel"))) (ELit (LString "")))))))))))))
(DTypeSig true "conSwitchBodies" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "conSwitchBodies" ((PList (PVar "body"))) (EBinOp "++" (EVar "body") (EListLit (ELit (LString "end")))))
(DFunDef false "conSwitchBodies" ((PVar "bodies")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "$sec$s")) (EBinOp "::" (ELit (LString "end")) (EVar "$sec$s")))) (EVar "bodies")) (EListLit (ELit (LString "end")))))
(DTypeSig true "switchFieldOccs" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CHead") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "switchFieldOccs" ((PVar "prog") (PVar "svRead") (PVar "h")) (EBlock (DoLet false false (PVar "field") (ELam ((PVar "i")) (EBlock (DoLet false false (PVar "struct") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EApp (EVar "headCtorStructName") (EVar "prog")) (EVar "h")))) (DoExpr (EBinOp "++" (EVar "svRead") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EVar "$core.display") (EVar "struct"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EVar "struct"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString ""))))))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "field")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "snd") (EApp (EApp (EVar "conHeadInfoUnsafe") (EVar "prog")) (EVar "h"))))))))
(DTypeSig true "branchOrdMapW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyCon "OrdMap") (TyCon "CTBranch")))))
(DFunDef false "branchOrdMapW" ((PVar "prog") (PVar "bs")) (EApp (EApp (EApp (EVar "branchOrdMapGoW") (EVar "prog")) (EVar "bs")) (EVar "omEmpty")))
(DTypeSig false "branchOrdMapGoW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "CTBranch")) (TyApp (TyCon "OrdMap") (TyCon "CTBranch"))))))
(DFunDef false "branchOrdMapGoW" (PWild (PList) (PVar "m")) (EVar "m"))
(DFunDef false "branchOrdMapGoW" ((PVar "prog") (PCons (PCon "CTBranch" (PVar "h") (PVar "sub")) (PVar "rest")) (PVar "m")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "k") (EApp (EVar "intToString") (EApp (EApp (EVar "ordinalOfHead") (EVar "prog")) (EVar "h")))) (DoExpr (EApp (EApp (EApp (EVar "branchOrdMapGoW") (EVar "prog")) (EVar "rest")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "m")) (EVar "m") (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EApp (EApp (EVar "CTBranch") (EVar "h")) (EMethodRef "sub"))) (EVar "m"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "branchOrdMapGoW") (EVar "prog")) (EVar "rest")) (EVar "m")))))
(DTypeSig false "branchForOrdinal" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CTBranch")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "CTBranch")))))
(DFunDef false "branchForOrdinal" ((PVar "bmap") (PVar "k")) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "k"))) (EVar "bmap")))
