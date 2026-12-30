# META
source_lines=263
stages=DESUGAR,MARK
# SOURCE
-- Literals: a scalar inline, a string as a constant or as a data segment copied into a
-- global when the module starts.

import backend.wasm_symbol_names as WN
import backend.wasm_repr.{WasmRepr(..), WasmValue(..)}
import frontend.ast.{Lit(..)}
import ir.core_ir.{i31Bound}
import support.ordmap.{omInsert, omLookup}
import support.util.{filterList, joinWith, listLen, reverseL, u64HalvesHex}
import backend.wasm_symbols.{WasmShape(..), WasmSymbol(..), declareSymbol}
import backend.wasm_emit_state.{WasmEmit(..)}
import backend.wasm_emit_prog.{FnCtx(..), Prog(..), progEmit, progFnCtx}
import backend.wasm_emit_gaps.{gapOr}
import backend.wasm_emit_registry.{globalW, registerW}
import backend.wasm_emit_calls.{boxIntW}
import backend.wasm_emit_constants.{constantLinesW, hoistConstW}

-- The segment of the literal [bytes]: one, and one global, for each distinct payload.
freshStrSeg : Prog -> List Int -> Int
freshStrSeg prog bytes =
  let emit = progEmit prog
  let key = strSegKey bytes
  match omLookup key !emit.strSegIds
    Some i => i
    None =>
      let i = !emit.nextStringSegmentId
      emit.nextStringSegmentId := i + 1
      emit.stringSegments := (i, bytes) :: !emit.stringSegments
      emit.strSegIds := omInsert key i !emit.strSegIds
      registerW
        emit
        (declareSymbol
          (WasmData (strSegNameW i))
          DataDecl
          (progFnCtx prog).origin)
      registerW
        emit
        (declareSymbol
          (WasmGlobal (stringGlobalW i))
          GlobalDecl
          (progFnCtx prog).origin)
      i

-- the global that holds the string of segment [i], without its `$`
stringGlobalW : Int -> String
stringGlobalW i = WN.wasmName (WN.WStringGlobal i)

-- the name of string segment [i], without its `$`
strSegNameW : Int -> String
strSegNameW i = "strseg_" ++ intToString i

-- the globals of the string literals, and the instructions of `$__init` that fill them
export
stringGlobalLines : WasmEmit -> List String
stringGlobalLines emit =
  map
    ((i, _) =>
      "  (global $\{stringGlobalW i} (mut (ref null $str)) (ref.null $str))")
    (sortSegsByIdx !emit.stringSegments)

export
stringInitLines : WasmEmit -> List String
stringInitLines emit =
  flatMap
    ((i, bytes) => [
      "    i32.const \{intToString (utf8CountW bytes)}",
      "    i32.const 0",
      "    i32.const \{intToString (listLen bytes)}",
      "    array.new_data $u8arr $\{strSegNameW i}",
      "    struct.new $str",
      "    global.set $\{stringGlobalW i}",
    ])
    (sortSegsByIdx !emit.stringSegments)

-- the code points of a valid UTF-8 text: its bytes but the continuation ones
utf8CountW : List Int -> Int
utf8CountW bytes = listLen (filterList (b => b < 128 || b >= 192) bytes)

-- the `strSegIds` key of a payload: its byte values, comma-separated.  Distinct byte
-- lists give distinct keys (a comma follows every value but the last, and only the
-- empty list spells as "").
strSegKey : List Int -> String
strSegKey bytes = joinWith "," (map intToString bytes)

-- The longest string, in bytes, a static root spells with `array.new_fixed`: each byte
-- is one constant instruction, so a longer string is read from the global `$__init`
-- fills and its root falls back to the allocating form.
staticStringCap : Int
staticStringCap = 256

-- The longest string, in bytes, whose constant spelling is no longer than the code that
-- would fill its global.
shortStringCap : Int
shortStringCap = 8

export
emitLitI32 : Prog -> Lit -> WasmValue
emitLitI32 _ (LInt n) = WasmValue WInt63 ["i64.const " ++ intToString n]
emitLitI32 _ (LByte n) = WasmValue WInt63 ["i64.const " ++ intToString n]
emitLitI32 _ (LBool b) =
  WasmValue WBool64 [if b then "i64.const 1" else "i64.const 0"]
emitLitI32 _ LUnit = WasmValue WUnit64 ["i64.const 0"]
emitLitI32 prog (LFloat _) =
  gapOr
    prog
    "Float literal (boxed (struct f64)) is deferred — no scalar Float fixture"
    (WasmValue WInt63 [])
emitLitI32 prog (LString _) =
  gapOr prog "String literal (the (array i8) rep) is W6" (WasmValue WInt63 [])
emitLitI32 prog (LChar _) =
  gapOr prog "Char literal is W6 (string/unicode slice)" (WasmValue WInt63 [])
emitLitI32 prog (LU64 _ _) =
  gapOr
    prog
    "U64 literal (a boxed $u64 cell) needs ref-mode"
    (WasmValue WInt63 [])
emitLitI32 prog (LI64 _ _) =
  gapOr
    prog
    "I64 literal (a boxed $i64 cell) needs ref-mode"
    (WasmValue WInt63 [])

-- the passive data segments for string literals — one `(data $strseg_N "…")` per
-- distinct payload (`freshStrSeg`), emitted in segment-index order, for the
-- `array.new_data` of `stringInitLines`.
export
emitDataSegs : WasmEmit -> List String
emitDataSegs emit =
  let segs = sortSegsByIdx (reverseL !emit.stringSegments)
  map oneDataSeg segs

oneDataSeg : (Int, List Int) -> String
oneDataSeg (i, bytes) =
  "  (data $strseg_\{intToString i} \"\{escWatBytes bytes}\")"

-- sort (idx, bytes) entries by ascending idx (insertion sort; segment counts are tiny).
sortSegsByIdx : List (Int, List Int) -> List (Int, List Int)
sortSegsByIdx [] = []
sortSegsByIdx (x :: xs) = insertSeg x (sortSegsByIdx xs)

insertSeg : (Int, List Int) -> List (Int, List Int) -> List (Int, List Int)
insertSeg x [] = [x]
insertSeg (i, b) ((j, c) :: rest) =
  if i <= j then (i, b) :: (j, c) :: rest else (j, c) :: insertSeg (i, b) rest

-- a scalar literal → an i31 immediate.  Int: ref.i31 of the value.  Bool: 1/0.
-- Unit: i31 0 (a placeholder immediate; Unit is never inspected in this slice).
export
emitLitRef : Prog -> Lit -> List String
emitLitRef prog (LInt n) =
  if n >= 0 - i31Bound && n < i31Bound then
    ["i32.const " ++ intToString n, "ref.i31"]
  else
    ["i64.const " ++ intToString n, boxIntW prog]
emitLitRef _ (LByte n) = ["i32.const " ++ intToString n, "ref.i31"]
emitLitRef _ (LBool b) = [if b then "i32.const 1" else "i32.const 0", "ref.i31"]
emitLitRef _ LUnit = ["i32.const 0", "ref.i31"]
-- `floatToString` is the shortest text that reads back as the same double, which is
-- what the LLVM emitter writes too.
emitLitRef _ (LFloat f) = ["f64.const " ++ floatToString f, "struct.new $float"]
-- a `U64` literal boxes its 64 bits, written in hex so a value past 2^63 needs no
-- signed spelling.
emitLitRef _ (LU64 hi lo) =
  ["i64.const 0x" ++ u64HalvesHex hi lo, "struct.new $u64"]
-- an `I64` literal's halves are its two's complement pattern, spelled the same way.
emitLitRef _ (LI64 hi lo) =
  ["i64.const 0x" ++ u64HalvesHex hi lo, "struct.new $i64"]
-- A String literal is one `$str` the whole module shares: strings are immutable and
-- have no identity.  A short one is a constant global.  The bytes of a longer one are
-- a passive data segment, whose `array.new_data` is not a constant expression, so
-- `$__init` fills its global before any other code runs.
emitLitRef prog (LString s) =
  let bytes = strBytesW s
  let n = listLen bytes
  let constant =
    map (k => "i32.const " ++ intToString k) (stringLength s :: bytes)
      ++ ["array.new_fixed $u8arr " ++ intToString n, "struct.new $str"]
  if n <= shortStringCap then
    hoistConstW prog "$str" (constantLinesW constant)
  else if !(progEmit prog).inStatic && n <= staticStringCap then
    constant
  else
    [
      globalW prog "global.get" ("$" ++ stringGlobalW (freshStrSeg prog bytes)),
      "ref.as_non_null",
    ]

-- a Char is its codepoint; `LChar` holds it as a string of one character
emitLitRef _ (LChar c) = [
  "i32.const " ++ intToString (charCode (arrayGetUnsafe 0 (stringToChars c))),
  "ref.i31",
]

-- the UTF-8 bytes of a string
export
strBytesW : String -> List Int
strBytesW s = strBytesGoW (stringToChars s) 0

-- The bytes of `cs[i..]`.  Built from the last char backwards so the walk is one tail
-- loop: a generated stdlib literal is thousands of chars, and the playground compiler
-- runs on a ~1 MB wasm stack.
strBytesGoW : Array Char -> Int -> List Int
strBytesGoW cs i = back (arrayLength cs - 1) []
  where
    back j acc =
      if j < i then
        acc
      else
        back (j - 1) (utf8BytesW (charCode (arrayGetUnsafe j cs)) ++ acc)

-- encode one Unicode codepoint to its UTF-8 bytes (0..255).  Bit fields are disjoint,
-- so `or` is `+` and the masks are `% 64`; no bitwise primitive needed.
utf8BytesW : Int -> List Int
utf8BytesW cp =
  if cp < 128 then
    [cp]
  else if cp < 2048 then
    [192 + cp / 64, 128 + cp % 64]
  else if cp < 65536 then
    [224 + cp / 4096, 128 + cp / 64 % 64, 128 + cp % 64]
  else
    [
      240 + cp / 262144,
      128 + cp / 4096 % 64,
      128 + cp / 64 % 64,
      128 + cp % 64,
    ]

-- escape a byte list for a WAT data-string `"…"`: every byte as `\HH` (lowercase
-- hex per wasm-tools convention; uppercase also parses, lowercase keeps the emitted
-- text stable vs a `wasm-tools print` round-trip).
escWatBytes : List Int -> String
escWatBytes bytes = stringConcat (map (b => "\\\{hex2W b}") bytes)

hex2W : Int -> String
hex2W b = hexDigitW (b / 16) ++ hexDigitW (b % 16)

hexDigitW : Int -> String
hexDigitW d =
  if d < 10 then
    intToString d
  else if d == 10 then
    "a"
  else if d == 11 then
    "b"
  else if d == 12 then
    "c"
  else if d == 13 then
    "d"
  else if d == 14 then
    "e"
  else
    "f"

-- With a Float reference on the stack, the operands of a comparison against the
-- literal [f].  Both sides are an `f64`, so a zero matches a zero of either sign.
export
floatLitOperands : Float -> List String
floatLitOperands f = [
  "ref.cast (ref $float)",
  "struct.get $float 0",
  "f64.const " ++ floatToString f,
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "WasmRepr" true) (mem "WasmValue" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "i31Bound" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false) (mem "u64HalvesHex" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true) (mem "WasmSymbol" true) (mem "declareSymbol" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "progEmit" false) (mem "progFnCtx" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapOr" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "globalW" false) (mem "registerW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "boxIntW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "constantLinesW" false) (mem "hoistConstW" false))))
(DTypeSig false "freshStrSeg" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "freshStrSeg" ((PVar "prog") (PVar "bytes")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "key") (EApp (EVar "strSegKey") (EVar "bytes"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "emit") "strSegIds"))) (arm (PCon "Some" (PVar "i")) () (EVar "i")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "i") (EUnOp "!" (EFieldAccess (EVar "emit") "nextStringSegmentId"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "nextStringSegmentId")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "stringSegments")) (EBinOp "::" (ETuple (EVar "i") (EVar "bytes")) (EUnOp "!" (EFieldAccess (EVar "emit") "stringSegments"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "strSegIds")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "i")) (EUnOp "!" (EFieldAccess (EVar "emit") "strSegIds"))))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmData") (EApp (EVar "strSegNameW") (EVar "i")))) (EVar "DataDecl")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmGlobal") (EApp (EVar "stringGlobalW") (EVar "i")))) (EVar "GlobalDecl")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")))) (DoExpr (EVar "i"))))))))
(DTypeSig false "stringGlobalW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "stringGlobalW" ((PVar "i")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WStringGlobal") (EVar "i"))))
(DTypeSig false "strSegNameW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "strSegNameW" ((PVar "i")) (EBinOp "++" (ELit (LString "strseg_")) (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig true "stringGlobalLines" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stringGlobalLines" ((PVar "emit")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "  (global $")) (EApp (EVar "$core.display") (EApp (EVar "stringGlobalW") (EVar "i")))) (ELit (LString " (mut (ref null $str)) (ref.null $str))"))))) (EApp (EVar "sortSegsByIdx") (EUnOp "!" (EFieldAccess (EVar "emit") "stringSegments")))))
(DTypeSig true "stringInitLines" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stringInitLines" ((PVar "emit")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "i") (PVar "bytes"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "utf8CountW") (EVar "bytes"))))) (ELit (LString ""))) (ELit (LString "    i32.const 0")) (EBinOp "++" (EBinOp "++" (ELit (LString "    i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "bytes"))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "    array.new_data $u8arr $")) (EApp (EVar "$core.display") (EApp (EVar "strSegNameW") (EVar "i")))) (ELit (LString ""))) (ELit (LString "    struct.new $str")) (EBinOp "++" (EBinOp "++" (ELit (LString "    global.set $")) (EApp (EVar "$core.display") (EApp (EVar "stringGlobalW") (EVar "i")))) (ELit (LString "")))))) (EApp (EVar "sortSegsByIdx") (EUnOp "!" (EFieldAccess (EVar "emit") "stringSegments")))))
(DTypeSig false "utf8CountW" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "utf8CountW" ((PVar "bytes")) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "||" (EBinOp "<" (EVar "b") (ELit (LInt 128))) (EBinOp ">=" (EVar "b") (ELit (LInt 192)))))) (EVar "bytes"))))
(DTypeSig false "strSegKey" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "strSegKey" ((PVar "bytes")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "bytes"))))
(DTypeSig false "staticStringCap" (TyCon "Int"))
(DFunDef false "staticStringCap" () (ELit (LInt 256)))
(DTypeSig false "shortStringCap" (TyCon "Int"))
(DFunDef false "shortStringCap" () (ELit (LInt 8)))
(DTypeSig true "emitLitI32" (TyFun (TyCon "Prog") (TyFun (TyCon "Lit") (TyCon "WasmValue"))))
(DFunDef false "emitLitI32" (PWild (PCon "LInt" (PVar "n"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "n"))))))
(DFunDef false "emitLitI32" (PWild (PCon "LByte" (PVar "n"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "n"))))))
(DFunDef false "emitLitI32" (PWild (PCon "LBool" (PVar "b"))) (EApp (EApp (EVar "WasmValue") (EVar "WBool64")) (EListLit (EIf (EVar "b") (ELit (LString "i64.const 1")) (ELit (LString "i64.const 0"))))))
(DFunDef false "emitLitI32" (PWild (PCon "LUnit")) (EApp (EApp (EVar "WasmValue") (EVar "WUnit64")) (EListLit (ELit (LString "i64.const 0")))))
(DFunDef false "emitLitI32" ((PVar "prog") (PCon "LFloat" PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "Float literal (boxed (struct f64)) is deferred — no scalar Float fixture"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit))))
(DFunDef false "emitLitI32" ((PVar "prog") (PCon "LString" PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "String literal (the (array i8) rep) is W6"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit))))
(DFunDef false "emitLitI32" ((PVar "prog") (PCon "LChar" PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "Char literal is W6 (string/unicode slice)"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit))))
(DFunDef false "emitLitI32" ((PVar "prog") (PCon "LU64" PWild PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "U64 literal (a boxed $u64 cell) needs ref-mode"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit))))
(DFunDef false "emitLitI32" ((PVar "prog") (PCon "LI64" PWild PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "I64 literal (a boxed $i64 cell) needs ref-mode"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit))))
(DTypeSig true "emitDataSegs" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emitDataSegs" ((PVar "emit")) (EBlock (DoLet false false (PVar "segs") (EApp (EVar "sortSegsByIdx") (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "stringSegments"))))) (DoExpr (EApp (EApp (EVar "map") (EVar "oneDataSeg")) (EVar "segs")))))
(DTypeSig false "oneDataSeg" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "String")))
(DFunDef false "oneDataSeg" ((PTuple (PVar "i") (PVar "bytes"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (data $strseg_")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " \""))) (EApp (EVar "$core.display") (EApp (EVar "escWatBytes") (EVar "bytes")))) (ELit (LString "\")"))))
(DTypeSig false "sortSegsByIdx" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "sortSegsByIdx" ((PList)) (EListLit))
(DFunDef false "sortSegsByIdx" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "insertSeg") (EVar "x")) (EApp (EVar "sortSegsByIdx") (EVar "xs"))))
(DTypeSig false "insertSeg" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "insertSeg" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertSeg" ((PTuple (PVar "i") (PVar "b")) (PCons (PTuple (PVar "j") (PVar "c")) (PVar "rest"))) (EIf (EBinOp "<=" (EVar "i") (EVar "j")) (EBinOp "::" (ETuple (EVar "i") (EVar "b")) (EBinOp "::" (ETuple (EVar "j") (EVar "c")) (EVar "rest"))) (EBinOp "::" (ETuple (EVar "j") (EVar "c")) (EApp (EApp (EVar "insertSeg") (ETuple (EVar "i") (EVar "b"))) (EVar "rest")))))
(DTypeSig true "emitLitRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Lit") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitLitRef" ((PVar "prog") (PCon "LInt" (PVar "n"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (EBinOp "-" (ELit (LInt 0)) (EVar "i31Bound"))) (EBinOp "<" (EVar "n") (EVar "i31Bound"))) (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "ref.i31"))) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "n"))) (EApp (EVar "boxIntW") (EVar "prog")))))
(DFunDef false "emitLitRef" (PWild (PCon "LByte" (PVar "n"))) (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "ref.i31"))))
(DFunDef false "emitLitRef" (PWild (PCon "LBool" (PVar "b"))) (EListLit (EIf (EVar "b") (ELit (LString "i32.const 1")) (ELit (LString "i32.const 0"))) (ELit (LString "ref.i31"))))
(DFunDef false "emitLitRef" (PWild (PCon "LUnit")) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31"))))
(DFunDef false "emitLitRef" (PWild (PCon "LFloat" (PVar "f"))) (EListLit (EBinOp "++" (ELit (LString "f64.const ")) (EApp (EVar "floatToString") (EVar "f"))) (ELit (LString "struct.new $float"))))
(DFunDef false "emitLitRef" (PWild (PCon "LU64" (PVar "hi") (PVar "lo"))) (EListLit (EBinOp "++" (ELit (LString "i64.const 0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo"))) (ELit (LString "struct.new $u64"))))
(DFunDef false "emitLitRef" (PWild (PCon "LI64" (PVar "hi") (PVar "lo"))) (EListLit (EBinOp "++" (ELit (LString "i64.const 0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo"))) (ELit (LString "struct.new $i64"))))
(DFunDef false "emitLitRef" ((PVar "prog") (PCon "LString" (PVar "s"))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "strBytesW") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "bytes"))) (DoLet false false (PVar "constant") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "k"))))) (EBinOp "::" (EApp (EVar "stringLength") (EVar "s")) (EVar "bytes"))) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $u8arr ")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "struct.new $str"))))) (DoExpr (EIf (EBinOp "<=" (EVar "n") (EVar "shortStringCap")) (EApp (EApp (EApp (EVar "hoistConstW") (EVar "prog")) (ELit (LString "$str"))) (EApp (EVar "constantLinesW") (EVar "constant"))) (EIf (EBinOp "&&" (EUnOp "!" (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "inStatic")) (EBinOp "<=" (EVar "n") (EVar "staticStringCap"))) (EVar "constant") (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "stringGlobalW") (EApp (EApp (EVar "freshStrSeg") (EVar "prog")) (EVar "bytes"))))) (ELit (LString "ref.as_non_null"))))))))
(DFunDef false "emitLitRef" (PWild (PCon "LChar" (PVar "c"))) (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c")))))) (ELit (LString "ref.i31"))))
(DTypeSig true "strBytesW" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "strBytesW" ((PVar "s")) (EApp (EApp (EVar "strBytesGoW") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))))
(DTypeSig false "strBytesGoW" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "strBytesGoW" ((PVar "cs") (PVar "i")) (ELetGroup ((lgb "back" (clause ((PVar "j") (PVar "acc")) (EIf (EBinOp "<" (EVar "j") (EVar "i")) (EVar "acc") (EApp (EApp (EVar "back") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EBinOp "++" (EApp (EVar "utf8BytesW") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "cs")))) (EVar "acc"))))))) (EApp (EApp (EVar "back") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 1)))) (EListLit))))
(DTypeSig false "utf8BytesW" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "utf8BytesW" ((PVar "cp")) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 128))) (EListLit (EVar "cp")) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 2048))) (EListLit (EBinOp "+" (ELit (LInt 192)) (EBinOp "/" (EVar "cp") (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64))))) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 65536))) (EListLit (EBinOp "+" (ELit (LInt 224)) (EBinOp "/" (EVar "cp") (ELit (LInt 4096)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 64))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64))))) (EListLit (EBinOp "+" (ELit (LInt 240)) (EBinOp "/" (EVar "cp") (ELit (LInt 262144)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 4096))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 64))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64)))))))))
(DTypeSig false "escWatBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "escWatBytes" ((PVar "bytes")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EBinOp "++" (EBinOp "++" (ELit (LString "\\")) (EApp (EVar "$core.display") (EApp (EVar "hex2W") (EVar "b")))) (ELit (LString ""))))) (EVar "bytes"))))
(DTypeSig false "hex2W" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hex2W" ((PVar "b")) (EBinOp "++" (EApp (EVar "hexDigitW") (EBinOp "/" (EVar "b") (ELit (LInt 16)))) (EApp (EVar "hexDigitW") (EBinOp "%" (EVar "b") (ELit (LInt 16))))))
(DTypeSig false "hexDigitW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigitW" ((PVar "d")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 10))) (EApp (EVar "intToString") (EVar "d")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 10))) (ELit (LString "a")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 11))) (ELit (LString "b")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 12))) (ELit (LString "c")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 13))) (ELit (LString "d")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 14))) (ELit (LString "e")) (ELit (LString "f")))))))))
(DTypeSig true "floatLitOperands" (TyFun (TyCon "Float") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "floatLitOperands" ((PVar "f")) (EListLit (ELit (LString "ref.cast (ref $float)")) (ELit (LString "struct.get $float 0")) (EBinOp "++" (ELit (LString "f64.const ")) (EApp (EVar "floatToString") (EVar "f")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "WasmRepr" true) (mem "WasmValue" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "i31Bound" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false) (mem "u64HalvesHex" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true) (mem "WasmSymbol" true) (mem "declareSymbol" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "progEmit" false) (mem "progFnCtx" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapOr" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "globalW" false) (mem "registerW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "boxIntW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "constantLinesW" false) (mem "hoistConstW" false))))
(DTypeSig false "freshStrSeg" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "freshStrSeg" ((PVar "prog") (PVar "bytes")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "key") (EApp (EVar "strSegKey") (EVar "bytes"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "emit") "strSegIds"))) (arm (PCon "Some" (PVar "i")) () (EVar "i")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "i") (EUnOp "!" (EFieldAccess (EVar "emit") "nextStringSegmentId"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "nextStringSegmentId")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "stringSegments")) (EBinOp "::" (ETuple (EVar "i") (EVar "bytes")) (EUnOp "!" (EFieldAccess (EVar "emit") "stringSegments"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "strSegIds")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "i")) (EUnOp "!" (EFieldAccess (EVar "emit") "strSegIds"))))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmData") (EApp (EVar "strSegNameW") (EVar "i")))) (EVar "DataDecl")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmGlobal") (EApp (EVar "stringGlobalW") (EVar "i")))) (EVar "GlobalDecl")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")))) (DoExpr (EVar "i"))))))))
(DTypeSig false "stringGlobalW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "stringGlobalW" ((PVar "i")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WStringGlobal") (EVar "i"))))
(DTypeSig false "strSegNameW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "strSegNameW" ((PVar "i")) (EBinOp "++" (ELit (LString "strseg_")) (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig true "stringGlobalLines" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stringGlobalLines" ((PVar "emit")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "  (global $")) (EApp (EVar "$core.display") (EApp (EVar "stringGlobalW") (EVar "i")))) (ELit (LString " (mut (ref null $str)) (ref.null $str))"))))) (EApp (EVar "sortSegsByIdx") (EUnOp "!" (EFieldAccess (EVar "emit") "stringSegments")))))
(DTypeSig true "stringInitLines" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stringInitLines" ((PVar "emit")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "i") (PVar "bytes"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "utf8CountW") (EVar "bytes"))))) (ELit (LString ""))) (ELit (LString "    i32.const 0")) (EBinOp "++" (EBinOp "++" (ELit (LString "    i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "bytes"))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "    array.new_data $u8arr $")) (EApp (EVar "$core.display") (EApp (EVar "strSegNameW") (EVar "i")))) (ELit (LString ""))) (ELit (LString "    struct.new $str")) (EBinOp "++" (EBinOp "++" (ELit (LString "    global.set $")) (EApp (EVar "$core.display") (EApp (EVar "stringGlobalW") (EVar "i")))) (ELit (LString "")))))) (EApp (EVar "sortSegsByIdx") (EUnOp "!" (EFieldAccess (EVar "emit") "stringSegments")))))
(DTypeSig false "utf8CountW" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "utf8CountW" ((PVar "bytes")) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "||" (EBinOp "<" (EVar "b") (ELit (LInt 128))) (EBinOp ">=" (EVar "b") (ELit (LInt 192)))))) (EVar "bytes"))))
(DTypeSig false "strSegKey" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "strSegKey" ((PVar "bytes")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "bytes"))))
(DTypeSig false "staticStringCap" (TyCon "Int"))
(DFunDef false "staticStringCap" () (ELit (LInt 256)))
(DTypeSig false "shortStringCap" (TyCon "Int"))
(DFunDef false "shortStringCap" () (ELit (LInt 8)))
(DTypeSig true "emitLitI32" (TyFun (TyCon "Prog") (TyFun (TyCon "Lit") (TyCon "WasmValue"))))
(DFunDef false "emitLitI32" (PWild (PCon "LInt" (PVar "n"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "n"))))))
(DFunDef false "emitLitI32" (PWild (PCon "LByte" (PVar "n"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "n"))))))
(DFunDef false "emitLitI32" (PWild (PCon "LBool" (PVar "b"))) (EApp (EApp (EVar "WasmValue") (EVar "WBool64")) (EListLit (EIf (EVar "b") (ELit (LString "i64.const 1")) (ELit (LString "i64.const 0"))))))
(DFunDef false "emitLitI32" (PWild (PCon "LUnit")) (EApp (EApp (EVar "WasmValue") (EVar "WUnit64")) (EListLit (ELit (LString "i64.const 0")))))
(DFunDef false "emitLitI32" ((PVar "prog") (PCon "LFloat" PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "Float literal (boxed (struct f64)) is deferred — no scalar Float fixture"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit))))
(DFunDef false "emitLitI32" ((PVar "prog") (PCon "LString" PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "String literal (the (array i8) rep) is W6"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit))))
(DFunDef false "emitLitI32" ((PVar "prog") (PCon "LChar" PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "Char literal is W6 (string/unicode slice)"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit))))
(DFunDef false "emitLitI32" ((PVar "prog") (PCon "LU64" PWild PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "U64 literal (a boxed $u64 cell) needs ref-mode"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit))))
(DFunDef false "emitLitI32" ((PVar "prog") (PCon "LI64" PWild PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "I64 literal (a boxed $i64 cell) needs ref-mode"))) (EApp (EApp (EVar "WasmValue") (EVar "WInt63")) (EListLit))))
(DTypeSig true "emitDataSegs" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emitDataSegs" ((PVar "emit")) (EBlock (DoLet false false (PVar "segs") (EApp (EVar "sortSegsByIdx") (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "stringSegments"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "oneDataSeg")) (EVar "segs")))))
(DTypeSig false "oneDataSeg" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "String")))
(DFunDef false "oneDataSeg" ((PTuple (PVar "i") (PVar "bytes"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (data $strseg_")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " \""))) (EApp (EVar "$core.display") (EApp (EVar "escWatBytes") (EVar "bytes")))) (ELit (LString "\")"))))
(DTypeSig false "sortSegsByIdx" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "sortSegsByIdx" ((PList)) (EListLit))
(DFunDef false "sortSegsByIdx" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "insertSeg") (EVar "x")) (EApp (EVar "sortSegsByIdx") (EVar "xs"))))
(DTypeSig false "insertSeg" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "insertSeg" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertSeg" ((PTuple (PVar "i") (PVar "b")) (PCons (PTuple (PVar "j") (PVar "c")) (PVar "rest"))) (EIf (EBinOp "<=" (EVar "i") (EVar "j")) (EBinOp "::" (ETuple (EVar "i") (EVar "b")) (EBinOp "::" (ETuple (EVar "j") (EVar "c")) (EVar "rest"))) (EBinOp "::" (ETuple (EVar "j") (EVar "c")) (EApp (EApp (EVar "insertSeg") (ETuple (EVar "i") (EVar "b"))) (EVar "rest")))))
(DTypeSig true "emitLitRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Lit") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitLitRef" ((PVar "prog") (PCon "LInt" (PVar "n"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (EBinOp "-" (ELit (LInt 0)) (EVar "i31Bound"))) (EBinOp "<" (EVar "n") (EVar "i31Bound"))) (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "ref.i31"))) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "n"))) (EApp (EVar "boxIntW") (EVar "prog")))))
(DFunDef false "emitLitRef" (PWild (PCon "LByte" (PVar "n"))) (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "ref.i31"))))
(DFunDef false "emitLitRef" (PWild (PCon "LBool" (PVar "b"))) (EListLit (EIf (EVar "b") (ELit (LString "i32.const 1")) (ELit (LString "i32.const 0"))) (ELit (LString "ref.i31"))))
(DFunDef false "emitLitRef" (PWild (PCon "LUnit")) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31"))))
(DFunDef false "emitLitRef" (PWild (PCon "LFloat" (PVar "f"))) (EListLit (EBinOp "++" (ELit (LString "f64.const ")) (EApp (EVar "floatToString") (EVar "f"))) (ELit (LString "struct.new $float"))))
(DFunDef false "emitLitRef" (PWild (PCon "LU64" (PVar "hi") (PVar "lo"))) (EListLit (EBinOp "++" (ELit (LString "i64.const 0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo"))) (ELit (LString "struct.new $u64"))))
(DFunDef false "emitLitRef" (PWild (PCon "LI64" (PVar "hi") (PVar "lo"))) (EListLit (EBinOp "++" (ELit (LString "i64.const 0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo"))) (ELit (LString "struct.new $i64"))))
(DFunDef false "emitLitRef" ((PVar "prog") (PCon "LString" (PVar "s"))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "strBytesW") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "bytes"))) (DoLet false false (PVar "constant") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "k"))))) (EBinOp "::" (EApp (EVar "stringLength") (EVar "s")) (EVar "bytes"))) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $u8arr ")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "struct.new $str"))))) (DoExpr (EIf (EBinOp "<=" (EVar "n") (EVar "shortStringCap")) (EApp (EApp (EApp (EVar "hoistConstW") (EVar "prog")) (ELit (LString "$str"))) (EApp (EVar "constantLinesW") (EVar "constant"))) (EIf (EBinOp "&&" (EUnOp "!" (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "inStatic")) (EBinOp "<=" (EVar "n") (EVar "staticStringCap"))) (EVar "constant") (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "stringGlobalW") (EApp (EApp (EVar "freshStrSeg") (EVar "prog")) (EVar "bytes"))))) (ELit (LString "ref.as_non_null"))))))))
(DFunDef false "emitLitRef" (PWild (PCon "LChar" (PVar "c"))) (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c")))))) (ELit (LString "ref.i31"))))
(DTypeSig true "strBytesW" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "strBytesW" ((PVar "s")) (EApp (EApp (EVar "strBytesGoW") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))))
(DTypeSig false "strBytesGoW" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "strBytesGoW" ((PVar "cs") (PVar "i")) (ELetGroup ((lgb "back" (clause ((PVar "j") (PVar "acc")) (EIf (EBinOp "<" (EVar "j") (EVar "i")) (EVar "acc") (EApp (EApp (EVar "back") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EBinOp "++" (EApp (EVar "utf8BytesW") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "cs")))) (EVar "acc"))))))) (EApp (EApp (EVar "back") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 1)))) (EListLit))))
(DTypeSig false "utf8BytesW" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "utf8BytesW" ((PVar "cp")) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 128))) (EListLit (EVar "cp")) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 2048))) (EListLit (EBinOp "+" (ELit (LInt 192)) (EBinOp "/" (EVar "cp") (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64))))) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 65536))) (EListLit (EBinOp "+" (ELit (LInt 224)) (EBinOp "/" (EVar "cp") (ELit (LInt 4096)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 64))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64))))) (EListLit (EBinOp "+" (ELit (LInt 240)) (EBinOp "/" (EVar "cp") (ELit (LInt 262144)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 4096))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 64))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64)))))))))
(DTypeSig false "escWatBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "escWatBytes" ((PVar "bytes")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EBinOp "++" (EBinOp "++" (ELit (LString "\\")) (EApp (EVar "$core.display") (EApp (EVar "hex2W") (EVar "b")))) (ELit (LString ""))))) (EVar "bytes"))))
(DTypeSig false "hex2W" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hex2W" ((PVar "b")) (EBinOp "++" (EApp (EVar "hexDigitW") (EBinOp "/" (EVar "b") (ELit (LInt 16)))) (EApp (EVar "hexDigitW") (EBinOp "%" (EVar "b") (ELit (LInt 16))))))
(DTypeSig false "hexDigitW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigitW" ((PVar "d")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 10))) (EApp (EVar "intToString") (EVar "d")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 10))) (ELit (LString "a")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 11))) (ELit (LString "b")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 12))) (ELit (LString "c")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 13))) (ELit (LString "d")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 14))) (ELit (LString "e")) (ELit (LString "f")))))))))
(DTypeSig true "floatLitOperands" (TyFun (TyCon "Float") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "floatLitOperands" ((PVar "f")) (EListLit (ELit (LString "ref.cast (ref $float)")) (ELit (LString "struct.get $float 0")) (EBinOp "++" (ELit (LString "f64.const ")) (EApp (EVar "floatToString") (EVar "f")))))
