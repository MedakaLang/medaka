# META
source_lines=198
stages=DESUGAR,MARK
# SOURCE
-- The closure cells, and the runtime that applies a closure to any number of operands.

import backend.wasm_closures.{
  ClosureReach(..), alwaysExact, appliesArray, ascending, closTypeName,
  isDirectArity, partialCounts, slotTypeName
}
import support.util.{joinWith}
import backend.wasm_preamble_text.{WatCall}

-- The closure cells of a program that makes or applies closures.  A cell holds its own
-- arity, so an application reads it from the value.
--
--   $argarr  = (array (mut (ref null eq)))  — operands, or captured values
--   $clos    = (struct $arity $env)         — what every closure cell starts with
--   $closN   = $clos + $code                — N parameters, 1 to `directArityMax`; its
--                     code is a `$slotN+1`: the closure itself, then the operands
--   $closn   = $clos + $code                — any other count; its code is a `$codety`,
--                     which takes the closure and an `$argarr`
--
-- A lifted function reads its captures from its closure's `$env`.  A top-level function
-- used as a value has a wrapper of its arity and an empty `$env`; a direct call of one is
-- a plain `call`.
--
-- [closures] are the parameter counts to declare a cell for.
export
closTypeLines : List Int -> List String
closTypeLines closures =
  [
      "    ;; ── §4 closure ABI (one cell type an arity, code taking its operands) ──",
      "    (type $argarr (array (mut (ref null eq))))",
      "    (type $clos (sub (struct (field $arity i32) (field $env (ref $argarr)))))",
    ]
    ++ (if all isDirectArity closures then
      []
    else
      [
        "    (type $codety (func (param (ref eq)) (param (ref $argarr)) (result (ref eq))))",
        "    (type $closn (sub final $clos (struct (field $arity i32) (field $env (ref $argarr)) (field $code (ref $codety)))))",
      ])
    ++ map
      (n =>
        "    (type $\{closTypeName n} (sub final $clos (struct (field $arity i32) (field $env (ref $argarr)) (field $code (ref $\{slotTypeName (n + 1)})))))")
      (filter isDirectArity closures)

-- the universal apply runtime (emitted once, after the function defs).  `$__mdk_apply`
-- takes a closure value + an args array and dispatches on the closure's arity:
--   exact  (argc == arity) → return_call_ref the code (guaranteed-tail);
--   under  (argc <  arity) → build a PAP closure (env = [orig, partialArgs…]) with the
--                            REMAINING arity;
--   over   (argc >  arity) → saturate the first `arity` args, then
--                            return_call $__mdk_apply on the result with the surplus.
-- `$mdk_apN` applies a closure to N operands: a closure of N parameters is entered with
-- them, any other goes through `$__mdk_apply`.  `$mdk_papN` is the code of a partial
-- application N operands short: env[0] is the original closure, env[1..] the operands
-- it was given.  `$mdk_pap` is the same past `directArityMax`, on an args array.
-- A function, or an arm of one, that no application in [reach] takes is left out.
export
closApplyLines : WatCall -> WatCall -> ClosureReach -> List String
closApplyLines callW tailW reach =
  let partial = partialCounts reach
  let applied = ascending reach.use.applied
  ["  ;; ── §4 universal apply runtime (exact / under-PAP / over-saturate) ──"]
    ++ (if all isDirectArity partial then [] else manyPapLines tailW)
    ++ (if appliesArray reach then arrayApplyLines callW tailW reach else [])
    ++ flatMap (applyOfW tailW reach) applied
    ++ flatMap (papOfW tailW reach) (filter isDirectArity partial)

manyPapLines : WatCall -> List String
manyPapLines tailW = [
  "  (func $mdk_pap (type $codety) (param $self (ref eq)) (param $args (ref $argarr)) (result (ref eq))",
  "    (local $env (ref $argarr)) (local $ne i32) (local $na i32) (local $total (ref $argarr))",
  "    (local.set $env (struct.get $clos $env (ref.cast (ref $clos) (local.get $self))))",
  "    (local.set $ne (i32.sub (array.len (local.get $env)) (i32.const 1)))",
  "    (local.set $na (array.len (local.get $args)))",
  "    (local.set $total (array.new $argarr (ref.null eq) (i32.add (local.get $ne) (local.get $na))))",
  "    (array.copy $argarr $argarr (local.get $total) (i32.const 0) (local.get $env) (i32.const 1) (local.get $ne))",
  "    (array.copy $argarr $argarr (local.get $total) (local.get $ne) (local.get $args) (i32.const 0) (local.get $na))",
  "    (\{tailW "__mdk_apply" 2} (ref.as_non_null (array.get $argarr (local.get $env) (i32.const 0))) (local.get $total)))",
]

arrayApplyLines : WatCall -> WatCall -> ClosureReach -> List String
arrayApplyLines callW tailW reach =
  let partial = partialCounts reach
  let surplus = any (c => any (> c) reach.applied) reach.closures
  [
      "  (func $__mdk_apply (param $f (ref eq)) (param $args (ref $argarr)) (result (ref eq))",
      "    (local $ar i32) (local $na i32) (local $part (ref $argarr)) (local $r (ref eq))",
      "    (local.set $ar (struct.get $clos $arity (ref.cast (ref $clos) (local.get $f))))",
      "    (local.set $na (array.len (local.get $args)))",
      "    (if (i32.eq (local.get $na) (local.get $ar))",
      "      (then",
    ]
    ++ map
      (n =>
        "        (if (ref.test (ref $\{closTypeName n}) (local.get $f)) (then (return_call_ref $\{slotTypeName (n + 1)} (local.get $f)\{joinWith "" (map (i => " \{argItemW "args" i}") [0..n])} (struct.get $\{closTypeName n} $code (ref.cast (ref $\{closTypeName n}) (local.get $f))))))")
      (filter isDirectArity reach.closures)
    ++ [
      if all isDirectArity reach.closures then
        "        (unreachable)))"
      else
        "        (return_call_ref $codety (local.get $f) (local.get $args) (struct.get $closn $code (ref.cast (ref $closn) (local.get $f))))))",
    ]
    ++ (if isEmpty partial then [] else underApplyLines partial)
    ++ (if surplus then overApplyLines callW tailW else ["    (unreachable))"])

underApplyLines : List Int -> List String
underApplyLines partial =
  [
      "    (if (i32.lt_s (local.get $na) (local.get $ar))",
      "      (then",
      "        (local.set $ar (i32.sub (local.get $ar) (local.get $na)))",
      "        (local.set $part (array.new $argarr (local.get $f) (i32.add (local.get $na) (i32.const 1))))",
      "        (array.copy $argarr $argarr (local.get $part) (i32.const 1) (local.get $args) (i32.const 0) (local.get $na))",
    ]
    ++ map
      (n =>
        "        (if (i32.eq (local.get $ar) (i32.const \{n})) (then (return (struct.new $\{closTypeName n} (local.get $ar) (local.get $part) (ref.func $mdk_pap\{n})))))")
      (filter isDirectArity partial)
    ++ [
      if all isDirectArity partial then
        "        (unreachable)))"
      else
        "        (return (struct.new $closn (local.get $ar) (local.get $part) (ref.func $mdk_pap)))))",
    ]

overApplyLines : WatCall -> WatCall -> List String
overApplyLines callW tailW = [
  "    (local.set $part (array.new $argarr (ref.null eq) (local.get $ar)))",
  "    (array.copy $argarr $argarr (local.get $part) (i32.const 0) (local.get $args) (i32.const 0) (local.get $ar))",
  "    (local.set $r (\{callW "__mdk_apply" 2} (local.get $f) (local.get $part)))",
  "    (local.set $part (array.new $argarr (ref.null eq) (i32.sub (local.get $na) (local.get $ar))))",
  "    (array.copy $argarr $argarr (local.get $part) (i32.const 0) (local.get $args) (local.get $ar) (i32.sub (local.get $na) (local.get $ar)))",
  "    (\{tailW "__mdk_apply" 2} (local.get $r) (local.get $part)))",
]

-- item [i] of the argument array in local [arr]
argItemW : String -> Int -> String
argItemW arr i =
  "(ref.as_non_null (array.get $argarr (local.get $\{arr}) (i32.const \{i})))"

-- the operands `$a0`.. of a function taking a closure and [n] of them
operandParamsW : Int -> String
operandParamsW n = joinWith "" (map (i => " (param $a\{i} (ref eq))") [0..n])

operandReadsW : Int -> String
operandReadsW n = joinWith "" (map (i => " (local.get $a\{i})") [0..n])

applyOfW : WatCall -> ClosureReach -> Int -> List String
applyOfW tailW reach n =
  let cell = "(ref $\{closTypeName n})"
  let enter =
    "(return_call_ref $\{slotTypeName (n + 1)} (local.get $f)\{operandReadsW n} (struct.get $\{closTypeName n} $code (ref.cast \{cell} (local.get $f))))"
  let head =
    "  (func $mdk_ap\{n} (param $f (ref eq))\{operandParamsW n} (result (ref eq))"
  if alwaysExact reach n then
    [head, "    \{enter})"]
  else
    [head]
      ++ (if elem n reach.closures then
        ["    (if (ref.test \{cell} (local.get $f))", "      (then \{enter}))"]
      else
        [])
      ++ [
        "    (\{tailW "__mdk_apply" 2} (local.get $f) (array.new_fixed $argarr \{n}\{operandReadsW n})))",
      ]

-- A partial application [n] operands short, whose original has [n] parameters more than
-- it was given: entered directly where those are at most `directArityMax`.
papOfW : WatCall -> ClosureReach -> Int -> List String
papOfW tailW reach n =
  let originals = filter (> n) reach.closures
  let direct given =
    let cell = closTypeName (given + n)
    "    (if (i32.eq (array.len (local.get $env)) (i32.const \{given + 1})) (then (return_call_ref $\{slotTypeName (given + n + 1)} (local.get $f)\{joinWith "" (map (i => " \{argItemW "env" i}") [1..=given])}\{operandReadsW n} (struct.get $\{cell} $code (ref.cast (ref $\{cell}) (local.get $f))))))"
  [
      "  (func $mdk_pap\{n} (type $\{slotTypeName (n + 1)}) (param $self (ref eq))\{operandParamsW n} (result (ref eq))",
      "    (local $env (ref $argarr)) (local $f (ref eq)) (local $total (ref $argarr)) (local $ne i32)",
      "    (local.set $env (struct.get $clos $env (ref.cast (ref $\{closTypeName n}) (local.get $self))))",
      "    (local.set $f \{argItemW "env" 0})",
    ]
    ++ map (c => direct (c - n)) (filter isDirectArity originals)
    ++ (if all isDirectArity originals then
      ["    (unreachable))"]
    else
      papByArrayLines tailW n)

papByArrayLines : WatCall -> Int -> List String
papByArrayLines tailW n =
  [
      "    (local.set $ne (i32.sub (array.len (local.get $env)) (i32.const 1)))",
      "    (local.set $total (array.new $argarr (ref.null eq) (i32.add (local.get $ne) (i32.const \{n}))))",
      "    (array.copy $argarr $argarr (local.get $total) (i32.const 0) (local.get $env) (i32.const 1) (local.get $ne))",
    ]
    ++ map
      (i =>
        "    (array.set $argarr (local.get $total) (i32.add (local.get $ne) (i32.const \{i})) (local.get $a\{i}))")
      [0..n]
    ++ ["    (\{tailW "__mdk_apply" 2} (local.get $f) (local.get $total)))"]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "ClosureReach" true) (mem "alwaysExact" false) (mem "appliesArray" false) (mem "ascending" false) (mem "closTypeName" false) (mem "isDirectArity" false) (mem "partialCounts" false) (mem "slotTypeName" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false))))
(DTypeSig true "closTypeLines" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "closTypeLines" ((PVar "closures")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    ;; ── §4 closure ABI (one cell type an arity, code taking its operands) ──")) (ELit (LString "    (type $argarr (array (mut (ref null eq))))")) (ELit (LString "    (type $clos (sub (struct (field $arity i32) (field $env (ref $argarr)))))"))) (EIf (EApp (EApp (EVar "all") (EVar "isDirectArity")) (EVar "closures")) (EListLit) (EListLit (ELit (LString "    (type $codety (func (param (ref eq)) (param (ref $argarr)) (result (ref eq))))")) (ELit (LString "    (type $closn (sub final $clos (struct (field $arity i32) (field $env (ref $argarr)) (field $code (ref $codety)))))"))))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString " (sub final $clos (struct (field $arity i32) (field $env (ref $argarr)) (field $code (ref $"))) (EApp (EVar "$core.display") (EApp (EVar "slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString ")))))"))))) (EApp (EApp (EVar "filter") (EVar "isDirectArity")) (EVar "closures")))))
(DTypeSig true "closApplyLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "WatCall") (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closApplyLines" ((PVar "callW") (PVar "tailW") (PVar "reach")) (EBlock (DoLet false false (PVar "partial") (EApp (EVar "partialCounts") (EVar "reach"))) (DoLet false false (PVar "applied") (EApp (EVar "ascending") (EFieldAccess (EFieldAccess (EVar "reach") "use") "applied"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; ── §4 universal apply runtime (exact / under-PAP / over-saturate) ──"))) (EIf (EApp (EApp (EVar "all") (EVar "isDirectArity")) (EVar "partial")) (EListLit) (EApp (EVar "manyPapLines") (EVar "tailW")))) (EIf (EApp (EVar "appliesArray") (EVar "reach")) (EApp (EApp (EApp (EVar "arrayApplyLines") (EVar "callW")) (EVar "tailW")) (EVar "reach")) (EListLit))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "applyOfW") (EVar "tailW")) (EVar "reach"))) (EVar "applied"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "papOfW") (EVar "tailW")) (EVar "reach"))) (EApp (EApp (EVar "filter") (EVar "isDirectArity")) (EVar "partial")))))))
(DTypeSig false "manyPapLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "manyPapLines" ((PVar "tailW")) (EListLit (ELit (LString "  (func $mdk_pap (type $codety) (param $self (ref eq)) (param $args (ref $argarr)) (result (ref eq))")) (ELit (LString "    (local $env (ref $argarr)) (local $ne i32) (local $na i32) (local $total (ref $argarr))")) (ELit (LString "    (local.set $env (struct.get $clos $env (ref.cast (ref $clos) (local.get $self))))")) (ELit (LString "    (local.set $ne (i32.sub (array.len (local.get $env)) (i32.const 1)))")) (ELit (LString "    (local.set $na (array.len (local.get $args)))")) (ELit (LString "    (local.set $total (array.new $argarr (ref.null eq) (i32.add (local.get $ne) (local.get $na))))")) (ELit (LString "    (array.copy $argarr $argarr (local.get $total) (i32.const 0) (local.get $env) (i32.const 1) (local.get $ne))")) (ELit (LString "    (array.copy $argarr $argarr (local.get $total) (local.get $ne) (local.get $args) (i32.const 0) (local.get $na))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailW") (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))) (ELit (LString " (ref.as_non_null (array.get $argarr (local.get $env) (i32.const 0))) (local.get $total)))")))))
(DTypeSig false "arrayApplyLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "WatCall") (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "arrayApplyLines" ((PVar "callW") (PVar "tailW") (PVar "reach")) (EBlock (DoLet false false (PVar "partial") (EApp (EVar "partialCounts") (EVar "reach"))) (DoLet false false (PVar "surplus") (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "c")))) (EFieldAccess (EVar "reach") "applied")))) (EFieldAccess (EVar "reach") "closures"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $__mdk_apply (param $f (ref eq)) (param $args (ref $argarr)) (result (ref eq))")) (ELit (LString "    (local $ar i32) (local $na i32) (local $part (ref $argarr)) (local $r (ref eq))")) (ELit (LString "    (local.set $ar (struct.get $clos $arity (ref.cast (ref $clos) (local.get $f))))")) (ELit (LString "    (local.set $na (array.len (local.get $args)))")) (ELit (LString "    (if (i32.eq (local.get $na) (local.get $ar))")) (ELit (LString "      (then"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (if (ref.test (ref $")) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString ") (local.get $f)) (then (return_call_ref $"))) (EApp (EVar "$core.display") (EApp (EVar "slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString " (local.get $f)"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "argItemW") (ELit (LString "args"))) (EVar "i")))) (ELit (LString ""))))) (ERangeList (ELit (LInt 0)) (EVar "n") false))))) (ELit (LString " (struct.get $"))) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString " $code (ref.cast (ref $"))) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString ") (local.get $f))))))"))))) (EApp (EApp (EVar "filter") (EVar "isDirectArity")) (EFieldAccess (EVar "reach") "closures")))) (EListLit (EIf (EApp (EApp (EVar "all") (EVar "isDirectArity")) (EFieldAccess (EVar "reach") "closures")) (ELit (LString "        (unreachable)))")) (ELit (LString "        (return_call_ref $codety (local.get $f) (local.get $args) (struct.get $closn $code (ref.cast (ref $closn) (local.get $f))))))"))))) (EIf (EApp (EVar "isEmpty") (EVar "partial")) (EListLit) (EApp (EVar "underApplyLines") (EVar "partial")))) (EIf (EVar "surplus") (EApp (EApp (EVar "overApplyLines") (EVar "callW")) (EVar "tailW")) (EListLit (ELit (LString "    (unreachable))"))))))))
(DTypeSig false "underApplyLines" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "underApplyLines" ((PVar "partial")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    (if (i32.lt_s (local.get $na) (local.get $ar))")) (ELit (LString "      (then")) (ELit (LString "        (local.set $ar (i32.sub (local.get $ar) (local.get $na)))")) (ELit (LString "        (local.set $part (array.new $argarr (local.get $f) (i32.add (local.get $na) (i32.const 1))))")) (ELit (LString "        (array.copy $argarr $argarr (local.get $part) (i32.const 1) (local.get $args) (i32.const 0) (local.get $na))"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (if (i32.eq (local.get $ar) (i32.const ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ")) (then (return (struct.new $"))) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString " (local.get $ar) (local.get $part) (ref.func $mdk_pap"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ")))))"))))) (EApp (EApp (EVar "filter") (EVar "isDirectArity")) (EVar "partial")))) (EListLit (EIf (EApp (EApp (EVar "all") (EVar "isDirectArity")) (EVar "partial")) (ELit (LString "        (unreachable)))")) (ELit (LString "        (return (struct.new $closn (local.get $ar) (local.get $part) (ref.func $mdk_pap)))))"))))))
(DTypeSig false "overApplyLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "overApplyLines" ((PVar "callW") (PVar "tailW")) (EListLit (ELit (LString "    (local.set $part (array.new $argarr (ref.null eq) (local.get $ar)))")) (ELit (LString "    (array.copy $argarr $argarr (local.get $part) (i32.const 0) (local.get $args) (i32.const 0) (local.get $ar))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $r (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))) (ELit (LString " (local.get $f) (local.get $part)))"))) (ELit (LString "    (local.set $part (array.new $argarr (ref.null eq) (i32.sub (local.get $na) (local.get $ar))))")) (ELit (LString "    (array.copy $argarr $argarr (local.get $part) (i32.const 0) (local.get $args) (local.get $ar) (i32.sub (local.get $na) (local.get $ar)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailW") (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))) (ELit (LString " (local.get $r) (local.get $part)))")))))
(DTypeSig false "argItemW" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "argItemW" ((PVar "arr") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(ref.as_non_null (array.get $argarr (local.get $")) (EApp (EVar "$core.display") (EVar "arr"))) (ELit (LString ") (i32.const "))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ")))"))))
(DTypeSig false "operandParamsW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "operandParamsW" ((PVar "n")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param $a")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " (ref eq))"))))) (ERangeList (ELit (LInt 0)) (EVar "n") false))))
(DTypeSig false "operandReadsW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "operandReadsW" ((PVar "n")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " (local.get $a")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ")"))))) (ERangeList (ELit (LInt 0)) (EVar "n") false))))
(DTypeSig false "applyOfW" (TyFun (TyCon "WatCall") (TyFun (TyCon "ClosureReach") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "applyOfW" ((PVar "tailW") (PVar "reach") (PVar "n")) (EBlock (DoLet false false (PVar "cell") (EBinOp "++" (EBinOp "++" (ELit (LString "(ref $")) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString ")")))) (DoLet false false (PVar "enter") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(return_call_ref $")) (EApp (EVar "$core.display") (EApp (EVar "slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString " (local.get $f)"))) (EApp (EVar "$core.display") (EApp (EVar "operandReadsW") (EVar "n")))) (ELit (LString " (struct.get $"))) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString " $code (ref.cast "))) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString " (local.get $f))))")))) (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $mdk_ap")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " (param $f (ref eq))"))) (EApp (EVar "$core.display") (EApp (EVar "operandParamsW") (EVar "n")))) (ELit (LString " (result (ref eq))")))) (DoExpr (EIf (EApp (EApp (EVar "alwaysExact") (EVar "reach")) (EVar "n")) (EListLit (EVar "head") (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EVar "enter"))) (ELit (LString ")")))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "head")) (EIf (EApp (EApp (EVar "elem") (EVar "n")) (EFieldAccess (EVar "reach") "closures")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (ref.test ")) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString " (local.get $f))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then ")) (EApp (EVar "$core.display") (EVar "enter"))) (ELit (LString "))")))) (EListLit))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailW") (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))) (ELit (LString " (local.get $f) (array.new_fixed $argarr "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "operandReadsW") (EVar "n")))) (ELit (LString ")))")))))))))
(DTypeSig false "papOfW" (TyFun (TyCon "WatCall") (TyFun (TyCon "ClosureReach") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "papOfW" ((PVar "tailW") (PVar "reach") (PVar "n")) (EBlock (DoLet false false (PVar "originals") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "n")))) (EFieldAccess (EVar "reach") "closures"))) (DoLet false true (PVar "direct") (ELam ((PVar "given")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "closTypeName") (EBinOp "+" (EVar "given") (EVar "n")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (i32.eq (array.len (local.get $env)) (i32.const ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "given") (ELit (LInt 1))))) (ELit (LString ")) (then (return_call_ref $"))) (EApp (EVar "$core.display") (EApp (EVar "slotTypeName") (EBinOp "+" (EBinOp "+" (EVar "given") (EVar "n")) (ELit (LInt 1)))))) (ELit (LString " (local.get $f)"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "argItemW") (ELit (LString "env"))) (EVar "i")))) (ELit (LString ""))))) (ERangeList (ELit (LInt 1)) (EVar "given") true))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "operandReadsW") (EVar "n")))) (ELit (LString " (struct.get $"))) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString " $code (ref.cast (ref $"))) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString ") (local.get $f))))))"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $mdk_pap")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " (type $"))) (EApp (EVar "$core.display") (EApp (EVar "slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString ") (param $self (ref eq))"))) (EApp (EVar "$core.display") (EApp (EVar "operandParamsW") (EVar "n")))) (ELit (LString " (result (ref eq))"))) (ELit (LString "    (local $env (ref $argarr)) (local $f (ref eq)) (local $total (ref $argarr)) (local $ne i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $env (struct.get $clos $env (ref.cast (ref $")) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString ") (local.get $self))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $f ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "argItemW") (ELit (LString "env"))) (ELit (LInt 0))))) (ELit (LString ")")))) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EVar "direct") (EBinOp "-" (EVar "c") (EVar "n"))))) (EApp (EApp (EVar "filter") (EVar "isDirectArity")) (EVar "originals")))) (EIf (EApp (EApp (EVar "all") (EVar "isDirectArity")) (EVar "originals")) (EListLit (ELit (LString "    (unreachable))"))) (EApp (EApp (EVar "papByArrayLines") (EVar "tailW")) (EVar "n")))))))
(DTypeSig false "papByArrayLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "papByArrayLines" ((PVar "tailW") (PVar "n")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    (local.set $ne (i32.sub (array.len (local.get $env)) (i32.const 1)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $total (array.new $argarr (ref.null eq) (i32.add (local.get $ne) (i32.const ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "))))"))) (ELit (LString "    (array.copy $argarr $argarr (local.get $total) (i32.const 0) (local.get $env) (i32.const 1) (local.get $ne))"))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (array.set $argarr (local.get $total) (i32.add (local.get $ne) (i32.const ")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ")) (local.get $a"))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "))"))))) (ERangeList (ELit (LInt 0)) (EVar "n") false))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailW") (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))) (ELit (LString " (local.get $f) (local.get $total)))"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "ClosureReach" true) (mem "alwaysExact" false) (mem "appliesArray" false) (mem "ascending" false) (mem "closTypeName" false) (mem "isDirectArity" false) (mem "partialCounts" false) (mem "slotTypeName" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false))))
(DTypeSig true "closTypeLines" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "closTypeLines" ((PVar "closures")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    ;; ── §4 closure ABI (one cell type an arity, code taking its operands) ──")) (ELit (LString "    (type $argarr (array (mut (ref null eq))))")) (ELit (LString "    (type $clos (sub (struct (field $arity i32) (field $env (ref $argarr)))))"))) (EIf (EApp (EApp (EDictApp "all") (EVar "isDirectArity")) (EVar "closures")) (EListLit) (EListLit (ELit (LString "    (type $codety (func (param (ref eq)) (param (ref $argarr)) (result (ref eq))))")) (ELit (LString "    (type $closn (sub final $clos (struct (field $arity i32) (field $env (ref $argarr)) (field $code (ref $codety)))))"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (type $")) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString " (sub final $clos (struct (field $arity i32) (field $env (ref $argarr)) (field $code (ref $"))) (EApp (EVar "$core.display") (EApp (EVar "slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString ")))))"))))) (EApp (EApp (EMethodRef "filter") (EVar "isDirectArity")) (EVar "closures")))))
(DTypeSig true "closApplyLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "WatCall") (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closApplyLines" ((PVar "callW") (PVar "tailW") (PVar "reach")) (EBlock (DoLet false false (PVar "partial") (EApp (EVar "partialCounts") (EVar "reach"))) (DoLet false false (PVar "applied") (EApp (EVar "ascending") (EFieldAccess (EFieldAccess (EVar "reach") "use") "applied"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; ── §4 universal apply runtime (exact / under-PAP / over-saturate) ──"))) (EIf (EApp (EApp (EDictApp "all") (EVar "isDirectArity")) (EVar "partial")) (EListLit) (EApp (EVar "manyPapLines") (EVar "tailW")))) (EIf (EApp (EVar "appliesArray") (EVar "reach")) (EApp (EApp (EApp (EVar "arrayApplyLines") (EVar "callW")) (EVar "tailW")) (EVar "reach")) (EListLit))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "applyOfW") (EVar "tailW")) (EVar "reach"))) (EVar "applied"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "papOfW") (EVar "tailW")) (EVar "reach"))) (EApp (EApp (EMethodRef "filter") (EVar "isDirectArity")) (EVar "partial")))))))
(DTypeSig false "manyPapLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "manyPapLines" ((PVar "tailW")) (EListLit (ELit (LString "  (func $mdk_pap (type $codety) (param $self (ref eq)) (param $args (ref $argarr)) (result (ref eq))")) (ELit (LString "    (local $env (ref $argarr)) (local $ne i32) (local $na i32) (local $total (ref $argarr))")) (ELit (LString "    (local.set $env (struct.get $clos $env (ref.cast (ref $clos) (local.get $self))))")) (ELit (LString "    (local.set $ne (i32.sub (array.len (local.get $env)) (i32.const 1)))")) (ELit (LString "    (local.set $na (array.len (local.get $args)))")) (ELit (LString "    (local.set $total (array.new $argarr (ref.null eq) (i32.add (local.get $ne) (local.get $na))))")) (ELit (LString "    (array.copy $argarr $argarr (local.get $total) (i32.const 0) (local.get $env) (i32.const 1) (local.get $ne))")) (ELit (LString "    (array.copy $argarr $argarr (local.get $total) (local.get $ne) (local.get $args) (i32.const 0) (local.get $na))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailW") (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))) (ELit (LString " (ref.as_non_null (array.get $argarr (local.get $env) (i32.const 0))) (local.get $total)))")))))
(DTypeSig false "arrayApplyLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "WatCall") (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "arrayApplyLines" ((PVar "callW") (PVar "tailW") (PVar "reach")) (EBlock (DoLet false false (PVar "partial") (EApp (EVar "partialCounts") (EVar "reach"))) (DoLet false false (PVar "surplus") (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "c")))) (EFieldAccess (EVar "reach") "applied")))) (EFieldAccess (EVar "reach") "closures"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $__mdk_apply (param $f (ref eq)) (param $args (ref $argarr)) (result (ref eq))")) (ELit (LString "    (local $ar i32) (local $na i32) (local $part (ref $argarr)) (local $r (ref eq))")) (ELit (LString "    (local.set $ar (struct.get $clos $arity (ref.cast (ref $clos) (local.get $f))))")) (ELit (LString "    (local.set $na (array.len (local.get $args)))")) (ELit (LString "    (if (i32.eq (local.get $na) (local.get $ar))")) (ELit (LString "      (then"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (if (ref.test (ref $")) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString ") (local.get $f)) (then (return_call_ref $"))) (EApp (EVar "$core.display") (EApp (EVar "slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString " (local.get $f)"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "argItemW") (ELit (LString "args"))) (EVar "i")))) (ELit (LString ""))))) (ERangeList (ELit (LInt 0)) (EVar "n") false))))) (ELit (LString " (struct.get $"))) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString " $code (ref.cast (ref $"))) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString ") (local.get $f))))))"))))) (EApp (EApp (EMethodRef "filter") (EVar "isDirectArity")) (EFieldAccess (EVar "reach") "closures")))) (EListLit (EIf (EApp (EApp (EDictApp "all") (EVar "isDirectArity")) (EFieldAccess (EVar "reach") "closures")) (ELit (LString "        (unreachable)))")) (ELit (LString "        (return_call_ref $codety (local.get $f) (local.get $args) (struct.get $closn $code (ref.cast (ref $closn) (local.get $f))))))"))))) (EIf (EApp (EMethodRef "isEmpty") (EVar "partial")) (EListLit) (EApp (EVar "underApplyLines") (EVar "partial")))) (EIf (EVar "surplus") (EApp (EApp (EVar "overApplyLines") (EVar "callW")) (EVar "tailW")) (EListLit (ELit (LString "    (unreachable))"))))))))
(DTypeSig false "underApplyLines" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "underApplyLines" ((PVar "partial")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    (if (i32.lt_s (local.get $na) (local.get $ar))")) (ELit (LString "      (then")) (ELit (LString "        (local.set $ar (i32.sub (local.get $ar) (local.get $na)))")) (ELit (LString "        (local.set $part (array.new $argarr (local.get $f) (i32.add (local.get $na) (i32.const 1))))")) (ELit (LString "        (array.copy $argarr $argarr (local.get $part) (i32.const 1) (local.get $args) (i32.const 0) (local.get $na))"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (if (i32.eq (local.get $ar) (i32.const ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ")) (then (return (struct.new $"))) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString " (local.get $ar) (local.get $part) (ref.func $mdk_pap"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ")))))"))))) (EApp (EApp (EMethodRef "filter") (EVar "isDirectArity")) (EVar "partial")))) (EListLit (EIf (EApp (EApp (EDictApp "all") (EVar "isDirectArity")) (EVar "partial")) (ELit (LString "        (unreachable)))")) (ELit (LString "        (return (struct.new $closn (local.get $ar) (local.get $part) (ref.func $mdk_pap)))))"))))))
(DTypeSig false "overApplyLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "overApplyLines" ((PVar "callW") (PVar "tailW")) (EListLit (ELit (LString "    (local.set $part (array.new $argarr (ref.null eq) (local.get $ar)))")) (ELit (LString "    (array.copy $argarr $argarr (local.get $part) (i32.const 0) (local.get $args) (i32.const 0) (local.get $ar))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $r (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))) (ELit (LString " (local.get $f) (local.get $part)))"))) (ELit (LString "    (local.set $part (array.new $argarr (ref.null eq) (i32.sub (local.get $na) (local.get $ar))))")) (ELit (LString "    (array.copy $argarr $argarr (local.get $part) (i32.const 0) (local.get $args) (local.get $ar) (i32.sub (local.get $na) (local.get $ar)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailW") (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))) (ELit (LString " (local.get $r) (local.get $part)))")))))
(DTypeSig false "argItemW" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "argItemW" ((PVar "arr") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(ref.as_non_null (array.get $argarr (local.get $")) (EApp (EVar "$core.display") (EVar "arr"))) (ELit (LString ") (i32.const "))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ")))"))))
(DTypeSig false "operandParamsW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "operandParamsW" ((PVar "n")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param $a")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " (ref eq))"))))) (ERangeList (ELit (LInt 0)) (EVar "n") false))))
(DTypeSig false "operandReadsW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "operandReadsW" ((PVar "n")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " (local.get $a")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ")"))))) (ERangeList (ELit (LInt 0)) (EVar "n") false))))
(DTypeSig false "applyOfW" (TyFun (TyCon "WatCall") (TyFun (TyCon "ClosureReach") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "applyOfW" ((PVar "tailW") (PVar "reach") (PVar "n")) (EBlock (DoLet false false (PVar "cell") (EBinOp "++" (EBinOp "++" (ELit (LString "(ref $")) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString ")")))) (DoLet false false (PVar "enter") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(return_call_ref $")) (EApp (EVar "$core.display") (EApp (EVar "slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString " (local.get $f)"))) (EApp (EVar "$core.display") (EApp (EVar "operandReadsW") (EVar "n")))) (ELit (LString " (struct.get $"))) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString " $code (ref.cast "))) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString " (local.get $f))))")))) (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $mdk_ap")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " (param $f (ref eq))"))) (EApp (EVar "$core.display") (EApp (EVar "operandParamsW") (EVar "n")))) (ELit (LString " (result (ref eq))")))) (DoExpr (EIf (EApp (EApp (EVar "alwaysExact") (EVar "reach")) (EVar "n")) (EListLit (EVar "head") (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EVar "enter"))) (ELit (LString ")")))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "head")) (EIf (EApp (EApp (EDictApp "elem") (EVar "n")) (EFieldAccess (EVar "reach") "closures")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (ref.test ")) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString " (local.get $f))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then ")) (EApp (EVar "$core.display") (EVar "enter"))) (ELit (LString "))")))) (EListLit))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailW") (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))) (ELit (LString " (local.get $f) (array.new_fixed $argarr "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "operandReadsW") (EVar "n")))) (ELit (LString ")))")))))))))
(DTypeSig false "papOfW" (TyFun (TyCon "WatCall") (TyFun (TyCon "ClosureReach") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "papOfW" ((PVar "tailW") (PVar "reach") (PVar "n")) (EBlock (DoLet false false (PVar "originals") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "n")))) (EFieldAccess (EVar "reach") "closures"))) (DoLet false true (PVar "direct") (ELam ((PVar "given")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "closTypeName") (EBinOp "+" (EVar "given") (EVar "n")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (i32.eq (array.len (local.get $env)) (i32.const ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "given") (ELit (LInt 1))))) (ELit (LString ")) (then (return_call_ref $"))) (EApp (EVar "$core.display") (EApp (EVar "slotTypeName") (EBinOp "+" (EBinOp "+" (EVar "given") (EVar "n")) (ELit (LInt 1)))))) (ELit (LString " (local.get $f)"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "argItemW") (ELit (LString "env"))) (EVar "i")))) (ELit (LString ""))))) (ERangeList (ELit (LInt 1)) (EVar "given") true))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "operandReadsW") (EVar "n")))) (ELit (LString " (struct.get $"))) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString " $code (ref.cast (ref $"))) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString ") (local.get $f))))))"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $mdk_pap")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " (type $"))) (EApp (EVar "$core.display") (EApp (EVar "slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString ") (param $self (ref eq))"))) (EApp (EVar "$core.display") (EApp (EVar "operandParamsW") (EVar "n")))) (ELit (LString " (result (ref eq))"))) (ELit (LString "    (local $env (ref $argarr)) (local $f (ref eq)) (local $total (ref $argarr)) (local $ne i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $env (struct.get $clos $env (ref.cast (ref $")) (EApp (EVar "$core.display") (EApp (EVar "closTypeName") (EVar "n")))) (ELit (LString ") (local.get $self))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $f ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "argItemW") (ELit (LString "env"))) (ELit (LInt 0))))) (ELit (LString ")")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EVar "direct") (EBinOp "-" (EVar "c") (EVar "n"))))) (EApp (EApp (EMethodRef "filter") (EVar "isDirectArity")) (EVar "originals")))) (EIf (EApp (EApp (EDictApp "all") (EVar "isDirectArity")) (EVar "originals")) (EListLit (ELit (LString "    (unreachable))"))) (EApp (EApp (EVar "papByArrayLines") (EVar "tailW")) (EVar "n")))))))
(DTypeSig false "papByArrayLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "papByArrayLines" ((PVar "tailW") (PVar "n")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    (local.set $ne (i32.sub (array.len (local.get $env)) (i32.const 1)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $total (array.new $argarr (ref.null eq) (i32.add (local.get $ne) (i32.const ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "))))"))) (ELit (LString "    (array.copy $argarr $argarr (local.get $total) (i32.const 0) (local.get $env) (i32.const 1) (local.get $ne))"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (array.set $argarr (local.get $total) (i32.add (local.get $ne) (i32.const ")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ")) (local.get $a"))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "))"))))) (ERangeList (ELit (LInt 0)) (EVar "n") false))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "tailW") (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))) (ELit (LString " (local.get $f) (local.get $total)))"))))))
