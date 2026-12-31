# META
source_lines=225
stages=DESUGAR,MARK
# SOURCE
-- A user's `js` bindings: the wrapper that takes Medaka values to JavaScript ones and
-- back, and the helpers it calls.

import backend.wasm_symbol_names as WN
import backend.wasm_host_imports.{
  JsImport(..), jsWireParam, jsWireResult, jsWireTy
}
import support.util.{anyList, contains, filterList, joinWith, listLen}
import backend.wasm_preamble_text.{WatCall}

-- The WAT identifiers of an extern's import and of its wrapper, without the
-- `$`.  The two prefixes differ, so no import can share a wrapper's identifier
-- whatever the names, and a Medaka name never holds a `.`, so no function the
-- program defines under its own name can share either.
jsffiImportId : String -> String
jsffiImportId name = WN.wasmName (WN.WJSImport name)

export
jsffiWrapperId : String -> String
jsffiWrapperId name = WN.wasmName (WN.WJSWrapper name)

isChannelHead : String -> Bool
isChannelHead head = head == "String" || head == "Array"

-- The heads section 3.1 gives a crossing to: the FFI v1 crossable set
-- (compiler/FFI-ABI.md section 1).  The wrapper's catch-all arms assume one.
export
jsCrossableHead : String -> Bool
jsCrossableHead head = contains head [
  "Int", "Float", "Bool", "Char", "String", "Array", "Unit", "U8", "U16", "U32",
  "I32", "U64", "I64"
]

-- The wrapper (`jsffiWrapperId`): Medaka values in, the import called, a Medaka
-- value out.  `intTrap` and `charTrap` stop the program for a result that is
-- not an `Int` or not a `Char`, and `copyTrap` for an `Array` element written
-- back outside `Int`'s range.  An `Array` result never reaches here: it is an
-- emitter gap, as on native.
export
jsffiWrapperLines : WatCall ->
  JsImport ->
  List String ->
  List String ->
  List String ->
  List String
jsffiWrapperLines callW imp intTrap charTrap copyTrap =
  let ps = zipOrdinals imp.params 0
  let params =
    joinWith "" (map (p => " (param $p\{intToString (snd p)} (ref eq))") ps)
  let held = jsWireResult imp.result /= ""
  let rLocal = if held then " (local $r \{jsWireTy imp.result})" else ""
  let push =
    if anyList (p => isChannelHead (fst p)) ps then
      "    (\{callW "mdk_path_reset" 0})" :: flatMap (jsPushArg callW ps) ps
    else
      []
  [
      "  (func $\{jsffiWrapperId imp.medakaName}\{params} (result (ref eq))",
      "    (local $off i32)\{rLocal}",
    ]
    ++ push
    ++ flatMap (jsWireArg callW ps) ps
    ++ [
      "    \{callW (jsffiImportId imp.medakaName) (listLen (filterList (/= "") (map jsWireParam imp.params)))}",
    ]
    ++ (if held then ["    local.set $r"] else [])
    ++ flatMap (jsCopyBack callW copyTrap) ps
    ++ jsUnwire callW imp.result intTrap charTrap
    ++ ["  )"]

-- The parameters of the `Array` arguments before parameter [i], in order.
earlierArrays : List (String, Int) -> Int -> List Int
earlierArrays ps i = map snd (filterList ((h, j) => h == "Array" && j < i) ps)

-- Whether parameters [i] and [j] are one array.
sameParam : Int -> Int -> String
sameParam i j =
  "(ref.eq (local.get $p\{intToString i}) (local.get $p\{intToString j}))"

-- a `String` or `Array` argument's contents, appended to the path channel.  An
-- array an earlier argument is too is there already.
jsPushArg : WatCall -> List (String, Int) -> (String, Int) -> List String
jsPushArg callW _ ("String", i) = [
  "    (\{callW "mdk_push_path_more" 1} (ref.cast (ref $str) (local.get $p\{intToString i})))",
]
jsPushArg callW ps ("Array", i) =
  let push =
    "(\{callW "mdk_jsffi_push_ints" 1} (ref.cast (ref $arr) (local.get $p\{intToString i})))"
  [
    "    "
      ++ fold
        (inner j => "(if \{sameParam i j} (then) (else \{inner}))")
        push
        (earlierArrays ps i),
  ]
jsPushArg _callW _ _ = []

-- an argument's wasm value (`jsWireParam`).  An `Array` that is the `k`th `Array`
-- argument again, counted from 0, is `-1 - k` in place of its length.
jsWireArg : WatCall -> List (String, Int) -> (String, Int) -> List String
jsWireArg callW ps (head, i) =
  let p = "(local.get $p\{intToString i})"
  match head
    "Unit" => []
    "Int" => ["    (\{callW "mdk_unbox_int" 1} \{p})"]
    "Float" => ["    (struct.get $float 0 (ref.cast (ref $float) \{p}))"]
    "Bool" => ["    (i31.get_u (ref.cast (ref i31) \{p}))"]
    "Char" => ["    (i31.get_u (ref.cast (ref i31) \{p}))"]
    "U64" => ["    (struct.get $u64 0 (ref.cast (ref $u64) \{p}))"]
    "I64" => ["    (struct.get $i64 0 (ref.cast (ref $i64) \{p}))"]
    "String" =>
      ["    (array.len (struct.get $str $bytes (ref.cast (ref $str) \{p})))"]
    "Array" => [
      "    "
        ++ foldRight
          ((j, k) inner =>
            "(if (result i32) \{sameParam i j} (then (i32.const \{intToString (-1 - k)})) (else \{inner}))")
          "(array.len (ref.cast (ref $arr) \{p}))"
          (zipOrdinals (earlierArrays ps i) 0),
    ]
    _ => ["    (i32.wrap_i64 (\{callW "mdk_unbox_int" 1} \{p}))"]

zipOrdinals : List a -> Int -> List (a, Int)
zipOrdinals [] _ = []
zipOrdinals (x :: rest) k = (x, k) :: zipOrdinals rest (k + 1)

-- an `Array` argument's copy-back from the result channel, at `$off`
jsCopyBack : WatCall -> List String -> (String, Int) -> List String
jsCopyBack callW trap ("Array", i) =
  [
      "    (local.set $off (\{callW "mdk_jsffi_copy_back" 2} (ref.cast (ref $arr) (local.get $p\{intToString i})) (local.get $off)))",
      "    (if (i32.lt_s (local.get $off) (i32.const 0)) (then",
    ]
    ++ map ("      " ++ _) trap
    ++ ["    ))"]
jsCopyBack _callW _ _ = []

-- the result as a Medaka value
jsUnwire : WatCall -> String -> List String -> List String -> List String
jsUnwire callW "Int" intTrap _ =
  [
      "    (if (i64.ne (i64.shr_s (i64.shl (local.get $r) (i64.const 1)) (i64.const 1)) (local.get $r)) (then",
    ]
    ++ map ("      " ++ _) intTrap
    ++ ["    ))", "    (\{callW "mdk_box_int" 1} (local.get $r))"]
jsUnwire _callW "Char" _ charTrap =
  [
      "    (if (i32.eqz (i32.and (i32.lt_u (local.get $r) (i32.const 1114112))",
      "        (i32.or (i32.lt_u (local.get $r) (i32.const 55296)) (i32.gt_u (local.get $r) (i32.const 57343))))) (then",
    ]
    ++ map ("      " ++ _) charTrap
    ++ ["    ))", "    (ref.i31 (local.get $r))"]
jsUnwire _callW "Float" _ _ = ["    (struct.new $float (local.get $r))"]
jsUnwire _callW "Bool" _ _ =
  ["    (ref.i31 (i32.ne (local.get $r) (i32.const 0)))"]
jsUnwire callW "U8" _ _ = [
  "    (\{callW "mdk_box_int" 1} (i64.extend_i32_u (i32.and (local.get $r) (i32.const 255))))",
]
jsUnwire callW "U16" _ _ = [
  "    (\{callW "mdk_box_int" 1} (i64.extend_i32_u (i32.and (local.get $r) (i32.const 65535))))",
]
jsUnwire callW "U32" _ _ =
  ["    (\{callW "mdk_box_int" 1} (i64.extend_i32_u (local.get $r)))"]
jsUnwire callW "I32" _ _ =
  ["    (\{callW "mdk_box_int" 1} (i64.extend_i32_s (local.get $r)))"]
jsUnwire _callW "U64" _ _ = ["    (struct.new $u64 (local.get $r))"]
jsUnwire _callW "I64" _ _ = ["    (struct.new $i64 (local.get $r))"]
jsUnwire callW "String" _ _ =
  ["    (\{callW "mdk_jsffi_result_str" 1} (local.get $off))"]
jsUnwire _callW _ _ _ = ["    (ref.i31 (i32.const 0))"]

-- An `Array Int` argument crosses as 8 little-endian bytes per element, and its
-- copy-back is read the same way.  `$mdk_jsffi_copy_back` checks every word
-- before it writes any, and answers -1 for a word outside `Int`'s 63 bits.
export
jsffiArrayLines : WatCall -> List String
jsffiArrayLines callW = [
  "  ;; push an Array Int's elements to the host path buffer, 8 LE bytes each.",
  "  (func $mdk_jsffi_push_ints (param $a (ref $arr))",
  "    (local $i i32) (local $n i32) (local $w i64) (local $k i32)",
  "    (local.set $n (array.len (local.get $a)))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (local.set $w (\{callW "mdk_unbox_int" 1} (array.get $arr (local.get $a) (local.get $i))))",
  "      (local.set $k (i32.const 0))",
  "      (block $bd (loop $bl",
  "        (br_if $bd (i32.ge_s (local.get $k) (i32.const 8)))",
  "        (\{callW "mdk_path_push" 1} (i32.wrap_i64 (i64.and (local.get $w) (i64.const 255))))",
  "        (local.set $w (i64.shr_u (local.get $w) (i64.const 8)))",
  "        (local.set $k (i32.add (local.get $k) (i32.const 1))) (br $bl)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    )",
  "  ;; the 8 LE bytes at $at of the host result buffer, as an i64.",
  "  (func $mdk_jsffi_result_i64 (param $at i32) (result i64)",
  "    (i64.or (i64.extend_i32_u (\{callW "mdk_result_word" 1} (local.get $at)))",
  "      (i64.shl (i64.extend_i32_u (\{callW "mdk_result_word" 1} (i32.add (local.get $at) (i32.const 4)))) (i64.const 32))))",
  "  ;; copy an Array Int argument back from the result buffer at $off: the next",
  "  ;; offset, or -1 with nothing written when a word is outside Int's 63 bits.",
  "  (func $mdk_jsffi_copy_back (param $a (ref $arr)) (param $off i32) (result i32)",
  "    (local $i i32) (local $n i32) (local $w i64)",
  "    (local.set $n (array.len (local.get $a)))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (local.set $w (\{callW "mdk_jsffi_result_i64" 1} (i32.add (local.get $off) (i32.shl (local.get $i) (i32.const 3)))))",
  "      (if (i64.ne (i64.shr_s (i64.shl (local.get $w) (i64.const 1)) (i64.const 1)) (local.get $w))",
  "        (then (return (i32.const -1))))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d2 (loop $l2",
  "      (br_if $d2 (i32.ge_s (local.get $i) (local.get $n)))",
  "      (array.set $arr (local.get $a) (local.get $i)",
  "        (\{callW "mdk_box_int" 1} (\{callW "mdk_jsffi_result_i64" 1} (i32.add (local.get $off) (i32.shl (local.get $i) (i32.const 3))))))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l2)))",
  "    (i32.add (local.get $off) (i32.shl (local.get $n) (i32.const 3))))",
]

-- A `String` result: the result buffer from `$off`, past any copy-back words,
-- read as UTF-8 by `$mdk_u8_to_str_lossy`.
export
jsffiResultStrLines : WatCall -> List String
jsffiResultStrLines callW = [
  "  ;; the host result buffer from $off to its end, as a $str.",
  "  (func $mdk_jsffi_result_str (param $off i32) (result (ref $str))",
  "    (\{callW "mdk_u8_to_str_lossy" 1} (\{callW "mdk_io_result_bytes" 1} (local.get $off))))",
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true) (mem "jsWireParam" false) (mem "jsWireResult" false) (mem "jsWireTy" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "joinWith" false) (mem "listLen" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false))))
(DTypeSig false "jsffiImportId" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsffiImportId" ((PVar "name")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WJSImport") (EVar "name"))))
(DTypeSig true "jsffiWrapperId" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsffiWrapperId" ((PVar "name")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WJSWrapper") (EVar "name"))))
(DTypeSig false "isChannelHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isChannelHead" ((PVar "head")) (EBinOp "||" (EBinOp "==" (EVar "head") (ELit (LString "String"))) (EBinOp "==" (EVar "head") (ELit (LString "Array")))))
(DTypeSig true "jsCrossableHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "jsCrossableHead" ((PVar "head")) (EApp (EApp (EVar "contains") (EVar "head")) (EListLit (ELit (LString "Int")) (ELit (LString "Float")) (ELit (LString "Bool")) (ELit (LString "Char")) (ELit (LString "String")) (ELit (LString "Array")) (ELit (LString "Unit")) (ELit (LString "U8")) (ELit (LString "U16")) (ELit (LString "U32")) (ELit (LString "I32")) (ELit (LString "U64")) (ELit (LString "I64")))))
(DTypeSig true "jsffiWrapperLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "JsImport") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "jsffiWrapperLines" ((PVar "callW") (PVar "imp") (PVar "intTrap") (PVar "charTrap") (PVar "copyTrap")) (EBlock (DoLet false false (PVar "ps") (EApp (EApp (EVar "zipOrdinals") (EFieldAccess (EVar "imp") "params")) (ELit (LInt 0)))) (DoLet false false (PVar "params") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param $p")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "p"))))) (ELit (LString " (ref eq))"))))) (EVar "ps")))) (DoLet false false (PVar "held") (EBinOp "/=" (EApp (EVar "jsWireResult") (EFieldAccess (EVar "imp") "result")) (ELit (LString "")))) (DoLet false false (PVar "rLocal") (EIf (EVar "held") (EBinOp "++" (EBinOp "++" (ELit (LString " (local $r ")) (EApp (EVar "$core.display") (EApp (EVar "jsWireTy") (EFieldAccess (EVar "imp") "result")))) (ELit (LString ")"))) (ELit (LString "")))) (DoLet false false (PVar "push") (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EVar "isChannelHead") (EApp (EVar "fst") (EVar "p"))))) (EVar "ps")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "jsPushArg") (EVar "callW")) (EVar "ps"))) (EVar "ps"))) (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EApp (EVar "jsffiWrapperId") (EFieldAccess (EVar "imp") "medakaName")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "params"))) (ELit (LString " (result (ref eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local $off i32)")) (EApp (EVar "$core.display") (EVar "rLocal"))) (ELit (LString "")))) (EVar "push")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "jsWireArg") (EVar "callW")) (EVar "ps"))) (EVar "ps"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (EApp (EVar "jsffiImportId") (EFieldAccess (EVar "imp") "medakaName"))) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "map") (EVar "jsWireParam")) (EFieldAccess (EVar "imp") "params"))))))) (ELit (LString ""))))) (EIf (EVar "held") (EListLit (ELit (LString "    local.set $r"))) (EListLit))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "jsCopyBack") (EVar "callW")) (EVar "copyTrap"))) (EVar "ps"))) (EApp (EApp (EApp (EApp (EVar "jsUnwire") (EVar "callW")) (EFieldAccess (EVar "imp") "result")) (EVar "intTrap")) (EVar "charTrap"))) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "earlierArrays" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "earlierArrays" ((PVar "ps") (PVar "i")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "h") (PVar "j"))) (EBinOp "&&" (EBinOp "==" (EVar "h") (ELit (LString "Array"))) (EBinOp "<" (EVar "j") (EVar "i"))))) (EVar "ps"))))
(DTypeSig false "sameParam" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "sameParam" ((PVar "i") (PVar "j")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(ref.eq (local.get $p")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ") (local.get $p"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "j")))) (ELit (LString "))"))))
(DTypeSig false "jsPushArg" (TyFun (TyCon "WatCall") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "jsPushArg" ((PVar "callW") PWild (PTuple (PLit (LString "String")) (PVar "i"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path_more"))) (ELit (LInt 1))))) (ELit (LString " (ref.cast (ref $str) (local.get $p"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ")))")))))
(DFunDef false "jsPushArg" ((PVar "callW") (PVar "ps") (PTuple (PLit (LString "Array")) (PVar "i"))) (EBlock (DoLet false false (PVar "push") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_jsffi_push_ints"))) (ELit (LInt 1))))) (ELit (LString " (ref.cast (ref $arr) (local.get $p"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ")))")))) (DoExpr (EListLit (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "inner") (PVar "j")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(if ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "sameParam") (EVar "i")) (EVar "j")))) (ELit (LString " (then) (else "))) (EApp (EVar "$core.display") (EVar "inner"))) (ELit (LString "))"))))) (EVar "push")) (EApp (EApp (EVar "earlierArrays") (EVar "ps")) (EVar "i"))))))))
(DFunDef false "jsPushArg" ((PVar "_callW") PWild PWild) (EListLit))
(DTypeSig false "jsWireArg" (TyFun (TyCon "WatCall") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "jsWireArg" ((PVar "callW") (PVar "ps") (PTuple (PVar "head") (PVar "i"))) (EBlock (DoLet false false (PVar "p") (EBinOp "++" (EBinOp "++" (ELit (LString "(local.get $p")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ")")))) (DoExpr (EMatch (EVar "head") (arm (PLit (LString "Unit")) () (EListLit)) (arm (PLit (LString "Int")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ")"))))) (arm (PLit (LString "Float")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (struct.get $float 0 (ref.cast (ref $float) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))"))))) (arm (PLit (LString "Bool")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (i31.get_u (ref.cast (ref i31) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))"))))) (arm (PLit (LString "Char")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (i31.get_u (ref.cast (ref i31) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))"))))) (arm (PLit (LString "U64")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (struct.get $u64 0 (ref.cast (ref $u64) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))"))))) (arm (PLit (LString "I64")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (struct.get $i64 0 (ref.cast (ref $i64) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))"))))) (arm (PLit (LString "String")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (array.len (struct.get $str $bytes (ref.cast (ref $str) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ")))"))))) (arm (PLit (LString "Array")) () (EListLit (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PTuple (PVar "j") (PVar "k")) (PVar "inner")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(if (result i32) ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "sameParam") (EVar "i")) (EVar "j")))) (ELit (LString " (then (i32.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EUnOp "-" (ELit (LInt 1))) (EVar "k"))))) (ELit (LString ")) (else "))) (EApp (EVar "$core.display") (EVar "inner"))) (ELit (LString "))"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "(array.len (ref.cast (ref $arr) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))")))) (EApp (EApp (EVar "zipOrdinals") (EApp (EApp (EVar "earlierArrays") (EVar "ps")) (EVar "i"))) (ELit (LInt 0))))))) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (i32.wrap_i64 (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))")))))))))
(DTypeSig false "zipOrdinals" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyCon "Int"))))))
(DFunDef false "zipOrdinals" ((PList) PWild) (EListLit))
(DFunDef false "zipOrdinals" ((PCons (PVar "x") (PVar "rest")) (PVar "k")) (EBinOp "::" (ETuple (EVar "x") (EVar "k")) (EApp (EApp (EVar "zipOrdinals") (EVar "rest")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))
(DTypeSig false "jsCopyBack" (TyFun (TyCon "WatCall") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "jsCopyBack" ((PVar "callW") (PVar "trap") (PTuple (PLit (LString "Array")) (PVar "i"))) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $off (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_jsffi_copy_back"))) (ELit (LInt 2))))) (ELit (LString " (ref.cast (ref $arr) (local.get $p"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ")) (local.get $off)))"))) (ELit (LString "    (if (i32.lt_s (local.get $off) (i32.const 0)) (then"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "      ")) (EVar "$sec$s")))) (EVar "trap"))) (EListLit (ELit (LString "    ))")))))
(DFunDef false "jsCopyBack" ((PVar "_callW") PWild PWild) (EListLit))
(DTypeSig false "jsUnwire" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "Int")) (PVar "intTrap") PWild) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    (if (i64.ne (i64.shr_s (i64.shl (local.get $r) (i64.const 1)) (i64.const 1)) (local.get $r)) (then"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "      ")) (EVar "$sec$s")))) (EVar "intTrap"))) (EListLit (ELit (LString "    ))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $r))"))))))
(DFunDef false "jsUnwire" ((PVar "_callW") (PLit (LString "Char")) PWild (PVar "charTrap")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    (if (i32.eqz (i32.and (i32.lt_u (local.get $r) (i32.const 1114112))")) (ELit (LString "        (i32.or (i32.lt_u (local.get $r) (i32.const 55296)) (i32.gt_u (local.get $r) (i32.const 57343))))) (then"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "      ")) (EVar "$sec$s")))) (EVar "charTrap"))) (EListLit (ELit (LString "    ))")) (ELit (LString "    (ref.i31 (local.get $r))")))))
(DFunDef false "jsUnwire" ((PVar "_callW") (PLit (LString "Float")) PWild PWild) (EListLit (ELit (LString "    (struct.new $float (local.get $r))"))))
(DFunDef false "jsUnwire" ((PVar "_callW") (PLit (LString "Bool")) PWild PWild) (EListLit (ELit (LString "    (ref.i31 (i32.ne (local.get $r) (i32.const 0)))"))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "U8")) PWild PWild) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.extend_i32_u (i32.and (local.get $r) (i32.const 255))))")))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "U16")) PWild PWild) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.extend_i32_u (i32.and (local.get $r) (i32.const 65535))))")))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "U32")) PWild PWild) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.extend_i32_u (local.get $r)))")))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "I32")) PWild PWild) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.extend_i32_s (local.get $r)))")))))
(DFunDef false "jsUnwire" ((PVar "_callW") (PLit (LString "U64")) PWild PWild) (EListLit (ELit (LString "    (struct.new $u64 (local.get $r))"))))
(DFunDef false "jsUnwire" ((PVar "_callW") (PLit (LString "I64")) PWild PWild) (EListLit (ELit (LString "    (struct.new $i64 (local.get $r))"))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "String")) PWild PWild) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_jsffi_result_str"))) (ELit (LInt 1))))) (ELit (LString " (local.get $off))")))))
(DFunDef false "jsUnwire" ((PVar "_callW") PWild PWild PWild) (EListLit (ELit (LString "    (ref.i31 (i32.const 0))"))))
(DTypeSig true "jsffiArrayLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "jsffiArrayLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; push an Array Int's elements to the host path buffer, 8 LE bytes each.")) (ELit (LString "  (func $mdk_jsffi_push_ints (param $a (ref $arr))")) (ELit (LString "    (local $i i32) (local $n i32) (local $w i64) (local $k i32)")) (ELit (LString "    (local.set $n (array.len (local.get $a)))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (local.set $w (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (array.get $arr (local.get $a) (local.get $i))))"))) (ELit (LString "      (local.set $k (i32.const 0))")) (ELit (LString "      (block $bd (loop $bl")) (ELit (LString "        (br_if $bd (i32.ge_s (local.get $k) (i32.const 8)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_push"))) (ELit (LInt 1))))) (ELit (LString " (i32.wrap_i64 (i64.and (local.get $w) (i64.const 255))))"))) (ELit (LString "        (local.set $w (i64.shr_u (local.get $w) (i64.const 8)))")) (ELit (LString "        (local.set $k (i32.add (local.get $k) (i32.const 1))) (br $bl)))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    )")) (ELit (LString "  ;; the 8 LE bytes at $at of the host result buffer, as an i64.")) (ELit (LString "  (func $mdk_jsffi_result_i64 (param $at i32) (result i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (i64.or (i64.extend_i32_u (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_result_word"))) (ELit (LInt 1))))) (ELit (LString " (local.get $at)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (i64.shl (i64.extend_i32_u (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_result_word"))) (ELit (LInt 1))))) (ELit (LString " (i32.add (local.get $at) (i32.const 4)))) (i64.const 32))))"))) (ELit (LString "  ;; copy an Array Int argument back from the result buffer at $off: the next")) (ELit (LString "  ;; offset, or -1 with nothing written when a word is outside Int's 63 bits.")) (ELit (LString "  (func $mdk_jsffi_copy_back (param $a (ref $arr)) (param $off i32) (result i32)")) (ELit (LString "    (local $i i32) (local $n i32) (local $w i64)")) (ELit (LString "    (local.set $n (array.len (local.get $a)))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (local.set $w (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_jsffi_result_i64"))) (ELit (LInt 1))))) (ELit (LString " (i32.add (local.get $off) (i32.shl (local.get $i) (i32.const 3)))))"))) (ELit (LString "      (if (i64.ne (i64.shr_s (i64.shl (local.get $w) (i64.const 1)) (i64.const 1)) (local.get $w))")) (ELit (LString "        (then (return (i32.const -1))))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d2 (loop $l2")) (ELit (LString "      (br_if $d2 (i32.ge_s (local.get $i) (local.get $n)))")) (ELit (LString "      (array.set $arr (local.get $a) (local.get $i)")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_jsffi_result_i64"))) (ELit (LInt 1))))) (ELit (LString " (i32.add (local.get $off) (i32.shl (local.get $i) (i32.const 3))))))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l2)))")) (ELit (LString "    (i32.add (local.get $off) (i32.shl (local.get $n) (i32.const 3))))"))))
(DTypeSig true "jsffiResultStrLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "jsffiResultStrLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; the host result buffer from $off to its end, as a $str.")) (ELit (LString "  (func $mdk_jsffi_result_str (param $off i32) (result (ref $str))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_u8_to_str_lossy"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (local.get $off))))")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true) (mem "jsWireParam" false) (mem "jsWireResult" false) (mem "jsWireTy" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "joinWith" false) (mem "listLen" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false))))
(DTypeSig false "jsffiImportId" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsffiImportId" ((PVar "name")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WJSImport") (EVar "name"))))
(DTypeSig true "jsffiWrapperId" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsffiWrapperId" ((PVar "name")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WJSWrapper") (EVar "name"))))
(DTypeSig false "isChannelHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isChannelHead" ((PVar "head")) (EBinOp "||" (EBinOp "==" (EVar "head") (ELit (LString "String"))) (EBinOp "==" (EVar "head") (ELit (LString "Array")))))
(DTypeSig true "jsCrossableHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "jsCrossableHead" ((PVar "head")) (EApp (EApp (EVar "contains") (EVar "head")) (EListLit (ELit (LString "Int")) (ELit (LString "Float")) (ELit (LString "Bool")) (ELit (LString "Char")) (ELit (LString "String")) (ELit (LString "Array")) (ELit (LString "Unit")) (ELit (LString "U8")) (ELit (LString "U16")) (ELit (LString "U32")) (ELit (LString "I32")) (ELit (LString "U64")) (ELit (LString "I64")))))
(DTypeSig true "jsffiWrapperLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "JsImport") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "jsffiWrapperLines" ((PVar "callW") (PVar "imp") (PVar "intTrap") (PVar "charTrap") (PVar "copyTrap")) (EBlock (DoLet false false (PVar "ps") (EApp (EApp (EVar "zipOrdinals") (EFieldAccess (EVar "imp") "params")) (ELit (LInt 0)))) (DoLet false false (PVar "params") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param $p")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "p"))))) (ELit (LString " (ref eq))"))))) (EVar "ps")))) (DoLet false false (PVar "held") (EBinOp "/=" (EApp (EVar "jsWireResult") (EFieldAccess (EVar "imp") "result")) (ELit (LString "")))) (DoLet false false (PVar "rLocal") (EIf (EVar "held") (EBinOp "++" (EBinOp "++" (ELit (LString " (local $r ")) (EApp (EVar "$core.display") (EApp (EVar "jsWireTy") (EFieldAccess (EVar "imp") "result")))) (ELit (LString ")"))) (ELit (LString "")))) (DoLet false false (PVar "push") (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EVar "isChannelHead") (EApp (EVar "fst") (EVar "p"))))) (EVar "ps")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "jsPushArg") (EVar "callW")) (EVar "ps"))) (EVar "ps"))) (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EApp (EVar "jsffiWrapperId") (EFieldAccess (EVar "imp") "medakaName")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "params"))) (ELit (LString " (result (ref eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local $off i32)")) (EApp (EVar "$core.display") (EVar "rLocal"))) (ELit (LString "")))) (EVar "push")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "jsWireArg") (EVar "callW")) (EVar "ps"))) (EVar "ps"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (EApp (EVar "jsffiImportId") (EFieldAccess (EVar "imp") "medakaName"))) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EMethodRef "map") (EVar "jsWireParam")) (EFieldAccess (EVar "imp") "params"))))))) (ELit (LString ""))))) (EIf (EVar "held") (EListLit (ELit (LString "    local.set $r"))) (EListLit))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "jsCopyBack") (EVar "callW")) (EVar "copyTrap"))) (EVar "ps"))) (EApp (EApp (EApp (EApp (EVar "jsUnwire") (EVar "callW")) (EFieldAccess (EVar "imp") "result")) (EVar "intTrap")) (EVar "charTrap"))) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "earlierArrays" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "earlierArrays" ((PVar "ps") (PVar "i")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "h") (PVar "j"))) (EBinOp "&&" (EBinOp "==" (EVar "h") (ELit (LString "Array"))) (EBinOp "<" (EVar "j") (EVar "i"))))) (EVar "ps"))))
(DTypeSig false "sameParam" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "sameParam" ((PVar "i") (PVar "j")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(ref.eq (local.get $p")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ") (local.get $p"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "j")))) (ELit (LString "))"))))
(DTypeSig false "jsPushArg" (TyFun (TyCon "WatCall") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "jsPushArg" ((PVar "callW") PWild (PTuple (PLit (LString "String")) (PVar "i"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_push_path_more"))) (ELit (LInt 1))))) (ELit (LString " (ref.cast (ref $str) (local.get $p"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ")))")))))
(DFunDef false "jsPushArg" ((PVar "callW") (PVar "ps") (PTuple (PLit (LString "Array")) (PVar "i"))) (EBlock (DoLet false false (PVar "push") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_jsffi_push_ints"))) (ELit (LInt 1))))) (ELit (LString " (ref.cast (ref $arr) (local.get $p"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ")))")))) (DoExpr (EListLit (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "inner") (PVar "j")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(if ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "sameParam") (EVar "i")) (EVar "j")))) (ELit (LString " (then) (else "))) (EApp (EVar "$core.display") (EVar "inner"))) (ELit (LString "))"))))) (EVar "push")) (EApp (EApp (EVar "earlierArrays") (EVar "ps")) (EVar "i"))))))))
(DFunDef false "jsPushArg" ((PVar "_callW") PWild PWild) (EListLit))
(DTypeSig false "jsWireArg" (TyFun (TyCon "WatCall") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "jsWireArg" ((PVar "callW") (PVar "ps") (PTuple (PVar "head") (PVar "i"))) (EBlock (DoLet false false (PVar "p") (EBinOp "++" (EBinOp "++" (ELit (LString "(local.get $p")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ")")))) (DoExpr (EMatch (EVar "head") (arm (PLit (LString "Unit")) () (EListLit)) (arm (PLit (LString "Int")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ")"))))) (arm (PLit (LString "Float")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (struct.get $float 0 (ref.cast (ref $float) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))"))))) (arm (PLit (LString "Bool")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (i31.get_u (ref.cast (ref i31) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))"))))) (arm (PLit (LString "Char")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (i31.get_u (ref.cast (ref i31) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))"))))) (arm (PLit (LString "U64")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (struct.get $u64 0 (ref.cast (ref $u64) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))"))))) (arm (PLit (LString "I64")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (struct.get $i64 0 (ref.cast (ref $i64) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))"))))) (arm (PLit (LString "String")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (array.len (struct.get $str $bytes (ref.cast (ref $str) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ")))"))))) (arm (PLit (LString "Array")) () (EListLit (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PTuple (PVar "j") (PVar "k")) (PVar "inner")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(if (result i32) ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "sameParam") (EVar "i")) (EVar "j")))) (ELit (LString " (then (i32.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EUnOp "-" (ELit (LInt 1))) (EVar "k"))))) (ELit (LString ")) (else "))) (EApp (EVar "$core.display") (EVar "inner"))) (ELit (LString "))"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "(array.len (ref.cast (ref $arr) ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))")))) (EApp (EApp (EVar "zipOrdinals") (EApp (EApp (EVar "earlierArrays") (EVar "ps")) (EVar "i"))) (ELit (LInt 0))))))) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (i32.wrap_i64 (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "))")))))))))
(DTypeSig false "zipOrdinals" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyCon "Int"))))))
(DFunDef false "zipOrdinals" ((PList) PWild) (EListLit))
(DFunDef false "zipOrdinals" ((PCons (PVar "x") (PVar "rest")) (PVar "k")) (EBinOp "::" (ETuple (EVar "x") (EVar "k")) (EApp (EApp (EVar "zipOrdinals") (EVar "rest")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))
(DTypeSig false "jsCopyBack" (TyFun (TyCon "WatCall") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "jsCopyBack" ((PVar "callW") (PVar "trap") (PTuple (PLit (LString "Array")) (PVar "i"))) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $off (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_jsffi_copy_back"))) (ELit (LInt 2))))) (ELit (LString " (ref.cast (ref $arr) (local.get $p"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ")) (local.get $off)))"))) (ELit (LString "    (if (i32.lt_s (local.get $off) (i32.const 0)) (then"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "      ")) (EVar "$sec$s")))) (EVar "trap"))) (EListLit (ELit (LString "    ))")))))
(DFunDef false "jsCopyBack" ((PVar "_callW") PWild PWild) (EListLit))
(DTypeSig false "jsUnwire" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "Int")) (PVar "intTrap") PWild) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    (if (i64.ne (i64.shr_s (i64.shl (local.get $r) (i64.const 1)) (i64.const 1)) (local.get $r)) (then"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "      ")) (EVar "$sec$s")))) (EVar "intTrap"))) (EListLit (ELit (LString "    ))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $r))"))))))
(DFunDef false "jsUnwire" ((PVar "_callW") (PLit (LString "Char")) PWild (PVar "charTrap")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    (if (i32.eqz (i32.and (i32.lt_u (local.get $r) (i32.const 1114112))")) (ELit (LString "        (i32.or (i32.lt_u (local.get $r) (i32.const 55296)) (i32.gt_u (local.get $r) (i32.const 57343))))) (then"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "      ")) (EVar "$sec$s")))) (EVar "charTrap"))) (EListLit (ELit (LString "    ))")) (ELit (LString "    (ref.i31 (local.get $r))")))))
(DFunDef false "jsUnwire" ((PVar "_callW") (PLit (LString "Float")) PWild PWild) (EListLit (ELit (LString "    (struct.new $float (local.get $r))"))))
(DFunDef false "jsUnwire" ((PVar "_callW") (PLit (LString "Bool")) PWild PWild) (EListLit (ELit (LString "    (ref.i31 (i32.ne (local.get $r) (i32.const 0)))"))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "U8")) PWild PWild) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.extend_i32_u (i32.and (local.get $r) (i32.const 255))))")))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "U16")) PWild PWild) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.extend_i32_u (i32.and (local.get $r) (i32.const 65535))))")))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "U32")) PWild PWild) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.extend_i32_u (local.get $r)))")))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "I32")) PWild PWild) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.extend_i32_s (local.get $r)))")))))
(DFunDef false "jsUnwire" ((PVar "_callW") (PLit (LString "U64")) PWild PWild) (EListLit (ELit (LString "    (struct.new $u64 (local.get $r))"))))
(DFunDef false "jsUnwire" ((PVar "_callW") (PLit (LString "I64")) PWild PWild) (EListLit (ELit (LString "    (struct.new $i64 (local.get $r))"))))
(DFunDef false "jsUnwire" ((PVar "callW") (PLit (LString "String")) PWild PWild) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_jsffi_result_str"))) (ELit (LInt 1))))) (ELit (LString " (local.get $off))")))))
(DFunDef false "jsUnwire" ((PVar "_callW") PWild PWild PWild) (EListLit (ELit (LString "    (ref.i31 (i32.const 0))"))))
(DTypeSig true "jsffiArrayLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "jsffiArrayLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; push an Array Int's elements to the host path buffer, 8 LE bytes each.")) (ELit (LString "  (func $mdk_jsffi_push_ints (param $a (ref $arr))")) (ELit (LString "    (local $i i32) (local $n i32) (local $w i64) (local $k i32)")) (ELit (LString "    (local.set $n (array.len (local.get $a)))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (local.set $w (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (array.get $arr (local.get $a) (local.get $i))))"))) (ELit (LString "      (local.set $k (i32.const 0))")) (ELit (LString "      (block $bd (loop $bl")) (ELit (LString "        (br_if $bd (i32.ge_s (local.get $k) (i32.const 8)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_push"))) (ELit (LInt 1))))) (ELit (LString " (i32.wrap_i64 (i64.and (local.get $w) (i64.const 255))))"))) (ELit (LString "        (local.set $w (i64.shr_u (local.get $w) (i64.const 8)))")) (ELit (LString "        (local.set $k (i32.add (local.get $k) (i32.const 1))) (br $bl)))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    )")) (ELit (LString "  ;; the 8 LE bytes at $at of the host result buffer, as an i64.")) (ELit (LString "  (func $mdk_jsffi_result_i64 (param $at i32) (result i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (i64.or (i64.extend_i32_u (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_result_word"))) (ELit (LInt 1))))) (ELit (LString " (local.get $at)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (i64.shl (i64.extend_i32_u (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_result_word"))) (ELit (LInt 1))))) (ELit (LString " (i32.add (local.get $at) (i32.const 4)))) (i64.const 32))))"))) (ELit (LString "  ;; copy an Array Int argument back from the result buffer at $off: the next")) (ELit (LString "  ;; offset, or -1 with nothing written when a word is outside Int's 63 bits.")) (ELit (LString "  (func $mdk_jsffi_copy_back (param $a (ref $arr)) (param $off i32) (result i32)")) (ELit (LString "    (local $i i32) (local $n i32) (local $w i64)")) (ELit (LString "    (local.set $n (array.len (local.get $a)))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (local.set $w (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_jsffi_result_i64"))) (ELit (LInt 1))))) (ELit (LString " (i32.add (local.get $off) (i32.shl (local.get $i) (i32.const 3)))))"))) (ELit (LString "      (if (i64.ne (i64.shr_s (i64.shl (local.get $w) (i64.const 1)) (i64.const 1)) (local.get $w))")) (ELit (LString "        (then (return (i32.const -1))))")) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d2 (loop $l2")) (ELit (LString "      (br_if $d2 (i32.ge_s (local.get $i) (local.get $n)))")) (ELit (LString "      (array.set $arr (local.get $a) (local.get $i)")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_jsffi_result_i64"))) (ELit (LInt 1))))) (ELit (LString " (i32.add (local.get $off) (i32.shl (local.get $i) (i32.const 3))))))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l2)))")) (ELit (LString "    (i32.add (local.get $off) (i32.shl (local.get $n) (i32.const 3))))"))))
(DTypeSig true "jsffiResultStrLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "jsffiResultStrLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; the host result buffer from $off to its end, as a $str.")) (ELit (LString "  (func $mdk_jsffi_result_str (param $off i32) (result (ref $str))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_u8_to_str_lossy"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_io_result_bytes"))) (ELit (LInt 1))))) (ELit (LString " (local.get $off))))")))))
